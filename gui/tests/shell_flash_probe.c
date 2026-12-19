/*
 * shell_flash_probe.c — host tests for backend_shell v3 against
 * tests/fixtures/netrec-ctl-stub.sh (flash fixtures generated from the real
 * scripts/netrec-ctl.sh by gen-flash-fixtures.sh).
 *
 * Covers: async initial snapshot, image-check/delete, flash start/cancel/
 * clear/error/done state parsing, lock-busy, backup list/start cache/stream
 * offer/errors/cancel, restore check/start/danger/cancel/verify-failed,
 * reboot/rollback error surfacing, rescan async, non-blocking slow ctl.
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
static char g_backup_state[640];
static char g_restore_state[640];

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

static int copy_fixture_to(const char *name, const char *dest)
{
    char buf[4096];
    if (load_fixture(name, buf, sizeof(buf)) < 0)
        return -1;
    return write_text(dest, buf);
}

static int copy_fixture_to_state(const char *name)
{
    return copy_fixture_to(name, g_flash_state);
}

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
    return st->mode[0] && st->target_part[0] && st->image_count == 2 &&
           st->backup_count == 2 && st->pref_theme[0];
}

static int pred_running_50(const netrec_state_t *st)
{
    return st->flash == NETREC_FLASH_RUNNING && st->flash_percent == 50;
}

static int pred_done(const netrec_state_t *st)
{
    return st->flash == NETREC_FLASH_DONE;
}

static int pred_error(const netrec_state_t *st)
{
    return st->flash == NETREC_FLASH_ERROR;
}

static int pred_cancelled(const netrec_state_t *st)
{
    return st->flash == NETREC_FLASH_CANCELLED;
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
    return st->ssid[0] != '\0' && st->image_count == 1 &&
           st->backup_count == 1 && st->pref_theme[0] != '\0';
}

static int pred_backup_running_50(const netrec_state_t *st)
{
    return st->backup_state == NETREC_OP_RUNNING && st->backup_percent == 50;
}

static int pred_backup_offer(const netrec_state_t *st)
{
    return st->backup_state == NETREC_OP_OFFER && st->backup_url[0] != '\0';
}

static int pred_backup_done(const netrec_state_t *st)
{
    return st->backup_state == NETREC_OP_DONE;
}

static int pred_backup_cancelled(const netrec_state_t *st)
{
    return st->backup_state == NETREC_OP_CANCELLED;
}

static int pred_restore_running_50(const netrec_state_t *st)
{
    return st->restore_state == NETREC_OP_RUNNING && st->restore_percent == 50;
}

static int pred_restore_done(const netrec_state_t *st)
{
    return st->restore_state == NETREC_OP_DONE;
}

static int pred_restore_cancelled(const netrec_state_t *st)
{
    return st->restore_state == NETREC_OP_CANCELLED;
}

static int pred_restore_error(const netrec_state_t *st)
{
    return st->restore_state == NETREC_OP_ERROR;
}

/* generic async action completion waiters */
static int wait_action_err(netrec_backend_t *be, netrec_state_t *st,
                           const char *token, uint32_t *worst)
{
    uint32_t deadline = netrec_now_ms() + 4000;
    while ((int32_t)(deadline - netrec_now_ms()) > 0) {
        uint32_t t0 = netrec_now_ms();
        backend_poll(be, st);
        uint32_t dt = netrec_now_ms() - t0;
        if (worst && dt > *worst) *worst = dt;
        if (strcmp(st->action_error_token, token) == 0)
            return 1;
        usleep(10 * 1000);
    }
    return strcmp(st->action_error_token, token) == 0;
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
    snprintf(g_backup_state, sizeof(g_backup_state), "%s/backup.state", g_run);
    snprintf(g_restore_state, sizeof(g_restore_state), "%s/restore.state", g_run);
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

    printf("\n== initial async snapshot ==\n");
    backend_poll(be, &st);
    {
        uint32_t deadline = netrec_now_ms() + 4000;
        while (!backend_quiescent(be) && (int32_t)(deadline - netrec_now_ms()) > 0) {
            uint32_t t0 = netrec_now_ms();
            backend_poll(be, &st);
            uint32_t dt = netrec_now_ms() - t0;
            if (dt > worst) worst = dt;
            usleep(10 * 1000);
        }
    }
    CHECK(pred_init(&st),
          "initial status/images/backups/prefs snapshot arrives asynchronously");
    CHECK(strcmp(st.mode, "recovery") == 0 && st.target_part[0] &&
          st.image_count == 2 && st.backup_count == 2,
          "snapshot parsed (mode=%s images=%d backups=%d)", st.mode,
          st.image_count, st.backup_count);
    CHECK(backend_quiescent(be) == 1,
          "backend reports quiescent after the initial snapshot");

    printf("\n== image-check / image-delete ==\n");
    CHECK(backend_action(be, &st, NETREC_ACT_SELECT_IMAGE,
                         "test-recovery.img") == 0 && st.image_selected == 0,
          "select test-recovery.img by name");
    CHECK(backend_action(be, &st, NETREC_ACT_SELECT_TARGET, "recovery") == 0 &&
          strcmp(st.image_target, "recovery") == 0,
          "select target recovery");
    CHECK(backend_action(be, &st, NETREC_ACT_IMAGE_CHECK, NULL) == 0,
          "image-check accepted");
    {
        int ok = 0;
        for (int i = 0; i < 200; i++) {
            backend_poll(be, &st);
            if (st.image_check_valid) { ok = 1; break; }
            usleep(10 * 1000);
        }
        CHECK(ok && st.image_check_ok == 1 &&
              strcmp(st.image_check_name, "test-recovery.img") == 0 &&
              strcmp(st.image_check_target, "recovery") == 0 &&
              st.image_check_size == 8388608 &&
              strcmp(st.image_check_md5, "0123456789abcdef0123456789abcdef") == 0,
              "image-check parsed (ok=%d name=%s size=%llu)", st.image_check_ok,
              st.image_check_name, (unsigned long long)st.image_check_size);
    }
    CHECK(backend_action(be, &st, NETREC_ACT_IMAGE_CHECK, "missing.img") == 0,
          "image-check missing accepted");
    CHECK(wait_action_err(be, &st, "not-found", &worst),
          "missing image-check -> not-found token (%s)", st.action_error_token);
    CHECK(st.image_check_ok == 0 && st.image_check_error[0] &&
          st.action_error[0],
          "image-check failure mapped to friendly text (%s)", st.action_error);

    set_env("STUB_LOCK_BUSY", "1");
    CHECK(backend_action(be, &st, NETREC_ACT_IMAGE_DELETE,
                         "netrec-nura-r22.img") == 0,
          "image-delete accepted (lock busy)");
    CHECK(wait_action_err(be, &st, "lock-busy", &worst),
          "image-delete lock-busy surfaced (%s)", st.action_error_token);
    CHECK(strcmp(st.lock, "flash") == 0 &&
          strcmp(st.lock_owner, "web") == 0 &&
          strstr(st.lock_message, "网页端") != NULL,
          "lock-busy parsed into state (lock=%s owner=%s msg=%s)", st.lock,
          st.lock_owner, st.lock_message);
    unset_env("STUB_LOCK_BUSY");
    CHECK(backend_action(be, &st, NETREC_ACT_IMAGE_DELETE,
                         "netrec-nura-r22.img") == 0,
          "image-delete accepted");
    {
        int ok = 0;
        for (int i = 0; i < 200; i++) {
            backend_poll(be, &st);
            if (st.action_error[0] == '\0') { ok = 1; break; }
            usleep(10 * 1000);
        }
        CHECK(ok, "image-delete success clears action_error");
    }

    printf("\n== flash start / running / done / clear ==\n");
    CHECK(st.flash == NETREC_FLASH_IDLE, "flash starts IDLE");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_START, "dryrun=1") == 0 &&
          st.flash == NETREC_FLASH_RUNNING,
          "FLASH_START -> RUNNING immediately");
    CHECK(wait_until(be, &st, 3000, pred_running_50, &worst),
          "running fixture parsed (state/percent/written/total/speed)");
    CHECK(st.flash_written == 4194304ULL && st.flash_total == 8388608ULL &&
          st.flash_speed_bps > 41943039.0 && st.flash_speed_bps < 41943041.0,
          "written/total/speed parsed (%llu/%llu %.0f)",
          (unsigned long long)st.flash_written,
          (unsigned long long)st.flash_total, st.flash_speed_bps);
    CHECK(strcmp(st.flash_image, "test-recovery.img") == 0 &&
          strcmp(st.flash_target, "recovery") == 0 &&
          st.flash_dryrun == 1,
          "image/target/dryrun parsed (image=%s target=%s dry=%d)",
          st.flash_image, st.flash_target, st.flash_dryrun);
    CHECK(st.flash_eta_s == 1, "ETA derived from remaining bytes / speed (eta=%d)",
          st.flash_eta_s);
    CHECK(st.flash_error[0] == '\0', "running state has no error");

    pump(be, &st, 120, &worst);
    CHECK(copy_fixture_to_state("flash-status-done-dryrun.txt") == 0,
          "stage done-dryrun fixture");
    CHECK(wait_until(be, &st, 3000, pred_done, &worst),
          "done-dryrun fixture -> DONE");
    CHECK(st.flash_percent == 100 && st.flash_written == 8388608ULL &&
          st.flash_dryrun == 1 && st.flash_verified == 1,
          "done dry-run fields (pct=%d verified=%d)", st.flash_percent,
          st.flash_verified);
    CHECK(strcmp(st.flash_msg, "试运行完成（未写入设备）") == 0,
          "done message from ctl (%s)", st.flash_msg);
    CHECK(st.flash_error[0] == '\0' && st.flash_finished_at[0] != '\0' &&
          st.flash_duration_s > 0.0,
          "done sets finished_at/duration (%s %.2fs)", st.flash_finished_at,
          st.flash_duration_s);
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_CLEAR, NULL) == 0,
          "FLASH_CLEAR accepted");
    CHECK(wait_until(be, &st, 2000, pred_idle, &worst),
          "FLASH_CLEAR -> IDLE");
    CHECK(st.flash_percent == 0 && st.flash_written == 0 &&
          st.flash_total == 0 && st.flash_image[0] == '\0' &&
          st.flash_msg[0] == '\0' && st.flash_verified == -1,
          "FLASH_CLEAR resets flash fields");

    printf("\n== done (real write) + error + verify-failed ==\n");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_START, "dryrun=0") == 0 &&
          st.flash == NETREC_FLASH_RUNNING && st.flash_dryrun == 0,
          "FLASH_START dryrun=0 -> RUNNING");
    CHECK(wait_until(be, &st, 3000, pred_running_50, &worst) &&
          st.flash_dryrun == 0,
          "real-write running fixture keeps dryrun=0");
    CHECK(copy_fixture_to_state("flash-status-done-real.txt") == 0,
          "stage done-real fixture");
    CHECK(wait_until(be, &st, 3000, pred_done, &worst),
          "done-real fixture -> DONE");
    CHECK(st.flash_dryrun == 0 && st.flash_verified == 1 &&
          strcmp(st.flash_msg, "写入完成（已回读校验）") == 0,
          "real-write done fields (dry=%d verified=%d msg=%s)", st.flash_dryrun,
          st.flash_verified, st.flash_msg);
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_CLEAR, NULL) == 0 &&
          wait_until(be, &st, 2000, pred_idle, &worst),
          "clear after real-write done");

    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_START, "dryrun=0") == 0 &&
          wait_until(be, &st, 3000, pred_running_50, &worst),
          "start flash for error fixture");
    CHECK(copy_fixture_to_state("flash-status-error-real.txt") == 0,
          "stage error-real fixture");
    CHECK(wait_until(be, &st, 3000, pred_error, &worst),
          "error-real fixture -> ERROR");
    CHECK(strcmp(st.flash_error_token, "io-error") == 0 &&
          strstr(st.flash_error, "读写设备失败") != NULL,
          "error token mapped to friendly text (token=%s text=%s)",
          st.flash_error_token, st.flash_error);
    CHECK(st.flash_eta_s == 0, "error clears ETA (%d)", st.flash_eta_s);
    backend_action(be, &st, NETREC_ACT_FLASH_CLEAR, NULL);
    wait_until(be, &st, 2000, pred_idle, &worst);

    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_START, "dryrun=0") == 0 &&
          wait_until(be, &st, 3000, pred_running_50, &worst),
          "start flash for verify-failed fixture");
    write_text(g_flash_state,
        "state=error\npercent=100\nwritten=8388608\ntotal=8388608\nspeed=0\n"
        "image=test-recovery.img\ntarget=recovery\ndryrun=0\nphase=verify\n"
        "verify_md5=00000000000000000000000000000000\n"
        "image_md5=e8e80b7d5f0ade52272a0cb69e56529f\n"
        "error=回读校验失败（md5 不一致）\nerror_token=verify-failed\n"
        "message=回读校验失败（md5 不一致）\n");
    CHECK(wait_until(be, &st, 3000, pred_error, &worst),
          "verify-failed state -> ERROR");
    CHECK(strcmp(st.flash_error_token, "verify-failed") == 0 &&
          st.flash_verified == 0 &&
          strstr(st.flash_error, "核对不一致") != NULL,
          "verify-failed not reported as success (verified=%d text=%s)",
          st.flash_verified, st.flash_error);
    backend_action(be, &st, NETREC_ACT_FLASH_CLEAR, NULL);
    wait_until(be, &st, 2000, pred_idle, &worst);

    printf("\n== flash-start failures + lock-busy ==\n");
    set_env("STUB_FLASH_START_FAIL", "1");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_START, "dryrun=1") == 0,
          "start accepted (failing stub)");
    CHECK(wait_until(be, &st, 3000, pred_error, &worst),
          "failed flash-start -> ERROR (not RUNNING)");
    unset_env("STUB_FLASH_START_FAIL");
    CHECK(strcmp(st.flash_error_token, "not-found") == 0 &&
          strstr(st.flash_error, "找不到文件") != NULL,
          "ctl error token propagated (%s / %s)", st.flash_error_token,
          st.flash_error);
    pump(be, &st, 300, &worst);
    CHECK(st.flash == NETREC_FLASH_ERROR,
          "error state from failed start is not clobbered by polling");
    backend_action(be, &st, NETREC_ACT_FLASH_CLEAR, NULL);
    wait_until(be, &st, 2000, pred_idle, &worst);

    set_env("STUB_LOCK_BUSY", "1");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_START, "dryrun=0") == 0,
          "start accepted (lock busy)");
    CHECK(wait_until(be, &st, 3000, pred_error, &worst),
          "lock-busy flash-start -> ERROR");
    unset_env("STUB_LOCK_BUSY");
    CHECK(strcmp(st.flash_error_token, "lock-busy") == 0 &&
          strcmp(st.lock, "flash") == 0 &&
          strcmp(st.lock_owner, "web") == 0,
          "lock-busy parsed into flash error + lock state (owner=%s)",
          st.lock_owner);
    CHECK(strcmp(st.action_error_token, "lock-busy") == 0,
          "lock-busy surfaced in action_error_token");
    backend_action(be, &st, NETREC_ACT_FLASH_CLEAR, NULL);
    wait_until(be, &st, 2000, pred_idle, &worst);

    printf("\n== flash cancel + cancel failure ==\n");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_START, "dryrun=1") == 0 &&
          wait_until(be, &st, 3000, pred_running_50, &worst),
          "running before cancel");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_CANCEL, NULL) == 0,
          "FLASH_CANCEL accepted");
    CHECK(wait_until(be, &st, 3000, pred_cancelled, &worst),
          "cancel -> CANCELLED");
    CHECK(strcmp(st.flash_msg, "已中止（未完成）") == 0 &&
          st.flash_error[0] == '\0' && st.flash_percent == 50 &&
          st.flash_written == 4194304ULL && st.flash_verified == -1,
          "cancel fields (msg=%s pct=%d verified=%d)", st.flash_msg,
          st.flash_percent, st.flash_verified);
    backend_action(be, &st, NETREC_ACT_FLASH_CLEAR, NULL);
    wait_until(be, &st, 2000, pred_idle, &worst);

    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_START, "dryrun=1") == 0 &&
          wait_until(be, &st, 3000, pred_running_50, &worst),
          "running before failing cancel");
    set_env("STUB_FLASH_CANCEL_FAIL", "1");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_CANCEL, NULL) == 0,
          "failing FLASH_CANCEL accepted");
    CHECK(wait_until(be, &st, 3000, pred_error, &worst),
          "cancel failure -> ERROR");
    unset_env("STUB_FLASH_CANCEL_FAIL");
    CHECK(strcmp(st.flash_error_token, "io-error") == 0 &&
          strstr(st.flash_error, "读写设备失败") != NULL,
          "cancel failure error surfaced (%s)", st.flash_error);
    backend_action(be, &st, NETREC_ACT_FLASH_CLEAR, NULL);
    wait_until(be, &st, 2000, pred_idle, &worst);

    printf("\n== legacy flash_* keys still parse ==\n");
    CHECK(backend_action(be, &st, NETREC_ACT_FLASH_START, "dryrun=1") == 0,
          "start for legacy fixture");
    CHECK(copy_fixture_to_state("flash-status-legacy-running.txt") == 0,
          "stage legacy-running fixture");
    CHECK(wait_until(be, &st, 3000, pred_running_50, &worst),
          "legacy flash_* keys parsed");
    CHECK(st.flash == NETREC_FLASH_RUNNING && st.flash_written == 4194304ULL &&
          st.flash_total == 8388608ULL && st.flash_dryrun == 1 &&
          strcmp(st.flash_image, "test-recovery.img") == 0,
          "legacy fields parsed (image=%s dry=%d)", st.flash_image,
          st.flash_dryrun);
    backend_action(be, &st, NETREC_ACT_FLASH_CLEAR, NULL);
    wait_until(be, &st, 2000, pred_idle, &worst);

    printf("\n== backup cache / errors / cancel / stream offer ==\n");
    CHECK(backend_action(be, &st, NETREC_ACT_BACKUP_START,
                         "recovery\tcache\t\t0") == 0,
          "backup-start cache accepted");
    CHECK(wait_until(be, &st, 4000, pred_backup_running_50, &worst),
          "backup cache running fixture parsed (pct=%d)", st.backup_percent);
    CHECK(strcmp(st.backup_partition, "recovery") == 0 &&
          strcmp(st.backup_dest, "cache") == 0 &&
          st.backup_total == 67108864ULL && st.backup_speed_bps > 0,
          "backup fields (part=%s dest=%s total=%llu)", st.backup_partition,
          st.backup_dest, (unsigned long long)st.backup_total);
    write_text(g_backup_state,
        "state=done\npercent=100\nwritten=67108864\ntotal=67108864\nspeed=16777216\n"
        "partition=recovery\nname=recovery-20261217.img\ndest=cache\n"
        "md5=7e2c9a1b4d6f8035a1c2e3d4f5b6a7c8\nphase=done\nerror=\n"
        "message=备份完成\nopid=op-bk1\nowner=gui\ntoken=\nexpires_at=\n"
        "expires_in=0\nurl=\n");
    CHECK(wait_until(be, &st, 4000, pred_backup_done, &worst),
          "backup done fixture -> DONE");
    CHECK(st.backup_percent == 100 &&
          strcmp(st.backup_msg, "备份完成") == 0 &&
          strcmp(st.backup_md5, "7e2c9a1b4d6f8035a1c2e3d4f5b6a7c8") == 0,
          "backup done fields (msg=%s md5=%s)", st.backup_msg, st.backup_md5);

    CHECK(backend_action(be, &st, NETREC_ACT_BACKUP_START,
                         "recovery\tcache\t\t0") == 0 &&
          wait_until(be, &st, 4000, pred_backup_running_50, &worst),
          "backup running before cancel");
    CHECK(backend_action(be, &st, NETREC_ACT_BACKUP_CANCEL, NULL) == 0,
          "backup-cancel accepted");
    CHECK(wait_until(be, &st, 4000, pred_backup_cancelled, &worst),
          "backup cancel -> CANCELLED");
    CHECK(strcmp(st.backup_msg, "已取消（未完成）") == 0 &&
          st.backup_error[0] == '\0',
          "backup cancel msg (%s)", st.backup_msg);

    set_env("STUB_BACKUP_EXISTS", "1");
    CHECK(backend_action(be, &st, NETREC_ACT_BACKUP_START,
                         "recovery\tcache\trecovery-orig.img\t0") == 0,
          "backup-start (exists) accepted");
    CHECK(wait_action_err(be, &st, "exists", &worst),
          "backup exists -> exists token");
    CHECK(strcmp(st.backup_error_token, "exists") == 0 &&
          strstr(st.backup_error, "同名备份已存在") != NULL,
          "backup exists mapped (%s)", st.backup_error);
    CHECK(backend_action(be, &st, NETREC_ACT_BACKUP_START,
                         "recovery\tcache\trecovery-orig.img\t1") == 0 &&
          wait_until(be, &st, 4000, pred_backup_running_50, &worst),
          "backup overwrite=1 accepted");
    unset_env("STUB_BACKUP_EXISTS");

    CHECK(backend_action(be, &st, NETREC_ACT_BACKUP_START,
                         "system\tcache\t\t0") == 0,
          "backup-start system cache accepted");
    CHECK(wait_action_err(be, &st, "stream-only", &worst),
          "system cache -> stream-only token");
    CHECK(strcmp(st.backup_error_token, "stream-only") == 0 &&
          strstr(st.backup_error, "只能直接保存到电脑") != NULL,
          "stream-only mapped (%s)", st.backup_error);

    CHECK(backend_action(be, &st, NETREC_ACT_BACKUP_START,
                         "system\tstream\t\t0") == 0,
          "backup-start system stream accepted");
    CHECK(wait_until(be, &st, 4000, pred_backup_offer, &worst),
          "stream offer state reached");
    CHECK(strcmp(st.backup_state == NETREC_OP_OFFER ? "offer" : "?",
                 "offer") == 0 &&
          strstr(st.backup_url, "/api/backups/stream?token=") != NULL &&
          st.backup_token[0] != '\0' && st.backup_expires_in > 0 &&
          st.backup_expires_in <= 300 &&
          strcmp(st.backup_msg, "请在电脑网页端接收") == 0,
          "stream offer fields (url=%s expires_in=%d)", st.backup_url,
          st.backup_expires_in);
    CHECK(strcmp(st.backup_dest, "stream") == 0 &&
          strcmp(st.backup_partition, "system") == 0,
          "stream offer partition/dest (part=%s dest=%s)", st.backup_partition,
          st.backup_dest);

    set_env("STUB_LOCK_BUSY", "1");
    CHECK(backend_action(be, &st, NETREC_ACT_BACKUP_START,
                         "recovery\tcache\t\t0") == 0,
          "backup-start (lock busy) accepted");
    CHECK(wait_action_err(be, &st, "lock-busy", &worst),
          "backup lock-busy surfaced");
    unset_env("STUB_LOCK_BUSY");
    CHECK(strcmp(st.backup_error_token, "lock-busy") == 0 &&
          strcmp(st.lock_owner, "web") == 0,
          "backup lock-busy fields (owner=%s)", st.lock_owner);

    printf("\n== restore check / danger / start / done / cancel ==\n");
    CHECK(backend_action(be, &st, NETREC_ACT_RESTORE_CHECK,
                         "recovery-orig.img\trecovery") == 0,
          "restore-check accepted");
    {
        int ok = 0;
        for (int i = 0; i < 300; i++) {
            backend_poll(be, &st);
            if (st.restore_check_ok && st.backup_view == NETREC_BACKUP_VIEW_RESTORE_REVIEW) {
                ok = 1;
                break;
            }
            usleep(10 * 1000);
        }
        CHECK(ok, "restore-check -> restore review view");
    }
    CHECK(strcmp(st.restore_name, "recovery-orig.img") == 0 &&
          strcmp(st.restore_partition, "recovery") == 0 &&
          st.restore_stock == 1 && st.restore_danger_required == 0 &&
          st.restore_total == 67108864ULL &&
          strcmp(st.restore_md5, "6d4f8a2c1e9b7d3f5a0c2e4b6d8f1a3c") == 0,
          "restore-check fields (name=%s stock=%d size=%llu)", st.restore_name,
          st.restore_stock, (unsigned long long)st.restore_total);
    CHECK(backend_action(be, &st, NETREC_ACT_RESTORE_CHECK,
                         "recovery-orig.img\tsystem") == 0,
          "restore-check system accepted");
    {
        int ok = 0;
        for (int i = 0; i < 300; i++) {
            backend_poll(be, &st);
            if (strcmp(st.restore_partition, "system") == 0 && st.restore_check_ok) {
                ok = 1;
                break;
            }
            usleep(10 * 1000);
        }
        CHECK(ok && st.restore_danger_required == 1,
              "system restore requires danger confirm (%d)",
              st.restore_danger_required);
    }
    CHECK(backend_action(be, &st, NETREC_ACT_RESTORE_CHECK,
                         "missing.img\trecovery") == 0,
          "restore-check missing accepted");
    CHECK(wait_action_err(be, &st, "not-found", &worst),
          "restore-check missing -> not-found token");
    CHECK(st.restore_check_ok == 0 &&
          strcmp(st.restore_error_token, "not-found") == 0 &&
          strstr(st.restore_error, "找不到文件") != NULL,
          "restore-check error mapped (%s)", st.restore_error);

    CHECK(backend_action(be, &st, NETREC_ACT_RESTORE_START,
                         "recovery-orig.img\tsystem\t0") == 0,
          "restore-start system without danger_ack accepted");
    CHECK(wait_until(be, &st, 3000, pred_restore_error, &worst),
          "restore-start system w/o danger_ack -> ERROR");
    CHECK(strcmp(st.restore_error_token, "danger-ack-required") == 0 &&
          st.backup_view == NETREC_BACKUP_VIEW_RESULT &&
          st.backup_view_restore == 1 &&
          strstr(st.restore_error, "system") != NULL,
          "restore danger-ack error mapped (%s)", st.restore_error);

    CHECK(backend_action(be, &st, NETREC_ACT_RESTORE_START,
                         "recovery-orig.img\trecovery\t0") == 0,
          "restore-start recovery accepted");
    CHECK(wait_until(be, &st, 4000, pred_restore_running_50, &worst),
          "restore running fixture parsed (pct=%d)", st.restore_percent);
    CHECK(strcmp(st.restore_name, "recovery-orig.img") == 0 &&
          strcmp(st.restore_partition, "recovery") == 0 &&
          st.restore_total == 67108864ULL &&
          st.backup_view == NETREC_BACKUP_VIEW_PROGRESS &&
          st.backup_view_restore == 1,
          "restore running fields (name=%s part=%s view=%d)",
          st.restore_name, st.restore_partition, st.backup_view);
    write_text(g_restore_state,
        "state=done\npercent=100\nwritten=67108864\ntotal=67108864\nspeed=18454937\n"
        "name=recovery-orig.img\npartition=recovery\nphase=done\n"
        "verify_md5=6d4f8a2c1e9b7d3f5a0c2e4b6d8f1a3c\n"
        "md5=6d4f8a2c1e9b7d3f5a0c2e4b6d8f1a3c\nerror=\n"
        "message=恢复完成（已回读校验）\nopid=op-rs1\nowner=gui\n");
    CHECK(wait_until(be, &st, 4000, pred_restore_done, &worst),
          "restore done fixture -> DONE");
    CHECK(st.restore_percent == 100 &&
          strcmp(st.restore_msg, "恢复完成（已回读校验）") == 0 &&
          strcmp(st.restore_verify_md5, st.restore_md5) == 0,
          "restore done fields (msg=%s)", st.restore_msg);

    CHECK(backend_action(be, &st, NETREC_ACT_RESTORE_START,
                         "recovery-orig.img\trecovery\t0") == 0 &&
          wait_until(be, &st, 4000, pred_restore_running_50, &worst),
          "restore running before cancel");
    CHECK(backend_action(be, &st, NETREC_ACT_RESTORE_CANCEL, NULL) == 0,
          "restore-cancel accepted");
    CHECK(wait_until(be, &st, 4000, pred_restore_cancelled, &worst),
          "restore cancel -> CANCELLED");
    CHECK(strcmp(st.restore_msg, "已取消（未完成）") == 0 &&
          st.restore_error[0] == '\0',
          "restore cancel msg (%s)", st.restore_msg);

    CHECK(backend_action(be, &st, NETREC_ACT_RESTORE_START,
                         "recovery-orig.img\trecovery\t0") == 0 &&
          wait_until(be, &st, 4000, pred_restore_running_50, &worst),
          "restore running before verify-failed");
    write_text(g_restore_state,
        "state=error\npercent=100\nwritten=67108864\ntotal=67108864\nspeed=0\n"
        "name=recovery-orig.img\npartition=recovery\nphase=verify\n"
        "verify_md5=00000000000000000000000000000000\n"
        "md5=6d4f8a2c1e9b7d3f5a0c2e4b6d8f1a3c\nerror=回读校验失败（md5 不一致）\n"
        "error_token=verify-failed\nmessage=回读校验失败（md5 不一致）\n");
    CHECK(wait_until(be, &st, 3000, pred_restore_error, &worst),
          "restore verify-failed -> ERROR");
    CHECK(strcmp(st.restore_error_token, "verify-failed") == 0 &&
          strstr(st.restore_error, "核对不一致") != NULL,
          "restore verify-failed not reported as success (%s)",
          st.restore_error);

    printf("\n== reboot / rollback failures are surfaced ==\n");
    set_env("STUB_REBOOT_FAIL", "1");
    rc = backend_action(be, &st, NETREC_ACT_REBOOT_RECOVERY, NULL);
    unset_env("STUB_REBOOT_FAIL");
    CHECK(rc == 0, "reboot recovery job accepted (rc=%d)", rc);
    {
        int ok = 0;
        for (int i = 0; i < 200; i++) {
            backend_poll(be, &st);
            if (strstr(st.action_error, "未找到 misc 分区") != NULL) { ok = 1; break; }
            usleep(10 * 1000);
        }
        CHECK(ok, "reboot failure shown in action_error (%s)", st.action_error);
    }
    rc = backend_action(be, &st, NETREC_ACT_REBOOT_SYSTEM, NULL);
    CHECK(rc == 0 && st.action_error[0] == '\0',
          "successful reboot clears action_error (rc=%d)", rc);
    pump(be, &st, 300, &worst);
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
    {
        int ok = 0;
        for (int i = 0; i < 200; i++) {
            backend_poll(be, &st);
            if (st.rollback_done) { ok = 1; break; }
            usleep(10 * 1000);
        }
        CHECK(ok && rc == 0 && st.rollback_running == 0 &&
              strcmp(st.rollback_msg, "备份镜像不存在") == 0,
              "failed rollback marks done + msg (%s)", st.rollback_msg);
    }
    CHECK(backend_action(be, &st, NETREC_ACT_ROLLBACK_START, NULL) == 0,
          "successful rollback-start accepted");
    {
        int ok = 0;
        for (int i = 0; i < 200; i++) {
            backend_poll(be, &st);
            if (st.rollback_running) { ok = 1; break; }
            usleep(10 * 1000);
        }
        CHECK(ok && st.rollback_done == 0 &&
              strcmp(st.rollback_msg, "回滚执行中") == 0 &&
              st.action_error[0] == '\0',
              "successful rollback-start applies ctl state (msg=%s)",
              st.rollback_msg);
    }

    printf("\n== RESCAN is async ==\n");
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

    printf("\n== slow-ctl fixture: non-blocking periodic polling ==\n");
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
        backend_poll(sb, &sst);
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
        CHECK(ready_ms >= 700,
              "fixture really was slow: snapshot took %u ms", ready_ms);
        CHECK(calls >= 30,
              "UI loop kept running while ctl was busy (%d poll calls)", calls);
        CHECK(slow_worst < 100,
              "slow ctl never blocks backend_poll() (worst %u ms)",
              slow_worst);
        CHECK(strcmp(sst.ssid, "SlowAP") == 0 && sst.image_count == 1 &&
              sst.backup_count == 1,
              "slow status + images + backups parsed (ssid=%s images=%d)",
              sst.ssid, sst.image_count);

        CHECK(backend_action(sb, &sst, NETREC_ACT_SELECT_IMAGE, "slow.img") == 0 &&
              backend_action(sb, &sst, NETREC_ACT_FLASH_START, "dryrun=1") == 0,
              "slow backend: select + START accepted");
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
