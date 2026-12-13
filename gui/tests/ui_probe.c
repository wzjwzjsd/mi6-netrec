/*
 * ui_probe.c — host click-wiring smoke test for the net-recovery GUI.
 *
 * Drives the real ui.c with the mock backend: finds widgets by their label
 * text (only buttons that are enabled/hit-testable count), taps their centres
 * through ui_input() and asserts the resulting screen/backend state.  This is
 * what proves the tappable areas of the 1080x1920 layout actually work —
 * including "start disabled until acknowledged" and the bottom navigation.
 *
 *   cd gui && ./build.sh probe        # builds host objects + runs this
 *
 * Exit code 0 = all checks pass.  No hardware, no display, no phone.
 */
#include "lvgl.h"
#include "netrec.h"
#include "platform.h"
#include "ui.h"
#include "ui_strings.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define W 1080
#define H 1920
#define BUF_LINES 240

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

static void pump(ui_t *ui, int n)
{
    for (int i = 0; i < n; i++) {
        lv_tick_inc(20);
        lv_timer_handler();
    }
    (void)ui;
}

static void tap(ui_t *ui, int x, int y)
{
    netrec_input_event_t ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = NETREC_IN_TOUCH_DOWN;
    ev.x = x;
    ev.y = y;
    ui_input(ui, &ev);
    pump(ui, 2);
    ev.type = NETREC_IN_TOUCH_UP;
    ui_input(ui, &ev);
    pump(ui, 3);
}

/* an object is really on screen only if no ancestor is hidden (LVGL skips
 * hidden subtrees in hit-testing, so the probe must too) */
static int really_visible(lv_obj_t *obj)
{
    while (obj) {
        if (lv_obj_has_flag(obj, LV_OBJ_FLAG_HIDDEN))
            return 0;
        obj = lv_obj_get_parent(obj);
    }
    return 1;
}

/* find the nearest clickable ancestor of a label with exactly this text */
static lv_obj_t *find_clickable(lv_obj_t *root, const char *text, int depth)
{
    uint32_t n = lv_obj_get_child_cnt(root);
    for (uint32_t i = 0; i < n; i++) {
        lv_obj_t *ch = lv_obj_get_child(root, i);
        if (lv_obj_has_flag(ch, LV_OBJ_FLAG_HIDDEN))
            continue;
        if (lv_obj_check_type(ch, &lv_label_class)) {
            const char *t = lv_label_get_text(ch);
            if (t && strcmp(t, text) == 0) {
                lv_obj_t *p = lv_obj_get_parent(ch);
                while (p) {
                    if (lv_obj_check_type(p, &lv_btn_class) &&
                        lv_obj_has_flag(p, LV_OBJ_FLAG_CLICKABLE) &&
                        !lv_obj_has_state(p, LV_STATE_DISABLED) &&
                        really_visible(p))
                        return p;
                    p = lv_obj_get_parent(p);
                }
            }
        }
        {
            lv_obj_t *found = find_clickable(ch, text, depth + 1);
            if (found)
                return found;
        }
    }
    return NULL;
}

static int label_center(const char *text, int *x, int *y)
{
    lv_obj_t *obj = find_clickable(lv_scr_act(), text, 0);
    lv_area_t a;
    if (!obj)
        return 0;
    lv_obj_get_coords(obj, &a);
    *x = (a.x1 + a.x2) / 2;
    *y = (a.y1 + a.y2) / 2;
    return 1;
}

/* tap the label; returns 0 if the label was not found */
static int tap_text(ui_t *ui, const char *text)
{
    int x, y;
    if (!label_center(text, &x, &y)) {
        printf("FAIL  label %s not found\n", text);
        failures++;
        return 0;
    }
    printf("      tap \"%s\" at (%d,%d)\n", text, x, y);
    tap(ui, x, y);
    return 1;
}

int main(void)
{
    char *argv[] = { (char *)"probe", NULL };
    netrec_backend_t *be = backend_create_mock(1, argv);
    netrec_state_t st;
    const netrec_platform_t *plat = platform_get("dummy");
    int quit = 0;

    if (!be || !plat) {
        printf("FAIL  backend/platform\n");
        return 1;
    }
    netrec_state_init(&st);
    backend_poll(be, &st);

    if (plat->init((netrec_platform_t *)plat, W, H, "") != 0) {
        printf("FAIL  platform init\n");
        return 1;
    }
    lv_init();
    lv_color_t *buf1 = malloc(W * BUF_LINES * sizeof(lv_color_t));
    lv_color_t *buf2 = malloc(W * BUF_LINES * sizeof(lv_color_t));
    static lv_disp_draw_buf_t draw_buf;
    lv_disp_draw_buf_init(&draw_buf, buf1, buf2, W * BUF_LINES);
    static lv_disp_drv_t disp_drv;
    lv_disp_drv_init(&disp_drv);
    disp_drv.draw_buf = &draw_buf;
    disp_drv.flush_cb = plat->display_flush;
    disp_drv.hor_res = W;
    disp_drv.ver_res = H;
    disp_drv.user_data = (void *)plat;
    lv_disp_drv_register(&disp_drv);

    ui_t *ui = ui_create(be, &st, plat, &quit);
    if (!ui) {
        printf("FAIL  ui_create\n");
        return 1;
    }
    static lv_indev_drv_t indev_drv;
    lv_indev_drv_init(&indev_drv);
    indev_drv.type = LV_INDEV_TYPE_POINTER;
    indev_drv.read_cb = ui_indev_read;
    indev_drv.user_data = ui;
    lv_indev_drv_register(&indev_drv);
    pump(ui, 4);

    CHECK(ui_get_screen(ui) == NETREC_SCREEN_STATUS, "initial page is diagnostics");
    CHECK(st.wifi == NETREC_WIFI_UP, "mock wifi up");

    /* --- diagnostics: reconnect action ---------------------------------- */
    tap_text(ui, "重连 Wi-Fi");
    backend_poll(be, &st);
    CHECK(st.wifi == NETREC_WIFI_CONNECTING, "wifi reconnect armed connecting");
    pump(ui, 4);

    /* --- navigate to images -------------------------------------------- */
    tap_text(ui, "镜像");
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_IMAGES, "bottom nav -> images");

    /* --- select the second image --------------------------------------- */
    tap_text(ui, "recovery-orig-stock.img");
    CHECK(st.image_selected == 1, "tap image row selects it (selected=%d)",
          st.image_selected);

    /* --- go to flash confirmation -------------------------------------- */
    tap_text(ui, "下一步：刷写");
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_FLASH, "next -> flash page");
    CHECK(st.flash == NETREC_FLASH_ARMED, "flash armed");
    CHECK(strcmp(st.flash_image, "recovery-orig-stock.img") == 0,
          "armed image is the selected one");

    /* the start button must be disabled (= not hit-testable) before the ack */
    CHECK(find_clickable(lv_scr_act(), S_BTN_START, 0) == NULL,
          "start button disabled until acknowledged");
    CHECK(st.flash == NETREC_FLASH_ARMED, "flash still armed");

    /* acknowledge then start */
    tap_text(ui, "我已核对镜像与目标分区");
    tap_text(ui, "开始刷写");
    CHECK(st.flash == NETREC_FLASH_RUNNING, "flash running after ack+start");
    CHECK(st.flash_dryrun == 1, "still dry-run");

    /* --- let the mock flash finish ------------------------------------- */
    for (int i = 0; i < 40 && st.flash == NETREC_FLASH_RUNNING; i++) {
        usleep(120 * 1000);
        backend_poll(be, &st);
        ui_refresh(ui);
        pump(ui, 2);
    }
    CHECK(st.flash == NETREC_FLASH_DONE, "mock flash reached DONE");
    pump(ui, 4);
    CHECK(find_clickable(lv_scr_act(), S_BTN_REBOOT, 0) != NULL,
          "done page shows reboot button");

    /* dismiss back to the list */
    tap_text(ui, "返回");
    backend_poll(be, &st);
    pump(ui, 2);

    /* --- restore page actions ------------------------------------------ */
    tap_text(ui, "恢复");
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_RESTORE, "bottom nav -> restore");
    tap_text(ui, "回滚到 stock recovery");
    backend_poll(be, &st);
    CHECK(st.rollback_running || st.rollback_done,
          "rollback action reached the backend");

    /* --- settings + back to diagnostics -------------------------------- */
    tap_text(ui, "设置");
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_SETTINGS, "bottom nav -> settings");
    tap_text(ui, "诊断");
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_STATUS, "bottom nav -> diagnostics");

    /* --- Wi-Fi page (R18) ----------------------------------------------- */
    tap_text(ui, "诊断");
    tap_text(ui, "MyRouter-2.4G");   /* tappable network card */
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_WIFI, "network card opens Wi-Fi page");
    CHECK(find_clickable(lv_scr_act(), S_WIFI_SCAN, 0) != NULL,
          "Wi-Fi page has a scan button");

    /* scan: mock takes ~1.2 s */
    tap_text(ui, S_WIFI_SCAN);
    CHECK(st.wifi_scanning == 1, "scan action reached the backend");
    for (int i = 0; i < 30 && st.wifi_scanning; i++) {
        usleep(120 * 1000);
        backend_poll(be, &st);
        ui_refresh(ui);
        pump(ui, 2);
    }
    CHECK(st.wifi_scan_done == 1 && st.wifi_ap_count >= 5,
          "scan fills the AP list (%d APs)", st.wifi_ap_count);
    CHECK(find_clickable(lv_scr_act(), "Xiaomi_5G", 0) != NULL,
          "scanned APs are listed");

    /* WPA AP -> password dialog; ESC closes it */
    tap_text(ui, "Xiaomi_5G");
    CHECK(find_clickable(lv_scr_act(), S_WIFI_CONNECT_BTN, 0) != NULL,
          "WPA AP opens the password dialog");
    {
        netrec_input_event_t kev;
        memset(&kev, 0, sizeof(kev));
        kev.type = NETREC_IN_KEY;
        kev.key = NETREC_KEY_BACK;
        ui_input(ui, &kev);
        pump(ui, 3);
    }
    CHECK(find_clickable(lv_scr_act(), S_WIFI_CONNECT_BTN, 0) == NULL,
          "ESC closes the password dialog");

    /* disconnect, then an OPEN AP -> confirm dialog */
    tap_text(ui, S_BTN_DISCONNECT);
    backend_poll(be, &st);
    pump(ui, 3);
    CHECK(st.wifi == NETREC_WIFI_DOWN, "disconnect action works");
    tap_text(ui, "MyRouter-2.4G");
    CHECK(find_clickable(lv_scr_act(), S_WIFI_CONNECT_BTN, 0) != NULL,
          "OPEN AP opens the confirm dialog");
    tap_text(ui, S_CANCEL);
    pump(ui, 3);
    CHECK(find_clickable(lv_scr_act(), S_WIFI_CONNECT_BTN, 0) == NULL,
          "cancel closes the confirm dialog");

    /* back to diagnostics via the page back button */
    tap_text(ui, S_BTN_BACK);
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_STATUS, "back -> diagnostics");

    /* --- keyboard fallback ---------------------------------------------- */
    {
        netrec_input_event_t ev;
        memset(&ev, 0, sizeof(ev));
        ev.type = NETREC_IN_KEY;
        ev.key = NETREC_KEY_SCREEN_3;
        ui_input(ui, &ev);
        CHECK(ui_get_screen(ui) == NETREC_SCREEN_FLASH, "key 3 jumps to flash");
    }

    printf("\n%s (%d failures)\n", failures ? "PROBE FAILED" : "PROBE OK",
           failures);
    plat->shutdown();
    backend_destroy(be);
    return failures ? 1 : 0;
}
