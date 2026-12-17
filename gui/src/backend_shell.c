/*
 * backend_shell.c — device backend: drives scripts/netrec-ctl.sh.
 *
 * The GUI is deliberately decoupled from recovery internals: the shell
 * backend only executes the ctl script (fork+exec, no shell quoting issues)
 * and parses its key=value output.  That makes the same GUI usable in
 *   - a distro initramfs (Alpine/Nura userland),
 *   - the hybrid TWRP recovery,
 *   - Android (if a ctl shim is provided).
 *
 * Every few hundred ms it refreshes:
 *   status        (kernel/net/wifi/services/rollback)   ~1 s
 *   flash-status  (dd progress)                         ~300 ms while running
 *   images        (dir scan + cached md5)               ~5 s / on demand
 *   log-tail      (last lines of the recovery log)      ~1.5 s
 *
 * ALL ctl invocations that happen without a direct user tap — the periodic
 * status / images / flash-status / log-tail refresh and the R18 Wi-Fi
 * commands (wifi-scan / wifi-status / wifi-connect / wifi-disconnect) — are
 * run *asynchronously* (R22 P1-13): the ctl child writes stdout to a file
 * under $RUN, the state files ($RUN/wifi.scan.state, $RUN/wifi.state) and the
 * output file are polled from backend_shell_poll(), so the LVGL loop never
 * blocks on a slow script (worst case used to be 4+8+3+3 s on the main thread).
 * Only explicit user actions (flash-start / cancel / reboot / …) still call
 * ctl synchronously, each with a hard timeout.
 *
 * Flash protocol (R22 P0-1): `flash-status` emits the ctl keys
 *   state / percent / written / total / speed / image / dryrun / message / error
 * and kv_cb() also accepts the legacy `flash=`, `flash_percent=`, … aliases
 * emitted by older scripts.
 */
#include "backend_internal.h"
#include "backend_util.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define OUTBUF_SIZE (16 * 1024)

/* Wi-Fi async job (one at a time). */
enum {
    WIFI_JOB_IDLE = 0,
    WIFI_JOB_SCAN,
    WIFI_JOB_STATUS,
    WIFI_JOB_CONNECT,
    WIFI_JOB_DISCONNECT
};

#define WIFI_SCAN_TIMEOUT_MS     25000
#define WIFI_CONNECT_TIMEOUT_MS  45000
#define WIFI_STATUS_TIMEOUT_MS   10000
#define WIFI_DISCON_TIMEOUT_MS   10000
#define WIFI_POLL_INTERVAL_MS      200

/* Async ctl refresh jobs (R22 P1-13). */
enum {
    CTL_JOB_IDLE = 0,
    CTL_JOB_STATUS,
    CTL_JOB_IMAGES,
    CTL_JOB_LOG,
    CTL_JOB_FLASH,
    CTL_JOB_SCAN
};

#define CTL_STATUS_TIMEOUT_MS     4000
#define CTL_IMAGES_TIMEOUT_MS     8000
#define CTL_LOG_TIMEOUT_MS        3000
#define CTL_FLASH_TIMEOUT_MS      3000
#define CTL_SCAN_TIMEOUT_MS      30000
#define CTL_STATUS_INTERVAL_MS    1000
#define CTL_IMAGES_INTERVAL_MS    5000
#define CTL_LOG_INTERVAL_MS       1500
#define CTL_FLASH_INTERVAL_MS      300
#define CTL_JOB_POLL_MS             40

typedef struct {
    int      kind;
    int      pid;               /* -1 = reaped                             */
    uint32_t started_ms;
    uint32_t last_poll_ms;
    char     out_path[NETREC_PATH_LEN];
    char     state[16];
} shell_wifi_t;

/* One in-flight ctl command (stdout -> out_path, reaped by poll). */
typedef struct {
    int      kind;
    int      pid;               /* -1 = none in flight                      */
    uint32_t started_ms;
    uint32_t timeout_ms;
    uint32_t last_poll_ms;
    uint32_t wifi_epoch;        /* STATUS: wifi epoch when it was started   */
    char     out_path[NETREC_PATH_LEN];
} shell_ctl_job_t;

typedef struct {
    int  initialized;
    int  ctl_ok;
    int  flash_active;
    int  scan_pending;          /* RESCAN requested, waiting for CTL_JOB_SCAN */
    int  initial_pending;       /* first status+images snapshot not done yet   */
    int  got_status;
    int  got_images;
    uint32_t wifi_epoch;        /* bumped on every wifi state transition      */
    char last_cmd[512];
    char run_dir[NETREC_PATH_LEN];
    char scratch[OUTBUF_SIZE];  /* output scratch for finished ctl jobs       */
    shell_wifi_t wifi;
    shell_ctl_job_t ctl;        /* serialized: status / images / log / scan   */
    shell_ctl_job_t flash;      /* dedicated: 300 ms flash-status polling     */
} shell_priv_t;

static const char *find_default_ctl(void)
{
    static const char *candidates[] = {
        "/usr/share/netrec/netrec-ctl.sh",
        "/sbin/netrec-ctl.sh",
        "/usr/local/sbin/netrec-ctl.sh",
        "/usr/lib/netrec/netrec-ctl.sh",
        NULL,
    };
    for (int i = 0; candidates[i]; i++) {
        FILE *fp = fopen(candidates[i], "r");
        if (fp) {
            fclose(fp);
            return candidates[i];
        }
    }
    return NULL;
}

static int run_cmd(netrec_backend_t *b, char *out, size_t outsz,
                   int timeout_ms, const char *a1, const char *a2)
{
    char *argv[5];
    int n = 0;
    argv[n++] = b->ctl;
    if (a1)
        argv[n++] = (char *)a1;
    if (a2)
        argv[n++] = (char *)a2;
    argv[n] = NULL;
    return netrec_cmd_capture((const char *const *)argv, out, outsz, timeout_ms);
}

/* ---------- parsing ------------------------------------------------------ */

typedef struct {
    netrec_state_t *st;
} kv_ctx_t;

static int parse_wifi(const char *v)
{
    if (strcmp(v, "up") == 0)
        return NETREC_WIFI_UP;
    if (strcmp(v, "down") == 0)
        return NETREC_WIFI_DOWN;
    if (strcmp(v, "connecting") == 0)
        return NETREC_WIFI_CONNECTING;
    if (strcmp(v, "fail") == 0)
        return NETREC_WIFI_FAIL;
    return NETREC_WIFI_UNKNOWN;
}

static int parse_flash(const char *v)
{
    if (strcmp(v, "armed") == 0)
        return NETREC_FLASH_ARMED;
    if (strcmp(v, "running") == 0)
        return NETREC_FLASH_RUNNING;
    if (strcmp(v, "done") == 0)
        return NETREC_FLASH_DONE;
    if (strcmp(v, "error") == 0 || strcmp(v, "failed") == 0)
        return NETREC_FLASH_ERROR;
    if (strcmp(v, "cancelled") == 0 || strcmp(v, "canceled") == 0 ||
        strcmp(v, "aborted") == 0)
        return NETREC_FLASH_CANCELLED;
    return NETREC_FLASH_IDLE;
}

static int kv_cb(const char *k, const char *v, void *ud)
{
    netrec_state_t *st = ((kv_ctx_t *)ud)->st;

#define STR(field) netrec_strcpy(st->field, sizeof(st->field), v)
#define INT(field) st->field = atoi(v)
#define U64(field) st->field = (uint64_t)strtoull(v, NULL, 10)
#define DBL(field) st->field = atof(v)

    if (strcmp(k, "mode") == 0)              STR(mode);
    else if (strcmp(k, "device") == 0)       STR(device);
    else if (strcmp(k, "kernel") == 0)       STR(kernel);
    else if (strcmp(k, "target_part") == 0)  STR(target_part);
    else if (strcmp(k, "target_dev") == 0)   STR(target_dev);
    else if (strcmp(k, "images_dir") == 0)   STR(images_dir);
    else if (strcmp(k, "scripts_dir") == 0)  STR(scripts_dir);
    else if (strcmp(k, "log_file") == 0)     STR(log_file);
    else if (strcmp(k, "config_file") == 0)  STR(config_file);
    else if (strcmp(k, "wifi") == 0)         st->wifi = (netrec_wifi_t)parse_wifi(v);
    else if (strcmp(k, "ssid") == 0)         STR(ssid);
    else if (strcmp(k, "ip") == 0)           STR(ip);
    else if (strcmp(k, "gateway") == 0)      STR(gateway);
    else if (strcmp(k, "iface") == 0)        STR(iface);
    else if (strcmp(k, "wifi_signal") == 0)  INT(wifi_signal);
    else if (strcmp(k, "ssh_up") == 0)       INT(ssh_up);
    else if (strcmp(k, "adb_up") == 0)       INT(adb_up);
    else if (strcmp(k, "ssh_port") == 0)     INT(ssh_port);
    else if (strcmp(k, "SSH_CODE") == 0 || strcmp(k, "ssh_code") == 0) STR(ssh_code);
    else if (strcmp(k, "adb_port") == 0)     INT(adb_port);
    else if (strcmp(k, "cfg_ssid") == 0)     STR(cfg_ssid);
    else if (strcmp(k, "cfg_ip") == 0)       STR(cfg_ip);
    else if (strcmp(k, "cfg_gateway") == 0)  STR(cfg_gateway);
    else if (strcmp(k, "cfg_netmask") == 0)  STR(cfg_netmask);
    else if (strcmp(k, "rollback_available") == 0) INT(rollback_available);
    else if (strcmp(k, "rollback_name") == 0) STR(rollback_name);
    else if (strcmp(k, "rollback_md5") == 0) STR(rollback_md5);
    else if (strcmp(k, "rollback_msg") == 0) STR(rollback_msg);
    else if (strcmp(k, "rollback_running") == 0) INT(rollback_running);
    else if (strcmp(k, "rollback_done") == 0) INT(rollback_done);
    /* Flash protocol (R22 P0-1): the ctl script emits state=/percent=/
     * written=/total=/speed=/image=/dryrun=/message=/error=; the historical
     * flash_* spellings stay supported so a new GUI also works with an older
     * netrec-ctl.sh in the image. */
    else if (strcmp(k, "state") == 0)        st->flash = (netrec_flash_t)parse_flash(v);
    else if (strcmp(k, "flash") == 0)        st->flash = (netrec_flash_t)parse_flash(v);
    else if (strcmp(k, "percent") == 0)      INT(flash_percent);
    else if (strcmp(k, "flash_percent") == 0) INT(flash_percent);
    else if (strcmp(k, "dryrun") == 0)       INT(flash_dryrun);
    else if (strcmp(k, "flash_dryrun") == 0) INT(flash_dryrun);
    else if (strcmp(k, "image") == 0)        STR(flash_image);
    else if (strcmp(k, "flash_image") == 0)  STR(flash_image);
    else if (strcmp(k, "message") == 0)      STR(flash_msg);
    else if (strcmp(k, "flash_msg") == 0)    STR(flash_msg);
    else if (strcmp(k, "error") == 0)        STR(flash_error);
    else if (strcmp(k, "flash_error") == 0)  STR(flash_error);
    else if (strcmp(k, "written") == 0)      U64(flash_written);
    else if (strcmp(k, "flash_written") == 0) U64(flash_written);
    else if (strcmp(k, "total") == 0)        U64(flash_total);
    else if (strcmp(k, "flash_total") == 0)  U64(flash_total);
    else if (strcmp(k, "speed") == 0)        DBL(flash_speed_bps);
    else if (strcmp(k, "flash_speed") == 0)  DBL(flash_speed_bps);
    else if (strcmp(k, "eta") == 0)          INT(flash_eta_s);
    else if (strcmp(k, "flash_eta") == 0)    INT(flash_eta_s);
    else if (strcmp(k, "scanning") == 0)     INT(scanning);
    else if (strcmp(k, "uptime") == 0)       st->uptime_s = (uint32_t)atoi(v);
#undef STR
#undef INT
#undef U64
#undef DBL
    return 0;
}

static void parse_kv_into(netrec_state_t *st, const char *text)
{
    kv_ctx_t ctx = { .st = st };
    netrec_parse_kv(text, kv_cb, &ctx);
}

/* `flash-status` never emits eta=; derive the countdown from the remaining
 * bytes and the measured speed so the "剩余" row works with the real ctl. */
static void flash_update_eta(netrec_state_t *st)
{
    if (st->flash != NETREC_FLASH_RUNNING) {
        st->flash_eta_s = -1;
        return;
    }
    if (st->flash_eta_s >= 0)
        return; /* explicit eta= (or flash_eta=) wins */
    if (st->flash_speed_bps > 0.0 && st->flash_total > st->flash_written) {
        double rem = (double)(st->flash_total - st->flash_written);
        int eta = (int)(rem / st->flash_speed_bps + 0.999);
        st->flash_eta_s = eta < 0 ? 0 : eta;
    } else {
        st->flash_eta_s = -1;
    }
}

/* Apply one `flash-status` snapshot.  Also clears stale error/message fields
 * for the states that cannot carry them (R22 P1-8: cancel clears the error). */
static void apply_flash_status(netrec_state_t *st, const char *text)
{
    netrec_flash_t prev = st->flash;

    st->flash_eta_s = -1;
    parse_kv_into(st, text);
    if (st->flash_percent < 0)
        st->flash_percent = 0;
    if (st->flash_percent > 100)
        st->flash_percent = 100;

    switch (st->flash) {
    case NETREC_FLASH_RUNNING:
        st->flash_error[0] = '\0';
        flash_update_eta(st);
        break;
    case NETREC_FLASH_DONE:
    case NETREC_FLASH_CANCELLED:
        st->flash_error[0] = '\0';
        st->flash_eta_s = -1;
        break;
    case NETREC_FLASH_IDLE:
        st->flash_error[0] = '\0';
        st->flash_msg[0] = '\0';
        st->flash_eta_s = -1;
        break;
    default:
        st->flash_eta_s = -1;
        break;
    }
    if (st->flash != prev)
        st->tick++;
}

/* image lines: image|<name>|<size>|<md5|->|<path>|<mtime> */
static int parse_images(netrec_state_t *st, const char *text)
{
    char *copy = strdup(text ? text : "");
    char *save = NULL;
    char *line;
    int count = 0;
    char sel_path[NETREC_PATH_LEN];

    if (!copy)
        return -1;
    sel_path[0] = '\0';
    if (st->image_selected >= 0 && st->image_selected < st->image_count)
        netrec_strcpy(sel_path, sizeof(sel_path),
                      st->images[st->image_selected].path);

    st->image_count = 0;
    for (line = strtok_r(copy, "\n", &save); line;
         line = strtok_r(NULL, "\n", &save)) {
        char *fields[8] = {0};
        int nf = 0;
        char *p = line;
        while (nf < 8) {
            fields[nf++] = p;
            char *bar = strchr(p, '|');
            if (!bar)
                break;
            *bar = '\0';
            p = bar + 1;
        }
        if (nf < 6 || strcmp(fields[0], "image") != 0)
            continue;
        if (st->image_count >= NETREC_MAX_IMAGES)
            break;
        netrec_image_t *im = &st->images[st->image_count];
        memset(im, 0, sizeof(*im));
        netrec_strcpy(im->name, sizeof(im->name), fields[1]);
        im->size = (uint64_t)strtoull(fields[2], NULL, 10);
        netrec_strcpy(im->md5, sizeof(im->md5),
                      strcmp(fields[3], "-") == 0 ? "" : fields[3]);
        im->md5_known = (im->md5[0] != '\0');
        netrec_strcpy(im->path, sizeof(im->path), fields[4]);
        im->mtime = (uint64_t)strtoull(fields[5], NULL, 10);
        st->image_count++;
        count++;
    }
    free(copy);

    /* keep the previous selection if the image is still there */
    st->image_selected = -1;
    if (sel_path[0]) {
        for (int i = 0; i < st->image_count; i++) {
            if (strcmp(st->images[i].path, sel_path) == 0) {
                st->image_selected = i;
                break;
            }
        }
    }
    return count;
}

/* ---------- Wi-Fi page: async ctl jobs (R18) ------------------------------
 *
 * Protocol implemented here (fixed by R17, see docs/gui-design.md):
 *   wifi-scan       -> "wifi|<ssid>|<dbm>|<pct>|<security>|<freq>|<connected>"
 *                      + "wifi-scan|done|count=N" / "wifi-scan|fail|error=..."
 *                      live state in $RUN/wifi.scan.state (state=scanning|done|failed)
 *   wifi-status     -> "wifi-status|connected=0|1|ssid=...|ip=...|gw=...|signal=<pct>"
 *   wifi-connect <ssid> <security> [psk]
 *                   -> background; $RUN/wifi.state: state=connecting|connected|failed,
 *                      ssid=, error=, ip=; stdout "wifi-connect|ok|...|fail|..."
 *   wifi-disconnect -> "wifi-disconnect|ok"
 *
 * Each command runs as an async child (stdout -> $RUN/gui-wifi.out) and is
 * polled from backend_shell_poll(); the LVGL loop therefore never blocks.
 */

static int split_pipe(char *line, char *fields[], int max)
{
    int nf = 0;
    char *p = line;
    while (nf < max) {
        fields[nf++] = p;
        char *bar = strchr(p, '|');
        if (!bar)
            break;
        *bar = '\0';
        p = bar + 1;
    }
    return nf;
}

static char *trim_ws(char *s)
{
    size_t n;
    while (*s == ' ' || *s == '\t')
        s++;
    n = strlen(s);
    while (n > 0 && (s[n - 1] == '\r' || s[n - 1] == ' ' || s[n - 1] == '\t'))
        s[--n] = '\0';
    return s;
}

static int ap_signal_cmp(const void *a, const void *b)
{
    const netrec_ap_t *x = (const netrec_ap_t *)a;
    const netrec_ap_t *y = (const netrec_ap_t *)b;
    if (x->pct != y->pct)
        return y->pct - x->pct;   /* strongest first */
    if (x->connected != y->connected)
        return y->connected - x->connected;
    return strcmp(x->ssid, y->ssid);
}

/* "wifi-scan" stdout -> st->wifi_aps (sorted).  Returns 1 when the
 * done/fail trailer was seen, 0 for a partial/empty read, -1 on failure. */
static int wifi_parse_scan(netrec_state_t *st, const char *text, char *err,
                           size_t errsz)
{
    char *copy = strdup(text ? text : "");
    char *save = NULL;
    char *line;
    int count = 0, done = 0, failed = 0;

    if (!copy)
        return -1;
    if (errsz)
        err[0] = '\0';
    st->wifi_ap_count = 0;

    for (line = strtok_r(copy, "\n", &save); line;
         line = strtok_r(NULL, "\n", &save)) {
        line = trim_ws(line);
        if (strncmp(line, "wifi-scan|done", 14) == 0) {
            char *c = strstr(line, "count=");
            done = 1;
            if (c)
                st->wifi_scan_count = atoi(c + 6);
            continue;
        }
        if (strncmp(line, "wifi-scan|fail", 14) == 0) {
            char *e = strstr(line, "error=");
            failed = 1;
            if (e && errsz)
                netrec_strcpy(err, errsz, e + 6);
            continue;
        }
        if (strncmp(line, "wifi|", 5) != 0)
            continue;
        {
            char *fields[7] = { 0 };
            int nf = split_pipe(line, fields, 7);
            netrec_ap_t *ap;
            if (nf < 7 || count >= NETREC_MAX_APS)
                continue;
            ap = &st->wifi_aps[count];
            memset(ap, 0, sizeof(*ap));
            netrec_strcpy(ap->ssid, sizeof(ap->ssid), fields[1]);
            if (ap->ssid[0] == '\0')
                continue; /* hidden / empty SSID: not connectable */
            ap->dbm = atoi(fields[2]);
            ap->pct = atoi(fields[3]);
            if (ap->pct < 0)
                ap->pct = 0;
            if (ap->pct > 100)
                ap->pct = 100;
            netrec_strcpy(ap->security, sizeof(ap->security),
                          fields[4][0] ? fields[4] : "OPEN");
            ap->freq = atoi(fields[5]);
            ap->connected = atoi(fields[6]) ? 1 : 0;
            count++;
        }
    }
    free(copy);

    if (count > 1)
        qsort(st->wifi_aps, (size_t)count, sizeof(st->wifi_aps[0]),
              ap_signal_cmp);
    st->wifi_ap_count = count;
    if (failed) {
        if (errsz && err[0] == '\0')
            netrec_strcpy(err, errsz, "扫描失败");
        return -1;
    }
    if (!done && count == 0)
        return 0;          /* nothing usable yet (still scanning / no ctl) */
    if (done && st->wifi_scan_count == 0)
        st->wifi_scan_count = count;
    return 1;
}

/* "$RUN/wifi.state" / "$RUN/wifi.scan.state" key=value lines. */
typedef struct {
    char state[16];
    char ssid[64];
    char ip[48];
    char error[160];
    int  count;
} wifi_state_file_t;

static int wifi_state_kv_cb(const char *k, const char *v, void *ud)
{
    wifi_state_file_t *s = (wifi_state_file_t *)ud;
    char *dst = NULL;
    size_t cap = 0;
    if (strcmp(k, "state") == 0) {
        dst = s->state;
        cap = sizeof(s->state);
    } else if (strcmp(k, "ssid") == 0) {
        dst = s->ssid;
        cap = sizeof(s->ssid);
    } else if (strcmp(k, "ip") == 0) {
        dst = s->ip;
        cap = sizeof(s->ip);
    } else if (strcmp(k, "error") == 0) {
        dst = s->error;
        cap = sizeof(s->error);
    } else if (strcmp(k, "count") == 0) {
        s->count = atoi(v);
        return 0;
    }
    if (dst)
        netrec_strcpy(dst, cap, v);
    return 0;
}

static int wifi_read_state_file(const char *run_dir, const char *name,
                                wifi_state_file_t *s)
{
    char path[NETREC_PATH_LEN * 2];
    char buf[1024];
    memset(s, 0, sizeof(*s));
    snprintf(path, sizeof(path), "%s/%s", run_dir, name);
    if (netrec_read_file(path, buf, sizeof(buf)) < 0)
        return -1;
    netrec_parse_kv(buf, wifi_state_kv_cb, s);
    return s->state[0] ? 0 : -1;
}

/* "wifi-status|connected=1|ssid=..|ip=..|gw=..|signal=78" */
static int wifi_parse_status(netrec_state_t *st, const char *text)
{
    char *copy = strdup(text ? text : "");
    char *save = NULL;
    char *line;
    int found = 0;

    if (!copy)
        return 0;
    for (line = strtok_r(copy, "\n", &save); line;
         line = strtok_r(NULL, "\n", &save)) {
        char *fields[8] = { 0 };
        int nf, i;
        line = trim_ws(line);
        if (strncmp(line, "wifi-status|", 12) != 0)
            continue;
        nf = split_pipe(line, fields, 8);
        for (i = 1; i < nf; i++) {
            char *eq = strchr(fields[i], '=');
            const char *k = fields[i];
            const char *v;
            if (!eq)
                continue;
            *eq = '\0';
            v = eq + 1;
            if (strcmp(k, "connected") == 0) {
                st->wifi = (atoi(v) == 1) ? NETREC_WIFI_UP
                                          : NETREC_WIFI_DOWN;
            } else if (strcmp(k, "ssid") == 0) {
                netrec_strcpy(st->ssid, sizeof(st->ssid), v);
            } else if (strcmp(k, "ip") == 0) {
                netrec_strcpy(st->ip, sizeof(st->ip), v);
            } else if (strcmp(k, "gw") == 0) {
                netrec_strcpy(st->gateway, sizeof(st->gateway), v);
            } else if (strcmp(k, "signal") == 0) {
                st->wifi_signal = atoi(v);
            }
        }
        found = 1;
    }
    free(copy);
    return found;
}

static const char *wifi_job_cmd(int kind)
{
    switch (kind) {
    case WIFI_JOB_SCAN:       return "wifi-scan";
    case WIFI_JOB_STATUS:     return "wifi-status";
    case WIFI_JOB_CONNECT:    return "wifi-connect";
    case WIFI_JOB_DISCONNECT: return "wifi-disconnect";
    default:                  return NULL;
    }
}

static uint32_t wifi_job_timeout(int kind)
{
    switch (kind) {
    case WIFI_JOB_SCAN:       return WIFI_SCAN_TIMEOUT_MS;
    case WIFI_JOB_CONNECT:    return WIFI_CONNECT_TIMEOUT_MS;
    case WIFI_JOB_DISCONNECT: return WIFI_DISCON_TIMEOUT_MS;
    default:                  return WIFI_STATUS_TIMEOUT_MS;
    }
}

static int wifi_job_start(netrec_backend_t *b, int kind, const char *a1,
                          const char *a2, const char *a3)
{
    shell_priv_t *p = (shell_priv_t *)b->priv;
    shell_wifi_t *w = &p->wifi;
    const char *cmd;
    char *argv[6];
    int n = 0;

    if (w->kind != WIFI_JOB_IDLE && w->pid > 0)
        netrec_cmd_kill(w->pid);
    w->pid = -1;

    if (b->ctl[0] == '\0')
        return -1;
    cmd = wifi_job_cmd(kind);
    if (!cmd)
        return -1;
    if (p->run_dir[0] == '\0')
        netrec_strcpy(p->run_dir, sizeof(p->run_dir),
                      getenv("NETREC_RUN") && getenv("NETREC_RUN")[0]
                          ? getenv("NETREC_RUN")
                          : "/tmp/netrec");
    mkdir(p->run_dir, 0755);
    snprintf(w->out_path, sizeof(w->out_path), "%s/gui-wifi.out",
             p->run_dir);
    /* drop a stale state file from the previous attempt so the first poll
     * cannot observe "connected"/"failed" from an older command */
    {
        char stpath[NETREC_PATH_LEN * 2];
        const char *stname = (kind == WIFI_JOB_SCAN) ? "wifi.scan.state"
                          : (kind == WIFI_JOB_CONNECT) ? "wifi.state"
                                                       : NULL;
        if (stname) {
            snprintf(stpath, sizeof(stpath), "%s/%s", p->run_dir, stname);
            unlink(stpath);
        }
    }

    argv[n++] = b->ctl;
    argv[n++] = (char *)cmd;
    if (a1)
        argv[n++] = (char *)a1;
    if (a2)
        argv[n++] = (char *)a2;
    if (a3)
        argv[n++] = (char *)a3;
    argv[n] = NULL;

    w->kind = kind;
    w->state[0] = '\0';
    w->started_ms = netrec_now_ms();
    w->last_poll_ms = 0;
    if (netrec_cmd_start((const char *const *)argv, w->out_path,
                         p->run_dir, &w->pid) != 0) {
        w->kind = WIFI_JOB_IDLE;
        return -1;
    }
    return 0;
}

static void wifi_apply_connect_state(netrec_state_t *st,
                                     const wifi_state_file_t *sf)
{
    if (strcmp(sf->state, "connecting") == 0) {
        st->wifi = NETREC_WIFI_CONNECTING;
        st->wifi_connecting = 1;
        /* only copy when the state file names the SSID; passing
         * st->wifi_target_ssid back into netrec_strcpy() was a self-copy
         * (R22 P2: netrec_strcpy() now guards dst == src as well). */
        if (sf->ssid[0])
            netrec_strcpy(st->wifi_target_ssid,
                          sizeof(st->wifi_target_ssid), sf->ssid);
    } else if (strcmp(sf->state, "connected") == 0) {
        st->wifi = NETREC_WIFI_UP;
        st->wifi_connecting = 0;
        if (sf->ssid[0])
            netrec_strcpy(st->ssid, sizeof(st->ssid), sf->ssid);
        else
            netrec_strcpy(st->ssid, sizeof(st->ssid), st->wifi_target_ssid);
        if (sf->ip[0])
            netrec_strcpy(st->ip, sizeof(st->ip), sf->ip);
        st->wifi_error[0] = '\0';
    } else if (strcmp(sf->state, "failed") == 0) {
        st->wifi_connecting = 0;
        st->wifi = NETREC_WIFI_FAIL;
        netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                      sf->error[0] ? sf->error : "连接失败");
    }
}

/* Extract "wifi-connect|ok|..." / "wifi-connect|fail|error=..." from stdout. */
static int wifi_parse_connect_out(netrec_state_t *st, const char *text,
                                  char *ip, size_t ipsz, char *err,
                                  size_t errsz)
{
    char *copy = strdup(text ? text : "");
    char *save = NULL;
    char *line;
    int result = 0;

    if (!copy)
        return 0;
    if (errsz)
        err[0] = '\0';
    if (ipsz)
        ip[0] = '\0';
    for (line = strtok_r(copy, "\n", &save); line;
         line = strtok_r(NULL, "\n", &save)) {
        char *fields[8] = { 0 };
        int nf, i;
        line = trim_ws(line);
        if (strncmp(line, "wifi-connect|", 13) != 0)
            continue;
        nf = split_pipe(line, fields, 8);
        if (nf >= 2 && strcmp(fields[1], "ok") == 0)
            result = 1;
        else if (nf >= 2 && strcmp(fields[1], "fail") == 0)
            result = -1;
        else
            continue;
        for (i = 2; i < nf; i++) {
            char *eq = strchr(fields[i], '=');
            if (!eq)
                continue;
            *eq = '\0';
            if (strcmp(fields[i], "ip") == 0 && ipsz)
                netrec_strcpy(ip, ipsz, eq + 1);
            else if (strcmp(fields[i], "error") == 0 && errsz)
                netrec_strcpy(err, errsz, eq + 1);
            else if (strcmp(fields[i], "ssid") == 0)
                netrec_strcpy(st->ssid, sizeof(st->ssid), eq + 1);
        }
    }
    free(copy);
    return result;
}

/* Finish/abandon the active Wi-Fi job (called from a single place so the
 * state machine cannot deadlock on a lost child). */
static void wifi_job_finish(netrec_backend_t *b, netrec_state_t *st,
                            int timed_out)
{
    shell_priv_t *p = (shell_priv_t *)b->priv;
    shell_wifi_t *w = &p->wifi;
    int kind = w->kind;
    char out[OUTBUF_SIZE];
    char err[160] = "";
    wifi_state_file_t sf;

    if (w->pid > 0)
        netrec_cmd_kill(w->pid);
    w->pid = -1;
    w->kind = WIFI_JOB_IDLE;
    out[0] = '\0';
    netrec_read_file(w->out_path, out, sizeof(out));

    switch (kind) {
    case WIFI_JOB_SCAN: {
        char scan_err[160] = "";
        int r = wifi_parse_scan(st, out, scan_err, sizeof(scan_err));
        st->wifi_scanning = 0;
        if (timed_out) {
            st->wifi_scan_failed = 1;
            st->wifi_scan_done = 1;
            netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                          "扫描超时：请检查 wlan0 / wpa_supplicant");
        } else if (r <= 0) {
            st->wifi_scan_failed = 1;
            st->wifi_scan_done = 1;
            netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                          scan_err[0] ? scan_err
                                      : "扫描失败：netrec-ctl.sh 未返回结果");
        } else {
            st->wifi_scan_failed = 0;
            st->wifi_scan_done = 1;
        }
        st->wifi_scan_seq++;
        break;
    }
    case WIFI_JOB_STATUS:
        if (!timed_out && wifi_parse_status(st, out)) {
            st->wifi_connecting = 0;
        }
        break;
    case WIFI_JOB_CONNECT: {
        char ip[48] = "";
        int r;
        if (wifi_read_state_file(p->run_dir, "wifi.state", &sf) == 0 &&
            (strcmp(sf.state, "connected") == 0 ||
             strcmp(sf.state, "failed") == 0)) {
            wifi_apply_connect_state(st, &sf);
            r = (st->wifi == NETREC_WIFI_UP) ? 1 : -1;
            if (r < 0 && st->wifi_error[0] == '\0')
                netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                              "连接失败");
        } else {
            r = wifi_parse_connect_out(st, out, ip, sizeof(ip), err,
                                       sizeof(err));
            if (r > 0 && strstr(out, "reboot=1")) {
                /* R28: a different SSID is saved and the recovery reboots to
                 * associate from the profile.  Keep the connecting spinner
                 * until the reboot replaces this process; do not start a
                 * status poll (it would race the reboot). */
                st->wifi = NETREC_WIFI_CONNECTING;
                st->wifi_connecting = 1;
                if (ip[0])
                    netrec_strcpy(st->ip, sizeof(st->ip), ip);
                st->wifi_error[0] = '\0';
                break;
            }
            st->wifi_connecting = 0;
            if (r > 0) {
                st->wifi = NETREC_WIFI_UP;
                netrec_strcpy(st->ssid, sizeof(st->ssid),
                              st->wifi_target_ssid);
                if (ip[0])
                    netrec_strcpy(st->ip, sizeof(st->ip), ip);
                st->wifi_error[0] = '\0';
            } else {
                st->wifi = NETREC_WIFI_FAIL;
                netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                              timed_out ? "连接超时：请检查密码或信号"
                                        : (err[0] ? err : "连接失败"));
            }
        }
        if (st->wifi == NETREC_WIFI_UP) {
            /* fill gateway/signal from the protocol's status command */
            wifi_job_start(b, WIFI_JOB_STATUS, NULL, NULL, NULL);
        }
        break;
    }
    case WIFI_JOB_DISCONNECT:
        st->wifi_connecting = 0;
        st->wifi = NETREC_WIFI_DOWN;
        st->ssid[0] = '\0';
        st->ip[0] = '\0';
        st->gateway[0] = '\0';
        st->wifi_signal = -1;
        st->wifi_error[0] = '\0';
        break;
    default:
        break;
    }
    /* Let an in-flight `status` result know that the Wi-Fi fields changed
     * after it started (R22 P1-13 async status guard). */
    p->wifi_epoch++;
    st->tick++;
}

static void wifi_job_poll(netrec_backend_t *b, netrec_state_t *st)
{
    shell_priv_t *p = (shell_priv_t *)b->priv;
    shell_wifi_t *w = &p->wifi;
    uint32_t now = netrec_now_ms();
    int exited = 0;
    wifi_state_file_t sf;

    if (w->kind == WIFI_JOB_IDLE)
        return;
    if (now - w->last_poll_ms < WIFI_POLL_INTERVAL_MS)
        return;
    w->last_poll_ms = now;

    if (w->pid > 0) {
        int code = 0;
        int r = netrec_cmd_poll(w->pid, &code);
        if (r == 1) {
            w->pid = -1;
            exited = 1;
        } else if (r < 0) {
            w->pid = -1;
            exited = 1;
        }
    } else {
        exited = 1;
    }

    switch (w->kind) {
    case WIFI_JOB_SCAN:
        if (wifi_read_state_file(p->run_dir, "wifi.scan.state", &sf) == 0) {
            netrec_strcpy(w->state, sizeof(w->state), sf.state);
            if (strcmp(sf.state, "done") == 0 ||
                strcmp(sf.state, "failed") == 0) {
                if (sf.error[0])
                    netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                                  sf.error);
                if (strcmp(sf.state, "failed") == 0)
                    st->wifi_scan_failed = 1;
                wifi_job_finish(b, st, 0);
                return;
            }
        }
        if (exited && (w->kind != WIFI_JOB_IDLE) &&
            (now - w->started_ms) >= 300)
            wifi_job_finish(b, st, 0);
        break;
    case WIFI_JOB_CONNECT:
        if (wifi_read_state_file(p->run_dir, "wifi.state", &sf) == 0) {
            netrec_strcpy(w->state, sizeof(w->state), sf.state);
            if (strcmp(sf.state, "connected") == 0 ||
                strcmp(sf.state, "failed") == 0) {
                wifi_job_finish(b, st, 0);
                return;
            }
            wifi_apply_connect_state(st, &sf);
            st->tick++;
        }
        if (exited && (now - w->started_ms) >= 300)
            wifi_job_finish(b, st, 0);
        break;
    case WIFI_JOB_STATUS:
    case WIFI_JOB_DISCONNECT:
        if (exited)
            wifi_job_finish(b, st, 0);
        break;
    default:
        break;
    }

    if (w->kind != WIFI_JOB_IDLE &&
        now - w->started_ms >= wifi_job_timeout(w->kind))
        wifi_job_finish(b, st, 1);
}

/* Snapshot of the connection fields the async job owns; the periodic
 * `status` command must not clobber them mid-transition. */
typedef struct {
    netrec_wifi_t wifi;
    int  connecting;
    int  signal;
    char ssid[64];
    char ip[48];
    char gateway[48];
    char error[160];
} wifi_guard_t;

static void wifi_guard_save(const netrec_state_t *st, wifi_guard_t *g)
{
    g->wifi = st->wifi;
    g->connecting = st->wifi_connecting;
    g->signal = st->wifi_signal;
    netrec_strcpy(g->ssid, sizeof(g->ssid), st->ssid);
    netrec_strcpy(g->ip, sizeof(g->ip), st->ip);
    netrec_strcpy(g->gateway, sizeof(g->gateway), st->gateway);
    netrec_strcpy(g->error, sizeof(g->error), st->wifi_error);
}

static void wifi_guard_restore(netrec_state_t *st, const wifi_guard_t *g)
{
    st->wifi = g->wifi;
    st->wifi_connecting = g->connecting;
    st->wifi_signal = g->signal;
    netrec_strcpy(st->ssid, sizeof(st->ssid), g->ssid);
    netrec_strcpy(st->ip, sizeof(st->ip), g->ip);
    netrec_strcpy(st->gateway, sizeof(st->gateway), g->gateway);
    netrec_strcpy(st->wifi_error, sizeof(st->wifi_error), g->error);
}

/* ---------- periodic ctl jobs: async (R22 P1-13) -------------------------
 *
 * Every periodic refresh (status / images / log-tail / scan-images /
 * flash-status) is a child process started with netrec_cmd_start(): its
 * stdout goes to $RUN/gui-<cmd>.out and backend_shell_poll() reaps it with
 * waitpid(WNOHANG) + reads the file.  A single call to backend_shell_poll()
 * therefore never waits for a script; on the host a status call that sleeps
 * 600 ms used to freeze the LVGL loop for >1.7 s and now costs a few ms.
 *
 * Jobs on the general queue are serialized (status > log-tail > images /
 * scan-images) so concurrent ctl instances never race on $RUN/md5.cache;
 * flash-status has its own slot so 300 ms progress polling is not held up by
 * a slow status/images call.  Each job has a hard deadline; on expiry the
 * child is SIGKILLed and the last good state is kept.
 */

static const char *ctl_job_cmd(int kind)
{
    switch (kind) {
    case CTL_JOB_STATUS: return "status";
    case CTL_JOB_IMAGES: return "images";
    case CTL_JOB_LOG:    return "log-tail";
    case CTL_JOB_FLASH:  return "flash-status";
    case CTL_JOB_SCAN:   return "scan-images";
    default:             return NULL;
    }
}

static uint32_t ctl_job_timeout(int kind)
{
    switch (kind) {
    case CTL_JOB_IMAGES: return CTL_IMAGES_TIMEOUT_MS;
    case CTL_JOB_LOG:    return CTL_LOG_TIMEOUT_MS;
    case CTL_JOB_FLASH:  return CTL_FLASH_TIMEOUT_MS;
    case CTL_JOB_SCAN:   return CTL_SCAN_TIMEOUT_MS;
    default:             return CTL_STATUS_TIMEOUT_MS;
    }
}

static int ctl_due(uint32_t now, uint32_t last, uint32_t interval)
{
    return last == 0 || (uint32_t)(now - last) >= interval;
}

static int ctl_job_start(netrec_backend_t *b, shell_priv_t *p,
                         shell_ctl_job_t *job, int kind)
{
    const char *cmd = ctl_job_cmd(kind);
    char *argv[5];
    int n = 0;

    if (b->ctl[0] == '\0' || !cmd)
        return -1;
    mkdir(p->run_dir, 0755);
    snprintf(job->out_path, sizeof(job->out_path), "%s/gui-%s.out",
             p->run_dir, cmd);
    argv[n++] = b->ctl;
    argv[n++] = (char *)cmd;
    if (kind == CTL_JOB_LOG)
        argv[n++] = (char *)"16";
    argv[n] = NULL;

    job->kind = kind;
    job->timeout_ms = ctl_job_timeout(kind);
    job->started_ms = netrec_now_ms();
    job->last_poll_ms = 0;
    job->wifi_epoch = p->wifi_epoch;
    job->pid = -1;
    if (netrec_cmd_start((const char *const *)argv, job->out_path,
                         p->run_dir, &job->pid) != 0) {
        job->kind = CTL_JOB_IDLE;
        job->pid = -1;
        return -1;
    }
    return 0;
}

static void ctl_job_cancel(shell_ctl_job_t *job)
{
    if (job->pid > 0)
        netrec_cmd_kill(job->pid);
    job->pid = -1;
    job->kind = CTL_JOB_IDLE;
}

/* Non-blocking reap.  Returns 1 once the job finished/timed out (*rc_out =
 * child exit code or NETREC_CMD_*), 0 while it is still running. */
static int ctl_job_poll_job(shell_ctl_job_t *job, int *rc_out)
{
    uint32_t now = netrec_now_ms();
    int code = 0;

    if (job->kind == CTL_JOB_IDLE)
        return 0;
    if (now - job->last_poll_ms < CTL_JOB_POLL_MS)
        return 0;
    job->last_poll_ms = now;

    if (job->pid > 0) {
        int r = netrec_cmd_poll(job->pid, &code);
        if (r == 0) {
            if (now - job->started_ms < job->timeout_ms)
                return 0;
            netrec_cmd_kill(job->pid);
            code = NETREC_CMD_TIMEOUT;
        } else if (r < 0) {
            code = NETREC_CMD_ERR;
        }
        job->pid = -1;
    } else {
        code = NETREC_CMD_ERR;
    }
    job->kind = CTL_JOB_IDLE;
    if (rc_out)
        *rc_out = code;
    return 1;
}

/* Parse a `status` snapshot without letting a result computed before a
 * Wi-Fi transition clobber the newer connection state (R18 guard, updated
 * for the async status job: compare epochs as well as the active job). */
static void apply_ctl_status(netrec_backend_t *b, netrec_state_t *st,
                             const char *text, uint32_t start_epoch)
{
    shell_priv_t *p = (shell_priv_t *)b->priv;
    wifi_guard_t guard;
    int guarded = (p->wifi.kind == WIFI_JOB_CONNECT ||
                   p->wifi.kind == WIFI_JOB_DISCONNECT ||
                   p->wifi.kind == WIFI_JOB_STATUS ||
                   p->wifi_epoch != start_epoch);

    if (guarded)
        wifi_guard_save(st, &guard);
    parse_kv_into(st, text);
    if (guarded)
        wifi_guard_restore(st, &guard);
}

static void ctl_jobs_poll(netrec_backend_t *b, netrec_state_t *st)
{
    shell_priv_t *p = (shell_priv_t *)b->priv;
    char *out = p->scratch;
    uint32_t now = netrec_now_ms();

    /* --- flash-status: dedicated slot, 300 ms interval while flashing --- */
    if (p->flash.kind != CTL_JOB_IDLE) {
        int rc = 0;
        if (ctl_job_poll_job(&p->flash, &rc)) {
            if (rc == 0) {
                out[0] = '\0';
                netrec_read_file(p->flash.out_path, out, OUTBUF_SIZE);
                apply_flash_status(st, out);
                if (st->flash == NETREC_FLASH_IDLE)
                    p->flash_active = 0;
            }
            b->last_flash_ms = now;
        }
    }
    if (p->flash_active && p->flash.kind == CTL_JOB_IDLE &&
        ctl_due(now, b->last_flash_ms, CTL_FLASH_INTERVAL_MS)) {
        if (ctl_job_start(b, p, &p->flash, CTL_JOB_FLASH) != 0)
            b->last_flash_ms = now;
    }

    /* --- serialized general queue: status > log-tail > images/scan ----- */
    if (p->ctl.kind != CTL_JOB_IDLE) {
        int kind = p->ctl.kind;
        uint32_t epoch = p->ctl.wifi_epoch;
        int rc = 0;
        if (ctl_job_poll_job(&p->ctl, &rc)) {
            out[0] = '\0';
            if (rc == 0)
                netrec_read_file(p->ctl.out_path, out, OUTBUF_SIZE);
            switch (kind) {
            case CTL_JOB_STATUS:
                if (rc == 0) {
                    apply_ctl_status(b, st, out, epoch);
                    p->ctl_ok = 1;
                } else {
                    p->ctl_ok = 0;
                }
                b->last_status_ms = now;
                break;
            case CTL_JOB_IMAGES:
                if (rc == 0)
                    parse_images(st, out);
                b->last_images_ms = now;
                break;
            case CTL_JOB_LOG:
                if (rc == 0)
                    netrec_strcpy(st->log_tail, sizeof(st->log_tail), out);
                b->last_log_ms = now;
                break;
            case CTL_JOB_SCAN:
                b->last_images_ms = now;
                if (rc == 0) {
                    if (out[0] != '\0')
                        parse_images(st, out);
                    else
                        b->last_images_ms = 0; /* old ctl prints no listing */
                    st->action_error[0] = '\0';
                } else {
                    netrec_strcpy(st->action_error, sizeof(st->action_error),
                                  rc == NETREC_CMD_TIMEOUT
                                      ? "重新扫描超时"
                                      : "重新扫描失败");
                }
                st->scanning = 0;
                p->scan_pending = 0;
                st->tick++;
                break;
            default:
                break;
            }
            if (kind == CTL_JOB_STATUS) {
                p->got_status = 1;
                p->initial_pending =
                    !(p->got_status && p->got_images);
            } else if (kind == CTL_JOB_IMAGES) {
                p->got_images = 1;
                p->initial_pending =
                    !(p->got_status && p->got_images);
            }
        }
    }

    if (p->ctl.kind == CTL_JOB_IDLE) {
        int next = CTL_JOB_IDLE;
        if (p->scan_pending)
            next = CTL_JOB_SCAN;
        else if (ctl_due(now, b->last_status_ms, CTL_STATUS_INTERVAL_MS))
            next = CTL_JOB_STATUS;
        else if (ctl_due(now, b->last_log_ms, CTL_LOG_INTERVAL_MS))
            next = CTL_JOB_LOG;
        else if (ctl_due(now, b->last_images_ms, CTL_IMAGES_INTERVAL_MS))
            next = CTL_JOB_IMAGES;
        if (next != CTL_JOB_IDLE &&
            ctl_job_start(b, p, &p->ctl, next) != 0) {
            if (next == CTL_JOB_STATUS) {
                b->last_status_ms = now;
                p->got_status = 1;
                p->initial_pending = !(p->got_status && p->got_images);
            } else if (next == CTL_JOB_LOG) {
                b->last_log_ms = now;
            } else if (next == CTL_JOB_IMAGES) {
                b->last_images_ms = now;
                p->got_images = 1;
                p->initial_pending = !(p->got_status && p->got_images);
            } else if (next == CTL_JOB_SCAN) {
                p->scan_pending = 0;
                st->scanning = 0;
                netrec_strcpy(st->action_error, sizeof(st->action_error),
                              "无法启动重新扫描");
                st->tick++;
            }
        }
    }
}

int backend_shell_quiescent(netrec_backend_t *b)
{
    shell_priv_t *p = (shell_priv_t *)b->priv;

    if (!b || !p || !p->initialized)
        return 0;
    return !p->initial_pending && !p->scan_pending &&
           p->ctl.kind == CTL_JOB_IDLE && p->flash.kind == CTL_JOB_IDLE &&
           p->wifi.kind == WIFI_JOB_IDLE;
}

/* ---------- polling ------------------------------------------------------ */

void backend_shell_init(netrec_backend_t *b, netrec_state_t *st)
{
    shell_priv_t *p = (shell_priv_t *)b->priv;
    const char *env;

    memset(p, 0, sizeof(*p));
    p->wifi.kind = WIFI_JOB_IDLE;
    p->wifi.pid = -1;
    p->ctl.kind = CTL_JOB_IDLE;
    p->ctl.pid = -1;
    p->flash.kind = CTL_JOB_IDLE;
    p->flash.pid = -1;
    env = getenv("NETREC_RUN");
    netrec_strcpy(p->run_dir, sizeof(p->run_dir),
                  (env && env[0]) ? env : "/tmp/netrec");
    mkdir(p->run_dir, 0755);
    netrec_state_init(st);
    netrec_strcpy(st->mode, sizeof(st->mode), "recovery");
    netrec_strcpy(st->device, sizeof(st->device), "Xiaomi Mi 6 (sagit)");
    netrec_strcpy(st->iface, sizeof(st->iface), "wlan0");
    netrec_strcpy(st->backend_name, sizeof(st->backend_name), "shell");
    st->wifi = NETREC_WIFI_UNKNOWN;
    st->image_selected = -1;
    st->flash = NETREC_FLASH_IDLE;

    if (b->ctl[0] == '\0') {
        const char *found = find_default_ctl();
        if (found)
            netrec_strcpy(b->ctl, sizeof(b->ctl), found);
    }
    if (b->ctl[0] == '\0') {
        netrec_strcpy(st->log_tail, sizeof(st->log_tail),
                      "[gui] netrec-ctl.sh not found; starting in degraded mode\n"
                      "[gui] pass --ctl /path/to/netrec-ctl.sh, or install it to\n"
                      "[gui] /usr/share/netrec/netrec-ctl.sh\n");
        p->initial_pending = 0;
        return;
    }
    /* R22 P1-13: never run ctl synchronously from init().  The first
     * status+images snapshot is scheduled as async jobs by the poll loop, so
     * the UI can paint its first frame immediately; backend_quiescent()
     * reports when that snapshot has landed (used by --dump-state/tests). */
    b->last_status_ms = 0;
    b->last_images_ms = 0;
    b->last_log_ms = 0;
    b->last_flash_ms = 0;
    p->initial_pending = 1;
    p->got_status = 0;
    p->got_images = 0;
    st->tick++;
}

void backend_shell_poll(netrec_backend_t *b, netrec_state_t *st)
{
    shell_priv_t *p = (shell_priv_t *)b->priv;

    if (!p->initialized) {
        backend_shell_init(b, st);
        p->initialized = 1;
        return;
    }
    if (b->ctl[0] == '\0')
        return;

    /* progress the Wi-Fi scan/connect/status job (non-blocking) */
    wifi_job_poll(b, st);

    /* progress/reap the async status/images/log/flash-status jobs (R22) */
    ctl_jobs_poll(b, st);
}

/* ---------- actions ------------------------------------------------------ */

/* Split "ssid\tsecurity\tpsk" (psk optional) into NUL-terminated fields. */
static int copy_field(const char *s, size_t n, char *dst, size_t dstsz)
{
    if (!dst || dstsz == 0)
        return -1;
    if (n >= dstsz)
        n = dstsz - 1;
    memcpy(dst, s, n);
    dst[n] = '\0';
    return 0;
}

static int wifi_parse_connect_arg(const char *arg, char *ssid, size_t ssz,
                                  char *sec, size_t secsz, char *psk,
                                  size_t psz)
{
    const char *p, *t;
    if (!arg || !arg[0] || !ssid || !sec)
        return -1;
    ssid[0] = '\0';
    sec[0] = '\0';
    if (psk && psz)
        psk[0] = '\0';
    p = arg;
    t = strchr(p, '\t');
    if (!t)
        return -1;
    copy_field(p, (size_t)(t - p), ssid, ssz);
    p = t + 1;
    t = strchr(p, '\t');
    if (t) {
        copy_field(p, (size_t)(t - p), sec, secsz);
        p = t + 1;
        if (psk && psz)
            copy_field(p, strlen(p), psk, psz);
    } else {
        copy_field(p, strlen(p), sec, secsz);
    }
    if (sec[0] == '\0')
        netrec_strcpy(sec, secsz, "OPEN");
    return ssid[0] ? 0 : -1;
}

/* key=value fields an action's stdout may carry (R22 P1-12): the ctl script
 * now prints its error= text on failed flash-start / reboot / rollback, so the
 * GUI can show the real reason instead of a bare exit code. */
typedef struct {
    char state[24];
    char error[160];
    char image[NETREC_STR_LEN];
    char rollback_msg[160];
    int  rollback_running;
    int  rollback_done;
    int  have_rollback;
} ctl_reply_t;

static int ctl_reply_kv_cb(const char *k, const char *v, void *ud)
{
    ctl_reply_t *r = (ctl_reply_t *)ud;

    if (strcmp(k, "state") == 0 || strcmp(k, "flash") == 0)
        netrec_strcpy(r->state, sizeof(r->state), v);
    else if (strcmp(k, "error") == 0 || strcmp(k, "flash_error") == 0)
        netrec_strcpy(r->error, sizeof(r->error), v);
    else if (strcmp(k, "image") == 0 || strcmp(k, "flash_image") == 0)
        netrec_strcpy(r->image, sizeof(r->image), v);
    else if (strcmp(k, "rollback_msg") == 0)
        netrec_strcpy(r->rollback_msg, sizeof(r->rollback_msg), v);
    else if (strcmp(k, "rollback_running") == 0) {
        r->rollback_running = atoi(v);
        r->have_rollback = 1;
    } else if (strcmp(k, "rollback_done") == 0) {
        r->rollback_done = atoi(v);
        r->have_rollback = 1;
    }
    return 0;
}

static void ctl_reply_parse(const char *text, ctl_reply_t *r)
{
    memset(r, 0, sizeof(*r));
    netrec_parse_kv(text, ctl_reply_kv_cb, r);
}

/* Turn a netrec_cmd_capture() result into a user-visible message: prefer the
 * ctl's own error= text, otherwise map the transport error / exit code. */
static void action_error_text(int rc, const char *ctl_err, const char *what,
                              char *buf, size_t bufsz)
{
    if (!buf || bufsz == 0)
        return;
    if (ctl_err && ctl_err[0]) {
        netrec_strcpy(buf, bufsz, ctl_err);
    } else if (rc == NETREC_CMD_TIMEOUT) {
        snprintf(buf, bufsz, "%s超时", what);
    } else if (rc == NETREC_CMD_OVERFLOW) {
        snprintf(buf, bufsz, "%s失败（输出过长）", what);
    } else if (rc < 0) {
        snprintf(buf, bufsz, "%s失败：netrec-ctl.sh 不可用", what);
    } else {
        snprintf(buf, bufsz, "%s失败（rc=%d）", what, rc);
    }
}

static int action_run_out(netrec_backend_t *b, const char *cmd, const char *arg,
                          int timeout_ms, char *out, size_t outsz)
{
    shell_priv_t *p = (shell_priv_t *)b->priv;
    if (!out || outsz == 0)
        return NETREC_CMD_ERR;
    out[0] = '\0';
    if (b->ctl[0] == '\0')
        return NETREC_CMD_ERR;
    snprintf(p->last_cmd, sizeof(p->last_cmd), "%s %s %s", b->ctl, cmd,
             arg ? arg : "");
    return run_cmd(b, out, outsz, timeout_ms, cmd, arg);
}

static int action_run(netrec_backend_t *b, const char *cmd, const char *arg,
                      int timeout_ms)
{
    char out[4096];
    return action_run_out(b, cmd, arg, timeout_ms, out, sizeof(out));
}

static int reboot_action(netrec_backend_t *b, netrec_state_t *st,
                         const char *target)
{
    char reply[1024];
    ctl_reply_t r;
    int rc = action_run_out(b, "reboot", target, 8000, reply, sizeof(reply));

    if (rc == 0)
        return 0;
    ctl_reply_parse(reply, &r);
    if (r.error[0]) {
        netrec_strcpy(st->action_error, sizeof(st->action_error), r.error);
    } else {
        action_error_text(rc, NULL,
                          strcmp(target, "recovery") == 0
                              ? "重启到 Recovery"
                              : "重启到系统",
                          st->action_error, sizeof(st->action_error));
    }
    st->tick++;
    return rc;
}

int backend_shell_action(netrec_backend_t *b, netrec_state_t *st,
                         netrec_action_t act, const char *arg)
{
    shell_priv_t *p = (shell_priv_t *)b->priv;
    char path[NETREC_PATH_LEN];
    char reply[4096];
    int rc;

    /* every new action clears the previous failure banner (R22 P1-12) */
    st->action_error[0] = '\0';

    switch (act) {
    case NETREC_ACT_REFRESH:
        b->last_status_ms = 0;
        b->last_images_ms = 0;
        b->last_log_ms = 0;
        st->tick++;
        return 0;
    case NETREC_ACT_RESCAN:
        /* R22 P1-13: md5 re-scan runs as an async ctl job, so a 30 s scan no
         * longer freezes the UI; st->scanning drives the "扫描中…" label. */
        if (st->scanning || p->scan_pending)
            return 0;
        if (b->ctl[0] == '\0') {
            netrec_strcpy(st->action_error, sizeof(st->action_error),
                          "无法启动重新扫描");
            st->tick++;
            return -1;
        }
        st->scanning = 1;
        p->scan_pending = 1;
        st->tick++;
        return 0;
    case NETREC_ACT_WIFI_RECONNECT:
        rc = action_run(b, "wifi-reconnect", NULL, 8000);
        if (rc != 0) {
            action_error_text(rc, NULL, "重连 Wi-Fi ", st->action_error,
                              sizeof(st->action_error));
            st->tick++;
        }
        return rc;
    case NETREC_ACT_WIFI_SCAN:
        if (st->wifi_scanning || p->wifi.kind == WIFI_JOB_SCAN)
            return 0; /* already scanning: ignore the double tap */
        if (p->wifi.kind == WIFI_JOB_CONNECT ||
            p->wifi.kind == WIFI_JOB_DISCONNECT)
            return -1;
        p->wifi_epoch++;
        st->wifi_scanning = 1;
        st->wifi_scan_done = 0;
        st->wifi_scan_failed = 0;
        st->wifi_error[0] = '\0';
        st->wifi_scan_count = 0;
        st->tick++;
        if (wifi_job_start(b, WIFI_JOB_SCAN, NULL, NULL, NULL) != 0) {
            st->wifi_scanning = 0;
            st->wifi_scan_failed = 1;
            st->wifi_scan_done = 1;
            netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                          "无法启动扫描：netrec-ctl.sh 不可用");
            return -1;
        }
        return 0;
    case NETREC_ACT_WIFI_STATUS:
        if (p->wifi.kind == WIFI_JOB_CONNECT ||
            p->wifi.kind == WIFI_JOB_SCAN ||
            p->wifi.kind == WIFI_JOB_DISCONNECT)
            return 0;
        p->wifi_epoch++;
        return wifi_job_start(b, WIFI_JOB_STATUS, NULL, NULL, NULL);
    case NETREC_ACT_WIFI_CONNECT: {
        char ssid[64], sec[16], psk[128];
        if (wifi_parse_connect_arg(arg, ssid, sizeof(ssid), sec, sizeof(sec),
                                   psk, sizeof(psk)) != 0)
            return -1;
        p->wifi_epoch++;
        netrec_strcpy(st->wifi_target_ssid, sizeof(st->wifi_target_ssid), ssid);
        st->wifi = NETREC_WIFI_CONNECTING;
        st->wifi_connecting = 1;
        st->wifi_error[0] = '\0';
        st->tick++;
        if (wifi_job_start(b, WIFI_JOB_CONNECT, ssid, sec,
                           psk[0] ? psk : NULL) != 0) {
            st->wifi_connecting = 0;
            st->wifi = NETREC_WIFI_FAIL;
            netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                          "无法启动连接：netrec-ctl.sh 不可用");
            return -1;
        }
        return 0;
    }
    case NETREC_ACT_WIFI_DISCONNECT:
        p->wifi_epoch++;
        st->wifi_connecting = 0;
        st->wifi_scanning = 0;
        st->wifi = NETREC_WIFI_DOWN;
        st->ssid[0] = '\0';
        st->ip[0] = '\0';
        st->gateway[0] = '\0';
        st->wifi_signal = -1;
        st->tick++;
        return wifi_job_start(b, WIFI_JOB_DISCONNECT, NULL, NULL, NULL);
    case NETREC_ACT_SSH_START:
        rc = action_run(b, "ssh-start", NULL, 8000);
        if (rc != 0) {
            action_error_text(rc, NULL, "SSH 启动", st->action_error,
                              sizeof(st->action_error));
            st->tick++;
        }
        return rc;
    case NETREC_ACT_ADB_START:
        rc = action_run(b, "adb-start", NULL, 8000);
        if (rc != 0) {
            action_error_text(rc, NULL, "ADB 启动", st->action_error,
                              sizeof(st->action_error));
            st->tick++;
        }
        return rc;
    case NETREC_ACT_SELECT_IMAGE:
        if (arg) {
            for (int i = 0; i < st->image_count; i++) {
                if (strcmp(st->images[i].path, arg) == 0 ||
                    strcmp(st->images[i].name, arg) == 0) {
                    st->image_selected = i;
                    st->tick++;
                    return 0;
                }
            }
        }
        return -1;
    case NETREC_ACT_FLASH_ARM:
        if (st->image_selected < 0 || st->image_selected >= st->image_count)
            return -1;
        st->flash = NETREC_FLASH_ARMED;
        netrec_strcpy(st->flash_image, sizeof(st->flash_image),
                      st->images[st->image_selected].name);
        st->flash_total = st->images[st->image_selected].size;
        st->flash_written = 0;
        st->flash_percent = 0;
        st->flash_eta_s = -1;
        st->flash_error[0] = '\0';
        netrec_strcpy(st->flash_msg, sizeof(st->flash_msg),
                      "已确认镜像与目标分区，等待开始");
        st->tick++;
        return 0;
    case NETREC_ACT_FLASH_START: {
        ctl_reply_t r;
        if (st->image_selected < 0 || st->image_selected >= st->image_count)
            return -1;
        netrec_strcpy(path, sizeof(path), st->images[st->image_selected].path);
        /* R22 P1-12: a non-zero rc means the write never started; do not
         * switch the page to "写入中" — surface the ctl error instead. */
        rc = action_run_out(b, "flash-start", path, 8000, reply,
                            sizeof(reply));
        if (rc != 0) {
            ctl_reply_parse(reply, &r);
            ctl_job_cancel(&p->flash);
            p->flash_active = 0;
            st->flash = NETREC_FLASH_ERROR;
            st->flash_percent = 0;
            st->flash_written = 0;
            st->flash_eta_s = -1;
            st->flash_msg[0] = '\0';
            if (r.image[0])
                netrec_strcpy(st->flash_image, sizeof(st->flash_image),
                              r.image);
            action_error_text(rc, r.error, "刷写启动", st->flash_error,
                              sizeof(st->flash_error));
            st->tick++;
            return rc;
        }
        if (st->flash_image[0] == '\0')
            netrec_strcpy(st->flash_image, sizeof(st->flash_image),
                          st->images[st->image_selected].name);
        st->flash = NETREC_FLASH_RUNNING;
        st->flash_percent = 0;
        st->flash_written = 0;
        st->flash_eta_s = -1;
        st->flash_error[0] = '\0';
        st->flash_msg[0] = '\0';
        p->flash_active = 1;
        b->last_flash_ms = 0;
        st->tick++;
        return 0;
    }
    case NETREC_ACT_FLASH_CANCEL: {
        ctl_reply_t r;
        /* R22 P1-8: abort must update st->flash immediately (and stop the
         * progress poll), so the page leaves "写入中" on the very next frame. */
        rc = action_run_out(b, "flash-cancel", NULL, 5000, reply,
                            sizeof(reply));
        ctl_reply_parse(reply, &r);
        ctl_job_cancel(&p->flash);
        p->flash_active = 0;
        st->flash_eta_s = -1;
        if (rc != 0) {
            st->flash = NETREC_FLASH_ERROR;
            action_error_text(rc, r.error, "中止", st->flash_error,
                              sizeof(st->flash_error));
            st->tick++;
            return rc;
        }
        if (r.state[0]) {
            apply_flash_status(st, reply);
            if (st->flash == NETREC_FLASH_RUNNING)
                st->flash = NETREC_FLASH_CANCELLED;
        } else {
            st->flash = NETREC_FLASH_CANCELLED;
        }
        st->flash_error[0] = '\0';
        st->flash_eta_s = -1;
        if (st->flash_msg[0] == '\0')
            netrec_strcpy(st->flash_msg, sizeof(st->flash_msg), "已中止");
        st->tick++;
        return 0;
    }
    case NETREC_ACT_FLASH_DISMISS:
        rc = action_run_out(b, "flash-clear", NULL, 5000, reply,
                            sizeof(reply));
        ctl_job_cancel(&p->flash);
        p->flash_active = 0;
        st->flash = NETREC_FLASH_IDLE;
        st->flash_percent = 0;
        st->flash_written = 0;
        st->flash_total = 0;
        st->flash_image[0] = '\0';
        st->flash_msg[0] = '\0';
        st->flash_error[0] = '\0';
        st->flash_eta_s = -1;
        st->tick++;
        if (rc != 0) {
            action_error_text(rc, NULL, "操作", st->action_error,
                              sizeof(st->action_error));
            return rc;
        }
        return 0;
    case NETREC_ACT_ROLLBACK_START: {
        ctl_reply_t r;
        rc = action_run_out(b, "rollback-start", NULL, 8000, reply,
                            sizeof(reply));
        ctl_reply_parse(reply, &r);
        if (rc != 0) {
            st->rollback_running = 0;
            st->rollback_done = 1;
            if (r.rollback_msg[0])
                netrec_strcpy(st->rollback_msg, sizeof(st->rollback_msg),
                              r.rollback_msg);
            else
                action_error_text(rc, NULL, "回滚启动", st->rollback_msg,
                                  sizeof(st->rollback_msg));
            action_error_text(rc, r.error, "回滚启动", st->action_error,
                              sizeof(st->action_error));
            st->tick++;
            return rc;
        }
        if (r.have_rollback) {
            st->rollback_running = r.rollback_running;
            st->rollback_done = r.rollback_done;
        }
        if (r.rollback_msg[0]) {
            netrec_strcpy(st->rollback_msg, sizeof(st->rollback_msg),
                          r.rollback_msg);
        }
        st->tick++;
        return 0;
    }
    case NETREC_ACT_REBOOT_SYSTEM:
        return reboot_action(b, st, "system");
    case NETREC_ACT_REBOOT_RECOVERY:
        return reboot_action(b, st, "recovery");
    default:
        return -1;
    }
}

netrec_backend_t *backend_create_shell(int argc, char **argv)
{
    netrec_backend_t *b;
    int i;

    b = (netrec_backend_t *)calloc(1, sizeof(*b));
    if (!b)
        return NULL;
    b->kind = BE_SHELL;
    b->priv = calloc(1, sizeof(shell_priv_t));
    if (!b->priv) {
        free(b);
        return NULL;
    }
    for (i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--ctl") == 0 && i + 1 < argc) {
            netrec_strcpy(b->ctl, sizeof(b->ctl), argv[++i]);
        } else if (strcmp(argv[i], "--images-dir") == 0 && i + 1 < argc) {
            netrec_strcpy(b->images_dir, sizeof(b->images_dir), argv[++i]);
        }
    }
    return b;
}
