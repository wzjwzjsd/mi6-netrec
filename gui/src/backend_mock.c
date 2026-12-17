/*
 * backend_mock.c — host mock backend.
 *
 * Simulates the recovery environment deterministically so the UI can be
 * developed, demonstrated and screenshotted without touching a phone.
 * The state machine mirrors what netrec-ctl.sh reports on the device:
 *   wifi:     reconnect -> CONNECTING (2 s) -> UP
 *   flash:    IDLE -> ARMED -> RUNNING (18.4 MB/s) -> DONE
 *   rollback: START -> running (2.5 s) -> done
 *   wifi page: scan (1.2 s) -> AP list; connect (2.5 s) -> UP / FAIL
 */
#include "backend_internal.h"
#include "backend_util.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MOCK_IMG1_SIZE 41943040ULL /* 40.0 MiB: nura recovery image   */
#define MOCK_IMG2_SIZE 67108864ULL /* 64.0 MiB: stock recovery backup */
#define MOCK_IMG3_SIZE 41533440ULL /* 39.6 MiB: hybrid v14 image      */

typedef struct {
    uint32_t wifi_done_at;
    uint32_t flash_started_at;
    uint32_t rollback_done_at;
    uint32_t scan_done_at;
    uint32_t connect_done_at;
    char     connect_ssid[64];
    char     connect_sec[16];
    char     connect_psk[64];
    int      initialized;
} mock_priv_t;

/* Deterministic demo APs (sorted by signal, strongest first). */
static const struct {
    const char *ssid;
    int         dbm;
    int         pct;
    const char *security;
    int         freq;
} DEMO_APS[] = {
    { "MyRouter-5G",      -42, 91, "WPA2",       5180 },
    { "Xiaomi_5G",           -55, 79, "WPA2",       5745 },
    { "MyRouter-2.4G",    -61, 71, "OPEN",       2437 },
    { "ChinaNet-8F2A",       -68, 58, "WPA2/WPA3",  2462 },
    { "TP-LINK_3C21",        -74, 45, "WPA2",       2412 },
    { "Xiaomi_2.4G",         -80, 33, "WPA2",       2412 },
    { "HUAWEI-9K2",          -85, 21, "WPA3",       5745 },
};
#define DEMO_AP_COUNT ((int)(sizeof(DEMO_APS) / sizeof(DEMO_APS[0])))

static void mock_fill_aps(netrec_state_t *st, const char *connected_ssid)
{
    st->wifi_ap_count = DEMO_AP_COUNT;
    st->wifi_scan_count = DEMO_AP_COUNT;
    for (int i = 0; i < DEMO_AP_COUNT; i++) {
        netrec_ap_t *ap = &st->wifi_aps[i];
        memset(ap, 0, sizeof(*ap));
        netrec_strcpy(ap->ssid, sizeof(ap->ssid), DEMO_APS[i].ssid);
        ap->dbm = DEMO_APS[i].dbm;
        ap->pct = DEMO_APS[i].pct;
        netrec_strcpy(ap->security, sizeof(ap->security),
                      DEMO_APS[i].security);
        ap->freq = DEMO_APS[i].freq;
        ap->connected = connected_ssid && connected_ssid[0] &&
                        strcmp(ap->ssid, connected_ssid) == 0;
    }
    st->wifi_scan_seq++;
}

static const char *LOG_STATUS =
    "[  9.412] netrec: recovery initramfs v1 (nura 6.0 / sagit)\n"
    "[  9.604] netrec: mount /dev/disk/by-partlabel/modem -> /lib/firmware\n"
    "[ 10.112] qrtr: name service up; rmtfs, tqftpserv, pd-mapper registered\n"
    "[ 10.534] remoteproc: modem brought out of reset\n"
    "[ 11.220] icnss: QMI server connected (state 0x981)\n"
    "[ 11.884] netrec: wlan0 up, scan -> 6 APs\n"
    "[ 12.410] netrec: associated \"MyRouter-2.4G\" (open)\n"
    "[ 12.652] udhcpc: lease 192.168.2.240/24 gw 192.168.2.1\n"
    "[ 12.900] dropbear: listening on 0.0.0.0:22\n"
    "[ 13.045] netrec: adb tcp 5555 ready (usb not used)\n"
    "[ 13.201] netrec: GUI started (LVGL 8.3, fb0 1080x1920)\n";

static const char *LOG_IMAGES =
    "[ 12.900] dropbear: listening on 0.0.0.0:22\n"
    "[ 13.045] netrec: adb tcp 5555 ready (usb not used)\n"
    "[ 13.201] netrec: GUI started (LVGL 8.3, fb0 1080x1920)\n"
    "[ 14.050] netrec-ctl: scan-images dir=/images\n"
    "[ 14.061] netrec-ctl: found 3 *.img files\n"
    "[ 14.298] netrec-ctl: md5 computed + cached for 3 images\n";

static const char *LOG_FLASH_RUN =
    "[ 84.201] netrec-flash: image md5 verified 7fd1c2a4e0b9d82f6a3c5e1f0b7a9d42\n"
    "[ 84.350] netrec-flash: dry-run=1 target=/dev/disk/by-partlabel/recovery\n"
    "[ 84.352] netrec-flash: dd bs=4M conv=fsync -> recovery (40.0 MB)\n"
    "[ 86.020] netrec-flash: written 25.0/40.0 MiB  speed 18.4 MB/s\n";

static const char *LOG_FLASH_DONE =
    "[ 84.201] netrec-flash: image md5 verified 7fd1c2a4e0b9d82f6a3c5e1f0b7a9d42\n"
    "[ 84.352] netrec-flash: dd bs=4M conv=fsync -> recovery (40.0 MB)\n"
    "[ 86.612] netrec-flash: written 40.0/40.0 MiB  speed 18.4 MB/s\n"
    "[ 86.618] netrec-flash: write finished, reading back...\n"
    "[ 86.902] netrec-flash: readback md5 match -> OK\n"
    "[ 86.905] netrec-flash: DONE\n";

static const char *LOG_FLASH_ERR =
    "[ 84.201] netrec-flash: image md5 verified 7fd1c2a4e0b9d82f6a3c5e1f0b7a9d42\n"
    "[ 84.352] netrec-flash: dd bs=4M conv=fsync -> recovery (40.0 MB)\n"
    "[ 85.104] netrec-flash: write error at 12.4 MiB: Input/output error\n"
    "[ 85.105] netrec-flash: ABORT (dry-run: target untouched)\n";

static void mock_set_log(netrec_state_t *st, const char *text)
{
    netrec_strcpy(st->log_tail, sizeof(st->log_tail), text);
}

static void mock_fill_base(netrec_state_t *st)
{
    netrec_image_t *im;
    netrec_state_init(st);
    netrec_strcpy(st->mode, sizeof(st->mode), "recovery");
    netrec_strcpy(st->device, sizeof(st->device), "Xiaomi Mi 6 (sagit)");
    netrec_strcpy(st->kernel, sizeof(st->kernel),
                  "6.0.19-postmarketos-qcom-msm8998");
    netrec_strcpy(st->target_part, sizeof(st->target_part), "recovery");
    netrec_strcpy(st->target_dev, sizeof(st->target_dev),
                  "/dev/disk/by-partlabel/recovery");
    netrec_strcpy(st->images_dir, sizeof(st->images_dir), "/images");
    netrec_strcpy(st->scripts_dir, sizeof(st->scripts_dir), "/usr/share/netrec");
    netrec_strcpy(st->log_file, sizeof(st->log_file), "/tmp/netrec.log");
    netrec_strcpy(st->config_file, sizeof(st->config_file), "/etc/netrec/netrec.conf");
    netrec_strcpy(st->backend_name, sizeof(st->backend_name), "mock");

    st->wifi = NETREC_WIFI_UP;
    netrec_strcpy(st->ssid, sizeof(st->ssid), "MyRouter-2.4G");
    netrec_strcpy(st->ip, sizeof(st->ip), "192.168.2.240");
    netrec_strcpy(st->gateway, sizeof(st->gateway), "192.168.2.1");
    netrec_strcpy(st->iface, sizeof(st->iface), "wlan0");
    st->wifi_signal = 78;
    st->ssh_up = 1;
    st->adb_up = 1;
    st->ssh_port = 22;
    st->adb_port = 5555;
    netrec_strcpy(st->ssh_code, sizeof(st->ssh_code), "314159");

    netrec_strcpy(st->cfg_ssid, sizeof(st->cfg_ssid), "MyRouter-2.4G");
    netrec_strcpy(st->cfg_ip, sizeof(st->cfg_ip), "192.168.2.240");
    netrec_strcpy(st->cfg_gateway, sizeof(st->cfg_gateway), "192.168.2.1");
    netrec_strcpy(st->cfg_netmask, sizeof(st->cfg_netmask), "255.255.255.0");

    st->rollback_available = 1;
    netrec_strcpy(st->rollback_name, sizeof(st->rollback_name),
                  "recovery-orig-stock.img");
    netrec_strcpy(st->rollback_md5, sizeof(st->rollback_md5),
                  "0123456789abcdef0123456789abcdef");
    netrec_strcpy(st->rollback_msg, sizeof(st->rollback_msg), "备份可用，可随时回滚");

    st->image_count = 3;
    im = st->images;
    netrec_strcpy(im[0].name, sizeof(im[0].name), "netrec-nura-r13.img");
    netrec_strcpy(im[0].path, sizeof(im[0].path), "/images/netrec-nura-r13.img");
    netrec_strcpy(im[0].md5, sizeof(im[0].md5),
                  "7fd1c2a4e0b9d82f6a3c5e1f0b7a9d42");
    im[0].size = MOCK_IMG1_SIZE;
    im[0].mtime = 1765584000ULL;
    im[0].md5_known = 1;

    netrec_strcpy(im[1].name, sizeof(im[1].name), "recovery-orig-stock.img");
    netrec_strcpy(im[1].path, sizeof(im[1].path), "/images/recovery-orig-stock.img");
    netrec_strcpy(im[1].md5, sizeof(im[1].md5),
                  "0123456789abcdef0123456789abcdef");
    im[1].size = MOCK_IMG2_SIZE;
    im[1].mtime = 1765497600ULL;
    im[1].md5_known = 1;

    netrec_strcpy(im[2].name, sizeof(im[2].name), "netrec-hybrid-v14.img");
    netrec_strcpy(im[2].path, sizeof(im[2].path), "/images/netrec-hybrid-v14.img");
    netrec_strcpy(im[2].md5, sizeof(im[2].md5),
                  "37f27f2dd3bebfa47b3e59807eb3c26b");
    im[2].size = MOCK_IMG3_SIZE;
    im[2].mtime = 1765411200ULL;
    im[2].md5_known = 1;

    st->image_selected = 0;
    st->flash = NETREC_FLASH_IDLE;
    st->flash_dryrun = 1;
    st->uptime_s = 86;

    /* Wi-Fi page (R18) demo data */
    st->wifi_scanning = 0;
    st->wifi_scan_done = 1;
    st->wifi_scan_failed = 0;
    st->wifi_connecting = 0;
    st->wifi_target_ssid[0] = '\0';
    st->wifi_error[0] = '\0';
    mock_fill_aps(st, st->ssid);

    mock_set_log(st, LOG_STATUS);
}

/* Deterministic state for screenshots.  Scenario N == visible screen N for
 * 0..4; 5..7 are extra flash states used by the screenshot harness. */
void backend_mock_scenario(netrec_backend_t *b, netrec_state_t *st, int scenario)
{
    (void)b;
    mock_fill_base(st);
    switch (scenario) {
    case 0: /* diagnostics, everything up */
        break;
    case 1: /* image list */
        mock_set_log(st, LOG_IMAGES);
        break;
    case 2: /* flash progress 62% */
        st->flash = NETREC_FLASH_RUNNING;
        netrec_strcpy(st->flash_image, sizeof(st->flash_image), "netrec-nura-r13.img");
        st->flash_total = MOCK_IMG1_SIZE;
        st->flash_written = (uint64_t)(MOCK_IMG1_SIZE * 0.625);
        st->flash_percent = 62;
        st->flash_speed_bps = 18.4 * 1024.0 * 1024.0;
        st->flash_eta_s = 1;
        netrec_strcpy(st->flash_msg, sizeof(st->flash_msg),
                      "写入中 dd bs=4M conv=fsync");
        mock_set_log(st, LOG_FLASH_RUN);
        break;
    case 3: /* rollback / reboot page */
        break;
    case 4: /* settings */
        break;
    case 5: /* flash confirmation */
        st->flash = NETREC_FLASH_ARMED;
        netrec_strcpy(st->flash_image, sizeof(st->flash_image), "netrec-nura-r13.img");
        st->flash_total = MOCK_IMG1_SIZE;
        st->flash_percent = 0;
        st->flash_dryrun = 1;
        mock_set_log(st, LOG_FLASH_RUN);
        break;
    case 6: /* flash done */
        st->flash = NETREC_FLASH_DONE;
        netrec_strcpy(st->flash_image, sizeof(st->flash_image), "netrec-nura-r13.img");
        st->flash_total = MOCK_IMG1_SIZE;
        st->flash_written = MOCK_IMG1_SIZE;
        st->flash_percent = 100;
        st->flash_speed_bps = 18.4 * 1024.0 * 1024.0;
        st->flash_eta_s = 0;
        netrec_strcpy(st->flash_msg, sizeof(st->flash_msg), "写入结束，镜像校验通过");
        mock_set_log(st, LOG_FLASH_DONE);
        break;
    case 7: /* flash error */
        st->flash = NETREC_FLASH_ERROR;
        netrec_strcpy(st->flash_image, sizeof(st->flash_image), "netrec-nura-r13.img");
        st->flash_total = MOCK_IMG1_SIZE;
        st->flash_written = (uint64_t)(12.4 * 1024 * 1024);
        st->flash_percent = 31;
        st->flash_speed_bps = 18.4 * 1024.0 * 1024.0;
        st->flash_eta_s = -1;
        netrec_strcpy(st->flash_error, sizeof(st->flash_error),
                      "写入错误：Input/output error（试运行，目标未改动）");
        mock_set_log(st, LOG_FLASH_ERR);
        break;
    case 8: /* Wi-Fi page: scanning */
        mock_fill_aps(st, st->ssid);
        st->wifi_scanning = 1;
        st->wifi_scan_done = 0;
        st->wifi_scan_failed = 0;
        st->wifi_scan_count = 0;
        break;
    case 9: /* Wi-Fi page: AP list after a scan */
        mock_fill_aps(st, st->ssid);
        st->wifi_scanning = 0;
        st->wifi_scan_done = 1;
        break;
    case 10: /* Wi-Fi page: WPA password dialog for Xiaomi_5G */
        mock_fill_aps(st, st->ssid);
        st->wifi_scanning = 0;
        st->wifi_scan_done = 1;
        netrec_strcpy(st->wifi_target_ssid, sizeof(st->wifi_target_ssid),
                      "Xiaomi_5G");
        break;
    case 11: /* Wi-Fi page: connecting to Xiaomi_5G */
        mock_fill_aps(st, st->ssid);
        st->wifi_scanning = 0;
        st->wifi_scan_done = 1;
        st->wifi = NETREC_WIFI_CONNECTING;
        st->wifi_connecting = 1;
        netrec_strcpy(st->wifi_target_ssid, sizeof(st->wifi_target_ssid),
                      "Xiaomi_5G");
        break;
    case 12: /* Wi-Fi page: connected to Xiaomi_5G (DHCP lease) */
        st->wifi = NETREC_WIFI_UP;
        st->wifi_connecting = 0;
        netrec_strcpy(st->ssid, sizeof(st->ssid), "Xiaomi_5G");
        netrec_strcpy(st->ip, sizeof(st->ip), "192.168.2.50");
        netrec_strcpy(st->gateway, sizeof(st->gateway), "192.168.2.1");
        st->wifi_signal = 79;
        mock_fill_aps(st, "Xiaomi_5G");
        st->wifi_scanning = 0;
        st->wifi_scan_done = 1;
        break;
    case 13: /* Wi-Fi page: association failure (Material error dialog) */
        mock_fill_aps(st, st->ssid);
        st->wifi_scanning = 0;
        st->wifi_scan_done = 1;
        st->wifi = NETREC_WIFI_FAIL;
        st->wifi_connecting = 0;
        st->ip[0] = '\0';
        st->wifi_signal = -1;
        netrec_strcpy(st->wifi_target_ssid, sizeof(st->wifi_target_ssid),
                      "Xiaomi_5G");
        netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                      "密码错误：WPA 四次握手失败（预共享密钥不匹配）");
        break;
    default:
        break;
    }
    st->tick++;
}

void backend_mock_init(netrec_backend_t *b, netrec_state_t *st)
{
    mock_priv_t *p = (mock_priv_t *)b->priv;
    memset(p, 0, sizeof(*p));
    mock_fill_base(st);
    p->initialized = 1;
    st->tick++;
}

static void mock_apply_flash_progress(netrec_state_t *st, mock_priv_t *p,
                                      uint32_t now)
{
    double elapsed;
    uint64_t written;
    uint64_t left;
    const double speed = 18.4 * 1024.0 * 1024.0;

    if (st->flash != NETREC_FLASH_RUNNING || st->flash_total == 0 ||
        p->flash_started_at == 0)
        return;

    elapsed = (double)(now - p->flash_started_at) / 1000.0;
    written = (uint64_t)(elapsed * speed);
    if (written > st->flash_total)
        written = st->flash_total;
    st->flash_written = written;
    st->flash_percent = (int)((written * 100ULL) / st->flash_total);
    st->flash_speed_bps = speed;
    left = st->flash_total - written;
    st->flash_eta_s = (int)((double)left / speed + 0.5);

    if (written >= st->flash_total) {
        st->flash = NETREC_FLASH_DONE;
        st->flash_percent = 100;
        st->flash_eta_s = 0;
        netrec_strcpy(st->flash_msg, sizeof(st->flash_msg),
                      "写入结束，镜像校验通过");
        mock_set_log(st, LOG_FLASH_DONE);
        p->flash_started_at = 0;
        st->tick++;
    } else {
        snprintf(st->flash_msg, sizeof(st->flash_msg),
                 "写入中 dd bs=4M conv=fsync  (%d%%)", st->flash_percent);
        st->tick++;
    }
}

static void mock_finish_scan(netrec_state_t *st)
{
    const char *cur = (st->wifi == NETREC_WIFI_UP) ? st->ssid : NULL;
    mock_fill_aps(st, cur);
    st->wifi_scanning = 0;
    st->wifi_scan_done = 1;
    st->wifi_scan_failed = 0;
    st->tick++;
}

static void mock_finish_connect(netrec_state_t *st, mock_priv_t *p)
{
    if (strcmp(p->connect_psk, "wrongpass") == 0) {
        st->wifi = NETREC_WIFI_FAIL;
        st->wifi_connecting = 0;
        netrec_strcpy(st->wifi_error, sizeof(st->wifi_error),
                      "密码错误：WPA 四次握手失败（预共享密钥不匹配）");
    } else {
        st->wifi = NETREC_WIFI_UP;
        st->wifi_connecting = 0;
        netrec_strcpy(st->ssid, sizeof(st->ssid), p->connect_ssid);
        netrec_strcpy(st->ip, sizeof(st->ip), "192.168.2.50");
        netrec_strcpy(st->gateway, sizeof(st->gateway), "192.168.2.1");
        st->wifi_signal = 79;
        st->wifi_error[0] = '\0';
        mock_fill_aps(st, st->ssid);
    }
    p->connect_done_at = 0;
    st->tick++;
}

void backend_mock_poll(netrec_backend_t *b, netrec_state_t *st)
{
    mock_priv_t *p = (mock_priv_t *)b->priv;
    uint32_t now = netrec_now_ms();

    if (!p->initialized) {
        backend_mock_init(b, st);
        return;
    }
    if (st->wifi == NETREC_WIFI_CONNECTING && p->wifi_done_at &&
        now >= p->wifi_done_at) {
        st->wifi = NETREC_WIFI_UP;
        netrec_strcpy(st->ssid, sizeof(st->ssid), st->cfg_ssid);
        netrec_strcpy(st->ip, sizeof(st->ip), st->cfg_ip);
        netrec_strcpy(st->gateway, sizeof(st->gateway), st->cfg_gateway);
        p->wifi_done_at = 0;
        st->tick++;
    }
    /* Wi-Fi page: delayed scan / connect completion (deterministic timers) */
    if (st->wifi_scanning && p->scan_done_at && now >= p->scan_done_at)
        mock_finish_scan(st);
    if (st->wifi_connecting && p->connect_done_at &&
        now >= p->connect_done_at)
        mock_finish_connect(st, p);
    mock_apply_flash_progress(st, p, now);

    if (st->rollback_running && p->rollback_done_at && now >= p->rollback_done_at) {
        st->rollback_running = 0;
        st->rollback_done = 1;
        netrec_strcpy(st->rollback_msg, sizeof(st->rollback_msg),
                      "回滚完成（mock）：目标分区已写回恢复镜像");
        p->rollback_done_at = 0;
        st->tick++;
    }
    if (st->uptime_s < 100000)
        st->uptime_s++;
}

static int mock_select_image(netrec_state_t *st, const char *arg)
{
    int idx = -1;
    if (!arg)
        return -1;
    for (int i = 0; i < st->image_count; i++) {
        if (strcmp(st->images[i].path, arg) == 0 ||
            strcmp(st->images[i].name, arg) == 0) {
            idx = i;
            break;
        }
    }
    if (idx < 0)
        return -1;
    st->image_selected = idx;
    st->tick++;
    return 0;
}

static void mock_arm_flash(netrec_state_t *st)
{
    if (st->image_selected < 0 || st->image_selected >= st->image_count) {
        st->flash = NETREC_FLASH_IDLE;
        return;
    }
    st->flash = NETREC_FLASH_ARMED;
    netrec_strcpy(st->flash_image, sizeof(st->flash_image),
                  st->images[st->image_selected].name);
    st->flash_total = st->images[st->image_selected].size;
    st->flash_written = 0;
    st->flash_percent = 0;
    st->flash_error[0] = '\0';
    st->flash_dryrun = 1;
    netrec_strcpy(st->flash_msg, sizeof(st->flash_msg),
                  "已确认镜像与目标分区，等待开始");
    st->tick++;
}

/* ---------- Wi-Fi page demo actions (R18) -------------------------------- */

static int mock_copy_field(const char *s, size_t n, char *dst, size_t dstsz)
{
    if (n >= dstsz)
        n = dstsz - 1;
    memcpy(dst, s, n);
    dst[n] = '\0';
    return 0;
}

static int mock_parse_connect_arg(const char *arg, char *ssid, size_t ssz,
                                  char *sec, size_t secsz, char *psk,
                                  size_t psz)
{
    const char *p, *t;
    if (!arg || !arg[0])
        return -1;
    ssid[0] = sec[0] = psk[0] = '\0';
    p = arg;
    t = strchr(p, '\t');
    if (!t)
        return -1;
    mock_copy_field(p, (size_t)(t - p), ssid, ssz);
    p = t + 1;
    t = strchr(p, '\t');
    if (t) {
        mock_copy_field(p, (size_t)(t - p), sec, secsz);
        mock_copy_field(t + 1, strlen(t + 1), psk, psz);
    } else {
        mock_copy_field(p, strlen(p), sec, secsz);
    }
    if (sec[0] == '\0')
        netrec_strcpy(sec, secsz, "OPEN");
    return ssid[0] ? 0 : -1;
}

int backend_mock_action(netrec_backend_t *b, netrec_state_t *st,
                        netrec_action_t act, const char *arg)
{
    mock_priv_t *p = (mock_priv_t *)b->priv;
    uint32_t now = netrec_now_ms();

    switch (act) {
    case NETREC_ACT_REFRESH:
        st->tick++;
        return 0;
    case NETREC_ACT_RESCAN:
        st->scanning = 0;
        mock_set_log(st, LOG_IMAGES);
        st->tick++;
        return 0;
    case NETREC_ACT_WIFI_RECONNECT:
        st->wifi = NETREC_WIFI_CONNECTING;
        netrec_strcpy(st->ssid, sizeof(st->ssid), st->cfg_ssid);
        netrec_strcpy(st->ip, sizeof(st->ip), "0.0.0.0");
        p->wifi_done_at = now + 2000;
        st->tick++;
        return 0;
    case NETREC_ACT_WIFI_SCAN:
        if (st->wifi_scanning)
            return 0;
        st->wifi_scanning = 1;
        st->wifi_scan_done = 0;
        st->wifi_scan_failed = 0;
        st->wifi_scan_count = 0;
        st->wifi_error[0] = '\0';
        p->scan_done_at = now + 1200;
        st->tick++;
        return 0;
    case NETREC_ACT_WIFI_STATUS:
        st->tick++;
        return 0;
    case NETREC_ACT_WIFI_CONNECT: {
        char ssid[64], sec[16], psk[64];
        if (mock_parse_connect_arg(arg, ssid, sizeof(ssid), sec, sizeof(sec),
                                   psk, sizeof(psk)) != 0)
            return -1;
        netrec_strcpy(st->wifi_target_ssid, sizeof(st->wifi_target_ssid), ssid);
        netrec_strcpy(p->connect_ssid, sizeof(p->connect_ssid), ssid);
        netrec_strcpy(p->connect_sec, sizeof(p->connect_sec), sec);
        netrec_strcpy(p->connect_psk, sizeof(p->connect_psk), psk);
        st->wifi = NETREC_WIFI_CONNECTING;
        st->wifi_connecting = 1;
        st->wifi_error[0] = '\0';
        p->connect_done_at = now + 2500;
        st->tick++;
        return 0;
    }
    case NETREC_ACT_WIFI_DISCONNECT:
        st->wifi = NETREC_WIFI_DOWN;
        st->wifi_connecting = 0;
        st->wifi_scanning = 0;
        p->connect_done_at = 0;
        st->ssid[0] = '\0';
        st->ip[0] = '\0';
        st->gateway[0] = '\0';
        st->wifi_signal = -1;
        st->wifi_error[0] = '\0';
        mock_fill_aps(st, NULL);
        st->tick++;
        return 0;
    case NETREC_ACT_SSH_START:
        st->ssh_up = 1;
        st->tick++;
        return 0;
    case NETREC_ACT_ADB_START:
        st->adb_up = 1;
        st->tick++;
        return 0;
    case NETREC_ACT_SELECT_IMAGE:
        return mock_select_image(st, arg);
    case NETREC_ACT_FLASH_ARM:
        mock_arm_flash(st);
        return 0;
    case NETREC_ACT_FLASH_START:
        if (st->flash != NETREC_FLASH_ARMED)
            return -1;
        st->flash = NETREC_FLASH_RUNNING;
        st->flash_written = 0;
        st->flash_percent = 0;
        st->flash_speed_bps = 0;
        st->flash_eta_s = -1;
        p->flash_started_at = now;
        netrec_strcpy(st->flash_msg, sizeof(st->flash_msg), "写入中 dd bs=4M conv=fsync");
        mock_set_log(st, LOG_FLASH_RUN);
        st->tick++;
        return 0;
    case NETREC_ACT_FLASH_CANCEL:
        if (st->flash == NETREC_FLASH_RUNNING) {
            st->flash = NETREC_FLASH_CANCELLED;
            st->flash_error[0] = '\0';
            st->flash_eta_s = -1;
            netrec_strcpy(st->flash_msg, sizeof(st->flash_msg),
                          "已中止（mock，目标未改动）");
            p->flash_started_at = 0;
            mock_set_log(st, LOG_FLASH_ERR);
            st->tick++;
        }
        return 0;
    case NETREC_ACT_FLASH_DISMISS:
        st->flash = NETREC_FLASH_IDLE;
        st->flash_percent = 0;
        st->flash_written = 0;
        st->tick++;
        return 0;
    case NETREC_ACT_ROLLBACK_START:
        st->rollback_running = 1;
        st->rollback_done = 0;
        netrec_strcpy(st->rollback_msg, sizeof(st->rollback_msg),
                      "回滚执行中：写入 recovery-orig-stock.img");
        p->rollback_done_at = now + 2500;
        st->tick++;
        return 0;
    case NETREC_ACT_REBOOT_SYSTEM:
    case NETREC_ACT_REBOOT_RECOVERY:
        netrec_strcpy(st->rollback_msg, sizeof(st->rollback_msg),
                      "重启命令已发送（mock）");
        st->tick++;
        return 0;
    default:
        return -1;
    }
}

netrec_backend_t *backend_create_mock(int argc, char **argv)
{
    netrec_backend_t *b;
    (void)argc;
    (void)argv;
    b = (netrec_backend_t *)calloc(1, sizeof(*b));
    if (!b)
        return NULL;
    b->kind = BE_MOCK;
    b->priv = calloc(1, sizeof(mock_priv_t));
    if (!b->priv) {
        free(b);
        return NULL;
    }
    return b;
}
