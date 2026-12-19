/*
 * shell_wifi_probe.c — host test for backend_shell's v3 async protocol
 * (Wi-Fi R30 behaviour, prefs, initial snapshot) against netrec-ctl-stub.sh.
 *
 *   wifi-scan  -> AP list parsed (hidden SSID dropped, sorted by signal)
 *   wifi-connect same SSID  -> immediate UP + ip
 *   wifi-connect wrong psk  -> FAIL + mapped error
 *   wifi-connect other SSID -> R30: ok|reboot=1 -> rebooting/DOWN, then
 *                              status poll brings up the new SSID
 *   wifi-disconnect         -> ok|reboot=1 -> rebooting/DOWN, status recovers
 *   ui-prefs / ui-prefs-set -> persisted, failure rolls back
 * and backend_poll() never blocks the caller.
 */
#include "backend_util.h"
#include "netrec.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int failures;

#define CHECK(cond, ...)                                                       \
    do {                                                                       \
        if (cond) {                                                            \
            printf("PASS  ");                                                  \
        } else {                                                               \
            printf("FAIL  ");                                                  \
            failures++;                                                        \
        }                                                                      \
        printf(__VA_ARGS__);                                                   \
        printf("\n");                                                          \
    } while (0)

static void pump(netrec_backend_t *be, netrec_state_t *st, int ms,
                 uint32_t *worst_ms)
{
    uint32_t deadline = netrec_now_ms() + (uint32_t)ms;
    while ((int32_t)(deadline - netrec_now_ms()) > 0) {
        uint32_t t0 = netrec_now_ms();
        backend_poll(be, st);
        uint32_t dt = netrec_now_ms() - t0;
        if (worst_ms && dt > *worst_ms)
            *worst_ms = dt;
        usleep(50 * 1000);
    }
}

static int wait_until(netrec_backend_t *be, netrec_state_t *st, int ms,
                      int (*pred)(const netrec_state_t *), uint32_t *worst_ms)
{
    uint32_t deadline = netrec_now_ms() + (uint32_t)ms;
    while ((int32_t)(deadline - netrec_now_ms()) > 0) {
        uint32_t t0 = netrec_now_ms();
        backend_poll(be, st);
        uint32_t dt = netrec_now_ms() - t0;
        if (worst_ms && dt > *worst_ms)
            *worst_ms = dt;
        if (pred(st))
            return 1;
        usleep(50 * 1000);
    }
    return pred(st);
}

static int pred_scan_done(const netrec_state_t *st)
{
    return !st->wifi_scanning && st->wifi_scan_done;
}

static int pred_init_done(const netrec_state_t *st)
{
    return st->mode[0] != '\0' && st->ssid[0] != '\0' &&
           st->target_part[0] != '\0' && st->backup_count >= 2 &&
           st->pref_theme[0] != '\0';
}

static int pred_not_connecting(const netrec_state_t *st)
{
    return !st->wifi_connecting && st->wifi != NETREC_WIFI_CONNECTING;
}

static int wait_quiescent(netrec_backend_t *be, netrec_state_t *st, int ms,
                          uint32_t *worst_ms)
{
    uint32_t deadline = netrec_now_ms() + (uint32_t)ms;
    while ((int32_t)(deadline - netrec_now_ms()) > 0) {
        uint32_t t0 = netrec_now_ms();
        backend_poll(be, st);
        uint32_t dt = netrec_now_ms() - t0;
        if (worst_ms && dt > *worst_ms)
            *worst_ms = dt;
        if (backend_quiescent(be))
            return 1;
        usleep(50 * 1000);
    }
    return backend_quiescent(be);
}

static int pred_up(const netrec_state_t *st)
{
    return st->wifi == NETREC_WIFI_UP && st->ip[0] != '\0' &&
           !st->wifi_rebooting;
}

static int pred_scanning_still(const netrec_state_t *st)
{
    return st->wifi_connecting && st->wifi == NETREC_WIFI_CONNECTING;
}

static int pred_rebooting(const netrec_state_t *st)
{
    return st->wifi_rebooting == 1;
}

int main(int argc, char **argv)
{
    const char *ctl = argc > 1 ? argv[1] : NULL;
    const char *run = getenv("NETREC_RUN");
    netrec_backend_t *be;
    netrec_state_t st;
    uint32_t worst = 0;
    char arg[192];
    char *bargv[4];

    if (!ctl) {
        fprintf(stderr, "usage: %s <netrec-ctl-stub.sh>\n", argv[0]);
        return 2;
    }
    if (!run || !run[0]) {
        fprintf(stderr, "NETREC_RUN must point at a writable scratch dir\n");
        return 2;
    }
    {
        char path[512];
        FILE *fp;
        if (mkdir(run, 0755) != 0 && errno != EEXIST)
            perror("mkdir");
        snprintf(path, sizeof(path), "%s/wifi.state", run);
        fp = fopen(path, "w");
        if (!fp) {
            perror("wifi.state");
            return 2;
        }
        fprintf(fp, "state=connected\nssid=HomeNet-2.4G\n"
                    "ip=192.168.2.240\nerror=\n");
        fclose(fp);
    }
    bargv[0] = (char *)"shell_wifi_probe";
    bargv[1] = (char *)"--ctl";
    bargv[2] = (char *)ctl;
    bargv[3] = NULL;
    be = backend_create_shell(3, bargv);
    if (!be) {
        printf("FAIL  backend_create_shell\n");
        return 1;
    }
    netrec_state_init(&st);
    backend_poll(be, &st);
    CHECK(wait_quiescent(be, &st, 4000, &worst) && pred_init_done(&st),
          "async init snapshot arrives (status/images/backups/prefs parsed)");
    CHECK(strcmp(st.ssid, "HomeNet-2.4G") == 0 && st.wifi == NETREC_WIFI_UP,
          "init parses status (wifi=%s ssid=%s)", netrec_wifi_name(st.wifi),
          st.ssid);
    CHECK(strcmp(st.device, "Android 设备") == 0 &&
          strcmp(st.version, "3.0") == 0 && st.build[0] && st.git[0],
          "init parses version/build/git (device=%s version=%s)",
          st.device, st.version);
    CHECK(strcmp(st.ssh_ports, "22 2222") == 0 && st.ssh_port == 22 &&
          st.ssh_port_alt == 2222,
          "init parses ssh_ports (%s)", st.ssh_ports);
    CHECK(st.web_up == 1 && st.web_port == 8080 &&
          strcmp(st.ssh_code, "314159") == 0,
          "init parses web_up/web_port/SSH_CODE");
    CHECK(st.stock_backup == 1 && st.backup_count == 2 &&
          strcmp(st.backups[0].name, "recovery-orig.img") == 0 &&
          st.backups[0].stock == 1,
          "init parses backup-list + stock backup (%d backups)", st.backup_count);
    CHECK(strcmp(st.lock, "idle") == 0 && strcmp(st.pref_theme, "dark") == 0 &&
          strcmp(st.pref_lang, "zh") == 0,
          "init parses lock/prefs (lock=%s theme=%s lang=%s)", st.lock,
          st.pref_theme, st.pref_lang);

    /* --- scan ---------------------------------------------------------- */
    CHECK(backend_action(be, &st, NETREC_ACT_WIFI_SCAN, NULL) == 0,
          "wifi-scan action accepted");
    CHECK(st.wifi_scanning == 1, "scan sets scanning=1 synchronously");
    CHECK(wait_until(be, &st, 5000, pred_scan_done, &worst),
          "scan completes asynchronously");
    CHECK(st.wifi_ap_count == 4, "4 connectable APs parsed (hidden dropped) (got %d)",
          st.wifi_ap_count);
    CHECK(st.wifi_aps[0].pct >= st.wifi_aps[st.wifi_ap_count - 1].pct,
          "AP list sorted by signal (%d..%d)", st.wifi_aps[0].pct,
          st.wifi_aps[st.wifi_ap_count - 1].pct);
    CHECK(strcmp(st.wifi_aps[0].ssid, "HomeNet-5G") == 0,
          "strongest AP first (%s)", st.wifi_aps[0].ssid);
    CHECK(st.wifi_scan_count == 4, "scan count= from trailer (got %d)",
          st.wifi_scan_count);

    /* --- connect same SSID: immediate (R30) ---------------------------- */
    snprintf(arg, sizeof(arg), "%s\t%s\t%s", "HomeNet-2.4G", "OPEN", "");
    CHECK(backend_action(be, &st, NETREC_ACT_WIFI_CONNECT, arg) == 0,
          "wifi-connect (same SSID) accepted");
    CHECK(st.wifi_connecting == 1, "connect sets connecting=1 synchronously");
    CHECK(wait_until(be, &st, 5000, pred_up, &worst),
          "same SSID -> immediate UP + IP");
    CHECK(strcmp(st.ssid, "HomeNet-2.4G") == 0 &&
          strcmp(st.ip, "192.168.2.50") == 0 && !st.wifi_rebooting,
          "same SSID stays connected (ssid=%s ip=%s)", st.ssid, st.ip);

    /* --- connect wrong password -> FAIL + mapped error ----------------- */
    snprintf(arg, sizeof(arg), "%s\t%s\t%s", "HomeNet-5G", "WPA2", "wrongpass");
    CHECK(backend_action(be, &st, NETREC_ACT_WIFI_CONNECT, arg) == 0,
          "wifi-connect (bad psk) accepted");
    CHECK(st.wifi_connecting == 1, "connect sets connecting=1 synchronously");
    CHECK(wait_until(be, &st, 8000, pred_not_connecting, &worst),
          "connect attempt finishes");
    CHECK(st.wifi == NETREC_WIFI_FAIL, "bad psk -> WIFI_FAIL (got %s)",
          netrec_wifi_name(st.wifi));
    CHECK(strcmp(st.wifi_error_token, "bad-psk") == 0 &&
          strstr(st.wifi_error, "密码") != NULL,
          "failure token mapped to friendly text (token=%s text=%s)",
          st.wifi_error_token, st.wifi_error);

    /* --- connect other SSID: R30 save + reboot (reboot=1) -------------- */
    setenv("STUB_REBOOT_DELAY", "1.0", 1);
    snprintf(arg, sizeof(arg), "%s\t%s\t%s", "HomeNet-5G", "WPA2", "changeme");
    CHECK(backend_action(be, &st, NETREC_ACT_WIFI_CONNECT, arg) == 0,
          "wifi-connect (other SSID) accepted");
    CHECK(wait_until(be, &st, 5000, pred_not_connecting, &worst),
          "wifi-connect command finishes");
    CHECK(st.wifi_rebooting == 1 && st.wifi == NETREC_WIFI_DOWN &&
          st.ssid[0] == '\0' && st.ip[0] == '\0',
          "other SSID -> R30 reboot state (rebooting=%d wifi=%s ssid=%s ip=%s conn=%d)",
          st.wifi_rebooting, netrec_wifi_name(st.wifi), st.ssid, st.ip,
          st.wifi_connecting);
    CHECK(wait_until(be, &st, 8000, pred_up, &worst),
          "after reboot status poll brings Wi-Fi up");
    CHECK(strcmp(st.ssid, "HomeNet-5G") == 0 && st.wifi_rebooting == 0,
          "new SSID active after reboot (ssid=%s)", st.ssid);
    unsetenv("STUB_REBOOT_DELAY");

    /* --- empty-SSID connecting state keeps target SSID (R22 P2) -------- */
    setenv("STUB_EMPTY_CONNECT_SSID", "1", 1);
    setenv("STUB_CONNECT_DELAY", "0.8", 1);
    snprintf(arg, sizeof(arg), "%s\t%s\t%s", "HomeNet-2.4G", "OPEN", "");
    CHECK(backend_action(be, &st, NETREC_ACT_WIFI_CONNECT, arg) == 0,
          "wifi-connect (empty-ssid connecting state) accepted");
    pump(be, &st, 300, &worst);
    CHECK(pred_scanning_still(&st) &&
          strcmp(st.wifi_target_ssid, "HomeNet-2.4G") == 0,
          "connecting state keeps target SSID (target=%s)",
          st.wifi_target_ssid);
    CHECK(wait_until(be, &st, 8000, pred_up, &worst),
          "empty-ssid connect finishes after reboot delay");
    unsetenv("STUB_EMPTY_CONNECT_SSID");
    unsetenv("STUB_CONNECT_DELAY");
    CHECK(strcmp(st.ssid, "HomeNet-2.4G") == 0,
          "ssid updated after reboot (%s)", st.ssid);

    /* --- disconnect: R30 reboot + status recovery ---------------------- */
    setenv("STUB_REBOOT_DELAY", "1.0", 1);
    CHECK(backend_action(be, &st, NETREC_ACT_WIFI_DISCONNECT, NULL) == 0,
          "wifi-disconnect accepted");
    CHECK(wait_until(be, &st, 5000, pred_rebooting, &worst),
          "wifi-disconnect command completes with reboot state");
    CHECK(st.wifi_rebooting == 1 && st.wifi == NETREC_WIFI_DOWN &&
          st.ip[0] == '\0',
          "disconnect -> reboot state (rebooting=%d wifi=%s)",
          st.wifi_rebooting, netrec_wifi_name(st.wifi));
    CHECK(wait_until(be, &st, 8000, pred_up, &worst),
          "after disconnect reboot status poll brings Wi-Fi up");
    unsetenv("STUB_REBOOT_DELAY");
    CHECK(strcmp(st.ssid, "HomeNet-2.4G") == 0,
          "default network restored after disconnect reboot (%s)", st.ssid);

    /* --- ui-prefs-set persist + rollback on failure -------------------- */
    CHECK(backend_action(be, &st, NETREC_ACT_PREFS_SET,
                         "theme=light\tlang=en") == 0,
          "ui-prefs-set accepted");
    pump(be, &st, 250, &worst);
    CHECK(strcmp(st.pref_theme, "light") == 0 &&
          strcmp(st.pref_lang, "en") == 0 &&
          st.action_error[0] == '\0',
          "ui-prefs-set persists theme/lang (theme=%s lang=%s)",
          st.pref_theme, st.pref_lang);
    setenv("STUB_PREFS_FAIL", "1", 1);
    CHECK(backend_action(be, &st, NETREC_ACT_PREFS_SET,
                         "theme=dark\tlang=zh") == 0,
          "ui-prefs-set (failing) accepted");
    {
        int rolled = 0;
        for (int i = 0; i < 40; i++) {
            backend_poll(be, &st);
            if (strcmp(st.action_error_token, "bad-value") == 0) {
                rolled = 1;
                break;
            }
            usleep(20 * 1000);
        }
        CHECK(rolled, "failed ui-prefs-set surfaces error token (%s)",
              st.action_error_token);
        CHECK(strcmp(st.pref_theme, "light") == 0 &&
              strcmp(st.pref_lang, "en") == 0,
              "failed ui-prefs-set rolls back prefs (theme=%s lang=%s)",
              st.pref_theme, st.pref_lang);
    }
    unsetenv("STUB_PREFS_FAIL");

    /* --- non-blocking guarantee ---------------------------------------- */
    printf("      worst backend_poll() latency: %u ms\n", worst);
    CHECK(worst < 100, "backend_poll() never blocks >= 100 ms (worst %u ms)",
          worst);

    backend_destroy(be);
    printf("\n%s (%d failures)\n", failures ? "SHELL PROBE FAILED" : "SHELL PROBE OK",
           failures);
    return failures ? 1 : 0;
}
