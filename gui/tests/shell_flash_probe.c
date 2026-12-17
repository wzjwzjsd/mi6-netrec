/*
 * shell_flash_probe.c — host tests for the R22 backend fixes.
 *
 * Drives the real shell backend against tests/fixtures/netrec-ctl-stub.sh
 * (which replays fixtures generated from the real scripts/netrec-ctl.sh by
 * tests/fixtures/gen-flash-fixtures.sh) and asserts:
 *
 *   P0-1  flash protocol: state/percent/written/total/speed/image/dryrun/
 *         message/error parsed; legacy flash_* aliases still work; ETA derived
 *   P1-8  FLASH_CANCEL updates st->flash -> CANCELLED, clears error, stops poll
 *   P1-12 capture returns real exit codes (-2 timeout, -3 overflow, child rc)
 *         and failed flash-start/cancel/reboot/rollback surface error text
 *   P1-13 async polling: initial snapshot + periodic status/images/log/flash
 *         and rescan never block backend_poll() (measured against slow-ctl)
 *   P2    netrec_strcpy() self-copy guard
 *
 *   cd gui && ./build.sh shell-probe
 *
 * No display, no LVGL, no phone: pure backend + fixtures.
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

static char g_fixdir[512];
static char g_run[512];
static char g_flash_state[640];

static void set_env(const char *k, const char *v)
{
    if (setenv(k, v, 1) != 0)
        perror(k);
}

static void unset_env(const char *k)
{
    unsetenv(k);
}

static long read_text(const char *path, char *buf, size_t bufsz)
{
    return netrec_read_file(path, buf, bufsz);
}

static int write_text(const char *path, const char *text)
{
    FILE *fp = fopen(path, "w");
    if (!fp)
        return -1;
    fputs(text, fp);
    fclose(fp);
    return 0;
}

static int load_fixture(const char *name, char *buf, size_t bufsz)
{
    char path[768];
    snprintf(path, sizeof(path), "%s/%s", g_fixdir, name);
    return read_text(path, buf, bufsz) < 0 ? -1 : 0;
}

static int copy_fixture_to_state(const char *name)
{
    char buf[4096];
    if (load_fixture(name, buf, sizeof(buf)) < 0)
        return -1;
    return write_text(g_flash_state, buf);
}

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
        usleep(10 * 1000);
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
        usleep(10 * 1000);
    }
    return pred(st);
}

static int pred_init(const netrec_state_t *st)
{
    return st->mode[0] && st->target_part[0] && st->image_count == 2;
}

static int pred_running_50(const netrec_state_t *st)
{
    return st->flash == NETREC_FLASH_RUNNING && st->flash_percent == 50;
}

static int pred_running_eta7(const netrec_state_t *st)
{
    return st->flash == NETREC_FLASH_RUNNING && st->flash_eta_s == 7;
}

static int pred_done(const netrec_state_t *st)
{
    return st->flash == NETREC_FLASH_DONE;
}

static int pred_error(const netrec_state_t *st)
{
    return st->flash == NETREC_FLASH_ERROR;
}

static int pred_idle(const netrec_state_t *st)
{
    return st->flash == NETREC_FLASH_IDLE;
}

static int pred_scan_done(const netrec_state_t *st)
{
    return !st->scanning && st->image_count == 2;
}

static int pred_slow_ready(const netrec_state_t *st)
{
    return st->ssid[0] != '\0' && st->image_count == 1;
}

/* ---- P1-12: netrec_cmd_capture() semantics + P2 netrec_strcpy ----------- */
static void test_util(void)
{
    char out[128];

    {
        const char *a[] = { "/bin/sh", "-c", "exit 3", NULL };
        CHECK(netrec_cmd_capture(a, out, sizeof(out), 2000) == 3,
              "capture: non-zero child exit code is returned (3)");
    }
    {
        const char *a[] = { "/bin/sh", "-c", "printf hi; exit 7", NULL };
        int rc = netrec_cmd_capture(a, out, sizeof(out), 2000);
        CHECK(rc == 7 && strcmp(out, "hi") == 0,
              "capture: output captured together with exit code (rc=%d out='%s')",
              rc, out);
    }
    {
        const char *a[] = { "/bin/sh", "-c", "sleep 5", NULL };
        uint32_t t0 = netrec_now_ms();
        int rc = netrec_cmd_capture(a, out, sizeof(out), 250);
        uint32_t dt = netrec_now_ms() - t0;
        CHECK(rc == NETREC_CMD_TIMEOUT,
              "capture: timeout -> NETREC_CMD_TIMEOUT (rc=%d)", rc);
        CHECK(dt < 1800, "capture: timed-out child is killed promptly (%u ms)", dt);
    }
    {
        const char *a[] = { "/bin/sh", "-c",
                            "i=0; while [ $i -lt 2000 ]; do printf 0123456789; "
                            "i=$((i+1)); done", NULL };
        char small[32];
        int rc = netrec_cmd_capture(a, small, sizeof(small), 3000);
        CHECK(rc == NETREC_CMD_OVERFLOW,
              "capture: buffer overflow -> NETREC_CMD_OVERFLOW (rc=%d)", rc);
        CHECK(strlen(small) == sizeof(small) - 1 && small[sizeof(small) - 1] == '\0',
              "capture: overflow keeps a NUL-terminated prefix (%zu bytes)",
              strlen(small));
    }
    {
        const char *a[] = { "/nonexistent/netrec-no-such-binary", NULL };
        int rc = netrec_cmd_capture(a, out, sizeof(out), 2000);
        CHECK(rc == 127, "capture: exec failure surfaces as 127 (rc=%d)", rc);
    }
    {
        const char *a[] = { "/bin/sh", "-c", "exec 1>&-; exit 5", NULL };
        int rc = netrec_cmd_capture(a, out, sizeof(out), 2000);
        CHECK(rc == 5, "capture: child that closes stdout early is still reaped (rc=%d)",
              rc);
    }

    {
        char sbuf[16] = "selfcopy";
        netrec_strcpy(sbuf, sizeof(sbuf), sbuf);
        CHECK(strcmp(sbuf, "selfcopy") == 0,
              "netrec_strcpy: self-copy leaves the string intact (P2)");

        char tbuf[8];
        memcpy(tbuf, "abcdef", 7);
        netrec_strcpy(tbuf, 4, tbuf);
        CHECK(strcmp(tbuf, "abc") == 0,
              "netrec_strcpy: self-copy still truncates + terminates (%s)", tbuf);

        char nbuf[4];
        netrec_strcpy(nbuf, sizeof(nbuf), "abcdef");
        CHECK(strcmp(nbuf, "abc") == 0, "netrec_strcpy: normal copy truncates");
    }
}

int main(int argc, char **argv)
{
    const char *ctl = argc > 1 ? argv[1] : NULL;
    const char *run = getenv("NETREC_RUN");
    char *bargv[4];
    netrec_backend_t *be;
    netrec_state_t st;
    uint32_t worst = 0;
    char pathbuf[768];
    int rc;

    if (!ctl) {
        fprintf(stderr, "usage: %s <netrec-ctl-stub.sh>\n", argv[0]);
        return 2;
    }
    if (!run || !run[0]) {
        fprintf(stderr, "NETREC_RUN must point at a writable scratch dir\n");
        return 2;
    }
    snprintf(g_run, sizeof(g_run), "%s", run);
    snprintf(g_flash_state, sizeof(g_flash_state), "%s/flash.state", g_run);
    snprintf(g_fixdir, sizeof(g_fixdir), "%s", ctl);
    {
        char *slash = strrchr(g_fixdir, '/');
        if (slash)
            *slash = '\0';
        else
            snprintf(g_fixdir, sizeof(g_fixdir), ".");
    }
    if (mkdir(g_run, 0755) != 0 && errno != EEXIST) {
        perror("mkdir run");
        return 2;
    }

    printf("== util / capture (P1-12, P2) ==\n");
    test_util();

    bargv[0] = (char *)"shell_flash_probe";
    bargv[1] = (char *)"--ctl";
    bargv[2] = (char *)ctl;
    bargv[3] = NULL;
    be = backend_create_shell(3, bargv);
    if (!be) {
        printf("FAIL  backend_create_shell\n");
        return 1;
    }
    netrec_state_init(&st);

    printf("\n== initial async snapshot (P1-13) ==\n");
    backend_poll(be, &st); /* init only: schedules async jobs, returns at once */
    CHECK(wait_until(be, &st, 4000, pred_init, &worst),
          "initial status+images snapshot arrives via async polling");
    CHECK(strcmp(st.mode, "recovery") == 0 && st.target_part[0] &&
          st.image_count == 2,
          "status/images parsed (mode=%s target=%s images=%d)", st.mode,
          st.target_part, st.image_count);
    CHECK(backend_quiescent(be) == 1,
          "backend reports quiescent after the initial snapshot");

    printf("\n== flash ARM / START / running (P0-1) ==\n");
    CHECK(st.flash == NETREC_FLASH_IDLE, "flash starts IDLE");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_ARM, NULL) != 0,
          "FLASH_ARM without a selected image is rejected");
    CHECK(backend_action(be, &st, NETREC_ACT_SELECT_IMAGE,
                         "test-recovery.img") == 0 && st.image_selected == 0,
          "select test-recovery.img by name");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_ARM, NULL) == 0 &&
          st.flash == NETREC_FLASH_ARMED,
          "FLASH_ARM -> ARMED (image=%s total=%llu)", st.flash_image,
          (unsigned long long)st.flash_total);
    CHECK(strcmp(st.flash_image, "test-recovery.img") == 0 &&
          st.flash_total == 8388608ULL,
          "ARM fills flash_image/flash_total from the selected image");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_START, NULL) == 0 &&
          st.flash == NETREC_FLASH_RUNNING,
          "FLASH_START -> RUNNING immediately");
    CHECK(wait_until(be, &st, 3000, pred_running_50, &worst),
          "real ctl running fixture parsed (state/percent/written/...)");
    CHECK(st.flash_written == 4194304ULL && st.flash_total == 8388608ULL,
          "written/total parsed (%llu/%llu)",
          (unsigned long long)st.flash_written,
          (unsigned long long)st.flash_total);
    CHECK(st.flash_speed_bps > 41943039.0 && st.flash_speed_bps < 41943041.0,
          "speed parsed (%.0f B/s)", st.flash_speed_bps);
    CHECK(strcmp(st.flash_image, "test-recovery.img") == 0,
          "image key parsed (%s)", st.flash_image);
    CHECK(st.flash_dryrun == 1, "dryrun key parsed (=1)");
    CHECK(strcmp(st.flash_msg, "写入中 dd bs=4M conv=fsync") == 0,
          "message key parsed (%s)", st.flash_msg);
    CHECK(st.flash_eta_s == 1,
          "ETA derived from remaining bytes / speed (eta=%d)", st.flash_eta_s);
    CHECK(st.flash_error[0] == '\0', "running state has no error");

    printf("\n== idle state via flash-status (P0-1) ==\n");
    unlink(g_flash_state);
    CHECK(wait_until(be, &st, 3000, pred_idle, &worst),
          "state=idle from real ctl idle fixture -> IDLE");
    CHECK(st.flash_percent == 0 && st.flash_written == 0 &&
          st.flash_error[0] == '\0' && st.flash_msg[0] == '\0' &&
          st.flash_eta_s == -1,
          "idle clears error/message/eta and zeroes counters");
    pump(be, &st, 350, &worst);
    CHECK(st.flash == NETREC_FLASH_IDLE, "idle state is sticky (poll stopped)");

    printf("\n== done (dry-run) + ctl message + DISMISS (P0-1/P1-8) ==\n");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_START, NULL) == 0 &&
          st.flash == NETREC_FLASH_RUNNING, "restart flash for dry-run done");
    CHECK(copy_fixture_to_state("flash-status-done-dryrun.txt") == 0,
          "stage done-dryrun fixture");
    CHECK(wait_until(be, &st, 3000, pred_done, &worst),
          "done-dryrun fixture -> DONE");
    CHECK(st.flash_percent == 100 && st.flash_written == 8388608ULL &&
          st.flash_dryrun == 1,
          "done dry-run fields (pct=%d written=%llu dryrun=%d)",
          st.flash_percent, (unsigned long long)st.flash_written,
          st.flash_dryrun);
    CHECK(strcmp(st.flash_msg, "试运行完成（未写入设备）") == 0,
          "done message from ctl (%s)", st.flash_msg);
    CHECK(st.flash_error[0] == '\0' && st.flash_eta_s == -1,
          "done clears error and eta");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_DISMISS, NULL) == 0,
          "DISMISS accepted");
    CHECK(st.flash == NETREC_FLASH_IDLE && st.flash_percent == 0 &&
          st.flash_written == 0 && st.flash_total == 0 &&
          st.flash_image[0] == '\0' && st.flash_msg[0] == '\0' &&
          st.flash_error[0] == '\0' && st.flash_eta_s == -1,
          "DISMISS resets flash fields and returns to IDLE");

    printf("\n== done (real write, dryrun=0) ==\n");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_START, NULL) == 0,
          "start flash for real-write done fixture");
    CHECK(copy_fixture_to_state("flash-status-done-real.txt") == 0,
          "stage done-real fixture");
    CHECK(wait_until(be, &st, 3000, pred_done, &worst),
          "done-real fixture -> DONE");
    CHECK(st.flash_dryrun == 0 && st.flash_speed_bps == 8388608.0 &&
          st.flash_percent == 100,
          "real-write done fields (dryrun=%d speed=%.0f)", st.flash_dryrun,
          st.flash_speed_bps);
    CHECK(strcmp(st.flash_msg, "写入完成（未回读校验，请人工核对）") == 0,
          "real-write done message from ctl (%s)", st.flash_msg);
    backend_action(be, &st, NETREC_ACT_FLASH_DISMISS, NULL);

    printf("\n== error state from ctl (dd failure, P0-1) ==\n");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_START, NULL) == 0,
          "start flash for error fixture");
    CHECK(copy_fixture_to_state("flash-status-error-real.txt") == 0,
          "stage error-real fixture");
    CHECK(wait_until(be, &st, 3000, pred_error, &worst),
          "error-real fixture -> ERROR");
    CHECK(strcmp(st.flash_error, "dd 写入失败（offset 0）") == 0,
          "error text from ctl parsed (%s)", st.flash_error);
    CHECK(st.flash_percent == 0 && st.flash_dryrun == 0 &&
          st.flash_eta_s == -1,
          "error fields (pct=%d dryrun=%d eta=%d)", st.flash_percent,
          st.flash_dryrun, st.flash_eta_s);
    backend_action(be, &st, NETREC_ACT_FLASH_DISMISS, NULL);

    printf("\n== flash-start failure surfaces ctl error (P1-12) ==\n");
    set_env("STUB_FLASH_START_FAIL", "1");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_ARM, NULL) == 0,
          "ARM for failing start");
    rc = backend_action(be, &st, NETREC_ACT_FLASH_START, NULL);
    unset_env("STUB_FLASH_START_FAIL");
    CHECK(rc != 0, "failed flash-start returns non-zero (rc=%d)", rc);
    CHECK(st.flash == NETREC_FLASH_ERROR,
          "failed flash-start -> ERROR (not RUNNING) (%s)",
          netrec_flash_name(st.flash));
    CHECK(strstr(st.flash_error, "镜像不存在") != NULL,
          "ctl error text propagated (%s)", st.flash_error);
    CHECK(strcmp(st.flash_image, "test-recovery.img") == 0,
          "image kept on start failure (%s)", st.flash_image);
    pump(be, &st, 400, &worst);
    CHECK(st.flash == NETREC_FLASH_ERROR,
          "error state from failed start is not clobbered by polling");
    backend_action(be, &st, NETREC_ACT_FLASH_DISMISS, NULL);

    printf("\n== FLASH_CANCEL updates state + UI fields (P1-8) ==\n");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_START, NULL) == 0,
          "start flash before cancel");
    CHECK(copy_fixture_to_state("flash-status-running.txt") == 0,
          "stage running fixture before cancel");
    CHECK(wait_until(be, &st, 3000, pred_running_50, &worst),
          "running state reached before cancel");
    rc = backend_action(be, &st, NETREC_ACT_FLASH_CANCEL, NULL);
    CHECK(rc == 0, "FLASH_CANCEL accepted (rc=%d)", rc);
    CHECK(st.flash == NETREC_FLASH_CANCELLED,
          "cancel immediately sets st->flash=CANCELLED (%s)",
          netrec_flash_name(st.flash));
    CHECK(st.flash_error[0] == '\0', "cancel clears the error text");
    CHECK(strcmp(st.flash_msg, "已中止") == 0,
          "cancel carries the ctl message (%s)", st.flash_msg);
    CHECK(st.flash_percent == 50 && st.flash_written == 4194304ULL &&
          st.flash_eta_s == -1,
          "cancel preserves progress and clears ETA (pct=%d written=%llu)",
          st.flash_percent, (unsigned long long)st.flash_written);
    pump(be, &st, 450, &worst);
    CHECK(st.flash == NETREC_FLASH_CANCELLED,
          "cancelled state is stable (progress polling stopped)");
    backend_action(be, &st, NETREC_ACT_FLASH_DISMISS, NULL);

    printf("\n== FLASH_CANCEL failure surfaces error (P1-12) ==\n");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_START, NULL) == 0,
          "start flash for failing cancel");
    CHECK(copy_fixture_to_state("flash-status-running.txt") == 0 &&
          wait_until(be, &st, 3000, pred_running_50, &worst),
          "running state reached before failing cancel");
    set_env("STUB_FLASH_CANCEL_FAIL", "1");
    rc = backend_action(be, &st, NETREC_ACT_FLASH_CANCEL, NULL);
    unset_env("STUB_FLASH_CANCEL_FAIL");
    CHECK(rc != 0, "failed flash-cancel returns non-zero (rc=%d)", rc);
    CHECK(st.flash == NETREC_FLASH_ERROR &&
          strstr(st.flash_error, "中止失败") != NULL,
          "cancel failure -> ERROR + ctl error (%s)", st.flash_error);
    backend_action(be, &st, NETREC_ACT_FLASH_DISMISS, NULL);

    printf("\n== legacy flash_* key names still parse (P0-1 compat) ==\n");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_START, NULL) == 0,
          "start flash for legacy fixture");
    CHECK(copy_fixture_to_state("flash-status-legacy-running.txt") == 0,
          "stage legacy-running fixture");
    CHECK(wait_until(be, &st, 3000, pred_running_eta7, &worst),
          "legacy flash_* keys parsed (flash_eta=7 honoured)");
    CHECK(st.flash == NETREC_FLASH_RUNNING && st.flash_percent == 50 &&
          st.flash_written == 4194304ULL && st.flash_total == 8388608ULL &&
          st.flash_dryrun == 1 &&
          strcmp(st.flash_image, "test-recovery.img") == 0 &&
          strcmp(st.flash_msg, "写入中 dd bs=4M conv=fsync") == 0,
          "legacy flash/flash_percent/flash_written/flash_* all parsed");
    backend_action(be, &st, NETREC_ACT_FLASH_DISMISS, NULL);

    printf("\n== reboot / rollback failures are surfaced (P1-12) ==\n");
    set_env("STUB_REBOOT_FAIL", "1");
    rc = backend_action(be, &st, NETREC_ACT_REBOOT_RECOVERY, NULL);
    unset_env("STUB_REBOOT_FAIL");
    CHECK(rc != 0, "failed reboot recovery returns non-zero (rc=%d)", rc);
    CHECK(strstr(st.action_error, "未找到 misc 分区") != NULL,
          "reboot failure shown in action_error (%s)", st.action_error);
    rc = backend_action(be, &st, NETREC_ACT_REBOOT_SYSTEM, NULL);
    CHECK(rc == 0 && st.action_error[0] == '\0',
          "successful reboot clears action_error (rc=%d)", rc);
    {
        char rb[64] = "";
        snprintf(pathbuf, sizeof(pathbuf), "%s/reboot.called", g_run);
        read_text(pathbuf, rb, sizeof(rb));
        CHECK(strncmp(rb, "system", 6) == 0,
              "reboot action passes the target to ctl (%s)", rb);
    }
    set_env("STUB_ROLLBACK_FAIL", "1");
    rc = backend_action(be, &st, NETREC_ACT_ROLLBACK_START, NULL);
    unset_env("STUB_ROLLBACK_FAIL");
    CHECK(rc != 0 && st.rollback_done == 1 && st.rollback_running == 0,
          "failed rollback returns non-zero and marks done (rc=%d)", rc);
    CHECK(strcmp(st.rollback_msg, "备份镜像不存在") == 0,
          "rollback failure message from ctl (%s)", st.rollback_msg);
    CHECK(strstr(st.action_error, "回滚启动失败") != NULL,
          "rollback failure shown in action_error (%s)", st.action_error);
    rc = backend_action(be, &st, NETREC_ACT_ROLLBACK_START, NULL);
    CHECK(rc == 0 && st.rollback_running == 1 && st.rollback_done == 0 &&
          strcmp(st.rollback_msg, "回滚执行中") == 0 &&
          st.action_error[0] == '\0',
          "successful rollback-start applies ctl state (msg=%s)",
          st.rollback_msg);

    printf("\n== RESCAN is async (P1-13) ==\n");
    {
        uint32_t t0 = netrec_now_ms();
        rc = backend_action(be, &st, NETREC_ACT_RESCAN, NULL);
        uint32_t dt = netrec_now_ms() - t0;
        CHECK(rc == 0 && st.scanning == 1,
              "RESCAN returns immediately and sets scanning=1 (%u ms)", dt);
        CHECK(dt < 100, "RESCAN action itself does not block (%u ms)", dt);
        CHECK(wait_until(be, &st, 4000, pred_scan_done, &worst),
              "async scan-images job completes");
        CHECK(st.image_count == 2 && st.action_error[0] == '\0',
              "scan-images output parsed, no error");
    }

    printf("\n== fast backend worst backend_poll() latency: %u ms ==\n", worst);
    CHECK(worst < 100, "backend_poll() never blocks >= 100 ms (worst %u ms)",
          worst);

    backend_destroy(be);

    printf("\n== slow-ctl fixture: non-blocking periodic polling (P1-13) ==\n");
    {
        char slow_ctl[768];
        char slow_run[640];
        netrec_backend_t *sb;
        netrec_state_t sst;
        uint32_t slow_worst = 0, t_start, ready_ms = 0;
        int calls = 0, ready = 0;

        snprintf(slow_ctl, sizeof(slow_ctl), "%s/netrec-ctl-slow.sh", g_fixdir);
        snprintf(slow_run, sizeof(slow_run), "%s/slow", g_run);
        mkdir(slow_run, 0755);
        set_env("NETREC_RUN", slow_run);
        {
            char *sargv[4];
            sargv[0] = (char *)"shell_flash_probe_slow";
            sargv[1] = (char *)"--ctl";
            sargv[2] = slow_ctl;
            sargv[3] = NULL;
            sb = backend_create_shell(3, sargv);
        }
        netrec_state_init(&sst);
        t_start = netrec_now_ms();
        backend_poll(sb, &sst); /* init: schedules slow status/images/log */
        CHECK(backend_quiescent(sb) == 0,
              "slow initial jobs pending -> quiescent=0");
        while (netrec_now_ms() - t_start < 6000) {
            uint32_t t0 = netrec_now_ms();
            backend_poll(sb, &sst);
            uint32_t dt = netrec_now_ms() - t0;
            calls++;
            if (dt > slow_worst)
                slow_worst = dt;
            if (!ready && pred_slow_ready(&sst)) {
                ready = 1;
                ready_ms = netrec_now_ms() - t_start;
                break;
            }
            usleep(10 * 1000);
        }
        CHECK(ready, "slow status (600 ms) + images (800 ms) eventually land");
        CHECK(ready_ms >= 1000,
              "fixture really was slow: snapshot took %u ms", ready_ms);
        CHECK(calls >= 40,
              "UI loop kept running while ctl was busy (%d poll calls)", calls);
        CHECK(slow_worst < 100,
              "slow ctl never blocks backend_poll() (worst %u ms, baseline was 1718 ms)",
              slow_worst);
        CHECK(strcmp(sst.ssid, "SlowAP") == 0 && sst.image_count == 1 &&
              sst.flash_dryrun == 1,
              "slow status + images parsed (ssid=%s images=%d)", sst.ssid,
              sst.image_count);

        /* flash polling runs in its own slot while a slow status is in flight */
        CHECK(backend_action(sb, &sst, NETREC_ACT_SELECT_IMAGE, "slow.img") == 0 &&
              backend_action(sb, &sst, NETREC_ACT_FLASH_ARM, NULL) == 0 &&
              backend_action(sb, &sst, NETREC_ACT_FLASH_START, NULL) == 0,
              "slow backend: select + ARM + START accepted");
        {
            uint32_t t0 = netrec_now_ms();
            while (netrec_now_ms() - t0 < 2500 &&
                   !(sst.flash == NETREC_FLASH_RUNNING &&
                     sst.flash_percent == 50)) {
                uint32_t p0 = netrec_now_ms();
                backend_poll(sb, &sst);
                uint32_t dt = netrec_now_ms() - p0;
                calls++;
                if (dt > slow_worst)
                    slow_worst = dt;
                usleep(10 * 1000);
            }
        }
        CHECK(sst.flash == NETREC_FLASH_RUNNING && sst.flash_percent == 50,
              "flash progress arrives while status/images are slow (pct=%d)",
              sst.flash_percent);
        CHECK(slow_worst < 100,
              "flash polling + slow general jobs stay non-blocking (worst %u ms)",
              slow_worst);
        backend_destroy(sb);
        unset_env("NETREC_RUN");
    }

    printf("\n%s (%d failures)\n",
           failures ? "SHELL FLASH PROBE FAILED" : "SHELL FLASH PROBE OK",
           failures);
    return failures ? 1 : 0;
}
