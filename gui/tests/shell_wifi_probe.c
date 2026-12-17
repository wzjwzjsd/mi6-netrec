/*
 * shell_wifi_probe.c — host test for backend_shell's Wi-Fi async protocol.
 *
 * Drives the real shell backend against tests/fixtures/netrec-ctl-stub.sh and
 * asserts the documented netrec-ctl.sh Wi-Fi protocol is parsed correctly:
 *   wifi-scan  -> state file polling -> sorted AP list (hidden SSID dropped)
 *   wifi-connect (wrong psk) -> CONNECTING -> FAIL + error
 *   wifi-connect (good psk)  -> CONNECTING -> UP + ip, then wifi-status fills
 *   wifi-disconnect          -> DOWN, ip cleared
 * and that the backend calls never block the caller for a whole scan/assoc
 * (each backend_poll() call must return quickly).
 *
 *   cd gui && ./build.sh shell-probe
 *
 * No display, no LVGL, no phone: pure backend + fixture.
 */
#include "backend_util.h"
#include "netrec.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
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

/* poll the backend for up to ms, timing the worst single call */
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
    /* R22 P1-13: initial status/images are fetched asynchronously; the
     * snapshot has landed once both fields are populated. */
    return st->mode[0] != '\0' && st->ssid[0] != '\0' &&
           st->target_part[0] != '\0';
}

static int pred_not_connecting(const netrec_state_t *st)
{
    return !st->wifi_connecting && st->wifi != NETREC_WIFI_CONNECTING;
}

static int pred_up(const netrec_state_t *st)
{
    return st->wifi == NETREC_WIFI_UP && st->ip[0] != '\0';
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
        /* seed the initial association the same way netrec-net.sh would */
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
        fprintf(fp, "state=connected\nssid=MyRouter-2.4G\n"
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
    backend_poll(be, &st); /* init: runs status + images through the stub */
    CHECK(wait_until(be, &st, 4000, pred_init_done, &worst),
          "async init snapshot arrives (status parsed)");
    CHECK(strcmp(st.ssid, "MyRouter-2.4G") == 0 && st.wifi == NETREC_WIFI_UP,
          "init parses `status` (wifi=%s ssid=%s)", netrec_wifi_name(st.wifi),
          st.ssid);

    /* --- scan ---------------------------------------------------------- */
    CHECK(backend_action(be, &st, NETREC_ACT_WIFI_SCAN, NULL) == 0,
          "wifi-scan action accepted");
    CHECK(st.wifi_scanning == 1, "scan sets scanning=1 synchronously");
    CHECK(wait_until(be, &st, 5000, pred_scan_done, &worst),
          "scan completes via state-file polling");
    CHECK(st.wifi_ap_count == 4, "4 connectable APs parsed (hidden/dedup) (got %d)",
          st.wifi_ap_count);
    CHECK(st.wifi_aps[0].pct >= st.wifi_aps[st.wifi_ap_count - 1].pct,
          "AP list sorted by signal (%d..%d)", st.wifi_aps[0].pct,
          st.wifi_aps[st.wifi_ap_count - 1].pct);
    CHECK(strcmp(st.wifi_aps[0].ssid, "MyRouter-5G") == 0,
          "strongest AP first (%s)", st.wifi_aps[0].ssid);
    CHECK(st.wifi_scan_count == 4, "scan count= from trailer (got %d)",
          st.wifi_scan_count);

    /* --- connect: wrong password -> FAIL ------------------------------- */
    snprintf(arg, sizeof(arg), "%s\t%s\t%s", "Xiaomi_5G", "WPA2", "wrongpass");
    CHECK(backend_action(be, &st, NETREC_ACT_WIFI_CONNECT, arg) == 0,
          "wifi-connect (bad psk) accepted");
    CHECK(st.wifi_connecting == 1, "connect sets connecting=1 synchronously");
    CHECK(wait_until(be, &st, 8000, pred_not_connecting, &worst),
          "connect attempt finishes");
    CHECK(st.wifi == NETREC_WIFI_FAIL, "bad psk -> WIFI_FAIL (got %s)",
          netrec_wifi_name(st.wifi));
    CHECK(strstr(st.wifi_error, "pre-shared key") != NULL,
          "failure error propagated (%s)", st.wifi_error);

    /* --- connect: good password -> UP + IP ----------------------------- */
    /* First exercise the empty-SSID "connecting" state (R22 P2 self-copy). */
    setenv("STUB_EMPTY_CONNECT_SSID", "1", 1);
    setenv("STUB_CONNECT_DELAY", "0.6", 1);
    snprintf(arg, sizeof(arg), "%s\t%s\t%s", "Xiaomi_5G", "WPA2", "changeme");
    CHECK(backend_action(be, &st, NETREC_ACT_WIFI_CONNECT, arg) == 0,
          "wifi-connect (good psk, empty ssid state) accepted");
    pump(be, &st, 350, &worst);
    CHECK(st.wifi == NETREC_WIFI_CONNECTING &&
          strcmp(st.wifi_target_ssid, "Xiaomi_5G") == 0,
          "empty-ssid connecting state keeps target SSID (no self-copy clobber)");
    CHECK(wait_until(be, &st, 8000, pred_up, &worst),
          "good psk -> WIFI_UP with an IP");
    unsetenv("STUB_EMPTY_CONNECT_SSID");
    unsetenv("STUB_CONNECT_DELAY");
    CHECK(strcmp(st.ssid, "Xiaomi_5G") == 0, "ssid updated (%s)", st.ssid);
    CHECK(strcmp(st.ip, "192.168.2.50") == 0, "ip from wifi.state (%s)",
          st.ip);
    pump(be, &st, 800, &worst); /* let the follow-up wifi-status job run */
    CHECK(st.wifi_signal == 79, "wifi-status signal refresh (%d)",
          st.wifi_signal);

    /* --- disconnect ----------------------------------------------------- */
    CHECK(backend_action(be, &st, NETREC_ACT_WIFI_DISCONNECT, NULL) == 0,
          "wifi-disconnect accepted");
    pump(be, &st, 600, &worst);
    CHECK(st.wifi == NETREC_WIFI_DOWN, "disconnect -> WIFI_DOWN (%s)",
          netrec_wifi_name(st.wifi));
    CHECK(st.ip[0] == '\0', "disconnect clears the IP");

    /* --- non-blocking guarantee ---------------------------------------- */
    printf("      worst backend_poll() latency: %u ms\n", worst);
    CHECK(worst < 100, "backend_poll() never blocks >= 100 ms (worst %u ms)",
          worst);

    backend_destroy(be);
    printf("\n%s (%d failures)\n", failures ? "SHELL PROBE FAILED" : "SHELL PROBE OK",
           failures);
    return failures ? 1 : 0;
}
