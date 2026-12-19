/*
 * backend_mock.c — deterministic host mock backend for the v3 GUI.
 *
 * Provides realistic data for every page/dialog/state so --shot and
 * tests/ui_probe work without a device.  All actions update the state
 * synchronously or through short simulated timers in backend_mock_poll().
 */
#include "backend_internal.h"
#include "backend_util.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define MOCK_FREE_SPACE  ((uint64_t)39845888ULL) /* ~38 MiB: 256 MiB /cache with 3 x 64 MiB backups */
#define PART_BOOT_SIZE   ((uint64_t)64ULL * 1024 * 1024)
#define PART_REC_SIZE    ((uint64_t)64ULL * 1024 * 1024)
#define PART_SYS_SIZE    ((uint64_t)3ULL * 1024 * 1024 * 1024)

typedef struct {
    int scanning;
    uint32_t scan_done_ms;
    int connecting;
    uint32_t connect_done_ms;
    int connect_same;
    char connect_ssid[64];
    char connect_psk[64];
    int rebooting;
    uint32_t reboot_done_ms;
    char reboot_ssid[64];
    int reboot_to_default;

    int flash_active;
    uint32_t flash_next_ms;

    int backup_active;
    uint32_t backup_next_ms;

    int offer_active;
    uint32_t offer_next_ms;

    int restore_active;
    uint32_t restore_next_ms;
    int seeded;
} mock_priv_t;

static void set_img(netrec_state_t *st, int idx, const char *name,
                    uint64_t size, const char *md5, const char *path,
                    uint64_t mtime)
{
    if (idx < 0 || idx >= NETREC_MAX_IMAGES)
        return;
    netrec_image_t *im = &st->images[idx];
    memset(im, 0, sizeof(*im));
    netrec_strcpy(im->name, sizeof(im->name), name);
    netrec_strcpy(im->path, sizeof(im->path), path);
    netrec_strcpy(im->md5, sizeof(im->md5), md5);
    im->size = size;
    im->mtime = mtime;
    im->md5_known = md5 && md5[0];
}

static void set_bk(netrec_state_t *st, int idx, const char *name,
                   const char *part, uint64_t size, const char *md5,
                   uint64_t mtime, int stock)
{
    if (idx < 0 || idx >= NETREC_MAX_BACKUPS)
        return;
    netrec_backup_t *bk = &st->backups[idx];
    memset(bk, 0, sizeof(*bk));
    netrec_strcpy(bk->name, sizeof(bk->name), name);
    netrec_strcpy(bk->partition, sizeof(bk->partition), part);
    netrec_strcpy(bk->md5, sizeof(bk->md5), md5);
    bk->size = size;
    bk->mtime = mtime;
    bk->stock = stock;
    snprintf(bk->source, sizeof(bk->source), "/cache/backups/%s", name);
}

static void mock_fill_wifi_aps(netrec_state_t *st)
{
    static const struct {
        const char *ssid;
        int dbm, pct, freq, connected;
        const char *sec;
    } aps[] = {
        { "HomeNet-5G",   -48, 82, 5745, 1, "WPA2" },
        { "HomeNet-2.4G", -55, 74, 2437, 0, "WPA2" },
        { "Guest-Open",   -63, 68, 2412, 0, "OPEN" },
        { "OfficeNet",    -70, 52, 5180, 0, "WPA2" },
        { "Cafe-Free",    -78, 34, 2462, 0, "WPA2/WPA3" },
    };
    int n = (int)(sizeof(aps) / sizeof(aps[0]));
    st->wifi_ap_count = n;
    for (int i = 0; i < n; i++) {
        netrec_ap_t *ap = &st->wifi_aps[i];
        memset(ap, 0, sizeof(*ap));
        netrec_strcpy(ap->ssid, sizeof(ap->ssid), aps[i].ssid);
        ap->dbm = aps[i].dbm;
        ap->pct = aps[i].pct;
        ap->freq = aps[i].freq;
        ap->connected = aps[i].connected;
        netrec_strcpy(ap->security, sizeof(ap->security), aps[i].sec);
    }
    st->wifi_scan_done = 1;
    st->wifi_scan_count = n;
    st->wifi_scan_seq++;
}

static void mock_stamp(char *dst, size_t n)
{
    time_t t = time(NULL);
    struct tm tmv;
    localtime_r(&t, &tmv);
    strftime(dst, n, "%Y-%m-%d %H:%M:%S", &tmv);
}

static void mock_fill_base(netrec_state_t *st)
{
    uint32_t theme_keep_light = strcmp(st->pref_theme, "light") == 0;
    char keep_theme[8];
    char keep_lang[8];
    netrec_strcpy(keep_theme, sizeof(keep_theme),
                  theme_keep_light ? "light" : "dark");
    netrec_strcpy(keep_lang, sizeof(keep_lang),
                  strcmp(st->pref_lang, "en") == 0 ? "en" : "zh");
    netrec_state_init(st);
    netrec_strcpy(st->mode, sizeof(st->mode), "recovery");
    netrec_strcpy(st->device, sizeof(st->device), "Android 设备");
    netrec_strcpy(st->kernel, sizeof(st->kernel), "Linux 4.4.78 · aarch64");
    netrec_strcpy(st->version, sizeof(st->version), "3.0");
    netrec_strcpy(st->build, sizeof(st->build), "2026-12-18");
    netrec_strcpy(st->git, sizeof(st->git), "a1b2c3d");
    netrec_strcpy(st->gui_version, sizeof(st->gui_version), "Nura Recovery GUI 3.0");
    netrec_strcpy(st->backend_name, sizeof(st->backend_name), "mock");
    netrec_strcpy(st->target_part, sizeof(st->target_part), "recovery");
    netrec_strcpy(st->target_dev, sizeof(st->target_dev), "/dev/block/by-name/recovery");
    netrec_strcpy(st->images_dir, sizeof(st->images_dir), "/cache/images");
    netrec_strcpy(st->backup_dir, sizeof(st->backup_dir), "/cache/backups");
    netrec_strcpy(st->scripts_dir, sizeof(st->scripts_dir), "/usr/share/netrec");
    netrec_strcpy(st->log_file, sizeof(st->log_file), "/tmp/netrec.log");
    netrec_strcpy(st->config_file, sizeof(st->config_file), "/etc/netrec/netrec.conf");
    netrec_strcpy(st->pref_theme, sizeof(st->pref_theme), keep_theme);
    netrec_strcpy(st->pref_lang, sizeof(st->pref_lang), keep_lang);

    st->wifi = NETREC_WIFI_UP;
    netrec_strcpy(st->ssid, sizeof(st->ssid), "HomeNet-5G");
    netrec_strcpy(st->ip, sizeof(st->ip), "192.168.2.240");
    netrec_strcpy(st->gateway, sizeof(st->gateway), "192.168.2.1");
    netrec_strcpy(st->iface, sizeof(st->iface), "wlan0");
    st->wifi_signal = 82;
    st->ssh_up = 1;
    st->web_up = 1;
    st->web_port = 8080;
    st->ssh_port = 22;
    st->ssh_port_alt = 2222;
    netrec_strcpy(st->ssh_ports, sizeof(st->ssh_ports), "22 2222");
    netrec_strcpy(st->ssh_code, sizeof(st->ssh_code), "314159");
    netrec_strcpy(st->cfg_ssid, sizeof(st->cfg_ssid), "HomeNet-5G");
    netrec_strcpy(st->cfg_ip, sizeof(st->cfg_ip), "192.168.2.240");
    netrec_strcpy(st->cfg_gateway, sizeof(st->cfg_gateway), "192.168.2.1");
    netrec_strcpy(st->cfg_netmask, sizeof(st->cfg_netmask), "255.255.255.0");
    netrec_strcpy(st->lock, sizeof(st->lock), "idle");
    st->free_space = MOCK_FREE_SPACE;
    st->cache_free = MOCK_FREE_SPACE;
    st->part_boot_size = PART_BOOT_SIZE;
    st->part_recovery_size = PART_REC_SIZE;
    st->part_system_size = PART_SYS_SIZE;

    st->stock_backup = 1;
    netrec_strcpy(st->stock_backup_name, sizeof(st->stock_backup_name), "recovery-orig.img");
    netrec_strcpy(st->stock_backup_md5, sizeof(st->stock_backup_md5),
                  "6d4f8a2c1e9b7d3f5a0c2e4b6d8f1a3c");
    netrec_strcpy(st->stock_backup_source, sizeof(st->stock_backup_source), "cache");
    st->rollback_available = 1;
    netrec_strcpy(st->rollback_name, sizeof(st->rollback_name), "recovery-orig.img");
    netrec_strcpy(st->rollback_md5, sizeof(st->rollback_md5), st->stock_backup_md5);

    st->images_count = 3;
    st->image_count = 3;
    st->image_selected = 0;
    netrec_strcpy(st->image_target, sizeof(st->image_target), "recovery");
    set_img(st, 0, "netrec-nura.img", 50540871ULL,
            "3f9a1c7e5b2d4a6f8c0e1d3b5a7f9c21",
            "/cache/images/netrec-nura.img", 1797055320ULL);
    set_img(st, 1, "recovery-patch.img", 65431142ULL,
            "8c1e4a9b7d2f5a3c6e9b0d1f4a7c2e57",
            "/cache/images/recovery-patch.img", 1796992320ULL);
    set_img(st, 2, "system-custom.img", 3006477107ULL,
            "a1b2c3d4e5f60718293a4b5c6d7e8f90",
            "/images/system-custom.img", 1796980000ULL);

    st->backups_count = 3;
    st->backup_count = 3;
    set_bk(st, 0, "recovery-orig.img", "recovery", PART_REC_SIZE,
           "6d4f8a2c1e9b7d3f5a0c2e4b6d8f1a3c", 1796900000ULL, 1);
    set_bk(st, 1, "boot-20261216.img", "boot", PART_BOOT_SIZE,
           "11223344556677889900aabbccddeeff", 1797043200ULL, 0);
    set_bk(st, 2, "recovery-20261216.img", "recovery", PART_REC_SIZE,
           "0f1e2d3c4b5a69788796a5b4c3d2e1f0", 1796956800ULL, 0);

    mock_fill_wifi_aps(st);

    st->flash = NETREC_FLASH_IDLE;
    st->flash_view = NETREC_FLASH_VIEW_LIST;
    st->flash_dryrun = 1;
    st->flash_verified = -1;
    st->flash_percent = 0;
    st->flash_eta_s = -1;

    st->backup_view = NETREC_BACKUP_VIEW_MAIN;
    st->backup_view_restore = 0;
    st->backup_dest_stream = 0;
    st->backup_state = NETREC_OP_IDLE;
    st->restore_state = NETREC_OP_IDLE;
    st->restore_eta_s = -1;

    netrec_strcpy(st->log_current, sizeof(st->log_current), "netrec");
    netrec_strcpy(st->log_text, sizeof(st->log_text),
        "[14:04:51] netrec: recovery environment ready\n"
        "[14:04:51] netrec: wlan0 associated · HomeNet-5G (82%)\n"
        "[14:04:52] netrec: ip 192.168.2.240/24 gw 192.168.2.1\n"
        "[14:04:52] netrec: sshd listening on 22 / 2222\n"
        "[14:04:52] netrec: web console listening on :8080\n"
        "[14:04:53] netrec: cache free 38 MB · images 3 · backups 3\n");
    netrec_strcpy(st->dmesg_summary, sizeof(st->dmesg_summary),
        "ath10k: firmware ready · wlan0 up · rmi4 touch ok · fb0 1080x1920\n"
        "msm8998: mmc0 ext4 recovery mounted\n");
    netrec_strcpy(st->service_summary, sizeof(st->service_summary),
                  "sshd 运行中 · web 运行中 · 无异常");
    st->action_error[0] = '\0';
    st->action_error_token[0] = '\0';
}

static uint64_t part_size_for(const char *part)
{
    if (strcmp(part, "boot") == 0)
        return PART_BOOT_SIZE;
    if (strcmp(part, "system") == 0)
        return PART_SYS_SIZE;
    return PART_REC_SIZE;
}

static int find_image(const netrec_state_t *st, const char *name)
{
    if (!name || !name[0])
        return -1;
    for (int i = 0; i < st->image_count; i++)
        if (strcmp(st->images[i].name, name) == 0)
            return i;
    return -1;
}

static int find_backup(const netrec_state_t *st, const char *name)
{
    if (!name || !name[0])
        return -1;
    for (int i = 0; i < st->backup_count; i++)
        if (strcmp(st->backups[i].name, name) == 0)
            return i;
    return -1;
}

static void mock_log_for(netrec_state_t *st, const char *id)
{
    if (!id || !id[0])
        id = "netrec";
    netrec_strcpy(st->log_current, sizeof(st->log_current), id);
    if (strcmp(id, "dmesg") == 0) {
        netrec_strcpy(st->log_text, sizeof(st->log_text), st->dmesg_summary);
        return;
    }
    if (strcmp(id, "ctl") == 0) {
        netrec_strcpy(st->log_text, sizeof(st->log_text),
            "[14:04:55] ctl: flash-status idle\n"
            "[14:05:01] ctl: image-check netrec-nura.img recovery ok=1\n"
            "[14:05:02] ctl: flash-start dryrun=1 target=recovery\n"
            "[14:05:04] ctl: flash done verify=ok\n");
    } else if (strcmp(id, "gui") == 0) {
        netrec_strcpy(st->log_text, sizeof(st->log_text),
            "[14:04:50] gui: startup backend=shell display=fbdev\n"
            "[14:04:50] gui: ui theme=dark lang=zh\n"
            "[14:05:04] gui: flash result shown (success)\n");
    } else if (strcmp(id, "web") == 0) {
        netrec_strcpy(st->log_text, sizeof(st->log_text),
            "[14:04:52] web: listening on 0.0.0.0:8080\n"
            "[14:04:53] web: GET /api/status 200\n"
            "[14:05:10] web: GET /api/images 200\n");
    } else {
        netrec_strcpy(st->log_text, sizeof(st->log_text),
            "[14:04:51] netrec: recovery environment ready\n"
            "[14:04:51] netrec: wlan0 associated · HomeNet-5G (82%)\n"
            "[14:04:52] netrec: ip 192.168.2.240/24 gw 192.168.2.1\n"
            "[14:04:52] netrec: sshd listening on 22 / 2222\n"
            "[14:04:52] netrec: web console listening on :8080\n"
            "[14:04:53] netrec: cache free 38 MB · images 3 · backups 3\n");
    }
}

static void mock_fill_flash_progress(netrec_state_t *st, int percent)
{
    st->flash = NETREC_FLASH_RUNNING;
    st->flash_percent = percent;
    st->flash_total = 50540871ULL;
    st->flash_written = (uint64_t)((double)st->flash_total * percent / 100.0);
    st->flash_speed_bps = 18.4 * 1024.0 * 1024.0;
    st->flash_eta_s = percent >= 100 ? 0 : 1;
    netrec_strcpy(st->flash_phase, sizeof(st->flash_phase), "write");
    netrec_strcpy(st->flash_image, sizeof(st->flash_image), "netrec-nura.img");
    netrec_strcpy(st->flash_target, sizeof(st->flash_target), "recovery");
    netrec_strcpy(st->flash_image_md5, sizeof(st->flash_image_md5),
                  "3f9a1c7e5b2d4a6f8c0e1d3b5a7f9c21");
    netrec_strcpy(st->flash_msg, sizeof(st->flash_msg), "正在写入");
    st->flash_dryrun = 0;
    st->flash_verified = -1;
    st->flash_view = NETREC_FLASH_VIEW_PROGRESS;
    netrec_strcpy(st->lock, sizeof(st->lock), "flash");
    netrec_strcpy(st->lock_owner, sizeof(st->lock_owner), "gui");
    netrec_strcpy(st->lock_op, sizeof(st->lock_op), "flash");
    netrec_strcpy(st->lock_opid, sizeof(st->lock_opid), "op-mock-flash");
    netrec_strcpy(st->lock_message, sizeof(st->lock_message), "正在刷写 recovery");
}

static void mock_fill_backup_progress(netrec_state_t *st, int percent)
{
    st->backup_state = NETREC_OP_RUNNING;
    st->backup_percent = percent;
    netrec_strcpy(st->backup_partition, sizeof(st->backup_partition), "recovery");
    netrec_strcpy(st->backup_name, sizeof(st->backup_name), "recovery-20261217.img");
    netrec_strcpy(st->backup_dest, sizeof(st->backup_dest), "cache");
    st->backup_total = PART_REC_SIZE;
    st->backup_written = (uint64_t)((double)st->backup_total * percent / 100.0);
    st->backup_speed_bps = 16.2 * 1024.0 * 1024.0;
    st->backup_eta_s = percent >= 100 ? 0 : 2;
    netrec_strcpy(st->backup_phase, sizeof(st->backup_phase), "write");
    netrec_strcpy(st->backup_msg, sizeof(st->backup_msg), "备份中");
    st->backup_view = NETREC_BACKUP_VIEW_PROGRESS;
    st->backup_view_restore = 0;
    netrec_strcpy(st->lock, sizeof(st->lock), "backup");
    netrec_strcpy(st->lock_owner, sizeof(st->lock_owner), "gui");
    netrec_strcpy(st->lock_op, sizeof(st->lock_op), "backup");
    netrec_strcpy(st->lock_opid, sizeof(st->lock_opid), "op-mock-backup");
    netrec_strcpy(st->lock_message, sizeof(st->lock_message), "正在备份 recovery");
}

static void mock_fill_restore_progress(netrec_state_t *st, int percent)
{
    st->restore_state = NETREC_OP_RUNNING;
    st->restore_percent = percent;
    netrec_strcpy(st->restore_name, sizeof(st->restore_name), "recovery-orig.img");
    netrec_strcpy(st->restore_partition, sizeof(st->restore_partition), "recovery");
    netrec_strcpy(st->restore_md5, sizeof(st->restore_md5),
                  "6d4f8a2c1e9b7d3f5a0c2e4b6d8f1a3c");
    st->restore_total = PART_REC_SIZE;
    st->restore_written = (uint64_t)((double)st->restore_total * percent / 100.0);
    st->restore_speed_bps = 18.4 * 1024.0 * 1024.0;
    st->restore_eta_s = percent >= 100 ? 0 : 1;
    netrec_strcpy(st->restore_phase, sizeof(st->restore_phase), "write");
    netrec_strcpy(st->restore_msg, sizeof(st->restore_msg), "恢复中");
    st->restore_stock = 1;
    st->backup_view = NETREC_BACKUP_VIEW_PROGRESS;
    st->backup_view_restore = 1;
    netrec_strcpy(st->lock, sizeof(st->lock), "restore");
    netrec_strcpy(st->lock_owner, sizeof(st->lock_owner), "gui");
    netrec_strcpy(st->lock_op, sizeof(st->lock_op), "restore");
    netrec_strcpy(st->lock_opid, sizeof(st->lock_opid), "op-mock-restore");
    netrec_strcpy(st->lock_message, sizeof(st->lock_message), "正在恢复 recovery");
}

void backend_mock_scenario(netrec_backend_t *b, netrec_state_t *st, int scenario)
{
    mock_priv_t *p = b ? (mock_priv_t *)b->priv : NULL;
    if (p)
        memset(p, 0, sizeof(*p));
    netrec_strcpy(st->pref_theme, sizeof(st->pref_theme), "dark");
    netrec_strcpy(st->pref_lang, sizeof(st->pref_lang), "zh");
    mock_fill_base(st);
    if (p)
        p->seeded = 1;

    switch (scenario) {
    case SC_CONNECT:
        st->wifi_ap_count = 5;
        break;
    case SC_WIFI_PASSWORD:
    case SC_WIFI_SWITCH_DLG:
        break;
    case SC_FLASH_REVIEW:
        st->image_selected = 0;
        netrec_strcpy(st->image_target, sizeof(st->image_target), "recovery");
        st->flash_view = NETREC_FLASH_VIEW_REVIEW;
        break;
    case SC_FLASH_DANGER_DLG:
        st->image_selected = 2;
        netrec_strcpy(st->image_target, sizeof(st->image_target), "system");
        st->flash_view = NETREC_FLASH_VIEW_REVIEW;
        st->flash_dryrun = 0;
        break;
    case SC_FLASH_PROGRESS:
        mock_fill_flash_progress(st, 64);
        break;
    case SC_FLASH_RESULT_OK: {
        st->flash = NETREC_FLASH_DONE;
        st->flash_view = NETREC_FLASH_VIEW_RESULT;
        st->flash_percent = 100;
        st->flash_dryrun = 0;
        st->flash_verified = 1;
        st->flash_total = 50540871ULL;
        st->flash_written = st->flash_total;
        st->flash_speed_bps = 18.4 * 1024.0 * 1024.0;
        st->flash_duration_s = 2.6;
        netrec_strcpy(st->flash_image, sizeof(st->flash_image), "netrec-nura.img");
        netrec_strcpy(st->flash_target, sizeof(st->flash_target), "recovery");
        netrec_strcpy(st->flash_image_md5, sizeof(st->flash_image_md5),
                      "3f9a1c7e5b2d4a6f8c0e1d3b5a7f9c21");
        netrec_strcpy(st->flash_verify_md5, sizeof(st->flash_verify_md5),
                      st->flash_image_md5);
        netrec_strcpy(st->flash_msg, sizeof(st->flash_msg), "写入完成（已回读校验）");
        netrec_strcpy(st->flash_phase, sizeof(st->flash_phase), "done");
        netrec_strcpy(st->flash_finished_at, sizeof(st->flash_finished_at),
                      "2026-12-17 14:05:12");
        break;
    }
    case SC_FLASH_RESULT_FAIL:
        st->flash = NETREC_FLASH_ERROR;
        st->flash_view = NETREC_FLASH_VIEW_RESULT;
        st->flash_percent = 100;
        st->flash_dryrun = 0;
        st->flash_verified = 0;
        st->flash_total = 50540871ULL;
        st->flash_written = 32212254ULL;
        st->flash_duration_s = 1.9;
        netrec_strcpy(st->flash_image, sizeof(st->flash_image), "netrec-nura.img");
        netrec_strcpy(st->flash_target, sizeof(st->flash_target), "recovery");
        netrec_strcpy(st->flash_image_md5, sizeof(st->flash_image_md5),
                      "3f9a1c7e5b2d4a6f8c0e1d3b5a7f9c21");
        netrec_strcpy(st->flash_error_token, sizeof(st->flash_error_token), "verify-failed");
        netrec_strcpy(st->flash_error, sizeof(st->flash_error),
                      "写入后核对不一致，请勿重启，尝试重新写入或查看日志。");
        netrec_strcpy(st->flash_msg, sizeof(st->flash_msg), "回读校验失败（md5 不一致）");
        netrec_strcpy(st->flash_phase, sizeof(st->flash_phase), "verify");
        netrec_strcpy(st->flash_finished_at, sizeof(st->flash_finished_at),
                      "2026-12-17 14:06:02");
        break;
    case SC_FLASH_RESULT_CANCEL:
        st->flash = NETREC_FLASH_CANCELLED;
        st->flash_view = NETREC_FLASH_VIEW_RESULT;
        st->flash_percent = 50;
        st->flash_dryrun = 0;
        st->flash_verified = -1;
        st->flash_total = 50540871ULL;
        st->flash_written = 25270435ULL;
        netrec_strcpy(st->flash_image, sizeof(st->flash_image), "netrec-nura.img");
        netrec_strcpy(st->flash_target, sizeof(st->flash_target), "recovery");
        netrec_strcpy(st->flash_image_md5, sizeof(st->flash_image_md5),
                      "3f9a1c7e5b2d4a6f8c0e1d3b5a7f9c21");
        netrec_strcpy(st->flash_msg, sizeof(st->flash_msg), "已中止（未完成）");
        netrec_strcpy(st->flash_phase, sizeof(st->flash_phase), "cancelled");
        break;
    case SC_BACKUP_STREAM_OFFER:
        st->backup_state = NETREC_OP_OFFER;
        st->backup_view = NETREC_BACKUP_VIEW_STREAM_OFFER;
        netrec_strcpy(st->backup_partition, sizeof(st->backup_partition), "system");
        netrec_strcpy(st->backup_name, sizeof(st->backup_name), "system-20261217.img");
        netrec_strcpy(st->backup_dest, sizeof(st->backup_dest), "stream");
        netrec_strcpy(st->backup_token, sizeof(st->backup_token), "a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6");
        netrec_strcpy(st->backup_url, sizeof(st->backup_url),
                      "http://192.168.2.240:8080/api/backups/stream?token=a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6");
        st->backup_total = PART_SYS_SIZE;
        st->backup_expires_in = 267;
        netrec_strcpy(st->backup_msg, sizeof(st->backup_msg), "请在电脑网页端接收");
        netrec_strcpy(st->lock, sizeof(st->lock), "backup-stream");
        netrec_strcpy(st->lock_owner, sizeof(st->lock_owner), "gui");
        netrec_strcpy(st->lock_op, sizeof(st->lock_op), "backup-stream");
        netrec_strcpy(st->lock_message, sizeof(st->lock_message), "正在备份 system");
        break;
    case SC_BACKUP_RESTORE_REVIEW:
        st->backup_view = NETREC_BACKUP_VIEW_RESTORE_REVIEW;
        st->backup_view_restore = 1;
        st->restore_check_ok = 1;
        st->restore_stock = 1;
        netrec_strcpy(st->restore_name, sizeof(st->restore_name), "recovery-orig.img");
        netrec_strcpy(st->restore_partition, sizeof(st->restore_partition), "recovery");
        netrec_strcpy(st->restore_md5, sizeof(st->restore_md5),
                      "6d4f8a2c1e9b7d3f5a0c2e4b6d8f1a3c");
        st->restore_total = PART_REC_SIZE;
        break;
    case SC_RESTORE_DANGER_DLG:
        st->backup_view = NETREC_BACKUP_VIEW_RESTORE_REVIEW;
        st->backup_view_restore = 1;
        st->restore_check_ok = 1;
        st->restore_stock = 0;
        st->restore_danger_required = 1;
        netrec_strcpy(st->restore_name, sizeof(st->restore_name), "system-20261215.img");
        netrec_strcpy(st->restore_partition, sizeof(st->restore_partition), "system");
        netrec_strcpy(st->restore_md5, sizeof(st->restore_md5),
                      "0f1e2d3c4b5a69788796a5b4c3d2e1f0");
        st->restore_total = PART_SYS_SIZE;
        break;
    case SC_BACKUP_PROGRESS:
        mock_fill_backup_progress(st, 58);
        break;
    case SC_BACKUP_RESULT_OK:
        st->backup_state = NETREC_OP_DONE;
        st->backup_view = NETREC_BACKUP_VIEW_RESULT;
        st->backup_view_restore = 0;
        st->backup_percent = 100;
        netrec_strcpy(st->backup_partition, sizeof(st->backup_partition), "recovery");
        netrec_strcpy(st->backup_name, sizeof(st->backup_name), "recovery-20261217.img");
        netrec_strcpy(st->backup_dest, sizeof(st->backup_dest), "cache");
        netrec_strcpy(st->backup_md5, sizeof(st->backup_md5),
                      "7e2c9a1b4d6f8035a1c2e3d4f5b6a7c8");
        st->backup_total = PART_REC_SIZE;
        st->backup_written = st->backup_total;
        netrec_strcpy(st->backup_msg, sizeof(st->backup_msg), "备份完成");
        netrec_strcpy(st->backup_phase, sizeof(st->backup_phase), "done");
        netrec_strcpy(st->backup_finished_at, sizeof(st->backup_finished_at),
                      "2026-12-17 14:07:20");
        break;
    case SC_RESTORE_PROGRESS:
        mock_fill_restore_progress(st, 64);
        break;
    case SC_RESTORE_RESULT_OK:
        st->restore_state = NETREC_OP_DONE;
        st->backup_view = NETREC_BACKUP_VIEW_RESULT;
        st->backup_view_restore = 1;
        st->restore_percent = 100;
        st->restore_stock = 1;
        netrec_strcpy(st->restore_name, sizeof(st->restore_name), "recovery-orig.img");
        netrec_strcpy(st->restore_partition, sizeof(st->restore_partition), "recovery");
        netrec_strcpy(st->restore_md5, sizeof(st->restore_md5),
                      "6d4f8a2c1e9b7d3f5a0c2e4b6d8f1a3c");
        netrec_strcpy(st->restore_verify_md5, sizeof(st->restore_verify_md5),
                      st->restore_md5);
        st->restore_total = PART_REC_SIZE;
        st->restore_written = st->restore_total;
        st->restore_speed_bps = 18.4 * 1024.0 * 1024.0;
        netrec_strcpy(st->restore_msg, sizeof(st->restore_msg), "恢复完成（已回读校验）");
        netrec_strcpy(st->restore_phase, sizeof(st->restore_phase), "done");
        netrec_strcpy(st->restore_finished_at, sizeof(st->restore_finished_at),
                      "2026-12-17 14:08:05");
        break;
    case SC_RESTORE_RESULT_FAIL:
        st->restore_state = NETREC_OP_ERROR;
        st->backup_view = NETREC_BACKUP_VIEW_RESULT;
        st->backup_view_restore = 1;
        st->restore_percent = 100;
        st->restore_stock = 1;
        netrec_strcpy(st->restore_name, sizeof(st->restore_name), "recovery-orig.img");
        netrec_strcpy(st->restore_partition, sizeof(st->restore_partition), "recovery");
        netrec_strcpy(st->restore_md5, sizeof(st->restore_md5),
                      "6d4f8a2c1e9b7d3f5a0c2e4b6d8f1a3c");
        netrec_strcpy(st->restore_error_token, sizeof(st->restore_error_token), "verify-failed");
        netrec_strcpy(st->restore_error, sizeof(st->restore_error),
                      "写入后核对不一致，请勿重启，尝试重新写入或查看日志。");
        netrec_strcpy(st->restore_msg, sizeof(st->restore_msg), "回读校验失败（md5 不一致）");
        st->restore_total = PART_REC_SIZE;
        st->restore_written = st->restore_total;
        netrec_strcpy(st->restore_finished_at, sizeof(st->restore_finished_at),
                      "2026-12-17 14:08:42");
        break;
    case SC_SETTINGS:
    case SC_SETTINGS_LOGS_FLASH:
        mock_log_for(st, scenario == SC_SETTINGS_LOGS_FLASH ? "ctl" : "netrec");
        break;
    case SC_LOCK_BUSY:
        netrec_strcpy(st->lock, sizeof(st->lock), "flash");
        netrec_strcpy(st->lock_owner, sizeof(st->lock_owner), "web");
        netrec_strcpy(st->lock_op, sizeof(st->lock_op), "flash");
        netrec_strcpy(st->lock_opid, sizeof(st->lock_opid), "op-web-flash");
        netrec_strcpy(st->lock_message, sizeof(st->lock_message),
                      "网页端正在刷写，请稍候");
        break;
    case SC_HOME_LIGHT_EN:
        netrec_strcpy(st->pref_theme, sizeof(st->pref_theme), "light");
        netrec_strcpy(st->pref_lang, sizeof(st->pref_lang), "en");
        break;
    case SC_PREPARE_DLG:
        st->stock_backup = 0;
        st->stock_backup_md5[0] = '\0';
        st->stock_backup_source[0] = '\0';
        st->rollback_available = 0;
        break;
    case SC_BACKUP_DELETE_DLG:
    case SC_BACKUP_OVERWRITE_DLG:
        break;
    default:
        break;
    }
}

static void mock_split_tabs(const char *arg, char *buf, size_t bufsz,
                            char **out, int max)
{
    netrec_strcpy(buf, bufsz, arg ? arg : "");
    int n = 0;
    char *s = buf;
    while (n < max) {
        out[n++] = s;
        char *t = strchr(s, '\t');
        if (!t)
            break;
        *t = '\0';
        s = t + 1;
    }
}

int backend_mock_action(netrec_backend_t *b, netrec_state_t *st,
                        netrec_action_t act, const char *arg)
{
    mock_priv_t *p = b ? (mock_priv_t *)b->priv : NULL;
    if (!p || !st)
        return -1;
    st->action_error[0] = '\0';
    st->action_error_token[0] = '\0';
    uint32_t now = netrec_now_ms();

    switch (act) {
    case NETREC_ACT_REFRESH:
        return 0;
    case NETREC_ACT_RESCAN:
        st->images_count = st->image_count;
        return 0;
    case NETREC_ACT_SELECT_IMAGE: {
        int idx = find_image(st, arg);
        if (idx >= 0) {
            st->image_selected = idx;
            st->image_check_valid = 0;
        }
        return 0;
    }
    case NETREC_ACT_SELECT_TARGET:
        if (arg && (strcmp(arg, "boot") == 0 || strcmp(arg, "recovery") == 0 ||
                    strcmp(arg, "system") == 0)) {
            netrec_strcpy(st->image_target, sizeof(st->image_target), arg);
            st->image_check_valid = 0;
        }
        return 0;
    case NETREC_ACT_IMAGE_CHECK: {
        int idx = find_image(st, arg);
        if (idx < 0)
            idx = st->image_selected;
        if (idx < 0 || idx >= st->image_count) {
            st->image_check_valid = 1;
            st->image_check_ok = 0;
            netrec_strcpy(st->image_check_error, sizeof(st->image_check_error),
                          "not-found");
            return -1;
        }
        netrec_image_t *im = &st->images[idx];
        uint64_t psz = part_size_for(st->image_target);
        st->image_check_valid = 1;
        netrec_strcpy(st->image_check_name, sizeof(st->image_check_name), im->name);
        netrec_strcpy(st->image_check_md5, sizeof(st->image_check_md5), im->md5);
        netrec_strcpy(st->image_check_target, sizeof(st->image_check_target),
                      st->image_target);
        st->image_check_size = im->size;
        if (im->size > psz) {
            st->image_check_ok = 0;
            netrec_strcpy(st->image_check_error, sizeof(st->image_check_error),
                          "too-large");
        } else {
            st->image_check_ok = 1;
            st->image_check_error[0] = '\0';
        }
        return st->image_check_ok ? 0 : -1;
    }
    case NETREC_ACT_IMAGE_DELETE: {
        int idx = find_image(st, arg);
        if (idx < 0) {
            netrec_strcpy(st->action_error_token, sizeof(st->action_error_token),
                          "not-found");
            netrec_strcpy(st->action_error, sizeof(st->action_error),
                          netrec_err_text("not-found", NULL));
            return -1;
        }
        for (int i = idx; i + 1 < st->image_count; i++)
            st->images[i] = st->images[i + 1];
        st->image_count--;
        st->images_count = st->image_count;
        if (st->image_selected == idx)
            st->image_selected = -1;
        else if (st->image_selected > idx)
            st->image_selected--;
        return 0;
    }
    case NETREC_ACT_FLASH_START: {
        int dryrun = 1;
        int danger = 0;
        int confirm = 1;
        if (arg) {
            if (strstr(arg, "dryrun=0"))
                dryrun = 0;
            if (strstr(arg, "danger_ack=1"))
                danger = 1;
            if (strstr(arg, "confirm=0"))
                confirm = 0;
        }
        if (st->image_selected < 0 || st->image_selected >= st->image_count) {
            st->flash = NETREC_FLASH_ERROR;
            st->flash_view = NETREC_FLASH_VIEW_RESULT;
            netrec_strcpy(st->flash_error_token, sizeof(st->flash_error_token),
                          "not-found");
            netrec_strcpy(st->flash_error, sizeof(st->flash_error),
                          netrec_err_text("not-found", NULL));
            return -1;
        }
        if (!dryrun && !confirm) {
            st->flash = NETREC_FLASH_ERROR;
            st->flash_view = NETREC_FLASH_VIEW_RESULT;
            netrec_strcpy(st->flash_error_token, sizeof(st->flash_error_token),
                          "confirm-required");
            netrec_strcpy(st->flash_error, sizeof(st->flash_error),
                          netrec_err_text("confirm-required", NULL));
            return -1;
        }
        if (!dryrun && strcmp(st->image_target, "system") == 0 && !danger) {
            st->flash = NETREC_FLASH_ERROR;
            st->flash_view = NETREC_FLASH_VIEW_RESULT;
            netrec_strcpy(st->flash_error_token, sizeof(st->flash_error_token),
                          "danger-ack-required");
            netrec_strcpy(st->flash_error, sizeof(st->flash_error),
                          netrec_err_text("danger-ack-required", NULL));
            return -1;
        }
        netrec_image_t *im = &st->images[st->image_selected];
        uint64_t psz = part_size_for(st->image_target);
        if (im->size > psz) {
            st->flash = NETREC_FLASH_ERROR;
            st->flash_view = NETREC_FLASH_VIEW_RESULT;
            netrec_strcpy(st->flash_error_token, sizeof(st->flash_error_token),
                          "too-large");
            netrec_strcpy(st->flash_error, sizeof(st->flash_error),
                          netrec_err_text("too-large", NULL));
            return -1;
        }
        memset(st->flash_msg, 0, sizeof(st->flash_msg));
        memset(st->flash_error, 0, sizeof(st->flash_error));
        memset(st->flash_error_token, 0, sizeof(st->flash_error_token));
        st->flash_dryrun = dryrun;
        st->flash = NETREC_FLASH_RUNNING;
        st->flash_percent = 0;
        st->flash_verified = -1;
        st->flash_total = im->size;
        st->flash_written = 0;
        st->flash_speed_bps = 18.4 * 1024.0 * 1024.0;
        st->flash_eta_s = 2;
        st->flash_duration_s = 0;
        st->flash_finished_at[0] = '\0';
        netrec_strcpy(st->flash_image, sizeof(st->flash_image), im->name);
        netrec_strcpy(st->flash_target, sizeof(st->flash_target),
                      st->image_target);
        netrec_strcpy(st->flash_image_md5, sizeof(st->flash_image_md5), im->md5);
        netrec_strcpy(st->flash_verify_md5, sizeof(st->flash_verify_md5), "");
        netrec_strcpy(st->flash_phase, sizeof(st->flash_phase), "write");
        netrec_strcpy(st->flash_msg, sizeof(st->flash_msg), "正在写入");
        st->flash_view = NETREC_FLASH_VIEW_PROGRESS;
        netrec_strcpy(st->lock, sizeof(st->lock), "flash");
        netrec_strcpy(st->lock_owner, sizeof(st->lock_owner), "gui");
        netrec_strcpy(st->lock_op, sizeof(st->lock_op), "flash");
        netrec_strcpy(st->lock_opid, sizeof(st->lock_opid), "op-mock-flash");
        snprintf(st->lock_message, sizeof(st->lock_message), "正在刷写 %s",
                 st->image_target);
        p->flash_active = 1;
        p->flash_next_ms = now + 60;
        return 0;
    }
    case NETREC_ACT_FLASH_CANCEL:
        if (st->flash == NETREC_FLASH_RUNNING) {
            p->flash_active = 0;
            st->flash = NETREC_FLASH_CANCELLED;
            netrec_strcpy(st->flash_phase, sizeof(st->flash_phase), "cancelled");
            netrec_strcpy(st->flash_msg, sizeof(st->flash_msg), "已中止（未完成）");
            st->flash_speed_bps = 0;
            netrec_strcpy(st->lock, sizeof(st->lock), "idle");
            st->lock_owner[0] = st->lock_op[0] = st->lock_message[0] = '\0';
        }
        return 0;
    case NETREC_ACT_FLASH_CLEAR:
        p->flash_active = 0;
        st->flash = NETREC_FLASH_IDLE;
        st->flash_percent = 0;
        st->flash_written = 0;
        st->flash_total = 0;
        st->flash_verified = -1;
        st->flash_msg[0] = st->flash_error[0] = st->flash_error_token[0] = '\0';
        st->flash_view = NETREC_FLASH_VIEW_LIST;
        netrec_strcpy(st->lock, sizeof(st->lock), "idle");
        st->lock_owner[0] = st->lock_op[0] = st->lock_message[0] = '\0';
        return 0;
    case NETREC_ACT_BACKUP_REFRESH:
        st->backups_count = st->backup_count;
        return 0;
    case NETREC_ACT_BACKUP_START: {
        char buf[256];
        char *f[4] = { 0 };
        mock_split_tabs(arg, buf, sizeof(buf), f, 4);
        const char *part = f[0] ? f[0] : "recovery";
        const char *mode = (f[1] && f[1][0]) ? f[1] : "cache";
        const char *name = (f[2] && f[2][0]) ? f[2] : "";
        int overwrite = (f[3] && strcmp(f[3], "1") == 0);
        int stream = strcmp(mode, "stream") == 0;
        if (strcmp(st->lock, "idle") != 0) {
            netrec_strcpy(st->action_error_token, sizeof(st->action_error_token),
                          "lock-busy");
            netrec_strcpy(st->action_error, sizeof(st->action_error),
                          st->lock_message[0] ? st->lock_message
                                              : netrec_err_text("lock-busy", NULL));
            return -1;
        }
        if (!stream && strcmp(part, "system") == 0) {
            st->backup_error_token[0] = '\0';
            netrec_strcpy(st->backup_error_token, sizeof(st->backup_error_token),
                          "stream-only");
            netrec_strcpy(st->backup_error, sizeof(st->backup_error),
                          "system 分区较大，只能直接保存到电脑。");
            netrec_strcpy(st->action_error_token, sizeof(st->action_error_token),
                          "stream-only");
            netrec_strcpy(st->action_error, sizeof(st->action_error),
                          netrec_err_text("stream-only", NULL));
            return -1;
        }
        char auto_name[NETREC_STR_LEN];
        if (!name[0]) {
            if (strcmp(part, "system") == 0)
                snprintf(auto_name, sizeof(auto_name), "system-20261217.img");
            else if (strcmp(part, "boot") == 0)
                snprintf(auto_name, sizeof(auto_name), "boot-20261217.img");
            else
                snprintf(auto_name, sizeof(auto_name), "recovery-20261217.img");
            name = auto_name;
        }
        if (!stream && find_backup(st, name) >= 0 && !overwrite) {
            netrec_strcpy(st->backup_error_token, sizeof(st->backup_error_token),
                          "exists");
            netrec_strcpy(st->backup_error, sizeof(st->backup_error), "备份已存在");
            netrec_strcpy(st->action_error_token, sizeof(st->action_error_token),
                          "exists");
            netrec_strcpy(st->action_error, sizeof(st->action_error),
                          netrec_err_text("exists", NULL));
            return -1;
        }
        st->backup_error[0] = st->backup_error_token[0] = '\0';
        st->backup_md5[0] = '\0';
        st->backup_finished_at[0] = '\0';
        netrec_strcpy(st->backup_partition, sizeof(st->backup_partition), part);
        netrec_strcpy(st->backup_name, sizeof(st->backup_name), name);
        st->backup_total = part_size_for(part);
        st->backup_written = 0;
        st->backup_speed_bps = 16.2 * 1024.0 * 1024.0;
        st->backup_eta_s = 2;
        st->backup_percent = 0;
        netrec_strcpy(st->backup_owner, sizeof(st->backup_owner), "gui");
        if (stream) {
            st->backup_state = NETREC_OP_OFFER;
            netrec_strcpy(st->backup_dest, sizeof(st->backup_dest), "stream");
            netrec_strcpy(st->backup_phase, sizeof(st->backup_phase), "offer");
            netrec_strcpy(st->backup_msg, sizeof(st->backup_msg),
                          "请在电脑网页端接收");
            netrec_strcpy(st->backup_token, sizeof(st->backup_token),
                          "a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6");
            snprintf(st->backup_url, sizeof(st->backup_url),
                     "http://%s:%d/api/backups/stream?token=%s",
                     st->ip[0] ? st->ip : "192.168.2.240", st->web_port,
                     st->backup_token);
            st->backup_expires_in = 300;
            st->backup_view = NETREC_BACKUP_VIEW_STREAM_OFFER;
            st->backup_view_restore = 0;
            netrec_strcpy(st->lock, sizeof(st->lock), "backup-stream");
            netrec_strcpy(st->lock_owner, sizeof(st->lock_owner), "gui");
            netrec_strcpy(st->lock_op, sizeof(st->lock_op), "backup-stream");
            snprintf(st->lock_message, sizeof(st->lock_message), "正在备份 %s", part);
            p->offer_active = 1;
            p->offer_next_ms = now + 1000;
        } else {
            st->backup_state = NETREC_OP_RUNNING;
            netrec_strcpy(st->backup_dest, sizeof(st->backup_dest), "cache");
            netrec_strcpy(st->backup_phase, sizeof(st->backup_phase), "write");
            netrec_strcpy(st->backup_msg, sizeof(st->backup_msg), "备份中");
            st->backup_view = NETREC_BACKUP_VIEW_PROGRESS;
            st->backup_view_restore = 0;
            netrec_strcpy(st->lock, sizeof(st->lock), "backup");
            netrec_strcpy(st->lock_owner, sizeof(st->lock_owner), "gui");
            netrec_strcpy(st->lock_op, sizeof(st->lock_op), "backup");
            snprintf(st->lock_message, sizeof(st->lock_message), "正在备份 %s", part);
            p->backup_active = 1;
            p->backup_next_ms = now + 70;
        }
        return 0;
    }
    case NETREC_ACT_BACKUP_CANCEL:
        if (st->backup_state == NETREC_OP_RUNNING ||
            st->backup_state == NETREC_OP_OFFER ||
            st->backup_state == NETREC_OP_VERIFYING) {
            p->backup_active = 0;
            p->offer_active = 0;
            st->backup_state = NETREC_OP_CANCELLED;
            netrec_strcpy(st->backup_phase, sizeof(st->backup_phase), "cancelled");
            netrec_strcpy(st->backup_msg, sizeof(st->backup_msg), "已取消（未完成）");
            mock_stamp(st->backup_finished_at, sizeof(st->backup_finished_at));
            st->backup_speed_bps = 0;
            st->backup_view = NETREC_BACKUP_VIEW_RESULT;
            st->backup_view_restore = 0;
            netrec_strcpy(st->lock, sizeof(st->lock), "idle");
            st->lock_owner[0] = st->lock_op[0] = st->lock_message[0] = '\0';
        }
        return 0;
    case NETREC_ACT_BACKUP_DELETE: {
        int idx = find_backup(st, arg);
        if (idx < 0) {
            netrec_strcpy(st->action_error_token, sizeof(st->action_error_token),
                          "not-found");
            netrec_strcpy(st->action_error, sizeof(st->action_error),
                          netrec_err_text("not-found", NULL));
            return -1;
        }
        if (st->backups[idx].stock) {
            st->stock_backup = 0;
            st->stock_backup_md5[0] = '\0';
            st->stock_backup_source[0] = '\0';
            st->rollback_available = 0;
        }
        for (int i = idx; i + 1 < st->backup_count; i++)
            st->backups[i] = st->backups[i + 1];
        st->backup_count--;
        st->backups_count = st->backup_count;
        return 0;
    }
    case NETREC_ACT_RESTORE_CHECK: {
        char buf[256];
        char *f[2] = { 0 };
        mock_split_tabs(arg, buf, sizeof(buf), f, 2);
        const char *name = f[0] ? f[0] : "";
        const char *part = (f[1] && f[1][0]) ? f[1] : "recovery";
        int idx = find_backup(st, name);
        if (idx < 0) {
            st->restore_check_ok = 0;
            netrec_strcpy(st->action_error_token, sizeof(st->action_error_token),
                          "not-found");
            netrec_strcpy(st->action_error, sizeof(st->action_error),
                          netrec_err_text("not-found", NULL));
            return -1;
        }
        netrec_backup_t *bk = &st->backups[idx];
        netrec_strcpy(st->restore_name, sizeof(st->restore_name), bk->name);
        netrec_strcpy(st->restore_partition, sizeof(st->restore_partition), part);
        netrec_strcpy(st->restore_md5, sizeof(st->restore_md5), bk->md5);
        st->restore_total = bk->size;
        st->restore_stock = bk->stock;
        st->restore_danger_required = strcmp(part, "system") == 0;
        st->restore_check_ok = 1;
        st->backup_view = NETREC_BACKUP_VIEW_RESTORE_REVIEW;
        st->backup_view_restore = 1;
        return 0;
    }
    case NETREC_ACT_RESTORE_START: {
        char buf[256];
        char *f[3] = { 0 };
        mock_split_tabs(arg, buf, sizeof(buf), f, 3);
        const char *name = f[0] ? f[0] : st->restore_name;
        const char *part = (f[1] && f[1][0]) ? f[1] : st->restore_partition;
        int danger = (f[2] && strcmp(f[2], "1") == 0);
        if (strcmp(st->lock, "idle") != 0) {
            netrec_strcpy(st->action_error_token, sizeof(st->action_error_token),
                          "lock-busy");
            netrec_strcpy(st->action_error, sizeof(st->action_error),
                          st->lock_message[0] ? st->lock_message
                                              : netrec_err_text("lock-busy", NULL));
            return -1;
        }
        if (strcmp(part, "system") == 0 && !danger) {
            st->restore_state = NETREC_OP_ERROR;
            st->backup_view = NETREC_BACKUP_VIEW_RESULT;
            st->backup_view_restore = 1;
            netrec_strcpy(st->restore_error_token, sizeof(st->restore_error_token),
                          "danger-ack-required");
            netrec_strcpy(st->restore_error, sizeof(st->restore_error),
                          netrec_err_text("danger-ack-required", NULL));
            return -1;
        }
        int idx = find_backup(st, name);
        if (idx < 0) {
            st->restore_state = NETREC_OP_ERROR;
            st->backup_view = NETREC_BACKUP_VIEW_RESULT;
            st->backup_view_restore = 1;
            netrec_strcpy(st->restore_error_token, sizeof(st->restore_error_token),
                          "not-found");
            netrec_strcpy(st->restore_error, sizeof(st->restore_error),
                          netrec_err_text("not-found", NULL));
            return -1;
        }
        netrec_backup_t *bk = &st->backups[idx];
        netrec_strcpy(st->restore_name, sizeof(st->restore_name), bk->name);
        netrec_strcpy(st->restore_partition, sizeof(st->restore_partition), part);
        netrec_strcpy(st->restore_md5, sizeof(st->restore_md5), bk->md5);
        st->restore_total = bk->size;
        st->restore_written = 0;
        st->restore_percent = 0;
        st->restore_speed_bps = 18.4 * 1024.0 * 1024.0;
        st->restore_eta_s = 1;
        st->restore_verify_md5[0] = '\0';
        st->restore_error[0] = st->restore_error_token[0] = '\0';
        st->restore_finished_at[0] = '\0';
        st->restore_state = NETREC_OP_RUNNING;
        netrec_strcpy(st->restore_phase, sizeof(st->restore_phase), "write");
        netrec_strcpy(st->restore_msg, sizeof(st->restore_msg), "恢复中");
        st->backup_view = NETREC_BACKUP_VIEW_PROGRESS;
        st->backup_view_restore = 1;
        netrec_strcpy(st->lock, sizeof(st->lock), "restore");
        netrec_strcpy(st->lock_owner, sizeof(st->lock_owner), "gui");
        netrec_strcpy(st->lock_op, sizeof(st->lock_op), "restore");
        snprintf(st->lock_message, sizeof(st->lock_message), "正在恢复 %s", part);
        p->restore_active = 1;
        p->restore_next_ms = now + 60;
        return 0;
    }
    case NETREC_ACT_RESTORE_CANCEL:
        if (st->restore_state == NETREC_OP_RUNNING ||
            st->restore_state == NETREC_OP_VERIFYING) {
            p->restore_active = 0;
            st->restore_state = NETREC_OP_CANCELLED;
            netrec_strcpy(st->restore_phase, sizeof(st->restore_phase), "cancelled");
            netrec_strcpy(st->restore_msg, sizeof(st->restore_msg), "已取消（未完成）");
            mock_stamp(st->restore_finished_at, sizeof(st->restore_finished_at));
            st->restore_speed_bps = 0;
            st->backup_view = NETREC_BACKUP_VIEW_RESULT;
            st->backup_view_restore = 1;
            netrec_strcpy(st->lock, sizeof(st->lock), "idle");
            st->lock_owner[0] = st->lock_op[0] = st->lock_message[0] = '\0';
        }
        return 0;
    case NETREC_ACT_ROLLBACK_START:
        if (find_backup(st, st->stock_backup_name) < 0) {
            netrec_strcpy(st->action_error_token, sizeof(st->action_error_token),
                          "not-found");
            netrec_strcpy(st->action_error, sizeof(st->action_error),
                          netrec_err_text("not-found", NULL));
            return -1;
        }
        st->rollback_running = 1;
        st->rollback_done = 0;
        netrec_strcpy(st->rollback_msg, sizeof(st->rollback_msg), "回滚执行中");
        return 0;
    case NETREC_ACT_REBOOT_SYSTEM:
    case NETREC_ACT_REBOOT_RECOVERY:
        return 0;
    case NETREC_ACT_WIFI_SCAN:
        st->wifi_scanning = 1;
        st->wifi_scan_done = 0;
        st->wifi_scan_failed = 0;
        st->wifi_scan_count = 0;
        st->wifi_error[0] = '\0';
        p->scanning = 1;
        p->scan_done_ms = now + 500;
        return 0;
    case NETREC_ACT_WIFI_CONNECT: {
        char buf[256];
        char *f[3] = { 0 };
        mock_split_tabs(arg, buf, sizeof(buf), f, 3);
        const char *ssid = f[0] ? f[0] : "";
        const char *psk = f[2] ? f[2] : "";
        if (!ssid[0]) {
            netrec_strcpy(st->wifi_error_token, sizeof(st->wifi_error_token),
                          "ssid-required");
            netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                          netrec_err_text("ssid-required", NULL));
            st->wifi = NETREC_WIFI_FAIL;
            return -1;
        }
        if (strcmp(st->lock, "idle") != 0) {
            netrec_strcpy(st->wifi_error_token, sizeof(st->wifi_error_token),
                          "lock-busy");
            netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                          st->lock_message[0] ? st->lock_message
                                              : netrec_err_text("lock-busy", NULL));
            return -1;
        }
        netrec_strcpy(p->connect_ssid, sizeof(p->connect_ssid), ssid);
        netrec_strcpy(p->connect_psk, sizeof(p->connect_psk), psk);
        p->connect_same = (strcmp(ssid, st->ssid) == 0 && st->wifi == NETREC_WIFI_UP);
        p->connecting = 1;
        p->connect_done_ms = now + 700;
        st->wifi_connecting = 1;
        st->wifi_rebooting = 0;
        st->wifi = NETREC_WIFI_CONNECTING;
        netrec_strcpy(st->wifi_target_ssid, sizeof(st->wifi_target_ssid), ssid);
        st->wifi_error[0] = '\0';
        return 0;
    }
    case NETREC_ACT_WIFI_DISCONNECT:
        if (strcmp(st->lock, "idle") != 0) {
            netrec_strcpy(st->wifi_error_token, sizeof(st->wifi_error_token),
                          "lock-busy");
            netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                          st->lock_message[0] ? st->lock_message
                                              : netrec_err_text("lock-busy", NULL));
            return -1;
        }
        p->rebooting = 1;
        p->reboot_to_default = 1;
        p->reboot_done_ms = now + 2200;
        st->wifi_rebooting = 1;
        st->wifi_connecting = 0;
        st->wifi = NETREC_WIFI_DOWN;
        st->ssid[0] = '\0';
        st->ip[0] = '\0';
        st->wifi_signal = -1;
        st->wifi_target_ssid[0] = '\0';
        return 0;
    case NETREC_ACT_WIFI_STATUS:
        return 0;
    case NETREC_ACT_PREFS_SET: {
        char buf[128];
        char *f[2] = { 0 };
        mock_split_tabs(arg, buf, sizeof(buf), f, 2);
        for (int i = 0; i < 2; i++) {
            if (!f[i])
                continue;
            if (strncmp(f[i], "theme=", 6) == 0) {
                const char *v = f[i] + 6;
                if (strcmp(v, "dark") == 0 || strcmp(v, "light") == 0)
                    netrec_strcpy(st->pref_theme, sizeof(st->pref_theme), v);
            } else if (strncmp(f[i], "lang=", 5) == 0) {
                const char *v = f[i] + 5;
                if (strcmp(v, "zh") == 0 || strcmp(v, "en") == 0)
                    netrec_strcpy(st->pref_lang, sizeof(st->pref_lang), v);
            }
        }
        return 0;
    }
    case NETREC_ACT_LOG_READ:
        mock_log_for(st, arg);
        return 0;
    case NETREC_ACT_LOG_REFRESH:
        mock_log_for(st, st->log_current);
        return 0;
    case NETREC_ACT_QUIT:
        return 0;
    }
    return 0;
}

void backend_mock_poll(netrec_backend_t *b, netrec_state_t *st)
{
    mock_priv_t *p = b ? (mock_priv_t *)b->priv : NULL;
    if (!p || !st)
        return;
    if (!p->seeded) {
        mock_fill_base(st);
        p->seeded = 1;
    }
    uint32_t now = netrec_now_ms();

    if (p->scanning && (int32_t)(now - p->scan_done_ms) >= 0) {
        p->scanning = 0;
        mock_fill_wifi_aps(st);
        st->wifi_scanning = 0;
        st->wifi_scan_done = 1;
        st->wifi_scan_failed = 0;
    }

    if (p->connecting && (int32_t)(now - p->connect_done_ms) >= 0) {
        p->connecting = 0;
        st->wifi_connecting = 0;
        if (strcmp(p->connect_psk, "wrongpass") == 0) {
            st->wifi = NETREC_WIFI_FAIL;
            netrec_strcpy(st->wifi_error_token, sizeof(st->wifi_error_token),
                          "bad-psk");
            netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                          "Wi-Fi 密码不正确，请重新输入。");
        } else if (p->connect_same) {
            st->wifi = NETREC_WIFI_UP;
            netrec_strcpy(st->ssid, sizeof(st->ssid), p->connect_ssid);
        } else {
            /* R30: different SSID saves profile + reboots recovery (~20 s). */
            st->wifi_rebooting = 1;
            st->wifi = NETREC_WIFI_DOWN;
            st->ssid[0] = '\0';
            st->ip[0] = '\0';
            netrec_strcpy(p->reboot_ssid, sizeof(p->reboot_ssid), p->connect_ssid);
            p->reboot_to_default = 0;
            p->rebooting = 1;
            p->reboot_done_ms = now + 2500;
        }
    }

    if (p->rebooting && (int32_t)(now - p->reboot_done_ms) >= 0) {
        p->rebooting = 0;
        st->wifi_rebooting = 0;
        st->wifi = NETREC_WIFI_UP;
        if (p->reboot_to_default) {
            netrec_strcpy(st->ssid, sizeof(st->ssid), "HomeNet-5G");
        } else {
            netrec_strcpy(st->ssid, sizeof(st->ssid), p->reboot_ssid);
        }
        netrec_strcpy(st->ip, sizeof(st->ip), "192.168.2.240");
        st->wifi_signal = 78;
        st->wifi_target_ssid[0] = '\0';
    }

    if (p->flash_active && st->flash == NETREC_FLASH_RUNNING &&
        (int32_t)(now - p->flash_next_ms) >= 0) {
        p->flash_next_ms = now + 60;
        int pct = st->flash_percent + 20;
        if (pct >= 100) {
            pct = 100;
            p->flash_active = 0;
            st->flash = NETREC_FLASH_DONE;
            st->flash_percent = 100;
            st->flash_written = st->flash_total;
            st->flash_speed_bps = 18.4 * 1024.0 * 1024.0;
            st->flash_eta_s = 0;
            st->flash_duration_s = 2.6;
            st->flash_verified = 1;
            netrec_strcpy(st->flash_verify_md5, sizeof(st->flash_verify_md5),
                          st->flash_image_md5);
            netrec_strcpy(st->flash_phase, sizeof(st->flash_phase), "done");
            netrec_strcpy(st->flash_msg, sizeof(st->flash_msg),
                          st->flash_dryrun ? "试运行完成（未写入设备）"
                                           : "写入完成（已回读校验）");
            snprintf(st->flash_finished_at, sizeof(st->flash_finished_at),
                     "2026-12-17 14:05:12");
            netrec_strcpy(st->lock, sizeof(st->lock), "idle");
            st->lock_owner[0] = st->lock_op[0] = st->lock_message[0] = '\0';
        } else {
            st->flash_percent = pct;
            st->flash_written =
                (uint64_t)((double)st->flash_total * pct / 100.0);
            st->flash_speed_bps = 18.4 * 1024.0 * 1024.0;
            st->flash_eta_s = 1;
        }
    }

    if (p->backup_active && st->backup_state == NETREC_OP_RUNNING &&
        (int32_t)(now - p->backup_next_ms) >= 0) {
        p->backup_next_ms = now + 70;
        int pct = st->backup_percent + 20;
        if (pct >= 100) {
            pct = 100;
            p->backup_active = 0;
            st->backup_state = NETREC_OP_DONE;
            st->backup_percent = 100;
            st->backup_written = st->backup_total;
            st->backup_speed_bps = 16.2 * 1024.0 * 1024.0;
            st->backup_eta_s = 0;
            netrec_strcpy(st->backup_md5, sizeof(st->backup_md5),
                          "7e2c9a1b4d6f8035a1c2e3d4f5b6a7c8");
            netrec_strcpy(st->backup_phase, sizeof(st->backup_phase), "done");
            netrec_strcpy(st->backup_msg, sizeof(st->backup_msg), "备份完成");
            mock_stamp(st->backup_finished_at, sizeof(st->backup_finished_at));
            st->backup_view = NETREC_BACKUP_VIEW_RESULT;
            st->backup_view_restore = 0;
            netrec_strcpy(st->lock, sizeof(st->lock), "idle");
            st->lock_owner[0] = st->lock_op[0] = st->lock_message[0] = '\0';
        } else {
            st->backup_percent = pct;
            st->backup_written =
                (uint64_t)((double)st->backup_total * pct / 100.0);
        }
    }

    if (p->offer_active && st->backup_state == NETREC_OP_OFFER &&
        (int32_t)(now - p->offer_next_ms) >= 0) {
        p->offer_next_ms = now + 1000;
        if (st->backup_expires_in > 0)
            st->backup_expires_in--;
        if (st->backup_expires_in <= 0) {
            p->offer_active = 0;
            st->backup_state = NETREC_OP_CANCELLED;
            netrec_strcpy(st->backup_error_token, sizeof(st->backup_error_token),
                          "token-expired");
            netrec_strcpy(st->backup_error, sizeof(st->backup_error),
                          "等待超时，请重新开始备份。");
            netrec_strcpy(st->backup_msg, sizeof(st->backup_msg), "流式令牌已过期");
            mock_stamp(st->backup_finished_at, sizeof(st->backup_finished_at));
            st->backup_view = NETREC_BACKUP_VIEW_RESULT;
            st->backup_view_restore = 0;
            netrec_strcpy(st->lock, sizeof(st->lock), "idle");
            st->lock_owner[0] = st->lock_op[0] = st->lock_message[0] = '\0';
        }
    }

    if (p->restore_active && st->restore_state == NETREC_OP_RUNNING &&
        (int32_t)(now - p->restore_next_ms) >= 0) {
        p->restore_next_ms = now + 60;
        int pct = st->restore_percent + 20;
        if (pct >= 100) {
            pct = 100;
            p->restore_active = 0;
            st->restore_state = NETREC_OP_DONE;
            st->restore_percent = 100;
            st->restore_written = st->restore_total;
            st->restore_speed_bps = 18.4 * 1024.0 * 1024.0;
            st->restore_eta_s = 0;
            netrec_strcpy(st->restore_verify_md5, sizeof(st->restore_verify_md5),
                          st->restore_md5);
            netrec_strcpy(st->restore_phase, sizeof(st->restore_phase), "done");
            netrec_strcpy(st->restore_msg, sizeof(st->restore_msg),
                          "恢复完成（已回读校验）");
            mock_stamp(st->restore_finished_at, sizeof(st->restore_finished_at));
            st->backup_view = NETREC_BACKUP_VIEW_RESULT;
            st->backup_view_restore = 1;
            netrec_strcpy(st->lock, sizeof(st->lock), "idle");
            st->lock_owner[0] = st->lock_op[0] = st->lock_message[0] = '\0';
        } else {
            st->restore_percent = pct;
            st->restore_written =
                (uint64_t)((double)st->restore_total * pct / 100.0);
        }
    }
}

void backend_mock_init(netrec_backend_t *b, netrec_state_t *st)
{
    mock_priv_t *p = (mock_priv_t *)calloc(1, sizeof(mock_priv_t));
    b->priv = p;
    if (st) {
        mock_fill_base(st);
        p->seeded = 1;
    }
}

netrec_backend_t *backend_create_mock(int argc, char **argv)
{
    (void)argc;
    (void)argv;
    netrec_backend_t *b = (netrec_backend_t *)calloc(1, sizeof(*b));
    if (!b)
        return NULL;
    b->kind = BE_MOCK;
    netrec_strcpy(b->images_dir, sizeof(b->images_dir), "/cache/images");
    backend_mock_init(b, NULL);
    return b;
}
