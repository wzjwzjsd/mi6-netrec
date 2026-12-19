/*
 * backend_shell.c — device backend: drives scripts/netrec-ctl.sh asynchronously.
 *
 * All ctl invocations are started with netrec_cmd_start() (stdout -> file
 * under $NETREC_RUN) and reaped from backend_shell_poll(), so the LVGL loop
 * never blocks on slow commands.  Operation progress is read directly from
 * the ctl state files ($RUN/flash.state, backup.state, restore.state).
 */
#include "backend_internal.h"
#include "backend_util.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define OUTBUF_SIZE (32 * 1024)
#define MAX_JOBS 10

enum {
    JOB_STATUS = 1, JOB_IMAGES, JOB_BACKUPS, JOB_PREFS, JOB_LOG, JOB_DMESG,
    JOB_IMAGE_CHECK, JOB_IMAGE_DELETE,
    JOB_FLASH_START, JOB_FLASH_CANCEL, JOB_FLASH_CLEAR,
    JOB_BACKUP_START, JOB_BACKUP_CANCEL, JOB_BACKUP_DELETE,
    JOB_RESTORE_CHECK, JOB_RESTORE_START, JOB_RESTORE_CANCEL,
    JOB_ROLLBACK, JOB_REBOOT,
    JOB_WIFI_SCAN, JOB_WIFI_CONNECT, JOB_WIFI_DISCONNECT, JOB_WIFI_STATUS,
    JOB_PREFS_SET
};

typedef struct {
    int      active;
    int      kind;
    int      pid;
    uint32_t started_ms;
    uint32_t timeout_ms;
    char     out_path[NETREC_PATH_LEN];
    char     tag[128];
} shell_job_t;

typedef struct {
    int      initialized;
    int      ctl_ok;
    char     run_dir[NETREC_PATH_LEN];
    char     scratch[OUTBUF_SIZE];
    shell_job_t jobs[MAX_JOBS];
    uint32_t last_status_ms, last_images_ms, last_backups_ms;
    uint32_t last_prefs_ms, last_log_ms;
    int      got_status, got_images, got_backups, got_prefs;
    uint32_t flash_start_ms, restore_start_ms;
    char     pending_ssid[64];
    char     prev_theme[8], prev_lang[8];
    char     log_id[24];
    int      wifi_action_busy;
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

/* ---------- tiny parsers ------------------------------------------------- */

static int kv_get(const char *text, const char *key, char *out, size_t outsz)
{
    if (!text || !key || !out || outsz == 0)
        return 0;
    out[0] = '\0';
    size_t klen = strlen(key);
    const char *s = text;
    while (*s) {
        const char *e = strchr(s, '\n');
        size_t len = e ? (size_t)(e - s) : strlen(s);
        while (len > 0 && (s[len - 1] == '\r' || s[len - 1] == ' '))
            len--;
        if (len > klen && strncmp(s, key, klen) == 0 && s[klen] == '=') {
            size_t vlen = len - klen - 1;
            if (vlen >= outsz)
                vlen = outsz - 1;
            memcpy(out, s + klen + 1, vlen);
            out[vlen] = '\0';
            return 1;
        }
        if (!e)
            break;
        s = e + 1;
    }
    return 0;
}

static int kv_get_int(const char *text, const char *key, int def)
{
    char buf[64];
    if (!kv_get(text, key, buf, sizeof(buf)) || !buf[0])
        return def;
    return atoi(buf);
}

static uint64_t kv_get_u64(const char *text, const char *key, uint64_t def)
{
    char buf[64];
    if (!kv_get(text, key, buf, sizeof(buf)) || !buf[0])
        return def;
    return strtoull(buf, NULL, 10);
}

static double kv_get_double(const char *text, const char *key, double def)
{
    char buf[64];
    if (!kv_get(text, key, buf, sizeof(buf)) || !buf[0])
        return def;
    return strtod(buf, NULL);
}

static const char *next_line(const char **pp, char *line, size_t n)
{
    const char *s = *pp;
    if (!s || !*s)
        return NULL;
    const char *e = strchr(s, '\n');
    size_t len = e ? (size_t)(e - s) : strlen(s);
    if (len >= n)
        len = n - 1;
    memcpy(line, s, len);
    line[len] = '\0';
    while (len > 0 && (line[len - 1] == '\r' || line[len - 1] == ' '))
        line[--len] = '\0';
    *pp = e ? e + 1 : s + strlen(s);
    return line;
}

static void split_pipes(char *line, char **fields, int max)
{
    int n = 0;
    char *s = line;
    while (n < max) {
        fields[n++] = s;
        char *p = strchr(s, '|');
        if (!p)
            break;
        *p = '\0';
        s = p + 1;
    }
}

static void set_action_err(netrec_state_t *st, const char *token,
                           const char *fallback)
{
    netrec_strcpy(st->action_error_token, sizeof(st->action_error_token),
                  token ? token : "");
    netrec_strcpy(st->action_error, sizeof(st->action_error),
                  netrec_err_text(token, fallback));
}

static int parse_lock_busy(netrec_state_t *st, const char *out)
{
    char tok[48], msg[160], lock[24], owner[16], op[24], opid[32];
    if (!kv_get(out, "error", tok, sizeof(tok)) || strcmp(tok, "lock-busy") != 0)
        return 0;
    kv_get(out, "lock", lock, sizeof(lock));
    if (!lock[0])
        kv_get(out, "lock_op", lock, sizeof(lock));
    kv_get(out, "owner", owner, sizeof(owner));
    if (!owner[0])
        kv_get(out, "lock_owner", owner, sizeof(owner));
    kv_get(out, "op", op, sizeof(op));
    if (!op[0])
        kv_get(out, "lock_op", op, sizeof(op));
    kv_get(out, "opid", opid, sizeof(opid));
    if (!opid[0])
        kv_get(out, "lock_opid", opid, sizeof(opid));
    kv_get(out, "message", msg, sizeof(msg));
    if (lock[0] && strcmp(lock, "idle") != 0) {
        netrec_strcpy(st->lock, sizeof(st->lock), lock);
        netrec_strcpy(st->lock_owner, sizeof(st->lock_owner), owner);
        netrec_strcpy(st->lock_op, sizeof(st->lock_op), op[0] ? op : lock);
        netrec_strcpy(st->lock_opid, sizeof(st->lock_opid), opid);
        if (msg[0])
            netrec_strcpy(st->lock_message, sizeof(st->lock_message), msg);
    }
    set_action_err(st, "lock-busy", msg[0] ? msg : NULL);
    return 1;
}

static void set_action_err_from_out(netrec_state_t *st, const char *out, int rc)
{
    char tok[160], msg[160];
    kv_get(out, "error", tok, sizeof(tok));
    kv_get(out, "message", msg, sizeof(msg));
    if (tok[0] && strcmp(tok, "lock-busy") == 0) {
        parse_lock_busy(st, out);
        return;
    }
    if (tok[0]) {
        set_action_err(st, tok, msg[0] ? msg : tok);
    } else if (rc != 0) {
        set_action_err(st, "io-error", msg[0] ? msg : NULL);
    }
}

/* ---------- state file parsers ------------------------------------------ */

static void stamp_now(char *dst, size_t n)
{
    time_t t = time(NULL);
    struct tm tmv;
    localtime_r(&t, &tmv);
    strftime(dst, n, "%Y-%m-%d %H:%M:%S", &tmv);
}

static void apply_flash_state(netrec_state_t *st, const char *text,
                              shell_priv_t *p)
{
    char state[32], tok[64], msg[160], err[160], s[160];
    int legacy = 0;
    kv_get(text, "state", state, sizeof(state));
    if (!state[0] && kv_get(text, "flash", state, sizeof(state)))
        legacy = 1;
    if (!state[0])
        return;
    netrec_strcpy(st->flash_phase, sizeof(st->flash_phase), "");
    kv_get(text, "phase", st->flash_phase, sizeof(st->flash_phase));
    if (!kv_get(text, "image", st->flash_image, sizeof(st->flash_image)) && legacy)
        kv_get(text, "flash_image", st->flash_image, sizeof(st->flash_image));
    if (!kv_get(text, "target", st->flash_target, sizeof(st->flash_target)) && legacy)
        kv_get(text, "flash_target", st->flash_target, sizeof(st->flash_target));
    if (!kv_get(text, "message", msg, sizeof(msg)) && legacy)
        kv_get(text, "flash_msg", msg, sizeof(msg));
    kv_get(text, "error", err, sizeof(err));
    kv_get(text, "error_token", tok, sizeof(tok));
    if (!tok[0] && err[0])
        netrec_strcpy(tok, sizeof(tok), err);
    kv_get(text, "image_md5", st->flash_image_md5, sizeof(st->flash_image_md5));
    kv_get(text, "verify_md5", st->flash_verify_md5, sizeof(st->flash_verify_md5));
    kv_get(text, "opid", st->flash_opid, sizeof(st->flash_opid));
    kv_get(text, "owner", st->flash_owner, sizeof(st->flash_owner));
    if (!kv_get(text, "percent", s, sizeof(s)) && legacy)
        kv_get(text, "flash_percent", s, sizeof(s));
    if (s[0]) st->flash_percent = atoi(s);
    s[0] = '\0';
    if (!kv_get(text, "written", s, sizeof(s)) && legacy)
        kv_get(text, "flash_written", s, sizeof(s));
    if (s[0]) st->flash_written = strtoull(s, NULL, 10);
    s[0] = '\0';
    if (!kv_get(text, "total", s, sizeof(s)) && legacy)
        kv_get(text, "flash_total", s, sizeof(s));
    if (s[0]) st->flash_total = strtoull(s, NULL, 10);
    s[0] = '\0';
    if (!kv_get(text, "speed", s, sizeof(s)) && legacy)
        kv_get(text, "flash_speed", s, sizeof(s));
    if (s[0]) st->flash_speed_bps = strtod(s, NULL);
    s[0] = '\0';
    if (!kv_get(text, "dryrun", s, sizeof(s)) && legacy)
        kv_get(text, "flash_dryrun", s, sizeof(s));
    if (s[0])
        st->flash_dryrun = atoi(s) ? 1 : 0;
    if (msg[0])
        netrec_strcpy(st->flash_msg, sizeof(st->flash_msg), msg);
    if (strcmp(state, "idle") == 0) {
        st->flash = NETREC_FLASH_IDLE;
        st->flash_percent = 0;
        st->flash_written = 0;
        st->flash_total = 0;
        st->flash_eta_s = -1;
    } else if (strcmp(state, "precheck") == 0 ||
               strcmp(state, "running") == 0 ||
               strcmp(state, "verifying") == 0) {
        st->flash = NETREC_FLASH_RUNNING;
        if (!st->flash_phase[0])
            netrec_strcpy(st->flash_phase, sizeof(st->flash_phase),
                          strcmp(state, "verifying") == 0 ? "verify" :
                          strcmp(state, "precheck") == 0 ? "precheck" : "write");
        if (st->flash_total > st->flash_written && st->flash_speed_bps > 0) {
            double rem = (double)(st->flash_total - st->flash_written) /
                         st->flash_speed_bps;
            int eta = (int)(rem + 0.999);
            st->flash_eta_s = eta > 0 ? eta : 1;
        }
        if (!msg[0])
            netrec_strcpy(st->flash_msg, sizeof(st->flash_msg),
                          strcmp(state, "precheck") == 0 ? "写入前检查" :
                          strcmp(state, "verifying") == 0 ? "正在核对写入结果" :
                                                             "正在写入");
    } else if (strcmp(state, "done") == 0) {
        st->flash = NETREC_FLASH_DONE;
        st->flash_percent = 100;
        if (st->flash_total > 0)
            st->flash_written = st->flash_total;
        st->flash_eta_s = 0;
        st->flash_verified = 1;
        if (!st->flash_verify_md5[0])
            netrec_strcpy(st->flash_verify_md5, sizeof(st->flash_verify_md5),
                          st->flash_image_md5);
        if (!msg[0])
            netrec_strcpy(st->flash_msg, sizeof(st->flash_msg),
                          st->flash_dryrun ? "试运行完成（未写入设备）"
                                           : "写入完成（已回读校验）");
        if (p && p->flash_start_ms) {
            uint32_t el = netrec_now_ms() - p->flash_start_ms;
            st->flash_duration_s = (double)el / 1000.0;
            p->flash_start_ms = 0;
        }
        if (!st->flash_finished_at[0]) {
            time_t t = time(NULL);
            struct tm tmv;
            localtime_r(&t, &tmv);
            strftime(st->flash_finished_at, sizeof(st->flash_finished_at),
                     "%Y-%m-%d %H:%M:%S", &tmv);
        }
    } else if (strcmp(state, "error") == 0) {
        st->flash = NETREC_FLASH_ERROR;
        st->flash_eta_s = 0;
        netrec_strcpy(st->flash_error_token, sizeof(st->flash_error_token), tok);
        netrec_strcpy(st->flash_error, sizeof(st->flash_error),
                      netrec_err_text(tok[0] ? tok : err,
                                      msg[0] ? msg : (err[0] ? err : NULL)));
        if (strcmp(tok, "verify-failed") == 0)
            st->flash_verified = 0;
        else
            st->flash_verified = -1;
        if (!msg[0] && err[0])
            netrec_strcpy(st->flash_msg, sizeof(st->flash_msg), err);
        if (p && p->flash_start_ms) {
            uint32_t el = netrec_now_ms() - p->flash_start_ms;
            st->flash_duration_s = (double)el / 1000.0;
            p->flash_start_ms = 0;
        }
        if (!st->flash_finished_at[0]) {
            time_t t = time(NULL);
            struct tm tmv;
            localtime_r(&t, &tmv);
            strftime(st->flash_finished_at, sizeof(st->flash_finished_at),
                     "%Y-%m-%d %H:%M:%S", &tmv);
        }
    } else if (strcmp(state, "cancelled") == 0 || strcmp(state, "canceled") == 0) {
        st->flash = NETREC_FLASH_CANCELLED;
        st->flash_speed_bps = 0;
        st->flash_eta_s = 0;
        st->flash_verified = -1;
        if (!msg[0])
            netrec_strcpy(st->flash_msg, sizeof(st->flash_msg), "已中止（未完成）");
        if (p)
            p->flash_start_ms = 0;
    }
}

static void apply_backup_state(netrec_state_t *st, const char *text)
{
    char state[32], tok[64], msg[160], err[160];
    kv_get(text, "state", state, sizeof(state));
    if (!state[0])
        return;
    kv_get(text, "partition", st->backup_partition, sizeof(st->backup_partition));
    kv_get(text, "name", st->backup_name, sizeof(st->backup_name));
    kv_get(text, "dest", st->backup_dest, sizeof(st->backup_dest));
    kv_get(text, "md5", st->backup_md5, sizeof(st->backup_md5));
    kv_get(text, "phase", st->backup_phase, sizeof(st->backup_phase));
    kv_get(text, "message", msg, sizeof(msg));
    kv_get(text, "error", err, sizeof(err));
    kv_get(text, "error_token", tok, sizeof(tok));
    if (!tok[0] && err[0])
        netrec_strcpy(tok, sizeof(tok), err);
    kv_get(text, "opid", st->lock_opid, sizeof(st->lock_opid));
    kv_get(text, "owner", st->backup_owner, sizeof(st->backup_owner));
    kv_get(text, "token", st->backup_token, sizeof(st->backup_token));
    kv_get(text, "url", st->backup_url, sizeof(st->backup_url));
    st->backup_percent = kv_get_int(text, "percent", st->backup_percent);
    st->backup_written = kv_get_u64(text, "written", st->backup_written);
    st->backup_total = kv_get_u64(text, "total", st->backup_total);
    st->backup_speed_bps = kv_get_double(text, "speed", st->backup_speed_bps);
    int exp_in = kv_get_int(text, "expires_in", st->backup_expires_in);
    char exp_at[32];
    if (kv_get(text, "expires_at", exp_at, sizeof(exp_at)) && exp_at[0]) {
        st->backup_expires_at = (uint32_t)strtoul(exp_at, NULL, 10);
        uint32_t now_s = (uint32_t)time(NULL);
        if (st->backup_expires_at > now_s)
            exp_in = (int)(st->backup_expires_at - now_s);
        else
            exp_in = 0;
    } else if (kv_get(text, "expires", exp_at, sizeof(exp_at)) && exp_at[0]) {
        st->backup_expires_at = (uint32_t)strtoul(exp_at, NULL, 10);
        uint32_t now_s = (uint32_t)time(NULL);
        if (st->backup_expires_at > now_s)
            exp_in = (int)(st->backup_expires_at - now_s);
        else
            exp_in = 0;
    }
    st->backup_expires_in = exp_in;
    if (msg[0])
        netrec_strcpy(st->backup_msg, sizeof(st->backup_msg), msg);
    if (strcmp(state, "idle") == 0) {
        st->backup_state = NETREC_OP_IDLE;
    } else if (strcmp(state, "offer") == 0) {
        st->backup_state = NETREC_OP_OFFER;
        if (!st->backup_msg[0])
            netrec_strcpy(st->backup_msg, sizeof(st->backup_msg),
                          "请在电脑网页端接收");
    } else if (strcmp(state, "running") == 0) {
        st->backup_state = NETREC_OP_RUNNING;
    } else if (strcmp(state, "verifying") == 0) {
        st->backup_state = NETREC_OP_VERIFYING;
    } else if (strcmp(state, "done") == 0) {
        st->backup_state = NETREC_OP_DONE;
        st->backup_percent = 100;
        st->backup_eta_s = 0;
        if (!msg[0])
            netrec_strcpy(st->backup_msg, sizeof(st->backup_msg), "备份完成");
        if (!st->backup_finished_at[0])
            stamp_now(st->backup_finished_at, sizeof(st->backup_finished_at));
    } else if (strcmp(state, "error") == 0) {
        st->backup_state = NETREC_OP_ERROR;
        netrec_strcpy(st->backup_error_token, sizeof(st->backup_error_token), tok);
        netrec_strcpy(st->backup_error, sizeof(st->backup_error),
                      netrec_err_text(tok[0] ? tok : err,
                                      msg[0] ? msg : (err[0] ? err : NULL)));
        st->backup_eta_s = 0;
        if (!st->backup_finished_at[0])
            stamp_now(st->backup_finished_at, sizeof(st->backup_finished_at));
    } else if (strcmp(state, "cancelled") == 0 || strcmp(state, "canceled") == 0) {
        st->backup_state = NETREC_OP_CANCELLED;
        st->backup_speed_bps = 0;
        st->backup_eta_s = 0;
        if (tok[0]) {
            netrec_strcpy(st->backup_error_token, sizeof(st->backup_error_token), tok);
            netrec_strcpy(st->backup_error, sizeof(st->backup_error),
                          netrec_err_text(tok, msg[0] ? msg : NULL));
        }
        if (!msg[0])
            netrec_strcpy(st->backup_msg, sizeof(st->backup_msg), "已取消（未完成）");
        if (!st->backup_finished_at[0])
            stamp_now(st->backup_finished_at, sizeof(st->backup_finished_at));
    }
}

static void apply_restore_state(netrec_state_t *st, const char *text,
                                shell_priv_t *p)
{
    char state[32], tok[64], msg[160], err[160];
    kv_get(text, "state", state, sizeof(state));
    if (!state[0])
        return;
    kv_get(text, "name", st->restore_name, sizeof(st->restore_name));
    kv_get(text, "partition", st->restore_partition, sizeof(st->restore_partition));
    kv_get(text, "phase", st->restore_phase, sizeof(st->restore_phase));
    kv_get(text, "md5", st->restore_md5, sizeof(st->restore_md5));
    kv_get(text, "verify_md5", st->restore_verify_md5, sizeof(st->restore_verify_md5));
    kv_get(text, "message", msg, sizeof(msg));
    kv_get(text, "error", err, sizeof(err));
    kv_get(text, "error_token", tok, sizeof(tok));
    if (!tok[0] && err[0])
        netrec_strcpy(tok, sizeof(tok), err);
    st->restore_percent = kv_get_int(text, "percent", st->restore_percent);
    st->restore_written = kv_get_u64(text, "written", st->restore_written);
    st->restore_total = kv_get_u64(text, "total", st->restore_total);
    st->restore_speed_bps = kv_get_double(text, "speed", st->restore_speed_bps);
    if (msg[0])
        netrec_strcpy(st->restore_msg, sizeof(st->restore_msg), msg);
    if (strcmp(state, "idle") == 0) {
        st->restore_state = NETREC_OP_IDLE;
    } else if (strcmp(state, "running") == 0) {
        st->restore_state = NETREC_OP_RUNNING;
    } else if (strcmp(state, "verifying") == 0) {
        st->restore_state = NETREC_OP_VERIFYING;
    } else if (strcmp(state, "done") == 0) {
        st->restore_state = NETREC_OP_DONE;
        st->restore_percent = 100;
        st->restore_eta_s = 0;
        if (st->restore_total > 0)
            st->restore_written = st->restore_total;
        if (!st->restore_verify_md5[0])
            netrec_strcpy(st->restore_verify_md5, sizeof(st->restore_verify_md5),
                          st->restore_md5);
        if (!msg[0])
            netrec_strcpy(st->restore_msg, sizeof(st->restore_msg),
                          "恢复完成（已回读校验）");
        if (!st->restore_finished_at[0])
            stamp_now(st->restore_finished_at, sizeof(st->restore_finished_at));
        if (p)
            p->restore_start_ms = 0;
    } else if (strcmp(state, "error") == 0) {
        st->restore_state = NETREC_OP_ERROR;
        st->restore_eta_s = 0;
        netrec_strcpy(st->restore_error_token, sizeof(st->restore_error_token), tok);
        netrec_strcpy(st->restore_error, sizeof(st->restore_error),
                      netrec_err_text(tok[0] ? tok : err,
                                      msg[0] ? msg : (err[0] ? err : NULL)));
        if (!st->restore_finished_at[0])
            stamp_now(st->restore_finished_at, sizeof(st->restore_finished_at));
        if (p)
            p->restore_start_ms = 0;
    } else if (strcmp(state, "cancelled") == 0 || strcmp(state, "canceled") == 0) {
        st->restore_state = NETREC_OP_CANCELLED;
        st->restore_speed_bps = 0;
        st->restore_eta_s = 0;
        if (!msg[0])
            netrec_strcpy(st->restore_msg, sizeof(st->restore_msg), "已取消（未完成）");
        if (!st->restore_finished_at[0])
            stamp_now(st->restore_finished_at, sizeof(st->restore_finished_at));
        if (p)
            p->restore_start_ms = 0;
    }
}

/* ---------- job helpers -------------------------------------------------- */

static shell_job_t *job_alloc(shell_priv_t *p, int kind)
{
    for (int i = 0; i < MAX_JOBS; i++)
        if (p->jobs[i].active && p->jobs[i].kind == kind)
            return NULL; /* one of each kind at a time */
    for (int i = 0; i < MAX_JOBS; i++) {
        if (!p->jobs[i].active) {
            memset(&p->jobs[i], 0, sizeof(p->jobs[i]));
            p->jobs[i].active = 1;
            p->jobs[i].kind = kind;
            p->jobs[i].pid = -1;
            return &p->jobs[i];
        }
    }
    return NULL;
}

static int job_has(shell_priv_t *p, int kind)
{
    for (int i = 0; i < MAX_JOBS; i++)
        if (p->jobs[i].active && p->jobs[i].kind == kind)
            return 1;
    return 0;
}

static int start_job(shell_priv_t *p, const char *ctl, int kind,
                     uint32_t timeout_ms, const char *tag,
                     const char *const tail[])
{
    shell_job_t *j = job_alloc(p, kind);
    if (!j)
        return -1;
    j->timeout_ms = timeout_ms;
    j->started_ms = netrec_now_ms();
    if (tag)
        netrec_strcpy(j->tag, sizeof(j->tag), tag);
    snprintf(j->out_path, sizeof(j->out_path), "%s/gui-job-%d-%d.out",
             p->run_dir, (int)(netrec_now_ms() % 100000), kind);
    const char *argv[12];
    int n = 0;
    argv[n++] = ctl;
    for (int i = 0; tail && tail[i] && n < 11; i++)
        argv[n++] = tail[i];
    argv[n] = NULL;
    if (netrec_cmd_start(argv, j->out_path, p->run_dir, &j->pid) != 0) {
        j->active = 0;
        return -1;
    }
    return 0;
}

/* ---------- periodic refresh --------------------------------------------- */

static void start_periodic(shell_priv_t *p, const char *ctl,
                           netrec_state_t *st, uint32_t now)
{
    int busy = (st->lock[0] && strcmp(st->lock, "idle") != 0) ||
               st->flash == NETREC_FLASH_RUNNING ||
               st->backup_state == NETREC_OP_RUNNING ||
               st->backup_state == NETREC_OP_VERIFYING ||
               st->restore_state == NETREC_OP_RUNNING ||
               st->restore_state == NETREC_OP_VERIFYING;
    uint32_t st_iv = busy ? 400 : 1000;
    if (!job_has(p, JOB_STATUS) && !p->wifi_action_busy &&
        !st->wifi_connecting && now - p->last_status_ms >= st_iv) {
        const char *tail[] = { "status", NULL };
        p->last_status_ms = now;
        start_job(p, ctl, JOB_STATUS, 4000, NULL, tail);
    }
    if (!job_has(p, JOB_IMAGES) && now - p->last_images_ms >= 5000) {
        const char *tail[] = { "images", NULL };
        p->last_images_ms = now;
        start_job(p, ctl, JOB_IMAGES, 12000, NULL, tail);
    }
    if (!job_has(p, JOB_BACKUPS) && now - p->last_backups_ms >= 5000) {
        const char *tail[] = { "backup-list", NULL };
        p->last_backups_ms = now;
        start_job(p, ctl, JOB_BACKUPS, 12000, NULL, tail);
    }
    if (!job_has(p, JOB_PREFS) && now - p->last_prefs_ms >= 5000) {
        const char *tail[] = { "ui-prefs", NULL };
        p->last_prefs_ms = now;
        start_job(p, ctl, JOB_PREFS, 3000, NULL, tail);
    }
    const char *lid = st->log_current[0] ? st->log_current : "netrec";
    if (!job_has(p, JOB_LOG) && !job_has(p, JOB_DMESG) &&
        now - p->last_log_ms >= 2000) {
        p->last_log_ms = now;
        if (strcmp(lid, "dmesg") == 0) {
            const char *tail[] = { "dmesg-summary", "20", NULL };
            start_job(p, ctl, JOB_DMESG, 5000, "dmesg", tail);
        } else {
            const char *tail[] = { "log-read", lid, "200", NULL };
            start_job(p, ctl, JOB_LOG, 5000, lid, tail);
        }
    }
}

static void read_state_files(shell_priv_t *p, netrec_state_t *st)
{
    char path[NETREC_PATH_LEN];
    char buf[8192];
    snprintf(path, sizeof(path), "%s/flash.state", p->run_dir);
    if (netrec_read_file(path, buf, sizeof(buf)) >= 0)
        apply_flash_state(st, buf, p);
    snprintf(path, sizeof(path), "%s/backup.state", p->run_dir);
    if (netrec_read_file(path, buf, sizeof(buf)) >= 0)
        apply_backup_state(st, buf);
    snprintf(path, sizeof(path), "%s/restore.state", p->run_dir);
    if (netrec_read_file(path, buf, sizeof(buf)) >= 0)
        apply_restore_state(st, buf, p);
}

/* ---------- output handlers ---------------------------------------------- */

static void parse_status_out(netrec_state_t *st, const char *out)
{
    char v[256];
    if (kv_get(out, "mode", v, sizeof(v)))
        netrec_strcpy(st->mode, sizeof(st->mode), v);
    if (kv_get(out, "device", v, sizeof(v)))
        netrec_strcpy(st->device, sizeof(st->device), v);
    if (kv_get(out, "kernel", v, sizeof(v)))
        netrec_strcpy(st->kernel, sizeof(st->kernel), v);
    if (kv_get(out, "version", v, sizeof(v)))
        netrec_strcpy(st->version, sizeof(st->version), v);
    if (kv_get(out, "build", v, sizeof(v)))
        netrec_strcpy(st->build, sizeof(st->build), v);
    if (kv_get(out, "git", v, sizeof(v)))
        netrec_strcpy(st->git, sizeof(st->git), v);
    if (kv_get(out, "gui_version", v, sizeof(v)))
        netrec_strcpy(st->gui_version, sizeof(st->gui_version), v);
    if (kv_get(out, "target_part", v, sizeof(v)))
        netrec_strcpy(st->target_part, sizeof(st->target_part), v);
    if (kv_get(out, "target_dev", v, sizeof(v)))
        netrec_strcpy(st->target_dev, sizeof(st->target_dev), v);
    if (kv_get(out, "part_boot_size", v, sizeof(v)))
        st->part_boot_size = strtoull(v, NULL, 10);
    if (kv_get(out, "part_recovery_size", v, sizeof(v)))
        st->part_recovery_size = strtoull(v, NULL, 10);
    if (kv_get(out, "part_system_size", v, sizeof(v)))
        st->part_system_size = strtoull(v, NULL, 10);
    if (kv_get(out, "images_dir", v, sizeof(v)))
        netrec_strcpy(st->images_dir, sizeof(st->images_dir), v);
    if (kv_get(out, "backup_dir", v, sizeof(v)))
        netrec_strcpy(st->backup_dir, sizeof(st->backup_dir), v);
    if (kv_get(out, "scripts_dir", v, sizeof(v)))
        netrec_strcpy(st->scripts_dir, sizeof(st->scripts_dir), v);
    if (kv_get(out, "log_file", v, sizeof(v)))
        netrec_strcpy(st->log_file, sizeof(st->log_file), v);
    if (kv_get(out, "config_file", v, sizeof(v)))
        netrec_strcpy(st->config_file, sizeof(st->config_file), v);
    if (kv_get(out, "wifi", v, sizeof(v))) {
        if (strcmp(v, "up") == 0)
            st->wifi = NETREC_WIFI_UP;
        else if (strcmp(v, "down") == 0)
            st->wifi = NETREC_WIFI_DOWN;
        else if (strcmp(v, "connecting") == 0)
            st->wifi = NETREC_WIFI_CONNECTING;
        else if (strcmp(v, "fail") == 0)
            st->wifi = NETREC_WIFI_FAIL;
        else
            st->wifi = NETREC_WIFI_UNKNOWN;
    }
    if (kv_get(out, "ssid", v, sizeof(v)))
        netrec_strcpy(st->ssid, sizeof(st->ssid), v);
    if (kv_get(out, "ip", v, sizeof(v)))
        netrec_strcpy(st->ip, sizeof(st->ip), v);
    if (kv_get(out, "gateway", v, sizeof(v)))
        netrec_strcpy(st->gateway, sizeof(st->gateway), v);
    if (kv_get(out, "iface", v, sizeof(v)))
        netrec_strcpy(st->iface, sizeof(st->iface), v);
    if (kv_get(out, "wifi_signal", v, sizeof(v)))
        st->wifi_signal = atoi(v);
    if (kv_get(out, "ssh_up", v, sizeof(v)))
        st->ssh_up = atoi(v) ? 1 : 0;
    if (kv_get(out, "web_up", v, sizeof(v)))
        st->web_up = atoi(v) ? 1 : 0;
    if (kv_get(out, "web_port", v, sizeof(v)))
        st->web_port = atoi(v);
    if (kv_get(out, "ssh_port", v, sizeof(v)))
        st->ssh_port = atoi(v);
    if (kv_get(out, "ssh_ports", v, sizeof(v))) {
        netrec_strcpy(st->ssh_ports, sizeof(st->ssh_ports), v);
        int a = 0, b = 0;
        if (sscanf(v, "%d %d", &a, &b) >= 1) {
            if (a > 0) st->ssh_port = a;
            if (b > 0) st->ssh_port_alt = b;
        }
    }
    if (!kv_get(out, "SSH_CODE", v, sizeof(v)))
        kv_get(out, "ssh_code", v, sizeof(v));
    if (v[0])
        netrec_strcpy(st->ssh_code, sizeof(st->ssh_code), v);
    if (kv_get(out, "cfg_ssid", v, sizeof(v)))
        netrec_strcpy(st->cfg_ssid, sizeof(st->cfg_ssid), v);
    if (kv_get(out, "cfg_ip", v, sizeof(v)))
        netrec_strcpy(st->cfg_ip, sizeof(st->cfg_ip), v);
    if (kv_get(out, "cfg_gateway", v, sizeof(v)))
        netrec_strcpy(st->cfg_gateway, sizeof(st->cfg_gateway), v);
    if (kv_get(out, "cfg_netmask", v, sizeof(v)))
        netrec_strcpy(st->cfg_netmask, sizeof(st->cfg_netmask), v);
    if (kv_get(out, "uptime", v, sizeof(v)))
        st->uptime_s = (uint32_t)strtoul(v, NULL, 10);
    if (kv_get(out, "free_space", v, sizeof(v)))
        st->free_space = strtoull(v, NULL, 10);
    if (kv_get(out, "cache_free", v, sizeof(v)))
        st->cache_free = strtoull(v, NULL, 10);
    if (kv_get(out, "lock", v, sizeof(v))) {
        netrec_strcpy(st->lock, sizeof(st->lock), v[0] ? v : "idle");
        if (strcmp(st->lock, "idle") == 0) {
            st->lock_owner[0] = '\0';
            st->lock_op[0] = '\0';
            st->lock_opid[0] = '\0';
            st->lock_message[0] = '\0';
        }
    }
    if (kv_get(out, "lock_owner", v, sizeof(v)))
        netrec_strcpy(st->lock_owner, sizeof(st->lock_owner), v);
    if (kv_get(out, "lock_op", v, sizeof(v)))
        netrec_strcpy(st->lock_op, sizeof(st->lock_op), v);
    if (kv_get(out, "lock_opid", v, sizeof(v)))
        netrec_strcpy(st->lock_opid, sizeof(st->lock_opid), v);
    if (kv_get(out, "lock_message", v, sizeof(v)))
        netrec_strcpy(st->lock_message, sizeof(st->lock_message), v);
    if (kv_get(out, "stock_backup", v, sizeof(v)))
        st->stock_backup = atoi(v) ? 1 : 0;
    if (kv_get(out, "stock_backup_name", v, sizeof(v)))
        netrec_strcpy(st->stock_backup_name, sizeof(st->stock_backup_name), v);
    if (kv_get(out, "stock_backup_md5", v, sizeof(v)))
        netrec_strcpy(st->stock_backup_md5, sizeof(st->stock_backup_md5), v);
    if (kv_get(out, "stock_backup_source", v, sizeof(v)))
        netrec_strcpy(st->stock_backup_source, sizeof(st->stock_backup_source), v);
    if (kv_get(out, "images_count", v, sizeof(v)))
        st->images_count = atoi(v);
    if (kv_get(out, "backups_count", v, sizeof(v)))
        st->backups_count = atoi(v);
    if (kv_get(out, "flash_dryrun", v, sizeof(v)) && !st->flash_dryrun)
        st->flash_dryrun = atoi(v) ? 1 : 0;
    if (kv_get(out, "rollback_available", v, sizeof(v)))
        st->rollback_available = atoi(v) ? 1 : 0;
    if (kv_get(out, "rollback_name", v, sizeof(v)))
        netrec_strcpy(st->rollback_name, sizeof(st->rollback_name), v);
    if (kv_get(out, "rollback_md5", v, sizeof(v)))
        netrec_strcpy(st->rollback_md5, sizeof(st->rollback_md5), v);
    if (kv_get(out, "rollback_running", v, sizeof(v)))
        st->rollback_running = atoi(v) ? 1 : 0;
    if (kv_get(out, "rollback_done", v, sizeof(v)))
        st->rollback_done = atoi(v) ? 1 : 0;
    if (kv_get(out, "rollback_msg", v, sizeof(v)))
        netrec_strcpy(st->rollback_msg, sizeof(st->rollback_msg), v);
    snprintf(st->service_summary, sizeof(st->service_summary),
             "sshd %s · web %s · %s",
             st->ssh_up ? "运行中" : "未运行",
             st->web_up ? "运行中" : "未运行",
             (st->ssh_up && st->web_up) ? "无异常" : "请检查服务");
}

static void parse_images_out(netrec_state_t *st, const char *out)
{
    char selected[NETREC_STR_LEN] = "";
    if (st->image_selected >= 0 && st->image_selected < st->image_count)
        netrec_strcpy(selected, sizeof(selected),
                      st->images[st->image_selected].name);
    int old_count = st->image_count;
    netrec_image_t old[NETREC_MAX_IMAGES];
    memcpy(old, st->images, sizeof(old));
    int old_n = old_count;
    (void)old_n;
    st->image_count = 0;
    const char *s = out;
    char line[1024];
    while (next_line(&s, line, sizeof(line))) {
        if (strncmp(line, "image|", 6) != 0)
            continue;
        char tmp[1024];
        netrec_strcpy(tmp, sizeof(tmp), line);
        char *f[8] = { 0 };
        split_pipes(tmp, f, 8);
        if (!f[1] || !f[1][0] || st->image_count >= NETREC_MAX_IMAGES)
            continue;
        netrec_image_t *im = &st->images[st->image_count++];
        memset(im, 0, sizeof(*im));
        netrec_strcpy(im->name, sizeof(im->name), f[1]);
        im->size = f[2] ? strtoull(f[2], NULL, 10) : 0;
        if (f[3] && f[3][0] && strcmp(f[3], "-") != 0) {
            netrec_strcpy(im->md5, sizeof(im->md5), f[3]);
            im->md5_known = 1;
        }
        if (f[4])
            netrec_strcpy(im->path, sizeof(im->path), f[4]);
        im->mtime = f[5] ? strtoull(f[5], NULL, 10) : 0;
    }
    st->images_count = st->image_count;
    st->scanning = 0;
    st->image_selected = -1;
    if (selected[0]) {
        for (int i = 0; i < st->image_count; i++)
            if (strcmp(st->images[i].name, selected) == 0) {
                st->image_selected = i;
                break;
            }
    }
}

static void parse_backups_out(netrec_state_t *st, const char *out)
{
    st->backup_count = 0;
    const char *s = out;
    char line[1024];
    while (next_line(&s, line, sizeof(line))) {
        if (strncmp(line, "backup|", 7) != 0)
            continue;
        char tmp[1024];
        netrec_strcpy(tmp, sizeof(tmp), line);
        char *f[10] = { 0 };
        split_pipes(tmp, f, 10);
        if (!f[1] || !f[1][0] || st->backup_count >= NETREC_MAX_BACKUPS)
            continue;
        netrec_backup_t *bk = &st->backups[st->backup_count++];
        memset(bk, 0, sizeof(*bk));
        netrec_strcpy(bk->name, sizeof(bk->name), f[1]);
        if (f[2])
            netrec_strcpy(bk->partition, sizeof(bk->partition), f[2]);
        bk->size = f[3] ? strtoull(f[3], NULL, 10) : 0;
        if (f[4] && f[4][0] && strcmp(f[4], "-") != 0)
            netrec_strcpy(bk->md5, sizeof(bk->md5), f[4]);
        bk->mtime = f[5] ? strtoull(f[5], NULL, 10) : 0;
        if (f[6]) {
            const char *eq = strchr(f[6], '=');
            bk->stock = eq && atoi(eq + 1) ? 1 : 0;
        }
        if (f[7]) {
            const char *eq = strchr(f[7], '=');
            netrec_strcpy(bk->source, sizeof(bk->source), eq ? eq + 1 : f[7]);
        }
        if (bk->stock) {
            st->stock_backup = 1;
            netrec_strcpy(st->stock_backup_name, sizeof(st->stock_backup_name),
                          bk->name);
            netrec_strcpy(st->stock_backup_md5, sizeof(st->stock_backup_md5),
                          bk->md5);
        }
    }
    st->backups_count = st->backup_count;
}

static void parse_wifi_scan_out(netrec_state_t *st, const char *out, int rc)
{
    st->wifi_ap_count = 0;
    int count = 0;
    int done = 0;
    const char *s = out;
    char line[1024];
    while (next_line(&s, line, sizeof(line))) {
        if (strncmp(line, "wifi-scan|done", 14) == 0) {
            done = 1;
            char v[32];
            if (kv_get(line, "count", v, sizeof(v)))
                count = atoi(v);
            continue;
        }
        if (strncmp(line, "wifi|", 5) != 0)
            continue;
        char tmp[1024];
        netrec_strcpy(tmp, sizeof(tmp), line);
        char *f[8] = { 0 };
        split_pipes(tmp, f, 8);
        if (!f[1] || !f[1][0] || st->wifi_ap_count >= NETREC_MAX_APS)
            continue;
        netrec_ap_t *ap = &st->wifi_aps[st->wifi_ap_count++];
        memset(ap, 0, sizeof(*ap));
        netrec_strcpy(ap->ssid, sizeof(ap->ssid), f[1]);
        ap->dbm = f[2] ? atoi(f[2]) : 0;
        ap->pct = f[3] ? atoi(f[3]) : 0;
        if (f[4])
            netrec_strcpy(ap->security, sizeof(ap->security), f[4]);
        ap->freq = f[5] ? atoi(f[5]) : 0;
        ap->connected = f[6] ? atoi(f[6]) : 0;
        count++;
    }
    st->wifi_scanning = 0;
    st->wifi_scan_count = count;
    st->wifi_scan_seq++;
    if (rc != 0 && !done) {
        st->wifi_scan_failed = 1;
        st->wifi_scan_done = 0;
        set_action_err_from_out(st, out, rc);
        if (st->action_error_token[0])
            netrec_strcpy(st->wifi_error_token, sizeof(st->wifi_error_token),
                          st->action_error_token);
        netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                      st->action_error[0] ? st->action_error : "扫描失败，请稍后重试。");
    } else {
        st->wifi_scan_done = 1;
        st->wifi_scan_failed = 0;
    }
}

static void handle_job_done(netrec_backend_t *b, shell_priv_t *p,
                            netrec_state_t *st, shell_job_t *job, int rc,
                            const char *out)
{
    (void)b;
    switch (job->kind) {
    case JOB_STATUS: {
        netrec_wifi_t pw = st->wifi;
        int psig = st->wifi_signal;
        char pssid[64], pip[48], pgw[48];
        netrec_strcpy(pssid, sizeof(pssid), st->ssid);
        netrec_strcpy(pip, sizeof(pip), st->ip);
        netrec_strcpy(pgw, sizeof(pgw), st->gateway);
        int keep_action = st->wifi_connecting || p->wifi_action_busy;
        int was_rebooting = st->wifi_rebooting;
        if (out[0])
            parse_status_out(st, out);
        if (keep_action) {
            /* a Wi-Fi action is in flight: ignore stale status */
            st->wifi = pw;
            st->wifi_signal = psig;
            netrec_strcpy(st->ssid, sizeof(st->ssid), pssid);
            netrec_strcpy(st->ip, sizeof(st->ip), pip);
            netrec_strcpy(st->gateway, sizeof(st->gateway), pgw);
            st->wifi_connecting = 1;
            st->wifi_rebooting = 0;
        } else if (was_rebooting) {
            if (st->wifi == NETREC_WIFI_UP &&
                (p->pending_ssid[0] == '\0' ||
                 strcmp(st->ssid, p->pending_ssid) == 0)) {
                st->wifi_rebooting = 0;
                st->wifi_connecting = 0;
            } else {
                st->wifi = pw;
                st->wifi_signal = psig;
                netrec_strcpy(st->ssid, sizeof(st->ssid), pssid);
                netrec_strcpy(st->ip, sizeof(st->ip), pip);
                netrec_strcpy(st->gateway, sizeof(st->gateway), pgw);
                st->wifi_rebooting = 1;
            }
        } else if (st->wifi == NETREC_WIFI_UP) {
            st->wifi_connecting = 0;
        }
        p->got_status = 1;
        break;
    }
    case JOB_IMAGES:
        parse_images_out(st, out);
        p->got_images = 1;
        break;
    case JOB_BACKUPS:
        parse_backups_out(st, out);
        p->got_backups = 1;
        break;
    case JOB_PREFS: {
        char v[16];
        if (kv_get(out, "theme", v, sizeof(v)) &&
            (strcmp(v, "dark") == 0 || strcmp(v, "light") == 0))
            netrec_strcpy(st->pref_theme, sizeof(st->pref_theme), v);
        if (kv_get(out, "lang", v, sizeof(v)) &&
            (strcmp(v, "zh") == 0 || strcmp(v, "en") == 0))
            netrec_strcpy(st->pref_lang, sizeof(st->pref_lang), v);
        p->got_prefs = 1;
        break;
    }
    case JOB_LOG: {
        char buf[NETREC_LOG_SIZE * 2];
        netrec_strcpy(buf, sizeof(buf), out);
        netrec_tail_lines(buf, 120);
        netrec_strcpy(st->log_text, sizeof(st->log_text), buf);
        if (job->tag[0])
            netrec_strcpy(st->log_current, sizeof(st->log_current), job->tag);
        break;
    }
    case JOB_DMESG: {
        char buf[1024];
        netrec_strcpy(buf, sizeof(buf), out);
        netrec_tail_lines(buf, 16);
        netrec_strcpy(st->dmesg_summary, sizeof(st->dmesg_summary), buf);
        netrec_strcpy(st->log_text, sizeof(st->log_text), buf);
        break;
    }
    case JOB_IMAGE_CHECK: {
        char v[64];
        st->image_check_valid = 1;
        st->image_check_ok = kv_get_int(out, "ok", 0);
        kv_get(out, "name", st->image_check_name, sizeof(st->image_check_name));
        kv_get(out, "md5", st->image_check_md5, sizeof(st->image_check_md5));
        kv_get(out, "target", st->image_check_target, sizeof(st->image_check_target));
        st->image_check_size = kv_get_u64(out, "size", 0);
        kv_get(out, "error", st->image_check_error, sizeof(st->image_check_error));
        if (!st->image_check_ok) {
            set_action_err_from_out(st, out, rc);
            if (!st->action_error_token[0] && st->image_check_error[0])
                set_action_err(st, st->image_check_error, NULL);
        }
        (void)v;
        break;
    }
    case JOB_IMAGE_DELETE:
        if (kv_get_int(out, "ok", 0) == 1 && rc == 0) {
            p->last_images_ms = 0;
            p->last_status_ms = 0;
        } else {
            set_action_err_from_out(st, out, rc);
        }
        break;
    case JOB_FLASH_START: {
        char state[32];
        kv_get(out, "state", state, sizeof(state));
        if (strcmp(state, "error") == 0 || rc != 0) {
            char path[NETREC_PATH_LEN], buf[8192];
            snprintf(path, sizeof(path), "%s/flash.state", p->run_dir);
            if (netrec_read_file(path, buf, sizeof(buf)) >= 0)
                apply_flash_state(st, buf, p);
            if (st->flash != NETREC_FLASH_ERROR) {
                st->flash = NETREC_FLASH_ERROR;
                char tok[64], msg[160];
                kv_get(out, "error", tok, sizeof(tok));
                kv_get(out, "message", msg, sizeof(msg));
                netrec_strcpy(st->flash_error_token, sizeof(st->flash_error_token), tok);
                netrec_strcpy(st->flash_error, sizeof(st->flash_error),
                              netrec_err_text(tok, msg[0] ? msg : NULL));
            }
            if (strcmp(st->flash_error_token, "lock-busy") == 0)
                parse_lock_busy(st, out);
            else
                set_action_err(st, st->flash_error_token, st->flash_error);
        } else {
            p->flash_start_ms = netrec_now_ms();
            read_state_files(p, st);
            p->last_status_ms = 0;
        }
        break;
    }
    case JOB_FLASH_CANCEL: {
        if (out[0])
            apply_flash_state(st, out, p);
        else
            read_state_files(p, st);
        if (rc != 0 && st->flash != NETREC_FLASH_CANCELLED)
            set_action_err_from_out(st, out, rc);
        p->last_status_ms = 0;
        break;
    }
    case JOB_FLASH_CLEAR:
        if (rc == 0) {
            st->flash = NETREC_FLASH_IDLE;
            st->flash_percent = 0;
            st->flash_written = 0;
            st->flash_total = 0;
            st->flash_speed_bps = 0;
            st->flash_eta_s = -1;
            st->flash_verified = -1;
            st->flash_msg[0] = st->flash_error[0] = st->flash_error_token[0] = '\0';
            st->flash_image[0] = st->flash_target[0] = st->flash_image_md5[0] = '\0';
            st->flash_verify_md5[0] = st->flash_finished_at[0] = '\0';
            p->flash_start_ms = 0;
        } else {
            set_action_err_from_out(st, out, rc);
        }
        break;
    case JOB_BACKUP_START: {
        char v[256];
        if (kv_get_int(out, "ok", 0) == 1) {
            st->backup_error[0] = st->backup_error_token[0] = '\0';
            kv_get(out, "partition", st->backup_partition, sizeof(st->backup_partition));
            kv_get(out, "name", st->backup_name, sizeof(st->backup_name));
            kv_get(out, "dest", st->backup_dest, sizeof(st->backup_dest));
            kv_get(out, "opid", st->lock_opid, sizeof(st->lock_opid));
            kv_get(out, "owner", st->backup_owner, sizeof(st->backup_owner));
            kv_get(out, "token", st->backup_token, sizeof(st->backup_token));
            kv_get(out, "url", st->backup_url, sizeof(st->backup_url));
            kv_get(out, "message", st->backup_msg, sizeof(st->backup_msg));
            st->backup_total = kv_get_u64(out, "total", st->backup_total);
            if (kv_get(out, "state", v, sizeof(v)) && strcmp(v, "offer") == 0) {
                st->backup_state = NETREC_OP_OFFER;
                st->backup_expires_in = kv_get_int(out, "expires_in", 300);
                kv_get(out, "expires", v, sizeof(v));
                if (v[0])
                    st->backup_expires_at = (uint32_t)strtoul(v, NULL, 10);
                if (!st->backup_msg[0])
                    netrec_strcpy(st->backup_msg, sizeof(st->backup_msg),
                                  "请在电脑网页端接收");
            } else {
                st->backup_state = NETREC_OP_RUNNING;
                st->backup_percent = 0;
                st->backup_written = 0;
                st->backup_speed_bps = 16.2 * 1024.0 * 1024.0;
                netrec_strcpy(st->backup_phase, sizeof(st->backup_phase), "write");
            }
            st->backup_md5[0] = '\0';
            st->backup_finished_at[0] = '\0';
            p->last_status_ms = 0;
        } else {
            char tok[64], msg[160];
            kv_get(out, "error", tok, sizeof(tok));
            kv_get(out, "message", msg, sizeof(msg));
            netrec_strcpy(st->backup_error_token, sizeof(st->backup_error_token), tok);
            netrec_strcpy(st->backup_error, sizeof(st->backup_error),
                          netrec_err_text(tok, msg[0] ? msg : NULL));
            if (strcmp(tok, "lock-busy") == 0)
                parse_lock_busy(st, out);
            else
                set_action_err(st, tok, msg[0] ? msg : NULL);
        }
        break;
    }
    case JOB_BACKUP_CANCEL:
        if (out[0])
            apply_backup_state(st, out);
        else
            read_state_files(p, st);
        if (rc != 0 && st->backup_state != NETREC_OP_CANCELLED)
            set_action_err_from_out(st, out, rc);
        p->last_status_ms = 0;
        break;
    case JOB_BACKUP_DELETE:
        if (kv_get_int(out, "ok", 0) == 1 && rc == 0) {
            p->last_backups_ms = 0;
            p->last_status_ms = 0;
        } else {
            set_action_err_from_out(st, out, rc);
        }
        break;
    case JOB_RESTORE_CHECK: {
        char v[256];
        st->restore_check_ok = kv_get_int(out, "ok", 0);
        kv_get(out, "name", st->restore_name, sizeof(st->restore_name));
        kv_get(out, "md5", st->restore_md5, sizeof(st->restore_md5));
        kv_get(out, "partition", st->restore_partition, sizeof(st->restore_partition));
        st->restore_total = kv_get_u64(out, "size", 0);
        st->restore_stock = kv_get_int(out, "stock", 0);
        st->restore_danger_required = kv_get_int(out, "danger_required", 0);
        if (st->restore_check_ok) {
            st->restore_error[0] = st->restore_error_token[0] = '\0';
            netrec_strcpy(st->restore_phase, sizeof(st->restore_phase), "");
            st->backup_view = NETREC_BACKUP_VIEW_RESTORE_REVIEW;
            st->backup_view_restore = 1;
        } else {
            kv_get(out, "error", v, sizeof(v));
            netrec_strcpy(st->restore_error_token, sizeof(st->restore_error_token), v);
            netrec_strcpy(st->restore_error, sizeof(st->restore_error),
                          netrec_err_text(v, NULL));
            set_action_err(st, v, NULL);
        }
        break;
    }
    case JOB_RESTORE_START: {
        char v[64];
        if (kv_get_int(out, "ok", 0) == 1) {
            kv_get(out, "name", st->restore_name, sizeof(st->restore_name));
            kv_get(out, "partition", st->restore_partition, sizeof(st->restore_partition));
            st->restore_total = kv_get_u64(out, "total", st->restore_total);
            st->restore_written = 0;
            st->restore_percent = 0;
            st->restore_speed_bps = 18.4 * 1024.0 * 1024.0;
            st->restore_error[0] = st->restore_error_token[0] = '\0';
            st->restore_finished_at[0] = '\0';
            st->restore_state = NETREC_OP_RUNNING;
            netrec_strcpy(st->restore_phase, sizeof(st->restore_phase), "write");
            netrec_strcpy(st->restore_msg, sizeof(st->restore_msg), "恢复中");
            st->backup_view = NETREC_BACKUP_VIEW_PROGRESS;
            st->backup_view_restore = 1;
            p->restore_start_ms = netrec_now_ms();
            p->last_status_ms = 0;
            read_state_files(p, st);
        } else {
            kv_get(out, "error", v, sizeof(v));
            char path[NETREC_PATH_LEN], buf[8192];
            snprintf(path, sizeof(path), "%s/restore.state", p->run_dir);
            if (netrec_read_file(path, buf, sizeof(buf)) >= 0 &&
                strstr(buf, "state=error"))
                apply_restore_state(st, buf, p);
            if (st->restore_state != NETREC_OP_ERROR) {
                st->restore_state = NETREC_OP_ERROR;
                netrec_strcpy(st->restore_error_token, sizeof(st->restore_error_token), v);
                netrec_strcpy(st->restore_error, sizeof(st->restore_error),
                              netrec_err_text(v, NULL));
            }
            st->backup_view = NETREC_BACKUP_VIEW_RESULT;
            st->backup_view_restore = 1;
            if (strcmp(v, "lock-busy") == 0)
                parse_lock_busy(st, out);
            else
                set_action_err(st, v, NULL);
        }
        break;
    }
    case JOB_RESTORE_CANCEL:
        if (out[0])
            apply_restore_state(st, out, p);
        else
            read_state_files(p, st);
        if (rc != 0 && st->restore_state != NETREC_OP_CANCELLED)
            set_action_err_from_out(st, out, rc);
        p->last_status_ms = 0;
        break;
    case JOB_ROLLBACK: {
        char v[160];
        if (kv_get(out, "rollback_running", v, sizeof(v)))
            st->rollback_running = atoi(v) ? 1 : 0;
        if (kv_get(out, "rollback_done", v, sizeof(v)))
            st->rollback_done = atoi(v) ? 1 : 0;
        if (kv_get(out, "rollback_msg", v, sizeof(v)))
            netrec_strcpy(st->rollback_msg, sizeof(st->rollback_msg), v);
        if (rc != 0) {
            st->rollback_running = 0;
            st->rollback_done = 1;
            set_action_err_from_out(st, out, rc);
            if (!st->rollback_msg[0])
                netrec_strcpy(st->rollback_msg, sizeof(st->rollback_msg),
                              st->action_error);
        }
        p->last_status_ms = 0;
        break;
    }
    case JOB_REBOOT:
        if (rc != 0)
            set_action_err_from_out(st, out, rc);
        break;
    case JOB_WIFI_SCAN:
        parse_wifi_scan_out(st, out, rc);
        p->last_status_ms = 0;
        p->wifi_action_busy = 0;
        break;
    case JOB_WIFI_CONNECT: {
        char line[512];
        const char *s = out;
        int handled = 0;
        while (next_line(&s, line, sizeof(line))) {
            if (strncmp(line, "wifi-connect|", 13) != 0)
                continue;
            char tmp[512];
            netrec_strcpy(tmp, sizeof(tmp), line);
            char *f[12] = { 0 };
            split_pipes(tmp, f, 12);
            if (!f[1])
                continue;
            if (strcmp(f[1], "ok") == 0) {
                int reboot = 0;
                const char *ssid = NULL, *ip = NULL;
                for (int i = 2; i < 12 && f[i]; i++) {
                    if (strncmp(f[i], "reboot=", 7) == 0)
                        reboot = atoi(f[i] + 7) ? 1 : 0;
                    else if (strncmp(f[i], "ssid=", 5) == 0)
                        ssid = f[i] + 5;
                    else if (strncmp(f[i], "ip=", 3) == 0)
                        ip = f[i] + 3;
                }
                st->wifi_connecting = 0;
                if (reboot) {
                    st->wifi_rebooting = 1;
                    st->wifi = NETREC_WIFI_DOWN;
                    st->ssid[0] = '\0';
                    st->ip[0] = '\0';
                    st->wifi_signal = -1;
                } else {
                    st->wifi_rebooting = 0;
                    st->wifi = NETREC_WIFI_UP;
                    if (ssid && ssid[0])
                        netrec_strcpy(st->ssid, sizeof(st->ssid), ssid);
                    else
                        netrec_strcpy(st->ssid, sizeof(st->ssid), p->pending_ssid);
                    if (ip && ip[0])
                        netrec_strcpy(st->ip, sizeof(st->ip), ip);
                }
                st->wifi_error[0] = st->wifi_error_token[0] = '\0';
                handled = 1;
            } else if (strcmp(f[1], "fail") == 0) {
                const char *err = NULL, *msg = NULL, *owner = NULL, *op = NULL;
                for (int i = 2; i < 12 && f[i]; i++) {
                    if (strncmp(f[i], "error=", 6) == 0) err = f[i] + 6;
                    else if (strncmp(f[i], "message=", 8) == 0) msg = f[i] + 8;
                    else if (strncmp(f[i], "owner=", 6) == 0) owner = f[i] + 6;
                    else if (strncmp(f[i], "op=", 3) == 0) op = f[i] + 3;
                }
                st->wifi_connecting = 0;
                st->wifi_rebooting = 0;
                st->wifi = NETREC_WIFI_FAIL;
                netrec_strcpy(st->wifi_error_token, sizeof(st->wifi_error_token),
                              err ? err : "");
                netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                              netrec_err_text(err, msg));
                set_action_err(st, err, msg);
                if (err && strcmp(err, "lock-busy") == 0) {
                    if (owner)
                        netrec_strcpy(st->lock_owner, sizeof(st->lock_owner), owner);
                    if (op) {
                        netrec_strcpy(st->lock_op, sizeof(st->lock_op), op);
                        netrec_strcpy(st->lock, sizeof(st->lock), op);
                    }
                    if (msg)
                        netrec_strcpy(st->lock_message, sizeof(st->lock_message), msg);
                }
                handled = 1;
            }
        }
        if (!handled) {
            st->wifi_connecting = 0;
            st->wifi_rebooting = 0;
            st->wifi = NETREC_WIFI_FAIL;
            netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                          "连接失败，请检查密码或网络后重试。");
            set_action_err_from_out(st, out, rc);
        }
        p->wifi_action_busy = 0;
        p->last_status_ms = 0;
        break;
    }
    case JOB_WIFI_DISCONNECT: {
        char line[512];
        const char *s = out;
        int handled = 0;
        while (next_line(&s, line, sizeof(line))) {
            if (strncmp(line, "wifi-disconnect|", 16) != 0)
                continue;
            char tmp[512];
            netrec_strcpy(tmp, sizeof(tmp), line);
            char *f[10] = { 0 };
            split_pipes(tmp, f, 10);
            if (!f[1])
                continue;
            if (strcmp(f[1], "ok") == 0) {
                st->wifi_rebooting = 1;
                st->wifi_connecting = 0;
                st->wifi = NETREC_WIFI_DOWN;
                st->ssid[0] = '\0';
                st->ip[0] = '\0';
                st->wifi_signal = -1;
                st->wifi_target_ssid[0] = '\0';
                handled = 1;
            } else {
                const char *err = NULL, *msg = NULL;
                for (int i = 2; i < 10 && f[i]; i++) {
                    if (strncmp(f[i], "error=", 6) == 0) err = f[i] + 6;
                    else if (strncmp(f[i], "message=", 8) == 0) msg = f[i] + 8;
                }
                st->wifi_connecting = 0;
                st->wifi = NETREC_WIFI_FAIL;
                netrec_strcpy(st->wifi_error_token, sizeof(st->wifi_error_token),
                              err ? err : "");
                netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                              netrec_err_text(err, msg));
                set_action_err(st, err, msg);
                handled = 1;
            }
        }
        if (!handled) {
            set_action_err_from_out(st, out, rc);
            netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                          st->action_error[0] ? st->action_error : "断开失败，请重试。");
        }
        p->wifi_action_busy = 0;
        p->last_status_ms = 0;
        break;
    }
    case JOB_WIFI_STATUS: {
        char line[512];
        const char *s = out;
        while (next_line(&s, line, sizeof(line))) {
            if (strncmp(line, "wifi-status|", 12) != 0)
                continue;
            char tmp[512];
            netrec_strcpy(tmp, sizeof(tmp), line);
            char *f[10] = { 0 };
            split_pipes(tmp, f, 10);
            int conn = 0;
            for (int i = 1; i < 10 && f[i]; i++) {
                if (strncmp(f[i], "connected=", 10) == 0)
                    conn = atoi(f[i] + 10) ? 1 : 0;
                else if (strncmp(f[i], "ssid=", 5) == 0 && f[i][5])
                    netrec_strcpy(st->ssid, sizeof(st->ssid), f[i] + 5);
                else if (strncmp(f[i], "ip=", 3) == 0 && f[i][3])
                    netrec_strcpy(st->ip, sizeof(st->ip), f[i] + 3);
                else if (strncmp(f[i], "gw=", 3) == 0 && f[i][3])
                    netrec_strcpy(st->gateway, sizeof(st->gateway), f[i] + 3);
                else if (strncmp(f[i], "signal=", 7) == 0 && f[i][7])
                    st->wifi_signal = atoi(f[i] + 7);
            }
            if (st->wifi_connecting || st->wifi_rebooting)
                break;
            st->wifi = conn ? NETREC_WIFI_UP : NETREC_WIFI_DOWN;
        }
        break;
    }
    case JOB_PREFS_SET: {
        char v[16];
        if (kv_get_int(out, "ok", 0) == 1) {
            if (kv_get(out, "theme", v, sizeof(v)) && v[0])
                netrec_strcpy(st->pref_theme, sizeof(st->pref_theme), v);
            if (kv_get(out, "lang", v, sizeof(v)) && v[0])
                netrec_strcpy(st->pref_lang, sizeof(st->pref_lang), v);
        } else {
            netrec_strcpy(st->pref_theme, sizeof(st->pref_theme), p->prev_theme);
            netrec_strcpy(st->pref_lang, sizeof(st->pref_lang), p->prev_lang);
            set_action_err_from_out(st, out, rc);
        }
        break;
    }
    default:
        break;
    }
}

/* ---------- public backend API ------------------------------------------ */

void backend_shell_poll(netrec_backend_t *b, netrec_state_t *st)
{
    shell_priv_t *p = b ? (shell_priv_t *)b->priv : NULL;
    if (!b || !p || !st)
        return;
    if (!p->initialized)
        backend_shell_init(b, st);
    if (!p->ctl_ok)
        return;

    uint32_t now = netrec_now_ms();

    for (int i = 0; i < MAX_JOBS; i++) {
        shell_job_t *j = &p->jobs[i];
        if (!j->active)
            continue;
        int rc = 0;
        int r = netrec_cmd_poll(j->pid, &rc);
        if (r == 0) {
            if (j->timeout_ms && now - j->started_ms >= j->timeout_ms) {
                netrec_cmd_kill(j->pid);
                shell_job_t done = *j;
                j->active = 0;
                p->scratch[0] = '\0';
                if (done.kind != JOB_STATUS && done.kind != JOB_IMAGES &&
                    done.kind != JOB_BACKUPS && done.kind != JOB_PREFS &&
                    done.kind != JOB_LOG && done.kind != JOB_DMESG) {
                    set_action_err(st, "timeout", "操作超时，请检查设备状态后重试。");
                    if (done.kind == JOB_WIFI_CONNECT ||
                        done.kind == JOB_WIFI_SCAN ||
                        done.kind == JOB_WIFI_DISCONNECT) {
                        st->wifi_connecting = 0;
                        p->wifi_action_busy = 0;
                    }
                }
            }
            continue;
        }
        shell_job_t done = *j;
        j->active = 0;
        j->pid = -1;
        if (r < 0) {
            rc = -1;
            p->scratch[0] = '\0';
        } else {
            netrec_read_file(done.out_path, p->scratch, sizeof(p->scratch));
        }
        handle_job_done(b, p, st, &done, rc, p->scratch);
        unlink(done.out_path);
    }

    read_state_files(p, st);
    start_periodic(p, b->ctl, st, now);
}

int backend_shell_quiescent(netrec_backend_t *b)
{
    shell_priv_t *p = b ? (shell_priv_t *)b->priv : NULL;
    if (!b || !p)
        return 1;
    if (!p->initialized || !p->ctl_ok)
        return 1;
    return p->got_status && p->got_images && p->got_backups && p->got_prefs;
}

void backend_shell_init(netrec_backend_t *b, netrec_state_t *st)
{
    shell_priv_t *p = b ? (shell_priv_t *)b->priv : NULL;
    if (!b || !p || !st)
        return;
    memset(p, 0, sizeof(*p));
    const char *env = getenv("NETREC_RUN");
    netrec_strcpy(p->run_dir, sizeof(p->run_dir),
                  (env && env[0]) ? env : "/tmp/netrec");
    mkdir(p->run_dir, 0755);
    netrec_state_init(st);
    netrec_strcpy(st->mode, sizeof(st->mode), "recovery");
    netrec_strcpy(st->backend_name, sizeof(st->backend_name), "shell");
    netrec_strcpy(st->log_current, sizeof(st->log_current), "netrec");
    p->initialized = 1;

    if (b->ctl[0] == '\0') {
        const char *found = find_default_ctl();
        if (found)
            netrec_strcpy(b->ctl, sizeof(b->ctl), found);
    }
    if (b->ctl[0] == '\0') {
        p->ctl_ok = 0;
        set_action_err(st, "ctl-missing", "找不到恢复控制脚本，部分功能不可用。");
        return;
    }
    p->ctl_ok = 1;
    b->last_status_ms = 0;
    b->last_images_ms = 0;
    b->last_log_ms = 0;
    b->last_flash_ms = 0;
}

int backend_shell_action(netrec_backend_t *b, netrec_state_t *st,
                         netrec_action_t act, const char *arg)
{
    shell_priv_t *p = b ? (shell_priv_t *)b->priv : NULL;
    if (!b || !p || !st)
        return -1;
    if (!p->initialized)
        backend_shell_init(b, st);
    st->action_error[0] = '\0';
    st->action_error_token[0] = '\0';
    if (!p->ctl_ok) {
        set_action_err(st, "ctl-missing", "找不到恢复控制脚本，部分功能不可用。");
        return -1;
    }
    char buf[256];
    char *f[4] = { 0 };
    if (arg) {
        netrec_strcpy(buf, sizeof(buf), arg);
        int n = 0;
        char *s = buf;
        while (n < 4) {
            f[n++] = s;
            char *t = strchr(s, '\t');
            if (!t) break;
            *t = '\0';
            s = t + 1;
        }
    }
    const char *ctl = b->ctl;

    switch (act) {
    case NETREC_ACT_REFRESH:
        p->last_status_ms = 0;
        return 0;
    case NETREC_ACT_RESCAN: {
        const char *tail[] = { "images", NULL };
        p->last_images_ms = 0;
        st->scanning = 1;
        return start_job(p, ctl, JOB_IMAGES, 15000, NULL, tail);
    }
    case NETREC_ACT_SELECT_IMAGE: {
        for (int i = 0; i < st->image_count; i++)
            if (arg && strcmp(st->images[i].name, arg) == 0) {
                st->image_selected = i;
                st->image_check_valid = 0;
                return 0;
            }
        return -1;
    }
    case NETREC_ACT_SELECT_TARGET:
        if (arg && (strcmp(arg, "boot") == 0 || strcmp(arg, "recovery") == 0 ||
                    strcmp(arg, "system") == 0)) {
            netrec_strcpy(st->image_target, sizeof(st->image_target), arg);
            st->image_check_valid = 0;
            return 0;
        }
        return -1;
    case NETREC_ACT_IMAGE_CHECK: {
        const char *name = arg && arg[0] ? arg :
            (st->image_selected >= 0 ? st->images[st->image_selected].name : "");
        if (!name[0])
            return -1;
        const char *tail[] = { "image-check", name, st->image_target, NULL };
        return start_job(p, ctl, JOB_IMAGE_CHECK, 30000, NULL, tail);
    }
    case NETREC_ACT_IMAGE_DELETE: {
        if (!arg || !arg[0])
            return -1;
        const char *tail[] = { "image-delete", arg, NULL };
        return start_job(p, ctl, JOB_IMAGE_DELETE, 10000, arg, tail);
    }
    case NETREC_ACT_FLASH_START: {
        if (st->image_selected < 0 || st->image_selected >= st->image_count) {
            set_action_err(st, "not-found", NULL);
            st->flash = NETREC_FLASH_ERROR;
            netrec_strcpy(st->flash_error_token, sizeof(st->flash_error_token), "not-found");
            netrec_strcpy(st->flash_error, sizeof(st->flash_error),
                          netrec_err_text("not-found", NULL));
            return -1;
        }
        int dryrun = 1, danger = 0, confirm = 1;
        if (arg) {
            if (strstr(arg, "dryrun=0")) dryrun = 0;
            if (strstr(arg, "danger_ack=1")) danger = 1;
            if (strstr(arg, "confirm=0")) confirm = 0;
        }
        char dry[16], conf[16];
        snprintf(dry, sizeof(dry), "dryrun=%d", dryrun);
        snprintf(conf, sizeof(conf), "confirm=%d", confirm);
        const char *tail[8];
        int n = 0;
        tail[n++] = "flash-start";
        tail[n++] = st->images[st->image_selected].name;
        tail[n++] = st->image_target;
        tail[n++] = dry;
        tail[n++] = conf;
        if (danger) tail[n++] = "danger_ack=1";
        tail[n++] = "owner=gui";
        tail[n] = NULL;
        st->flash_dryrun = dryrun;
        st->flash = NETREC_FLASH_RUNNING;
        st->flash_percent = 0;
        st->flash_verified = -1;
        st->flash_total = st->images[st->image_selected].size;
        st->flash_written = 0;
        st->flash_speed_bps = 0;
        st->flash_eta_s = -1;
        st->flash_error[0] = st->flash_error_token[0] = '\0';
        st->flash_msg[0] = '\0';
        st->flash_finished_at[0] = '\0';
        netrec_strcpy(st->flash_image, sizeof(st->flash_image),
                      st->images[st->image_selected].name);
        netrec_strcpy(st->flash_image_md5, sizeof(st->flash_image_md5),
                      st->images[st->image_selected].md5);
        netrec_strcpy(st->flash_target, sizeof(st->flash_target), st->image_target);
        netrec_strcpy(st->flash_phase, sizeof(st->flash_phase), "precheck");
        netrec_strcpy(st->flash_msg, sizeof(st->flash_msg), "写入前检查");
        p->flash_start_ms = netrec_now_ms();
        return start_job(p, ctl, JOB_FLASH_START, 60000, NULL, tail);
    }
    case NETREC_ACT_FLASH_CANCEL: {
        const char *tail[] = { "flash-cancel", NULL };
        return start_job(p, ctl, JOB_FLASH_CANCEL, 10000, NULL, tail);
    }
    case NETREC_ACT_FLASH_CLEAR: {
        const char *tail[] = { "flash-clear", NULL };
        return start_job(p, ctl, JOB_FLASH_CLEAR, 5000, NULL, tail);
    }
    case NETREC_ACT_BACKUP_REFRESH:
        p->last_backups_ms = 0;
        return 0;
    case NETREC_ACT_BACKUP_START: {
        const char *part = f[0] ? f[0] : "recovery";
        const char *mode = (f[1] && f[1][0]) ? f[1] : "cache";
        const char *name = (f[2] && f[2][0]) ? f[2] : NULL;
        int overwrite = f[3] && strcmp(f[3], "1") == 0;
        char narg[NETREC_STR_LEN + 16];
        if (name)
            snprintf(narg, sizeof(narg), "name=%s", name);
        const char *tail[8];
        int n = 0;
        tail[n++] = "backup-start";
        tail[n++] = part;
        tail[n++] = mode;
        if (name) tail[n++] = narg;
        if (overwrite) tail[n++] = "overwrite=1";
        tail[n++] = "owner=gui";
        tail[n] = NULL;
        return start_job(p, ctl, JOB_BACKUP_START, 30000, NULL, tail);
    }
    case NETREC_ACT_BACKUP_CANCEL: {
        const char *tail[] = { "backup-cancel", NULL };
        return start_job(p, ctl, JOB_BACKUP_CANCEL, 10000, NULL, tail);
    }
    case NETREC_ACT_BACKUP_DELETE: {
        if (!arg || !arg[0])
            return -1;
        const char *tail[] = { "backup-delete", arg, NULL };
        return start_job(p, ctl, JOB_BACKUP_DELETE, 10000, arg, tail);
    }
    case NETREC_ACT_RESTORE_CHECK: {
        const char *name = f[0] ? f[0] : "";
        const char *part = (f[1] && f[1][0]) ? f[1] : "recovery";
        const char *tail[] = { "restore-check", name, part, NULL };
        return start_job(p, ctl, JOB_RESTORE_CHECK, 20000, NULL, tail);
    }
    case NETREC_ACT_RESTORE_START: {
        const char *name = f[0] ? f[0] : st->restore_name;
        const char *part = (f[1] && f[1][0]) ? f[1] : st->restore_partition;
        int danger = f[2] && strcmp(f[2], "1") == 0;
        const char *tail[8];
        int n = 0;
        tail[n++] = "restore-start";
        tail[n++] = name;
        tail[n++] = part;
        tail[n++] = "confirm=1";
        if (danger) tail[n++] = "danger_ack=1";
        tail[n++] = "owner=gui";
        tail[n] = NULL;
        st->restore_state = NETREC_OP_RUNNING;
        st->restore_percent = 0;
        st->restore_written = 0;
        st->restore_error[0] = st->restore_error_token[0] = '\0';
        st->restore_finished_at[0] = '\0';
        netrec_strcpy(st->restore_msg, sizeof(st->restore_msg), "恢复中");
        netrec_strcpy(st->restore_phase, sizeof(st->restore_phase), "write");
        st->backup_view = NETREC_BACKUP_VIEW_PROGRESS;
        st->backup_view_restore = 1;
        p->restore_start_ms = netrec_now_ms();
        return start_job(p, ctl, JOB_RESTORE_START, 30000, NULL, tail);
    }
    case NETREC_ACT_RESTORE_CANCEL: {
        const char *tail[] = { "restore-cancel", NULL };
        return start_job(p, ctl, JOB_RESTORE_CANCEL, 10000, NULL, tail);
    }
    case NETREC_ACT_ROLLBACK_START: {
        const char *tail[] = { "rollback-start", NULL };
        return start_job(p, ctl, JOB_ROLLBACK, 10000, NULL, tail);
    }
    case NETREC_ACT_REBOOT_SYSTEM:
    case NETREC_ACT_REBOOT_RECOVERY: {
        const char *tail[] = { "reboot",
                               act == NETREC_ACT_REBOOT_RECOVERY ? "recovery" : "system",
                               NULL };
        return start_job(p, ctl, JOB_REBOOT, 10000, NULL, tail);
    }
    case NETREC_ACT_WIFI_SCAN: {
        const char *tail[] = { "wifi-scan", NULL };
        st->wifi_scanning = 1;
        st->wifi_scan_done = 0;
        st->wifi_scan_failed = 0;
        st->wifi_scan_count = 0;
        st->wifi_error[0] = st->wifi_error_token[0] = '\0';
        p->wifi_action_busy = 1;
        return start_job(p, ctl, JOB_WIFI_SCAN, 30000, NULL, tail);
    }
    case NETREC_ACT_WIFI_CONNECT: {
        const char *ssid = f[0] ? f[0] : "";
        const char *sec = (f[1] && f[1][0]) ? f[1] : "OPEN";
        const char *psk = f[2] ? f[2] : "";
        netrec_strcpy(p->pending_ssid, sizeof(p->pending_ssid), ssid);
        st->wifi_connecting = 1;
        st->wifi_rebooting = 0;
        st->wifi = NETREC_WIFI_CONNECTING;
        netrec_strcpy(st->wifi_target_ssid, sizeof(st->wifi_target_ssid), ssid);
        st->wifi_error[0] = st->wifi_error_token[0] = '\0';
        p->wifi_action_busy = 1;
        const char *tail[] = { "wifi-connect", ssid, sec, psk, NULL };
        return start_job(p, ctl, JOB_WIFI_CONNECT, 45000, ssid, tail);
    }
    case NETREC_ACT_WIFI_DISCONNECT: {
        const char *tail[] = { "wifi-disconnect", NULL };
        p->pending_ssid[0] = '\0';
        p->wifi_action_busy = 1;
        return start_job(p, ctl, JOB_WIFI_DISCONNECT, 30000, NULL, tail);
    }
    case NETREC_ACT_WIFI_STATUS: {
        const char *tail[] = { "wifi-status", NULL };
        return start_job(p, ctl, JOB_WIFI_STATUS, 8000, NULL, tail);
    }
    case NETREC_ACT_PREFS_SET: {
        char theme[16] = "", lang[16] = "";
        if (arg) {
            const char *t = strstr(arg, "theme=");
            if (t) {
                t += 6;
                int i = 0;
                while (t[i] && t[i] != '\t' && i < 15) { theme[i] = t[i]; i++; }
                theme[i] = '\0';
            }
            const char *l = strstr(arg, "lang=");
            if (l) {
                l += 5;
                int i = 0;
                while (l[i] && l[i] != '\t' && i < 15) { lang[i] = l[i]; i++; }
                lang[i] = '\0';
            }
        }
        netrec_strcpy(p->prev_theme, sizeof(p->prev_theme), st->pref_theme);
        netrec_strcpy(p->prev_lang, sizeof(p->prev_lang), st->pref_lang);
        if (theme[0] && (strcmp(theme, "dark") == 0 || strcmp(theme, "light") == 0))
            netrec_strcpy(st->pref_theme, sizeof(st->pref_theme), theme);
        if (lang[0] && (strcmp(lang, "zh") == 0 || strcmp(lang, "en") == 0))
            netrec_strcpy(st->pref_lang, sizeof(st->pref_lang), lang);
        char a1[32], a2[32];
        snprintf(a1, sizeof(a1), "theme=%s", theme[0] ? theme : st->pref_theme);
        snprintf(a2, sizeof(a2), "lang=%s", lang[0] ? lang : st->pref_lang);
        const char *tail[] = { "ui-prefs-set", a1, a2, NULL };
        return start_job(p, ctl, JOB_PREFS_SET, 4000, NULL, tail);
    }
    case NETREC_ACT_LOG_READ:
    case NETREC_ACT_LOG_REFRESH: {
        const char *id = (act == NETREC_ACT_LOG_READ && arg && arg[0])
                             ? arg : st->log_current;
        if (!id || !id[0]) id = "netrec";
        netrec_strcpy(st->log_current, sizeof(st->log_current), id);
        p->last_log_ms = netrec_now_ms();
        if (strcmp(id, "dmesg") == 0) {
            const char *tail[] = { "dmesg-summary", "20", NULL };
            return start_job(p, ctl, JOB_DMESG, 5000, "dmesg", tail);
        }
        const char *tail[] = { "log-read", id, "200", NULL };
        return start_job(p, ctl, JOB_LOG, 5000, id, tail);
    }
    case NETREC_ACT_QUIT:
        return 0;
    }
    return -1;
}

netrec_backend_t *backend_create_shell(int argc, char **argv)
{
    netrec_backend_t *b = (netrec_backend_t *)calloc(1, sizeof(*b));
    if (!b)
        return NULL;
    b->kind = BE_SHELL;
    b->priv = calloc(1, sizeof(shell_priv_t));
    if (!b->priv) {
        free(b);
        return NULL;
    }
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--ctl") == 0 && i + 1 < argc)
            netrec_strcpy(b->ctl, sizeof(b->ctl), argv[++i]);
        else if (strcmp(argv[i], "--images-dir") == 0 && i + 1 < argc)
            netrec_strcpy(b->images_dir, sizeof(b->images_dir), argv[++i]);
    }
    return b;
}
