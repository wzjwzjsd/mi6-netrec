/*
 * ui_probe.c — host click-wiring smoke test for the Nura Recovery GUI v3.
 *
 * Drives the real ui.c with the mock backend: finds widgets by their label
 * text (only enabled/hit-testable controls count), taps their centres through
 * ui_input() and asserts the resulting screen / backend state.  Covers the
 * v3 information architecture (home + 4 task pages), dialogs, the Wi-Fi
 * QWERTY keyboard, flash review / confirmation / system danger hold-to-
 * confirm / progress / result, backup / stream offer / restore flows,
 * lock-busy disabling, settings (theme, language, logs & diagnostics) and
 * keyboard fallbacks.
 *
 *   cd gui && ./build.sh probe        # builds host objects + runs this
 *
 * Exit code 0 = all checks pass.  No hardware, no display, no phone.
 */
#include "lvgl.h"
#include "netrec.h"
#include "platform.h"
#include "backend_util.h"
#include "ui.h"
#include "ui_icons.h"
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

static void hold_tap(ui_t *ui, int x, int y, int ms)
{
    netrec_input_event_t ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = NETREC_IN_TOUCH_DOWN;
    ev.x = x;
    ev.y = y;
    ui_input(ui, &ev);
    pump(ui, 3);
    int steps = ms / 20;
    for (int i = 0; i < steps; i++) {
        lv_tick_inc(20);
        lv_timer_handler();
    }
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

static int is_clickable_obj(lv_obj_t *o)
{
    if (!o)
        return 0;
    if (!lv_obj_has_flag(o, LV_OBJ_FLAG_CLICKABLE))
        return 0;
    if (lv_obj_has_state(o, LV_STATE_DISABLED))
        return 0;
    if (!really_visible(o))
        return 0;
    return 1;
}


static int is_icon_label(lv_obj_t *lbl)
{
    const lv_font_t *f = lv_obj_get_style_text_font(lbl, LV_PART_MAIN);
    return f == &ui_font_icon_32 || f == &ui_font_icon_48 ||
           f == &ui_font_icon_96;
}


static int is_interactive_obj(lv_obj_t *o)
{
    if (lv_obj_check_type(o, &lv_btn_class))
        return 1;
    if (o->spec_attr && o->spec_attr->event_dsc_cnt > 0)
        return 1;
    return 0;
}

static lv_obj_t *nearest_clickable(lv_obj_t *label)
{
    lv_obj_t *p = lv_obj_get_parent(label);
    while (p) {
        if (is_interactive_obj(p))
            return is_clickable_obj(p) ? p : NULL;
        p = lv_obj_get_parent(p);
    }
    return NULL;
}

/* find the nearest clickable ancestor of a label with exactly this text */
static lv_obj_t *find_clickable_ex(lv_obj_t *root, const char *text, int depth,
                                   int icon_only)
{
    uint32_t n = lv_obj_get_child_cnt(root);
    for (uint32_t i = 0; i < n; i++) {
        lv_obj_t *ch = lv_obj_get_child(root, i);
        if (lv_obj_has_flag(ch, LV_OBJ_FLAG_HIDDEN))
            continue;
        if (lv_obj_check_type(ch, &lv_label_class)) {
            const char *t = lv_label_get_text(ch);
            if (t && strcmp(t, text) == 0 &&
                is_icon_label(ch) == (icon_only ? 1 : 0)) {
                lv_obj_t *p = nearest_clickable(ch);
                if (p)
                    return p;
            }
        }
        {
            lv_obj_t *found = find_clickable_ex(ch, text, depth + 1, icon_only);
            if (found)
                return found;
        }
    }
    return NULL;
}

static lv_obj_t *find_clickable(lv_obj_t *root, const char *text, int depth)
{
    return find_clickable_ex(root, text, depth, 0);
}

static lv_obj_t *find_icon_clickable(lv_obj_t *root, const char *text)
{
    return find_clickable_ex(root, text, 0, 1);
}

static lv_obj_t *find_clickable_nth_rec(lv_obj_t *root, const char *text,
                                        int want, int *seen)
{
    uint32_t n = lv_obj_get_child_cnt(root);
    for (uint32_t i = 0; i < n; i++) {
        lv_obj_t *ch = lv_obj_get_child(root, i);
        if (lv_obj_has_flag(ch, LV_OBJ_FLAG_HIDDEN))
            continue;
        if (lv_obj_check_type(ch, &lv_label_class)) {
            const char *t = lv_label_get_text(ch);
            if (t && strcmp(t, text) == 0 && !is_icon_label(ch)) {
                lv_obj_t *p = nearest_clickable(ch);
                if (p) {
                    if (*seen == want)
                        return p;
                    (*seen)++;
                }
            }
        }
        lv_obj_t *found =
            find_clickable_nth_rec(ch, text, want, seen);
        if (found)
            return found;
    }
    return NULL;
}

static lv_obj_t *find_clickable_nth(const char *text, int want)
{
    int seen = 0;
    return find_clickable_nth_rec(lv_scr_act(), text, want, &seen);
}

static lv_obj_t *find_clickable_last_rec(lv_obj_t *root, const char *text,
                                         lv_obj_t **last)
{
    uint32_t n = lv_obj_get_child_cnt(root);
    for (uint32_t i = 0; i < n; i++) {
        lv_obj_t *ch = lv_obj_get_child(root, i);
        if (lv_obj_has_flag(ch, LV_OBJ_FLAG_HIDDEN))
            continue;
        if (lv_obj_check_type(ch, &lv_label_class)) {
            const char *t = lv_label_get_text(ch);
            if (t && strcmp(t, text) == 0 && !is_icon_label(ch)) {
                lv_obj_t *p = nearest_clickable(ch);
                if (p)
                    *last = p;
            }
        }
        find_clickable_last_rec(ch, text, last);
    }
    return *last;
}

static lv_obj_t *find_clickable_last(const char *text)
{
    lv_obj_t *last = NULL;
    find_clickable_last_rec(lv_scr_act(), text, &last);
    return last;
}

static int label_exists_rec(lv_obj_t *root, const char *text)
{
    uint32_t n = lv_obj_get_child_cnt(root);
    for (uint32_t i = 0; i < n; i++) {
        lv_obj_t *ch = lv_obj_get_child(root, i);
        if (lv_obj_has_flag(ch, LV_OBJ_FLAG_HIDDEN))
            continue;
        if (lv_obj_check_type(ch, &lv_label_class)) {
            const char *t = lv_label_get_text(ch);
            if (t && strcmp(t, text) == 0 && !is_icon_label(ch))
                return 1;
        }
        if (label_exists_rec(ch, text))
            return 1;
    }
    return 0;
}

static int label_exists(const char *text)
{
    return label_exists_rec(lv_scr_act(), text);
}

static int tap_obj(ui_t *ui, lv_obj_t *obj)
{
    lv_area_t a;
    if (!obj)
        return 0;
    lv_obj_get_coords(obj, &a);
    tap(ui, (a.x1 + a.x2) / 2, (a.y1 + a.y2) / 2);
    return 1;
}

static int tap_text(ui_t *ui, const char *text)
{
    lv_obj_t *obj = find_clickable(lv_scr_act(), text, 0);
    if (!obj) {
        printf("FAIL  label \"%s\" not found/clickable\n", text);
        failures++;
        return 0;
    }
    printf("      tap \"%s\"\n", text);
    return tap_obj(ui, obj);
}

static int tap_icon(ui_t *ui, const char *icon)
{
    lv_obj_t *obj = find_icon_clickable(lv_scr_act(), icon);
    if (!obj) {
        printf("FAIL  icon \"%s\" not found/clickable\n", icon);
        failures++;
        return 0;
    }
    printf("      tap icon \"%s\"\n", icon);
    return tap_obj(ui, obj);
}

static int tap_text_nth(ui_t *ui, const char *text, int n)
{
    lv_obj_t *obj = find_clickable_nth(text, n);
    if (!obj) {
        printf("FAIL  label \"%s\"[%d] not found/clickable\n", text, n);
        failures++;
        return 0;
    }
    printf("      tap \"%s\"[%d]\n", text, n);
    return tap_obj(ui, obj);
}

static int tap_text_last(ui_t *ui, const char *text)
{
    lv_obj_t *obj = find_clickable_last(text);
    if (!obj) {
        printf("FAIL  label \"%s\" (last) not found/clickable\n", text);
        failures++;
        return 0;
    }
    printf("      tap \"%s\" (dialog/last)\n", text);
    return tap_obj(ui, obj);
}

static int hold_text(ui_t *ui, const char *text, int ms)
{
    lv_obj_t *obj = find_clickable(lv_scr_act(), text, 0);
    lv_area_t a;
    if (!obj) {
        printf("FAIL  hold label \"%s\" not found/clickable\n", text);
        failures++;
        return 0;
    }
    lv_obj_get_coords(obj, &a);
    printf("      hold \"%s\" %d ms\n", text, ms);
    hold_tap(ui, (a.x1 + a.x2) / 2, (a.y1 + a.y2) / 2, ms);
    return 1;
}

static void send_key(ui_t *ui, int key)
{
    netrec_input_event_t ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = NETREC_IN_KEY;
    ev.key = key;
    ui_input(ui, &ev);
    pump(ui, 3);
}

static void ui_sync(ui_t *ui, netrec_backend_t *be, netrec_state_t *st)
{
    backend_poll(be, st);
    ui_refresh(ui);
    pump(ui, 2);
}

static int wait_until(ui_t *ui, netrec_backend_t *be, netrec_state_t *st,
                      int (*pred)(const netrec_state_t *), int ms)
{
    uint32_t deadline = netrec_now_ms() + (uint32_t)ms;
    while ((int32_t)(deadline - netrec_now_ms()) > 0) {
        ui_sync(ui, be, st);
        if (pred(st))
            return 1;
        usleep(40 * 1000);
    }
    ui_sync(ui, be, st);
    return pred(st);
}

static int pred_wifi_up(const netrec_state_t *st)
{
    return st->wifi == NETREC_WIFI_UP && st->ip[0] != '\0' &&
           !st->wifi_rebooting;
}

static int pred_rebooting(const netrec_state_t *st)
{
    return st->wifi_rebooting && st->wifi == NETREC_WIFI_DOWN;
}

static int pred_scan_done(const netrec_state_t *st)
{
    return st->wifi_scan_done && !st->wifi_scanning;
}

static int pred_flash_done(const netrec_state_t *st)
{
    return st->flash == NETREC_FLASH_DONE;
}

static int pred_flash_cancelled(const netrec_state_t *st)
{
    return st->flash == NETREC_FLASH_CANCELLED;
}

static int pred_flash_error(const netrec_state_t *st)
{
    return st->flash == NETREC_FLASH_ERROR;
}

static int pred_backup_done(const netrec_state_t *st)
{
    return st->backup_state == NETREC_OP_DONE;
}

static int pred_restore_done(const netrec_state_t *st)
{
    return st->restore_state == NETREC_OP_DONE;
}

/* ---- touch target audit: every interactive object >= 88x88 px ---------- */
static void audit_label_of(lv_obj_t *o, char *buf, size_t n)
{
    uint32_t cnt = lv_obj_get_child_cnt(o);
    for (uint32_t i = 0; i < cnt; i++) {
        lv_obj_t *ch = lv_obj_get_child(o, i);
        if (lv_obj_check_type(ch, &lv_label_class)) {
            const char *t = lv_label_get_text(ch);
            if (t && t[0]) {
                if (buf[0]) {
                    size_t l = strlen(buf);
                    if (l + 3 < n) {
                        buf[l++] = '/';
                        buf[l] = '\0';
                    }
                }
                size_t l = strlen(buf);
                snprintf(buf + l, n - l, "%s", t);
            }
        }
        if (!buf[0])
            audit_label_of(ch, buf, n);
    }
}

static void audit_tree(lv_obj_t *root, int scen, int *total, int *bad)
{
    uint32_t cnt = lv_obj_get_child_cnt(root);
    for (uint32_t i = 0; i < cnt; i++) {
        lv_obj_t *o = lv_obj_get_child(root, i);
        if (is_interactive_obj(o) && really_visible(o)) {
            int w = lv_obj_get_width(o), h = lv_obj_get_height(o);
            if (w > 0 && h > 0) {
                (*total)++;
                if (w < 88 || h < 88) {
                    char txt[96] = "";
                    audit_label_of(o, txt, sizeof(txt));
                    printf("TOUCH  scenario %d: '%s' %dx%d @ (%d,%d)\n",
                           scen, txt[0] ? txt : "?", w, h,
                           (int)lv_obj_get_x(o), (int)lv_obj_get_y(o));
                    (*bad)++;
                }
            }
        }
        audit_tree(o, scen, total, bad);
    }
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
    ui_refresh(ui);
    pump(ui, 2);

    /* ================================================================ */
    printf("\n== home =========================================================\n");
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_HOME, "initial page is home");
    CHECK(st.wifi == NETREC_WIFI_UP, "mock wifi up");
    CHECK(find_clickable(lv_scr_act(), "连接与传输", 0) != NULL,
          "home shows connect tile");
    CHECK(find_clickable(lv_scr_act(), "镜像与刷写", 0) != NULL,
          "home shows flash tile");
    CHECK(find_clickable(lv_scr_act(), "备份与恢复", 0) != NULL,
          "home shows backup tile");
    CHECK(find_clickable(lv_scr_act(), "系统与设置", 0) != NULL,
          "home shows settings tile");
    CHECK(label_exists("ssh root@192.168.2.240"),
          "home shows ssh root@<ip>");
    CHECK(label_exists("http://192.168.2.240:8080"),
          "home shows web url");
    CHECK(label_exists("端口 22 / 2222"), "home shows ssh ports 22 / 2222");

    /* topbar theme toggle (dark -> light -> dark) */
    tap_icon(ui, ICON_LIGHT_MODE);
    ui_sync(ui, be, &st);
    CHECK(strcmp(st.pref_theme, "light") == 0 &&
          find_icon_clickable(lv_scr_act(), ICON_DARK_MODE) != NULL,
          "topbar theme button switches to light (theme=%s)", st.pref_theme);
    tap_icon(ui, ICON_DARK_MODE);
    ui_sync(ui, be, &st);
    CHECK(strcmp(st.pref_theme, "dark") == 0 &&
          find_icon_clickable(lv_scr_act(), ICON_LIGHT_MODE) != NULL,
          "topbar theme button switches back to dark (theme=%s)",
          st.pref_theme);

    /* home info dialog + ENTER primary action closes it */
    tap_icon(ui, ICON_INFO);
    CHECK(find_clickable(lv_scr_act(), "知道了", 0) != NULL,
          "home info dialog opens");
    send_key(ui, NETREC_KEY_ENTER);
    CHECK(find_clickable(lv_scr_act(), "知道了", 0) == NULL,
          "ENTER closes info dialog");

    /* home reboot confirmation */
    tap_text(ui, "重启回 Android");
    CHECK(find_clickable(lv_scr_act(), "确认重启 Android", 0) != NULL,
          "reboot confirmation dialog opens");
    tap_text_last(ui, "取消");
    CHECK(find_clickable(lv_scr_act(), "确认重启 Android", 0) == NULL,
          "reboot cancel closes dialog");
    tap_text(ui, "重启回 Android");
    tap_text(ui, "确认重启 Android");
    CHECK(find_clickable(lv_scr_act(), "确认重启 Android", 0) == NULL,
          "reboot confirm closes dialog");

    /* ================================================================ */
    printf("\n== connect / wifi ===============================================\n");
    tap_text(ui, "连接与传输");
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_CONNECT,
          "home tile -> connect page");
    tap_text(ui, "刷新");
    CHECK(st.wifi_scanning == 1, "scan action reached the backend");
    CHECK(wait_until(ui, be, &st, pred_scan_done, 3000),
          "scan completes asynchronously");
    CHECK(st.wifi_ap_count >= 5, "scan fills AP list (%d APs)",
          st.wifi_ap_count);

    /* select WPA AP -> keyboard */
    tap_text(ui, "HomeNet-2.4G");
    CHECK(find_clickable(lv_scr_act(), "连接 · 需确认", 0) != NULL,
          "WPA AP shows password keyboard");
    tap_text(ui, "q");
    tap_text(ui, "w");
    tap_text(ui, "e");
    CHECK(label_exists("***"), "password is masked by default");
    tap_icon(ui, ICON_VISIBILITY_OFF);
    CHECK(label_exists("qwe"), "eye button reveals password");
    tap_icon(ui, ICON_VISIBILITY);
    CHECK(label_exists("***"), "eye button hides password again");
    tap_text(ui, "退格");
    tap_icon(ui, ICON_VISIBILITY_OFF);
    CHECK(label_exists("qw"), "backspace deletes last character");
    tap_text(ui, "大写");
    tap_text(ui, "Q");
    CHECK(label_exists("qwQ"), "shift key produces uppercase letter");
    tap_text(ui, "取消");
    CHECK(label_exists("输入 Wi-Fi 密码"), "keyboard clear resets input");
    tap_text(ui, "Q"); /* still uppercase */
    tap_text(ui, "连接 · 需确认");
    CHECK(find_clickable(lv_scr_act(), "保存并重启（约 20 秒）", 0) != NULL,
          "connect opens Wi-Fi switch confirm dialog");
    tap_text_last(ui, "取消");
    CHECK(find_clickable(lv_scr_act(), "保存并重启（约 20 秒）", 0) == NULL,
          "cancel closes Wi-Fi switch dialog");

    /* confirm switch to other SSID -> R30 reboot, then new SSID up */
    tap_text(ui, "连接 · 需确认");
    tap_text(ui, "保存并重启（约 20 秒）");
    CHECK(wait_until(ui, be, &st, pred_rebooting, 3000),
          "other SSID -> rebooting state (rebooting=%d wifi=%s)",
          st.wifi_rebooting, netrec_wifi_name(st.wifi));
    CHECK(st.ssid[0] == '\0' && st.ip[0] == '\0',
          "rebooting clears ssid/ip");
    CHECK(wait_until(ui, be, &st, pred_wifi_up, 5000) &&
          strcmp(st.ssid, "HomeNet-2.4G") == 0,
          "new SSID active after reboot (ssid=%s)", st.ssid);

    /* connected row -> disconnect dialog; cancel then confirm */
    tap_text(ui, "断开并重启");
    CHECK(find_clickable(lv_scr_act(), "断开并重启（约 20 秒）", 0) != NULL,
          "disconnect opens confirm dialog");
    tap_text_last(ui, "取消");
    CHECK(find_clickable(lv_scr_act(), "断开并重启（约 20 秒）", 0) == NULL,
          "disconnect cancel closes dialog");
    tap_text(ui, "断开并重启");
    tap_text(ui, "断开并重启（约 20 秒）");
    CHECK(st.wifi_rebooting == 1 && st.wifi == NETREC_WIFI_DOWN,
          "disconnect -> rebooting/down state");
    CHECK(wait_until(ui, be, &st, pred_wifi_up, 6000) &&
          strcmp(st.ssid, "HomeNet-5G") == 0,
          "disconnect reboot restores default network (ssid=%s)", st.ssid);

    /* OPEN AP -> switch dialog, ESC closes */
    tap_text(ui, "Guest-Open");
    tap_text(ui, "连接 · 需确认");
    CHECK(find_clickable(lv_scr_act(), "保存并重启（约 20 秒）", 0) != NULL,
          "OPEN AP opens switch confirm dialog");
    send_key(ui, NETREC_KEY_BACK);
    CHECK(find_clickable(lv_scr_act(), "保存并重启（约 20 秒）", 0) == NULL,
          "ESC closes dialog");

    /* PC transfer entry */
    tap_text(ui, "PC 传输");
    CHECK(find_clickable(lv_scr_act(), "关闭", 0) != NULL,
          "PC transfer dialog opens");
    tap_text(ui, "关闭");
    CHECK(find_clickable(lv_scr_act(), "关闭", 0) == NULL,
          "PC transfer dialog closes");

    /* back to home via topbar back icon */
    tap_icon(ui, ICON_BACK);
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_HOME, "back -> home");

    /* ================================================================ */
    printf("\n== flash ========================================================\n");
    tap_text(ui, "镜像与刷写");
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_FLASH, "home tile -> flash page");
    CHECK(st.flash_view == NETREC_FLASH_VIEW_LIST, "flash list view");

    tap_text(ui, "recovery-patch.img");
    CHECK(st.image_selected == 1, "tap image row selects it (selected=%d)",
          st.image_selected);
    tap_text(ui, "system");
    CHECK(strcmp(st.image_target, "system") == 0, "target system selected");
    tap_text(ui, "recovery");
    CHECK(strcmp(st.image_target, "recovery") == 0, "target recovery selected");

    tap_text(ui, "上传方式 / scp");
    CHECK(find_clickable(lv_scr_act(), "关闭", 0) != NULL,
          "upload info dialog opens");
    tap_text(ui, "关闭");
    CHECK(find_clickable(lv_scr_act(), "关闭", 0) == NULL,
          "upload info dialog closes");

    tap_text(ui, "删除");
    CHECK(find_clickable(lv_scr_act(), "删除镜像", 0) != NULL,
          "image delete confirm dialog opens");
    tap_text_last(ui, "取消");
    CHECK(find_clickable(lv_scr_act(), "删除镜像", 0) == NULL,
          "image delete cancel closes dialog");
    CHECK(st.image_count == 3, "cancelled delete keeps images");

    tap_text(ui, "下一步：审核镜像与目标");
    CHECK(st.flash_view == NETREC_FLASH_VIEW_REVIEW,
          "next -> flash review view");
    CHECK(label_exists("审核：即将写入 recovery"), "review shows target title");
    CHECK(find_clickable(lv_scr_act(), "继续：二次确认", 0) == NULL,
          "continue disabled until acknowledged");

    tap_text(ui, "正式刷写");
    tap_text(ui, "试运行（不写入）");
    tap_icon(ui, ICON_INFO);
    CHECK(find_clickable(lv_scr_act(), "关闭", 0) != NULL,
          "write-mode info dialog opens");
    tap_text(ui, "关闭");

    tap_text(ui,
             "我已核对镜像名称、目标分区与 md5，了解写入失败时需要用 SSH 重新刷写。");
    tap_text(ui, "继续：二次确认");
    CHECK(find_clickable(lv_scr_act(), "确认刷写 recovery", 0) != NULL,
          "flash confirm dialog opens");
    tap_text(ui, "确认刷写 recovery");
    CHECK(st.flash == NETREC_FLASH_RUNNING &&
          st.flash_view == NETREC_FLASH_VIEW_PROGRESS,
          "flash dry-run running in progress view");
    CHECK(find_clickable(lv_scr_act(), "取消刷写", 0) != NULL,
          "progress view shows cancel button");
    CHECK(wait_until(ui, be, &st, pred_flash_done, 4000),
          "mock flash dry-run reached DONE");
    CHECK(st.flash_verified == 1 && st.flash_dryrun == 1,
          "dry-run done verified, not written");
    CHECK(label_exists("试运行完成"), "result shows dry-run title");
    CHECK(label_exists("内容核对一致"), "result shows verified badge");
    tap_text(ui, "继续刷写其他镜像");
    CHECK(st.flash_view == NETREC_FLASH_VIEW_LIST && st.flash == NETREC_FLASH_IDLE,
          "continue -> flash list, cleared");

    /* cancel flow */
    tap_text(ui, "recovery-patch.img");
    tap_text(ui, "下一步：审核镜像与目标");
    tap_text(ui,
             "我已核对镜像名称、目标分区与 md5，了解写入失败时需要用 SSH 重新刷写。");
    tap_text(ui, "继续：二次确认");
    tap_text(ui, "确认刷写 recovery");
    CHECK(st.flash == NETREC_FLASH_RUNNING, "flash running before cancel");
    tap_text(ui, "取消刷写");
    ui_sync(ui, be, &st);
    CHECK(wait_until(ui, be, &st, pred_flash_cancelled, 1000),
          "flash cancel -> CANCELLED");
    CHECK(label_exists("已取消刷写"), "cancelled result title shown");
    CHECK(!label_exists("试运行完成") && !label_exists("刷写成功"),
          "cancelled result does not claim success");
    tap_text(ui, "继续刷写其他镜像");
    CHECK(st.flash_view == NETREC_FLASH_VIEW_LIST, "back to flash list");

    /* failure flow: image too large for recovery */
    tap_text(ui, "system-custom.img");
    CHECK(st.image_selected == 2, "system-custom.img selected");
    tap_text(ui, "下一步：审核镜像与目标");
    tap_text(ui,
             "我已核对镜像名称、目标分区与 md5，了解写入失败时需要用 SSH 重新刷写。");
    tap_text(ui, "继续：二次确认");
    tap_text(ui, "确认刷写 recovery");
    ui_sync(ui, be, &st);
    CHECK(wait_until(ui, be, &st, pred_flash_error, 1000),
          "too-large flash -> ERROR");
    CHECK(label_exists("刷写失败"), "failure result title shown");
    CHECK(!label_exists("试运行完成") && !label_exists("刷写成功"),
          "failure result does not claim success");
    tap_text(ui, "继续刷写其他镜像");
    CHECK(st.flash_view == NETREC_FLASH_VIEW_LIST, "back to list after failure");

    /* system real flash: confirm -> danger -> ack + hold 2s */
    tap_text(ui, "netrec-nura.img");
    tap_text(ui, "system");
    tap_text(ui, "下一步：审核镜像与目标");
    CHECK(label_exists("审核：即将写入 system"), "review target system");
    tap_text(ui, "正式刷写");
    tap_text(ui,
             "我已核对镜像名称、目标分区与 md5，了解写入失败时需要用 SSH 重新刷写。");
    tap_text(ui, "继续：二次确认");
    tap_text(ui, "确认刷写 system");
    CHECK(label_exists("危险：写入 system 分区"),
          "system real flash enters danger dialog");
    CHECK(find_clickable(lv_scr_act(), "长按 2 秒确认写入 system", 0) == NULL,
          "hold button disabled until risk ack");
    tap_text(ui,
             "我已知晓刷写 system 的风险，确认镜像与目标分区无误，并愿意承担无法开机的后果");
    CHECK(find_clickable(lv_scr_act(), "长按 2 秒确认写入 system", 0) != NULL,
          "hold button enabled after risk ack");
    hold_text(ui, "长按 2 秒确认写入 system", 2400);
    CHECK(st.flash == NETREC_FLASH_RUNNING && st.flash_dryrun == 0 &&
          strcmp(st.flash_target, "system") == 0 &&
          st.flash_view == NETREC_FLASH_VIEW_PROGRESS,
          "hold completes -> real system flash running (dryrun=%d target=%s)",
          st.flash_dryrun, st.flash_target);
    CHECK(wait_until(ui, be, &st, pred_flash_done, 4000),
          "system real flash reached DONE");
    CHECK(st.flash_verified == 1 && label_exists("刷写成功"),
          "real flash result reports success + verified");
    tap_text(ui, "完成");
    CHECK(st.flash_view == NETREC_FLASH_VIEW_LIST, "done -> flash list");

    /* lock busy disables conflicting controls and shows message */
    strcpy(st.lock, "flash");
    strcpy(st.lock_owner, "web");
    strcpy(st.lock_op, "flash");
    strcpy(st.lock_message, "网页端正在刷写，请稍候");
    ui_refresh(ui);
    pump(ui, 3);
    CHECK(find_clickable(lv_scr_act(), "下一步：审核镜像与目标", 0) == NULL,
          "lock busy disables next button");
    CHECK(find_clickable(lv_scr_act(), "删除", 0) == NULL,
          "lock busy disables delete button");
    CHECK(label_exists("网页端正在刷写，请稍候"),
          "lock busy message shown on flash page");
    strcpy(st.lock, "idle");
    st.lock_owner[0] = st.lock_op[0] = st.lock_message[0] = '\0';
    ui_refresh(ui);
    pump(ui, 3);
    CHECK(find_clickable(lv_scr_act(), "下一步：审核镜像与目标", 0) != NULL,
          "clearing lock re-enables next button");

    tap_icon(ui, ICON_BACK);
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_HOME, "flash back -> home");

    /* ================================================================ */
    printf("\n== backup / restore =============================================\n");
    tap_text(ui, "备份与恢复");
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_BACKUP,
          "home tile -> backup page");
    CHECK(st.backup_view == NETREC_BACKUP_VIEW_MAIN, "backup main view");
    CHECK(find_clickable(lv_scr_act(), "保存到设备（占空间·重启保留）", 0) != NULL,
          "destination segment: device");
    CHECK(find_clickable(lv_scr_act(), "直接保存到电脑（不占空间）", 0) != NULL,
          "destination segment: PC");

    tap_icon(ui, ICON_INFO);
    CHECK(find_clickable(lv_scr_act(), "关闭", 0) != NULL,
          "stream backup info dialog opens");
    tap_text(ui, "关闭");
    tap_text(ui, "如何准备…");
    CHECK(find_clickable(lv_scr_act(), "关闭", 0) != NULL,
          "prepare stock backup dialog opens");
    tap_text(ui, "关闭");

    /* cache backup on boot (first Start button) */
    tap_text_nth(ui, "开始备份", 0);
    CHECK(st.backup_state == NETREC_OP_RUNNING &&
          st.backup_view == NETREC_BACKUP_VIEW_PROGRESS &&
          strcmp(st.backup_partition, "boot") == 0,
          "cache backup starts on boot (part=%s view=%d)",
          st.backup_partition, st.backup_view);
    CHECK(find_clickable(lv_scr_act(), "取消备份", 0) != NULL,
          "backup progress shows cancel");
    CHECK(wait_until(ui, be, &st, pred_backup_done, 4000),
          "mock backup reached DONE");
    CHECK(label_exists("备份成功"), "backup result shows success");
    tap_text(ui, "继续备份");
    CHECK(st.backup_view == NETREC_BACKUP_VIEW_MAIN, "continue -> backup main");

    /* stream offer */
    tap_text(ui, "直接保存到电脑（不占空间）");
    tap_text_nth(ui, "开始备份", 0);
    CHECK(st.backup_state == NETREC_OP_OFFER &&
          st.backup_view == NETREC_BACKUP_VIEW_STREAM_OFFER,
          "stream backup enters offer view");
    CHECK(label_exists("请在电脑网页端接收"),
          "offer shows receive-on-PC prompt");
    CHECK(strstr(st.backup_url, "/api/backups/stream?token=") != NULL,
          "offer has stream url");
    CHECK(find_clickable(lv_scr_act(), "取消备份", 0) != NULL,
          "offer shows cancel button");
    tap_text(ui, "取消备份");
    CHECK(st.backup_state == NETREC_OP_CANCELLED &&
          st.backup_view == NETREC_BACKUP_VIEW_RESULT,
          "offer cancel -> cancelled result");
    CHECK(label_exists("已取消备份"), "cancelled backup title shown");
    CHECK(!label_exists("备份成功"), "cancelled backup not reported success");
    tap_text(ui, "继续备份");
    CHECK(st.backup_view == NETREC_BACKUP_VIEW_MAIN, "back to backup main");

    /* system cache backup rejected (stream-only) */
    tap_text(ui, "保存到设备（占空间·重启保留）");
    tap_text_nth(ui, "开始备份", 2);
    CHECK(label_exists("system 分区较大，只能直接保存到电脑。"),
          "system device backup shows stream-only message");
    CHECK(st.backup_view == NETREC_BACKUP_VIEW_MAIN,
          "rejected backup stays on main");
    /* system stream backup allowed */
    tap_text(ui, "直接保存到电脑（不占空间）");
    tap_text_nth(ui, "开始备份", 2);
    CHECK(st.backup_state == NETREC_OP_OFFER &&
          strcmp(st.backup_partition, "system") == 0 &&
          strcmp(st.backup_dest, "stream") == 0,
          "system stream backup enters offer");
    CHECK(label_exists("请在电脑网页端接收"),
          "system offer shows receive-on-PC prompt");
    tap_text(ui, "取消备份");
    CHECK(st.backup_state == NETREC_OP_CANCELLED, "system offer cancelled");
    tap_text(ui, "继续备份");
    tap_text(ui, "保存到设备（占空间·重启保留）");

    /* restore recovery from stock backup (first Restore button) */
    tap_text_nth(ui, "恢复", 0);
    CHECK(st.backup_view == NETREC_BACKUP_VIEW_RESTORE_REVIEW,
          "restore opens review view");
    CHECK(label_exists("审核：即将恢复 recovery"), "restore review title");
    tap_text(ui, "继续：二次确认");
    CHECK(find_clickable(lv_scr_act(), "确认恢复", 0) != NULL,
          "restore confirm dialog opens");
    tap_text_last(ui, "取消");
    CHECK(find_clickable(lv_scr_act(), "确认恢复", 0) == NULL,
          "restore confirm cancel closes dialog");
    tap_text(ui, "继续：二次确认");
    tap_text(ui, "确认恢复");
    CHECK(st.restore_state == NETREC_OP_RUNNING &&
          st.backup_view == NETREC_BACKUP_VIEW_PROGRESS,
          "restore running in progress view");
    CHECK(find_clickable(lv_scr_act(), "取消恢复", 0) != NULL,
          "restore progress shows cancel");
    CHECK(wait_until(ui, be, &st, pred_restore_done, 4000),
          "mock restore reached DONE");
    CHECK(label_exists("恢复成功"), "restore result shows success");
    tap_text(ui, "返回备份列表");
    CHECK(st.backup_view == NETREC_BACKUP_VIEW_MAIN, "back to backup list");

    /* restore cancel */
    tap_text_nth(ui, "恢复", 0);
    tap_text(ui, "继续：二次确认");
    tap_text(ui, "确认恢复");
    CHECK(st.restore_state == NETREC_OP_RUNNING, "restore running before cancel");
    tap_text(ui, "取消恢复");
    ui_sync(ui, be, &st);
    CHECK(st.restore_state == NETREC_OP_CANCELLED,
          "restore cancel -> CANCELLED");
    CHECK(label_exists("已取消恢复"), "cancelled restore title shown");
    CHECK(!label_exists("恢复成功"), "cancelled restore not reported success");
    tap_text(ui, "返回备份列表");

    /* system restore: confirm -> danger -> ack + hold 2s.
     * A system backup cannot be created on-device (system is stream-only), but
     * one may be copied to /cache/backups via scp; model that row here. */
    snprintf(st.backups[2].name, sizeof(st.backups[2].name), "system-20261215.img");
    snprintf(st.backups[2].partition, sizeof(st.backups[2].partition), "system");
    snprintf(st.backups[2].md5, sizeof(st.backups[2].md5),
             "0f1e2d3c4b5a69788796a5b4c3d2e1f0");
    st.backups[2].size = 3ULL * 1024 * 1024 * 1024;
    st.backups[2].stock = 0;
    ui_refresh(ui);
    pump(ui, 3);
    tap_text_nth(ui, "恢复", 2);
    CHECK(st.backup_view == NETREC_BACKUP_VIEW_RESTORE_REVIEW &&
          strcmp(st.restore_partition, "system") == 0,
          "system restore review opened (part=%s)", st.restore_partition);
    CHECK(label_exists("审核：即将恢复 system"), "system restore review title");
    tap_text(ui, "继续：二次确认");
    tap_text(ui, "确认恢复");
    CHECK(label_exists("危险：恢复 system 分区"),
          "system restore enters danger dialog");
    CHECK(find_clickable(lv_scr_act(), "长按 2 秒确认恢复 system", 0) == NULL,
          "restore hold button disabled until risk ack");
    tap_text(ui,
             "我已知晓恢复 system 分区的风险，确认备份与目标分区无误，并愿意承担无法开机的后果");
    CHECK(find_clickable(lv_scr_act(), "长按 2 秒确认恢复 system", 0) != NULL,
          "restore hold button enabled after risk ack");
    hold_text(ui, "长按 2 秒确认恢复 system", 2400);
    CHECK(st.restore_state == NETREC_OP_RUNNING &&
          st.backup_view == NETREC_BACKUP_VIEW_PROGRESS,
          "hold completes -> system restore running");
    CHECK(wait_until(ui, be, &st, pred_restore_done, 4000),
          "system restore reached DONE");
    CHECK(label_exists("恢复成功"), "system restore success shown");
    tap_text(ui, "返回备份列表");

    /* stock recovery entry + back */
    tap_text(ui, "恢复原厂 recovery");
    CHECK(st.backup_view == NETREC_BACKUP_VIEW_RESTORE_REVIEW &&
          label_exists("审核：即将恢复 recovery"),
          "stock recovery button opens review");
    tap_text(ui, "返回");
    CHECK(st.backup_view == NETREC_BACKUP_VIEW_MAIN,
          "restore review back -> backup main");

    /* backup delete dialog: cancel then delete stock backup */
    tap_text_nth(ui, "删除", 0);
    CHECK(find_clickable(lv_scr_act(), "删除备份", 0) != NULL,
          "backup delete dialog opens");
    tap_text_last(ui, "取消");
    CHECK(find_clickable(lv_scr_act(), "删除备份", 0) == NULL,
          "backup delete cancel closes dialog");
    CHECK(st.backup_count == 3, "cancelled delete keeps backups");
    tap_text_nth(ui, "删除", 0);
    tap_text(ui, "删除备份");
    CHECK(st.backup_count == 2 && st.stock_backup == 0,
          "confirm delete removes stock backup (count=%d stock=%d)",
          st.backup_count, st.stock_backup);
    CHECK(label_exists("未找到原厂备份"), "stock backup missing pill shown");
    tap_text(ui, "恢复原厂 recovery");
    CHECK(find_clickable(lv_scr_act(), "关闭", 0) != NULL,
          "no stock backup -> prepare dialog opens");
    tap_text(ui, "关闭");

    /* lock busy on backup page */
    strcpy(st.lock, "backup");
    strcpy(st.lock_owner, "web");
    strcpy(st.lock_op, "backup");
    strcpy(st.lock_message, "网页端正在备份，请稍候");
    ui_refresh(ui);
    pump(ui, 3);
    CHECK(label_exists("网页端正在备份，请稍候"),
          "lock busy message shown on backup page");
    CHECK(find_clickable_nth("开始备份", 0) == NULL,
          "lock busy disables start backup");
    CHECK(find_clickable_nth("恢复", 0) == NULL,
          "lock busy disables restore buttons");
    strcpy(st.lock, "idle");
    st.lock_owner[0] = st.lock_op[0] = st.lock_message[0] = '\0';
    ui_refresh(ui);
    pump(ui, 3);
    CHECK(find_clickable_nth("开始备份", 0) != NULL,
          "clearing lock re-enables backup actions");

    tap_icon(ui, ICON_BACK);
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_HOME, "backup back -> home");

    /* ================================================================ */
    printf("\n== settings / logs ==============================================\n");
    tap_text(ui, "系统与设置");
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_SETTINGS,
          "home tile -> settings page");

    /* theme persistence */
    tap_text(ui, "浅色");
    ui_sync(ui, be, &st);
    CHECK(strcmp(st.pref_theme, "light") == 0 &&
          find_icon_clickable(lv_scr_act(), ICON_DARK_MODE) != NULL,
          "settings light theme applied");
    tap_text(ui, "深色");
    ui_sync(ui, be, &st);
    CHECK(strcmp(st.pref_theme, "dark") == 0 &&
          find_icon_clickable(lv_scr_act(), ICON_LIGHT_MODE) != NULL,
          "settings dark theme applied");

    /* language switch */
    tap_text(ui, "English");
    ui_sync(ui, be, &st);
    CHECK(strcmp(st.pref_lang, "en") == 0 &&
          label_exists("Logs & diagnostics"),
          "language switched to English");
    tap_text(ui, "中文");
    ui_sync(ui, be, &st);
    CHECK(strcmp(st.pref_lang, "zh") == 0 && label_exists("日志与诊断"),
          "language switched back to Chinese");

    CHECK(label_exists("以下为原始诊断日志，供排查问题使用"),
          "diagnostics banner shown");
    CHECK(find_clickable(lv_scr_act(), "网络", 0) != NULL &&
          find_clickable(lv_scr_act(), "刷写", 0) != NULL &&
          find_clickable(lv_scr_act(), "服务", 0) != NULL &&
          find_clickable(lv_scr_act(), "系统日志", 0) != NULL,
          "four log tabs present");
    tap_text(ui, "刷写");
    CHECK(strcmp(st.log_current, "ctl") == 0, "flash log tab loads ctl log");
    tap_text(ui, "系统日志");
    CHECK(strcmp(st.log_current, "dmesg") == 0,
          "system log tab loads dmesg summary");
    CHECK(label_exists("系统日志摘要") && label_exists("服务状态"),
          "dmesg summary + service status boxes shown");
    tap_text(ui, "网络");
    CHECK(strcmp(st.log_current, "netrec") == 0, "network tab loads netrec log");
    tap_text(ui, "刷新");
    CHECK(strcmp(st.log_current, "netrec") == 0, "refresh keeps current log");
    tap_text(ui, "下载日志");
    CHECK(find_clickable(lv_scr_act(), "关闭", 0) != NULL,
          "download logs dialog opens");
    tap_text(ui, "关闭");
    tap_text(ui, "复制诊断信息");
    CHECK(find_clickable(lv_scr_act(), "关闭", 0) != NULL,
          "copy diagnostics dialog opens");
    tap_text(ui, "关闭");
    tap_text(ui, "SSH 查看完整日志");
    CHECK(find_clickable(lv_scr_act(), "关闭", 0) != NULL,
          "SSH logs dialog opens");
    tap_text(ui, "关闭");
    tap_text(ui, "清空筛选");

    /* settings reboot card */
    tap_text(ui, "重启 Android");
    CHECK(find_clickable(lv_scr_act(), "确认重启 Android", 0) != NULL,
          "settings reboot dialog opens");
    tap_text_last(ui, "取消");
    CHECK(find_clickable(lv_scr_act(), "确认重启 Android", 0) == NULL,
          "settings reboot cancel closes dialog");

    tap_icon(ui, ICON_BACK);
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_HOME, "settings back -> home");

    /* ================================================================ */
    printf("\n== keyboard fallbacks ===========================================\n");
    send_key(ui, NETREC_KEY_SCREEN_3);
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_FLASH, "key 3 -> flash");
    send_key(ui, NETREC_KEY_SCREEN_4);
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_BACKUP, "key 4 -> backup");
    send_key(ui, NETREC_KEY_SCREEN_5);
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_SETTINGS, "key 5 -> settings");
    send_key(ui, NETREC_KEY_SCREEN_2);
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_CONNECT, "key 2 -> connect");
    send_key(ui, NETREC_KEY_SCREEN_1);
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_HOME, "key 1 -> home");
    send_key(ui, NETREC_KEY_NEXT);
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_CONNECT, "key NEXT cycles page");
    send_key(ui, NETREC_KEY_PREV);
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_HOME, "key PREV cycles back");
    send_key(ui, NETREC_KEY_SCREEN_5);
    send_key(ui, NETREC_KEY_BACK);
    CHECK(ui_get_screen(ui) == NETREC_SCREEN_HOME, "key BACK -> home");

    /* ================================================================ */
    printf("\n== touch target audit (>= 88x88) =================================\n");
    {
        int total = 0, bad = 0;
        for (int sc = 0; sc < SC_COUNT; sc++) {
            backend_mock_scenario(be, &st, sc);
            ui_demo_scenario(ui, sc);
            ui_refresh(ui);
            pump(ui, 4);
            lv_obj_update_layout(lv_scr_act());
            audit_tree(lv_scr_act(), sc, &total, &bad);
        }
        printf("touch audit: %d interactive targets checked, %d below 88x88\n",
               total, bad);
        CHECK(bad == 0, "all interactive touch targets are >= 88x88");
    }

    printf("\n%s (%d failures)\n", failures ? "PROBE FAILED" : "PROBE OK",
           failures);
    plat->shutdown();
    backend_destroy(be);
    return failures ? 1 : 0;
}
