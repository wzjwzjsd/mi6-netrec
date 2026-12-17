/*
 * main.c — Mi 6 net-recovery GUI entry point.
 *
 * Modes:
 *   normal        interactive GUI (SDL on the host, fbdev/evdev on device)
 *   --shot DIR    deterministic screenshot run with the mock backend
 *   --dump-state  print the state as read from the backend and exit
 *                 (useful to smoke-test netrec-ctl.sh on the host)
 *
 * The binary never writes partitions itself: destructive actions are
 * delegated to netrec-ctl.sh (shell backend) or simulated (mock backend).
 */
#include "backend_util.h"
#include "netrec.h"
#include "platform.h"
#include "ui.h"
#include "ui_strings.h"

#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define SCREEN_W 1080
#define SCREEN_H 1920
#define BUF_LINES 240

static volatile int g_quit = 0;

static void on_signal(int sig)
{
    (void)sig;
    g_quit = 1;
}

static void usage(const char *argv0)
{
    printf("Mi 6 net-recovery GUI %s\n", S_APP_VERSION);
    printf("usage: %s [options]\n", argv0);
    printf("  --backend mock|shell   backend (default: %s)\n",
#ifdef NETREC_TARGET_DEVICE
           "shell"
#else
           "mock"
#endif
    );
    printf("  --platform auto|sdl|dummy|fbdev   display/input backend\n");
    printf("  --ctl PATH             netrec-ctl.sh (shell backend)\n");
    printf("  --images-dir DIR       override image directory\n");
    printf("  --scale N              SDL window scale (default 2)\n");
    printf("  --fb PATH --touch PATH --touch-rotate N --invert-x --invert-y\n");
    printf("  --shot DIR             render all screens to DIR/*.bmp and exit\n");
    printf("  --scenario N           with --shot: render only scenario N\n");
    printf("  --screen N             with --scenario: force page N\n");
    printf("  --dump-state           poll backend once, print state, exit\n");
    printf("  --list-scenarios       print the screenshot scenario table\n");
    printf("  --help\n");
}

/* screenshot scenario table: {scenario, page, file name} */
typedef struct {
    int scenario;
    int screen;
    const char *name;
} shot_spec_t;

static const shot_spec_t g_shots[] = {
    { 0, NETREC_SCREEN_STATUS,   "01-diagnostics" },
    { 1, NETREC_SCREEN_IMAGES,   "02-images" },
    { 2, NETREC_SCREEN_FLASH,    "03-flash-progress" },
    { 3, NETREC_SCREEN_RESTORE,  "04-restore" },
    { 4, NETREC_SCREEN_SETTINGS, "05-settings" },
    { 5, NETREC_SCREEN_FLASH,    "06-flash-confirm" },
    { 6, NETREC_SCREEN_FLASH,    "07-flash-done" },
    { 7, NETREC_SCREEN_FLASH,    "08-flash-error" },
    { 8, NETREC_SCREEN_WIFI,     "09-wifi-scanning" },
    { 9, NETREC_SCREEN_WIFI,     "10-wifi-list" },
    { 10, NETREC_SCREEN_WIFI,    "11-wifi-password" },
    { 11, NETREC_SCREEN_WIFI,    "12-wifi-connecting" },
    { 12, NETREC_SCREEN_WIFI,    "13-wifi-connected" },
    { 13, NETREC_SCREEN_WIFI,    "14-wifi-error" },
};
#define SHOT_COUNT ((int)(sizeof(g_shots) / sizeof(g_shots[0])))

static void print_state(const netrec_state_t *st)
{
    char size_str[32];
    printf("mode=%s device=%s kernel=%s\n", st->mode, st->device, st->kernel);
    printf("backend=%s target=%s (%s) images_dir=%s\n", st->backend_name,
           st->target_part, st->target_dev, st->images_dir);
    printf("wifi=%s ssid=%s ip=%s gw=%s iface=%s signal=%d\n",
           netrec_wifi_name(st->wifi), st->ssid, st->ip, st->gateway,
           st->iface, st->wifi_signal);
    printf("ssh_up=%d (%d) adb_up=%d (%d) rollback_available=%d name=%s md5=%s\n",
           st->ssh_up, st->ssh_port, st->adb_up, st->adb_port,
           st->rollback_available, st->rollback_name, st->rollback_md5);
    printf("flash=%s pct=%d image=%s written=%llu total=%llu speed=%.0f dryrun=%d\n",
           netrec_flash_name(st->flash), st->flash_percent, st->flash_image,
           (unsigned long long)st->flash_written,
           (unsigned long long)st->flash_total, st->flash_speed_bps,
           st->flash_dryrun);
    printf("wifi_scan: scanning=%d done=%d failed=%d aps=%d count=%d "
           "connecting=%d target=%s error=%s\n",
           st->wifi_scanning, st->wifi_scan_done, st->wifi_scan_failed,
           st->wifi_ap_count, st->wifi_scan_count, st->wifi_connecting,
           st->wifi_target_ssid, st->wifi_error);
    for (int i = 0; i < st->wifi_ap_count; i++)
        printf("  ap[%d] %s dbm=%d pct=%d sec=%s freq=%d conn=%d\n", i,
               st->wifi_aps[i].ssid, st->wifi_aps[i].dbm,
               st->wifi_aps[i].pct, st->wifi_aps[i].security,
               st->wifi_aps[i].freq, st->wifi_aps[i].connected);
    printf("images=%d selected=%d\n", st->image_count, st->image_selected);
    for (int i = 0; i < st->image_count; i++) {
        netrec_fmt_size(st->images[i].size, size_str, sizeof(size_str));
        printf("  [%d] %s  %s  md5=%s  %s\n", i, st->images[i].name, size_str,
               st->images[i].md5_known ? st->images[i].md5 : "(none)",
               st->images[i].path);
    }
    printf("log_tail:\n%s\n", st->log_tail);
}

int main(int argc, char **argv)
{
    const char *backend_name = NULL;
    const char *platform_name = "auto";
    const char *shot_dir = NULL;
    const char *fb_arg = NULL;
    const char *touch_arg = NULL;
    const char *touch_rotate = NULL;
    int invert_x = 0, invert_y = 0;
    int scale = 2;
    int only_scenario = -1;
    int force_screen = -1;
    int dump_state = 0;
    int list_scenarios = 0;
    char platform_arg[512];

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--backend") == 0 && i + 1 < argc)
            backend_name = argv[++i];
        else if (strcmp(argv[i], "--platform") == 0 && i + 1 < argc)
            platform_name = argv[++i];
        else if (strcmp(argv[i], "--shot") == 0 && i + 1 < argc)
            shot_dir = argv[++i];
        else if (strcmp(argv[i], "--scenario") == 0 && i + 1 < argc)
            only_scenario = atoi(argv[++i]);
        else if (strcmp(argv[i], "--screen") == 0 && i + 1 < argc)
            force_screen = atoi(argv[++i]);
        else if (strcmp(argv[i], "--scale") == 0 && i + 1 < argc)
            scale = atoi(argv[++i]);
        else if (strcmp(argv[i], "--fb") == 0 && i + 1 < argc)
            fb_arg = argv[++i];
        else if (strcmp(argv[i], "--touch") == 0 && i + 1 < argc)
            touch_arg = argv[++i];
        else if (strcmp(argv[i], "--touch-rotate") == 0 && i + 1 < argc)
            touch_rotate = argv[++i];
        else if (strcmp(argv[i], "--invert-x") == 0)
            invert_x = 1;
        else if (strcmp(argv[i], "--invert-y") == 0)
            invert_y = 1;
        else if (strcmp(argv[i], "--dump-state") == 0)
            dump_state = 1;
        else if (strcmp(argv[i], "--list-scenarios") == 0)
            list_scenarios = 1;
        else if (strcmp(argv[i], "--version") == 0) {
            printf("%s\n", S_APP_VERSION);
            return 0;
        } else if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-h") == 0) {
            usage(argv[0]);
            return 0;
        }
    }

    if (list_scenarios) {
        for (int i = 0; i < SHOT_COUNT; i++)
            printf("scenario %d -> page %d -> %s.bmp\n", g_shots[i].scenario,
                   g_shots[i].screen, g_shots[i].name);
        return 0;
    }

    if (!backend_name) {
#ifdef NETREC_TARGET_DEVICE
        backend_name = "shell";
#else
        backend_name = "mock";
#endif
    }
    if (shot_dir && strcmp(backend_name, "mock") != 0) {
        fprintf(stderr, "--shot requires --backend mock (deterministic states)\n");
        return 2;
    }
    if (shot_dir)
        platform_name = "dummy";

    /* --- backend ------------------------------------------------------- */
    netrec_backend_t *be = NULL;
    if (strcmp(backend_name, "mock") == 0)
        be = backend_create_mock(argc, argv);
    else if (strcmp(backend_name, "shell") == 0)
        be = backend_create_shell(argc, argv);
    if (!be) {
        fprintf(stderr, "unknown backend '%s'\n", backend_name);
        return 2;
    }

    netrec_state_t st;
    netrec_state_init(&st);
    backend_poll(be, &st);

    if (dump_state) {
        /* R22 P1-13: backend_shell fetches the initial status+images snapshot
         * asynchronously, so wait (bounded) for it before printing. */
        uint32_t deadline = netrec_now_ms() + 12000;
        while (!backend_quiescent(be) &&
               (int32_t)(deadline - netrec_now_ms()) > 0) {
            usleep(20 * 1000);
            backend_poll(be, &st);
        }
        print_state(&st);
        backend_destroy(be);
        return 0;
    }

    /* --- platform ------------------------------------------------------ */
    const netrec_platform_t *plat = platform_get(platform_name);
    if (!plat) {
        fprintf(stderr, "platform '%s' not available in this build\n", platform_name);
        backend_destroy(be);
        return 2;
    }
    snprintf(platform_arg, sizeof(platform_arg),
             "scale=%d,fb=%s,touch=%s,touch_rotate=%s,invert_x=%d,invert_y=%d",
             scale, fb_arg ? fb_arg : "", touch_arg ? touch_arg : "",
             touch_rotate ? touch_rotate : "", invert_x, invert_y);
    if (plat->init((netrec_platform_t *)plat, SCREEN_W, SCREEN_H,
                   platform_arg) != 0) {
        fprintf(stderr, "platform init failed\n");
        backend_destroy(be);
        return 1;
    }

    /* --- LVGL ---------------------------------------------------------- */
    lv_init();
    lv_color_t *buf1 = (lv_color_t *)malloc(SCREEN_W * BUF_LINES * sizeof(lv_color_t));
    lv_color_t *buf2 = (lv_color_t *)malloc(SCREEN_W * BUF_LINES * sizeof(lv_color_t));
    if (!buf1 || !buf2) {
        fprintf(stderr, "out of memory for draw buffers\n");
        return 1;
    }
    static lv_disp_draw_buf_t draw_buf;
    lv_disp_draw_buf_init(&draw_buf, buf1, buf2, SCREEN_W * BUF_LINES);

    static lv_disp_drv_t disp_drv;
    lv_disp_drv_init(&disp_drv);
    disp_drv.draw_buf = &draw_buf;
    disp_drv.flush_cb = plat->display_flush;
    disp_drv.hor_res = plat->width;
    disp_drv.ver_res = plat->height;
    disp_drv.user_data = (void *)plat;
    lv_disp_t *disp = lv_disp_drv_register(&disp_drv);
    if (!disp) {
        fprintf(stderr, "lv_disp_drv_register failed\n");
        return 1;
    }

    /* --- UI ------------------------------------------------------------ */
    ui_t *ui = ui_create(be, &st, plat, (int *)&g_quit);
    if (!ui) {
        fprintf(stderr, "ui_create failed\n");
        return 1;
    }

    static lv_indev_drv_t indev_drv;
    lv_indev_drv_init(&indev_drv);
    indev_drv.type = LV_INDEV_TYPE_POINTER;
    indev_drv.read_cb = ui_indev_read;
    indev_drv.user_data = ui;
    lv_indev_drv_register(&indev_drv);

    if (shot_dir) {
        mkdir(shot_dir, 0755);
        char path[512];
        for (int i = 0; i < SHOT_COUNT; i++) {
            if (only_scenario >= 0 && g_shots[i].scenario != only_scenario)
                continue;
            backend_mock_scenario(be, &st, g_shots[i].scenario);
            int scr = force_screen >= 0 ? force_screen : g_shots[i].screen;
            ui_set_screen(ui, scr);
            ui_refresh(ui);
            if (g_shots[i].scenario == 10)
                ui_wifi_demo_password(ui, "Xiaomi_5G");
            lv_obj_invalidate(lv_scr_act());
            ui_render_frames(ui, 4);
            snprintf(path, sizeof(path), "%s/%s.bmp", shot_dir, g_shots[i].name);
            if (plat->save_frame(path) != 0) {
                fprintf(stderr, "save_frame failed: %s\n", path);
                return 1;
            }
            printf("saved %s (scenario %d, page %d)\n", path,
                   g_shots[i].scenario, scr);
        }
        plat->shutdown();
        backend_destroy(be);
        free(buf1);
        free(buf2);
        return 0;
    }

    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);

    printf("GUI running: backend=%s platform=%s %dx%d\n", backend_name,
           plat->name, plat->width, plat->height);
    fflush(stdout);

    netrec_state_t prev;
    memcpy(&prev, &st, sizeof(prev));
    uint32_t last_tick = plat->now_ms();
    int refresh_pending = 1;

    while (!g_quit) {
        uint32_t now = plat->now_ms();
        uint32_t delta = now - last_tick;
        last_tick = now;
        if (delta > 0)
            lv_tick_inc(delta);

        backend_poll(be, &st);
        if (refresh_pending || memcmp(&prev, &st, sizeof(prev)) != 0) {
            memcpy(&prev, &st, sizeof(prev));
            ui_refresh(ui);
            refresh_pending = 0;
        }

        netrec_input_event_t evs[16];
        int n = plat->poll_input(evs, 16);
        for (int i = 0; i < n; i++)
            ui_input(ui, &evs[i]);

        lv_timer_handler();
        plat->present();
        plat->msleep(5);
    }

    printf("GUI exit\n");
    plat->shutdown();
    backend_destroy(be);
    free(buf1);
    free(buf2);
    lv_deinit();
    return 0;
}
