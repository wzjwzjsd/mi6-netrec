/*
 * ui.c — Mi 6 net-recovery touch GUI, v2 "Android 10" look (LVGL 8.3).
 *
 * Five pages, 1080x1920 portrait, Material Design 2 dark theme:
 *   0 诊断     diagnostics: device / network / services / log + quick actions
 *   1 镜像     image list from the recovery image dir (select image)
 *   2 刷写     confirm -> circular progress -> result (done / error)
 *   3 恢复     rollback to stock recovery / reboot to system / recovery
 *   4 设置     read-only config overview
 *
 * Design language (see docs/gui-design.md §v2):
 *   - 1 dp = 2 px: the panel is laid out as a 540x960 dp screen, so the
 *     Material metrics (16 dp grid, 48 dp touch targets, 28 dp large title)
 *     map 1:1 onto the Android 10 / MD2 spec.
 *   - #121212 background, #1E1E1E cards with 16 dp radius, no hard borders,
 *     1 dp dividers; Material Blue (#1A73E8 / #8AB4F8) + Google green / red
 *     / amber; pill buttons; 5-item bottom navigation with a selection pill.
 *   - Type scale: H1 56 px bold, card header 32 px bold, body 28 px,
 *     caption 24 px, big percentage 96 px; Material Icons subset.
 *
 * All data comes from netrec_state_t (backend), all user actions go back
 * through backend_action().  The UI never exec()s anything itself.
 *
 * Input is a single pointer indev fed from a small event queue so that the
 * SDL, dummy and fbdev/evdev platforms all look the same to LVGL.
 */
#include "ui.h"
#include "ui_strings.h"
#include "ui_icons.h"
#include "backend_util.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ---- design tokens (1080x1920 px, 1 dp = 2 px) ------------------------- */
#define SCREEN_W 1080
#define SCREEN_H 1920
#define DP(x) ((x) * 2)

#define H_STATUS  DP(32)  /* 64  px: brand + mode/wifi pills                 */
#define H_NAV     DP(76)  /* 152 px: bottom navigation bar                   */
#define H_HEADER  DP(96)  /* 192 px: large top app bar                       */
#define H_ACTION  DP(84)  /* 168 px: bottom action bar                       */
#define PAD       DP(16)  /* 32 px content margin / card padding             */
#define GAP       DP(12)  /* 24 px between cards                             */
#define R_CARD    DP(16)  /* 32 px card corner radius                        */
#define R_ROW     DP(12)  /* 24 px list-row corner radius                    */
#define H_ROW     DP(36)  /* 72 px key/value row                             */
#define H_BTN     DP(48)  /* 96 px pill button (48 dp touch target)          */

/* Material dark theme + Google brand colors, adapted for the panel. */
#define C_BG          0x121212
#define C_SURFACE     0x1E1E1E
#define C_SURFACE_2   0x242424
#define C_SURFACE_3   0x2C2C2C
#define C_DIVIDER     0x2E2E2E
#define C_TEXT        0xE8EAED
#define C_TEXT_2      0x9AA0A6
#define C_TEXT_3      0x5F6368
#define C_WHITE       0xFFFFFF
#define C_PRIMARY     0x1A73E8
#define C_PRIMARY_L   0x8AB4F8
#define C_PRIMARY_BG  0x1E3A5F
#define C_GREEN       0x34A853
#define C_GREEN_L     0x81C995
#define C_GREEN_BG    0x1E3A26
#define C_RED         0xB3261E
#define C_RED_L       0xF28B82
#define C_RED_BG      0x3B1F1E
#define C_YELLOW      0xF9AB00
#define C_YELLOW_L    0xFDD663
#define C_YELLOW_BG   0x3A2F10
#define C_CODE_BG     0x151515
#define C_LOG_TEXT    0x9AA0A6

#define F_CAP    (&ui_font_cjk_24)
#define F_BODY   (&ui_font_cjk_28)
#define F_BODY_B (&ui_font_cjk_bold_28)
#define F_HEAD   (&ui_font_cjk_bold_32)
#define F_H1     (&ui_font_cjk_bold_56)
#define F_NUM     (&ui_font_num_96)
#define F_ICON   (&ui_font_icon_48)
#define F_ICON_XL (&ui_font_icon_96)
#define F_KB     (&ui_font_kb_28)   /* on-screen keyboard keys (R18) */

/* The bottom navigation has 5 tabs; the Wi-Fi page (R18) is a sub-page of
 * 诊断, so NETREC_SCREEN_WIFI is index 5 but not a nav tab. */
#define NAV_COUNT ((int)NETREC_SCREEN_WIFI)

#define INPUT_QUEUE_LEN 32
#define MAX_BINDINGS 64

/* Modal dialog kinds (Wi-Fi page, R18). */
enum {
    DLG_NONE = 0,
    DLG_PASSWORD,
    DLG_CONFIRM_OPEN,
    DLG_CONNECTING,
    DLG_ERROR
};

/* ---- types ------------------------------------------------------------- */
typedef struct {
    ui_t *ui;
    netrec_action_t act;
    const char *arg;
} ui_binding_t;

typedef struct {
    netrec_input_event_t q[INPUT_QUEUE_LEN];
    int head, tail;
    int last_x, last_y;
    int pressed;
} ui_touch_t;

/* One page = large top app bar + scrolling body + optional action bar. */
typedef struct {
    lv_obj_t *root;
    lv_obj_t *header;
    lv_obj_t *title;
    lv_obj_t *subtitle;
    lv_obj_t *head_btn;   /* optional round icon button on the right */
    lv_obj_t *content;    /* scrolling column                        */
    lv_obj_t *actionbar;
    lv_obj_t *action_row[3]; /* alternate action rows (flash states) */
} ui_page_t;

/* A touchable row with a leading circular icon and title/subtitle. */
typedef struct {
    lv_obj_t *row;
    lv_obj_t *circle;
    lv_obj_t *icon;
    lv_obj_t *title;
    lv_obj_t *sub;
} ui_listrow_t;

struct ui {
    netrec_backend_t *be;
    netrec_state_t *st;
    const netrec_platform_t *plat;
    int *quit;

    lv_obj_t *scr;
    ui_page_t pages[NETREC_SCREEN_COUNT];
    int active;

    /* status strip */
    lv_obj_t *pill_mode;
    lv_obj_t *pill_net;

    /* bottom navigation */
    lv_obj_t *nav_btn[NETREC_SCREEN_COUNT];
    lv_obj_t *nav_pill[NETREC_SCREEN_COUNT];
    lv_obj_t *nav_icon[NETREC_SCREEN_COUNT];
    lv_obj_t *nav_text[NETREC_SCREEN_COUNT];

    /* page 0: diagnostics */
    lv_obj_t *diag_kernel, *diag_mode, *diag_target;
    lv_obj_t *net_circle, *net_icon, *net_ssid, *net_meta, *net_pill;
    lv_obj_t *net_ip, *net_gw;
    lv_obj_t *svc_ssh, *svc_adb;
    lv_obj_t *diag_log;
    lv_obj_t *btn_reconnect, *btn_ssh, *btn_adb;

    /* page 1: images */
    lv_obj_t *img_count, *img_dir, *img_free;
    lv_obj_t *img_list, *img_sel, *btn_next;
    char      img_sig[2048];

    /* page 2: flash */
    lv_obj_t *fl_confirm, *fl_running, *fl_result;
    lv_obj_t *fl_img, *fl_size, *fl_md5, *fl_part, *fl_dev, *fl_mode, *fl_cmd;
    lv_obj_t *fl_ack_row, *fl_ack_icon, *fl_ack_title, *fl_ack_hint;
    lv_obj_t *btn_flash_cancel, *btn_flash_start, *btn_flash_abort;
    lv_obj_t *btn_res_back, *btn_res_reboot;
    lv_obj_t *fl_arc, *fl_pct, *fl_state;
    lv_obj_t *fl_written, *fl_speed, *fl_eta;
    lv_obj_t *fl_runlog;
    lv_obj_t *fl_res_circle, *fl_res_icon, *fl_res_msg, *fl_res_log;
    lv_obj_t *fl_res_written, *fl_res_speed, *fl_res_target;
    int       flash_ack;

    /* page 3: restore */
    lv_obj_t *rs_env, *rs_boot;
    lv_obj_t *rs_backup_name, *rs_backup_sub, *rs_backup_pill, *rs_msg;
    lv_obj_t *rs_btn_rollback, *rs_btn_sys, *rs_btn_rec;

    /* page 4: settings */
    lv_obj_t *set_device, *set_kernel, *set_curip;
    lv_obj_t *set_ssid, *set_ip, *set_gw, *set_ssh, *set_adb;
    lv_obj_t *set_imgdir, *set_scripts, *set_log, *set_conf;
    lv_obj_t *set_backend, *set_display, *set_version;
    lv_obj_t *set_wifi_row;

    /* page 5: Wi-Fi (R18, sub-page of diagnostics) */
    lv_obj_t *wf_circle, *wf_icon, *wf_ssid, *wf_meta, *wf_pill, *wf_hint;
    lv_obj_t *wf_ip, *wf_gw;
    lv_obj_t *wf_scan_state, *wf_scan_spinner;
    lv_obj_t *wf_btn_scan, *wf_scan_spin, *wf_scan_icon, *wf_scan_label;
    lv_obj_t *wf_btn_disc;
    lv_obj_t *wf_list;
    char      wf_sig[2048];
    char      wf_target_ssid[64];
    char      wf_target_sec[16];
    char      wf_psk[64];
    char      wf_err_sig[224];

    /* modal dialogs (password / open confirm / connecting / error) */
    lv_obj_t *dlg_scrim;
    lv_obj_t *dlg_panel;
    lv_obj_t *dlg_icon_circle, *dlg_icon;
    lv_obj_t *dlg_icon_row, *dlg_spin_row, *dlg_spin;
    lv_obj_t *dlg_title, *dlg_sub, *dlg_msg;
    lv_obj_t *dlg_field_row, *dlg_field, *dlg_eye;
    lv_obj_t *dlg_hint;
    lv_obj_t *dlg_btn1, *dlg_btn2;      /* primary / secondary */
    lv_obj_t *dlg_kb;
    int       dlg_kind;
    int       dlg_pw_visible;

    ui_binding_t bindings[MAX_BINDINGS];
    int bindings_used;

    ui_touch_t touch;
};

/* dialog API (defined with the Wi-Fi page further down) */
static void dlg_open_password(ui_t *ui, const char *ssid, const char *sec);
static void dlg_open_confirm(ui_t *ui, const char *ssid);
static void dlg_open_connecting(ui_t *ui, const char *ssid);
static void dlg_open_error(ui_t *ui, const char *title, const char *msg);

static int sec_is_open(const char *sec)
{
    return !sec || sec[0] == '\0' || strcmp(sec, "OPEN") == 0 ||
           strcmp(sec, "open") == 0;
}

/* ---- tiny helpers ------------------------------------------------------ */

static lv_color_t col(uint32_t hex)
{
    return lv_color_hex(hex);
}

static lv_obj_t *mk_plain(lv_obj_t *parent)
{
    lv_obj_t *o = lv_obj_create(parent);
    lv_obj_remove_style_all(o);
    /* containers are decoration: never steal a tap from the button/list row
     * they live in (LVGL hit-tests the topmost clickable object) */
    lv_obj_clear_flag(o, LV_OBJ_FLAG_SCROLLABLE | LV_OBJ_FLAG_CLICKABLE);
    return o;
}

/* transparent, non-scrolling flex container */
static void flex_col(lv_obj_t *o)
{
    lv_obj_set_flex_flow(o, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(o, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_START);
}

static void flex_row(lv_obj_t *o)
{
    lv_obj_set_flex_flow(o, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(o, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
}

static lv_obj_t *mk_label(lv_obj_t *parent, const char *text,
                          const lv_font_t *font, uint32_t color)
{
    lv_obj_t *l = lv_label_create(parent);
    lv_label_set_text(l, text ? text : "");
    lv_obj_set_style_text_font(l, font, 0);
    lv_obj_set_style_text_color(l, col(color), 0);
    return l;
}

static void set_text(lv_obj_t *lbl, const char *text)
{
    if (lbl)
        lv_label_set_text(lbl, text ? text : "");
}

static void set_textf(lv_obj_t *lbl, const char *fmt, ...)
{
    char buf[512];
    va_list args;
    if (!lbl)
        return;
    va_start(args, fmt);
    vsnprintf(buf, sizeof(buf), fmt, args);
    va_end(args);
    lv_label_set_text(lbl, buf);
}

static void set_bg(lv_obj_t *o, uint32_t color, lv_opa_t opa)
{
    lv_obj_set_style_bg_color(o, col(color), 0);
    lv_obj_set_style_bg_opa(o, opa, 0);
}

static void set_radius(lv_obj_t *o, int r)
{
    lv_obj_set_style_radius(o, r, 0);
}

static void set_children_text_color(lv_obj_t *obj, uint32_t color)
{
    uint32_t n = lv_obj_get_child_cnt(obj);
    for (uint32_t i = 0; i < n; i++)
        lv_obj_set_style_text_color(lv_obj_get_child(obj, i), col(color), 0);
}

/* Circular container, optionally tinted, with a centered child. */
static lv_obj_t *mk_circle(lv_obj_t *parent, int d, uint32_t bg)
{
    lv_obj_t *c = mk_plain(parent);
    lv_obj_set_size(c, d, d);
    set_radius(c, LV_RADIUS_CIRCLE);
    if (bg) {
        set_bg(c, bg, LV_OPA_COVER);
    } else {
        lv_obj_set_style_bg_opa(c, LV_OPA_TRANSP, 0);
    }
    lv_obj_set_flex_flow(c, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(c, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    return c;
}

static void circle_set_color(lv_obj_t *circle, uint32_t bg)
{
    if (!circle)
        return;
    if (bg) {
        set_bg(circle, bg, LV_OPA_COVER);
    } else {
        lv_obj_set_style_bg_opa(circle, LV_OPA_TRANSP, 0);
    }
}

/* ---- pills ------------------------------------------------------------- */

static lv_obj_t *mk_pill(lv_obj_t *parent, const char *text, uint32_t bg,
                         uint32_t fg)
{
    lv_obj_t *p = lv_obj_create(parent);
    lv_obj_clear_flag(p, LV_OBJ_FLAG_SCROLLABLE | LV_OBJ_FLAG_CLICKABLE);
    lv_obj_set_size(p, LV_SIZE_CONTENT, LV_SIZE_CONTENT);
    lv_obj_set_style_pad_hor(p, DP(10), 0);
    lv_obj_set_style_pad_ver(p, DP(3), 0);
    set_radius(p, LV_RADIUS_CIRCLE);
    set_bg(p, bg, LV_OPA_COVER);
    lv_obj_set_style_border_width(p, 0, 0);
    lv_obj_set_style_shadow_width(p, 0, 0);
    lv_obj_set_flex_flow(p, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(p, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    mk_label(p, text, F_CAP, fg);
    return p;
}

static void pill_set(lv_obj_t *pill, const char *text, uint32_t bg,
                     uint32_t fg)
{
    if (!pill)
        return;
    lv_obj_t *lbl = lv_obj_get_child(pill, 0);
    set_text(lbl, text);
    set_bg(pill, bg, LV_OPA_COVER);
    lv_obj_set_style_text_color(lbl, col(fg), 0);
}

/* ---- buttons ----------------------------------------------------------- */

typedef enum {
    BTN_FILLED = 0,   /* primary: blue fill, white label        */
    BTN_TONAL,        /* primary container fill, light blue     */
    BTN_OUTLINED,     /* 1 dp outline, light blue label         */
    BTN_TEXT,         /* no container, light blue label         */
    BTN_DANGER,       /* error outline, red label               */
} ui_btn_style_t;

static void style_button(lv_obj_t *btn, ui_btn_style_t style, int enabled)
{
    uint32_t bg = 0, fg = C_TEXT;
    lv_opa_t bg_opa = LV_OPA_COVER;
    uint32_t border = 0;
    int border_w = 0;

    switch (style) {
    case BTN_FILLED:
        bg = C_PRIMARY;
        fg = C_WHITE;
        break;
    case BTN_TONAL:
        bg = C_PRIMARY_BG;
        fg = C_PRIMARY_L;
        break;
    case BTN_OUTLINED:
        bg = C_BG;
        bg_opa = LV_OPA_TRANSP;
        fg = C_PRIMARY_L;
        border = C_TEXT_3;
        border_w = 2;
        break;
    case BTN_TEXT:
        bg = C_BG;
        bg_opa = LV_OPA_TRANSP;
        fg = C_PRIMARY_L;
        break;
    case BTN_DANGER:
        bg = C_BG;
        bg_opa = LV_OPA_TRANSP;
        fg = C_RED_L;
        border = C_RED_L;
        border_w = 2;
        break;
    }
    if (!enabled) {
        bg = C_SURFACE_2;
        bg_opa = LV_OPA_COVER;
        fg = C_TEXT_3;
        border_w = 0;
    }
    set_bg(btn, bg, bg_opa);
    lv_obj_set_style_border_width(btn, border_w, 0);
    if (border_w)
        lv_obj_set_style_border_color(btn, col(border), 0);
    set_children_text_color(btn, fg);
    /* an affordance that looks disabled must also be non-interactive */
    if (enabled)
        lv_obj_clear_state(btn, LV_STATE_DISABLED);
    else
        lv_obj_add_state(btn, LV_STATE_DISABLED);
}

static lv_obj_t *mk_button(lv_obj_t *parent, const char *icon,
                           const char *text, ui_btn_style_t style, int w,
                           int h)
{
    lv_obj_t *btn = lv_btn_create(parent);
    lv_obj_set_size(btn, w > 0 ? w : LV_SIZE_CONTENT, h > 0 ? h : H_BTN);
    set_radius(btn, LV_RADIUS_CIRCLE);
    lv_obj_set_style_shadow_width(btn, 0, 0);
    lv_obj_set_style_outline_width(btn, 0, 0);
    lv_obj_set_style_pad_hor(btn, DP(8), 0);
    lv_obj_set_style_pad_ver(btn, 0, 0);
    lv_obj_set_flex_flow(btn, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(btn, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(btn, DP(4), 0);
    if (icon)
        mk_label(btn, icon, F_ICON, C_WHITE);
    mk_label(btn, text, F_BODY_B, C_WHITE);
    style_button(btn, style, 1);
    return btn;
}

static lv_obj_t *mk_icon_button(lv_obj_t *parent, const char *icon)
{
    lv_obj_t *btn = lv_btn_create(parent);
    lv_obj_set_size(btn, DP(40), DP(40));
    set_radius(btn, LV_RADIUS_CIRCLE);
    set_bg(btn, C_SURFACE, LV_OPA_COVER);
    lv_obj_set_style_shadow_width(btn, 0, 0);
    lv_obj_set_style_border_width(btn, 0, 0);
    lv_obj_set_flex_flow(btn, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(btn, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    mk_label(btn, icon, F_ICON, C_TEXT);
    return btn;
}

/* ---- cards and rows ---------------------------------------------------- */

static lv_obj_t *mk_card(lv_obj_t *parent)
{
    lv_obj_t *c = lv_obj_create(parent);
    lv_obj_clear_flag(c, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_width(c, lv_pct(100));
    lv_obj_set_height(c, LV_SIZE_CONTENT);
    set_bg(c, C_SURFACE, LV_OPA_COVER);
    set_radius(c, R_CARD);
    lv_obj_set_style_border_width(c, 0, 0);
    lv_obj_set_style_shadow_width(c, 0, 0);
    lv_obj_set_style_pad_all(c, PAD, 0);
    lv_obj_set_style_pad_row(c, 0, 0);
    flex_col(c);
    return c;
}

/* Card header: icon + accent title. */
static lv_obj_t *card_head(lv_obj_t *card, const char *icon, const char *title)
{
    lv_obj_t *head = mk_plain(card);
    lv_obj_set_width(head, lv_pct(100));
    lv_obj_set_height(head, DP(30));
    lv_obj_set_style_pad_bottom(head, DP(6), 0);
    lv_obj_set_flex_flow(head, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(head, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(head, DP(6), 0);
    mk_label(head, icon, F_ICON, C_PRIMARY_L);
    mk_label(head, title, F_HEAD, C_PRIMARY_L);
    return head;
}

/* Row box with optional 1 dp bottom divider. */
static lv_obj_t *mk_row(lv_obj_t *parent, int h, int divider)
{
    lv_obj_t *row = mk_plain(parent);
    lv_obj_set_width(row, lv_pct(100));
    lv_obj_set_height(row, h);
    flex_row(row);
    lv_obj_set_style_pad_column(row, DP(8), 0);
    if (divider) {
        lv_obj_set_style_border_side(row, LV_BORDER_SIDE_BOTTOM, 0);
        lv_obj_set_style_border_width(row, 2, 0);
        lv_obj_set_style_border_color(row, col(C_DIVIDER), 0);
    }
    return row;
}

/* Key/value row; returns the value label so refresh can update it. */
static lv_obj_t *mk_kv(lv_obj_t *parent, const char *key, int divider, int h)
{
    lv_obj_t *row = mk_row(parent, h ? h : H_ROW, divider);
    mk_label(row, key, F_BODY, C_TEXT_2);
    lv_obj_t *v = mk_label(row, S_DASH, F_BODY, C_TEXT);
    lv_obj_set_flex_grow(v, 1);
    lv_obj_set_style_text_align(v, LV_TEXT_ALIGN_RIGHT, 0);
    lv_label_set_long_mode(v, LV_LABEL_LONG_DOT);
    return v;
}

/* Same, with a leading Material icon (list-item style). */
static lv_obj_t *mk_kv_icon(lv_obj_t *parent, const char *icon,
                            const char *key, int divider, int h)
{
    lv_obj_t *row = mk_row(parent, h ? h : H_ROW, divider);
    mk_label(row, icon, F_ICON, C_TEXT_2);
    mk_label(row, key, F_BODY, C_TEXT_2);
    lv_obj_t *v = mk_label(row, S_DASH, F_BODY, C_TEXT);
    lv_obj_set_flex_grow(v, 1);
    lv_obj_set_style_text_align(v, LV_TEXT_ALIGN_RIGHT, 0);
    lv_label_set_long_mode(v, LV_LABEL_LONG_DOT);
    return v;
}

/* Touchable list row: circular icon + title/subtitle, caller adds the right
 * side widget afterwards (pill / chevron). */
static ui_listrow_t mk_listrow(lv_obj_t *parent, const char *icon, int h,
                               int circle_bg, uint32_t icon_color)
{
    ui_listrow_t lr = { 0 };
    lv_obj_t *row = lv_btn_create(parent);
    lr.row = row;
    lv_obj_set_width(row, lv_pct(100));
    lv_obj_set_height(row, h);
    set_bg(row, C_SURFACE, LV_OPA_COVER);
    set_radius(row, R_ROW);
    lv_obj_set_style_border_width(row, 0, 0);
    lv_obj_set_style_shadow_width(row, 0, 0);
    lv_obj_set_style_pad_hor(row, DP(12), 0);
    lv_obj_set_style_pad_ver(row, 0, 0);
    lv_obj_set_flex_flow(row, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(row, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(row, DP(8), 0);

    lr.circle = mk_circle(row, DP(40), circle_bg);
    lr.icon = mk_label(lr.circle, icon, F_ICON, icon_color);

    lv_obj_t *mid = mk_plain(row);
    lv_obj_set_size(mid, LV_SIZE_CONTENT, LV_SIZE_CONTENT);
    lv_obj_set_flex_grow(mid, 1);
    flex_col(mid);
    lv_obj_set_style_pad_row(mid, DP(1), 0);
    lr.title = mk_label(mid, "", F_BODY_B, C_TEXT);
    lv_label_set_long_mode(lr.title, LV_LABEL_LONG_DOT);
    lv_obj_set_width(lr.title, lv_pct(100));
    lr.sub = mk_label(mid, "", F_CAP, C_TEXT_2);
    lv_label_set_long_mode(lr.sub, LV_LABEL_LONG_DOT);
    lv_obj_set_width(lr.sub, lv_pct(100));
    return lr;
}

/* Inset scrollable box used for logs / command previews. */
static lv_obj_t *mk_scroll_box(lv_obj_t *parent, uint32_t bg, int radius,
                               int pad)
{
    lv_obj_t *box = lv_obj_create(parent);
    lv_obj_remove_style_all(box);
    lv_obj_set_width(box, lv_pct(100));
    lv_obj_set_style_pad_all(box, pad, 0);
    set_bg(box, bg, LV_OPA_COVER);
    set_radius(box, radius);
    lv_obj_set_style_border_width(box, 0, 0);
    flex_col(box);
    lv_obj_add_flag(box, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scroll_dir(box, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(box, LV_SCROLLBAR_MODE_OFF);
    return box;
}

/* Show the last max_lines log lines (avoids a half-clipped line at the top
 * of the viewport, which full tail-scrolling leaves behind). */
static void set_log(lv_obj_t *lbl, const char *text, int max_lines)
{
    char buf[NETREC_LOG_SIZE];
    if (!lbl)
        return;
    netrec_strcpy(buf, sizeof(buf), text && text[0] ? text : S_NO_LOG);
    netrec_tail_lines(buf, max_lines);
    lv_label_set_text(lbl, buf);
}

/* Same as set_log(), but appends the last action error as the newest line so
 * a failed flash-start / cancel / reboot / rollback is visible in the log box
 * (R22 P1-12). */
static void set_log_err(lv_obj_t *lbl, const char *text, const char *err,
                        int max_lines)
{
    char buf[NETREC_LOG_SIZE + 256];
    size_t n;
    if (!lbl)
        return;
    netrec_strcpy(buf, sizeof(buf), text && text[0] ? text : S_NO_LOG);
    if (err && err[0]) {
        n = strlen(buf);
        if (n > 0 && buf[n - 1] != '\n' && n + 1 < sizeof(buf)) {
            buf[n++] = '\n';
            buf[n] = '\0';
        }
        if (n + strlen(err) < sizeof(buf))
            snprintf(buf + n, sizeof(buf) - n, "%s", err);
    }
    netrec_tail_lines(buf, max_lines);
    lv_label_set_text(lbl, buf);
}

/* One-line log label inside a scroll box. */
static lv_obj_t *mk_log_label(lv_obj_t *box)
{
    lv_obj_t *l = mk_label(box, S_NO_LOG, F_CAP, C_LOG_TEXT);
    lv_obj_set_width(l, lv_pct(100));
    lv_label_set_long_mode(l, LV_LABEL_LONG_WRAP);
    lv_obj_set_style_text_line_space(l, DP(3), 0);
    return l;
}

/* ---- action plumbing --------------------------------------------------- */

static void ui_after_action(ui_t *ui, netrec_action_t act);

static void action_cb(lv_event_t *e)
{
    ui_binding_t *b = (ui_binding_t *)lv_event_get_user_data(e);
    if (!b || !b->ui)
        return;
    backend_action(b->ui->be, b->ui->st, b->act, b->arg);
    ui_after_action(b->ui, b->act);
}

static ui_binding_t *ui_bind(ui_t *ui, lv_obj_t *obj, netrec_action_t act,
                             const char *arg)
{
    if (!obj || ui->bindings_used >= MAX_BINDINGS)
        return NULL;
    ui_binding_t *b = &ui->bindings[ui->bindings_used++];
    b->ui = ui;
    b->act = act;
    b->arg = arg;
    lv_obj_add_event_cb(obj, action_cb, LV_EVENT_CLICKED, b);
    return b;
}

static void nav_cb(lv_event_t *e)
{
    ui_t *ui = (ui_t *)lv_event_get_user_data(e);
    int idx = (int)(intptr_t)lv_obj_get_user_data(lv_event_get_target(e));
    ui_set_screen(ui, idx);
}

/* ---- state helpers ----------------------------------------------------- */

static const char *mode_text(const char *mode)
{
    if (!mode)
        return S_UNKNOWN;
    if (strcmp(mode, "recovery") == 0)
        return S_MODE_RECOVERY;
    if (strcmp(mode, "distro") == 0)
        return S_MODE_DISTRO;
    if (strcmp(mode, "mock") == 0)
        return S_MODE_MOCK;
    return S_MODE_UNKNOWN;
}

static uint32_t wifi_bar_bg(netrec_wifi_t w)
{
    switch (w) {
    case NETREC_WIFI_UP:         return C_GREEN;
    case NETREC_WIFI_CONNECTING: return C_YELLOW;
    case NETREC_WIFI_FAIL:       return C_RED;
    default:                     return C_SURFACE_2;
    }
}

static uint32_t wifi_bar_fg(netrec_wifi_t w)
{
    switch (w) {
    case NETREC_WIFI_UP:         return C_WHITE;
    case NETREC_WIFI_CONNECTING: return 0x202124;
    case NETREC_WIFI_FAIL:       return C_WHITE;
    default:                     return C_TEXT_2;
    }
}

static uint32_t wifi_soft_bg(netrec_wifi_t w)
{
    switch (w) {
    case NETREC_WIFI_UP:         return C_GREEN_BG;
    case NETREC_WIFI_CONNECTING: return C_YELLOW_BG;
    case NETREC_WIFI_FAIL:       return C_RED_BG;
    default:                     return C_SURFACE_2;
    }
}

static uint32_t wifi_soft_fg(netrec_wifi_t w)
{
    switch (w) {
    case NETREC_WIFI_UP:         return C_GREEN_L;
    case NETREC_WIFI_CONNECTING: return C_YELLOW_L;
    case NETREC_WIFI_FAIL:       return C_RED_L;
    default:                     return C_TEXT_2;
    }
}

static const char *wifi_text(netrec_wifi_t w)
{
    switch (w) {
    case NETREC_WIFI_UP:         return S_WIFI_UP;
    case NETREC_WIFI_CONNECTING: return S_WIFI_CONNECT;
    case NETREC_WIFI_DOWN:       return S_WIFI_DOWN;
    case NETREC_WIFI_FAIL:       return S_WIFI_FAIL;
    default:                     return S_WIFI_UNKNOWN;
    }
}

/* ---- page scaffold ----------------------------------------------------- */

static lv_obj_t *mk_action_row(lv_obj_t *parent)
{
    lv_obj_t *row = mk_plain(parent);
    lv_obj_set_size(row, lv_pct(100), lv_pct(100));
    lv_obj_set_flex_flow(row, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(row, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(row, GAP, 0);
    return row;
}

static void show_action_row(ui_t *ui, int screen, int idx)
{
    ui_page_t *pg = &ui->pages[screen];
    for (int i = 0; i < 3; i++) {
        if (!pg->action_row[i])
            continue;
        if (i == idx)
            lv_obj_clear_flag(pg->action_row[i], LV_OBJ_FLAG_HIDDEN);
        else
            lv_obj_add_flag(pg->action_row[i], LV_OBJ_FLAG_HIDDEN);
    }
}

static ui_page_t *mk_page(ui_t *ui, int idx, const char *title,
                          const char *sub, int want_actionbar)
{
    ui_page_t *pg = &ui->pages[idx];
    pg->root = mk_plain(ui->scr);
    lv_obj_set_size(pg->root, SCREEN_W, SCREEN_H - H_STATUS - H_NAV);
    lv_obj_align(pg->root, LV_ALIGN_TOP_MID, 0, H_STATUS);
    flex_col(pg->root);
    lv_obj_add_flag(pg->root, LV_OBJ_FLAG_HIDDEN);

    /* large top app bar */
    pg->header = mk_plain(pg->root);
    lv_obj_set_width(pg->header, lv_pct(100));
    lv_obj_set_height(pg->header, H_HEADER);
    lv_obj_set_style_pad_hor(pg->header, PAD, 0);
    lv_obj_set_flex_flow(pg->header, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(pg->header, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(pg->header, PAD, 0);

    lv_obj_t *head_col = mk_plain(pg->header);
    lv_obj_set_size(head_col, LV_SIZE_CONTENT, LV_SIZE_CONTENT);
    flex_col(head_col);
    lv_obj_set_style_pad_row(head_col, DP(2), 0);
    pg->title = mk_label(head_col, title, F_H1, C_TEXT);
    pg->subtitle = mk_label(head_col, sub, F_BODY, C_TEXT_2);

    /* optional round action button is appended after this spacer */
    lv_obj_t *head_spacer = mk_plain(pg->header);
    lv_obj_set_flex_grow(head_spacer, 1);

    /* scrolling body */
    pg->content = lv_obj_create(pg->root);
    lv_obj_remove_style_all(pg->content);
    lv_obj_set_width(pg->content, lv_pct(100));
    lv_obj_set_flex_grow(pg->content, 1);
    flex_col(pg->content);
    lv_obj_set_style_pad_hor(pg->content, PAD, 0);
    lv_obj_set_style_pad_top(pg->content, DP(4), 0);
    lv_obj_set_style_pad_bottom(pg->content, PAD, 0);
    lv_obj_set_style_pad_row(pg->content, GAP, 0);
    lv_obj_add_flag(pg->content, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scroll_dir(pg->content, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(pg->content, LV_SCROLLBAR_MODE_OFF);

    if (want_actionbar) {
        pg->actionbar = mk_plain(pg->root);
        lv_obj_set_width(pg->actionbar, lv_pct(100));
        lv_obj_set_height(pg->actionbar, H_ACTION);
        lv_obj_set_style_pad_hor(pg->actionbar, PAD, 0);
        lv_obj_set_flex_flow(pg->actionbar, LV_FLEX_FLOW_ROW);
        lv_obj_set_flex_align(pg->actionbar, LV_FLEX_ALIGN_CENTER,
                              LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
        lv_obj_set_style_border_side(pg->actionbar, LV_BORDER_SIDE_TOP, 0);
        lv_obj_set_style_border_width(pg->actionbar, 2, 0);
        lv_obj_set_style_border_color(pg->actionbar, col(C_DIVIDER), 0);
        for (int i = 0; i < 3; i++) {
            pg->action_row[i] = mk_action_row(pg->actionbar);
            lv_obj_add_flag(pg->action_row[i], LV_OBJ_FLAG_HIDDEN);
        }
    }
    return pg;
}

/* ---- status strip / navigation ---------------------------------------- */

static void build_statusbar(ui_t *ui)
{
    lv_obj_t *bar = mk_plain(ui->scr);
    lv_obj_set_size(bar, SCREEN_W, H_STATUS);
    lv_obj_align(bar, LV_ALIGN_TOP_LEFT, 0, 0);
    lv_obj_set_style_pad_hor(bar, PAD, 0);
    flex_row(bar);
    lv_obj_set_style_pad_column(bar, DP(5), 0);

    mk_label(bar, ICON_NETCHECK, F_ICON, C_PRIMARY_L);
    mk_label(bar, S_BRAND, F_BODY_B, C_TEXT);
    mk_label(bar, S_BRAND_SUB, F_CAP, C_TEXT_3);
    lv_obj_t *spacer = mk_plain(bar);
    lv_obj_set_flex_grow(spacer, 1);
    ui->pill_mode = mk_pill(bar, S_MODE_UNKNOWN, C_SURFACE_2, C_TEXT_2);
    ui->pill_net = mk_pill(bar, S_WIFI_UNKNOWN, C_SURFACE_2, C_TEXT_2);
}

static void build_nav(ui_t *ui)
{
    static const char *icons[NAV_COUNT] = {
        ICON_DASHBOARD, ICON_SDCARD, ICON_DOWNLOAD, ICON_RESTORE,
        ICON_SETTINGS,
    };
    static const char *labels[NAV_COUNT] = {
        S_NAV_STATUS, S_NAV_IMAGES, S_NAV_FLASH, S_NAV_RESTORE, S_NAV_SETTINGS,
    };

    lv_obj_t *nav = mk_plain(ui->scr);
    lv_obj_set_size(nav, SCREEN_W, H_NAV);
    lv_obj_align(nav, LV_ALIGN_BOTTOM_LEFT, 0, 0);
    set_bg(nav, C_BG, LV_OPA_COVER);
    lv_obj_set_style_border_side(nav, LV_BORDER_SIDE_TOP, 0);
    lv_obj_set_style_border_width(nav, 2, 0);
    lv_obj_set_style_border_color(nav, col(C_DIVIDER), 0);
    lv_obj_set_style_pad_hor(nav, DP(4), 0);
    flex_row(nav);
    lv_obj_set_flex_align(nav, LV_FLEX_ALIGN_SPACE_EVENLY, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);

    for (int i = 0; i < NAV_COUNT; i++) {
        lv_obj_t *btn = lv_btn_create(nav);
        ui->nav_btn[i] = btn;
        lv_obj_set_height(btn, H_NAV - 8);
        lv_obj_set_flex_grow(btn, 1);
        lv_obj_set_style_bg_opa(btn, LV_OPA_TRANSP, 0);
        lv_obj_set_style_shadow_width(btn, 0, 0);
        lv_obj_set_style_border_width(btn, 0, 0);
        lv_obj_set_style_pad_all(btn, 0, 0);
        flex_col(btn);
        lv_obj_set_flex_align(btn, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER,
                              LV_FLEX_ALIGN_CENTER);
        lv_obj_set_style_pad_row(btn, DP(2), 0);

        ui->nav_pill[i] = mk_circle(btn, 0, 0);
        lv_obj_set_size(ui->nav_pill[i], DP(64), DP(32));
        set_radius(ui->nav_pill[i], LV_RADIUS_CIRCLE);
        ui->nav_icon[i] = mk_label(ui->nav_pill[i], icons[i], F_ICON, C_TEXT_2);
        ui->nav_text[i] = mk_label(btn, labels[i], F_CAP, C_TEXT_2);

        lv_obj_set_user_data(btn, (void *)(intptr_t)i);
        lv_obj_add_event_cb(btn, nav_cb, LV_EVENT_CLICKED, ui);
    }
}

/* ---- page 0: diagnostics ---------------------------------------------- */

/* The network card and the settings entry open the Wi-Fi sub-page (R18). */
static void wifi_page_open_cb(lv_event_t *e)
{
    ui_t *ui = (ui_t *)lv_event_get_user_data(e);
    if (!ui)
        return;
    ui_set_screen(ui, NETREC_SCREEN_WIFI);
    backend_action(ui->be, ui->st, NETREC_ACT_WIFI_STATUS, NULL);
    ui_refresh(ui);
}

/* A Material list row that behaves like a button (leading circle already
 * added by the caller); used for the clickable network summary. */
static lv_obj_t *mk_tap_row(lv_obj_t *parent, int h)
{
    lv_obj_t *row = lv_btn_create(parent);
    lv_obj_set_width(row, lv_pct(100));
    lv_obj_set_height(row, h);
    set_bg(row, C_SURFACE, LV_OPA_COVER);
    set_radius(row, R_ROW);
    lv_obj_set_style_border_width(row, 0, 0);
    lv_obj_set_style_shadow_width(row, 0, 0);
    lv_obj_set_style_pad_hor(row, DP(12), 0);
    lv_obj_set_style_pad_ver(row, 0, 0);
    lv_obj_set_flex_flow(row, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(row, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(row, DP(8), 0);
    return row;
}

static void build_diagnostics(ui_t *ui)
{
    ui_page_t *pg = mk_page(ui, NETREC_SCREEN_STATUS, S_STATUS_TITLE,
                            S_STATUS_SUB, 1);
    pg->head_btn = mk_icon_button(pg->header, ICON_REFRESH);
    ui_bind(ui, pg->head_btn, NETREC_ACT_REFRESH, NULL);

    /* device card */
    lv_obj_t *card = mk_card(pg->content);
    card_head(card, ICON_MEMORY, S_CARD_DEVICE);
    ui->diag_kernel = mk_kv(card, S_LBL_KERNEL, 1, DP(32));
    ui->diag_mode = mk_kv(card, S_LBL_MODE, 1, DP(32));
    ui->diag_target = mk_kv(card, S_LBL_TARGET, 0, DP(32));

    /* network card: the connection summary row is tappable -> Wi-Fi page */
    card = mk_card(pg->content);
    card_head(card, ICON_WIFI, S_CARD_NETWORK);
    lv_obj_t *row = mk_tap_row(card, DP(52));
    ui->net_circle = mk_circle(row, DP(40), C_SURFACE_2);
    ui->net_icon = mk_label(ui->net_circle, ICON_WIFI, F_ICON, C_TEXT_2);
    lv_obj_t *mid = mk_plain(row);
    lv_obj_set_size(mid, LV_SIZE_CONTENT, LV_SIZE_CONTENT);
    lv_obj_set_flex_grow(mid, 1);
    flex_col(mid);
    ui->net_ssid = mk_label(mid, "--", F_BODY_B, C_TEXT);
    lv_label_set_long_mode(ui->net_ssid, LV_LABEL_LONG_DOT);
    lv_obj_set_width(ui->net_ssid, lv_pct(100));
    ui->net_meta = mk_label(mid, "--", F_CAP, C_TEXT_2);
    lv_label_set_long_mode(ui->net_meta, LV_LABEL_LONG_DOT);
    lv_obj_set_width(ui->net_meta, lv_pct(100));
    ui->net_pill = mk_pill(row, S_WIFI_UNKNOWN, C_SURFACE_2, C_TEXT_2);
    mk_label(row, ICON_CHEVRON, F_ICON, C_TEXT_3);
    lv_obj_add_event_cb(row, wifi_page_open_cb, LV_EVENT_CLICKED, ui);
    lv_obj_set_style_pad_bottom(card, PAD, 0);
    ui->net_ip = mk_kv(card, S_LBL_IP, 1, DP(32));
    ui->net_gw = mk_kv(card, S_LBL_GATEWAY, 0, DP(32));

    /* services card */
    card = mk_card(pg->content);
    card_head(card, ICON_TERMINAL, S_CARD_SERVICES);
    ui->svc_ssh = mk_kv_icon(card, ICON_TERMINAL, "SSH", 1, DP(32));
    ui->svc_adb = mk_kv_icon(card, ICON_ADB, "ADB", 0, DP(32));

    /* log card (fills the rest of the viewport) */
    card = mk_card(pg->content);
    lv_obj_set_flex_grow(card, 1);
    card_head(card, ICON_DESCRIPTION, S_CARD_LOG);
    lv_obj_t *box = mk_scroll_box(card, C_CODE_BG, DP(10), DP(10));
    lv_obj_set_flex_grow(box, 1);
    ui->diag_log = mk_log_label(box);

    /* quick actions */
    lv_obj_t *ar = pg->action_row[0];
    lv_obj_clear_flag(ar, LV_OBJ_FLAG_HIDDEN);
    ui->btn_reconnect = mk_button(ar, ICON_WIFI, S_BTN_RECONNECT,
                                  BTN_FILLED, DP(160), 0);
    ui->btn_ssh = mk_button(ar, ICON_TERMINAL, S_BTN_START_SSH, BTN_TONAL,
                            DP(150), 0);
    ui->btn_adb = mk_button(ar, ICON_ADB, S_BTN_START_ADB, BTN_TONAL,
                            DP(150), 0);
    ui_bind(ui, ui->btn_reconnect, NETREC_ACT_WIFI_RECONNECT, NULL);
    ui_bind(ui, ui->btn_ssh, NETREC_ACT_SSH_START, NULL);
    ui_bind(ui, ui->btn_adb, NETREC_ACT_ADB_START, NULL);
}

/* ---- page 1: images ---------------------------------------------------- */

static void img_row_cb(lv_event_t *e)
{
    ui_t *ui = (ui_t *)lv_event_get_user_data(e);
    int i = (int)(intptr_t)lv_obj_get_user_data(lv_event_get_target(e));
    if (!ui || !ui->st || i < 0 || i >= ui->st->image_count)
        return;
    backend_action(ui->be, ui->st, NETREC_ACT_SELECT_IMAGE,
                   ui->st->images[i].path);
    ui_after_action(ui, NETREC_ACT_SELECT_IMAGE);
}

static void build_images(ui_t *ui)
{
    ui_page_t *pg = mk_page(ui, NETREC_SCREEN_IMAGES, S_IMAGES_TITLE,
                            S_IMAGES_SUB, 1);

    /* summary card: count + directory + rescan */
    lv_obj_t *card = mk_card(pg->content);
    lv_obj_t *row = mk_row(card, DP(48), 0);
    lv_obj_t *mid = mk_plain(row);
    lv_obj_set_size(mid, LV_SIZE_CONTENT, LV_SIZE_CONTENT);
    lv_obj_set_flex_grow(mid, 1);
    flex_col(mid);
    ui->img_count = mk_label(mid, S_IMAGES_EMPTY, F_HEAD, C_TEXT);
    ui->img_dir = mk_label(mid, S_DASH, F_CAP, C_TEXT_2);
    lv_label_set_long_mode(ui->img_dir, LV_LABEL_LONG_DOT);
    lv_obj_set_width(ui->img_dir, lv_pct(100));
    lv_obj_t *rescan = mk_button(row, ICON_REFRESH, S_BTN_RESCAN, BTN_TONAL,
                                 DP(150), DP(36));
    ui_bind(ui, rescan, NETREC_ACT_RESCAN, NULL);

    /* image list */
    ui->img_list = lv_obj_create(pg->content);
    lv_obj_remove_style_all(ui->img_list);
    lv_obj_set_width(ui->img_list, lv_pct(100));
    lv_obj_set_flex_grow(ui->img_list, 1);
    flex_col(ui->img_list);
    lv_obj_set_style_pad_row(ui->img_list, DP(8), 0);
    lv_obj_add_flag(ui->img_list, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scroll_dir(ui->img_list, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(ui->img_list, LV_SCROLLBAR_MODE_OFF);

    /* action bar: selection summary + next */
    lv_obj_t *ar = pg->action_row[0];
    lv_obj_clear_flag(ar, LV_OBJ_FLAG_HIDDEN);
    ui->img_sel = mk_label(ar, S_NOT_SELECTED, F_BODY, C_TEXT_2);
    lv_obj_set_flex_grow(ui->img_sel, 1);
    lv_label_set_long_mode(ui->img_sel, LV_LABEL_LONG_DOT);
    ui->btn_next = mk_button(ar, ICON_DOWNLOAD, S_BTN_NEXT_FLASH, BTN_FILLED,
                             DP(180), 0);
    ui_bind(ui, ui->btn_next, NETREC_ACT_FLASH_ARM, NULL);
}

/* pin a usage hint at the bottom of a short image list */
static void images_add_hint(ui_t *ui)
{
    lv_obj_t *spacer = mk_plain(ui->img_list);
    lv_obj_set_flex_grow(spacer, 1);
    lv_obj_t *card = mk_card(ui->img_list);
    card_head(card, ICON_INFO, S_IMAGES_HINT_TITLE);
    lv_obj_t *t = mk_label(card, S_IMAGES_HINT, F_CAP, C_TEXT_2);
    lv_label_set_long_mode(t, LV_LABEL_LONG_WRAP);
    lv_obj_set_width(t, lv_pct(100));
}

static void rebuild_images(ui_t *ui)
{
    const netrec_state_t *st = ui->st;
    lv_obj_clean(ui->img_list);

    if (st->image_count == 0) {
        lv_obj_t *empty = mk_label(ui->img_list, S_IMAGES_EMPTY, F_BODY_B,
                                   C_TEXT_2);
        lv_obj_set_style_pad_top(empty, DP(48), 0);
        lv_obj_t *hint = mk_label(ui->img_list, S_IMAGES_EMPTY2, F_CAP,
                                  C_TEXT_3);
        (void)hint;
        images_add_hint(ui);
        return;
    }

    for (int i = 0; i < st->image_count; i++) {
        const netrec_image_t *im = &st->images[i];
        int selected = (i == st->image_selected);
        char sub[256];
        char size_str[32];

        netrec_fmt_size(im->size, size_str, sizeof(size_str));
        if (im->md5_known)
            snprintf(sub, sizeof(sub), S_SIZE_MD5, size_str, im->md5);
        else
            snprintf(sub, sizeof(sub), S_SIZE_MD5, size_str, S_MD5_UNKNOWN);

        ui_listrow_t lr = mk_listrow(ui->img_list, ICON_SDCARD, DP(70),
                                     selected ? C_PRIMARY_BG : C_SURFACE_2,
                                     selected ? C_PRIMARY_L : C_TEXT_2);
        set_text(lr.title, im->name);
        set_text(lr.sub, sub);
        if (selected) {
            set_bg(lr.row, C_SURFACE_2, LV_OPA_COVER);
            lv_obj_set_style_border_width(lr.row, 2, 0);
            lv_obj_set_style_border_color(lr.row, col(C_PRIMARY), 0);
            mk_pill(lr.row, S_SELECTED, C_GREEN_BG, C_GREEN_L);
        } else {
            mk_label(lr.row, ICON_CHEVRON, F_ICON, C_TEXT_3);
        }
        lv_obj_set_user_data(lr.row, (void *)(intptr_t)i);
        lv_obj_add_event_cb(lr.row, img_row_cb, LV_EVENT_CLICKED, ui);
    }
    images_add_hint(ui);
}

/* ---- page 2: flash ----------------------------------------------------- */

static void ack_cb(lv_event_t *e)
{
    ui_t *ui = (ui_t *)lv_event_get_user_data(e);
    if (!ui)
        return;
    ui->flash_ack = !ui->flash_ack;
    ui_refresh(ui);
}

static void build_flash_confirm(ui_t *ui, lv_obj_t *parent)
{
    /* destructive warning banner */
    lv_obj_t *warn = lv_obj_create(parent);
    lv_obj_clear_flag(warn, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_width(warn, lv_pct(100));
    lv_obj_set_height(warn, LV_SIZE_CONTENT);
    set_bg(warn, C_RED_BG, LV_OPA_COVER);
    set_radius(warn, DP(12));
    lv_obj_set_style_border_width(warn, 0, 0);
    lv_obj_set_style_pad_all(warn, DP(12), 0);
    lv_obj_set_flex_flow(warn, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(warn, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(warn, DP(8), 0);
    mk_label(warn, ICON_WARNING, F_ICON, C_RED_L);
    lv_obj_t *wl = mk_label(warn, S_FLASH_WARN, F_BODY, C_RED_L);
    lv_label_set_long_mode(wl, LV_LABEL_LONG_WRAP);
    lv_obj_set_flex_grow(wl, 1);

    /* what will be written + the exact command */
    lv_obj_t *card = mk_card(parent);
    card_head(card, ICON_DESCRIPTION, S_FLASH_INFO);
    ui->fl_img = mk_kv(card, S_FLASH_IMAGE, 1, DP(30));
    ui->fl_size = mk_kv(card, S_LBL_SIZE, 1, DP(30));
    ui->fl_md5 = mk_kv(card, S_MD5, 1, DP(30));
    ui->fl_part = mk_kv(card, S_FLASH_PART, 1, DP(30));
    ui->fl_dev = mk_kv(card, S_FLASH_DEV, 1, DP(30));
    ui->fl_mode = mk_kv(card, S_FLASH_MODE, 0, DP(30));
    lv_obj_t *cmd_title = mk_label(card, S_FLASH_CMD, F_CAP, C_TEXT_3);
    lv_obj_set_style_pad_top(cmd_title, DP(6), 0);
    lv_obj_t *box = mk_scroll_box(card, C_CODE_BG, DP(10), DP(10));
    lv_obj_set_height(box, DP(84));
    ui->fl_cmd = mk_label(box, S_DASH, F_CAP, C_LOG_TEXT);
    lv_obj_set_width(ui->fl_cmd, lv_pct(100));
    lv_label_set_long_mode(ui->fl_cmd, LV_LABEL_LONG_WRAP);

    /* acknowledgement toggle */
    lv_obj_t *ack = lv_btn_create(parent);
    ui->fl_ack_row = ack;
    lv_obj_set_width(ack, lv_pct(100));
    lv_obj_set_height(ack, DP(52));
    set_bg(ack, C_SURFACE, LV_OPA_COVER);
    set_radius(ack, R_ROW);
    lv_obj_set_style_shadow_width(ack, 0, 0);
    lv_obj_set_style_border_width(ack, 0, 0);
    lv_obj_set_style_pad_hor(ack, DP(12), 0);
    lv_obj_set_flex_flow(ack, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(ack, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(ack, DP(8), 0);
    ui->fl_ack_icon = mk_label(ack, ICON_UNCHECKED, F_ICON, C_TEXT_2);
    lv_obj_t *ack_col = mk_plain(ack);
    lv_obj_set_size(ack_col, LV_SIZE_CONTENT, LV_SIZE_CONTENT);
    lv_obj_set_flex_grow(ack_col, 1);
    flex_col(ack_col);
    ui->fl_ack_title = mk_label(ack_col, S_FLASH_ACK, F_BODY_B, C_TEXT);
    ui->fl_ack_hint = mk_label(ack_col, S_FLASH_ACK_HINT, F_CAP, C_TEXT_2);
    lv_obj_add_event_cb(ack, ack_cb, LV_EVENT_CLICKED, ui);

    /* write pipeline, so the page carries the whole story */
    card = mk_card(parent);
    card_head(card, ICON_SYNC, S_FLASH_STEPS);
    const char *steps[3] = { S_FLASH_STEP1, S_FLASH_STEP2, S_FLASH_STEP3 };
    for (int i = 0; i < 3; i++) {
        lv_obj_t *row = mk_row(card, DP(28), i < 2);
        lv_obj_t *num = mk_circle(row, DP(24), C_PRIMARY_BG);
        char nb[4];
        snprintf(nb, sizeof(nb), "%d", i + 1);
        mk_label(num, nb, F_BODY_B, C_PRIMARY_L);
        lv_obj_t *t = mk_label(row, steps[i], F_BODY, C_TEXT_2);
        lv_obj_set_flex_grow(t, 1);
        lv_label_set_long_mode(t, LV_LABEL_LONG_DOT);
    }
}

static void build_flash_running(ui_t *ui, lv_obj_t *parent)
{
    /* circular progress hero */
    lv_obj_t *hero = mk_plain(parent);
    lv_obj_set_width(hero, lv_pct(100));
    lv_obj_set_height(hero, LV_SIZE_CONTENT);
    flex_col(hero);
    lv_obj_set_flex_align(hero, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_row(hero, DP(6), 0);

    lv_obj_t *arc_box = mk_plain(hero);
    lv_obj_set_size(arc_box, lv_pct(100), DP(180));
    ui->fl_arc = lv_arc_create(arc_box);
    lv_obj_set_size(ui->fl_arc, DP(180), DP(180));
    lv_obj_align(ui->fl_arc, LV_ALIGN_CENTER, 0, 0);
    lv_arc_set_rotation(ui->fl_arc, 270);
    lv_arc_set_bg_angles(ui->fl_arc, 0, 360);
    lv_arc_set_range(ui->fl_arc, 0, 100);
    lv_arc_set_value(ui->fl_arc, 0);
    lv_obj_remove_style(ui->fl_arc, NULL, LV_PART_KNOB);
    lv_obj_set_style_arc_width(ui->fl_arc, DP(10), LV_PART_MAIN);
    lv_obj_set_style_arc_color(ui->fl_arc, col(C_SURFACE_3), LV_PART_MAIN);
    lv_obj_set_style_arc_rounded(ui->fl_arc, true, LV_PART_MAIN);
    lv_obj_set_style_arc_width(ui->fl_arc, DP(10), LV_PART_INDICATOR);
    lv_obj_set_style_arc_color(ui->fl_arc, col(C_PRIMARY_L), LV_PART_INDICATOR);
    lv_obj_set_style_arc_rounded(ui->fl_arc, true, LV_PART_INDICATOR);
    lv_obj_set_style_bg_opa(ui->fl_arc, LV_OPA_TRANSP, LV_PART_KNOB);
    lv_obj_set_style_pad_all(ui->fl_arc, 0, LV_PART_KNOB);
    ui->fl_pct = mk_label(arc_box, "0%", F_NUM, C_TEXT);
    lv_obj_align(ui->fl_pct, LV_ALIGN_CENTER, 0, 0);
    ui->fl_state = mk_label(hero, S_FLASH_RUNNING, F_BODY, C_TEXT_2);
    lv_obj_set_width(ui->fl_state, lv_pct(100));
    lv_obj_set_style_text_align(ui->fl_state, LV_TEXT_ALIGN_CENTER, 0);

    /* stats */
    lv_obj_t *card = mk_card(parent);
    card_head(card, ICON_SYNC, S_FLASH_PROGRESS);
    ui->fl_written = mk_kv(card, S_FLASH_WRITTEN, 1, DP(32));
    ui->fl_speed = mk_kv(card, S_FLASH_SPEED, 1, DP(32));
    ui->fl_eta = mk_kv(card, S_FLASH_ETA, 0, DP(32));

    /* log */
    card = mk_card(parent);
    lv_obj_set_flex_grow(card, 1);
    card_head(card, ICON_DESCRIPTION, S_CARD_LOG);
    lv_obj_t *box = mk_scroll_box(card, C_CODE_BG, DP(10), DP(10));
    lv_obj_set_flex_grow(box, 1);
    ui->fl_runlog = mk_log_label(box);
}

static void build_flash_result(ui_t *ui, lv_obj_t *parent)
{
    lv_obj_t *hero = mk_plain(parent);
    lv_obj_set_width(hero, lv_pct(100));
    lv_obj_set_height(hero, LV_SIZE_CONTENT);
    flex_col(hero);
    lv_obj_set_flex_align(hero, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_row(hero, DP(6), 0);
    lv_obj_set_style_pad_ver(hero, DP(4), 0);
    ui->fl_res_circle = mk_circle(hero, DP(66), C_GREEN_BG);
    ui->fl_res_icon = mk_label(ui->fl_res_circle, ICON_CHECK_CIRCLE, F_ICON_XL,
                               C_GREEN_L);
    ui->fl_res_msg = mk_label(hero, S_DASH, F_BODY, C_TEXT_2);
    lv_label_set_long_mode(ui->fl_res_msg, LV_LABEL_LONG_WRAP);
    lv_obj_set_style_text_align(ui->fl_res_msg, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_set_width(ui->fl_res_msg, lv_pct(100));

    lv_obj_t *card = mk_card(parent);
    card_head(card, ICON_SAVE, S_FLASH_INFO);
    ui->fl_res_written = mk_kv(card, S_FLASH_WRITTEN, 1, 0);
    ui->fl_res_speed = mk_kv(card, S_FLASH_SPEED, 1, 0);
    ui->fl_res_target = mk_kv(card, S_FLASH_TARGET, 0, 0);

    card = mk_card(parent);
    lv_obj_set_flex_grow(card, 1);
    card_head(card, ICON_DESCRIPTION, S_CARD_LOG);
    lv_obj_t *box = mk_scroll_box(card, C_CODE_BG, DP(10), DP(10));
    lv_obj_set_flex_grow(box, 1);
    ui->fl_res_log = mk_log_label(box);
}

static void build_flash(ui_t *ui)
{
    ui_page_t *pg = mk_page(ui, NETREC_SCREEN_FLASH, S_FLASH_CONFIRM,
                            S_FLASH_SUB, 1);

    ui->fl_confirm = mk_plain(pg->content);
    lv_obj_set_width(ui->fl_confirm, lv_pct(100));
    lv_obj_set_height(ui->fl_confirm, LV_SIZE_CONTENT);
    flex_col(ui->fl_confirm);
    lv_obj_set_style_pad_row(ui->fl_confirm, GAP, 0);

    ui->fl_running = mk_plain(pg->content);
    lv_obj_set_width(ui->fl_running, lv_pct(100));
    lv_obj_set_flex_grow(ui->fl_running, 1);
    flex_col(ui->fl_running);
    lv_obj_set_style_pad_row(ui->fl_running, GAP, 0);

    ui->fl_result = mk_plain(pg->content);
    lv_obj_set_width(ui->fl_result, lv_pct(100));
    lv_obj_set_flex_grow(ui->fl_result, 1);
    flex_col(ui->fl_result);
    lv_obj_set_style_pad_row(ui->fl_result, GAP, 0);

    build_flash_confirm(ui, ui->fl_confirm);
    build_flash_running(ui, ui->fl_running);
    build_flash_result(ui, ui->fl_result);

    /* confirm actions */
    lv_obj_t *ar = pg->action_row[0];
    ui->btn_flash_cancel = mk_button(ar, NULL, S_BTN_CANCEL, BTN_OUTLINED,
                                     DP(150), 0);
    ui->btn_flash_start = mk_button(ar, ICON_DOWNLOAD, S_BTN_START, BTN_FILLED,
                                    0, 0);
    lv_obj_set_flex_grow(ui->btn_flash_start, 1);
    ui_bind(ui, ui->btn_flash_cancel, NETREC_ACT_FLASH_DISMISS, NULL);
    ui_bind(ui, ui->btn_flash_start, NETREC_ACT_FLASH_START, NULL);

    /* running actions */
    ar = pg->action_row[1];
    ui->btn_flash_abort = mk_button(ar, ICON_CLOSE, S_BTN_ABORT, BTN_DANGER,
                                    DP(170), 0);
    ui_bind(ui, ui->btn_flash_abort, NETREC_ACT_FLASH_CANCEL, NULL);

    /* result actions */
    ar = pg->action_row[2];
    ui->btn_res_back = mk_button(ar, ICON_BACK, S_BTN_BACK, BTN_OUTLINED,
                                 DP(150), 0);
    ui->btn_res_reboot = mk_button(ar, ICON_POWER, S_BTN_REBOOT, BTN_FILLED, 0, 0);
    lv_obj_set_flex_grow(ui->btn_res_reboot, 1);
    ui_bind(ui, ui->btn_res_back, NETREC_ACT_FLASH_DISMISS, NULL);
    ui_bind(ui, ui->btn_res_reboot, NETREC_ACT_REBOOT_RECOVERY, NULL);
}

/* ---- page 3: restore --------------------------------------------------- */

static void build_restore(ui_t *ui)
{
    ui_page_t *pg = mk_page(ui, NETREC_SCREEN_RESTORE, S_REST_TITLE,
                            S_REST_SUB, 0);

    /* current state */
    lv_obj_t *card = mk_card(pg->content);
    card_head(card, ICON_RESTORE, S_REST_STATE);
    ui->rs_env = mk_kv(card, S_REST_KEY_ENV, 1, 0);
    ui->rs_boot = mk_kv(card, S_REST_KEY_BOOT, 0, 0);

    /* backup */
    card = mk_card(pg->content);
    card_head(card, ICON_BACKUP, S_REST_BACKUP);
    lv_obj_t *row = mk_row(card, DP(52), 1);
    lv_obj_t *circle = mk_circle(row, DP(40), C_PRIMARY_BG);
    mk_label(circle, ICON_BACKUP, F_ICON, C_PRIMARY_L);
    lv_obj_t *mid = mk_plain(row);
    lv_obj_set_size(mid, LV_SIZE_CONTENT, LV_SIZE_CONTENT);
    lv_obj_set_flex_grow(mid, 1);
    flex_col(mid);
    ui->rs_backup_name = mk_label(mid, S_NONE, F_BODY_B, C_TEXT);
    lv_label_set_long_mode(ui->rs_backup_name, LV_LABEL_LONG_DOT);
    lv_obj_set_width(ui->rs_backup_name, lv_pct(100));
    ui->rs_backup_sub = mk_label(mid, S_DASH, F_CAP, C_TEXT_2);
    ui->rs_backup_pill = mk_pill(row, S_REST_UNAVAIL, C_SURFACE_2, C_TEXT_2);
    ui->rs_msg = mk_label(card, S_REST_MSG_IDLE, F_CAP, C_TEXT_2);
    lv_label_set_long_mode(ui->rs_msg, LV_LABEL_LONG_WRAP);
    lv_obj_set_width(ui->rs_msg, lv_pct(100));
    lv_obj_set_style_pad_top(ui->rs_msg, DP(4), 0);

    /* actions */
    card = mk_card(pg->content);
    card_head(card, ICON_POWER, S_REST_ACTION);
    lv_obj_set_style_pad_row(card, DP(6), 0);

    ui_listrow_t lr = mk_listrow(card, ICON_DELETE, DP(64), C_RED_BG, C_RED_L);
    ui->rs_btn_rollback = lr.row;
    set_text(lr.title, S_BTN_ROLLBACK);
    set_text(lr.sub, S_REST_ROLLBACK_SUB);
    mk_label(lr.row, ICON_CHEVRON, F_ICON, C_TEXT_3);
    ui_bind(ui, lr.row, NETREC_ACT_ROLLBACK_START, NULL);

    lr = mk_listrow(card, ICON_POWER, DP(64), C_GREEN_BG, C_GREEN_L);
    ui->rs_btn_sys = lr.row;
    set_text(lr.title, S_BTN_REBOOT_SYS);
    set_text(lr.sub, S_REST_SYSTEM_SUB);
    mk_label(lr.row, ICON_CHEVRON, F_ICON, C_TEXT_3);
    ui_bind(ui, lr.row, NETREC_ACT_REBOOT_SYSTEM, NULL);

    lr = mk_listrow(card, ICON_RESTART, DP(64), C_YELLOW_BG, C_YELLOW_L);
    ui->rs_btn_rec = lr.row;
    set_text(lr.title, S_BTN_REBOOT_REC);
    set_text(lr.sub, S_REST_REC_SUB);
    mk_label(lr.row, ICON_CHEVRON, F_ICON, C_TEXT_3);
    ui_bind(ui, lr.row, NETREC_ACT_REBOOT_RECOVERY, NULL);

    /* tips */
    card = mk_card(pg->content);
    card_head(card, ICON_INFO, S_REST_TIPS);
    const char *tips[3] = { S_REST_TIP1, S_REST_TIP2, S_REST_TIP3 };
    for (int i = 0; i < 3; i++) {
        lv_obj_t *line = mk_plain(card);
        lv_obj_set_width(line, lv_pct(100));
        lv_obj_set_height(line, LV_SIZE_CONTENT);
        lv_obj_set_style_pad_column(line, DP(4), 0);
        lv_obj_set_flex_flow(line, LV_FLEX_FLOW_ROW);
        lv_obj_set_flex_align(line, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_START,
                              LV_FLEX_ALIGN_START);
        mk_label(line, "·", F_CAP, C_TEXT_3);
        lv_obj_t *t = mk_label(line, tips[i], F_CAP, C_TEXT_2);
        lv_obj_set_flex_grow(t, 1);
        lv_label_set_long_mode(t, LV_LABEL_LONG_WRAP);
    }
}

/* ---- page 4: settings -------------------------------------------------- */

static void build_settings(ui_t *ui)
{
    ui_page_t *pg = mk_page(ui, NETREC_SCREEN_SETTINGS, S_SET_TITLE,
                            S_SET_SUB, 0);
    const int rh = DP(32);

    /* environment + build */
    lv_obj_t *card = mk_card(pg->content);
    card_head(card, ICON_PHONE, S_SET_ENV);
    ui->set_device = mk_kv(card, S_SET_DEVICE, 1, rh);
    ui->set_kernel = mk_kv(card, S_SET_KERNEL, 1, rh);
    ui->set_curip = mk_kv(card, S_SET_CURIP, 1, rh);
    ui->set_backend = mk_kv(card, S_SET_BACKEND, 1, rh);
    ui->set_display = mk_kv(card, S_SET_DISPLAY, 1, rh);
    ui->set_version = mk_kv(card, S_SET_VERSION, 0, rh);

    /* network configuration */
    card = mk_card(pg->content);
    card_head(card, ICON_WIFI, S_SET_NETWORK);
    ui->set_ssid = mk_kv(card, S_SET_SSID, 1, rh);
    ui->set_ip = mk_kv(card, S_SET_IP, 1, rh);
    ui->set_gw = mk_kv(card, S_SET_GW, 1, rh);
    ui->set_ssh = mk_kv(card, S_SET_SSH, 1, rh);
    ui->set_adb = mk_kv(card, S_SET_ADB, 0, rh);
    {
        /* second entry point to the Wi-Fi page (R18) */
        ui_listrow_t lr = mk_listrow(card, ICON_WIFI, DP(64), C_PRIMARY_BG,
                                     C_PRIMARY_L);
        ui->set_wifi_row = lr.row;
        set_text(lr.title, S_SET_WIFI);
        set_text(lr.sub, S_SET_WIFI_SUB);
        mk_label(lr.row, ICON_CHEVRON, F_ICON, C_TEXT_3);
        lv_obj_add_event_cb(lr.row, wifi_page_open_cb, LV_EVENT_CLICKED, ui);
    }

    /* paths */
    card = mk_card(pg->content);
    card_head(card, ICON_FOLDER, S_SET_PATHS);
    ui->set_imgdir = mk_kv(card, S_SET_IMG_DIR, 1, rh);
    ui->set_scripts = mk_kv(card, S_SET_SCRIPTS, 1, rh);
    ui->set_log = mk_kv(card, S_SET_LOG, 1, rh);
    ui->set_conf = mk_kv(card, S_SET_CONF, 0, rh);

    lv_obj_t *note = mk_label(pg->content, S_SET_READONLY, F_CAP, C_TEXT_3);
    lv_label_set_long_mode(note, LV_LABEL_LONG_WRAP);
    lv_obj_set_width(note, lv_pct(100));
    lv_obj_set_style_pad_top(note, DP(4), 0);
    lv_obj_set_style_text_align(note, LV_TEXT_ALIGN_CENTER, 0);
}

/* ---- page 5: Wi-Fi (R18, sub-page of diagnostics) ----------------------- */

static uint32_t signal_color(int pct)
{
    if (pct >= 70)
        return C_GREEN_L;
    if (pct >= 40)
        return C_YELLOW_L;
    return C_RED_L;
}

/* Four ascending bars (Material signal strength), coloured by quality. */
static lv_obj_t *mk_signal_bars(lv_obj_t *parent, int pct)
{
    lv_obj_t *wrap = mk_plain(parent);
    lv_obj_set_size(wrap, DP(34), DP(20));
    for (int i = 0; i < 4; i++) {
        lv_obj_t *bar = mk_plain(wrap);
        int lit = (pct >= (i + 1) * 20);
        lv_obj_set_size(bar, DP(5), DP(5 + i * 4));
        lv_obj_align(bar, LV_ALIGN_BOTTOM_LEFT, DP(1 + i * 8), 0);
        set_radius(bar, DP(2));
        set_bg(bar, lit ? signal_color(pct) : C_SURFACE_3, LV_OPA_COVER);
    }
    return wrap;
}

static void ap_row_cb(lv_event_t *e)
{
    ui_t *ui = (ui_t *)lv_event_get_user_data(e);
    netrec_state_t *st;
    const netrec_ap_t *ap;
    int i;
    if (!ui || !ui->st)
        return;
    st = ui->st;
    i = (int)(intptr_t)lv_obj_get_user_data(lv_event_get_target(e));
    if (i < 0 || i >= st->wifi_ap_count)
        return;
    ap = &st->wifi_aps[i];
    if (ap->connected || st->wifi_connecting)
        return;
    netrec_strcpy(ui->wf_target_ssid, sizeof(ui->wf_target_ssid), ap->ssid);
    netrec_strcpy(ui->wf_target_sec, sizeof(ui->wf_target_sec), ap->security);
    ui->wf_psk[0] = '\0';
    if (sec_is_open(ap->security))
        dlg_open_confirm(ui, ap->ssid);
    else
        dlg_open_password(ui, ap->ssid, ap->security);
    ui_refresh(ui);
}

static void wf_scan_cb(lv_event_t *e)
{
    ui_t *ui = (ui_t *)lv_event_get_user_data(e);
    if (!ui || ui->st->wifi_scanning)
        return;
    backend_action(ui->be, ui->st, NETREC_ACT_WIFI_SCAN, NULL);
    ui_refresh(ui);
}

static void wf_refresh_cb(lv_event_t *e)
{
    ui_t *ui = (ui_t *)lv_event_get_user_data(e);
    if (!ui)
        return;
    backend_action(ui->be, ui->st, NETREC_ACT_WIFI_STATUS, NULL);
    ui_refresh(ui);
}

static void wf_disc_cb(lv_event_t *e)
{
    ui_t *ui = (ui_t *)lv_event_get_user_data(e);
    if (!ui)
        return;
    backend_action(ui->be, ui->st, NETREC_ACT_WIFI_DISCONNECT, NULL);
    ui_refresh(ui);
}

static void wf_back_cb(lv_event_t *e)
{
    ui_t *ui = (ui_t *)lv_event_get_user_data(e);
    if (ui)
        ui_set_screen(ui, NETREC_SCREEN_STATUS);
}

static void build_wifi(ui_t *ui)
{
    ui_page_t *pg = mk_page(ui, NETREC_SCREEN_WIFI, S_WIFI_TITLE,
                            S_WIFI_SUB, 1);
    /* the page itself is fixed; only the AP list scrolls */
    lv_obj_clear_flag(pg->content, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_style_pad_row(pg->content, DP(8), 0);

    pg->head_btn = mk_icon_button(pg->header, ICON_REFRESH);
    lv_obj_add_event_cb(pg->head_btn, wf_refresh_cb, LV_EVENT_CLICKED, ui);

    /* 1) current connection card */
    lv_obj_t *card = mk_card(pg->content);
    lv_obj_set_style_pad_all(card, DP(12), 0);
    lv_obj_set_style_pad_row(card, 0, 0);
    lv_obj_t *row = mk_row(card, DP(44), 1);
    ui->wf_circle = mk_circle(row, DP(40), C_SURFACE_2);
    ui->wf_icon = mk_label(ui->wf_circle, ICON_WIFI_OFF, F_ICON, C_TEXT_2);
    lv_obj_t *mid = mk_plain(row);
    lv_obj_set_size(mid, LV_SIZE_CONTENT, LV_SIZE_CONTENT);
    lv_obj_set_flex_grow(mid, 1);
    flex_col(mid);
    ui->wf_ssid = mk_label(mid, S_WIFI_NOT_CONN, F_BODY_B, C_TEXT);
    lv_label_set_long_mode(ui->wf_ssid, LV_LABEL_LONG_DOT);
    lv_obj_set_width(ui->wf_ssid, lv_pct(100));
    ui->wf_meta = mk_label(mid, S_WIFI_HINT_NONE, F_CAP, C_TEXT_2);
    lv_label_set_long_mode(ui->wf_meta, LV_LABEL_LONG_DOT);
    lv_obj_set_width(ui->wf_meta, lv_pct(100));
    ui->wf_pill = mk_pill(row, S_WIFI_NOT_CONN, C_SURFACE_2, C_TEXT_2);
    ui->wf_ip = mk_kv(card, S_WIFI_IP, 0, DP(28));
    ui->wf_gw = mk_kv(card, S_WIFI_GW, 0, DP(28));
    ui->wf_hint = mk_label(card, S_WIFI_HINT_NONE, F_CAP, C_TEXT_3);
    lv_label_set_long_mode(ui->wf_hint, LV_LABEL_LONG_WRAP);
    lv_obj_set_width(ui->wf_hint, lv_pct(100));

    /* 2) scan status line (spinner while scanning) */
    lv_obj_t *srow = mk_plain(pg->content);
    lv_obj_set_width(srow, lv_pct(100));
    lv_obj_set_height(srow, LV_SIZE_CONTENT);
    flex_row(srow);
    lv_obj_set_style_pad_column(srow, DP(6), 0);
    ui->wf_scan_spinner = lv_spinner_create(srow, 1000, 60);
    lv_obj_set_size(ui->wf_scan_spinner, DP(16), DP(16));
    lv_obj_set_style_arc_width(ui->wf_scan_spinner, 4, LV_PART_MAIN);
    lv_obj_set_style_arc_color(ui->wf_scan_spinner, col(C_SURFACE_3),
                               LV_PART_MAIN);
    lv_obj_set_style_arc_width(ui->wf_scan_spinner, 4, LV_PART_INDICATOR);
    lv_obj_set_style_arc_color(ui->wf_scan_spinner, col(C_PRIMARY_L),
                               LV_PART_INDICATOR);
    lv_obj_add_flag(ui->wf_scan_spinner, LV_OBJ_FLAG_HIDDEN);
    ui->wf_scan_state = mk_label(srow, S_WIFI_TAP_HINT, F_CAP, C_TEXT_2);
    lv_obj_set_flex_grow(ui->wf_scan_state, 1);
    lv_label_set_long_mode(ui->wf_scan_state, LV_LABEL_LONG_DOT);

    /* 3) the AP list (only this part scrolls) */
    ui->wf_list = lv_obj_create(pg->content);
    lv_obj_remove_style_all(ui->wf_list);
    lv_obj_set_width(ui->wf_list, lv_pct(100));
    lv_obj_set_flex_grow(ui->wf_list, 1);
    flex_col(ui->wf_list);
    lv_obj_set_style_pad_row(ui->wf_list, DP(6), 0);
    lv_obj_set_style_pad_bottom(ui->wf_list, DP(4), 0);
    lv_obj_add_flag(ui->wf_list, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scroll_dir(ui->wf_list, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(ui->wf_list, LV_SCROLLBAR_MODE_OFF);

    /* bottom action bar: back / scan (spinner while scanning) / disconnect */
    lv_obj_t *ar = pg->action_row[0];
    lv_obj_clear_flag(ar, LV_OBJ_FLAG_HIDDEN);
    lv_obj_t *back = mk_button(ar, ICON_CHEVRON_LEFT, S_BTN_BACK,
                               BTN_OUTLINED, DP(140), 0);
    lv_obj_add_event_cb(back, wf_back_cb, LV_EVENT_CLICKED, ui);

    ui->wf_btn_scan = lv_btn_create(ar);
    lv_obj_set_height(ui->wf_btn_scan, H_BTN);
    lv_obj_set_flex_grow(ui->wf_btn_scan, 1);
    set_radius(ui->wf_btn_scan, LV_RADIUS_CIRCLE);
    lv_obj_set_style_shadow_width(ui->wf_btn_scan, 0, 0);
    lv_obj_set_style_border_width(ui->wf_btn_scan, 0, 0);
    lv_obj_set_style_pad_hor(ui->wf_btn_scan, DP(8), 0);
    lv_obj_set_style_pad_ver(ui->wf_btn_scan, 0, 0);
    lv_obj_set_style_pad_column(ui->wf_btn_scan, DP(4), 0);
    lv_obj_set_flex_flow(ui->wf_btn_scan, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(ui->wf_btn_scan, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
    ui->wf_scan_spin = lv_spinner_create(ui->wf_btn_scan, 1000, 60);
    lv_obj_set_size(ui->wf_scan_spin, DP(22), DP(22));
    lv_obj_set_style_arc_width(ui->wf_scan_spin, 5, LV_PART_MAIN);
    lv_obj_set_style_arc_color(ui->wf_scan_spin, col(0x4D7BB8), LV_PART_MAIN);
    lv_obj_set_style_arc_width(ui->wf_scan_spin, 5, LV_PART_INDICATOR);
    lv_obj_set_style_arc_color(ui->wf_scan_spin, col(C_WHITE),
                               LV_PART_INDICATOR);
    lv_obj_add_flag(ui->wf_scan_spin, LV_OBJ_FLAG_HIDDEN);
    ui->wf_scan_icon = mk_label(ui->wf_btn_scan, ICON_SYNC, F_ICON, C_WHITE);
    ui->wf_scan_label = mk_label(ui->wf_btn_scan, S_WIFI_SCAN, F_BODY_B,
                                 C_WHITE);
    style_button(ui->wf_btn_scan, BTN_FILLED, 1);
    lv_obj_add_event_cb(ui->wf_btn_scan, wf_scan_cb, LV_EVENT_CLICKED, ui);

    ui->wf_btn_disc = mk_button(ar, ICON_CLOSE, S_BTN_DISCONNECT, BTN_DANGER,
                                DP(150), 0);
    lv_obj_add_event_cb(ui->wf_btn_disc, wf_disc_cb, LV_EVENT_CLICKED, ui);
}

/* ---- modal dialogs: password / open confirm / connecting / error -------- */

#define DLG_W DP(480)   /* 960 px panel on the 1080 px wide screen */

static void dlg_hide_all(ui_t *ui)
{
    if (!ui->dlg_scrim)
        return;
    lv_obj_add_flag(ui->dlg_scrim, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui->dlg_panel, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui->dlg_kb, LV_OBJ_FLAG_HIDDEN);
    ui->dlg_kind = DLG_NONE;
}

static void dlg_show_common(ui_t *ui, int kind, int with_keyboard)
{
    dlg_hide_all(ui);
    ui->dlg_kind = kind;
    lv_obj_clear_flag(ui->dlg_scrim, LV_OBJ_FLAG_HIDDEN);
    lv_obj_clear_flag(ui->dlg_panel, LV_OBJ_FLAG_HIDDEN);
    if (with_keyboard) {
        lv_obj_clear_flag(ui->dlg_kb, LV_OBJ_FLAG_HIDDEN);
        lv_obj_align(ui->dlg_panel, LV_ALIGN_TOP_MID, 0, DP(96));
    } else {
        lv_obj_align(ui->dlg_panel, LV_ALIGN_CENTER, 0, 0);
    }
}

static void dlg_btn_set(lv_obj_t *btn, const char *text)
{
    if (!btn)
        return;
    lv_obj_t *lbl = lv_obj_get_child(btn, 0);
    if (lbl)
        set_text(lbl, text);
}

static void ui_wifi_connect(ui_t *ui, const char *ssid, const char *sec,
                            const char *psk);

/* scrim tap: close anything except the blocking "connecting" overlay */
static void dlg_scrim_cb(lv_event_t *e)
{
    ui_t *ui = (ui_t *)lv_event_get_user_data(e);
    if (!ui || ui->dlg_kind == DLG_CONNECTING)
        return;
    dlg_hide_all(ui);
    ui_refresh(ui);
}

static void dlg_eye_cb(lv_event_t *e)
{
    ui_t *ui = (ui_t *)lv_event_get_user_data(e);
    if (!ui || !ui->dlg_field)
        return;
    ui->dlg_pw_visible = !ui->dlg_pw_visible;
    lv_textarea_set_password_mode(ui->dlg_field, !ui->dlg_pw_visible);
    if (ui->dlg_eye) {
        lv_obj_t *lbl = lv_obj_get_child(ui->dlg_eye, 0);
        if (lbl)
            lv_label_set_text(lbl, ui->dlg_pw_visible ? ICON_VISIBILITY_OFF
                                                      : ICON_VISIBILITY);
    }
}

static int dlg_password_value(ui_t *ui, char *out, size_t outsz)
{
    const char *pw;
    if (!ui->dlg_field)
        return -1;
    pw = lv_textarea_get_text(ui->dlg_field);
    if (!pw || !pw[0])
        return -1;
    netrec_strcpy(out, outsz, pw);
    return 0;
}

static void dlg_submit(ui_t *ui)
{
    if (!ui)
        return;
    switch (ui->dlg_kind) {
    case DLG_PASSWORD:
        if (dlg_password_value(ui, ui->wf_psk, sizeof(ui->wf_psk)) != 0) {
            set_text(ui->dlg_hint, S_WIFI_PASS_EMPTY);
            lv_obj_set_style_text_color(ui->dlg_hint, col(C_RED_L), 0);
            return;
        }
        ui_wifi_connect(ui, ui->wf_target_ssid, ui->wf_target_sec,
                        ui->wf_psk);
        break;
    case DLG_CONFIRM_OPEN:
        ui->wf_psk[0] = '\0';
        ui_wifi_connect(ui, ui->wf_target_ssid, "OPEN", NULL);
        break;
    case DLG_ERROR:
        ui->wf_err_sig[0] = '\0';
        if (sec_is_open(ui->wf_target_sec))
            dlg_open_confirm(ui, ui->wf_target_ssid);
        else
            dlg_open_password(ui, ui->wf_target_ssid, ui->wf_target_sec);
        ui_refresh(ui);
        break;
    default:
        break;
    }
}

static void dlg_primary_cb(lv_event_t *e)
{
    dlg_submit((ui_t *)lv_event_get_user_data(e));
}

static void dlg_secondary_cb(lv_event_t *e)
{
    ui_t *ui = (ui_t *)lv_event_get_user_data(e);
    if (!ui)
        return;
    dlg_hide_all(ui);
    ui_refresh(ui);
}

static void dlg_kb_cb(lv_event_t *e)
{
    ui_t *ui = (ui_t *)lv_event_get_user_data(e);
    if (!ui)
        return;
    switch (lv_event_get_code(e)) {
    case LV_EVENT_READY:
        dlg_submit(ui);
        break;
    case LV_EVENT_CANCEL:
        dlg_hide_all(ui);
        ui_refresh(ui);
        break;
    default:
        break;
    }
}

static lv_obj_t *dlg_center_row(lv_obj_t *parent, int h)
{
    lv_obj_t *r = mk_plain(parent);
    lv_obj_set_width(r, lv_pct(100));
    lv_obj_set_height(r, h ? h : LV_SIZE_CONTENT);
    lv_obj_set_flex_flow(r, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(r, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    return r;
}

static void build_dialogs(ui_t *ui)
{
    /* full-screen scrim (blocks the page below while a dialog is open) */
    ui->dlg_scrim = mk_plain(ui->scr);
    lv_obj_set_size(ui->dlg_scrim, SCREEN_W, SCREEN_H);
    lv_obj_align(ui->dlg_scrim, LV_ALIGN_TOP_LEFT, 0, 0);
    set_bg(ui->dlg_scrim, 0x000000, LV_OPA_60);
    lv_obj_add_flag(ui->dlg_scrim, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_flag(ui->dlg_scrim, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_event_cb(ui->dlg_scrim, dlg_scrim_cb, LV_EVENT_CLICKED, ui);

    /* centred Material card */
    ui->dlg_panel = mk_card(ui->scr);
    lv_obj_set_size(ui->dlg_panel, DLG_W, LV_SIZE_CONTENT);
    lv_obj_set_style_pad_all(ui->dlg_panel, DP(20), 0);
    lv_obj_set_style_pad_row(ui->dlg_panel, DP(8), 0);
    lv_obj_align(ui->dlg_panel, LV_ALIGN_CENTER, 0, 0);
    lv_obj_add_flag(ui->dlg_panel, LV_OBJ_FLAG_HIDDEN);

    /* icon hero (error / open confirm) */
    lv_obj_t *irow = dlg_center_row(ui->dlg_panel, 0);
    ui->dlg_icon_row = irow;
    ui->dlg_icon_circle = mk_circle(irow, DP(52), C_RED_BG);
    ui->dlg_icon = mk_label(ui->dlg_icon_circle, ICON_ERROR, F_ICON, C_RED_L);
    lv_obj_add_flag(irow, LV_OBJ_FLAG_HIDDEN);

    /* spinner hero (connecting) */
    lv_obj_t *srow = dlg_center_row(ui->dlg_panel, 0);
    ui->dlg_spin_row = srow;
    ui->dlg_spin = lv_spinner_create(srow, 1000, 60);
    lv_obj_set_size(ui->dlg_spin, DP(44), DP(44));
    lv_obj_set_style_arc_width(ui->dlg_spin, 6, LV_PART_MAIN);
    lv_obj_set_style_arc_color(ui->dlg_spin, col(C_SURFACE_3), LV_PART_MAIN);
    lv_obj_set_style_arc_width(ui->dlg_spin, 6, LV_PART_INDICATOR);
    lv_obj_set_style_arc_color(ui->dlg_spin, col(C_PRIMARY_L),
                               LV_PART_INDICATOR);
    lv_obj_add_flag(srow, LV_OBJ_FLAG_HIDDEN);

    ui->dlg_title = mk_label(ui->dlg_panel, S_WIFI_PASS_TITLE, F_HEAD, C_TEXT);
    lv_obj_set_width(ui->dlg_title, lv_pct(100));
    lv_obj_set_style_text_align(ui->dlg_title, LV_TEXT_ALIGN_CENTER, 0);
    ui->dlg_sub = mk_label(ui->dlg_panel, "", F_BODY, C_TEXT_2);
    lv_obj_set_width(ui->dlg_sub, lv_pct(100));
    lv_label_set_long_mode(ui->dlg_sub, LV_LABEL_LONG_WRAP);
    lv_obj_set_style_text_align(ui->dlg_sub, LV_TEXT_ALIGN_CENTER, 0);

    /* password entry row: textarea + show/hide toggle */
    ui->dlg_field_row = mk_plain(ui->dlg_panel);
    lv_obj_set_width(ui->dlg_field_row, lv_pct(100));
    lv_obj_set_height(ui->dlg_field_row, DP(52));
    flex_row(ui->dlg_field_row);
    lv_obj_set_style_pad_column(ui->dlg_field_row, DP(6), 0);
    ui->dlg_field = lv_textarea_create(ui->dlg_field_row);
    lv_obj_set_height(ui->dlg_field, DP(52));
    lv_obj_set_flex_grow(ui->dlg_field, 1);
    lv_textarea_set_one_line(ui->dlg_field, true);
    lv_textarea_set_password_mode(ui->dlg_field, true);
    lv_textarea_set_password_bullet(ui->dlg_field, "*");
    lv_textarea_set_placeholder_text(ui->dlg_field, S_WIFI_PASS_FIELD);
    lv_textarea_set_max_length(ui->dlg_field, 63);
    lv_obj_set_style_text_font(ui->dlg_field, F_BODY, 0);
    lv_obj_set_style_text_color(ui->dlg_field, col(C_TEXT), 0);
    lv_obj_set_style_bg_color(ui->dlg_field, col(C_SURFACE_2), 0);
    lv_obj_set_style_bg_opa(ui->dlg_field, LV_OPA_COVER, 0);
    lv_obj_set_style_border_width(ui->dlg_field, 0, 0);
    lv_obj_set_style_radius(ui->dlg_field, DP(10), 0);
    lv_obj_set_style_pad_all(ui->dlg_field, DP(6), 0);
    lv_obj_set_style_text_color(ui->dlg_field, col(C_TEXT_3),
                                LV_PART_TEXTAREA_PLACEHOLDER);
    ui->dlg_eye = mk_icon_button(ui->dlg_field_row, ICON_VISIBILITY);
    lv_obj_add_event_cb(ui->dlg_eye, dlg_eye_cb, LV_EVENT_CLICKED, ui);
    lv_obj_add_flag(ui->dlg_field_row, LV_OBJ_FLAG_HIDDEN);

    /* message (error reason / open-network notice) */
    ui->dlg_msg = mk_label(ui->dlg_panel, "", F_BODY, C_TEXT_2);
    lv_obj_set_width(ui->dlg_msg, lv_pct(100));
    lv_label_set_long_mode(ui->dlg_msg, LV_LABEL_LONG_WRAP);
    lv_obj_set_style_text_align(ui->dlg_msg, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_add_flag(ui->dlg_msg, LV_OBJ_FLAG_HIDDEN);

    ui->dlg_hint = mk_label(ui->dlg_panel, S_WIFI_PASS_EMPTY, F_CAP,
                            C_TEXT_3);
    lv_obj_set_width(ui->dlg_hint, lv_pct(100));
    lv_obj_set_style_text_align(ui->dlg_hint, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_add_flag(ui->dlg_hint, LV_OBJ_FLAG_HIDDEN);

    /* buttons: secondary (cancel) + primary (connect / retry) */
    lv_obj_t *brow = dlg_center_row(ui->dlg_panel, DP(48));
    ui->dlg_btn2 = mk_button(brow, NULL, S_CANCEL, BTN_OUTLINED, DP(150), 0);
    ui->dlg_btn1 = mk_button(brow, NULL, S_WIFI_CONNECT_BTN, BTN_FILLED,
                             DP(170), 0);
    lv_obj_add_event_cb(ui->dlg_btn1, dlg_primary_cb, LV_EVENT_CLICKED, ui);
    lv_obj_add_event_cb(ui->dlg_btn2, dlg_secondary_cb, LV_EVENT_CLICKED, ui);

    /* LVGL keyboard (dark material styling, generated keyboard font) */
    ui->dlg_kb = lv_keyboard_create(ui->scr);
    lv_obj_set_size(ui->dlg_kb, SCREEN_W, DP(400));
    lv_obj_align(ui->dlg_kb, LV_ALIGN_BOTTOM_MID, 0, 0);
    lv_obj_set_style_bg_color(ui->dlg_kb, col(C_BG), 0);
    lv_obj_set_style_bg_opa(ui->dlg_kb, LV_OPA_COVER, 0);
    lv_obj_set_style_border_width(ui->dlg_kb, 0, 0);
    lv_obj_set_style_pad_all(ui->dlg_kb, DP(8), 0);
    lv_obj_set_style_pad_row(ui->dlg_kb, DP(6), 0);
    lv_obj_set_style_bg_color(ui->dlg_kb, col(C_SURFACE_2), LV_PART_ITEMS);
    lv_obj_set_style_bg_opa(ui->dlg_kb, LV_OPA_COVER, LV_PART_ITEMS);
    lv_obj_set_style_text_font(ui->dlg_kb, F_KB, LV_PART_ITEMS);
    lv_obj_set_style_text_color(ui->dlg_kb, col(C_TEXT), LV_PART_ITEMS);
    lv_obj_set_style_radius(ui->dlg_kb, DP(8), LV_PART_ITEMS);
    lv_obj_set_style_border_width(ui->dlg_kb, 0, LV_PART_ITEMS);
    lv_obj_set_style_bg_color(ui->dlg_kb, col(C_PRIMARY),
                              LV_PART_ITEMS | LV_STATE_PRESSED);
    lv_obj_set_style_bg_color(ui->dlg_kb, col(C_PRIMARY_BG),
                              LV_PART_ITEMS | LV_STATE_CHECKED);
    lv_obj_add_flag(ui->dlg_kb, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_event_cb(ui->dlg_kb, dlg_kb_cb, LV_EVENT_READY, ui);
    lv_obj_add_event_cb(ui->dlg_kb, dlg_kb_cb, LV_EVENT_CANCEL, ui);
}

static void dlg_open_password(ui_t *ui, const char *ssid, const char *sec)
{
    dlg_show_common(ui, DLG_PASSWORD, 1);
    netrec_strcpy(ui->wf_target_ssid, sizeof(ui->wf_target_ssid), ssid);
    netrec_strcpy(ui->wf_target_sec, sizeof(ui->wf_target_sec),
                  sec ? sec : "WPA2");
    set_text(ui->dlg_title, S_WIFI_PASS_TITLE);
    set_textf(ui->dlg_sub, S_WIFI_PASS_SUB, ssid ? ssid : "",
              ui->wf_target_sec);
    lv_obj_add_flag(ui->dlg_icon_row, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui->dlg_spin_row, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui->dlg_msg, LV_OBJ_FLAG_HIDDEN);
    lv_obj_clear_flag(ui->dlg_field_row, LV_OBJ_FLAG_HIDDEN);
    lv_obj_clear_flag(ui->dlg_hint, LV_OBJ_FLAG_HIDDEN);
    set_text(ui->dlg_hint, S_WIFI_PASS_EMPTY);
    lv_obj_set_style_text_color(ui->dlg_hint, col(C_TEXT_3), 0);
    dlg_btn_set(ui->dlg_btn1, S_WIFI_CONNECT_BTN);
    dlg_btn_set(ui->dlg_btn2, S_CANCEL);
    lv_obj_clear_flag(ui->dlg_btn2, LV_OBJ_FLAG_HIDDEN);
    ui->dlg_pw_visible = 0;
    lv_textarea_set_password_mode(ui->dlg_field, true);
    lv_textarea_set_text(ui->dlg_field, ui->wf_psk);
    if (ui->dlg_eye) {
        lv_obj_t *lbl = lv_obj_get_child(ui->dlg_eye, 0);
        if (lbl)
            lv_label_set_text(lbl, ICON_VISIBILITY);
    }
    lv_keyboard_set_textarea(ui->dlg_kb, ui->dlg_field);
    lv_obj_add_state(ui->dlg_field, LV_STATE_FOCUSED);
}

static void dlg_open_confirm(ui_t *ui, const char *ssid)
{
    dlg_show_common(ui, DLG_CONFIRM_OPEN, 0);
    netrec_strcpy(ui->wf_target_ssid, sizeof(ui->wf_target_ssid), ssid);
    netrec_strcpy(ui->wf_target_sec, sizeof(ui->wf_target_sec), "OPEN");
    set_text(ui->dlg_title, S_WIFI_OPEN_TITLE);
    set_text(ui->dlg_sub, ssid ? ssid : "");
    lv_obj_clear_flag(ui->dlg_icon_row, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui->dlg_spin_row, LV_OBJ_FLAG_HIDDEN);
    lv_obj_set_style_text_color(ui->dlg_icon, col(C_PRIMARY_L), 0);
    lv_label_set_text(ui->dlg_icon, ICON_WIFI);
    set_bg(ui->dlg_icon_circle, C_PRIMARY_BG, LV_OPA_COVER);
    lv_obj_clear_flag(ui->dlg_msg, LV_OBJ_FLAG_HIDDEN);
    set_textf(ui->dlg_msg, S_WIFI_OPEN_MSG, ssid ? ssid : "");
    lv_obj_add_flag(ui->dlg_field_row, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui->dlg_hint, LV_OBJ_FLAG_HIDDEN);
    dlg_btn_set(ui->dlg_btn1, S_WIFI_CONNECT_BTN);
    dlg_btn_set(ui->dlg_btn2, S_CANCEL);
    lv_obj_clear_flag(ui->dlg_btn2, LV_OBJ_FLAG_HIDDEN);
}

static void dlg_open_connecting(ui_t *ui, const char *ssid)
{
    dlg_show_common(ui, DLG_CONNECTING, 0);
    set_text(ui->dlg_title, S_WIFI_CONNECT_TITLE);
    set_text(ui->dlg_sub, ssid ? ssid : "");
    set_text(ui->dlg_msg, S_WIFI_CONNECT_SUB);
    lv_obj_clear_flag(ui->dlg_msg, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui->dlg_icon_row, LV_OBJ_FLAG_HIDDEN);
    lv_obj_clear_flag(ui->dlg_spin_row, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui->dlg_field_row, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui->dlg_hint, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui->dlg_btn1, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui->dlg_btn2, LV_OBJ_FLAG_HIDDEN);
}

static void dlg_open_error(ui_t *ui, const char *title, const char *msg)
{
    dlg_show_common(ui, DLG_ERROR, 0);
    set_text(ui->dlg_title, title ? title : S_WIFI_ERR_TITLE);
    set_text(ui->dlg_sub,
             ui->wf_target_ssid[0] ? ui->wf_target_ssid : "");
    lv_obj_clear_flag(ui->dlg_icon_row, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui->dlg_spin_row, LV_OBJ_FLAG_HIDDEN);
    lv_obj_set_style_text_color(ui->dlg_icon, col(C_RED_L), 0);
    lv_label_set_text(ui->dlg_icon, ICON_ERROR);
    set_bg(ui->dlg_icon_circle, C_RED_BG, LV_OPA_COVER);
    lv_obj_clear_flag(ui->dlg_msg, LV_OBJ_FLAG_HIDDEN);
    set_text(ui->dlg_msg, msg && msg[0] ? msg : S_WIFI_ERR_TITLE);
    lv_obj_add_flag(ui->dlg_field_row, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui->dlg_hint, LV_OBJ_FLAG_HIDDEN);
    dlg_btn_set(ui->dlg_btn1, S_WIFI_ERR_RETRY);
    dlg_btn_set(ui->dlg_btn2, S_CANCEL);
    lv_obj_clear_flag(ui->dlg_btn1, LV_OBJ_FLAG_HIDDEN);
    lv_obj_clear_flag(ui->dlg_btn2, LV_OBJ_FLAG_HIDDEN);
}

static void ui_wifi_connect(ui_t *ui, const char *ssid, const char *sec,
                            const char *psk)
{
    char arg[192];
    dlg_hide_all(ui);
    ui->wf_err_sig[0] = '\0';
    snprintf(arg, sizeof(arg), "%s\t%s\t%s", ssid ? ssid : "",
             sec ? sec : "OPEN", psk ? psk : "");
    backend_action(ui->be, ui->st, NETREC_ACT_WIFI_CONNECT, arg);
    ui_refresh(ui);
}

/* ---- refresh ----------------------------------------------------------- */

static void refresh_statusbar(ui_t *ui)
{
    const netrec_state_t *st = ui->st;
    char buf[128];

    pill_set(ui->pill_mode, mode_text(st->mode), C_SURFACE_2, C_TEXT_2);

    if (st->wifi == NETREC_WIFI_UP && st->ip[0])
        snprintf(buf, sizeof(buf), "%s %s", wifi_text(st->wifi), st->ip);
    else if (st->wifi == NETREC_WIFI_CONNECTING &&
             (st->wifi_target_ssid[0] || st->ssid[0]))
        snprintf(buf, sizeof(buf), "%s %s", wifi_text(st->wifi),
                 st->wifi_target_ssid[0] ? st->wifi_target_ssid : st->ssid);
    else
        snprintf(buf, sizeof(buf), "%s", wifi_text(st->wifi));
    pill_set(ui->pill_net, buf, wifi_bar_bg(st->wifi), wifi_bar_fg(st->wifi));
}

static void refresh_nav(ui_t *ui)
{
    int nav_active = (ui->active < NAV_COUNT) ? ui->active
                                              : (int)NETREC_SCREEN_STATUS;
    for (int i = 0; i < NAV_COUNT; i++) {
        int active = (i == nav_active);
        set_bg(ui->nav_pill[i], active ? C_PRIMARY_BG : C_BG,
               active ? LV_OPA_COVER : LV_OPA_TRANSP);
        lv_obj_set_style_text_color(ui->nav_icon[i],
                                    col(active ? C_PRIMARY_L : C_TEXT_2), 0);
        lv_obj_set_style_text_color(ui->nav_text[i],
                                    col(active ? C_TEXT : C_TEXT_3), 0);
    }
}

static void refresh_diagnostics(ui_t *ui)
{
    const netrec_state_t *st = ui->st;
    char buf[256];

    set_text(ui->diag_kernel, st->kernel[0] ? st->kernel : S_KERNEL_UNKNOWN);
    set_text(ui->diag_mode, mode_text(st->mode));
    set_text(ui->diag_target, st->target_part[0] ? st->target_part : S_DASH);

    set_text(ui->net_ssid, st->ssid[0] ? st->ssid : S_DASH);
    if (st->wifi_signal >= 0)
        snprintf(buf, sizeof(buf), S_NET_META,
                 st->iface[0] ? st->iface : S_DASH, st->wifi_signal);
    else
        snprintf(buf, sizeof(buf), S_NET_META_NA,
                 st->iface[0] ? st->iface : S_DASH);
    set_text(ui->net_meta, buf);
    pill_set(ui->net_pill, wifi_text(st->wifi), wifi_bar_bg(st->wifi),
             wifi_bar_fg(st->wifi));
    circle_set_color(ui->net_circle, wifi_soft_bg(st->wifi));
    lv_obj_set_style_text_color(ui->net_icon, col(wifi_soft_fg(st->wifi)), 0);
    lv_label_set_text(ui->net_icon, st->wifi == NETREC_WIFI_UP ? ICON_WIFI
                                                               : ICON_WIFI_OFF);
    set_text(ui->net_ip, st->ip[0] ? st->ip : S_DASH);
    set_text(ui->net_gw, st->gateway[0] ? st->gateway : S_DASH);

    if (st->ssh_up && st->ssh_code[0])
        set_textf(ui->svc_ssh, S_SERVICE_SSH_CODE, S_ST_RUNNING, st->ssh_port,
                  st->ssh_code);
    else if (st->ssh_up)
        set_textf(ui->svc_ssh, S_SERVICE_SSH, S_ST_RUNNING, st->ssh_port);
    else
        set_text(ui->svc_ssh, S_ST_STOPPED);
    if (st->adb_up)
        set_textf(ui->svc_adb, S_SERVICE_ADB, S_ST_RUNNING,
                  st->ip[0] ? st->ip : "0.0.0.0", st->adb_port);
    else
        set_text(ui->svc_adb, S_ST_STOPPED);

    set_log_err(ui->diag_log, st->log_tail, st->action_error, 5);

    /* disabled buttons keep their label but lose the accent color */
    style_button(ui->btn_ssh, BTN_TONAL, !st->ssh_up);
    style_button(ui->btn_adb, BTN_TONAL, !st->adb_up);
}

static void images_signature(ui_t *ui, char *out, size_t outsz)
{
    const netrec_state_t *st = ui->st;
    size_t used = 0;
    int n = snprintf(out, outsz, "%d|%d|", st->image_count,
                     st->image_selected);
    used = (n > 0) ? (size_t)n : 0;
    for (int i = 0; i < st->image_count && used + 96 < outsz; i++) {
        n = snprintf(out + used, outsz - used, "%s|%llu|%d;",
                     st->images[i].path,
                     (unsigned long long)st->images[i].size,
                     st->images[i].md5_known);
        if (n > 0)
            used += (size_t)n;
    }
}

static void refresh_images(ui_t *ui)
{
    const netrec_state_t *st = ui->st;
    char sig[sizeof(ui->img_sig)];
    char buf[320];

    images_signature(ui, sig, sizeof(sig));
    if (strcmp(sig, ui->img_sig) != 0) {
        netrec_strcpy(ui->img_sig, sizeof(ui->img_sig), sig);
        rebuild_images(ui);
    }

    if (st->scanning)
        set_text(ui->img_count, S_SCANNING);
    else
        set_textf(ui->img_count, S_IMAGES_COUNT, st->image_count);
    snprintf(buf, sizeof(buf), "%s %s", S_IMAGES_DIR,
             st->images_dir[0] ? st->images_dir : S_DASH);
    set_text(ui->img_dir, buf);

    if (st->image_selected >= 0 && st->image_selected < st->image_count) {
        const netrec_image_t *im = &st->images[st->image_selected];
        char size_str[32];
        netrec_fmt_size(im->size, size_str, sizeof(size_str));
        set_textf(ui->img_sel, S_IMAGES_SEL, im->name, size_str);
        style_button(ui->btn_next, BTN_FILLED, 1);
    } else {
        set_text(ui->img_sel, S_NOT_SELECTED);
        style_button(ui->btn_next, BTN_FILLED, 0);
    }
}

static void flash_show_panel(ui_t *ui, lv_obj_t *show, int action_idx)
{
    lv_obj_t *panels[3] = { ui->fl_confirm, ui->fl_running, ui->fl_result };
    for (int i = 0; i < 3; i++) {
        if (!panels[i])
            continue;
        if (panels[i] == show)
            lv_obj_clear_flag(panels[i], LV_OBJ_FLAG_HIDDEN);
        else
            lv_obj_add_flag(panels[i], LV_OBJ_FLAG_HIDDEN);
    }
    show_action_row(ui, NETREC_SCREEN_FLASH, action_idx);
}

static void refresh_flash_confirm(ui_t *ui)
{
    const netrec_state_t *st = ui->st;
    char buf[640];
    char size_str[32];
    int have = (st->flash == NETREC_FLASH_ARMED && st->flash_image[0]);

    if (have) {
        set_text(ui->fl_img, st->flash_image);
        netrec_fmt_size(st->flash_total, size_str, sizeof(size_str));
        set_text(ui->fl_size, size_str);
        set_text(ui->fl_md5,
                 (st->image_selected >= 0 &&
                  st->image_selected < st->image_count &&
                  st->images[st->image_selected].md5_known)
                     ? st->images[st->image_selected].md5
                     : S_MD5_UNKNOWN);
    } else {
        set_text(ui->fl_img, S_FLASH_NOTHING2);
        set_text(ui->fl_size, S_DASH);
        set_text(ui->fl_md5, S_DASH);
    }
    set_text(ui->fl_part, st->target_part[0] ? st->target_part : S_DASH);
    set_text(ui->fl_dev, st->target_dev[0] ? st->target_dev : S_DASH);
    set_text(ui->fl_mode,
             st->flash_dryrun ? S_FLASH_DRYRUN : S_FLASH_REAL);

    {
        const char *img_path = S_DASH;
        const char *md5 = S_DASH;
        if (st->image_selected >= 0 && st->image_selected < st->image_count) {
            img_path = st->images[st->image_selected].path;
            if (st->images[st->image_selected].md5_known)
                md5 = st->images[st->image_selected].md5;
        }
        snprintf(buf, sizeof(buf),
                 "dd if=%s\n     of=%s\n     bs=4M conv=fsync\nmd5: %s",
                 img_path, st->target_dev[0] ? st->target_dev : S_DASH, md5);
        set_text(ui->fl_cmd, buf);
    }

    /* acknowledgement row */
    lv_label_set_text(ui->fl_ack_icon,
                      ui->flash_ack ? ICON_CHECK_CIRCLE : ICON_UNCHECKED);
    lv_obj_set_style_text_color(ui->fl_ack_icon,
                                col(ui->flash_ack ? C_GREEN_L : C_TEXT_2), 0);
    lv_obj_set_style_text_color(ui->fl_ack_title,
                                col(ui->flash_ack ? C_TEXT : C_TEXT_2), 0);
    lv_obj_set_style_border_width(ui->fl_ack_row,
                                  ui->flash_ack ? 2 : 0, 0);
    lv_obj_set_style_border_color(ui->fl_ack_row, col(C_GREEN), 0);
    set_bg(ui->fl_ack_row, ui->flash_ack ? C_GREEN_BG : C_SURFACE,
           LV_OPA_COVER);
    style_button(ui->btn_flash_start, BTN_FILLED,
                 have && ui->flash_ack);
    style_button(ui->btn_flash_cancel, BTN_OUTLINED, have);
}

static void refresh_flash_running(ui_t *ui)
{
    const netrec_state_t *st = ui->st;
    char written[32], total[32], speed[32];
    char buf[128];

    if (!ui->fl_arc)
        return;
    lv_arc_set_value(ui->fl_arc, st->flash_percent);
    set_textf(ui->fl_pct, "%d%%", st->flash_percent);
    if (st->flash_dryrun)
        set_textf(ui->fl_state, "%s · %s", S_FLASH_RUNNING, S_FLASH_DRYRUN);
    else
        set_text(ui->fl_state, S_FLASH_RUNNING);

    netrec_fmt_size(st->flash_written, written, sizeof(written));
    netrec_fmt_size(st->flash_total, total, sizeof(total));
    snprintf(buf, sizeof(buf), S_BYTES_OF, written, total);
    set_text(ui->fl_written, buf);
    netrec_fmt_speed(st->flash_speed_bps, speed, sizeof(speed));
    set_text(ui->fl_speed, speed);
    if (st->flash_eta_s >= 0)
        set_textf(ui->fl_eta, S_ETA, st->flash_eta_s);
    else
        set_text(ui->fl_eta, S_DASH);
    set_log_err(ui->fl_runlog, st->log_tail, st->action_error, 8);
}

static void refresh_flash_result(ui_t *ui)
{
    const netrec_state_t *st = ui->st;
    char written[32], total[32], speed[32];
    char buf[512];
    int done = (st->flash == NETREC_FLASH_DONE);
    int cancelled = (st->flash == NETREC_FLASH_CANCELLED);

    if (done) {
        char size_str[32];
        char meta[128];
        lv_label_set_text(ui->fl_res_icon, ICON_CHECK_CIRCLE);
        circle_set_color(ui->fl_res_circle, C_GREEN_BG);
        lv_obj_set_style_text_color(ui->fl_res_icon, col(C_GREEN_L), 0);
        netrec_fmt_size(st->flash_total, size_str, sizeof(size_str));
        snprintf(meta, sizeof(meta), S_IMAGE_META,
                 st->flash_image[0] ? st->flash_image : S_DASH, size_str);
        /* show the ctl's message (dry-run vs real write, readback warning) */
        if (st->flash_msg[0])
            snprintf(buf, sizeof(buf), "%s\n%s", meta, st->flash_msg);
        else
            netrec_strcpy(buf, sizeof(buf), meta);
        set_text(ui->fl_res_msg, buf);
    } else if (cancelled) {
        lv_label_set_text(ui->fl_res_icon, ICON_WARNING);
        circle_set_color(ui->fl_res_circle, C_YELLOW_BG);
        lv_obj_set_style_text_color(ui->fl_res_icon, col(C_YELLOW_L), 0);
        set_text(ui->fl_res_msg, st->flash_msg[0] ? st->flash_msg
                                                  : S_FLASH_CANCELLED);
    } else {
        lv_label_set_text(ui->fl_res_icon, ICON_ERROR);
        circle_set_color(ui->fl_res_circle, C_RED_BG);
        lv_obj_set_style_text_color(ui->fl_res_icon, col(C_RED_L), 0);
        set_text(ui->fl_res_msg,
                 st->flash_error[0] ? st->flash_error : S_FLASH_FAIL_SUB);
    }

    netrec_fmt_size(st->flash_written, written, sizeof(written));
    netrec_fmt_size(st->flash_total, total, sizeof(total));
    snprintf(buf, sizeof(buf), S_BYTES_OF, written, total);
    set_text(ui->fl_res_written, buf);
    netrec_fmt_speed(st->flash_speed_bps, speed, sizeof(speed));
    set_text(ui->fl_res_speed, speed);
    set_text(ui->fl_res_target, st->target_part[0] ? st->target_part : S_DASH);
    set_log_err(ui->fl_res_log, st->log_tail, st->action_error, 8);
}

static void refresh_flash(ui_t *ui)
{
    const netrec_state_t *st = ui->st;
    ui_page_t *pg = &ui->pages[NETREC_SCREEN_FLASH];

    switch (st->flash) {
    case NETREC_FLASH_RUNNING:
        set_text(pg->title, S_FLASH_RUN_TITLE);
        set_text(pg->subtitle, S_FLASH_RUN_SUB);
        flash_show_panel(ui, ui->fl_running, 1);
        refresh_flash_running(ui);
        break;
    case NETREC_FLASH_DONE:
        set_text(pg->title, S_FLASH_DONE);
        set_text(pg->subtitle, S_FLASH_DONE_SUB);
        flash_show_panel(ui, ui->fl_result, 2);
        refresh_flash_result(ui);
        break;
    case NETREC_FLASH_ERROR:
        set_text(pg->title, S_FLASH_ERROR);
        set_text(pg->subtitle, S_FLASH_FAIL_SUB);
        flash_show_panel(ui, ui->fl_result, 2);
        refresh_flash_result(ui);
        break;
    case NETREC_FLASH_CANCELLED:
        set_text(pg->title, S_FLASH_CANCELLED);
        set_text(pg->subtitle, S_FLASH_CANCEL_SUB);
        flash_show_panel(ui, ui->fl_result, 2);
        refresh_flash_result(ui);
        break;
    case NETREC_FLASH_ARMED:
        set_text(pg->title, S_FLASH_CONFIRM);
        set_text(pg->subtitle, S_FLASH_SUB);
        flash_show_panel(ui, ui->fl_confirm, 0);
        refresh_flash_confirm(ui);
        break;
    default:
        set_text(pg->title, S_FLASH_TITLE);
        set_text(pg->subtitle, S_FLASH_SUB);
        flash_show_panel(ui, ui->fl_confirm, 0);
        refresh_flash_confirm(ui);
        break;
    }
}

static void refresh_restore(ui_t *ui)
{
    const netrec_state_t *st = ui->st;
    char buf[128];

    set_text(ui->rs_env, S_REST_ENV_VAL);
    set_text(ui->rs_boot, S_REST_BOOT_VAL);
    set_text(ui->rs_backup_name,
             st->rollback_name[0] ? st->rollback_name : S_NONE);
    if (st->rollback_md5[0]) {
        snprintf(buf, sizeof(buf), S_ROLLBACK_MD5, st->rollback_md5);
        set_text(ui->rs_backup_sub, buf);
    } else {
        set_text(ui->rs_backup_sub, S_DASH);
    }
    pill_set(ui->rs_backup_pill,
             st->rollback_available ? S_REST_AVAIL : S_REST_UNAVAIL,
             st->rollback_available ? C_GREEN_BG : C_RED_BG,
             st->rollback_available ? C_GREEN_L : C_RED_L);
    if (st->rollback_running) {
        set_text(ui->rs_msg, S_REST_ROLLBACK_RUN);
    } else if (st->action_error[0]) {
        set_text(ui->rs_msg, st->action_error);
    } else {
        set_text(ui->rs_msg, st->rollback_msg[0] ? st->rollback_msg
                                                 : S_REST_MSG_IDLE);
    }
    lv_obj_set_style_text_color(ui->rs_msg,
                                col((st->action_error[0] && !st->rollback_running)
                                        ? C_RED_L
                                        : C_TEXT_2),
                                0);
}

static void refresh_settings(ui_t *ui)
{
    const netrec_state_t *st = ui->st;
    char buf[128];

    set_text(ui->set_device, st->device[0] ? st->device : S_DASH);
    set_text(ui->set_kernel, st->kernel[0] ? st->kernel : S_DASH);
    set_text(ui->set_curip, st->ip[0] ? st->ip : S_DASH);

    set_text(ui->set_ssid, st->cfg_ssid[0] ? st->cfg_ssid : S_DASH);
    set_text(ui->set_ip, st->cfg_ip[0] ? st->cfg_ip : S_DASH);
    set_text(ui->set_gw, st->cfg_gateway[0] ? st->cfg_gateway : S_DASH);
    set_textf(ui->set_ssh, "%d", st->ssh_port);
    set_textf(ui->set_adb, "%d", st->adb_port);

    set_text(ui->set_imgdir, st->images_dir[0] ? st->images_dir : S_DASH);
    set_text(ui->set_scripts, st->scripts_dir[0] ? st->scripts_dir : S_DASH);
    set_text(ui->set_log, st->log_file[0] ? st->log_file : S_DASH);
    set_text(ui->set_conf, st->config_file[0] ? st->config_file : S_DASH);

    set_text(ui->set_backend, st->backend_name[0] ? st->backend_name : S_DASH);
    snprintf(buf, sizeof(buf), "%dx%d · %s",
             ui->plat ? ui->plat->width : SCREEN_W,
             ui->plat ? ui->plat->height : SCREEN_H,
             ui->plat ? ui->plat->name : "?");
    set_text(ui->set_display, buf);
    set_text(ui->set_version, S_APP_VERSION);
}

/* ---- Wi-Fi refresh (R18) ----------------------------------------------- */

static void wifi_list_sig(ui_t *ui, char *out, size_t outsz)
{
    const netrec_state_t *st = ui->st;
    int n = snprintf(out, outsz, "%d|%u|%d|%d|%s|", st->wifi_ap_count,
                     (unsigned)st->wifi_scan_seq, st->wifi_scan_done,
                     st->wifi_scanning, st->ssid);
    size_t used = (n > 0) ? (size_t)n : 0;
    for (int i = 0; i < st->wifi_ap_count && used + 96 < outsz; i++) {
        const netrec_ap_t *ap = &st->wifi_aps[i];
        n = snprintf(out + used, outsz - used, "%s|%d|%d|%s;", ap->ssid,
                     ap->pct, ap->connected, ap->security);
        if (n > 0)
            used += (size_t)n;
    }
}

static void rebuild_wifi_list(ui_t *ui)
{
    const netrec_state_t *st = ui->st;
    lv_obj_clean(ui->wf_list);

    if (!st->wifi_scan_done && st->wifi_ap_count == 0) {
        lv_obj_t *t = mk_label(ui->wf_list, S_WIFI_NO_SCAN, F_BODY_B, C_TEXT_2);
        lv_obj_set_width(t, lv_pct(100));
        lv_obj_set_style_text_align(t, LV_TEXT_ALIGN_CENTER, 0);
        lv_obj_set_style_pad_top(t, DP(36), 0);
        lv_obj_t *h = mk_label(ui->wf_list, S_WIFI_NO_SCAN2, F_CAP, C_TEXT_3);
        lv_obj_set_width(h, lv_pct(100));
        lv_obj_set_style_text_align(h, LV_TEXT_ALIGN_CENTER, 0);
        return;
    }
    if (st->wifi_ap_count == 0) {
        lv_obj_t *t = mk_label(ui->wf_list, S_WIFI_EMPTY, F_BODY_B, C_TEXT_2);
        lv_obj_set_width(t, lv_pct(100));
        lv_obj_set_style_text_align(t, LV_TEXT_ALIGN_CENTER, 0);
        lv_obj_set_style_pad_top(t, DP(36), 0);
        return;
    }
    for (int i = 0; i < st->wifi_ap_count; i++) {
        const netrec_ap_t *ap = &st->wifi_aps[i];
        int open = sec_is_open(ap->security);
        char sub[96];
        ui_listrow_t lr = mk_listrow(ui->wf_list,
                                     open ? ICON_WIFI : ICON_LOCK, DP(58),
                                     ap->connected ? C_GREEN_BG : C_SURFACE_2,
                                     ap->connected ? C_GREEN_L
                                                   : (open ? C_GREEN_L
                                                           : C_YELLOW_L));
        set_text(lr.title, ap->ssid);
        snprintf(sub, sizeof(sub), S_WIFI_SEC_META,
                 open ? S_WIFI_BADGE_OPEN : ap->security,
                 ap->freq >= 5000 ? S_WIFI_FREQ_5 : S_WIFI_FREQ_24, ap->pct);
        set_text(lr.sub, sub);
        mk_signal_bars(lr.row, ap->pct);
        if (ap->connected)
            mk_pill(lr.row, S_WIFI_BADGE_ON, C_GREEN_BG, C_GREEN_L);
        else
            mk_label(lr.row, ICON_CHEVRON, F_ICON, C_TEXT_3);
        lv_obj_set_user_data(lr.row, (void *)(intptr_t)i);
        lv_obj_add_event_cb(lr.row, ap_row_cb, LV_EVENT_CLICKED, ui);
    }
}

static void refresh_wifi(ui_t *ui)
{
    const netrec_state_t *st = ui->st;
    char buf[256], sig[sizeof(ui->wf_sig)];
    int connected = (st->wifi == NETREC_WIFI_UP && st->ssid[0]);
    int connecting = (st->wifi == NETREC_WIFI_CONNECTING ||
                      st->wifi_connecting);
    const char *shown_ssid = connected ? st->ssid
                             : connecting && st->wifi_target_ssid[0]
                                   ? st->wifi_target_ssid
                                   : "";

    /* --- current connection card --- */
    set_text(ui->wf_ssid, shown_ssid[0] ? shown_ssid : S_WIFI_NOT_CONN);
    if (connected && st->wifi_signal >= 0) {
        snprintf(buf, sizeof(buf), S_WIFI_TOP_META,
                 st->iface[0] ? st->iface : S_DASH, st->wifi_signal);
        set_text(ui->wf_meta, buf);
    } else if (connecting) {
        snprintf(buf, sizeof(buf), S_WIFI_CONNECTING,
                 shown_ssid[0] ? shown_ssid : S_DASH);
        set_text(ui->wf_meta, buf);
    } else {
        set_text(ui->wf_meta, S_WIFI_TAP_HINT);
    }
    pill_set(ui->wf_pill, wifi_text(st->wifi), wifi_bar_bg(st->wifi),
             wifi_bar_fg(st->wifi));
    lv_label_set_text(ui->wf_icon,
                      connected ? ICON_WIFI
                                : connecting ? ICON_WIFI : ICON_WIFI_OFF);
    circle_set_color(ui->wf_circle, wifi_soft_bg(st->wifi));
    lv_obj_set_style_text_color(ui->wf_icon, col(wifi_soft_fg(st->wifi)), 0);
    set_text(ui->wf_ip, connected && st->ip[0] ? st->ip : S_DASH);
    set_text(ui->wf_gw, connected && st->gateway[0] ? st->gateway : S_DASH);
    if (connected || connecting)
        lv_obj_add_flag(ui->wf_hint, LV_OBJ_FLAG_HIDDEN);
    else
        lv_obj_clear_flag(ui->wf_hint, LV_OBJ_FLAG_HIDDEN);

    /* --- scan status + scan button --- */
    if (st->wifi_scanning) {
        lv_obj_clear_flag(ui->wf_scan_spinner, LV_OBJ_FLAG_HIDDEN);
        set_text(ui->wf_scan_state, S_WIFI_SCANNING);
        lv_obj_set_style_text_color(ui->wf_scan_state, col(C_PRIMARY_L), 0);
        style_button(ui->wf_btn_scan, BTN_FILLED, 0);
        lv_obj_add_flag(ui->wf_scan_icon, LV_OBJ_FLAG_HIDDEN);
        lv_obj_clear_flag(ui->wf_scan_spin, LV_OBJ_FLAG_HIDDEN);
        set_text(ui->wf_scan_label, S_WIFI_SCANNING_BT);
    } else {
        lv_obj_add_flag(ui->wf_scan_spinner, LV_OBJ_FLAG_HIDDEN);
        if (!st->wifi_scan_done && st->wifi_ap_count == 0) {
            set_text(ui->wf_scan_state, S_WIFI_TAP_HINT);
            lv_obj_set_style_text_color(ui->wf_scan_state, col(C_TEXT_2), 0);
        } else if (st->wifi_scan_failed) {
            set_text(ui->wf_scan_state, st->wifi_error[0] ? st->wifi_error
                                                          : S_WIFI_EMPTY);
            lv_obj_set_style_text_color(ui->wf_scan_state, col(C_RED_L), 0);
        } else {
            snprintf(buf, sizeof(buf), S_WIFI_APS_FOUND, st->wifi_ap_count);
            set_text(ui->wf_scan_state, buf);
            lv_obj_set_style_text_color(ui->wf_scan_state, col(C_TEXT_2), 0);
        }
        style_button(ui->wf_btn_scan, BTN_FILLED, !connecting);
        lv_obj_clear_flag(ui->wf_scan_icon, LV_OBJ_FLAG_HIDDEN);
        lv_obj_add_flag(ui->wf_scan_spin, LV_OBJ_FLAG_HIDDEN);
        set_text(ui->wf_scan_label, S_WIFI_SCAN);
    }

    /* --- disconnect button only while associated --- */
    if (connected)
        lv_obj_clear_flag(ui->wf_btn_disc, LV_OBJ_FLAG_HIDDEN);
    else
        lv_obj_add_flag(ui->wf_btn_disc, LV_OBJ_FLAG_HIDDEN);

    /* --- AP list (rebuild only when it actually changed) --- */
    wifi_list_sig(ui, sig, sizeof(sig));
    if (strcmp(sig, ui->wf_sig) != 0) {
        netrec_strcpy(ui->wf_sig, sizeof(ui->wf_sig), sig);
        rebuild_wifi_list(ui);
    }

    /* --- blocking dialogs: connecting / error --- */
    if (ui->active == NETREC_SCREEN_WIFI) {
        if (connecting) {
            if (ui->dlg_kind != DLG_CONNECTING)
                dlg_open_connecting(ui, shown_ssid);
        } else if (ui->dlg_kind == DLG_CONNECTING) {
            dlg_hide_all(ui);
        }
        if (!connecting && st->wifi == NETREC_WIFI_FAIL &&
            st->wifi_error[0]) {
            char esig[224];
            snprintf(esig, sizeof(esig), "%s|%s", st->wifi_error,
                     st->wifi_target_ssid);
            if (strcmp(esig, ui->wf_err_sig) != 0 &&
                ui->dlg_kind != DLG_CONNECTING) {
                netrec_strcpy(ui->wf_err_sig, sizeof(ui->wf_err_sig), esig);
                dlg_open_error(ui, S_WIFI_ERR_TITLE, st->wifi_error);
            }
        }
        if (st->wifi == NETREC_WIFI_UP && ui->dlg_kind == DLG_CONNECTING)
            dlg_hide_all(ui);
    }
}

/* ---- public API -------------------------------------------------------- */

/* Screenshot/demo hook: open the WPA password dialog for an AP (mock only).
 * The normal path is tapping a row; this keeps --shot deterministic. */
void ui_wifi_demo_password(ui_t *ui, const char *ssid)
{
    if (!ui)
        return;
    netrec_strcpy(ui->wf_target_sec, sizeof(ui->wf_target_sec), "WPA2");
    ui->wf_psk[0] = '\0';
    dlg_open_password(ui, ssid ? ssid : "Xiaomi_5G", "WPA2");
    ui_refresh(ui);
}

void ui_refresh(ui_t *ui)
{
    if (!ui || !ui->st)
        return;
    refresh_statusbar(ui);
    refresh_diagnostics(ui);
    refresh_images(ui);
    refresh_flash(ui);
    refresh_restore(ui);
    refresh_settings(ui);
    refresh_wifi(ui);
    refresh_nav(ui);
}

void ui_set_screen(ui_t *ui, int screen)
{
    if (!ui)
        return;
    if (screen < 0 || screen >= NETREC_SCREEN_COUNT)
        return;
    ui->active = screen;
    if (screen != NETREC_SCREEN_WIFI)
        dlg_hide_all(ui);
    for (int i = 0; i < NETREC_SCREEN_COUNT; i++) {
        if (!ui->pages[i].root)
            continue;
        if (i == screen)
            lv_obj_clear_flag(ui->pages[i].root, LV_OBJ_FLAG_HIDDEN);
        else
            lv_obj_add_flag(ui->pages[i].root, LV_OBJ_FLAG_HIDDEN);
    }
    refresh_nav(ui);
}

int ui_get_screen(ui_t *ui)
{
    return ui ? ui->active : 0;
}

static void ui_after_action(ui_t *ui, netrec_action_t act)
{
    switch (act) {
    case NETREC_ACT_FLASH_ARM:
        ui->flash_ack = 0;
        ui_set_screen(ui, NETREC_SCREEN_FLASH);
        break;
    case NETREC_ACT_FLASH_DISMISS:
        ui->flash_ack = 0;
        break;
    case NETREC_ACT_RESCAN:
        ui->img_sig[0] = '\0';
        break;
    default:
        break;
    }
    ui_refresh(ui);
}

static void ui_touch_push(ui_t *ui, const netrec_input_event_t *ev)
{
    ui_touch_t *t = &ui->touch;
    int next = (t->tail + 1) % INPUT_QUEUE_LEN;
    if (next == t->head)
        return; /* queue full: drop */
    t->q[t->tail] = *ev;
    t->tail = next;
}

void ui_indev_read(lv_indev_drv_t *drv, lv_indev_data_t *data)
{
    ui_t *ui = (ui_t *)drv->user_data;
    ui_touch_t *t;
    if (!ui || !ui->st) {
        data->state = LV_INDEV_STATE_RELEASED;
        return;
    }
    t = &ui->touch;
    while (t->head != t->tail) {
        netrec_input_event_t *ev = &t->q[t->head];
        t->head = (t->head + 1) % INPUT_QUEUE_LEN;
        if (ev->type == NETREC_IN_TOUCH_DOWN) {
            t->last_x = ev->x;
            t->last_y = ev->y;
            t->pressed = 1;
        } else if (ev->type == NETREC_IN_TOUCH_MOVE) {
            t->last_x = ev->x;
            t->last_y = ev->y;
        } else if (ev->type == NETREC_IN_TOUCH_UP) {
            t->last_x = ev->x;
            t->last_y = ev->y;
            t->pressed = 0;
        }
    }
    data->point.x = (lv_coord_t)t->last_x;
    data->point.y = (lv_coord_t)t->last_y;
    data->state = t->pressed ? LV_INDEV_STATE_PRESSED : LV_INDEV_STATE_RELEASED;
}

static void switch_page(ui_t *ui, int delta)
{
    int cur = (ui->active < NAV_COUNT) ? ui->active : (int)NETREC_SCREEN_STATUS;
    int s = (cur + delta + NAV_COUNT) % NAV_COUNT;
    ui_set_screen(ui, s);
}

void ui_primary_action(ui_t *ui)
{
    if (!ui || !ui->st)
        return;
    switch (ui->active) {
    case NETREC_SCREEN_STATUS:
        backend_action(ui->be, ui->st, NETREC_ACT_REFRESH, NULL);
        ui_after_action(ui, NETREC_ACT_REFRESH);
        break;
    case NETREC_SCREEN_IMAGES:
        if (ui->st->image_selected >= 0) {
            backend_action(ui->be, ui->st, NETREC_ACT_FLASH_ARM, NULL);
            ui_after_action(ui, NETREC_ACT_FLASH_ARM);
        } else {
            backend_action(ui->be, ui->st, NETREC_ACT_RESCAN, NULL);
            ui_after_action(ui, NETREC_ACT_RESCAN);
        }
        break;
    case NETREC_SCREEN_FLASH:
        if (ui->st->flash == NETREC_FLASH_ARMED && ui->flash_ack) {
            backend_action(ui->be, ui->st, NETREC_ACT_FLASH_START, NULL);
            ui_after_action(ui, NETREC_ACT_FLASH_START);
        } else if (ui->st->flash == NETREC_FLASH_RUNNING) {
            backend_action(ui->be, ui->st, NETREC_ACT_FLASH_CANCEL, NULL);
            ui_after_action(ui, NETREC_ACT_FLASH_CANCEL);
        }
        break;
    case NETREC_SCREEN_RESTORE:
        backend_action(ui->be, ui->st, NETREC_ACT_REBOOT_SYSTEM, NULL);
        ui_after_action(ui, NETREC_ACT_REBOOT_SYSTEM);
        break;
    case NETREC_SCREEN_SETTINGS:
        break;
    case NETREC_SCREEN_WIFI:
        if (ui->dlg_kind == DLG_PASSWORD || ui->dlg_kind == DLG_ERROR)
            dlg_submit(ui);
        else if (!ui->st->wifi_scanning)
            backend_action(ui->be, ui->st, NETREC_ACT_WIFI_SCAN, NULL);
        else
            backend_action(ui->be, ui->st, NETREC_ACT_WIFI_STATUS, NULL);
        break;
    default:
        break;
    }
    ui_refresh(ui);
}

void ui_input(ui_t *ui, const netrec_input_event_t *ev)
{
    if (!ui || !ev)
        return;
    if (ev->type == NETREC_IN_TOUCH_DOWN || ev->type == NETREC_IN_TOUCH_MOVE ||
        ev->type == NETREC_IN_TOUCH_UP) {
        ui_touch_push(ui, ev);
        return;
    }
    if (ev->type != NETREC_IN_KEY)
        return;

    switch (ev->key) {
    case NETREC_KEY_NEXT:
        switch_page(ui, 1);
        break;
    case NETREC_KEY_PREV:
        switch_page(ui, -1);
        break;
    case NETREC_KEY_BACK:
        if (ui->dlg_kind != DLG_NONE) {
            dlg_hide_all(ui);
            ui_refresh(ui);
        } else if (ui->active != NETREC_SCREEN_STATUS) {
            ui_set_screen(ui, NETREC_SCREEN_STATUS);
        } else if (ui->quit) {
            *(ui->quit) = 1;
        }
        break;
    case NETREC_KEY_SCREEN_1:
    case NETREC_KEY_SCREEN_2:
    case NETREC_KEY_SCREEN_3:
    case NETREC_KEY_SCREEN_4:
    case NETREC_KEY_SCREEN_5:
        ui_set_screen(ui, (int)(ev->key - NETREC_KEY_SCREEN_1));
        break;
    case NETREC_KEY_ENTER:
        ui_primary_action(ui);
        break;
    default:
        break;
    }
}

void ui_render_frames(ui_t *ui, int n)
{
    for (int i = 0; i < n; i++) {
        /* headless mode has no main loop calling lv_tick_inc, so advance the
         * LVGL clock explicitly or the display refresh timer never fires */
        lv_tick_inc(20);
        lv_timer_handler();
        if (ui->plat && ui->plat->msleep)
            ui->plat->msleep(5);
    }
}

lv_obj_t *ui_screen(ui_t *ui)
{
    return ui ? ui->scr : NULL;
}

ui_t *ui_create(netrec_backend_t *be, netrec_state_t *st,
                const netrec_platform_t *plat, int *quit)
{
    ui_t *ui = (ui_t *)calloc(1, sizeof(*ui));
    if (!ui)
        return NULL;
    ui->be = be;
    ui->st = st;
    ui->plat = plat;
    ui->quit = quit;
    ui->flash_ack = 0;
    ui->active = NETREC_SCREEN_STATUS;

    ui->scr = lv_obj_create(NULL);
    set_bg(ui->scr, C_BG, LV_OPA_COVER);
    lv_obj_clear_flag(ui->scr, LV_OBJ_FLAG_SCROLLABLE);
    lv_scr_load(ui->scr);

    build_statusbar(ui);
    build_diagnostics(ui);
    build_images(ui);
    build_flash(ui);
    build_restore(ui);
    build_settings(ui);
    build_wifi(ui);
    build_nav(ui);
    build_dialogs(ui);

    ui->img_sig[0] = '\0';
    ui_set_screen(ui, NETREC_SCREEN_STATUS);
    ui_refresh(ui);
    return ui;
}

void ui_destroy(ui_t *ui)
{
    /* LVGL screen is deleted by lv_deinit()/process exit; nothing to do here */
    free(ui);
}
