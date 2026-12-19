/**
 * netrec.h — backend/UI interface of the Nura Recovery GUI (v3).
 *
 * The GUI never touches partitions or the network directly: every operation
 * goes through netrec_backend_t.  Two implementations exist:
 *
 *   backend_mock  — deterministic host mock for screenshots / click tests.
 *   backend_shell — device backend, drives scripts/netrec-ctl.sh asynchronously
 *                   and parses its key=value output + state files.
 */
#ifndef NETREC_H
#define NETREC_H

#include <stdint.h>
#include <stddef.h>

#define NETREC_MAX_IMAGES   24
#define NETREC_MAX_BACKUPS  32
#define NETREC_MAX_APS      24
#define NETREC_LOG_SIZE     4096
#define NETREC_PATH_LEN     256
#define NETREC_STR_LEN      96

/* Wi-Fi scan / connect flow.  Security strings follow the ctl protocol:
 * OPEN | WEP | WPA | WPA2 | WPA2/WPA3 | WPA3 */
typedef struct {
    char ssid[64];
    int  dbm;
    int  pct;
    char security[16];
    int  freq;
    int  connected;
} netrec_ap_t;

typedef enum {
    NETREC_WIFI_UNKNOWN = 0,
    NETREC_WIFI_DOWN,
    NETREC_WIFI_CONNECTING,
    NETREC_WIFI_UP,
    NETREC_WIFI_FAIL
} netrec_wifi_t;

typedef enum {
    NETREC_FLASH_IDLE = 0,
    NETREC_FLASH_ARMED,
    NETREC_FLASH_RUNNING,
    NETREC_FLASH_DONE,
    NETREC_FLASH_ERROR,
    NETREC_FLASH_CANCELLED
} netrec_flash_t;

/* Shared async operation state for backup / restore. */
typedef enum {
    NETREC_OP_IDLE = 0,
    NETREC_OP_OFFER,
    NETREC_OP_RUNNING,
    NETREC_OP_VERIFYING,
    NETREC_OP_DONE,
    NETREC_OP_ERROR,
    NETREC_OP_CANCELLED
} netrec_op_state_t;

typedef enum {
    NETREC_SCREEN_HOME = 0,
    NETREC_SCREEN_CONNECT,
    NETREC_SCREEN_FLASH,
    NETREC_SCREEN_BACKUP,
    NETREC_SCREEN_SETTINGS,
    NETREC_SCREEN_COUNT
} netrec_screen_t;

typedef enum {
    NETREC_FLASH_VIEW_LIST = 0,
    NETREC_FLASH_VIEW_REVIEW,
    NETREC_FLASH_VIEW_PROGRESS,
    NETREC_FLASH_VIEW_RESULT
} netrec_flash_view_t;

typedef enum {
    NETREC_BACKUP_VIEW_MAIN = 0,
    NETREC_BACKUP_VIEW_RESTORE_REVIEW,
    NETREC_BACKUP_VIEW_STREAM_OFFER,
    NETREC_BACKUP_VIEW_PROGRESS,
    NETREC_BACKUP_VIEW_RESULT
} netrec_backup_view_t;

typedef enum {
    NETREC_ACT_REFRESH = 0,
    NETREC_ACT_RESCAN,          /* refresh image list + md5                   */
    NETREC_ACT_IMAGE_CHECK,     /* arg = image name                           */
    NETREC_ACT_IMAGE_DELETE,    /* arg = image name                           */
    NETREC_ACT_SELECT_IMAGE,    /* arg = image name                           */
    NETREC_ACT_SELECT_TARGET,   /* arg = boot|recovery|system                 */
    NETREC_ACT_FLASH_START,     /* arg = "dryrun=0|1[;danger_ack=1]"          */
    NETREC_ACT_FLASH_CANCEL,
    NETREC_ACT_FLASH_CLEAR,
    NETREC_ACT_BACKUP_REFRESH,  /* backup-list                                */
    NETREC_ACT_BACKUP_START,    /* arg = "part\tcache|stream\tname\toverwrite"*/
    NETREC_ACT_BACKUP_CANCEL,
    NETREC_ACT_BACKUP_DELETE,   /* arg = backup name                          */
    NETREC_ACT_RESTORE_CHECK,   /* arg = "name\tpart"                         */
    NETREC_ACT_RESTORE_START,   /* arg = "name\tpart\tdanger_ack"             */
    NETREC_ACT_RESTORE_CANCEL,
    NETREC_ACT_ROLLBACK_START,  /* legacy stock-recovery rollback             */
    NETREC_ACT_REBOOT_SYSTEM,
    NETREC_ACT_REBOOT_RECOVERY,
    NETREC_ACT_WIFI_SCAN,
    NETREC_ACT_WIFI_CONNECT,    /* arg = "ssid\tsecurity\tpsk"                */
    NETREC_ACT_WIFI_DISCONNECT,
    NETREC_ACT_WIFI_STATUS,
    NETREC_ACT_PREFS_SET,       /* arg = "theme=..\tlang=.."                  */
    NETREC_ACT_LOG_READ,        /* arg = netrec|ctl|gui|web|dmesg             */
    NETREC_ACT_LOG_REFRESH,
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
    char     name[NETREC_STR_LEN];
    char     partition[16];
    char     md5[33];
    uint64_t size;
    uint64_t mtime;
    int      stock;
    char     source[NETREC_PATH_LEN];
} netrec_backup_t;

typedef struct {
    /* --- environment / static config --------------------------------- */
    char mode[32];
    char device[64];
    char kernel[NETREC_STR_LEN];
    char version[32];
    char build[32];
    char git[32];
    char gui_version[32];
    char target_part[48];
    char target_dev[NETREC_STR_LEN];
    uint64_t part_boot_size;      /* real target partition capacities (bytes)   */
    uint64_t part_recovery_size;
    uint64_t part_system_size;
    char images_dir[160];
    char backup_dir[160];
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
    int  wifi_signal;
    int  ssh_up, web_up, web_port;
    int  ssh_port, ssh_port_alt;
    char ssh_ports[32];
    char ssh_code[8];

    /* --- configured network ------------------------------------------ */
    char cfg_ssid[64];
    char cfg_ip[48];
    char cfg_gateway[48];
    char cfg_netmask[48];

    /* --- UI preferences ---------------------------------------------- */
    char pref_theme[8];         /* "dark" | "light"                          */
    char pref_lang[8];          /* "zh" | "en"                               */

    /* --- operation lock ---------------------------------------------- */
    char lock[24];              /* idle|flash|backup|backup-stream|restore   */
    char lock_owner[16];        /* gui|web                                   */
    char lock_op[24];
    char lock_opid[32];
    char lock_message[160];

    /* --- space / counts / stock backup -------------------------------- */
    uint64_t free_space;
    uint64_t cache_free;
    int  images_count;
    int  backups_count;
    int  stock_backup;
    char stock_backup_name[NETREC_STR_LEN];
    char stock_backup_md5[33];
    char stock_backup_source[16];

    /* --- Wi-Fi scan list + connect flow ------------------------------- */
    int  wifi_scanning;
    int  wifi_scan_done;
    int  wifi_scan_failed;
    int  wifi_scan_count;
    uint32_t wifi_scan_seq;
    int  wifi_ap_count;
    netrec_ap_t wifi_aps[NETREC_MAX_APS];
    int  wifi_connecting;
    int  wifi_rebooting;
    char wifi_target_ssid[64];
    char wifi_error[160];
    char wifi_error_token[48];

    /* --- rollback legacy ---------------------------------------------- */
    int  rollback_available;
    char rollback_name[NETREC_STR_LEN];
    char rollback_md5[33];
    char rollback_msg[160];
    int  rollback_running;
    int  rollback_done;

    /* --- flash state --------------------------------------------------- */
    netrec_flash_t flash;
    int  flash_view;
    int  flash_percent;
    int  flash_dryrun;
    int  flash_verified;        /* -1 unknown, 0 mismatch, 1 verified        */
    char flash_image[NETREC_STR_LEN];
    char flash_image_md5[33];
    char flash_verify_md5[33];
    char flash_target[16];
    char flash_phase[64];
    char flash_msg[160];
    char flash_error[160];
    char flash_error_token[48];
    char flash_opid[32];
    char flash_owner[8];
    char flash_finished_at[32];
    uint64_t flash_written;
    uint64_t flash_total;
    double   flash_speed_bps;
    double   flash_duration_s;
    int      flash_eta_s;

    /* --- image list ---------------------------------------------------- */
    int  image_count;
    int  image_selected;
    char image_target[16];
    int  scanning;
    netrec_image_t images[NETREC_MAX_IMAGES];

    /* --- image check result ------------------------------------------- */
    int  image_check_ok;
    int  image_check_valid;
    char image_check_name[NETREC_STR_LEN];
    char image_check_md5[33];
    char image_check_target[16];
    char image_check_error[48];
    uint64_t image_check_size;

    /* --- backup list + backup operation ------------------------------- */
    int  backup_count;
    netrec_backup_t backups[NETREC_MAX_BACKUPS];
    int  backup_view;
    int  backup_view_restore;   /* 1 = progress/result shows restore op       */
    int  backup_dest_stream;    /* UI selection: 0 cache, 1 stream            */
    int  backup_state;          /* netrec_op_state_t                          */
    int  backup_percent;
    uint64_t backup_written;
    uint64_t backup_total;
    double   backup_speed_bps;
    int      backup_eta_s;
    int      backup_expires_in;
    uint32_t backup_expires_at;
    char backup_partition[16];
    char backup_name[NETREC_STR_LEN];
    char backup_dest[16];
    char backup_md5[33];
    char backup_phase[64];
    char backup_msg[160];
    char backup_error[160];
    char backup_error_token[48];
    char backup_token[96];
    char backup_url[256];
    char backup_owner[8];
    char backup_finished_at[32];

    /* --- restore operation / review ----------------------------------- */
    int  restore_state;         /* netrec_op_state_t                          */
    int  restore_check_ok;
    int  restore_percent;
    uint64_t restore_written;
    uint64_t restore_total;
    double   restore_speed_bps;
    int      restore_eta_s;
    int      restore_danger_required;
    int      restore_stock;
    char restore_name[NETREC_STR_LEN];
    char restore_partition[16];
    char restore_phase[64];
    char restore_md5[33];
    char restore_verify_md5[33];
    char restore_msg[160];
    char restore_error[160];
    char restore_error_token[48];
    char restore_finished_at[32];

    /* --- logs / diagnostics ------------------------------------------- */
    char log_current[24];
    char log_text[NETREC_LOG_SIZE * 2];
    char dmesg_summary[1024];
    char service_summary[256];

    /* --- misc ----------------------------------------------------------- */
    char action_error[160];
    char action_error_token[48];
    uint32_t uptime_s;
    uint32_t tick;
} netrec_state_t;

/* Opaque backend handle. */
typedef struct netrec_backend netrec_backend_t;

netrec_backend_t *backend_create_mock(int argc, char **argv);
netrec_backend_t *backend_create_shell(int argc, char **argv);
void backend_destroy(netrec_backend_t *b);

void backend_poll(netrec_backend_t *b, netrec_state_t *st);
int  backend_quiescent(netrec_backend_t *b);
int  backend_action(netrec_backend_t *b, netrec_state_t *st,
                    netrec_action_t act, const char *arg);

/* Mock screenshot scenario IDs (shared by main.c / ui.c / backend_mock.c). */
enum {
    SC_HOME = 0,
    SC_CONNECT,
    SC_WIFI_PASSWORD,
    SC_WIFI_SWITCH_DLG,
    SC_WIFI_DISCONNECT_DLG,
    SC_PC_TRANSFER_DLG,
    SC_FLASH_LIST,
    SC_FLASH_REVIEW,
    SC_FLASH_CONFIRM_DLG,
    SC_FLASH_DANGER_DLG,
    SC_FLASH_PROGRESS,
    SC_FLASH_RESULT_OK,
    SC_FLASH_RESULT_FAIL,
    SC_FLASH_RESULT_CANCEL,
    SC_BACKUP_MAIN,
    SC_BACKUP_STREAM_OFFER,
    SC_BACKUP_RESTORE_REVIEW,
    SC_RESTORE_CONFIRM_DLG,
    SC_RESTORE_DANGER_DLG,
    SC_BACKUP_PROGRESS,
    SC_BACKUP_RESULT_OK,
    SC_RESTORE_PROGRESS,
    SC_RESTORE_RESULT_OK,
    SC_SETTINGS,
    SC_SETTINGS_LOGS_FLASH,
    SC_REBOOT_DLG,
    SC_HOME_INFO_DLG,
    SC_FLASH_MODE_INFO_DLG,
    SC_UPLOAD_INFO_DLG,
    SC_STREAM_INFO_DLG,
    SC_PREPARE_DLG,
    SC_BACKUP_DELETE_DLG,
    SC_BACKUP_OVERWRITE_DLG,
    SC_RESTORE_RESULT_FAIL,
    SC_LOCK_BUSY,
    SC_HOME_LIGHT_EN,
    SC_DIAG_LOGS_DLG,
    SC_COUNT
};

/* Mock-only: force a deterministic state for screenshots. */
void backend_mock_scenario(netrec_backend_t *b, netrec_state_t *st, int scenario);

/* Helpers shared by all backends. */
void netrec_state_init(netrec_state_t *st);
const char *netrec_wifi_name(netrec_wifi_t w);
const char *netrec_flash_name(netrec_flash_t f);
const char *netrec_mode_name(const char *mode);
const char *netrec_err_text(const char *token, const char *fallback);

#endif /* NETREC_H */
