/**
 * netrec.h — backend/UI interface of the Mi 6 net-recovery GUI.
 *
 * The GUI never talks to the recovery environment directly: all business
 * logic lives behind this interface.  Two implementations exist:
 *
 *   backend_mock  — host mock, deterministic scenarios for screenshots/UI dev.
 *   backend_shell — device backend, drives scripts/netrec-ctl.sh and parses
 *                   its key=value output (works in a distro initramfs, in the
 *                   hybrid TWRP recovery, or in Android with the right ctl).
 *
 * Keeping UI and backend apart means the same aarch64 binary can be dropped
 * into a distro initramfs, a TWRP ramdisk, or run on the host for UI work.
 */
#ifndef NETREC_H
#define NETREC_H

#include <stdint.h>
#include <stddef.h>

#define NETREC_MAX_IMAGES   24
#define NETREC_MAX_APS      24
#define NETREC_LOG_SIZE     4096
#define NETREC_PATH_LEN     256
#define NETREC_STR_LEN      96

/* Wi-Fi scan / connect flow (R18).
 *
 * The state is filled by both backends:
 *   mock  — deterministic demo data for host screenshots / click tests
 *   shell — parsed from `netrec-ctl.sh wifi-scan|wifi-status|wifi-connect`
 *
 * Security strings are the ones the ctl protocol uses:
 *   OPEN | WEP | WPA | WPA2 | WPA2/WPA3 | WPA3
 */
typedef struct {
    char ssid[64];
    int  dbm;                   /* RSSI, negative dBm (-30 good .. -90 bad)  */
    int  pct;                   /* 0..100 (driver/ctl normalised)            */
    char security[16];
    int  freq;                  /* MHz                                        */
    int  connected;             /* 1 = this AP is the current association    */
} netrec_ap_t;

typedef enum {
    NETREC_WIFI_UNKNOWN = 0,
    NETREC_WIFI_DOWN,       /* iface present, not associated / no IP       */
    NETREC_WIFI_CONNECTING, /* association/udhcpc in progress              */
    NETREC_WIFI_UP,         /* associated + IPv4 address                   */
    NETREC_WIFI_FAIL        /* last attempt failed                         */
} netrec_wifi_t;

typedef enum {
    NETREC_FLASH_IDLE = 0,  /* nothing selected / nothing to do            */
    NETREC_FLASH_ARMED,     /* confirmation panel shown, not started yet   */
    NETREC_FLASH_RUNNING,   /* dd in progress                              */
    NETREC_FLASH_DONE,      /* finished and verified                       */
    NETREC_FLASH_ERROR,     /* failed                                      */
    NETREC_FLASH_CANCELLED  /* aborted by the user (R22: flash-cancel)     */
} netrec_flash_t;

typedef enum {
    NETREC_SCREEN_STATUS = 0,
    NETREC_SCREEN_IMAGES,
    NETREC_SCREEN_FLASH,
    NETREC_SCREEN_RESTORE,
    NETREC_SCREEN_SETTINGS,
    NETREC_SCREEN_WIFI,     /* sub-page of diagnostics, no bottom-nav tab */
    NETREC_SCREEN_COUNT
} netrec_screen_t;

typedef enum {
    NETREC_ACT_REFRESH = 0,     /* re-read status                               */
    NETREC_ACT_RESCAN,          /* re-scan images (and md5)                     */
    NETREC_ACT_WIFI_RECONNECT,  /* ask the recovery script to (re)connect wifi  */
    NETREC_ACT_SSH_START,       /* start ssh server                             */
    NETREC_ACT_ADB_START,       /* start adb tcp server                         */
    NETREC_ACT_SELECT_IMAGE,    /* str_arg = image path or NULL for int_arg     */
    NETREC_ACT_FLASH_ARM,       /* show confirmation for selected image         */
    NETREC_ACT_FLASH_START,     /* really start dd                              */
    NETREC_ACT_FLASH_CANCEL,    /* abort running flash                          */
    NETREC_ACT_FLASH_DISMISS,   /* leave done/error state                       */
    NETREC_ACT_ROLLBACK_START,  /* restore stock recovery from backup           */
    NETREC_ACT_REBOOT_SYSTEM,   /* reboot into Android / installed system       */
    NETREC_ACT_REBOOT_RECOVERY, /* reboot back into recovery                    */
    NETREC_ACT_WIFI_SCAN,       /* wifi-scan: scan for APs, then fill the list  */
    NETREC_ACT_WIFI_CONNECT,    /* wifi-connect: arg = "ssid\tsecurity\tpsk"    */
    NETREC_ACT_WIFI_DISCONNECT, /* wifi-disconnect                              */
    NETREC_ACT_WIFI_STATUS,     /* wifi-status: refresh association/IP          */
    NETREC_ACT_QUIT
} netrec_action_t;

typedef struct {
    char     name[NETREC_STR_LEN];
    char     path[NETREC_PATH_LEN];
    char     md5[33];
    uint64_t size;
    uint64_t mtime;
    int      md5_known;
} netrec_image_t;

typedef struct {
    /* --- environment / static config --------------------------------- */
    char mode[32];              /* "recovery" | "distro" | "mock"            */
    char device[64];
    char kernel[NETREC_STR_LEN];
    char target_part[48];
    char target_dev[NETREC_STR_LEN];
    char images_dir[160];
    char scripts_dir[160];
    char log_file[160];
    char config_file[160];
    char backend_name[32];

    /* --- live network state ------------------------------------------ */
    netrec_wifi_t wifi;
    char ssid[64];
    char ip[48];
    char gateway[48];
    char iface[24];
    int  wifi_signal;           /* 0..100, -1 = unknown                       */
    int  ssh_up, adb_up;
    int  ssh_port, adb_port;
    char ssh_code[8];           /* per-boot 6-digit SSH login code (R19)      */

    /* --- configured (settings page) ---------------------------------- */
    char cfg_ssid[64];
    char cfg_ip[48];
    char cfg_gateway[48];
    char cfg_netmask[48];

    /* --- Wi-Fi page: scan list + connect flow (R18) ------------------- */
    int  wifi_scanning;          /* wifi-scan in progress                     */
    int  wifi_scan_done;         /* list below holds a completed scan         */
    int  wifi_scan_failed;       /* last scan failed                          */
    int  wifi_scan_count;        /* last scan result count (protocol `count=`) */
    uint32_t wifi_scan_seq;      /* bumped whenever wifi_aps is replaced      */
    int  wifi_ap_count;
    netrec_ap_t wifi_aps[NETREC_MAX_APS];
    int  wifi_connecting;        /* wifi-connect in progress                  */
    char wifi_target_ssid[64];   /* AP currently being connected              */
    char wifi_error[160];        /* last connect/scan error (dialog text)     */

    /* --- rollback ----------------------------------------------------- */
    int  rollback_available;
    char rollback_name[NETREC_STR_LEN];
    char rollback_md5[33];
    char rollback_msg[160];
    int  rollback_running;
    int  rollback_done;

    /* --- flash state --------------------------------------------------- */
    netrec_flash_t flash;
    int  flash_percent;
    int  flash_dryrun;
    char flash_image[NETREC_STR_LEN];
    char flash_msg[160];
    char flash_error[160];
    uint64_t flash_written;
    uint64_t flash_total;
    double   flash_speed_bps;
    int      flash_eta_s;

    /* --- image list ----------------------------------------------------- */
    int  image_count;
    int  image_selected;
    int  scanning;
    netrec_image_t images[NETREC_MAX_IMAGES];

    /* --- misc ------------------------------------------------------------ */
    char log_tail[NETREC_LOG_SIZE];
    char action_error[160];      /* last user action failed (R22)             */
    uint32_t uptime_s;
    uint32_t tick;
} netrec_state_t;

/* Opaque backend handle. */
typedef struct netrec_backend netrec_backend_t;

netrec_backend_t *backend_create_mock(int argc, char **argv);
netrec_backend_t *backend_create_shell(int argc, char **argv);
void backend_destroy(netrec_backend_t *b);

/* Refresh st from the environment.  Called periodically by main(). */
void backend_poll(netrec_backend_t *b, netrec_state_t *st);

/* Non-blocking check: 1 = no background refresh/action job is in flight
 * (used by --dump-state and tests to wait for the initial snapshot). */
int  backend_quiescent(netrec_backend_t *b);

/* Fire a user action.  Returns 0 on success, negative on error. */
int  backend_action(netrec_backend_t *b, netrec_state_t *st,
                    netrec_action_t act, const char *arg);

/* Mock-only: force a deterministic state for screenshots. */
void backend_mock_scenario(netrec_backend_t *b, netrec_state_t *st, int scenario);

/* Helpers shared by all backends. */
void netrec_state_init(netrec_state_t *st);
const char *netrec_wifi_name(netrec_wifi_t w);
const char *netrec_flash_name(netrec_flash_t f);
const char *netrec_mode_name(const char *mode);

#endif /* NETREC_H */
