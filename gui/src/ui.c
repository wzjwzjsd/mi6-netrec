/*
 * ui.c — LVGL v3 device GUI: flat Metro style, 1080x1920 single screen.
 *
 * Information architecture:
 *   HOME (hero connect card, status tiles, 4 task tiles, reboot)
 *   CONNECT (connection details, Wi-Fi list, QWERTY password card, PC transfer)
 *   FLASH (image list/targets/review/confirm/danger/progress/result)
 *   BACKUP (new backup, list, stock recovery, stream offer, restore review/
 *           confirm/danger/progress/result)
 *   SETTINGS (theme/language, logs & diagnostics tabs, about, reboot)
 *
 * All pages are rebuilt from netrec_state_t on change (signature based) and
 * every clickable control is at least 88x88 px.
 */
#include "ui.h"
#include "ui_icons.h"
#include "ui_strings.h"
#include "backend_util.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define SCREEN_W 1080
#define SCREEN_H 1920
#define TOPBAR_H 96

#define F_SMALL (&ui_font_cjk_24)
#define F_BODY  (&ui_font_cjk_28)
#define F_BOLD  (&ui_font_cjk_bold_28)
#define F_BOLD32 (&ui_font_cjk_bold_32)
#define F_TITLE (&ui_font_cjk_bold_40)
#define F_HERO  (&ui_font_cjk_bold_56)
#define F_PCT   (&ui_font_num_128)
#define F_ICON  (&ui_font_icon_48)
#define F_ICON_S (&ui_font_icon_32)
#define F_ICON_XL (&ui_font_icon_96)

typedef struct {
    lv_color_t bg, surface, card, text, muted, border;
    lv_color_t accent, accent_soft, ok, warn, danger;
    lv_color_t ok_text, warn_text, danger_text;
    lv_color_t warn_bg, danger_bg;
} theme_t;

enum {
    DLG_NONE = 0,
    DLG_HOME_INFO,
    DLG_WIFI_SWITCH,
    DLG_WIFI_DISCONNECT,
    DLG_TRANSFER,
    DLG_FLASH_CONFIRM,
    DLG_FLASH_DANGER,
    DLG_FLASH_MODE_INFO,
    DLG_UPLOAD_INFO,
    DLG_IMAGE_DELETE,
    DLG_BACKUP_STREAM_INFO,
    DLG_BACKUP_PREPARE,
    DLG_BACKUP_OVERWRITE,
    DLG_BACKUP_DELETE,
    DLG_RESTORE_CONFIRM,
    DLG_RESTORE_DANGER,
    DLG_REBOOT_CONFIRM,
    DLG_DIAG_HELP,
    DLG_LOGS_DOWNLOAD,
    DLG_DIAG_COPY
};

enum {
    CK_NAV = 1, CK_BACK, CK_THEME, CK_LANG, CK_OPEN_DLG, CK_ACTION,
    CK_AP_SELECT, CK_AP_BTN,
    CK_KB_CHAR, CK_KB_BACK, CK_KB_UPPER, CK_KB_SPACE, CK_KB_CANCEL,
    CK_KB_CONNECT, CK_KB_EYE,
    CK_IMAGE_SELECT, CK_IMAGE_DELETE, CK_TARGET_SELECT,
    CK_FLASH_REFRESH, CK_FLASH_NEXT, CK_FLASH_BACK, CK_MODE_SELECT,
    CK_FLASH_ACK, CK_FLASH_CONTINUE, CK_FLASH_CANCEL,
    CK_RESULT_CONTINUE, CK_RESULT_FINISH, CK_RESULT_LOGS, CK_REBOOT_OPEN,
    CK_BACKUP_DEST, CK_BACKUP_START, CK_BACKUP_REFRESH, CK_BACKUP_DOWNLOAD,
    CK_BACKUP_RESTORE, CK_BACKUP_DELETE, CK_BACKUP_CANCEL,
    CK_RESTORE_STOCK, CK_RESTORE_OTHER, CK_RESTORE_NEXT, CK_RESTORE_BACK,
    CK_RESTORE_CONFIRM_OPEN,
    CK_DLG_CANCEL, CK_DLG_CONFIRM, CK_DLG_ACK,
    CK_LOG_TAB, CK_LOG_REFRESH, CK_LOG_DOWNLOAD, CK_LOG_CLEAR, CK_LOG_COPY,
    CK_LOG_SSH
};

typedef struct {
    ui_t *ui;
    int kind;
    int arg;
    char str[128];
} ui_bind_t;

struct ui {
    netrec_backend_t *be;
    netrec_state_t *st;
    const netrec_platform_t *plat;
    int *quit;
    int screen;
    int lang_en;
    int light;
    int kb_upper;
    int kb_show_pw;
    char sel_ssid[64];
    char psk[64];
    char hint[160];
    int dryrun;
    int flash_ack;
    int backup_dest_stream;
    int log_tab;
    int dlg;
    char dlg_name[NETREC_STR_LEN];
    char dlg_part[16];
    int dlg_stock;
    int dlg_ack;
    int hold_active;
    uint32_t hold_start;
    lv_timer_t *hold_timer;
    lv_obj_t *hold_bar;
    uint32_t last_sig;
    int force_rebuild;
    lv_obj_t *root;
    lv_obj_t *content;
    lv_obj_t *overlay;
    theme_t th;
};

/* ------------------------------------------------------------------ */
/* small helpers                                                       */
/* ------------------------------------------------------------------ */

static const char *T(ui_t *ui, const char *zh, const char *en)
{
    return ui->lang_en ? en : zh;
}

static const char *F(ui_t *ui, char *buf, size_t n, const char *zh,
                     const char *en, ...) __attribute__((format(printf, 4, 6)));
static const char *F(ui_t *ui, char *buf, size_t n, const char *zh,
                     const char *en, ...)
{
    va_list ap;
    va_start(ap, en);
    vsnprintf(buf, n, ui->lang_en ? en : zh, ap);
    va_end(ap);
    return buf;
}

static uint64_t ui_part_size(const ui_t *ui, const char *part)
{
    const netrec_state_t *st = ui ? ui->st : NULL;
    if (part && strcmp(part, "boot") == 0)
        return (st && st->part_boot_size) ? st->part_boot_size : 64ULL * 1024 * 1024;
    if (part && strcmp(part, "system") == 0)
        return (st && st->part_system_size) ? st->part_system_size : 3ULL * 1024 * 1024 * 1024;
    return (st && st->part_recovery_size) ? st->part_recovery_size : 64ULL * 1024 * 1024;
}

static int ui_lock_busy(const ui_t *ui)
{
    return ui->st->lock[0] && strcmp(ui->st->lock, "idle") != 0;
}

static const char *ui_lock_text(ui_t *ui, char *buf, size_t n)
{
    netrec_state_t *st = ui->st;
    if (st->lock_message[0])
        return st->lock_message;
    if (strcmp(st->lock_owner, "web") == 0)
        return T(ui, "网页端正在操作，请稍候", "Web console is busy, please wait");
    return T(ui, "设备正在执行其他操作，请稍候", "Device is busy, please wait");
}

static void set_theme(ui_t *ui)
{
    theme_t *t = &ui->th;
    if (ui->light) {
        t->bg = lv_color_hex(0xF2F2F2);
        t->surface = lv_color_hex(0xFFFFFF);
        t->card = lv_color_hex(0xFFFFFF);
        t->text = lv_color_hex(0x1A1A1A);
        t->muted = lv_color_hex(0x5A5A5A);
        t->border = lv_color_hex(0xD0D0D0);
        t->accent = lv_color_hex(0x0078D4);
        t->accent_soft = lv_color_hex(0xE6F1FB);
        t->ok = lv_color_hex(0x107C10);
        t->warn = lv_color_hex(0xB7791F);
        t->danger = lv_color_hex(0xC42B1C);
        t->ok_text = lv_color_hex(0x0E6B0E);
        t->warn_text = lv_color_hex(0x8A5A00);
        t->danger_text = lv_color_hex(0xB3261A);
        t->warn_bg = lv_color_hex(0xFFF6E0);
        t->danger_bg = lv_color_hex(0xFDECEA);
    } else {
        t->bg = lv_color_hex(0x000000);
        t->surface = lv_color_hex(0x1F1F1F);
        t->card = lv_color_hex(0x2B2B2B);
        t->text = lv_color_hex(0xFFFFFF);
        t->muted = lv_color_hex(0xC8C8C8);
        t->border = lv_color_hex(0x3A3A3A);
        t->accent = lv_color_hex(0x0078D4);
        t->accent_soft = lv_color_hex(0x0E3A5C);
        t->ok = lv_color_hex(0x107C10);
        t->warn = lv_color_hex(0xFFB900);
        t->danger = lv_color_hex(0xD13438);
        t->ok_text = lv_color_hex(0x4CD964);
        t->warn_text = lv_color_hex(0xFFB900);
        t->danger_text = lv_color_hex(0xFF6B6B);
        t->warn_bg = lv_color_hex(0x3A3014);
        t->danger_bg = lv_color_hex(0x3A1B1D);
    }
}

static lv_obj_t *mk_base(lv_obj_t *parent)
{
    lv_obj_t *o = lv_obj_create(parent);
    lv_obj_remove_style_all(o);
    lv_obj_set_style_bg_opa(o, LV_OPA_TRANSP, 0);
    lv_obj_clear_flag(o, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_clear_flag(o, LV_OBJ_FLAG_CLICKABLE);
    return o;
}

static void flex(lv_obj_t *o, lv_flex_flow_t flow)
{
    lv_obj_set_flex_flow(o, flow);
    lv_obj_set_style_pad_row(o, 0, 0);
    lv_obj_set_style_pad_column(o, 0, 0);
}

static void pad(lv_obj_t *o, int l, int t, int r, int b)
{
    lv_obj_set_style_pad_left(o, l, 0);
    lv_obj_set_style_pad_top(o, t, 0);
    lv_obj_set_style_pad_right(o, r, 0);
    lv_obj_set_style_pad_bottom(o, b, 0);
}

static void box(lv_obj_t *o, lv_color_t bg, lv_color_t border, int bw)
{
    lv_obj_set_style_bg_color(o, bg, 0);
    lv_obj_set_style_bg_opa(o, LV_OPA_COVER, 0);
    lv_obj_set_style_border_color(o, border, 0);
    lv_obj_set_style_border_width(o, bw, 0);
    lv_obj_set_style_border_opa(o, LV_OPA_COVER, 0);
    lv_obj_set_style_radius(o, 2, 0);
}

static lv_obj_t *mk_lbl(lv_obj_t *parent, const char *text,
                        const lv_font_t *font, lv_color_t color)
{
    lv_obj_t *l = lv_label_create(parent);
    lv_obj_remove_style_all(l);
    lv_label_set_text(l, text ? text : "");
    lv_obj_set_style_text_font(l, font, 0);
    lv_obj_set_style_text_color(l, color, 0);
    return l;
}

static lv_obj_t *mk_para(lv_obj_t *parent, const char *text,
                         const lv_font_t *font, lv_color_t color)
{
    lv_obj_t *l = mk_lbl(parent, text, font, color);
    lv_obj_set_width(l, LV_PCT(100));
    lv_label_set_long_mode(l, LV_LABEL_LONG_WRAP);
    return l;
}

static void lbl_grow(lv_obj_t *l)
{
    lv_obj_set_flex_grow(l, 1);
    lv_label_set_long_mode(l, LV_LABEL_LONG_CLIP);
}

static lv_obj_t *mk_card(ui_t *ui, lv_obj_t *parent)
{
    lv_obj_t *c = mk_base(parent);
    box(c, ui->th.card, ui->th.border, 1);
    return c;
}

static void add_left_bar(lv_obj_t *card, lv_color_t color, int w)
{
    lv_obj_t *bar = mk_base(card);
    lv_obj_set_size(bar, w, LV_PCT(100));
    lv_obj_set_style_bg_color(bar, color, 0);
    lv_obj_set_style_bg_opa(bar, LV_OPA_COVER, 0);
    lv_obj_align(bar, LV_ALIGN_LEFT_MID, 0, 0);
}

enum {
    BS_NORMAL = 0, BS_ACCENT, BS_DANGER, BS_WARN,
    BS_OUTLINE_DANGER, BS_OUTLINE, BS_DISABLED
};

static void style_btn(ui_t *ui, lv_obj_t *b, int style, lv_color_t *txt)
{
    switch (style) {
    case BS_ACCENT:
        box(b, ui->th.accent, ui->th.accent, 1);
        *txt = lv_color_hex(0xFFFFFF);
        break;
    case BS_DANGER:
        box(b, ui->th.danger, ui->th.danger, 1);
        *txt = lv_color_hex(0xFFFFFF);
        break;
    case BS_WARN:
        box(b, ui->th.warn, ui->th.warn, 1);
        *txt = lv_color_hex(0x000000);
        break;
    case BS_OUTLINE_DANGER:
        box(b, ui->th.card, ui->th.danger, 1);
        *txt = ui->th.danger_text;
        break;
    case BS_OUTLINE:
        box(b, ui->th.card, ui->th.border, 1);
        *txt = ui->th.text;
        break;
    case BS_DISABLED:
        box(b, ui->th.surface, ui->th.border, 1);
        *txt = ui->th.muted;
        break;
    case BS_NORMAL:
    default:
        box(b, ui->th.card, ui->th.border, 1);
        *txt = ui->th.text;
        break;
    }
}

static void bind_free_cb(lv_event_t *e)
{
    void *p = lv_event_get_user_data(e);
    if (p)
        free(p);
}

static lv_obj_t *mk_btn_raw(ui_t *ui, lv_obj_t *parent, int style, int h,
                            int disabled)
{
    lv_obj_t *b = lv_btn_create(parent);
    lv_obj_remove_style_all(b);
    lv_obj_set_style_radius(b, 2, 0);
    lv_obj_set_style_min_width(b, 88, 0);
    lv_obj_set_style_min_height(b, 88, 0);
    lv_obj_set_style_pad_left(b, 16, 0);
    lv_obj_set_style_pad_right(b, 16, 0);
    lv_obj_set_style_pad_top(b, 0, 0);
    lv_obj_set_style_pad_bottom(b, 0, 0);
    lv_obj_set_style_pad_column(b, 8, 0);
    lv_obj_set_height(b, h);
    flex(b, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(b, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_color_t tc;
    style_btn(ui, b, disabled ? BS_DISABLED : style, &tc);
    if (disabled)
        lv_obj_add_state(b, LV_STATE_DISABLED);
    (void)tc;
    return b;
}

static lv_obj_t *mk_btn(ui_t *ui, lv_obj_t *parent, const char *text,
                        int style, int h)
{
    lv_obj_t *b = mk_btn_raw(ui, parent, style, h, 0);
    lv_color_t tc;
    style_btn(ui, b, style, &tc);
    lv_obj_t *l = mk_lbl(b, text, F_BOLD, tc);
    lv_obj_set_style_text_align(l, LV_TEXT_ALIGN_CENTER, 0);
    return b;
}

static lv_obj_t *mk_btn_ex(ui_t *ui, lv_obj_t *parent, const char *text,
                           int style, int h, int disabled, int font_small)
{
    lv_obj_t *b = mk_btn_raw(ui, parent, style, h, disabled);
    lv_color_t tc;
    style_btn(ui, b, disabled ? BS_DISABLED : style, &tc);
    mk_lbl(b, text, font_small ? F_SMALL : F_BOLD, tc);
    return b;
}

static lv_obj_t *mk_btn_icon(ui_t *ui, lv_obj_t *parent, const char *icon,
                             const char *text, int style, int h)
{
    lv_obj_t *b = mk_btn_raw(ui, parent, style, h, 0);
    lv_color_t tc;
    style_btn(ui, b, style, &tc);
    mk_lbl(b, icon, F_ICON, tc);
    mk_lbl(b, text, F_BOLD, tc);
    return b;
}

static lv_obj_t *mk_icon_btn(ui_t *ui, lv_obj_t *parent, const char *icon,
                             int style)
{
    lv_obj_t *b = lv_btn_create(parent);
    lv_obj_remove_style_all(b);
    lv_obj_set_size(b, 88, 88);
    lv_obj_set_style_radius(b, 2, 0);
    lv_obj_set_style_min_width(b, 88, 0);
    lv_obj_set_style_min_height(b, 88, 0);
    lv_color_t tc;
    style_btn(ui, b, style, &tc);
    flex(b, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(b, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    mk_lbl(b, icon, F_ICON, tc);
    return b;
}

static void add_click(lv_obj_t *obj, ui_t *ui, int kind, int arg,
                      const char *str);

static void ui_rebuild(ui_t *ui);

static void request_rebuild(ui_t *ui)
{
    ui->force_rebuild = 1;
    ui_rebuild(ui);
}

/* ------------------------------------------------------------------ */
/* hold-to-confirm timer                                               */
/* ------------------------------------------------------------------ */

static void hold_complete(ui_t *ui);

static void stop_hold(ui_t *ui)
{
    if (ui->hold_timer) {
        lv_timer_del(ui->hold_timer);
        ui->hold_timer = NULL;
    }
    ui->hold_active = 0;
    ui->hold_bar = NULL;
}

static void hold_timer_cb(lv_timer_t *t)
{
    ui_t *ui = (ui_t *)t->user_data;
    if (!ui || !ui->hold_active) {
        if (ui)
            ui->hold_timer = NULL;
        lv_timer_del(t);
        return;
    }
    uint32_t el = lv_tick_get() - ui->hold_start;
    int pct = (int)(el * 100 / 2000);
    if (pct > 100)
        pct = 100;
    if (ui->hold_bar)
        lv_obj_set_width(ui->hold_bar, LV_PCT(pct));
    if (pct >= 100) {
        ui->hold_active = 0;
        ui->hold_timer = NULL;
        lv_timer_del(t);
        hold_complete(ui);
    }
}

static void hold_event_cb(lv_event_t *e)
{
    ui_bind_t *b = (ui_bind_t *)lv_event_get_user_data(e);
    if (!b || !b->ui)
        return;
    ui_t *ui = b->ui;
    lv_event_code_t code = lv_event_get_code(e);
    if (code == LV_EVENT_PRESSED) {
        if (!ui->dlg_ack)
            return;
        ui->hold_active = 1;
        ui->hold_start = lv_tick_get();
        if (!ui->hold_timer)
            ui->hold_timer = lv_timer_create(hold_timer_cb, 40, ui);
        if (ui->hold_bar)
            lv_obj_set_width(ui->hold_bar, LV_PCT(0));
    } else if (code == LV_EVENT_RELEASED || code == LV_EVENT_PRESS_LOST) {
        if (ui->hold_active) {
            ui->hold_active = 0;
            if (ui->hold_timer) {
                lv_timer_del(ui->hold_timer);
                ui->hold_timer = NULL;
            }
            if (ui->hold_bar)
                lv_obj_set_width(ui->hold_bar, LV_PCT(0));
        }
    }
}

static void add_hold_events(lv_obj_t *obj, ui_t *ui)
{
    ui_bind_t *b = (ui_bind_t *)calloc(1, sizeof(*b));
    if (!b)
        return;
    b->ui = ui;
    lv_obj_add_event_cb(obj, hold_event_cb, LV_EVENT_PRESSED, b);
    lv_obj_add_event_cb(obj, hold_event_cb, LV_EVENT_RELEASED, b);
    lv_obj_add_event_cb(obj, hold_event_cb, LV_EVENT_PRESS_LOST, b);
    lv_obj_add_event_cb(obj, bind_free_cb, LV_EVENT_DELETE, b);
}

/* ------------------------------------------------------------------ */
/* shared small widgets                                                */
/* ------------------------------------------------------------------ */

static void add_error_banner(ui_t *ui, lv_obj_t *parent)
{
    netrec_state_t *st = ui->st;
    if (!st->action_error[0])
        return;
    lv_obj_t *c = mk_base(parent);
    lv_obj_set_size(c, LV_PCT(100), 72);
    box(c, ui->th.danger_bg, ui->th.danger, 1);
    add_left_bar(c, ui->th.danger, 8);
    lv_obj_t *l = mk_lbl(c, st->action_error, F_SMALL, ui->th.danger_text);
    lv_obj_set_width(l, LV_PCT(100));
    lv_obj_set_style_pad_left(l, 20, 0);
    lv_obj_set_style_pad_right(l, 12, 0);
    lv_label_set_long_mode(l, LV_LABEL_LONG_WRAP);
    lv_obj_align(l, LV_ALIGN_LEFT_MID, 0, 0);
}

static void add_lock_note(ui_t *ui, lv_obj_t *parent, const char *text)
{
    lv_obj_t *c = mk_base(parent);
    lv_obj_set_size(c, LV_PCT(100), 56);
    box(c, ui->th.warn_bg, ui->th.warn, 1);
    add_left_bar(c, ui->th.warn, 6);
    lv_obj_t *ic = mk_lbl(c, ICON_LOCK, F_ICON_S, ui->th.warn_text);
    lv_obj_align(ic, LV_ALIGN_LEFT_MID, 16, 0);
    lv_obj_t *l = mk_lbl(c, text, F_SMALL, ui->th.warn_text);
    lv_obj_set_width(l, LV_PCT(100));
    lv_obj_set_style_pad_left(l, 58, 0);
    lv_obj_set_style_pad_right(l, 12, 0);
    lv_label_set_long_mode(l, LV_LABEL_LONG_CLIP);
    lv_obj_align(l, LV_ALIGN_LEFT_MID, 0, 0);
}

static lv_obj_t *mk_note_box(ui_t *ui, lv_obj_t *parent, const char *text,
                             lv_color_t bg, lv_color_t bar,
                             lv_color_t text_color, const lv_font_t *font)
{
    lv_obj_t *c = mk_base(parent);
    lv_obj_set_width(c, LV_PCT(100));
    lv_obj_set_height(c, LV_SIZE_CONTENT);
    box(c, bg, bar, 0);
    lv_obj_set_style_min_height(c, 56, 0);
    add_left_bar(c, bar, 8);
    lv_obj_t *l = mk_para(c, text, font, text_color);
    pad(l, 22, 12, 14, 12);
    lv_obj_set_width(l, LV_PCT(100));
    return c;
}

static lv_obj_t *mk_info_row(ui_t *ui, lv_obj_t *parent, const char *key,
                             const char *val, const lv_font_t *val_font,
                             lv_color_t val_color)
{
    lv_obj_t *r = mk_base(parent);
    lv_obj_set_width(r, LV_PCT(100));
    lv_obj_set_height(r, LV_SIZE_CONTENT);
    lv_obj_set_style_min_height(r, 54, 0);
    flex(r, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(r, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_START);
    pad(r, 6, 6, 6, 6);
    lv_obj_set_style_pad_column(r, 12, 0);
    lv_obj_t *k = mk_lbl(r, key, F_SMALL, ui->th.muted);
    lv_obj_set_width(k, 170);
    lv_label_set_long_mode(k, LV_LABEL_LONG_WRAP);
    lv_obj_t *v = mk_lbl(r, val, val_font, val_color);
    lv_obj_set_flex_grow(v, 1);
    lv_label_set_long_mode(v, LV_LABEL_LONG_WRAP);
    return r;
}

static lv_obj_t *mk_info_box(ui_t *ui, lv_obj_t *parent)
{
    lv_obj_t *b = mk_base(parent);
    lv_obj_set_width(b, LV_PCT(100));
    lv_obj_set_height(b, LV_SIZE_CONTENT);
    box(b, ui->th.surface, ui->th.border, 1);
    flex(b, LV_FLEX_FLOW_COLUMN);
    pad(b, 4, 4, 4, 4);
    return b;
}

static lv_obj_t *mk_check_row(ui_t *ui, lv_obj_t *parent, int checked,
                              const char *text, int kind, int arg,
                              lv_color_t color)
{
    lv_obj_t *r = mk_base(parent);
    lv_obj_set_width(r, LV_PCT(100));
    lv_obj_set_height(r, LV_SIZE_CONTENT);
    lv_obj_set_style_min_height(r, 88, 0);
    flex(r, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(r, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_START);
    pad(r, 10, 8, 10, 8);
    lv_obj_set_style_pad_column(r, 12, 0);
    lv_obj_add_flag(r, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_set_style_bg_opa(r, LV_OPA_TRANSP, 0);
    add_click(r, ui, kind, arg, NULL);
    lv_obj_t *bx = mk_base(r);
    lv_obj_set_size(bx, 52, 52);
    if (checked) {
        lv_obj_set_style_bg_color(bx, color, 0);
        lv_obj_set_style_bg_opa(bx, LV_OPA_COVER, 0);
        lv_obj_set_style_border_color(bx, color, 0);
        lv_obj_set_style_border_width(bx, 2, 0);
        lv_obj_set_style_border_opa(bx, LV_OPA_COVER, 0);
        lv_obj_set_style_radius(bx, 2, 0);
        lv_obj_t *ic = mk_lbl(bx, ICON_CHECK, F_ICON_S, lv_color_hex(0xFFFFFF));
        lv_obj_center(ic);
    } else {
        lv_obj_set_style_border_color(bx, color, 0);
        lv_obj_set_style_border_width(bx, 2, 0);
        lv_obj_set_style_border_opa(bx, LV_OPA_COVER, 0);
        lv_obj_set_style_radius(bx, 2, 0);
    }
    lv_obj_t *l = mk_lbl(r, text, F_BOLD, ui->th.text);
    lv_obj_set_flex_grow(l, 1);
    lv_label_set_long_mode(l, LV_LABEL_LONG_WRAP);
    return r;
}

static void wifi_bars(ui_t *ui, lv_obj_t *parent, int pct)
{
    lv_obj_t *boxo = mk_base(parent);
    lv_obj_set_size(boxo, 32, 36);
    flex(boxo, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(boxo, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_END,
                          LV_FLEX_ALIGN_END);
    lv_obj_set_style_pad_column(boxo, 3, 0);
    static const int hs[4] = { 10, 18, 26, 34 };
    for (int i = 0; i < 4; i++) {
        lv_obj_t *b = mk_base(boxo);
        lv_obj_set_size(b, 5, hs[i]);
        int on = pct >= (i + 1) * 25;
        lv_obj_set_style_bg_color(b, on ? ui->th.accent : ui->th.border, 0);
        lv_obj_set_style_bg_opa(b, LV_OPA_COVER, 0);
    }
}

static void fmt_time_short(uint64_t mtime, char *buf, size_t n)
{
    if (!mtime) {
        snprintf(buf, n, "--");
        return;
    }
    time_t t = (time_t)mtime;
    struct tm tmv;
    localtime_r(&t, &tmv);
    strftime(buf, n, "%m-%d %H:%M", &tmv);
}

static int find_ap_idx(ui_t *ui, const char *ssid)
{
    netrec_state_t *st = ui->st;
    for (int i = 0; i < st->wifi_ap_count; i++)
        if (strcmp(st->wifi_aps[i].ssid, ssid) == 0)
            return i;
    return -1;
}

static int find_backup_idx(ui_t *ui, const char *name)
{
    netrec_state_t *st = ui->st;
    for (int i = 0; i < st->backup_count; i++)
        if (strcmp(st->backups[i].name, name) == 0)
            return i;
    return -1;
}

static const char *path_dir_short(const char *path)
{
    if (!path)
        return "";
    if (strstr(path, "/cache/images"))
        return "/cache/images";
    if (strstr(path, "/cache/backups"))
        return "/cache/backups";
    if (strncmp(path, "/images", 7) == 0)
        return "/images";
    return path;
}

/* ------------------------------------------------------------------ */
/* top bar                                                             */
/* ------------------------------------------------------------------ */

static void click_cb(lv_event_t *e);

static void add_click(lv_obj_t *obj, ui_t *ui, int kind, int arg,
                      const char *str)
{
    ui_bind_t *b = (ui_bind_t *)calloc(1, sizeof(*b));
    if (!b)
        return;
    b->ui = ui;
    b->kind = kind;
    b->arg = arg;
    if (str)
        netrec_strcpy(b->str, sizeof(b->str), str);
    lv_obj_add_flag(obj, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_event_cb(obj, click_cb, LV_EVENT_CLICKED, b);
    lv_obj_add_event_cb(obj, bind_free_cb, LV_EVENT_DELETE, b);
}

static void build_topbar(ui_t *ui, lv_obj_t *root)
{
    netrec_state_t *st = ui->st;
    lv_obj_t *bar = mk_base(root);
    lv_obj_set_size(bar, SCREEN_W, TOPBAR_H);
    lv_obj_set_pos(bar, 0, 0);
    flex(bar, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(bar, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    pad(bar, 24, 0, 24, 0);
    lv_obj_set_style_pad_column(bar, 12, 0);

    if (ui->screen != NETREC_SCREEN_HOME) {
        lv_obj_t *back = mk_icon_btn(ui, bar, ICON_BACK, BS_NORMAL);
        add_click(back, ui, CK_BACK, 0, NULL);
    }

    lv_obj_t *tc = mk_base(bar);
    lv_obj_set_flex_grow(tc, 1);
    lv_obj_set_height(tc, TOPBAR_H);
    flex(tc, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(tc, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_CENTER);
    const char *title = S_BRAND;
    const char *sub = T(ui, "恢复环境", "RECOVERY ENVIRONMENT");
    switch (ui->screen) {
    case NETREC_SCREEN_CONNECT:
        title = T(ui, "连接与传输", "Connect & Transfer");
        sub = T(ui, "NETWORK & TRANSFER", "NETWORK & TRANSFER");
        break;
    case NETREC_SCREEN_FLASH:
        title = T(ui, "镜像与刷写", "Images & Flash");
        sub = T(ui, "IMAGES & FLASH", "IMAGES & FLASH");
        break;
    case NETREC_SCREEN_BACKUP:
        title = T(ui, "备份与恢复", "Backup & Restore");
        sub = T(ui, "BACKUP & RESTORE", "BACKUP & RESTORE");
        break;
    case NETREC_SCREEN_SETTINGS:
        title = T(ui, "系统与设置", "System & Settings");
        sub = T(ui, "SYSTEM & SETTINGS", "SYSTEM & SETTINGS");
        break;
    default:
        break;
    }
    mk_lbl(tc, title, F_TITLE, ui->th.text);
    mk_lbl(tc, sub, F_SMALL, ui->th.muted);

    /* network status pill */
    lv_obj_t *pill = mk_base(bar);
    lv_obj_set_size(pill, 300, 60);
    box(pill, ui->th.surface, ui->th.border, 1);
    flex(pill, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(pill, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    pad(pill, 14, 0, 12, 0);
    lv_obj_set_style_pad_column(pill, 8, 0);
    lv_obj_t *sq = mk_base(pill);
    lv_obj_set_size(sq, 12, 12);
    lv_color_t pc = ui->th.muted;
    char ptxt[96];
    if (ui_lock_busy(ui)) {
        /* keep the other end aware of an ongoing operation on every page */
        pc = ui->th.warn;
        if (strcmp(st->lock_owner, "web") == 0)
            F(ui, ptxt, sizeof(ptxt), "网页端正在操作", "Web console busy");
        else if (st->lock_message[0])
            snprintf(ptxt, sizeof(ptxt), "%s", st->lock_message);
        else
            F(ui, ptxt, sizeof(ptxt), "设备正在操作", "Device busy");
    } else if (st->wifi_rebooting) {
        pc = ui->th.warn;
        F(ui, ptxt, sizeof(ptxt), "正在重启…", "Rebooting…");
    } else if (st->wifi_connecting || st->wifi == NETREC_WIFI_CONNECTING) {
        pc = ui->th.warn;
        F(ui, ptxt, sizeof(ptxt), "连接中…", "Connecting…");
    } else if (st->wifi == NETREC_WIFI_UP) {
        pc = ui->th.ok;
        if (st->ip[0])
            F(ui, ptxt, sizeof(ptxt), "已连接 · %s", "Online · %s", st->ip);
        else
            F(ui, ptxt, sizeof(ptxt), "已连接", "Online");
    } else if (st->wifi == NETREC_WIFI_FAIL) {
        pc = ui->th.danger;
        F(ui, ptxt, sizeof(ptxt), "连接失败", "Offline");
    } else {
        pc = ui->th.danger;
        F(ui, ptxt, sizeof(ptxt), "未连接", "Not connected");
    }
    lv_obj_set_style_bg_color(sq, pc, 0);
    lv_obj_set_style_bg_opa(sq, LV_OPA_COVER, 0);
    lv_obj_t *pl = mk_lbl(pill, ptxt, F_SMALL, ui->th.text);
    lv_obj_set_flex_grow(pl, 1);
    lv_label_set_long_mode(pl, LV_LABEL_LONG_CLIP);

    lv_obj_t *theme = mk_icon_btn(ui, bar, ui->light ? ICON_DARK_MODE
                                                     : ICON_LIGHT_MODE,
                                  BS_NORMAL);
    add_click(theme, ui, CK_THEME, ui->light ? 0 : 1, NULL);
}

/* ------------------------------------------------------------------ */
/* HOME                                                                */
/* ------------------------------------------------------------------ */

static lv_obj_t *mk_tile(ui_t *ui, lv_obj_t *parent, const char *icon,
                         const char *title, const char *num, lv_color_t color,
                         int screen)
{
    lv_obj_t *t = lv_btn_create(parent);
    lv_obj_remove_style_all(t);
    box(t, ui->th.card, ui->th.border, 1);
    lv_obj_set_flex_grow(t, 1);
    lv_obj_set_height(t, LV_PCT(100));
    flex(t, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(t, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    pad(t, 32, 12, 22, 12);
    lv_obj_set_style_pad_column(t, 16, 0);
    add_left_bar(t, color, 8);
    add_click(t, ui, CK_NAV, screen, NULL);
    lv_obj_t *ic = mk_lbl(t, icon, F_ICON, color);
    lv_obj_set_width(ic, 72);
    lv_obj_t *tl = mk_lbl(t, title, F_TITLE, ui->th.text);
    lv_obj_set_flex_grow(tl, 1);
    lv_label_set_long_mode(tl, LV_LABEL_LONG_WRAP);
    lv_obj_t *nc = mk_base(t);
    lv_obj_set_size(nc, 48, 48);
    flex(nc, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(nc, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_END,
                          LV_FLEX_ALIGN_END);
    mk_lbl(nc, num, F_SMALL, ui->th.muted);
    lv_obj_t *ar = mk_lbl(nc, ICON_CHEVRON, F_ICON_S, ui->th.muted);
    (void)ar;
    return t;
}

static void build_home(ui_t *ui, lv_obj_t *parent)
{
    netrec_state_t *st = ui->st;
    lv_obj_set_style_pad_top(parent, 12, 0);

    /* hero connect card */
    lv_obj_t *hero = mk_card(ui, parent);
    lv_obj_set_size(hero, LV_PCT(100), 540);
    add_left_bar(hero, ui->th.accent, 10);
    lv_obj_t *hc = mk_base(hero);
    lv_obj_set_size(hc, LV_PCT(100), LV_PCT(100));
    flex(hc, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(hc, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_START);
    pad(hc, 26, 14, 22, 14);
    lv_obj_set_style_pad_row(hc, 6, 0);

    lv_obj_t *head = mk_base(hc);
    lv_obj_set_size(head, LV_PCT(100), 88);
    flex(head, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(head, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(head, 10, 0);
    lv_obj_t *tcol = mk_base(head);
    lv_obj_set_flex_grow(tcol, 1);
    lv_obj_set_height(tcol, 84);
    flex(tcol, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(tcol, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_CENTER);
    mk_lbl(tcol, T(ui, "连接电脑", "Connect from PC"), F_TITLE, ui->th.text);
    mk_lbl(tcol, "CONNECT FROM PC", F_SMALL, ui->th.muted);

    lv_obj_t *badge = mk_base(head);
    lv_obj_set_height(badge, 56);
    box(badge, ui->th.surface, ui->th.ok, 1);
    flex(badge, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(badge, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    pad(badge, 12, 0, 12, 0);
    lv_obj_set_style_pad_column(badge, 8, 0);
    lv_obj_t *bsq = mk_base(badge);
    lv_obj_set_size(bsq, 10, 10);
    lv_obj_set_style_bg_color(bsq, ui->th.ok_text, 0);
    lv_obj_set_style_bg_opa(bsq, LV_OPA_COVER, 0);
    int both_up = st->ssh_up && st->web_up;
    mk_lbl(badge, both_up ? T(ui, "SSH 与 Web 运行中", "SSH & Web running")
                          : T(ui, "服务未全部运行", "Service not ready"),
           F_SMALL, both_up ? ui->th.ok_text : ui->th.warn_text);

    lv_obj_t *info = mk_icon_btn(ui, head, ICON_INFO, BS_OUTLINE);
    add_click(info, ui, CK_OPEN_DLG, DLG_HOME_INFO, NULL);

    mk_lbl(hc, T(ui, "SSH 命令 · SSH COMMAND", "SSH COMMAND"),
           F_SMALL, ui->th.muted);
    char buf[256];
    F(ui, buf, sizeof(buf), "ssh root@%s", "ssh root@%s",
      st->ip[0] ? st->ip : "192.168.2.240");
    lv_obj_t *ssh = mk_lbl(hc, buf, F_TITLE, ui->th.text);
    lv_obj_set_width(ssh, LV_PCT(100));
    lv_label_set_long_mode(ssh, LV_LABEL_LONG_CLIP);
    F(ui, buf, sizeof(buf), "端口 %d / %d", "Port %d / %d",
      st->ssh_port, st->ssh_port_alt);
    mk_lbl(hc, buf, F_SMALL, ui->th.muted);

    lv_obj_t *div = mk_base(hc);
    lv_obj_set_size(div, LV_PCT(100), 1);
    lv_obj_set_style_bg_color(div, ui->th.border, 0);
    lv_obj_set_style_bg_opa(div, LV_OPA_COVER, 0);

    mk_lbl(hc, T(ui, "连接码 · SSH 密码 / Web PIN",
                 "Connection code · SSH password / Web PIN"),
           F_SMALL, ui->th.muted);
    lv_obj_t *codes = mk_base(hc);
    lv_obj_set_size(codes, LV_PCT(100), 96);
    flex(codes, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(codes, 10, 0);
    const char *code = st->ssh_code[0] ? st->ssh_code : "000000";
    for (int i = 0; i < 6; i++) {
        lv_obj_t *b = mk_base(codes);
        lv_obj_set_size(b, 64, 96);
        box(b, ui->th.surface, ui->th.border, 1);
        lv_obj_set_style_border_color(b, ui->th.accent, 0);
        lv_obj_set_style_border_width(b, 4, 0);
        lv_obj_t *l = mk_lbl(b, (char[]){ code[i] ? code[i] : '0', 0 },
                             F_HERO, ui->th.text);
        lv_obj_center(l);
    }

    mk_lbl(hc, T(ui, "Web 管理地址 · WEB CONSOLE", "WEB CONSOLE"),
           F_SMALL, ui->th.muted);
    F(ui, buf, sizeof(buf), "http://%s:%d", "http://%s:%d",
      st->ip[0] ? st->ip : "192.168.2.240", st->web_port ? st->web_port : 8080);
    lv_obj_t *url = mk_lbl(hc, buf, F_BOLD32, ui->th.accent);
    lv_obj_set_width(url, LV_PCT(100));
    lv_label_set_long_mode(url, LV_LABEL_LONG_CLIP);

    /* status tiles */
    lv_obj_t *srow = mk_base(parent);
    lv_obj_set_size(srow, LV_PCT(100), 196);
    flex(srow, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(srow, 14, 0);

    lv_obj_t *t1 = mk_card(ui, srow);
    lv_obj_set_height(t1, LV_PCT(100));
    lv_obj_set_flex_grow(t1, 1);
    lv_obj_t *t1c = mk_base(t1);
    lv_obj_set_size(t1c, LV_PCT(100), LV_PCT(100));
    flex(t1c, LV_FLEX_FLOW_COLUMN);
    pad(t1c, 16, 12, 16, 10);
    lv_obj_set_style_pad_row(t1c, 4, 0);
    lv_obj_t *r1 = mk_base(t1c);
    lv_obj_set_size(r1, LV_PCT(100), 36);
    flex(r1, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(r1, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(r1, 6, 0);
    mk_lbl(r1, ICON_WIFI, F_ICON_S, ui->th.accent);
    mk_lbl(r1, "Wi-Fi", F_SMALL, ui->th.muted);
    if (st->wifi == NETREC_WIFI_UP) {
        lv_obj_t *big = mk_lbl(t1c, st->ssid[0] ? st->ssid : "—",
                               F_BOLD32, ui->th.text);
        lv_obj_set_width(big, LV_PCT(100));
        lv_label_set_long_mode(big, LV_LABEL_LONG_CLIP);
        F(ui, buf, sizeof(buf), "信号 %d%%", "Signal %d%%",
          st->wifi_signal >= 0 ? st->wifi_signal : 0);
        mk_para(t1c, buf, F_SMALL, ui->th.muted);
        F(ui, buf, sizeof(buf), "IP %s", "IP %s", st->ip[0] ? st->ip : "—");
        mk_para(t1c, buf, F_SMALL, ui->th.muted);
    } else {
        mk_lbl(t1c, T(ui, "未连接", "Not connected"), F_BOLD32,
               ui->th.danger_text);
        F(ui, buf, sizeof(buf), "请到连接与传输页设置", "Open Connect to set up");
        mk_para(t1c, buf, F_SMALL, ui->th.muted);
    }

    lv_obj_t *t2 = mk_card(ui, srow);
    lv_obj_set_height(t2, LV_PCT(100));
    lv_obj_set_flex_grow(t2, 1);
    lv_obj_t *t2c = mk_base(t2);
    lv_obj_set_size(t2c, LV_PCT(100), LV_PCT(100));
    flex(t2c, LV_FLEX_FLOW_COLUMN);
    pad(t2c, 16, 12, 16, 10);
    lv_obj_set_style_pad_row(t2c, 4, 0);
    lv_obj_t *r2 = mk_base(t2c);
    lv_obj_set_size(r2, LV_PCT(100), 36);
    flex(r2, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(r2, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(r2, 6, 0);
    mk_lbl(r2, ICON_SDCARD, F_ICON_S, ui->th.accent);
    mk_lbl(r2, T(ui, "存储 · /cache", "Storage · /cache"), F_SMALL, ui->th.muted);
    char sz[32];
    netrec_fmt_size(st->cache_free ? st->cache_free : st->free_space, sz, sizeof(sz));
    F(ui, buf, sizeof(buf), "可用 %s", "Free %s", sz);
    mk_lbl(t2c, buf, F_BOLD32, ui->th.text);
    F(ui, buf, sizeof(buf), "镜像 %d 个 · 备份 %d 个", "Images %d · Backups %d",
      st->images_count ? st->images_count : st->image_count,
      st->backups_count ? st->backups_count : st->backup_count);
    mk_para(t2c, buf, F_SMALL, ui->th.muted);

    lv_obj_t *t3 = mk_card(ui, srow);
    lv_obj_set_height(t3, LV_PCT(100));
    lv_obj_set_flex_grow(t3, 1);
    lv_obj_t *t3c = mk_base(t3);
    lv_obj_set_size(t3c, LV_PCT(100), LV_PCT(100));
    flex(t3c, LV_FLEX_FLOW_COLUMN);
    pad(t3c, 16, 12, 16, 10);
    lv_obj_set_style_pad_row(t3c, 4, 0);
    lv_obj_t *r3 = mk_base(t3c);
    lv_obj_set_size(r3, LV_PCT(100), 36);
    flex(r3, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(r3, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(r3, 6, 0);
    mk_lbl(r3, ICON_NETCHECK, F_ICON_S, ui->th.accent);
    mk_lbl(r3, T(ui, "服务", "Services"), F_SMALL, ui->th.muted);
    mk_lbl(t3c, st->ssh_up ? T(ui, "SSH 运行中", "SSH running")
                           : T(ui, "SSH 未运行", "SSH stopped"),
           F_BOLD32, st->ssh_up ? ui->th.ok_text : ui->th.danger_text);
    F(ui, buf, sizeof(buf), "Web %s · :%d", "Web %s · :%d",
      st->web_up ? T(ui, "运行中", "running") : T(ui, "未运行", "stopped"),
      st->web_port ? st->web_port : 8080);
    mk_para(t3c, buf, F_SMALL, ui->th.muted);

    /* 4 task tiles */
    lv_obj_t *tiles = mk_base(parent);
    lv_obj_set_width(tiles, LV_PCT(100));
    lv_obj_set_flex_grow(tiles, 1);
    flex(tiles, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_style_pad_row(tiles, 14, 0);
    lv_obj_t *row1 = mk_base(tiles);
    lv_obj_set_size(row1, LV_PCT(100), 0);
    lv_obj_set_flex_grow(row1, 1);
    flex(row1, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(row1, 14, 0);
    mk_tile(ui, row1, ICON_WIFI, T(ui, "连接与传输", "Connect & Transfer"),
            "01", ui->th.accent, NETREC_SCREEN_CONNECT);
    mk_tile(ui, row1, ICON_DOWNLOAD, T(ui, "镜像与刷写", "Images & Flash"),
            "02", ui->th.ok, NETREC_SCREEN_FLASH);
    lv_obj_t *row2 = mk_base(tiles);
    lv_obj_set_size(row2, LV_PCT(100), 0);
    lv_obj_set_flex_grow(row2, 1);
    flex(row2, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(row2, 14, 0);
    mk_tile(ui, row2, ICON_BACKUP, T(ui, "备份与恢复", "Backup & Restore"),
            "03", lv_color_hex(0x0099BC), NETREC_SCREEN_BACKUP);
    mk_tile(ui, row2, ICON_SETTINGS, T(ui, "系统与设置", "System & Settings"),
            "04", ui->th.warn, NETREC_SCREEN_SETTINGS);

    /* reboot button */
    lv_obj_t *rb = mk_btn_raw(ui, parent, BS_OUTLINE_DANGER, 104, 0);
    lv_obj_set_width(rb, LV_PCT(100));
    mk_lbl(rb, ICON_POWER, F_ICON, ui->th.danger_text);
    mk_lbl(rb, T(ui, "重启回 Android", "Reboot to Android"), F_BOLD32,
           ui->th.danger_text);
    add_click(rb, ui, CK_REBOOT_OPEN, 0, NULL);
}

/* ------------------------------------------------------------------ */
/* CONNECT                                                             */
/* ------------------------------------------------------------------ */

static const char *sec_meta(ui_t *ui, const netrec_ap_t *ap, char *buf, size_t n)
{
    const char *freq = ap->freq >= 5000 ? "5 GHz" : "2.4 GHz";
    snprintf(buf, n, "%s · %s", ap->security[0] ? ap->security : "OPEN", freq);
    (void)ui;
    return buf;
}

static void build_connect(ui_t *ui, lv_obj_t *parent)
{
    netrec_state_t *st = ui->st;
    char buf[256];
    add_error_banner(ui, parent);

    /* current connection card */
    lv_obj_t *conn = mk_card(ui, parent);
    lv_obj_set_size(conn, LV_PCT(100), 280);
    lv_obj_t *cc = mk_base(conn);
    lv_obj_set_size(cc, LV_PCT(100), LV_PCT(100));
    flex(cc, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(cc, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    pad(cc, 20, 12, 20, 12);
    lv_obj_set_style_pad_column(cc, 16, 0);

    lv_obj_t *left = mk_base(cc);
    lv_obj_set_flex_grow(left, 1);
    lv_obj_set_height(left, LV_PCT(100));
    flex(left, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(left, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_row(left, 4, 0);
    int up = st->wifi == NETREC_WIFI_UP;
    mk_lbl(left, up ? T(ui, "当前已连接 · CONNECTED", "CONNECTED")
                    : T(ui, "当前未连接 · DISCONNECTED", "DISCONNECTED"),
           F_SMALL, up ? ui->th.ok_text : ui->th.danger_text);
    lv_obj_t *ss = mk_lbl(left, st->ssid[0] ? st->ssid : T(ui, "未连接", "Not connected"),
                          F_TITLE, ui->th.text);
    lv_obj_set_width(ss, LV_PCT(100));
    lv_label_set_long_mode(ss, LV_LABEL_LONG_CLIP);
    F(ui, buf, sizeof(buf), "信号 %d%%", "Signal %d%%",
      st->wifi_signal >= 0 ? st->wifi_signal : 0);
    mk_lbl(left, buf, F_BODY, ui->th.text);
    F(ui, buf, sizeof(buf), "IP 地址  %s", "IP address  %s",
      st->ip[0] ? st->ip : "—");
    mk_lbl(left, buf, F_BODY, ui->th.text);
    F(ui, buf, sizeof(buf), "网关  %s", "Gateway  %s",
      st->gateway[0] ? st->gateway : "—");
    mk_lbl(left, buf, F_BODY, ui->th.text);

    lv_obj_t *vdiv = mk_base(cc);
    lv_obj_set_size(vdiv, 1, LV_PCT(100));
    lv_obj_set_style_bg_color(vdiv, ui->th.border, 0);
    lv_obj_set_style_bg_opa(vdiv, LV_OPA_COVER, 0);

    lv_obj_t *right = mk_base(cc);
    lv_obj_set_width(right, 470);
    lv_obj_set_height(right, LV_PCT(100));
    flex(right, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(right, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_row(right, 4, 0);
    mk_lbl(right, T(ui, "连接码 · SSH 密码 / Web PIN",
                    "Code · SSH password / Web PIN"), F_SMALL, ui->th.muted);
    lv_obj_t *codes = mk_base(right);
    lv_obj_set_size(codes, LV_PCT(100), 68);
    flex(codes, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(codes, 6, 0);
    const char *code = st->ssh_code[0] ? st->ssh_code : "000000";
    for (int i = 0; i < 6; i++) {
        lv_obj_t *b = mk_base(codes);
        lv_obj_set_size(b, 52, 68);
        box(b, ui->th.surface, ui->th.border, 1);
        lv_obj_set_style_border_color(b, ui->th.accent, 0);
        lv_obj_set_style_border_width(b, 3, 0);
        lv_obj_t *l = mk_lbl(b, (char[]){ code[i] ? code[i] : '0', 0 },
                             F_BOLD32, ui->th.text);
        lv_obj_center(l);
    }
    F(ui, buf, sizeof(buf), "ssh root@%s", "ssh root@%s",
      st->ip[0] ? st->ip : "192.168.2.240");
    lv_obj_t *sl = mk_lbl(right, buf, F_BOLD, ui->th.text);
    lv_obj_set_width(sl, LV_PCT(100));
    lv_label_set_long_mode(sl, LV_LABEL_LONG_CLIP);
    F(ui, buf, sizeof(buf), "SSH 端口 %d / %d", "SSH ports %d / %d",
      st->ssh_port, st->ssh_port_alt);
    mk_lbl(right, buf, F_SMALL, ui->th.muted);
    F(ui, buf, sizeof(buf), "http://%s:%d", "http://%s:%d",
      st->ip[0] ? st->ip : "192.168.2.240", st->web_port ? st->web_port : 8080);
    lv_obj_t *wl = mk_lbl(right, buf, F_BOLD, ui->th.accent);
    lv_obj_set_width(wl, LV_PCT(100));
    lv_label_set_long_mode(wl, LV_LABEL_LONG_CLIP);

    if (st->wifi_rebooting) {
        lv_obj_t *c = mk_note_box(ui, parent,
            T(ui, "设备正在保存设置并重启，约 20 秒后完成；期间 SSH 与网页会断开，重启后连接码会更新。",
               "Saving settings and rebooting (~20 s). SSH and Web will disconnect; the code changes after reboot."),
            ui->th.warn_bg, ui->th.warn, ui->th.warn_text, F_SMALL);
        lv_obj_set_height(c, 64);
    } else if (st->wifi_connecting) {
        F(ui, buf, sizeof(buf), "正在连接 %s，请稍候…", "Connecting to %s…",
          st->wifi_target_ssid[0] ? st->wifi_target_ssid : st->ssid);
        lv_obj_t *c = mk_note_box(ui, parent, buf, ui->th.accent_soft,
                                  ui->th.accent, ui->th.text, F_SMALL);
        lv_obj_set_height(c, 64);
    }

    /* service strip */
    lv_obj_t *svc = mk_base(parent);
    lv_obj_set_size(svc, LV_PCT(100), 88);
    flex(svc, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(svc, 14, 0);
    for (int i = 0; i < 2; i++) {
        int on = i == 0 ? st->ssh_up : st->web_up;
        lv_obj_t *s = mk_card(ui, svc);
        lv_obj_set_height(s, LV_PCT(100));
        lv_obj_set_flex_grow(s, 1);
        lv_obj_t *sc = mk_base(s);
        lv_obj_set_size(sc, LV_PCT(100), LV_PCT(100));
        flex(sc, LV_FLEX_FLOW_ROW);
        lv_obj_set_flex_align(sc, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                              LV_FLEX_ALIGN_CENTER);
        pad(sc, 16, 0, 16, 0);
        lv_obj_set_style_pad_column(sc, 8, 0);
        mk_lbl(sc, on ? ICON_CHECK : ICON_ERROR, F_ICON,
               on ? ui->th.ok_text : ui->th.danger_text);
        mk_lbl(sc, i == 0 ? (on ? T(ui, "SSH 运行中", "SSH running")
                                : T(ui, "SSH 未运行", "SSH stopped"))
                          : (on ? T(ui, "Web 运行中", "Web running")
                                : T(ui, "Web 未运行", "Web stopped")),
               F_BOLD, on ? ui->th.text : ui->th.danger_text);
        lv_obj_t *sp = mk_base(sc);
        lv_obj_set_flex_grow(sp, 1);
        if (i == 0)
            F(ui, buf, sizeof(buf), "端口 %d / %d", "Ports %d / %d",
              st->ssh_port, st->ssh_port_alt);
        else
            F(ui, buf, sizeof(buf), ":%d", ":%d",
              st->web_port ? st->web_port : 8080);
        mk_lbl(sc, buf, F_SMALL, ui->th.muted);
    }

    /* wifi head */
    lv_obj_t *wh = mk_base(parent);
    lv_obj_set_size(wh, LV_PCT(100), 88);
    flex(wh, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(wh, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(wh, 12, 0);
    lv_obj_t *wt = mk_lbl(wh, T(ui, "Wi-Fi 网络", "Wi-Fi networks"), F_TITLE,
                          ui->th.text);
    lv_obj_set_flex_grow(wt, 1);
    lv_obj_t *rf = mk_btn_icon(ui, wh, ICON_REFRESH,
                               T(ui, "刷新", "Refresh"), BS_NORMAL, 88);
    add_click(rf, ui, CK_ACTION, NETREC_ACT_WIFI_SCAN, NULL);

    /* wifi list */
    lv_obj_t *list = mk_base(parent);
    lv_obj_set_size(list, LV_PCT(100), 300);
    flex(list, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_style_pad_row(list, 8, 0);
    lv_obj_add_flag(list, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scroll_dir(list, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(list, LV_SCROLLBAR_MODE_OFF);

    if (!ui->sel_ssid[0]) {
        for (int i = 0; i < st->wifi_ap_count; i++) {
            if (st->wifi_aps[i].connected) {
                netrec_strcpy(ui->sel_ssid, sizeof(ui->sel_ssid),
                              st->wifi_aps[i].ssid);
                break;
            }
        }
        if (!ui->sel_ssid[0] && st->wifi_ap_count > 0)
            netrec_strcpy(ui->sel_ssid, sizeof(ui->sel_ssid),
                          st->wifi_aps[0].ssid);
    }

    if (st->wifi_scanning && st->wifi_ap_count == 0) {
        mk_para(list, T(ui, "正在扫描附近的网络…", "Scanning nearby networks…"),
                F_BODY, ui->th.muted);
    } else if (st->wifi_ap_count == 0) {
        mk_para(list, T(ui, "还没有扫描结果，点「刷新」搜索附近的 Wi-Fi。",
                        "No scan results yet. Tap Refresh to search."),
                F_BODY, ui->th.muted);
    }
    for (int i = 0; i < st->wifi_ap_count; i++) {
        netrec_ap_t *ap = &st->wifi_aps[i];
        int selected = strcmp(ap->ssid, ui->sel_ssid) == 0;
        lv_obj_t *row = lv_btn_create(list);
        lv_obj_remove_style_all(row);
        box(row, selected ? ui->th.surface : ui->th.card,
            selected ? ui->th.accent : ui->th.border, selected ? 2 : 1);
        lv_obj_set_size(row, LV_PCT(100), 92);
        flex(row, LV_FLEX_FLOW_ROW);
        lv_obj_set_flex_align(row, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                              LV_FLEX_ALIGN_CENTER);
        pad(row, 12, 0, 10, 0);
        lv_obj_set_style_pad_column(row, 8, 0);
        add_click(row, ui, CK_AP_SELECT, i, ap->ssid);
        wifi_bars(ui, row, ap->pct);
        lv_obj_t *mc = mk_base(row);
        lv_obj_set_flex_grow(mc, 1);
        lv_obj_set_height(mc, 72);
        flex(mc, LV_FLEX_FLOW_COLUMN);
        lv_obj_set_flex_align(mc, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START,
                              LV_FLEX_ALIGN_CENTER);
        lv_obj_t *nm = mk_lbl(mc, ap->ssid, F_BOLD, ui->th.text);
        lv_obj_set_width(nm, LV_PCT(100));
        lv_label_set_long_mode(nm, LV_LABEL_LONG_CLIP);
        mk_lbl(mc, sec_meta(ui, ap, buf, sizeof(buf)), F_SMALL, ui->th.muted);
        if (ap->connected) {
            lv_obj_t *tag = mk_base(row);
            lv_obj_set_height(tag, 40);
            box(tag, ui->th.surface, ui->th.ok, 1);
            lv_obj_set_style_pad_left(tag, 8, 0);
            lv_obj_set_style_pad_right(tag, 8, 0);
            lv_obj_t *tl = mk_lbl(tag, T(ui, "已连接", "Connected"), F_SMALL,
                                  ui->th.ok_text);
            lv_obj_center(tl);
        } else if (selected) {
            lv_obj_t *tag = mk_base(row);
            lv_obj_set_height(tag, 40);
            box(tag, ui->th.accent_soft, ui->th.accent, 1);
            lv_obj_set_style_pad_left(tag, 8, 0);
            lv_obj_set_style_pad_right(tag, 8, 0);
            lv_obj_t *tl = mk_lbl(tag, T(ui, "已选择", "Selected"), F_SMALL,
                                  ui->th.accent);
            lv_obj_center(tl);
        }
        if (strcmp(ap->security, "OPEN") != 0)
            mk_lbl(row, ICON_LOCK, F_ICON_S, ui->th.muted);
        int locked = ui_lock_busy(ui) || st->wifi_rebooting || st->wifi_connecting;
        if (ap->connected) {
            lv_obj_t *b = mk_btn_ex(ui, row,
                                    T(ui, "断开并重启", "Disconnect"),
                                    BS_OUTLINE_DANGER, 88, locked, 1);
            lv_obj_set_style_pad_left(b, 10, 0);
            lv_obj_set_style_pad_right(b, 10, 0);
            add_click(b, ui, CK_AP_BTN, i, ap->ssid);
        } else {
            lv_obj_t *b = mk_btn_ex(ui, row, T(ui, "连接", "Connect"),
                                    selected ? BS_ACCENT : BS_NORMAL, 88,
                                    locked, 1);
            lv_obj_set_style_pad_left(b, 12, 0);
            lv_obj_set_style_pad_right(b, 12, 0);
            add_click(b, ui, CK_AP_BTN, i, ap->ssid);
        }
    }

    /* password / keyboard card */
    lv_obj_t *pw = mk_card(ui, parent);
    lv_obj_set_width(pw, LV_PCT(100));
    lv_obj_set_flex_grow(pw, 1);
    lv_obj_t *pc = mk_base(pw);
    lv_obj_set_size(pc, LV_PCT(100), LV_PCT(100));
    flex(pc, LV_FLEX_FLOW_COLUMN);
    pad(pc, 16, 10, 16, 12);
    lv_obj_set_style_pad_row(pc, 6, 0);

    int api = find_ap_idx(ui, ui->sel_ssid);
    if (api < 0) {
        mk_para(pc, T(ui, "请选择或刷新 Wi-Fi 网络。",
                      "Select or refresh a Wi-Fi network."),
                F_BODY, ui->th.muted);
    } else {
        netrec_ap_t *ap = &st->wifi_aps[api];
        lv_obj_t *ph = mk_base(pc);
        lv_obj_set_size(ph, LV_PCT(100), 40);
        flex(ph, LV_FLEX_FLOW_ROW);
        lv_obj_set_flex_align(ph, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                              LV_FLEX_ALIGN_CENTER);
        lv_obj_set_style_pad_column(ph, 10, 0);
        lv_obj_t *pn = mk_lbl(ph, ap->ssid, F_BOLD, ui->th.text);
        lv_obj_set_flex_grow(pn, 1);
        lv_label_set_long_mode(pn, LV_LABEL_LONG_CLIP);
        F(ui, buf, sizeof(buf), "%s · 输入密码", "%s · Enter password",
          ap->security[0] ? ap->security : "OPEN");
        mk_lbl(ph, buf, F_SMALL, ui->th.muted);

        lv_obj_t *inp = mk_base(pc);
        lv_obj_set_size(inp, LV_PCT(100), 88);
        box(inp, ui->th.surface, ui->th.border, 1);
        lv_obj_set_style_border_color(inp, ui->th.accent, 0);
        lv_obj_set_style_border_width(inp, 2, 0);
        flex(inp, LV_FLEX_FLOW_ROW);
        lv_obj_set_flex_align(inp, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                              LV_FLEX_ALIGN_CENTER);
        pad(inp, 14, 0, 4, 0);
        lv_obj_t *iv = mk_lbl(inp, "", F_TITLE, ui->th.text);
        lv_obj_set_flex_grow(iv, 1);
        lv_label_set_long_mode(iv, LV_LABEL_LONG_CLIP);
        if (!ui->psk[0]) {
            lv_label_set_text(iv, T(ui, "输入 Wi-Fi 密码", "Enter Wi-Fi password"));
            lv_obj_set_style_text_font(iv, F_BODY, 0);
            lv_obj_set_style_text_color(iv, ui->th.muted, 0);
        } else if (ui->kb_show_pw) {
            lv_label_set_text(iv, ui->psk);
        } else {
            char dots[70];
            size_t n = strlen(ui->psk);
            if (n > 60) n = 60;
            for (size_t k = 0; k < n; k++)
                dots[k] = '*';
            dots[n] = '\0';
            lv_label_set_text(iv, dots);
        }
        lv_obj_t *eye = mk_icon_btn(ui, inp,
                                    ui->kb_show_pw ? ICON_VISIBILITY
                                                   : ICON_VISIBILITY_OFF,
                                    BS_NORMAL);
        add_click(eye, ui, CK_KB_EYE, 0, NULL);

        if (ui->hint[0]) {
            lv_obj_t *hl = mk_lbl(pc, ui->hint, F_SMALL, ui->th.warn_text);
            lv_obj_set_width(hl, LV_PCT(100));
            lv_label_set_long_mode(hl, LV_LABEL_LONG_CLIP);
        }

        /* keyboard: 4 rows x 10 columns, every key >= 88 px */
        lv_obj_t *kb = mk_base(pc);
        lv_obj_set_width(kb, LV_PCT(100));
        lv_obj_set_flex_grow(kb, 1);
        flex(kb, LV_FLEX_FLOW_COLUMN);
        lv_obj_set_style_pad_row(kb, 6, 0);
        static const char *r1 = "qwertyuiop";
        static const char *r2 = "asdfghjkl";
        static const char *r3 = "zxcvbnm";
        const char *rows[3] = { r1, r2, r3 };
        for (int r = 0; r < 3; r++) {
            lv_obj_t *kr = mk_base(kb);
            lv_obj_set_size(kr, LV_PCT(100), 0);
            lv_obj_set_flex_grow(kr, 1);
            flex(kr, LV_FLEX_FLOW_ROW);
            lv_obj_set_style_pad_column(kr, 6, 0);
            const char *s = rows[r];
            int nch = (int)strlen(s);
            for (int i = 0; i < nch; i++) {
                char ch = s[i];
                if (ui->kb_upper)
                    ch = (char)(ch - 'a' + 'A');
                char txt[2] = { ch, 0 };
                lv_obj_t *k = lv_btn_create(kr);
                lv_obj_remove_style_all(k);
                box(k, ui->th.surface, ui->th.border, 1);
                lv_obj_set_flex_grow(k, 1);
                lv_obj_set_height(k, LV_PCT(100));
                lv_obj_set_style_min_height(k, 88, 0);
                lv_obj_set_style_min_width(k, 88, 0);
                flex(k, LV_FLEX_FLOW_ROW);
                lv_obj_set_flex_align(k, LV_FLEX_ALIGN_CENTER,
                                      LV_FLEX_ALIGN_CENTER,
                                      LV_FLEX_ALIGN_CENTER);
                mk_lbl(k, txt, F_BOLD, ui->th.text);
                add_click(k, ui, CK_KB_CHAR, 0, txt);
            }
            if (r == 1) {
                lv_obj_t *k = mk_btn_ex(ui, kr, T(ui, "退格", "Del"),
                                        BS_NORMAL, 0, 0, 1);
                lv_obj_set_height(k, LV_PCT(100));
                lv_obj_set_style_min_height(k, 88, 0);
                add_click(k, ui, CK_KB_BACK, 0, NULL);
            }
            if (r == 2) {
                lv_obj_t *sp = lv_btn_create(kr);
                lv_obj_remove_style_all(sp);
                box(sp, ui->th.surface, ui->th.border, 1);
                lv_obj_set_flex_grow(sp, 3);
                lv_obj_set_height(sp, LV_PCT(100));
                lv_obj_set_style_min_height(sp, 88, 0);
                lv_obj_set_style_min_width(sp, 88, 0);
                flex(sp, LV_FLEX_FLOW_ROW);
                lv_obj_set_flex_align(sp, LV_FLEX_ALIGN_CENTER,
                                      LV_FLEX_ALIGN_CENTER,
                                      LV_FLEX_ALIGN_CENTER);
                mk_lbl(sp, T(ui, "空格", "Space"), F_SMALL, ui->th.muted);
                add_click(sp, ui, CK_KB_SPACE, 0, NULL);
            }
        }
        lv_obj_t *kr4 = mk_base(kb);
        lv_obj_set_size(kr4, LV_PCT(100), 0);
        lv_obj_set_flex_grow(kr4, 1);
        flex(kr4, LV_FLEX_FLOW_ROW);
        lv_obj_set_style_pad_column(kr4, 6, 0);
        lv_obj_t *upb = mk_btn_ex(ui, kr4,
                                  ui->kb_upper ? T(ui, "小写", "lower")
                                               : T(ui, "大写", "Upper"),
                                  BS_NORMAL, 0, 0, 1);
        lv_obj_set_height(upb, LV_PCT(100));
        lv_obj_set_style_min_height(upb, 88, 0);
        lv_obj_set_flex_grow(upb, 2);
        add_click(upb, ui, CK_KB_UPPER, 0, NULL);
        lv_obj_t *can = mk_btn_ex(ui, kr4, T(ui, "取消", "Clear"),
                                  BS_NORMAL, 0, 0, 1);
        lv_obj_set_height(can, LV_PCT(100));
        lv_obj_set_style_min_height(can, 88, 0);
        lv_obj_set_flex_grow(can, 3);
        add_click(can, ui, CK_KB_CANCEL, 0, NULL);
        lv_obj_t *con = mk_btn_ex(ui, kr4,
                                  T(ui, "连接 · 需确认", "Connect · confirm"),
                                  BS_ACCENT, 0, 0, 0);
        lv_obj_set_height(con, LV_PCT(100));
        lv_obj_set_style_min_height(con, 88, 0);
        lv_obj_set_flex_grow(con, 5);
        add_click(con, ui, CK_KB_CONNECT, 0, NULL);
    }

    /* PC transfer entry */
    lv_obj_t *pce = lv_btn_create(parent);
    lv_obj_remove_style_all(pce);
    box(pce, ui->th.card, ui->th.border, 1);
    lv_obj_set_size(pce, LV_PCT(100), 96);
    flex(pce, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(pce, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    pad(pce, 20, 0, 14, 0);
    lv_obj_set_style_pad_column(pce, 12, 0);
    add_click(pce, ui, CK_OPEN_DLG, DLG_TRANSFER, NULL);
    mk_lbl(pce, ICON_FILE_UPLOAD, F_ICON, ui->th.accent);
    lv_obj_t *pct = mk_base(pce);
    lv_obj_set_flex_grow(pct, 1);
    lv_obj_set_height(pct, 72);
    flex(pct, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(pct, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_CENTER);
    mk_lbl(pct, T(ui, "PC 传输", "PC transfer"), F_BOLD, ui->th.text);
    mk_lbl(pct, T(ui, "Web 上传 · scp 命令 · 可传输目录",
                  "Web upload · scp command · folders"), F_SMALL, ui->th.muted);
    mk_lbl(pce, ICON_INFO, F_ICON, ui->th.muted);
}

/* ------------------------------------------------------------------ */
/* FLASH                                                               */
/* ------------------------------------------------------------------ */

static void build_steps(ui_t *ui, lv_obj_t *parent, int current, int mode)
{
    /* mode: 0 flash, 1 backup, 2 restore */
    static const char *zh_flash[4] = { "选择镜像", "审核确认", "写入与校验", "完成" };
    static const char *en_flash[4] = { "Select", "Review", "Write & verify", "Done" };
    static const char *zh_backup[4] = { "选择分区", "开始备份", "保存与校验", "完成" };
    static const char *en_backup[4] = { "Partition", "Backup", "Save & verify", "Done" };
    static const char *zh_restore[4] = { "选择备份", "核对确认", "恢复与校验", "完成" };
    static const char *en_restore[4] = { "Backup", "Confirm", "Restore & verify", "Done" };
    const char **zh = mode == 1 ? zh_backup : mode == 2 ? zh_restore : zh_flash;
    const char **en = mode == 1 ? en_backup : mode == 2 ? en_restore : en_flash;
    lv_obj_t *bar = mk_base(parent);
    lv_obj_set_size(bar, LV_PCT(100), 88);
    flex(bar, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(bar, 8, 0);
    for (int i = 0; i < 4; i++) {
        int on = i == current;
        int done = i < current;
        lv_obj_t *s = mk_base(bar);
        lv_obj_set_height(s, LV_PCT(100));
        lv_obj_set_flex_grow(s, 1);
        box(s, on ? ui->th.surface : ui->th.card,
            on ? ui->th.accent : ui->th.border, 1);
        flex(s, LV_FLEX_FLOW_ROW);
        lv_obj_set_flex_align(s, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER,
                              LV_FLEX_ALIGN_CENTER);
        lv_obj_set_style_pad_column(s, 6, 0);
        char num[4];
        snprintf(num, sizeof(num), "%d", i + 1);
        lv_obj_t *nb = mk_base(s);
        lv_obj_set_size(nb, 38, 38);
        box(nb, on ? ui->th.accent : ui->th.surface,
            on ? ui->th.accent : ui->th.border, 1);
        lv_obj_t *nl = mk_lbl(nb, done ? ICON_CHECK : num, done ? F_ICON_S : F_SMALL,
                              done ? ui->th.ok_text : (on ? lv_color_hex(0xFFFFFF) : ui->th.muted));
        lv_obj_center(nl);
        char txt[64];
        snprintf(txt, sizeof(txt), "%s", ui->lang_en ? en[i] : zh[i]);
        lv_obj_t *sl = mk_lbl(s, txt, F_BOLD, done ? ui->th.ok_text :
                              on ? ui->th.text : ui->th.muted);
        lv_label_set_long_mode(sl, LV_LABEL_LONG_CLIP);
    }
}

static void build_flash_list(ui_t *ui, lv_obj_t *parent)
{
    netrec_state_t *st = ui->st;
    char buf[512];
    lv_obj_t *head = mk_base(parent);
    lv_obj_set_size(head, LV_PCT(100), 88);
    flex(head, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(head, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(head, 10, 0);
    lv_obj_t *ht = mk_lbl(head, T(ui, "选择镜像", "Select image"), F_TITLE,
                          ui->th.text);
    lv_obj_set_flex_grow(ht, 1);
    mk_lbl(head, T(ui, "长期保存与临时镜像", "Persistent & temporary"),
           F_SMALL, ui->th.muted);
    lv_obj_t *rf = mk_btn_ex(ui, head, T(ui, "刷新 / 核对 md5", "Refresh / md5"),
                             BS_NORMAL, 88, 0, 1);
    add_click(rf, ui, CK_ACTION, NETREC_ACT_RESCAN, NULL);

    lv_obj_t *list = mk_base(parent);
    lv_obj_set_width(list, LV_PCT(100));
    lv_obj_set_flex_grow(list, 1);
    flex(list, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_style_pad_row(list, 8, 0);
    lv_obj_add_flag(list, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scroll_dir(list, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(list, LV_SCROLLBAR_MODE_OFF);

    if (st->image_count == 0) {
        lv_obj_t *em = mk_card(ui, list);
        lv_obj_set_size(em, LV_PCT(100), 160);
        lv_obj_t *el = mk_para(em,
            T(ui, "未找到镜像。请通过 PC 传输把 .img 文件上传到 /cache/images，然后点「刷新」。",
               "No images found. Upload .img files to /cache/images via PC transfer, then tap Refresh."),
            F_BODY, ui->th.muted);
        pad(el, 18, 18, 18, 18);
    }
    for (int i = 0; i < st->image_count; i++) {
        netrec_image_t *im = &st->images[i];
        int sel = st->image_selected == i;
        lv_obj_t *row = lv_btn_create(list);
        lv_obj_remove_style_all(row);
        box(row, sel ? ui->th.surface : ui->th.card,
            sel ? ui->th.accent : ui->th.border, sel ? 2 : 1);
        lv_obj_set_size(row, LV_PCT(100), 116);
        flex(row, LV_FLEX_FLOW_ROW);
        lv_obj_set_flex_align(row, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                              LV_FLEX_ALIGN_CENTER);
        pad(row, sel ? 14 : 16, 0, 12, 0);
        lv_obj_set_style_pad_column(row, 12, 0);
        add_click(row, ui, CK_IMAGE_SELECT, i, im->name);

        lv_obj_t *radio = mk_base(row);
        lv_obj_set_size(radio, 40, 40);
        lv_obj_set_style_radius(radio, 20, 0);
        lv_obj_set_style_border_color(radio, sel ? ui->th.accent : ui->th.muted, 0);
        lv_obj_set_style_border_width(radio, 2, 0);
        lv_obj_set_style_border_opa(radio, LV_OPA_COVER, 0);
        if (sel) {
            lv_obj_t *dot = mk_base(radio);
            lv_obj_set_size(dot, 22, 22);
            lv_obj_set_style_radius(dot, 11, 0);
            lv_obj_set_style_bg_color(dot, ui->th.accent, 0);
            lv_obj_set_style_bg_opa(dot, LV_OPA_COVER, 0);
            lv_obj_center(dot);
        }
        lv_obj_t *main = mk_base(row);
        lv_obj_set_flex_grow(main, 1);
        lv_obj_set_height(main, 96);
        flex(main, LV_FLEX_FLOW_COLUMN);
        lv_obj_set_flex_align(main, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START,
                              LV_FLEX_ALIGN_CENTER);
        lv_obj_t *nm = mk_lbl(main, im->name, F_BOLD, ui->th.text);
        lv_obj_set_width(nm, LV_PCT(100));
        lv_label_set_long_mode(nm, LV_LABEL_LONG_CLIP);
        char sz[32], tm[32];
        netrec_fmt_size(im->size, sz, sizeof(sz));
        fmt_time_short(im->mtime, tm, sizeof(tm));
        F(ui, buf, sizeof(buf), "%s · %s · %s", "%s · %s · %s", sz,
          path_dir_short(im->path), tm);
        lv_obj_t *ml = mk_lbl(main, buf, F_SMALL, ui->th.muted);
        lv_obj_set_width(ml, LV_PCT(100));
        lv_label_set_long_mode(ml, LV_LABEL_LONG_CLIP);
        F(ui, buf, sizeof(buf), "md5 %s", "md5 %s",
          im->md5_known ? im->md5 : T(ui, "未计算", "not computed"));
        lv_obj_t *dl = mk_lbl(main, buf, F_SMALL, ui->th.muted);
        lv_obj_set_width(dl, LV_PCT(100));
        lv_label_set_long_mode(dl, LV_LABEL_LONG_CLIP);

        int temp = strncmp(im->path, "/images", 7) == 0;
        lv_obj_t *tag = mk_base(row);
        lv_obj_set_height(tag, 40);
        box(tag, ui->th.surface, temp ? ui->th.warn : ui->th.ok, 1);
        lv_obj_set_style_pad_left(tag, 8, 0);
        lv_obj_set_style_pad_right(tag, 8, 0);
        lv_obj_t *tl = mk_lbl(tag, temp ? T(ui, "临时", "Temp")
                                        : T(ui, "持久", "Kept"),
                              F_SMALL, temp ? ui->th.warn_text : ui->th.ok_text);
        lv_obj_center(tl);
        lv_obj_t *del = mk_btn_ex(ui, row, T(ui, "删除", "Delete"),
                                  BS_NORMAL, 88, ui_lock_busy(ui), 1);
        add_click(del, ui, CK_IMAGE_DELETE, i, im->name);
    }

    lv_obj_t *th = mk_base(parent);
    lv_obj_set_size(th, LV_PCT(100), 64);
    flex(th, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(th, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(th, 10, 0);
    lv_obj_t *tt = mk_lbl(th, T(ui, "选择目标分区", "Select target partition"),
                          F_BOLD, ui->th.text);
    lv_obj_set_flex_grow(tt, 1);
    mk_lbl(th, T(ui, "仅 boot / recovery / system", "boot / recovery / system"),
           F_SMALL, ui->th.muted);

    lv_obj_t *targets = mk_base(parent);
    lv_obj_set_size(targets, LV_PCT(100), 180);
    flex(targets, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(targets, 12, 0);
    static const char *parts[3] = { "boot", "recovery", "system" };
    for (int i = 0; i < 3; i++) {
        const char *part = parts[i];
        int sel = strcmp(st->image_target, part) == 0;
        lv_obj_t *t = lv_btn_create(targets);
        lv_obj_remove_style_all(t);
        box(t, sel ? ui->th.surface : ui->th.card,
            sel ? ui->th.accent : ui->th.border, sel ? 2 : 1);
        lv_obj_set_height(t, LV_PCT(100));
        lv_obj_set_flex_grow(t, 1);
        flex(t, LV_FLEX_FLOW_COLUMN);
        lv_obj_set_flex_align(t, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START,
                              LV_FLEX_ALIGN_START);
        pad(t, 16, 12, 12, 12);
        lv_obj_set_style_pad_row(t, 4, 0);
        add_click(t, ui, CK_TARGET_SELECT, i, part);
        lv_obj_t *tr = mk_base(t);
        lv_obj_set_size(tr, LV_PCT(100), 44);
        flex(tr, LV_FLEX_FLOW_ROW);
        lv_obj_set_flex_align(tr, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                              LV_FLEX_ALIGN_CENTER);
        lv_obj_t *pn = mk_lbl(tr, part, F_TITLE, ui->th.text);
        lv_obj_set_flex_grow(pn, 1);
        if (sel)
            mk_lbl(tr, ICON_CHECK, F_ICON_S, ui->th.accent);
        char sz[32];
        netrec_fmt_size(ui_part_size(ui, part), sz, sizeof(sz));
        mk_lbl(t, sz, F_SMALL, ui->th.muted);
        const char *risk;
        lv_color_t rc;
        if (strcmp(part, "boot") == 0) {
            risk = T(ui, "中风险 · 影响开机", "Medium · boot impact");
            rc = ui->th.warn_text;
        } else if (strcmp(part, "recovery") == 0) {
            risk = T(ui, "低风险 · 恢复模式", "Low · recovery mode");
            rc = ui->th.ok_text;
        } else {
            risk = T(ui, "高风险 · 影响系统", "High · system impact");
            rc = ui->th.danger_text;
        }
        mk_lbl(t, risk, F_SMALL, rc);
    }

    lv_obj_t *up = mk_card(ui, parent);
    lv_obj_set_size(up, LV_PCT(100), 104);
    lv_obj_t *upc = mk_base(up);
    lv_obj_set_size(upc, LV_PCT(100), LV_PCT(100));
    flex(upc, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(upc, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    pad(upc, 20, 0, 16, 0);
    lv_obj_set_style_pad_column(upc, 12, 0);
    mk_lbl(upc, ICON_FILE_UPLOAD, F_ICON, ui->th.accent);
    lv_obj_t *uc = mk_base(upc);
    lv_obj_set_flex_grow(uc, 1);
    lv_obj_set_height(uc, 72);
    flex(uc, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(uc, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_CENTER);
    mk_lbl(uc, T(ui, "上传镜像", "Upload image"), F_BOLD, ui->th.text);
    mk_lbl(uc, T(ui, "Web 上传或 scp 传到 /cache/images",
                  "Web upload or scp to /cache/images"), F_SMALL, ui->th.muted);
    lv_obj_t *ub = mk_btn_ex(ui, upc, T(ui, "上传方式 / scp", "Upload / scp"),
                             BS_ACCENT, 88, 0, 1);
    add_click(ub, ui, CK_OPEN_DLG, DLG_UPLOAD_INFO, NULL);

    if (ui_lock_busy(ui))
        add_lock_note(ui, parent, ui_lock_text(ui, buf, sizeof(buf)));

    int can_next = st->image_selected >= 0 && st->image_selected < st->image_count &&
                   !ui_lock_busy(ui);
    lv_obj_t *next = mk_btn_ex(ui, parent,
                               T(ui, "下一步：审核镜像与目标", "Next: review image & target"),
                               BS_ACCENT, 104, !can_next, 0);
    lv_obj_set_width(next, LV_PCT(100));
    if (can_next)
        add_click(next, ui, CK_FLASH_NEXT, 0, NULL);
}

static void build_review_row(ui_t *ui, lv_obj_t *parent, const char *key,
                             const char *val, const lv_font_t *vf,
                             lv_color_t vc)
{
    lv_obj_t *r = mk_base(parent);
    lv_obj_set_size(r, LV_PCT(100), 64);
    flex(r, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(r, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    pad(r, 0, 0, 0, 0);
    lv_obj_set_style_pad_column(r, 12, 0);
    lv_obj_set_style_border_color(r, ui->th.border, 0);
    lv_obj_set_style_border_width(r, 1, 0);
    lv_obj_set_style_border_side(r, LV_BORDER_SIDE_BOTTOM, 0);
    lv_obj_set_style_border_opa(r, LV_OPA_COVER, 0);
    lv_obj_t *k = mk_lbl(r, key, F_SMALL, ui->th.muted);
    lv_obj_set_width(k, 200);
    lv_label_set_long_mode(k, LV_LABEL_LONG_CLIP);
    lv_obj_t *v = mk_lbl(r, val, vf, vc);
    lv_obj_set_flex_grow(v, 1);
    lv_label_set_long_mode(v, LV_LABEL_LONG_CLIP);
}

static void build_flash_review(ui_t *ui, lv_obj_t *parent)
{
    netrec_state_t *st = ui->st;
    char buf[512];
    add_error_banner(ui, parent);
    lv_obj_t *card = mk_card(ui, parent);
    lv_obj_set_width(card, LV_PCT(100));
    lv_obj_set_flex_grow(card, 1);
    lv_obj_t *cc = mk_base(card);
    lv_obj_set_size(cc, LV_PCT(100), LV_PCT(100));
    flex(cc, LV_FLEX_FLOW_COLUMN);
    pad(cc, 22, 16, 22, 16);
    lv_obj_set_style_pad_row(cc, 8, 0);

    lv_obj_t *tr = mk_base(cc);
    lv_obj_set_size(tr, LV_PCT(100), 64);
    flex(tr, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(tr, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(tr, 12, 0);
    mk_lbl(tr, ICON_SECURITY, F_ICON, ui->th.accent);
    lv_obj_t *tt = mk_lbl(tr, "", F_TITLE, ui->th.text);
    lv_obj_set_flex_grow(tt, 1);
    lv_label_set_long_mode(tt, LV_LABEL_LONG_CLIP);
    F(ui, buf, sizeof(buf), "审核：即将写入 %s", "Review: writing %s",
      st->image_target);
    lv_label_set_text(tt, buf);
    lv_obj_t *badge = mk_base(tr);
    lv_obj_set_height(badge, 44);
    box(badge, ui->th.surface, ui->th.warn, 1);
    lv_obj_set_style_pad_left(badge, 10, 0);
    lv_obj_set_style_pad_right(badge, 10, 0);
    lv_obj_t *bl = mk_lbl(badge, T(ui, "请仔细核对", "Check carefully"),
                          F_SMALL, ui->th.warn_text);
    lv_obj_center(bl);

    netrec_image_t *im = NULL;
    if (st->image_selected >= 0 && st->image_selected < st->image_count)
        im = &st->images[st->image_selected];
    const char *name = im ? im->name : T(ui, "未选择镜像", "No image selected");
    const char *md5 = (im && im->md5_known) ? im->md5 : T(ui, "未计算", "not computed");
    uint64_t isz = im ? im->size : 0;
    uint64_t psz = ui_part_size(ui, st->image_target);
    char sz[32], pszs[32];
    netrec_fmt_size(isz, sz, sizeof(sz));
    netrec_fmt_size(psz, pszs, sizeof(pszs));

    build_review_row(ui, cc, T(ui, "镜像文件", "Image file"), name, F_BOLD,
                     ui->th.text);
    F(ui, buf, sizeof(buf), "%s · 容量 %s", "%s · capacity %s",
      st->image_target, pszs);
    build_review_row(ui, cc, T(ui, "目标分区", "Target partition"), buf,
                     F_BOLD, ui->th.text);
    if (isz <= psz)
        F(ui, buf, sizeof(buf), "%s · 大小合适", "%s · fits partition", sz);
    else
        F(ui, buf, sizeof(buf), "%s · 超过分区容量", "%s · exceeds capacity", sz);
    build_review_row(ui, cc, T(ui, "镜像大小", "Image size"), buf, F_BOLD,
                     isz <= psz ? ui->th.text : ui->th.danger_text);
    build_review_row(ui, cc, T(ui, "镜像 md5", "Image md5"), md5, F_SMALL,
                     ui->th.text);

    /* write mode segmented */
    lv_obj_t *mr = mk_base(cc);
    lv_obj_set_size(mr, LV_PCT(100), 88);
    flex(mr, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(mr, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(mr, 12, 0);
    lv_obj_t *mk = mk_lbl(mr, T(ui, "写入模式", "Write mode"), F_SMALL,
                          ui->th.muted);
    lv_obj_set_width(mk, 200);
    lv_obj_t *seg = mk_base(mr);
    lv_obj_set_flex_grow(seg, 1);
    lv_obj_set_height(seg, 88);
    flex(seg, LV_FLEX_FLOW_ROW);
    lv_obj_t *o1 = mk_btn_ex(ui, seg, T(ui, "试运行（不写入）", "Dry run (no write)"),
                             ui->dryrun ? BS_WARN : BS_NORMAL, 88, 0, 1);
    lv_obj_set_flex_grow(o1, 1);
    add_click(o1, ui, CK_MODE_SELECT, 1, NULL);
    lv_obj_t *o2 = mk_btn_ex(ui, seg, T(ui, "正式刷写", "Real flash"),
                             ui->dryrun ? BS_NORMAL : BS_ACCENT, 88, 0, 1);
    lv_obj_set_flex_grow(o2, 1);
    add_click(o2, ui, CK_MODE_SELECT, 0, NULL);
    lv_obj_t *inf = mk_icon_btn(ui, mr, ICON_INFO, BS_OUTLINE);
    add_click(inf, ui, CK_OPEN_DLG, DLG_FLASH_MODE_INFO, NULL);

    mk_check_row(ui, cc, ui->flash_ack,
                 T(ui, "我已核对镜像名称、目标分区与 md5，了解写入失败时需要用 SSH 重新刷写。",
                    "I checked the image, target and md5, and understand a failed write needs SSH recovery."),
                 CK_FLASH_ACK, 0, ui->th.accent);

    if (ui_lock_busy(ui))
        add_lock_note(ui, cc, ui_lock_text(ui, buf, sizeof(buf)));

    lv_obj_t *actions = mk_base(parent);
    lv_obj_set_size(actions, LV_PCT(100), 104);
    flex(actions, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(actions, 14, 0);
    lv_obj_t *back = mk_btn(ui, actions, T(ui, "返回修改", "Back"),
                            BS_NORMAL, 104);
    lv_obj_set_flex_grow(back, 1);
    add_click(back, ui, CK_FLASH_BACK, 0, NULL);
    int can_go = ui->flash_ack && im && !ui_lock_busy(ui);
    lv_obj_t *cont = mk_btn_ex(ui, actions,
                               T(ui, "继续：二次确认", "Continue: confirm"),
                               BS_ACCENT, 104, !can_go, 0);
    lv_obj_set_flex_grow(cont, 2);
    if (can_go)
        add_click(cont, ui, CK_FLASH_CONTINUE, 0, NULL);
}

static void progress_stat(ui_t *ui, lv_obj_t *parent, const char *label,
                          const char *value)
{
    lv_obj_t *c = mk_base(parent);
    box(c, ui->th.surface, ui->th.border, 1);
    lv_obj_set_height(c, LV_PCT(100));
    lv_obj_set_flex_grow(c, 1);
    flex(c, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(c, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_CENTER);
    pad(c, 12, 6, 12, 6);
    mk_lbl(c, label, F_SMALL, ui->th.muted);
    lv_obj_t *v = mk_lbl(c, value, F_BOLD, ui->th.text);
    lv_obj_set_width(v, LV_PCT(100));
    lv_label_set_long_mode(v, LV_LABEL_LONG_CLIP);
}

static void progress_summary(ui_t *ui, lv_obj_t *parent, const char *label,
                             const char *value)
{
    lv_obj_t *c = mk_base(parent);
    box(c, ui->th.surface, ui->th.border, 1);
    lv_obj_set_height(c, LV_PCT(100));
    lv_obj_set_flex_grow(c, 1);
    flex(c, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(c, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_CENTER);
    pad(c, 12, 4, 12, 4);
    mk_lbl(c, label, F_SMALL, ui->th.muted);
    lv_obj_t *v = mk_lbl(c, value, F_BOLD, ui->th.text);
    lv_obj_set_width(v, LV_PCT(100));
    lv_label_set_long_mode(v, LV_LABEL_LONG_CLIP);
}

static void vstep_row(ui_t *ui, lv_obj_t *parent, int state,
                      const char *text)
{
    lv_obj_t *r = mk_base(parent);
    lv_obj_set_size(r, LV_PCT(100), 68);
    flex(r, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(r, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(r, 12, 0);
    if (state == 0) {
        mk_lbl(r, ICON_CHECK, F_ICON_S, ui->th.ok_text);
    } else if (state == 1) {
        mk_lbl(r, ICON_SYNC, F_ICON_S, ui->th.accent);
    } else {
        mk_lbl(r, "·", F_BOLD, ui->th.muted);
    }
    lv_obj_t *l = mk_lbl(r, text, F_BOLD, state == 0 ? ui->th.ok_text :
                         state == 1 ? ui->th.text : ui->th.muted);
    lv_obj_set_flex_grow(l, 1);
    lv_label_set_long_mode(l, LV_LABEL_LONG_CLIP);
}

static void build_op_progress(ui_t *ui, lv_obj_t *parent, int is_restore)
{
    netrec_state_t *st = ui->st;
    char buf[512];
    int pct, state;
    const char *name, *part, *md5, *msg;
    uint64_t written, total;
    double speed;
    int eta;
    if (is_restore) {
        state = st->restore_state;
        pct = st->restore_percent;
        name = st->restore_name;
        part = st->restore_partition;
        md5 = st->restore_md5;
        msg = st->restore_msg;
        written = st->restore_written;
        total = st->restore_total;
        speed = st->restore_speed_bps;
        eta = st->restore_eta_s;
    } else {
        state = st->backup_state;
        pct = st->backup_percent;
        name = st->backup_name;
        part = st->backup_partition;
        md5 = st->backup_md5;
        msg = st->backup_msg;
        written = st->backup_written;
        total = st->backup_total;
        speed = st->backup_speed_bps;
        eta = st->backup_eta_s;
    }
    (void)state;
    if (pct < 0) pct = 0;
    if (pct > 100) pct = 100;
    const char *phase = is_restore ? st->restore_phase : st->backup_phase;
    int verifying = strstr(phase ? phase : "", "verify") != NULL;

    build_steps(ui, parent, 2, is_restore ? 2 : 1);

    lv_obj_t *card = mk_card(ui, parent);
    lv_obj_set_width(card, LV_PCT(100));
    lv_obj_set_flex_grow(card, 1);
    lv_obj_t *cc = mk_base(card);
    lv_obj_set_size(cc, LV_PCT(100), LV_PCT(100));
    flex(cc, LV_FLEX_FLOW_COLUMN);
    pad(cc, 22, 12, 22, 10);
    lv_obj_set_style_pad_row(cc, 8, 0);

    lv_obj_t *head = mk_base(cc);
    lv_obj_set_size(head, LV_PCT(100), 48);
    flex(head, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(head, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(head, 12, 0);
    if (is_restore)
        F(ui, buf, sizeof(buf), "正在恢复 %s", "Restoring %s", part);
    else
        F(ui, buf, sizeof(buf), "正在备份 %s", "Backing up %s", part);
    lv_obj_t *ht = mk_lbl(head, buf, F_TITLE, ui->th.text);
    lv_obj_set_flex_grow(ht, 1);
    lv_obj_t *pill = mk_base(head);
    lv_obj_set_height(pill, 44);
    box(pill, ui->th.surface, ui->th.accent, 1);
    lv_obj_set_style_pad_left(pill, 10, 0);
    lv_obj_set_style_pad_right(pill, 10, 0);
    lv_obj_t *pl = mk_lbl(pill, T(ui, "操作进行中", "In progress"), F_SMALL,
                          ui->th.accent);
    lv_obj_center(pl);

    lv_obj_t *big = mk_base(cc);
    lv_obj_set_size(big, LV_PCT(100), 146);
    flex(big, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(big, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_END,
                          LV_FLEX_ALIGN_END);
    lv_obj_set_style_pad_column(big, 16, 0);
    F(ui, buf, sizeof(buf), "%d%%", "%d%%", pct);
    lv_obj_t *pct_l = mk_lbl(big, buf, F_PCT, ui->th.text);
    lv_obj_t *sub = mk_lbl(big, "", F_BOLD, ui->th.muted);
    lv_obj_set_flex_grow(sub, 1);
    lv_label_set_long_mode(sub, LV_LABEL_LONG_WRAP);
    F(ui, buf, sizeof(buf), "%s → %s", "%s → %s", name, part);
    lv_label_set_text(sub, buf);

    lv_obj_t *bar = mk_base(cc);
    lv_obj_set_size(bar, LV_PCT(100), 32);
    box(bar, ui->th.surface, ui->th.border, 1);
    lv_obj_t *fill = mk_base(bar);
    lv_obj_set_height(fill, LV_PCT(100));
    lv_obj_set_width(fill, LV_PCT(pct));
    lv_obj_set_style_bg_color(fill, ui->th.accent, 0);
    lv_obj_set_style_bg_opa(fill, LV_OPA_COVER, 0);

    char sz1[32], sz2[32], sp[32], szp[32];
    netrec_fmt_size(written, sz1, sizeof(sz1));
    netrec_fmt_size(total, sz2, sizeof(sz2));
    netrec_fmt_size((uint64_t)speed, sp, sizeof(sp));
    if (speed > 0)
        netrec_fmt_speed(speed, sp, sizeof(sp));
    else
        snprintf(sp, sizeof(sp), "--");
    lv_obj_t *stats = mk_base(cc);
    lv_obj_set_size(stats, LV_PCT(100), 72);
    flex(stats, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(stats, 10, 0);
    F(ui, buf, sizeof(buf), "%s / %s", "%s / %s", sz1, sz2);
    progress_stat(ui, stats, T(ui, "已写 / 总量", "Written / total"), buf);
    progress_stat(ui, stats, T(ui, "速度", "Speed"), sp);
    if (eta > 0)
        F(ui, buf, sizeof(buf), "约 %d 秒", "~%d s", eta);
    else
        F(ui, buf, sizeof(buf), "—", "—");
    progress_stat(ui, stats, T(ui, "预计剩余", "Remaining"), buf);

    lv_obj_t *sum = mk_base(cc);
    lv_obj_set_size(sum, LV_PCT(100), 144);
    flex(sum, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_style_pad_row(sum, 8, 0);
    lv_obj_t *sr1 = mk_base(sum);
    lv_obj_set_size(sr1, LV_PCT(100), 0);
    lv_obj_set_flex_grow(sr1, 1);
    flex(sr1, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(sr1, 10, 0);
    progress_summary(ui, sr1, T(ui, "文件", "File"), name);
    netrec_fmt_size(ui_part_size(ui, part), szp, sizeof(szp));
    F(ui, buf, sizeof(buf), "%s · %s", "%s · %s", part, szp);
    progress_summary(ui, sr1, T(ui, "目标分区", "Target"), buf);
    lv_obj_t *sr2 = mk_base(sum);
    lv_obj_set_size(sr2, LV_PCT(100), 0);
    lv_obj_set_flex_grow(sr2, 1);
    flex(sr2, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(sr2, 10, 0);
    if (is_restore)
        F(ui, buf, sizeof(buf), "%s · 恢复", "%s · restore", sz2);
    else
        F(ui, buf, sizeof(buf), "%s · %s", "%s · %s", sz2,
          strcmp(st->backup_dest, "stream") == 0 ? T(ui, "保存到电脑", "to PC")
                                                 : T(ui, "保存到设备", "to device"));
    progress_summary(ui, sr2, T(ui, "大小 / 方式", "Size / mode"), buf);
    if (verifying)
        F(ui, buf, sizeof(buf), "正在核对结果", "Verifying");
    else if (is_restore)
        F(ui, buf, sizeof(buf), "正在恢复，请稍候", "Restoring, please wait");
    else
        F(ui, buf, sizeof(buf), "正在备份，请稍候", "Backing up, please wait");
    progress_summary(ui, sr2, T(ui, "当前状态", "Status"), buf);

    lv_obj_t *vs = mk_base(cc);
    lv_obj_set_size(vs, LV_PCT(100), 272);
    flex(vs, LV_FLEX_FLOW_COLUMN);
    if (is_restore) {
        vstep_row(ui, vs, 0, T(ui, "已检查备份文件，格式和大小正常", "Backup checked"));
        vstep_row(ui, vs, verifying ? 1 : 1,
                  verifying ? T(ui, "正在核对恢复结果", "Verifying restore")
                            : T(ui, "正在写入目标分区", "Writing target"));
        vstep_row(ui, vs, verifying ? 1 : 2,
                  T(ui, "写入完成后会再核对恢复结果", "Restore will be verified"));
        vstep_row(ui, vs, 2, T(ui, "完成，可以继续其他操作", "Done"));
    } else {
        vstep_row(ui, vs, 0, T(ui, "已准备备份，目标分区检查正常", "Backup prepared"));
        vstep_row(ui, vs, 1, verifying ? T(ui, "正在生成备份校验值", "Generating checksum")
                                       : T(ui, "正在读取并保存备份", "Saving backup"));
        vstep_row(ui, vs, verifying ? 1 : 2,
                  T(ui, "完成后会显示文件校验值", "Checksum shown at end"));
        vstep_row(ui, vs, 2, T(ui, "完成，可以继续其他操作", "Done"));
    }

    lv_obj_t *log = mk_base(cc);
    lv_obj_set_width(log, LV_PCT(100));
    lv_obj_set_flex_grow(log, 1);
    box(log, ui->th.surface, ui->th.border, 1);
    lv_obj_t *lc = mk_base(log);
    lv_obj_set_size(lc, LV_PCT(100), LV_PCT(100));
    flex(lc, LV_FLEX_FLOW_COLUMN);
    pad(lc, 12, 8, 12, 8);
    lv_obj_set_style_pad_row(lc, 4, 0);
    lv_obj_t *lh = mk_base(lc);
    lv_obj_set_size(lh, LV_PCT(100), 34);
    flex(lh, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(lh, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(lh, 8, 0);
    lv_obj_t *lht = mk_lbl(lh, T(ui, "最近进展", "Recent progress"), F_BOLD,
                           ui->th.text);
    lv_obj_set_flex_grow(lht, 1);
    mk_lbl(lh, T(ui, "自动更新", "Auto"), F_SMALL, ui->th.muted);
    lv_obj_t *lines = mk_lbl(lc, "", F_SMALL, ui->th.muted);
    lv_obj_set_width(lines, LV_PCT(100));
    lv_label_set_long_mode(lines, LV_LABEL_LONG_WRAP);
    if (is_restore) {
        if (verifying)
            F(ui, buf, sizeof(buf),
              "1. 已检查备份文件，格式和大小正常\n2. 正在核对恢复结果：%d%%\n3. 请保持供电，不要重启或切换网络\n4. 完成后会显示核对结果\n5. 正在等待恢复与校验完成…",
              "1. Backup checked\n2. Verifying restore: %d%%\n3. Keep power on\n4. Result shown when done\n5. Waiting for restore…", pct);
        else
            F(ui, buf, sizeof(buf),
              "1. 已检查备份文件，格式和大小正常\n2. 正在恢复 %s：%s / %s · %d%%\n3. 恢复完成后会再核对恢复结果\n4. 还需要约 %d 秒，请保持供电\n5. 请保持供电，不要重启或切换网络…",
              "1. Backup checked\n2. Restoring %s: %s / %s · %d%%\n3. Restore will be verified\n4. About %d s left, keep power on\n5. Keep power on, do not reboot or switch network…",
              part, sz1, sz2, pct, eta > 0 ? eta : 1);
    } else if (verifying) {
        if (strcmp(st->backup_dest, "stream") == 0)
            F(ui, buf, sizeof(buf),
              "1. 已准备备份，目标分区检查正常\n2. 正在生成备份校验值：%d%%\n3. 完成后会显示文件校验值\n4. 请保持供电，不要关闭浏览器\n5. 正在等待备份完成…",
              "1. Backup prepared\n2. Generating checksum: %d%%\n3. Checksum shown at end\n4. Keep power on, keep browser open\n5. Waiting for backup to finish…", pct);
        else
            F(ui, buf, sizeof(buf),
              "1. 已准备备份，目标分区检查正常\n2. 正在生成备份校验值：%d%%\n3. 完成后会显示文件校验值\n4. 请保持供电，不要断电\n5. 正在等待备份完成…",
              "1. Backup prepared\n2. Generating checksum: %d%%\n3. Checksum shown at end\n4. Keep power on, do not power off\n5. Waiting for backup to finish…", pct);
    } else if (strcmp(st->backup_dest, "stream") == 0) {
        F(ui, buf, sizeof(buf),
          "1. 已准备备份，目标分区检查正常\n2. 正在备份 %s：%s / %s · %d%% · %s\n3. 完成后会显示文件校验值\n4. 还需要约 %d 秒，请保持供电\n5. 请保持供电，不要关闭浏览器…",
          "1. Backup prepared\n2. Backing up %s: %s / %s · %d%% · %s\n3. Checksum shown at end\n4. About %d s left, keep power on\n5. Keep power on, keep browser open…",
          part, sz1, sz2, pct, sp, eta > 0 ? eta : 1);
    } else {
        F(ui, buf, sizeof(buf),
          "1. 已准备备份，目标分区检查正常\n2. 正在备份 %s：%s / %s · %d%% · %s\n3. 完成后会显示文件校验值\n4. 还需要约 %d 秒，请保持供电\n5. 请保持供电，不要断电…",
          "1. Backup prepared\n2. Backing up %s: %s / %s · %d%% · %s\n3. Checksum shown at end\n4. About %d s left, keep power on\n5. Keep power on, do not power off…",
          part, sz1, sz2, pct, sp, eta > 0 ? eta : 1);
    }
    lv_label_set_text(lines, buf);
    lv_obj_t *lfoot = mk_lbl(lc, T(ui, "自动更新 · 不会显示密码或连接码",
                                   "Auto update · never shows passwords or codes"),
                             F_SMALL, ui->th.muted);

    add_lock_note(ui, parent, is_restore
        ? T(ui, "恢复期间，设备和网页端暂时不能进行其他操作；请等待完成",
            "During restore the device and web console are busy; please wait")
        : T(ui, "备份期间，设备和网页端暂时不能进行其他操作；请等待完成",
            "During backup the device and web console are busy; please wait"));

    lv_obj_t *actions = mk_base(parent);
    lv_obj_set_size(actions, LV_PCT(100), 104);
    flex(actions, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(actions, 14, 0);
    int can_cancel = !verifying;
    lv_obj_t *cancel = mk_btn_ex(ui, actions,
                                 is_restore ? T(ui, "取消恢复", "Cancel restore")
                                            : T(ui, "取消备份", "Cancel backup"),
                                 BS_DANGER, 104, !can_cancel, 0);
    lv_obj_set_flex_grow(cancel, 1);
    if (can_cancel)
        add_click(cancel, ui, CK_BACKUP_CANCEL, 0, NULL);
    lv_obj_t *wait = mk_btn_ex(ui, actions,
                               is_restore
                                   ? T(ui, "等待恢复与校验完成", "Waiting for restore")
                                   : T(ui, "等待备份与校验完成", "Waiting for backup"),
                               BS_NORMAL, 104, 1, 0);
    lv_obj_set_flex_grow(wait, 1);
    (void)md5;
    (void)msg;
}

static void build_flash_progress(ui_t *ui, lv_obj_t *parent)
{
    netrec_state_t *st = ui->st;
    char buf[512];
    int pct = st->flash_percent;
    if (pct < 0) pct = 0;
    if (pct > 100) pct = 100;
    const char *phase = st->flash_phase;
    int verifying = strstr(phase, "verify") != NULL;
    int precheck = strstr(phase, "precheck") != NULL;

    build_steps(ui, parent, 2, 0);

    lv_obj_t *card = mk_card(ui, parent);
    lv_obj_set_width(card, LV_PCT(100));
    lv_obj_set_flex_grow(card, 1);
    lv_obj_t *cc = mk_base(card);
    lv_obj_set_size(cc, LV_PCT(100), LV_PCT(100));
    flex(cc, LV_FLEX_FLOW_COLUMN);
    pad(cc, 22, 12, 22, 10);
    lv_obj_set_style_pad_row(cc, 8, 0);

    lv_obj_t *head = mk_base(cc);
    lv_obj_set_size(head, LV_PCT(100), 48);
    flex(head, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(head, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(head, 12, 0);
    if (st->flash_dryrun)
        F(ui, buf, sizeof(buf), "正在试运行 %s", "Dry-running %s", st->flash_target);
    else
        F(ui, buf, sizeof(buf), "正在写入 %s", "Writing %s", st->flash_target);
    lv_obj_t *ht = mk_lbl(head, buf, F_TITLE, ui->th.text);
    lv_obj_set_flex_grow(ht, 1);
    lv_obj_t *pill = mk_base(head);
    lv_obj_set_height(pill, 44);
    box(pill, ui->th.surface, ui->th.accent, 1);
    lv_obj_set_style_pad_left(pill, 10, 0);
    lv_obj_set_style_pad_right(pill, 10, 0);
    lv_obj_t *pl = mk_lbl(pill, T(ui, "操作进行中", "In progress"), F_SMALL,
                          ui->th.accent);
    lv_obj_center(pl);

    lv_obj_t *big = mk_base(cc);
    lv_obj_set_size(big, LV_PCT(100), 146);
    flex(big, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(big, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_END,
                          LV_FLEX_ALIGN_END);
    lv_obj_set_style_pad_column(big, 16, 0);
    F(ui, buf, sizeof(buf), "%d%%", "%d%%", pct);
    mk_lbl(big, buf, F_PCT, ui->th.text);
    lv_obj_t *sub = mk_lbl(big, "", F_BOLD, ui->th.muted);
    lv_obj_set_flex_grow(sub, 1);
    lv_label_set_long_mode(sub, LV_LABEL_LONG_WRAP);
    F(ui, buf, sizeof(buf), "%s → %s", "%s → %s", st->flash_image,
      st->flash_target);
    lv_label_set_text(sub, buf);

    lv_obj_t *bar = mk_base(cc);
    lv_obj_set_size(bar, LV_PCT(100), 32);
    box(bar, ui->th.surface, ui->th.border, 1);
    lv_obj_t *fill = mk_base(bar);
    lv_obj_set_height(fill, LV_PCT(100));
    lv_obj_set_width(fill, LV_PCT(pct));
    lv_obj_set_style_bg_color(fill, ui->th.accent, 0);
    lv_obj_set_style_bg_opa(fill, LV_OPA_COVER, 0);

    char sz1[32], sz2[32], sp[32], szp[32];
    netrec_fmt_size(st->flash_written, sz1, sizeof(sz1));
    netrec_fmt_size(st->flash_total, sz2, sizeof(sz2));
    if (st->flash_speed_bps > 0)
        netrec_fmt_speed(st->flash_speed_bps, sp, sizeof(sp));
    else
        snprintf(sp, sizeof(sp), "--");
    lv_obj_t *stats = mk_base(cc);
    lv_obj_set_size(stats, LV_PCT(100), 72);
    flex(stats, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(stats, 10, 0);
    F(ui, buf, sizeof(buf), "%s / %s", "%s / %s", sz1, sz2);
    progress_stat(ui, stats, T(ui, "已写 / 总量", "Written / total"), buf);
    progress_stat(ui, stats, T(ui, "速度", "Speed"), sp);
    if (st->flash_eta_s > 0)
        F(ui, buf, sizeof(buf), "约 %d 秒", "~%d s", st->flash_eta_s);
    else
        F(ui, buf, sizeof(buf), "—", "—");
    progress_stat(ui, stats, T(ui, "预计剩余", "Remaining"), buf);

    lv_obj_t *sum = mk_base(cc);
    lv_obj_set_size(sum, LV_PCT(100), 144);
    flex(sum, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_style_pad_row(sum, 8, 0);
    lv_obj_t *sr1 = mk_base(sum);
    lv_obj_set_size(sr1, LV_PCT(100), 0);
    lv_obj_set_flex_grow(sr1, 1);
    flex(sr1, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(sr1, 10, 0);
    progress_summary(ui, sr1, T(ui, "镜像", "Image"), st->flash_image);
    netrec_fmt_size(ui_part_size(ui, st->flash_target), szp, sizeof(szp));
    F(ui, buf, sizeof(buf), "%s · %s", "%s · %s", st->flash_target, szp);
    progress_summary(ui, sr1, T(ui, "目标分区", "Target"), buf);
    lv_obj_t *sr2 = mk_base(sum);
    lv_obj_set_size(sr2, LV_PCT(100), 0);
    lv_obj_set_flex_grow(sr2, 1);
    flex(sr2, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(sr2, 10, 0);
    F(ui, buf, sizeof(buf), "%s · %s", "%s · %s", sz2,
      st->flash_dryrun ? T(ui, "试运行", "dry run") : T(ui, "正式刷写", "real flash"));
    progress_summary(ui, sr2, T(ui, "大小 / 模式", "Size / mode"), buf);
    if (precheck)
        F(ui, buf, sizeof(buf), "正在检查镜像，请稍候", "Checking image");
    else if (verifying)
        F(ui, buf, sizeof(buf), "正在核对写入结果", "Verifying write");
    else
        F(ui, buf, sizeof(buf), "正在刷写，请稍候", "Writing, please wait");
    progress_summary(ui, sr2, T(ui, "当前状态", "Status"), buf);

    lv_obj_t *vs = mk_base(cc);
    lv_obj_set_size(vs, LV_PCT(100), 272);
    flex(vs, LV_FLEX_FLOW_COLUMN);
    vstep_row(ui, vs, 0, T(ui, "已检查镜像，格式和大小正常", "Image checked"));
    if (precheck)
        vstep_row(ui, vs, 1, T(ui, "正在检查镜像与目标分区", "Checking image and target"));
    else if (verifying)
        vstep_row(ui, vs, 1, F(ui, buf, sizeof(buf), "正在核对 %s", "Verifying %s",
                               st->flash_target));
    else
        vstep_row(ui, vs, 1, F(ui, buf, sizeof(buf), "正在写入 %s", "Writing %s",
                               st->flash_target));
    vstep_row(ui, vs, 2, T(ui, "写入完成后会再核对写入结果", "Write will be verified"));
    vstep_row(ui, vs, 2, T(ui, "完成，可以继续其他操作", "Done"));

    lv_obj_t *log = mk_base(cc);
    lv_obj_set_width(log, LV_PCT(100));
    lv_obj_set_flex_grow(log, 1);
    box(log, ui->th.surface, ui->th.border, 1);
    lv_obj_t *lc = mk_base(log);
    lv_obj_set_size(lc, LV_PCT(100), LV_PCT(100));
    flex(lc, LV_FLEX_FLOW_COLUMN);
    pad(lc, 12, 8, 12, 8);
    lv_obj_set_style_pad_row(lc, 4, 0);
    lv_obj_t *lh = mk_base(lc);
    lv_obj_set_size(lh, LV_PCT(100), 34);
    flex(lh, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(lh, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(lh, 8, 0);
    lv_obj_t *lht = mk_lbl(lh, T(ui, "最近进展", "Recent progress"), F_BOLD,
                           ui->th.text);
    lv_obj_set_flex_grow(lht, 1);
    mk_lbl(lh, T(ui, "自动更新", "Auto"), F_SMALL, ui->th.muted);
    lv_obj_t *lines = mk_lbl(lc, "", F_SMALL, ui->th.muted);
    lv_obj_set_width(lines, LV_PCT(100));
    lv_label_set_long_mode(lines, LV_LABEL_LONG_WRAP);
    if (precheck) {
        F(ui, buf, sizeof(buf),
          "1. 正在检查镜像，格式和大小正常\n2. 正在检查目标分区与写入前状态\n3. 写入完成后会再核对写入结果\n4. 还需要一点时间，请保持供电\n5. 请保持供电，不要重启或切换网络…",
          "1. Checking image format and size\n2. Checking target partition\n3. Write will be verified\n4. Please keep power on\n5. Keep power on, do not reboot or switch network…");
    } else if (verifying) {
        F(ui, buf, sizeof(buf),
          "1. 已检查镜像，格式和大小正常\n2. 镜像已写入 %s，正在核对写入结果\n3. 核对结果会明确显示成功或失败\n4. 请保持供电，不要重启或切换网络\n5. 正在等待写入与校验完成…",
          "1. Image checked\n2. Written to %s, verifying result\n3. Result will be shown clearly\n4. Keep power on\n5. Waiting for verification…", st->flash_target);
    } else {
        F(ui, buf, sizeof(buf),
          "1. 已检查镜像，格式和大小正常\n2. 正在写入 %s：%s / %s · %d%% · %s\n3. 写入完成后会再核对写入结果\n4. 还需要约 %d 秒，请保持供电\n5. 请保持供电，不要重启或切换网络…",
          "1. Image checked\n2. Writing %s: %s / %s · %d%% · %s\n3. Write will be verified\n4. About %d s left, keep power on\n5. Keep power on, do not reboot or switch network…",
          st->flash_target, sz1, sz2, pct, sp,
          st->flash_eta_s > 0 ? st->flash_eta_s : 1);
    }
    lv_label_set_text(lines, buf);
    mk_lbl(lc, T(ui, "自动更新 · 不会显示密码或连接码",
                 "Auto update · never shows passwords or codes"),
           F_SMALL, ui->th.muted);

    add_lock_note(ui, parent,
        T(ui, "刷写期间，设备和网页端暂时不能进行其他操作；请等待完成",
            "During flashing the device and web console are busy; please wait"));

    lv_obj_t *actions = mk_base(parent);
    lv_obj_set_size(actions, LV_PCT(100), 104);
    flex(actions, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(actions, 14, 0);
    int can_cancel = st->flash == NETREC_FLASH_RUNNING && !verifying;
    lv_obj_t *cancel = mk_btn_ex(ui, actions, T(ui, "取消刷写", "Cancel flash"),
                                 BS_DANGER, 104, !can_cancel, 0);
    lv_obj_set_flex_grow(cancel, 1);
    if (can_cancel)
        add_click(cancel, ui, CK_FLASH_CANCEL, 0, NULL);
    lv_obj_t *wait = mk_btn_ex(ui, actions,
                               T(ui, "等待写入与校验完成", "Waiting for completion"),
                               BS_NORMAL, 104, 1, 0);
    lv_obj_set_flex_grow(wait, 1);
}

static void result_suggestion(ui_t *ui, lv_obj_t *parent, const char *title,
                              const char *text)
{
    lv_obj_t *c = mk_base(parent);
    lv_obj_set_width(c, LV_PCT(100));
    lv_obj_set_height(c, LV_SIZE_CONTENT);
    box(c, ui->th.card, ui->th.border, 1);
    add_left_bar(c, ui->th.accent, 6);
    lv_obj_t *tc = mk_base(c);
    lv_obj_set_size(tc, LV_PCT(100), LV_SIZE_CONTENT);
    flex(tc, LV_FLEX_FLOW_COLUMN);
    pad(tc, 18, 8, 10, 8);
    mk_lbl(tc, title, F_BOLD, ui->th.text);
    lv_obj_t *l = mk_para(tc, text, F_SMALL, ui->th.muted);
    (void)l;
}

static void build_result(ui_t *ui, lv_obj_t *parent, int kind)
{
    /* kind: 0 flash, 1 backup, 2 restore */
    netrec_state_t *st = ui->st;
    char buf[512];
    int ok = 0, cancelled = 0, failed = 0;
    const char *name = "", *part = "", *md5 = "", *err = "";
    uint64_t size = 0;
    double dur = 0;
    const char *mode = "";
    if (kind == 0) {
        ok = st->flash == NETREC_FLASH_DONE && st->flash_verified == 1;
        cancelled = st->flash == NETREC_FLASH_CANCELLED;
        failed = !ok && !cancelled;
        name = st->flash_image;
        part = st->flash_target;
        md5 = st->flash_image_md5;
        size = st->flash_total;
        dur = st->flash_duration_s;
        err = st->flash_error[0] ? st->flash_error : st->flash_msg;
        mode = st->flash_dryrun ? T(ui, "试运行（不写入）", "Dry run (no write)")
                                : T(ui, "正式刷写", "Real flash");
    } else if (kind == 1) {
        ok = st->backup_state == NETREC_OP_DONE;
        cancelled = st->backup_state == NETREC_OP_CANCELLED;
        failed = !ok && !cancelled;
        name = st->backup_name;
        part = st->backup_partition;
        md5 = st->backup_md5;
        size = st->backup_total;
        err = st->backup_error[0] ? st->backup_error : st->backup_msg;
        mode = strcmp(st->backup_dest, "stream") == 0
                   ? T(ui, "直接保存到电脑", "Saved to PC")
                   : T(ui, "保存到设备", "Saved to device");
    } else {
        int verify_ok = 1;
        if (st->restore_verify_md5[0] && st->restore_md5[0] &&
            strcmp(st->restore_verify_md5, st->restore_md5) != 0)
            verify_ok = 0;
        ok = st->restore_state == NETREC_OP_DONE && verify_ok;
        cancelled = st->restore_state == NETREC_OP_CANCELLED;
        failed = !ok && !cancelled;
        name = st->restore_name;
        part = st->restore_partition;
        md5 = st->restore_md5;
        size = st->restore_total;
        err = st->restore_error[0] ? st->restore_error : st->restore_msg;
        mode = st->restore_stock ? T(ui, "恢复原厂备份", "Stock restore")
                                 : T(ui, "从设备备份恢复", "Device backup restore");
    }

    lv_obj_t *card = mk_card(ui, parent);
    lv_obj_set_width(card, LV_PCT(100));
    lv_obj_set_flex_grow(card, 1);
    lv_obj_t *cc = mk_base(card);
    lv_obj_set_size(cc, LV_PCT(100), LV_PCT(100));
    flex(cc, LV_FLEX_FLOW_COLUMN);
    pad(cc, 22, 14, 22, 12);
    lv_obj_set_style_pad_row(cc, 8, 0);

    lv_obj_t *ban = mk_base(cc);
    lv_obj_set_size(ban, LV_PCT(100), 96);
    flex(ban, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(ban, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(ban, 16, 0);
    lv_obj_t *big = mk_base(ban);
    lv_obj_set_size(big, 84, 84);
    lv_color_t bgc = ok ? ui->th.ok : cancelled ? ui->th.warn : ui->th.danger;
    lv_obj_set_style_bg_color(big, bgc, 0);
    lv_obj_set_style_bg_opa(big, LV_OPA_COVER, 0);
    lv_obj_set_style_radius(big, 2, 0);
    lv_obj_t *bi = mk_lbl(big, ok ? ICON_CHECK : cancelled ? ICON_WARNING : ICON_ERROR,
                          F_ICON, lv_color_hex(ok || !cancelled ? 0xFFFFFF : 0x000000));
    lv_obj_center(bi);
    lv_obj_t *bcol = mk_base(ban);
    lv_obj_set_flex_grow(bcol, 1);
    lv_obj_set_height(bcol, 88);
    flex(bcol, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(bcol, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_CENTER);
    const char *title;
    if (kind == 0)
        title = ok ? (st->flash_dryrun ? T(ui, "试运行完成", "Dry run complete")
                                       : T(ui, "刷写成功", "Flash succeeded"))
                   : cancelled ? T(ui, "已取消刷写", "Flash cancelled")
                               : T(ui, "刷写失败", "Flash failed");
    else if (kind == 1)
        title = ok ? T(ui, "备份成功", "Backup succeeded")
                   : cancelled ? T(ui, "已取消备份", "Backup cancelled")
                               : T(ui, "备份失败", "Backup failed");
    else
        title = ok ? T(ui, "恢复成功", "Restore succeeded")
                   : cancelled ? T(ui, "已取消恢复", "Restore cancelled")
                               : T(ui, "恢复失败", "Restore failed");
    mk_lbl(bcol, title, F_TITLE, ui->th.text);
    if (ok) {
        if (kind == 0 && st->flash_dryrun)
            F(ui, buf, sizeof(buf), "未写入设备，镜像检查正常，可以继续其他操作。",
              "Nothing was written; image checks passed.");
        else if (kind == 0)
            F(ui, buf, sizeof(buf), "镜像已写入 %s，内容核对一致，可以继续其他操作。",
              "Image written to %s and verified.", part);
        else if (kind == 1)
            F(ui, buf, sizeof(buf), "备份文件已保存，校验值已生成。",
              "Backup saved and checksum generated.");
        else
            F(ui, buf, sizeof(buf), "备份已恢复到 %s，内容核对一致，可以继续其他操作。",
              "Backup restored to %s and verified.", part);
    } else if (cancelled) {
        F(ui, buf, sizeof(buf), "操作已取消，未完成；目标分区内容未确认变更。",
          "Cancelled before completion; target state is not confirmed.");
    } else {
        F(ui, buf, sizeof(buf), "原因：%s", "Reason: %s",
          err[0] ? err : T(ui, "操作失败，请查看日志。", "Failed, check logs."));
    }
    lv_obj_t *bs = mk_lbl(bcol, buf, F_SMALL, ui->th.muted);
    lv_obj_set_width(bs, LV_PCT(100));
    lv_label_set_long_mode(bs, LV_LABEL_LONG_WRAP);

    char sz[32], szp[32], tm[32];
    netrec_fmt_size(size, sz, sizeof(sz));
    netrec_fmt_size(ui_part_size(ui, part), szp, sizeof(szp));
    const char *finished =
        kind == 0 ? (st->flash_finished_at[0] ? st->flash_finished_at : "--")
      : kind == 1 ? (st->backup_finished_at[0] ? st->backup_finished_at : "--")
                  : (st->restore_finished_at[0] ? st->restore_finished_at : "--");
    build_review_row(ui, cc, T(ui, "文件", "File"), name, F_BOLD, ui->th.text);
    build_review_row(ui, cc, T(ui, "目标分区", "Target"), part, F_BOLD, ui->th.text);
    build_review_row(ui, cc, T(ui, "文件 md5", "File md5"),
                     md5[0] ? md5 : "--", F_SMALL, ui->th.text);
    if (ok) {
        if (kind == 1)
            F(ui, buf, sizeof(buf), "备份文件已保存", "Backup saved");
        else
            F(ui, buf, sizeof(buf), "内容一致 · 可以继续其他操作", "Content matches");
    } else if (cancelled)
        F(ui, buf, sizeof(buf), "未完成 · 请重新开始", "Not completed");
    else
        F(ui, buf, sizeof(buf), "核对未通过 · 请勿直接重启", "Verification failed");
    build_review_row(ui, cc, T(ui, "核对结果", "Verification result"), buf,
                     F_BOLD, ok ? ui->th.ok_text :
                     cancelled ? ui->th.warn_text : ui->th.danger_text);
    if (dur > 0.05)
        F(ui, buf, sizeof(buf), "%s · 耗时 %.1f 秒", "%s · %.1f s", mode, dur);
    else
        F(ui, buf, sizeof(buf), "%s", "%s", mode);
    build_review_row(ui, cc, T(ui, "方式 / 耗时", "Mode / time"), buf, F_BOLD,
                     ui->th.text);
    build_review_row(ui, cc, T(ui, "完成时间", "Finished at"), finished,
                     F_SMALL, ui->th.text);

    /* verify card */
    lv_obj_t *vc = mk_base(cc);
    lv_obj_set_size(vc, LV_PCT(100), 240);
    box(vc, ui->th.surface, ui->th.border, 1);
    lv_obj_t *vcc = mk_base(vc);
    lv_obj_set_size(vcc, LV_PCT(100), LV_PCT(100));
    flex(vcc, LV_FLEX_FLOW_COLUMN);
    pad(vcc, 14, 10, 14, 10);
    lv_obj_set_style_pad_row(vcc, 6, 0);
    lv_obj_t *vh = mk_base(vcc);
    lv_obj_set_size(vh, LV_PCT(100), 40);
    flex(vh, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(vh, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(vh, 10, 0);
    lv_obj_t *vht = mk_lbl(vh, T(ui, "核对结果与后续", "Result & next steps"),
                           F_BOLD, ui->th.text);
    lv_obj_set_flex_grow(vht, 1);
    lv_obj_t *vp = mk_base(vh);
    lv_obj_set_height(vp, 40);
    box(vp, ui->th.surface, ok ? ui->th.ok : cancelled ? ui->th.warn : ui->th.danger, 1);
    lv_obj_set_style_pad_left(vp, 8, 0);
    lv_obj_set_style_pad_right(vp, 8, 0);
    lv_obj_t *vpl = mk_lbl(vp, ok ? T(ui, "内容核对一致", "Verified") :
                              cancelled ? T(ui, "未完成", "Incomplete") :
                                          T(ui, "核对不一致", "Mismatch"),
                           F_SMALL, ok ? ui->th.ok_text :
                           cancelled ? ui->th.warn_text : ui->th.danger_text);
    lv_obj_center(vpl);
    lv_obj_t *grid = mk_base(vcc);
    lv_obj_set_width(grid, LV_PCT(100));
    lv_obj_set_flex_grow(grid, 1);
    flex(grid, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(grid, 18, 0);
    lv_obj_t *gl = mk_base(grid);
    lv_obj_set_flex_grow(gl, 1);
    lv_obj_set_height(gl, LV_PCT(100));
    flex(gl, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(gl, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_START);
    mk_lbl(gl, T(ui, "核对结果", "Result"), F_SMALL, ui->th.muted);
    F(ui, buf, sizeof(buf), "目标分区：%s · 容量 %s", "Target: %s · capacity %s",
      part, szp);
    mk_lbl(gl, buf, F_SMALL, ui->th.text);
    F(ui, buf, sizeof(buf), "写入大小：%s", "Written: %s", sz);
    mk_lbl(gl, buf, F_SMALL, ui->th.text);
    F(ui, buf, sizeof(buf), "核对结果：%s", "Result: %s",
      ok ? (kind == 1 ? T(ui, "文件已保存", "file saved")
                      : T(ui, "内容一致", "content matches")) :
      cancelled ? T(ui, "未完成", "incomplete") :
                  T(ui, "内容不一致", "mismatch"));
    mk_lbl(gl, buf, F_SMALL, ok ? ui->th.ok_text :
                            cancelled ? ui->th.warn_text : ui->th.danger_text);
    if (kind == 0 && st->flash_verify_md5[0] && st->flash_image_md5[0]) {
        int same = strcmp(st->flash_verify_md5, st->flash_image_md5) == 0;
        mk_lbl(gl, same ? T(ui, "源 md5 与核对 md5 一致", "Source md5 matches")
                        : T(ui, "源 md5 与核对 md5 不一致", "Source md5 mismatch"),
               F_SMALL, same ? ui->th.ok_text : ui->th.danger_text);
    }
    lv_obj_t *gr = mk_base(grid);
    lv_obj_set_flex_grow(gr, 1);
    lv_obj_set_height(gr, LV_PCT(100));
    flex(gr, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(gr, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_START);
    lv_obj_set_style_pad_row(gr, 8, 0);
    if (ok) {
        const char *nt = kind == 0
            ? T(ui, "可继续刷写其他镜像，或重启回 Android（需确认）。",
                "Flash another image, or reboot to Android (confirm).")
            : kind == 1
            ? T(ui, "可继续新建备份，或重启回 Android（需确认）。",
                "Create another backup, or reboot to Android (confirm).")
            : T(ui, "可继续备份或刷写，或重启回 Android（需确认）。",
                "Back up or flash again, or reboot to Android (confirm).");
        result_suggestion(ui, gr, T(ui, "后续建议", "Next steps"), nt);
    } else if (cancelled) {
        result_suggestion(ui, gr, T(ui, "下一步", "Next steps"),
            T(ui, "可以返回列表重新开始，或查看日志确认当前状态。",
               "Return to the list to retry, or check logs."));
    } else {
        result_suggestion(ui, gr, T(ui, "遇到问题", "Troubleshooting"),
            T(ui, "请检查文件与目标分区后重试，或查看日志排查。",
               "Check the file and target, retry, or view logs."));
    }

    /* actions */
    lv_obj_t *a1 = mk_base(parent);
    lv_obj_set_size(a1, LV_PCT(100), 104);
    flex(a1, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(a1, 14, 0);
    lv_obj_t *cont = mk_btn(ui, a1,
        kind == 0 ? T(ui, "继续刷写其他镜像", "Flash another image") :
        kind == 1 ? T(ui, "继续备份", "Back up again") :
                    T(ui, "返回备份列表", "Back to backups"),
        BS_NORMAL, 104);
    lv_obj_set_flex_grow(cont, 1);
    add_click(cont, ui, CK_RESULT_CONTINUE, kind, NULL);
    lv_obj_t *reb = mk_btn(ui, a1, T(ui, "重启回 Android", "Reboot to Android"),
                           BS_ACCENT, 104);
    lv_obj_set_flex_grow(reb, 1);
    add_click(reb, ui, CK_REBOOT_OPEN, 0, NULL);

    lv_obj_t *a2 = mk_base(parent);
    lv_obj_set_size(a2, LV_PCT(100), 96);
    flex(a2, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(a2, 14, 0);
    lv_obj_t *fin = mk_btn(ui, a2, T(ui, "完成", "Done"), BS_NORMAL, 96);
    lv_obj_set_flex_grow(fin, 1);
    add_click(fin, ui, CK_RESULT_FINISH, kind, NULL);
    lv_obj_t *logs = mk_btn(ui, a2, T(ui, "查看日志", "View logs"),
                            BS_NORMAL, 96);
    lv_obj_set_flex_grow(logs, 1);
    add_click(logs, ui, CK_RESULT_LOGS, 0, NULL);
}

static void build_flash(ui_t *ui, lv_obj_t *parent)
{
    netrec_state_t *st = ui->st;
    if (st->flash_view == NETREC_FLASH_VIEW_REVIEW) {
        build_flash_review(ui, parent);
    } else if (st->flash_view == NETREC_FLASH_VIEW_PROGRESS) {
        build_flash_progress(ui, parent);
    } else if (st->flash_view == NETREC_FLASH_VIEW_RESULT) {
        build_result(ui, parent, 0);
    } else {
        build_flash_list(ui, parent);
    }
}

/* ------------------------------------------------------------------ */
/* BACKUP                                                              */
/* ------------------------------------------------------------------ */

static void build_backup_main(ui_t *ui, lv_obj_t *parent)
{
    netrec_state_t *st = ui->st;
    char buf[512];
    add_error_banner(ui, parent);

    /* new backup card */
    lv_obj_t *pc = mk_card(ui, parent);
    lv_obj_set_size(pc, LV_PCT(100), 500);
    lv_obj_t *pcc = mk_base(pc);
    lv_obj_set_size(pcc, LV_PCT(100), LV_PCT(100));
    flex(pcc, LV_FLEX_FLOW_COLUMN);
    pad(pcc, 20, 12, 20, 12);
    lv_obj_set_style_pad_row(pcc, 8, 0);

    lv_obj_t *h = mk_base(pcc);
    lv_obj_set_size(h, LV_PCT(100), 80);
    flex(h, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(h, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(h, 10, 0);
    lv_obj_t *ht = mk_lbl(h, T(ui, "新建备份", "New backup"), F_TITLE, ui->th.text);
    lv_obj_set_flex_grow(ht, 1);
    char sz[32];
    netrec_fmt_size(st->cache_free ? st->cache_free : st->free_space, sz, sizeof(sz));
    F(ui, buf, sizeof(buf), "设备可用空间 %s", "Free space %s", sz);
    mk_lbl(h, buf, F_SMALL, ui->th.muted);
    lv_obj_t *info = mk_icon_btn(ui, h, ICON_INFO, BS_OUTLINE);
    add_click(info, ui, CK_OPEN_DLG, DLG_BACKUP_STREAM_INFO, NULL);

    lv_obj_t *seg = mk_base(pcc);
    lv_obj_set_size(seg, LV_PCT(100), 88);
    flex(seg, LV_FLEX_FLOW_ROW);
    lv_obj_t *s0 = mk_btn_ex(ui, seg,
        T(ui, "保存到设备（占空间·重启保留）", "Save to device (uses space)"),
        ui->backup_dest_stream ? BS_NORMAL : BS_ACCENT, 88, 0, 1);
    lv_obj_set_flex_grow(s0, 1);
    add_click(s0, ui, CK_BACKUP_DEST, 0, NULL);
    lv_obj_t *s1 = mk_btn_ex(ui, seg,
        T(ui, "直接保存到电脑（不占空间）", "Save to PC (no device space)"),
        ui->backup_dest_stream ? BS_ACCENT : BS_NORMAL, 88, 0, 1);
    lv_obj_set_flex_grow(s1, 1);
    add_click(s1, ui, CK_BACKUP_DEST, 1, NULL);

    static const char *parts[3] = { "boot", "recovery", "system" };
    for (int i = 0; i < 3; i++) {
        const char *part = parts[i];
        lv_obj_t *row = mk_base(pcc);
        lv_obj_set_size(row, LV_PCT(100), 88);
        box(row, ui->th.surface, ui->th.border, 1);
        flex(row, LV_FLEX_FLOW_ROW);
        lv_obj_set_flex_align(row, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                              LV_FLEX_ALIGN_CENTER);
        pad(row, 16, 0, 12, 0);
        lv_obj_set_style_pad_column(row, 12, 0);
        lv_obj_t *pn = mk_lbl(row, part, F_BOLD32, ui->th.text);
        lv_obj_set_width(pn, 140);
        lv_label_set_long_mode(pn, LV_LABEL_LONG_CLIP);
        netrec_fmt_size(ui_part_size(ui, part), sz, sizeof(sz));
        mk_lbl(row, sz, F_BOLD, ui->th.text);
        if (strcmp(part, "system") == 0) {
            lv_obj_t *tag = mk_base(row);
            lv_obj_set_height(tag, 40);
            box(tag, ui->th.surface, ui->th.warn, 1);
            lv_obj_set_style_pad_left(tag, 8, 0);
            lv_obj_set_style_pad_right(tag, 8, 0);
            lv_obj_t *tl = mk_lbl(tag, T(ui, "推荐保存到电脑", "Recommended: save to PC"),
                                  F_SMALL, ui->th.warn_text);
            lv_obj_center(tl);
        }
        lv_obj_t *sp = mk_base(row);
        lv_obj_set_flex_grow(sp, 1);
        int locked = ui_lock_busy(ui) || st->wifi_rebooting;
        lv_obj_t *sb = mk_btn_ex(ui, row, T(ui, "开始备份", "Start"),
                                 BS_ACCENT, 88, locked, 0);
        add_click(sb, ui, CK_BACKUP_START, i, part);
    }

    if (ui_lock_busy(ui))
        add_lock_note(ui, parent, ui_lock_text(ui, buf, sizeof(buf)));

    /* backup list card */
    lv_obj_t *lc = mk_card(ui, parent);
    lv_obj_set_width(lc, LV_PCT(100));
    lv_obj_set_flex_grow(lc, 1);
    lv_obj_t *lcc = mk_base(lc);
    lv_obj_set_size(lcc, LV_PCT(100), LV_PCT(100));
    flex(lcc, LV_FLEX_FLOW_COLUMN);
    pad(lcc, 16, 10, 16, 12);
    lv_obj_set_style_pad_row(lcc, 8, 0);
    lv_obj_t *lh = mk_base(lcc);
    lv_obj_set_size(lh, LV_PCT(100), 80);
    flex(lh, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(lh, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(lh, 10, 0);
    lv_obj_t *lht = mk_lbl(lh, T(ui, "备份列表", "Backups"), F_TITLE, ui->th.text);
    lv_obj_set_flex_grow(lht, 1);
    F(ui, buf, sizeof(buf), "%d 个 · 保存在设备", "%d · on device",
      st->backup_count);
    mk_lbl(lh, buf, F_SMALL, ui->th.muted);
    lv_obj_t *rf = mk_btn_ex(ui, lh, T(ui, "刷新", "Refresh"), BS_NORMAL, 88, 0, 1);
    add_click(rf, ui, CK_BACKUP_REFRESH, 0, NULL);

    lv_obj_t *bl = mk_base(lcc);
    lv_obj_set_width(bl, LV_PCT(100));
    lv_obj_set_flex_grow(bl, 1);
    flex(bl, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_style_pad_row(bl, 8, 0);
    lv_obj_add_flag(bl, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scroll_dir(bl, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(bl, LV_SCROLLBAR_MODE_OFF);
    if (st->backup_count == 0)
        mk_para(bl, T(ui, "还没有备份。选择上面的分区并点「开始备份」。",
                      "No backups yet. Pick a partition above and tap Start."),
                F_BODY, ui->th.muted);
    for (int i = 0; i < st->backup_count; i++) {
        netrec_backup_t *bk = &st->backups[i];
        lv_obj_t *row = mk_base(bl);
        lv_obj_set_size(row, LV_PCT(100), 120);
        box(row, ui->th.surface, ui->th.border, 1);
        flex(row, LV_FLEX_FLOW_ROW);
        lv_obj_set_flex_align(row, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                              LV_FLEX_ALIGN_CENTER);
        pad(row, 10, 6, 10, 6);
        lv_obj_set_style_pad_column(row, 8, 0);
        lv_obj_t *mc = mk_base(row);
        lv_obj_set_flex_grow(mc, 1);
        lv_obj_set_height(mc, 100);
        flex(mc, LV_FLEX_FLOW_COLUMN);
        lv_obj_set_flex_align(mc, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START,
                              LV_FLEX_ALIGN_CENTER);
        lv_obj_t *r1 = mk_base(mc);
        lv_obj_set_size(r1, LV_PCT(100), 36);
        flex(r1, LV_FLEX_FLOW_ROW);
        lv_obj_set_flex_align(r1, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                              LV_FLEX_ALIGN_CENTER);
        lv_obj_set_style_pad_column(r1, 8, 0);
        lv_obj_t *bn = mk_lbl(r1, bk->name, F_BOLD, ui->th.text);
        lv_obj_set_flex_grow(bn, 1);
        lv_label_set_long_mode(bn, LV_LABEL_LONG_CLIP);
        lv_obj_t *tag = mk_base(r1);
        lv_obj_set_height(tag, 34);
        box(tag, ui->th.surface, bk->stock ? ui->th.ok : ui->th.accent, 1);
        lv_obj_set_style_pad_left(tag, 6, 0);
        lv_obj_set_style_pad_right(tag, 6, 0);
        F(ui, buf, sizeof(buf), "%s · %s", "%s · %s", bk->partition,
          bk->stock ? T(ui, "原厂", "stock")
                    : (strcmp(bk->partition, "system") == 0
                           ? T(ui, "推荐", "recommended")
                           : T(ui, "设备备份", "device")));
        lv_obj_t *tl = mk_lbl(tag, buf, F_SMALL,
                              bk->stock ? ui->th.ok_text : ui->th.accent);
        lv_obj_center(tl);
        char tm[32];
        fmt_time_short(bk->mtime, tm, sizeof(tm));
        mk_lbl(r1, tm, F_SMALL, ui->th.muted);
        netrec_fmt_size(bk->size, sz, sizeof(sz));
        F(ui, buf, sizeof(buf), "%s · md5 %s", "%s · md5 %s", sz,
          bk->md5[0] ? bk->md5 : "--");
        lv_obj_t *ml = mk_lbl(mc, buf, F_SMALL, ui->th.muted);
        lv_obj_set_width(ml, LV_PCT(100));
        lv_label_set_long_mode(ml, LV_LABEL_LONG_CLIP);

        lv_obj_t *dl = mk_btn_ex(ui, row, T(ui, "下载", "Get"), BS_NORMAL, 88, 0, 1);
        lv_obj_set_style_pad_left(dl, 10, 0);
        lv_obj_set_style_pad_right(dl, 10, 0);
        add_click(dl, ui, CK_BACKUP_DOWNLOAD, i, bk->name);
        int locked = ui_lock_busy(ui);
        lv_obj_t *rs = mk_btn_ex(ui, row, T(ui, "恢复", "Restore"),
                                 BS_ACCENT, 88, locked, 1);
        lv_obj_set_style_pad_left(rs, 10, 0);
        lv_obj_set_style_pad_right(rs, 10, 0);
        if (!locked) {
            char a[160];
            snprintf(a, sizeof(a), "%s\t%s", bk->name, bk->partition);
            add_click(rs, ui, CK_BACKUP_RESTORE, i, a);
        }
        lv_obj_t *db = mk_btn_ex(ui, row, T(ui, "删除", "Delete"),
                                 BS_NORMAL, 88, locked, 1);
        lv_obj_set_style_pad_left(db, 10, 0);
        lv_obj_set_style_pad_right(db, 10, 0);
        if (!locked)
            add_click(db, ui, CK_BACKUP_DELETE, i, bk->name);
    }

    /* stock recovery card */
    lv_obj_t *sc = mk_card(ui, parent);
    lv_obj_set_size(sc, LV_PCT(100), 340);
    add_left_bar(sc, st->stock_backup ? ui->th.ok : ui->th.muted, 8);
    lv_obj_t *scc = mk_base(sc);
    lv_obj_set_size(scc, LV_PCT(100), LV_PCT(100));
    flex(scc, LV_FLEX_FLOW_COLUMN);
    pad(scc, 30, 10, 18, 10);
    lv_obj_set_style_pad_row(scc, 6, 0);
    lv_obj_t *sh = mk_base(scc);
    lv_obj_set_size(sh, LV_PCT(100), 44);
    flex(sh, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(sh, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(sh, 10, 0);
    lv_obj_t *sht = mk_lbl(sh, T(ui, "恢复原厂 recovery / 回滚", "Stock recovery / rollback"),
                           F_BOLD32, ui->th.text);
    lv_obj_set_flex_grow(sht, 1);
    lv_obj_t *okp = mk_base(sh);
    lv_obj_set_height(okp, 38);
    box(okp, ui->th.surface, st->stock_backup ? ui->th.ok : ui->th.danger, 1);
    lv_obj_set_style_pad_left(okp, 8, 0);
    lv_obj_set_style_pad_right(okp, 8, 0);
    lv_obj_t *okl = mk_lbl(okp, st->stock_backup
                               ? T(ui, "已检测到原厂备份", "Stock backup found")
                               : T(ui, "未找到原厂备份", "No stock backup"),
                           F_SMALL, st->stock_backup ? ui->th.ok_text : ui->th.danger_text);
    lv_obj_center(okl);
    lv_obj_t *body = mk_base(scc);
    lv_obj_set_width(body, LV_PCT(100));
    lv_obj_set_flex_grow(body, 1);
    flex(body, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(body, 16, 0);
    lv_obj_t *bl2 = mk_base(body);
    lv_obj_set_flex_grow(bl2, 1);
    lv_obj_set_height(bl2, LV_PCT(100));
    flex(bl2, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(bl2, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_CENTER);
    mk_info_row(ui, bl2, T(ui, "备份文件", "Backup file"),
                st->stock_backup ? st->stock_backup_name
                                 : T(ui, "—", "—"),
                F_SMALL, ui->th.text);
    mk_info_row(ui, bl2, T(ui, "目标分区", "Target"),
                T(ui, "recovery · 64 MB", "recovery · 64 MB"), F_SMALL, ui->th.text);
    mk_info_row(ui, bl2, "md5",
                st->stock_backup_md5[0] ? st->stock_backup_md5 : "--",
                F_SMALL, ui->th.text);
    lv_obj_t *hr = mk_base(bl2);
    lv_obj_set_size(hr, LV_PCT(100), 88);
    flex(hr, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(hr, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(hr, 10, 0);
    lv_obj_t *hl = mk_lbl(hr, T(ui, "没有原厂备份？", "No stock backup?"),
                          F_SMALL, ui->th.muted);
    lv_obj_set_flex_grow(hl, 1);
    lv_obj_t *hp = mk_btn_ex(ui, hr, T(ui, "如何准备…", "How to prepare…"),
                             BS_NORMAL, 88, 0, 1);
    add_click(hp, ui, CK_OPEN_DLG, DLG_BACKUP_PREPARE, NULL);

    lv_obj_t *br = mk_base(body);
    lv_obj_set_width(br, 330);
    lv_obj_set_height(br, LV_PCT(100));
    flex(br, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(br, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_row(br, 10, 0);
    int locked = ui_lock_busy(ui);
    lv_obj_t *rest = mk_btn_ex(ui, br, T(ui, "恢复原厂 recovery", "Restore stock recovery"),
                               BS_ACCENT, 104, locked, 0);
    lv_obj_set_width(rest, LV_PCT(100));
    if (!locked)
        add_click(rest, ui, CK_RESTORE_STOCK, 0, NULL);
    lv_obj_t *other = mk_btn_ex(ui, br, T(ui, "从其他备份恢复…", "Restore other backup…"),
                                BS_NORMAL, 96, locked || st->backup_count == 0, 0);
    lv_obj_set_width(other, LV_PCT(100));
    if (!locked && st->backup_count > 0)
        add_click(other, ui, CK_RESTORE_OTHER, 0, NULL);
}

static void build_backup_offer(ui_t *ui, lv_obj_t *parent)
{
    netrec_state_t *st = ui->st;
    char buf[512], sz[32];
    lv_obj_t *card = mk_card(ui, parent);
    lv_obj_set_width(card, LV_PCT(100));
    lv_obj_set_flex_grow(card, 1);
    lv_obj_t *cc = mk_base(card);
    lv_obj_set_size(cc, LV_PCT(100), LV_PCT(100));
    flex(cc, LV_FLEX_FLOW_COLUMN);
    pad(cc, 26, 20, 26, 20);
    lv_obj_set_style_pad_row(cc, 12, 0);
    lv_obj_t *tr = mk_base(cc);
    lv_obj_set_size(tr, LV_PCT(100), 64);
    flex(tr, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(tr, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(tr, 12, 0);
    mk_lbl(tr, ICON_FILE_UPLOAD, F_ICON, ui->th.accent);
    mk_lbl(tr, T(ui, "请在电脑网页端接收", "Receive on the PC web page"),
           F_TITLE, ui->th.text);
    netrec_fmt_size(st->backup_total, sz, sizeof(sz));
    F(ui, buf, sizeof(buf), "备份文件：%s · 分区 %s · 大小 %s",
      "Backup: %s · partition %s · size %s",
      st->backup_name, st->backup_partition, sz);
    mk_para(cc, buf, F_BODY, ui->th.muted);

    lv_obj_t *urlc = mk_base(cc);
    lv_obj_set_size(urlc, LV_PCT(100), LV_SIZE_CONTENT);
    box(urlc, ui->th.surface, ui->th.border, 1);
    lv_obj_t *uc = mk_base(urlc);
    lv_obj_set_size(uc, LV_PCT(100), LV_SIZE_CONTENT);
    flex(uc, LV_FLEX_FLOW_COLUMN);
    pad(uc, 14, 12, 14, 12);
    lv_obj_set_style_pad_row(uc, 6, 0);
    mk_lbl(uc, T(ui, "Web 接收地址", "Web receive address"), F_SMALL, ui->th.muted);
    lv_obj_t *ul = mk_para(uc, st->backup_url[0] ? st->backup_url : "--",
                           F_BOLD, ui->th.accent);
    lv_obj_set_style_text_font(ul, F_SMALL, 0);
    lv_obj_set_style_text_color(ul, ui->th.accent, 0);

    lv_obj_t *ib = mk_info_box(ui, cc);
    F(ui, buf, sizeof(buf), "%d 秒", "%d s", st->backup_expires_in);
    mk_info_row(ui, ib, T(ui, "剩余有效期", "Valid for"), buf, F_BOLD, ui->th.warn_text);
    mk_info_row(ui, ib, T(ui, "备份方式", "Method"),
                T(ui, "直接保存到电脑（不占设备空间）", "Direct to PC (no device space)"),
                F_BOLD, ui->th.text);
    mk_info_row(ui, ib, T(ui, "保存位置", "Saved to"),
                T(ui, "电脑浏览器下载 .img 文件", "Browser downloads a .img file"),
                F_BOLD, ui->th.text);
    mk_note_box(ui, cc,
        T(ui, "请保持设备供电，不要关闭浏览器；完成后浏览器会下载 .img 文件并显示文件 md5。",
           "Keep the device powered and the browser open; the .img file downloads and shows its md5 when done."),
        ui->th.accent_soft, ui->th.accent, ui->th.text, F_SMALL);
    add_lock_note(ui, cc, T(ui, "等待接收期间，设备和网页端暂时不能进行其他操作；请等待完成",
                            "Waiting for the PC: other operations are paused"));
    lv_obj_t *sp = mk_base(cc);
    lv_obj_set_flex_grow(sp, 1);

    lv_obj_t *actions = mk_base(parent);
    lv_obj_set_size(actions, LV_PCT(100), 104);
    flex(actions, LV_FLEX_FLOW_ROW);
    lv_obj_t *cancel = mk_btn(ui, actions, T(ui, "取消备份", "Cancel backup"),
                              BS_DANGER, 104);
    lv_obj_set_flex_grow(cancel, 1);
    add_click(cancel, ui, CK_BACKUP_CANCEL, 0, NULL);
}

static void build_restore_review(ui_t *ui, lv_obj_t *parent)
{
    netrec_state_t *st = ui->st;
    char buf[512], sz[32], psz[32];
    add_error_banner(ui, parent);
    lv_obj_t *card = mk_card(ui, parent);
    lv_obj_set_width(card, LV_PCT(100));
    lv_obj_set_flex_grow(card, 1);
    lv_obj_t *cc = mk_base(card);
    lv_obj_set_size(cc, LV_PCT(100), LV_PCT(100));
    flex(cc, LV_FLEX_FLOW_COLUMN);
    pad(cc, 22, 16, 22, 16);
    lv_obj_set_style_pad_row(cc, 8, 0);
    lv_obj_t *tr = mk_base(cc);
    lv_obj_set_size(tr, LV_PCT(100), 64);
    flex(tr, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(tr, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(tr, 12, 0);
    mk_lbl(tr, ICON_RESTORE, F_ICON, ui->th.accent);
    lv_obj_t *tt = mk_lbl(tr, "", F_TITLE, ui->th.text);
    lv_obj_set_flex_grow(tt, 1);
    lv_label_set_long_mode(tt, LV_LABEL_LONG_CLIP);
    F(ui, buf, sizeof(buf), "审核：即将恢复 %s", "Review: restoring %s",
      st->restore_partition);
    lv_label_set_text(tt, buf);
    lv_obj_t *badge = mk_base(tr);
    lv_obj_set_height(badge, 44);
    box(badge, ui->th.surface, ui->th.warn, 1);
    lv_obj_set_style_pad_left(badge, 10, 0);
    lv_obj_set_style_pad_right(badge, 10, 0);
    lv_obj_t *bl = mk_lbl(badge, T(ui, "请仔细核对", "Check carefully"),
                          F_SMALL, ui->th.warn_text);
    lv_obj_center(bl);

    netrec_fmt_size(st->restore_total, sz, sizeof(sz));
    netrec_fmt_size(ui_part_size(ui, st->restore_partition), psz, sizeof(psz));
    build_review_row(ui, cc, T(ui, "备份文件", "Backup file"), st->restore_name,
                     F_BOLD, ui->th.text);
    F(ui, buf, sizeof(buf), "%s · 容量 %s", "%s · capacity %s",
      st->restore_partition, psz);
    build_review_row(ui, cc, T(ui, "目标分区", "Target partition"), buf,
                     F_BOLD, ui->th.text);
    build_review_row(ui, cc, T(ui, "大小", "Size"), sz, F_BOLD, ui->th.text);
    build_review_row(ui, cc, T(ui, "备份 md5", "Backup md5"),
                     st->restore_md5[0] ? st->restore_md5 : "--", F_SMALL,
                     ui->th.text);
    build_review_row(ui, cc, T(ui, "来源", "Source"),
                     st->restore_stock ? T(ui, "原厂备份", "Stock backup")
                                       : T(ui, "设备备份", "Device backup"),
                     F_BOLD, ui->th.text);
    F(ui, buf, sizeof(buf),
      "将发生什么：%s 分区将被该备份替换；写入期间请勿断电，同一时间只能进行这一项操作，其他操作会暂时不可用。如果核对结果不一致，会明确提示失败原因，不会显示成功。",
      "What happens: %s will be replaced by this backup. Do not power off; only one operation runs at a time. A mismatch is reported as failure, never success.",
      st->restore_partition);
    mk_note_box(ui, cc, buf, ui->th.warn_bg, ui->th.warn, ui->th.warn_text,
                F_BODY);
    if (ui_lock_busy(ui))
        add_lock_note(ui, cc, ui_lock_text(ui, buf, sizeof(buf)));

    lv_obj_t *actions = mk_base(parent);
    lv_obj_set_size(actions, LV_PCT(100), 104);
    flex(actions, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(actions, 14, 0);
    lv_obj_t *back = mk_btn(ui, actions, T(ui, "返回", "Back"), BS_NORMAL, 104);
    lv_obj_set_flex_grow(back, 1);
    add_click(back, ui, CK_RESTORE_BACK, 0, NULL);
    int can_go = !ui_lock_busy(ui);
    lv_obj_t *cont = mk_btn_ex(ui, actions, T(ui, "继续：二次确认", "Continue: confirm"),
                               BS_ACCENT, 104, !can_go, 0);
    lv_obj_set_flex_grow(cont, 2);
    if (can_go)
        add_click(cont, ui, CK_RESTORE_CONFIRM_OPEN, 0, NULL);
}

static void build_backup(ui_t *ui, lv_obj_t *parent)
{
    netrec_state_t *st = ui->st;
    switch (st->backup_view) {
    case NETREC_BACKUP_VIEW_STREAM_OFFER:
        build_backup_offer(ui, parent);
        break;
    case NETREC_BACKUP_VIEW_RESTORE_REVIEW:
        build_restore_review(ui, parent);
        break;
    case NETREC_BACKUP_VIEW_PROGRESS:
        build_op_progress(ui, parent, st->backup_view_restore);
        break;
    case NETREC_BACKUP_VIEW_RESULT:
        build_result(ui, parent, st->backup_view_restore ? 2 : 1);
        break;
    default:
        build_backup_main(ui, parent);
        break;
    }
}

/* ------------------------------------------------------------------ */
/* SETTINGS                                                            */
/* ------------------------------------------------------------------ */

static void badge(ui_t *ui, lv_obj_t *parent, const char *text, lv_color_t c)
{
    lv_obj_t *b = mk_base(parent);
    lv_obj_set_height(b, 36);
    box(b, ui->th.surface, c, 1);
    lv_obj_set_style_pad_left(b, 8, 0);
    lv_obj_set_style_pad_right(b, 8, 0);
    lv_obj_t *l = mk_lbl(b, text, F_SMALL, c);
    lv_obj_center(l);
}

static void build_settings(ui_t *ui, lv_obj_t *parent)
{
    netrec_state_t *st = ui->st;
    char buf[512];
    add_error_banner(ui, parent);

    /* appearance & language */
    lv_obj_t *ap = mk_card(ui, parent);
    lv_obj_set_size(ap, LV_PCT(100), 280);
    lv_obj_t *apc = mk_base(ap);
    lv_obj_set_size(apc, LV_PCT(100), LV_PCT(100));
    flex(apc, LV_FLEX_FLOW_COLUMN);
    pad(apc, 22, 12, 22, 12);
    lv_obj_set_style_pad_row(apc, 6, 0);
    lv_obj_t *ah = mk_base(apc);
    lv_obj_set_size(ah, LV_PCT(100), 48);
    flex(ah, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(ah, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(ah, 10, 0);
    lv_obj_t *aht = mk_lbl(ah, T(ui, "外观与语言", "Appearance & language"),
                           F_TITLE, ui->th.text);
    lv_obj_set_flex_grow(aht, 1);
    mk_lbl(ah, "APPEARANCE & LANGUAGE", F_SMALL, ui->th.muted);

    lv_obj_t *r1 = mk_base(apc);
    lv_obj_set_size(r1, LV_PCT(100), 88);
    flex(r1, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(r1, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(r1, 12, 0);
    lv_obj_t *t1 = mk_lbl(r1, T(ui, "主题", "Theme"), F_BOLD, ui->th.text);
    lv_obj_set_flex_grow(t1, 1);
    lv_obj_t *seg1 = mk_base(r1);
    lv_obj_set_size(seg1, 380, 88);
    flex(seg1, LV_FLEX_FLOW_ROW);
    lv_obj_t *d = mk_btn_icon(ui, seg1, ICON_DARK_MODE, T(ui, "深色", "Dark"),
                              ui->light ? BS_NORMAL : BS_ACCENT, 88);
    lv_obj_set_flex_grow(d, 1);
    add_click(d, ui, CK_THEME, 0, NULL);
    lv_obj_t *l = mk_btn_icon(ui, seg1, ICON_LIGHT_MODE, T(ui, "浅色", "Light"),
                              ui->light ? BS_ACCENT : BS_NORMAL, 88);
    lv_obj_set_flex_grow(l, 1);
    add_click(l, ui, CK_THEME, 1, NULL);

    lv_obj_t *r2 = mk_base(apc);
    lv_obj_set_size(r2, LV_PCT(100), 88);
    flex(r2, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(r2, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(r2, 12, 0);
    lv_obj_t *t2 = mk_lbl(r2, T(ui, "语言", "Language"), F_BOLD, ui->th.text);
    lv_obj_set_flex_grow(t2, 1);
    lv_obj_t *seg2 = mk_base(r2);
    lv_obj_set_size(seg2, 380, 88);
    flex(seg2, LV_FLEX_FLOW_ROW);
    lv_obj_t *zh = mk_btn_ex(ui, seg2, "中文", ui->lang_en ? BS_NORMAL : BS_ACCENT,
                             88, 0, 0);
    lv_obj_set_flex_grow(zh, 1);
    add_click(zh, ui, CK_LANG, 0, NULL);
    lv_obj_t *en = mk_btn_ex(ui, seg2, "English", ui->lang_en ? BS_ACCENT : BS_NORMAL,
                             88, 0, 0);
    lv_obj_set_flex_grow(en, 1);
    add_click(en, ui, CK_LANG, 1, NULL);

    /* about */
    lv_obj_t *ab = mk_card(ui, parent);
    lv_obj_set_size(ab, LV_PCT(100), 260);
    lv_obj_t *abc = mk_base(ab);
    lv_obj_set_size(abc, LV_PCT(100), LV_PCT(100));
    flex(abc, LV_FLEX_FLOW_COLUMN);
    pad(abc, 22, 8, 22, 8);
    lv_obj_set_style_pad_row(abc, 3, 0);
    lv_obj_t *abh = mk_base(abc);
    lv_obj_set_size(abh, LV_PCT(100), 44);
    flex(abh, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(abh, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(abh, 10, 0);
    lv_obj_t *abht = mk_lbl(abh, T(ui, "关于", "About"), F_TITLE, ui->th.text);
    lv_obj_set_flex_grow(abht, 1);
    mk_lbl(abh, "ABOUT", F_SMALL, ui->th.muted);
    lv_obj_t *kv = mk_base(abc);
    lv_obj_set_size(kv, LV_PCT(100), 140);
    flex(kv, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(kv, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_START);
    const char *vals[4] = {
        T(ui, "Android 设备（运行时读取型号）", "Android device (model read at runtime)"),
        "Nura Recovery v3.0",
        st->build[0] ? st->build : "2026-12-17",
        st->kernel[0] ? st->kernel : "Linux 4.4.x · aarch64"
    };
    const char *keys[4] = {
        T(ui, "设备", "Device"),
        "Recovery",
        T(ui, "构建日期", "Build date"),
        T(ui, "内核", "Kernel")
    };
    for (int i = 0; i < 4; i++) {
        lv_obj_t *row = mk_base(kv);
        lv_obj_set_size(row, LV_PCT(100), 34);
        flex(row, LV_FLEX_FLOW_ROW);
        lv_obj_set_flex_align(row, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                              LV_FLEX_ALIGN_CENTER);
        lv_obj_set_style_pad_column(row, 10, 0);
        lv_obj_t *k = mk_lbl(row, keys[i], F_SMALL, ui->th.muted);
        lv_obj_set_width(k, 150);
        lv_obj_t *v = mk_lbl(row, vals[i], F_SMALL, ui->th.text);
        lv_obj_set_flex_grow(v, 1);
        lv_label_set_long_mode(v, LV_LABEL_LONG_CLIP);
    }
    lv_obj_t *bdg = mk_base(abc);
    lv_obj_set_size(bdg, LV_PCT(100), 44);
    flex(bdg, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(bdg, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(bdg, 8, 0);
    badge(ui, bdg, T(ui, "深色 / 浅色", "Dark / Light"), ui->th.ok_text);
    badge(ui, bdg, T(ui, "中文 / English", "中文 / English"), ui->th.muted);
    badge(ui, bdg, T(ui, "试运行（不写入）", "Dry run (no write)"), ui->th.muted);
    badge(ui, bdg, T(ui, "写入后核对", "Verify after write"), ui->th.muted);

    /* reboot card */
    lv_obj_t *rb = mk_card(ui, parent);
    lv_obj_set_size(rb, LV_PCT(100), 128);
    lv_obj_set_style_border_color(rb, ui->th.danger, 0);
    lv_obj_t *rbc = mk_base(rb);
    lv_obj_set_size(rbc, LV_PCT(100), LV_PCT(100));
    flex(rbc, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(rbc, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    pad(rbc, 20, 0, 16, 0);
    lv_obj_set_style_pad_column(rbc, 14, 0);
    mk_lbl(rbc, ICON_POWER, F_ICON, ui->th.danger_text);
    lv_obj_t *rbt = mk_lbl(rbc, T(ui, "重启回 Android", "Reboot to Android"),
                           F_TITLE, ui->th.danger_text);
    lv_obj_set_flex_grow(rbt, 1);
    lv_obj_t *rbb = mk_btn_ex(ui, rbc, T(ui, "重启 Android", "Reboot Android"),
                              BS_OUTLINE_DANGER, 104, 0, 0);
    add_click(rbb, ui, CK_REBOOT_OPEN, 0, NULL);

    /* logs & diagnostics */
    lv_obj_t *dg = mk_card(ui, parent);
    lv_obj_set_width(dg, LV_PCT(100));
    lv_obj_set_flex_grow(dg, 1);
    lv_obj_t *dgc = mk_base(dg);
    lv_obj_set_size(dgc, LV_PCT(100), LV_PCT(100));
    flex(dgc, LV_FLEX_FLOW_COLUMN);
    pad(dgc, 18, 8, 18, 10);
    lv_obj_set_style_pad_row(dgc, 6, 0);

    lv_obj_t *dh = mk_base(dgc);
    lv_obj_set_size(dh, LV_PCT(100), 80);
    flex(dh, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(dh, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(dh, 10, 0);
    lv_obj_t *dhc = mk_base(dh);
    lv_obj_set_flex_grow(dhc, 1);
    lv_obj_set_height(dhc, 64);
    flex(dhc, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(dhc, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_CENTER);
    mk_lbl(dhc, T(ui, "日志与诊断", "Logs & diagnostics"), F_TITLE, ui->th.text);
    mk_lbl(dhc, "LOGS & DIAGNOSTICS", F_SMALL, ui->th.muted);
    lv_obj_t *lrf = mk_btn_ex(ui, dh, T(ui, "刷新", "Refresh"), BS_NORMAL, 88, 0, 1);
    add_click(lrf, ui, CK_LOG_REFRESH, 0, NULL);
    lv_obj_t *ldl = mk_btn_ex(ui, dh, T(ui, "下载日志", "Download"), BS_NORMAL, 88, 0, 1);
    add_click(ldl, ui, CK_LOG_DOWNLOAD, 0, NULL);

    lv_obj_t *tabs = mk_base(dgc);
    lv_obj_set_size(tabs, LV_PCT(100), 88);
    flex(tabs, LV_FLEX_FLOW_ROW);
    static const char *tab_zh[4] = { "网络", "刷写", "服务", "系统日志" };
    static const char *tab_en[4] = { "Network", "Flash", "Service", "System" };
    for (int i = 0; i < 4; i++) {
        int on = ui->log_tab == i;
        lv_obj_t *tb = lv_btn_create(tabs);
        lv_obj_remove_style_all(tb);
        lv_obj_set_height(tb, 88);
        lv_obj_set_flex_grow(tb, 1);
        lv_obj_set_style_min_width(tb, 88, 0);
        lv_obj_set_style_min_height(tb, 88, 0);
        lv_obj_set_style_bg_opa(tb, LV_OPA_TRANSP, 0);
        lv_obj_set_style_border_color(tb, on ? ui->th.accent : ui->th.border, 0);
        lv_obj_set_style_border_width(tb, on ? 4 : 1, 0);
        lv_obj_set_style_border_side(tb, LV_BORDER_SIDE_BOTTOM, 0);
        lv_obj_set_style_border_opa(tb, LV_OPA_COVER, 0);
        flex(tb, LV_FLEX_FLOW_ROW);
        lv_obj_set_flex_align(tb, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER,
                              LV_FLEX_ALIGN_CENTER);
        lv_obj_t *tl = mk_lbl(tb, ui->lang_en ? tab_en[i] : tab_zh[i], F_BOLD,
                              on ? ui->th.accent : ui->th.muted);
        (void)tl;
        add_click(tb, ui, CK_LOG_TAB, i, NULL);
    }
    mk_lbl(dgc, T(ui, "以下为原始诊断日志，供排查问题使用",
                  "Raw diagnostic logs below, for troubleshooting"),
           F_SMALL, ui->th.muted);

    lv_obj_t *logbox = mk_base(dgc);
    lv_obj_set_width(logbox, LV_PCT(100));
    lv_obj_set_flex_grow(logbox, 1);
    box(logbox, ui->th.surface, ui->th.border, 1);
    lv_obj_add_flag(logbox, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_scroll_dir(logbox, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(logbox, LV_SCROLLBAR_MODE_OFF);
    lv_obj_set_style_pad_all(logbox, 12, 0);
    const char *ltext = st->log_text;
    if (ui->log_tab == 3) {
        static char sysbuf[1400];
        snprintf(sysbuf, sizeof(sysbuf), "%s\n%s",
                 st->dmesg_summary[0] ? st->dmesg_summary : T(ui, "（暂无系统日志）", "(no system log)"),
                 st->service_summary);
        ltext = sysbuf;
    }
    lv_obj_t *ll = mk_para(logbox,
                           ltext[0] ? ltext : T(ui, "（暂无日志）", "(no logs)"),
                           F_SMALL, ui->th.muted);
    lv_obj_set_style_text_line_space(ll, 4, 0);

    lv_obj_t *dm = mk_base(dgc);
    lv_obj_set_size(dm, LV_PCT(100), 96);
    flex(dm, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(dm, 12, 0);
    for (int i = 0; i < 2; i++) {
        lv_obj_t *bx = mk_base(dm);
        lv_obj_set_height(bx, LV_PCT(100));
        lv_obj_set_flex_grow(bx, i == 0 ? 3 : 2);
        box(bx, ui->th.surface, ui->th.border, 1);
        lv_obj_t *bc = mk_base(bx);
        lv_obj_set_size(bc, LV_PCT(100), LV_PCT(100));
        flex(bc, LV_FLEX_FLOW_COLUMN);
        pad(bc, 12, 6, 12, 6);
        mk_lbl(bc, i == 0 ? T(ui, "系统日志摘要", "System log")
                          : T(ui, "服务状态", "Services"),
               F_SMALL, ui->th.text);
        const char *txt = i == 0
            ? (st->dmesg_summary[0] ? st->dmesg_summary : T(ui, "暂无摘要", "No summary"))
            : (st->service_summary[0] ? st->service_summary : T(ui, "暂无状态", "No status"));
        lv_obj_t *l = mk_lbl(bc, txt, F_SMALL, ui->th.muted);
        lv_obj_set_width(l, LV_PCT(100));
        lv_obj_set_flex_grow(l, 1);
        lv_label_set_long_mode(l, LV_LABEL_LONG_WRAP);
    }

    lv_obj_t *da = mk_base(dgc);
    lv_obj_set_size(da, LV_PCT(100), 88);
    flex(da, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(da, 8, 0);
    lv_obj_t *b1 = mk_btn_ex(ui, da, T(ui, "清空筛选", "Clear filter"),
                             BS_NORMAL, 88, 0, 1);
    lv_obj_set_flex_grow(b1, 1);
    add_click(b1, ui, CK_LOG_CLEAR, 0, NULL);
    lv_obj_t *b2 = mk_btn_ex(ui, da, T(ui, "复制诊断信息", "Copy diagnostics"),
                             BS_NORMAL, 88, 0, 1);
    lv_obj_set_flex_grow(b2, 1);
    add_click(b2, ui, CK_LOG_COPY, 0, NULL);
    lv_obj_t *b3 = mk_btn_ex(ui, da, T(ui, "SSH 查看完整日志", "SSH full logs"),
                             BS_NORMAL, 88, 0, 1);
    lv_obj_set_flex_grow(b3, 1);
    add_click(b3, ui, CK_LOG_SSH, 0, NULL);
    (void)buf;
}

/* ------------------------------------------------------------------ */
/* DIALOGS                                                             */
/* ------------------------------------------------------------------ */

static void dlg_topbar(ui_t *ui, lv_obj_t *panel, lv_color_t color)
{
    lv_obj_t *bar = mk_base(panel);
    lv_obj_set_size(bar, LV_PCT(100), 8);
    lv_obj_set_style_bg_color(bar, color, 0);
    lv_obj_set_style_bg_opa(bar, LV_OPA_COVER, 0);
}

static lv_obj_t *dlg_content(ui_t *ui, lv_obj_t *panel)
{
    lv_obj_t *c = mk_base(panel);
    lv_obj_set_width(c, LV_PCT(100));
    lv_obj_set_height(c, LV_SIZE_CONTENT);
    flex(c, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(c, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_START);
    pad(c, 26, 18, 26, 22);
    lv_obj_set_style_pad_row(c, 12, 0);
    return c;
}

static void dlg_title(ui_t *ui, lv_obj_t *parent, const char *icon,
                      const char *title, lv_color_t color)
{
    lv_obj_t *r = mk_base(parent);
    lv_obj_set_size(r, LV_PCT(100), LV_SIZE_CONTENT);
    lv_obj_set_style_min_height(r, 56, 0);
    flex(r, LV_FLEX_FLOW_ROW);
    lv_obj_set_flex_align(r, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_column(r, 12, 0);
    lv_obj_t *ic = mk_lbl(r, icon, F_ICON, color);
    lv_obj_t *tl = mk_lbl(r, title, F_TITLE, ui->th.text);
    lv_obj_set_flex_grow(tl, 1);
    lv_label_set_long_mode(tl, LV_LABEL_LONG_WRAP);
    (void)ic;
}

static void dlg_actions(ui_t *ui, lv_obj_t *parent, const char *cancel_text,
                        const char *confirm_text, int confirm_style,
                        int disabled)
{
    lv_obj_t *r = mk_base(parent);
    lv_obj_set_size(r, LV_PCT(100), 100);
    flex(r, LV_FLEX_FLOW_ROW);
    lv_obj_set_style_pad_column(r, 14, 0);
    if (cancel_text) {
        lv_obj_t *c = mk_btn(ui, r, cancel_text, BS_NORMAL, 100);
        lv_obj_set_flex_grow(c, 1);
        add_click(c, ui, CK_DLG_CANCEL, 0, NULL);
    }
    if (confirm_text) {
        lv_obj_t *ok = mk_btn_ex(ui, r, confirm_text, confirm_style, 100,
                                 disabled, 0);
        lv_obj_set_flex_grow(ok, confirm_text && cancel_text ? 2 : 1);
        if (!disabled)
            add_click(ok, ui, CK_DLG_CONFIRM, 0, NULL);
    }
}

static void dlg_one_action(ui_t *ui, lv_obj_t *parent, const char *text)
{
    lv_obj_t *r = mk_base(parent);
    lv_obj_set_size(r, LV_PCT(100), 100);
    flex(r, LV_FLEX_FLOW_ROW);
    lv_obj_t *b = mk_btn(ui, r, text, BS_NORMAL, 100);
    lv_obj_set_flex_grow(b, 1);
    add_click(b, ui, CK_DLG_CANCEL, 0, NULL);
}

static void dlg_hold_button(ui_t *ui, lv_obj_t *parent, const char *text,
                            int ack, lv_color_t color)
{
    lv_obj_t *b = lv_btn_create(parent);
    lv_obj_remove_style_all(b);
    lv_obj_set_size(b, LV_PCT(100), 104);
    lv_obj_set_style_min_height(b, 88, 0);
    lv_obj_set_style_min_width(b, 88, 0);
    lv_obj_set_style_radius(b, 2, 0);
    lv_color_t tc;
    if (ack) {
        box(b, color, color, 1);
        tc = lv_color_hex(0xFFFFFF);
    } else {
        box(b, ui->th.surface, ui->th.border, 1);
        tc = ui->th.muted;
        lv_obj_add_state(b, LV_STATE_DISABLED);
    }
    flex(b, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(b, LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER);
    lv_obj_set_style_pad_row(b, 6, 0);
    mk_lbl(b, text, F_BOLD32, tc);
    lv_obj_t *bar = mk_base(b);
    lv_obj_set_size(bar, 360, 8);
    lv_obj_set_style_bg_color(bar, ui->th.border, 0);
    lv_obj_set_style_bg_opa(bar, LV_OPA_COVER, 0);
    lv_obj_t *fill = mk_base(bar);
    lv_obj_set_height(fill, LV_PCT(100));
    lv_obj_set_width(fill, LV_PCT(0));
    lv_obj_set_style_bg_color(fill, tc, 0);
    lv_obj_set_style_bg_opa(fill, LV_OPA_COVER, 0);
    ui->hold_bar = fill;
    if (ack)
        add_hold_events(b, ui);
}

static void dlg_kicker(ui_t *ui, lv_obj_t *parent, const char *text,
                       lv_color_t color)
{
    lv_obj_t *l = mk_lbl(parent, text, F_SMALL, color);
    lv_obj_set_width(l, LV_PCT(100));
    lv_label_set_long_mode(l, LV_LABEL_LONG_WRAP);
}

static const char *wifi_sec_of(ui_t *ui, const char *ssid, char *sec,
                               size_t secsz, int *freq, int *pct)
{
    int idx = find_ap_idx(ui, ssid);
    if (idx >= 0) {
        netrec_ap_t *ap = &ui->st->wifi_aps[idx];
        netrec_strcpy(sec, secsz, ap->security);
        if (freq) *freq = ap->freq;
        if (pct) *pct = ap->pct;
        return sec;
    }
    netrec_strcpy(sec, secsz, "WPA2");
    if (freq) *freq = 2437;
    if (pct) *pct = 70;
    return sec;
}

static void build_dialog(ui_t *ui)
{
    netrec_state_t *st = ui->st;
    char buf[1024];
    char name[NETREC_STR_LEN] = "";
    char part[16] = "";
    if (ui->dlg_name[0])
        netrec_strcpy(name, sizeof(name), ui->dlg_name);
    if (ui->dlg_part[0])
        netrec_strcpy(part, sizeof(part), ui->dlg_part);
    if (!part[0])
        netrec_strcpy(part, sizeof(part), st->image_target);

    lv_color_t accent = ui->th.accent;
    lv_color_t warn = ui->th.warn;
    lv_color_t danger = ui->th.danger;
    lv_color_t bar_color = accent;
    if (ui->dlg == DLG_FLASH_DANGER || ui->dlg == DLG_RESTORE_DANGER ||
        ui->dlg == DLG_IMAGE_DELETE || ui->dlg == DLG_BACKUP_DELETE ||
        ui->dlg == DLG_BACKUP_OVERWRITE || ui->dlg == DLG_REBOOT_CONFIRM)
        bar_color = danger;
    else if (ui->dlg == DLG_WIFI_SWITCH || ui->dlg == DLG_WIFI_DISCONNECT ||
             ui->dlg == DLG_RESTORE_CONFIRM || ui->dlg == DLG_FLASH_CONFIRM)
        bar_color = ui->dlg == DLG_FLASH_CONFIRM ? accent : warn;

    ui->overlay = mk_base(ui->root);
    lv_obj_set_size(ui->overlay, SCREEN_W, SCREEN_H);
    lv_obj_set_pos(ui->overlay, 0, 0);
    lv_obj_set_style_bg_color(ui->overlay, lv_color_hex(0x000000), 0);
    lv_obj_set_style_bg_opa(ui->overlay, ui->light ? 140 : 195, 0);
    flex(ui->overlay, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(ui->overlay, LV_FLEX_ALIGN_CENTER,
                          LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_CENTER);
    pad(ui->overlay, 40, 40, 40, 40);
    lv_obj_add_flag(ui->overlay, LV_OBJ_FLAG_CLICKABLE);

    lv_obj_t *panel = mk_base(ui->overlay);
    lv_obj_set_size(panel, 940, LV_SIZE_CONTENT);
    box(panel, ui->th.card, ui->th.border, 1);
    flex(panel, LV_FLEX_FLOW_COLUMN);
    dlg_topbar(ui, panel, bar_color);
    lv_obj_t *c = dlg_content(ui, panel);
    const char *url_ip = st->ip[0] ? st->ip : "192.168.2.240";

    switch (ui->dlg) {
    case DLG_HOME_INFO:
        dlg_kicker(ui, c, T(ui, "连接电脑 · 说明", "Connect from PC · Info"), ui->th.muted);
        dlg_title(ui, c, ICON_INFO, T(ui, "如何连接电脑", "How to connect"), accent);
        mk_note_box(ui, c,
            T(ui, "怎么用：在电脑终端执行 SSH 命令，密码是屏幕上的 6 位连接码；也可以在浏览器打开 Web 管理地址。",
               "How: run the SSH command in a terminal, using the 6-digit code as password; or open the Web address in a browser."),
            ui->th.surface, accent, ui->th.text, F_BODY);
        mk_note_box(ui, c,
            T(ui, "什么时候失效：设备重启后连接码会更新，旧连接码和网页会话会失效。",
               "When it expires: after a reboot the code changes and old sessions stop working."),
            ui->th.surface, accent, ui->th.text, F_BODY);
        mk_note_box(ui, c,
            T(ui, "怎么重新连接：回到本页查看新的 SSH 命令、连接码和 Web 地址。",
               "Reconnect: return to this screen to see the new SSH command, code and Web address."),
            ui->th.surface, accent, ui->th.text, F_BODY);
        dlg_one_action(ui, c, T(ui, "知道了", "Got it"));
        break;
    case DLG_WIFI_SWITCH: {
        char sec[16];
        int freq = 2437;
        wifi_sec_of(ui, ui->sel_ssid, sec, sizeof(sec), &freq, NULL);
        dlg_kicker(ui, c, T(ui, "Wi-Fi · 切换网络确认", "Wi-Fi · Switch network"),
                   ui->th.muted);
        F(ui, buf, sizeof(buf), "切换到 %s 并重启？", "Switch to %s and reboot?",
          ui->sel_ssid);
        dlg_title(ui, c, ICON_WIFI, buf, warn);
        mk_note_box(ui, c,
            T(ui, "将发生什么：切换网络后设备会保存新网络并自动重启，约 20 秒；期间 SSH 与网页会断开；重启后连接码会更新，请用新连接码重新连接；若新网络连接失败，设备会回到默认网络。",
               "What happens: the device saves the new network and reboots (~20 s); SSH and Web disconnect; the connection code changes after reboot; if the new network fails the device returns to the default network."),
            ui->th.warn_bg, warn, ui->th.warn_text, F_BODY);
        lv_obj_t *ib = mk_info_box(ui, c);
        F(ui, buf, sizeof(buf), "%s（%s · %s）", "%s (%s · %s)", ui->sel_ssid,
          sec, freq >= 5000 ? "5 GHz" : "2.4 GHz");
        mk_info_row(ui, ib, T(ui, "对象", "Object"), buf, F_BOLD, ui->th.text);
        mk_info_row(ui, ib, T(ui, "操作", "Action"),
                    T(ui, "保存新网络 → 自动重启", "Save network → auto reboot"),
                    F_BOLD, ui->th.text);
        mk_info_row(ui, ib, T(ui, "大小", "Size"), T(ui, "—（不适用）", "— (n/a)"),
                    F_BOLD, ui->th.muted);
        mk_info_row(ui, ib, "md5", T(ui, "—（不适用）", "— (n/a)"), F_BOLD,
                    ui->th.muted);
        dlg_actions(ui, c, T(ui, "取消", "Cancel"),
                    T(ui, "保存并重启（约 20 秒）", "Save & reboot (~20 s)"),
                    BS_WARN, 0);
        break;
    }
    case DLG_WIFI_DISCONNECT:
        dlg_kicker(ui, c, T(ui, "Wi-Fi · 断开网络", "Wi-Fi · Disconnect"), ui->th.muted);
        dlg_title(ui, c, ICON_WIFI_OFF, T(ui, "断开当前 Wi-Fi 并重启？",
                                          "Disconnect Wi-Fi and reboot?"), warn);
        mk_para(c, T(ui, "断开后会删除已保存的 Wi-Fi 设置并重启设备，回到默认网络设置。",
                     "This deletes the saved Wi-Fi profile and reboots to the default network settings."),
                F_BODY, ui->th.muted);
        {
            lv_obj_t *ib = mk_info_box(ui, c);
            F(ui, buf, sizeof(buf), "%s（%s · %s）", "%s (%s · %s)",
              st->ssid[0] ? st->ssid : "—",
              T(ui, "当前已连接", "connected"), st->ip[0] ? st->ip : "—");
            mk_info_row(ui, ib, T(ui, "对象", "Object"), buf, F_BOLD, ui->th.text);
            mk_info_row(ui, ib, T(ui, "操作", "Action"),
                        T(ui, "删除已保存的 Wi-Fi 设置 → 自动重启",
                           "Delete saved Wi-Fi → auto reboot"), F_BOLD, ui->th.text);
            mk_info_row(ui, ib, T(ui, "大小", "Size"), T(ui, "—（不适用）", "— (n/a)"),
                        F_BOLD, ui->th.muted);
            mk_info_row(ui, ib, "md5", T(ui, "—（不适用）", "— (n/a)"), F_BOLD,
                        ui->th.muted);
        }
        mk_note_box(ui, c,
            T(ui, "SSH 与网页会立即断开，设备约 20 秒后重启完成并尝试连接默认网络；重启后连接码会更新，请在设备屏幕查看新的连接信息。",
               "SSH and Web disconnect immediately; the device reboots (~20 s) and tries the default network; the code changes after reboot."),
            ui->th.warn_bg, warn, ui->th.warn_text, F_BODY);
        dlg_actions(ui, c, T(ui, "取消", "Cancel"),
                    T(ui, "断开并重启（约 20 秒）", "Disconnect & reboot (~20 s)"),
                    BS_WARN, 0);
        break;
    case DLG_TRANSFER:
        dlg_kicker(ui, c, T(ui, "PC 传输 · TRANSFER", "PC transfer · TRANSFER"), ui->th.muted);
        dlg_title(ui, c, ICON_FILE_UPLOAD, T(ui, "从电脑传输镜像 / 备份",
                                       "Transfer images / backups from PC"), accent);
        F(ui, buf, sizeof(buf),
          "在电脑浏览器打开 http://%s:%d 上传文件；也可以在电脑终端执行下面的命令：",
          "Open http://%s:%d in a browser to upload; or run this command in a PC terminal:",
          url_ip, st->web_port ? st->web_port : 8080);
        mk_note_box(ui, c, buf, ui->th.surface, accent, ui->th.text, F_BODY);
        F(ui, buf, sizeof(buf),
          "scp netrec-nura.img \\\n  root@%s:/cache/images/", "scp netrec-nura.img \\\n  root@%s:/cache/images/",
          url_ip);
        lv_obj_t *cmd = mk_base(c);
        lv_obj_set_size(cmd, LV_PCT(100), LV_SIZE_CONTENT);
        box(cmd, ui->th.surface, ui->th.border, 1);
        lv_obj_t *cl = mk_para(cmd, buf, F_SMALL, ui->th.text);
        pad(cl, 12, 10, 12, 10);
        mk_lbl(c, T(ui, "传输位置", "Locations"), F_BOLD, ui->th.text);
        mk_para(c, T(ui, "/cache/images（长期保存）  ·  /cache/backups（长期保存）  ·  /images（临时存放，重启后清空）",
                     "/cache/images (kept)  ·  /cache/backups (kept)  ·  /images (temporary, cleared on reboot)"),
                F_SMALL, ui->th.accent);
        mk_note_box(ui, c,
            T(ui, "长期保存的目录重启后仍保留；/images 只作临时存放，重启后清空；其他分区请使用 SSH 手动操作；刷写前请先核对文件 md5。",
               "Kept folders survive reboot; /images is temporary and cleared on reboot; use SSH for other partitions; verify md5 before flashing."),
            ui->th.surface, accent, ui->th.text, F_SMALL);
        dlg_one_action(ui, c, T(ui, "关闭", "Close"));
        break;
    case DLG_FLASH_CONFIRM: {
        netrec_image_t *im = NULL;
        if (st->image_selected >= 0 && st->image_selected < st->image_count)
            im = &st->images[st->image_selected];
        const char *iname = im ? im->name : name;
        const char *imd5 = (im && im->md5_known) ? im->md5 : "--";
        uint64_t isz = im ? im->size : 0;
        char sz[32], psz[32];
        netrec_fmt_size(isz, sz, sizeof(sz));
        netrec_fmt_size(ui_part_size(ui, part), psz, sizeof(psz));
        dlg_kicker(ui, c, T(ui, "刷写 · 二次确认（正式写入）", "Flash · Second confirmation"),
                   ui->th.muted);
        F(ui, buf, sizeof(buf), "确认写入 %s 分区？", "Write %s partition?", part);
        dlg_title(ui, c, ICON_SECURITY, buf, accent);
        mk_para(c, T(ui, "请核对以下信息。确认后会立即开始写入并覆盖原有内容，不是试运行。",
                     "Check the details. Confirming starts writing and overwrites the old content — not a dry run."),
                F_BODY, ui->th.muted);
        lv_obj_t *ib = mk_info_box(ui, c);
        F(ui, buf, sizeof(buf), "%s  保存在设备", "%s  on device", iname);
        mk_info_row(ui, ib, T(ui, "镜像", "Image"), buf, F_BOLD, ui->th.text);
        F(ui, buf, sizeof(buf), "%s  容量 %s", "%s  capacity %s", part, psz);
        mk_info_row(ui, ib, T(ui, "目标分区", "Target"), buf, F_BOLD, ui->th.text);
        F(ui, buf, sizeof(buf), "%s  %s", "%s  %s", sz,
          isz <= ui_part_size(ui, part) ? T(ui, "≤ 分区容量", "≤ capacity")
                                    : T(ui, "超过分区容量", "over capacity"));
        mk_info_row(ui, ib, T(ui, "大小", "Size"), buf, F_BOLD, ui->th.text);
        mk_info_row(ui, ib, T(ui, "镜像 md5", "Image md5"), imd5, F_SMALL, ui->th.text);
        mk_info_row(ui, ib, T(ui, "写入模式", "Write mode"),
                    ui->dryrun ? T(ui, "试运行（不写入）", "Dry run (no write)")
                               : T(ui, "正式刷写（非试运行）", "Real flash (not dry run)"),
                    F_BOLD, ui->dryrun ? ui->th.text : ui->th.warn_text);
        F(ui, buf, sizeof(buf),
          "将发生什么：写入会覆盖 %s 分区原有内容；写入完成后会自动核对写入结果。写入过程中请勿断电、重启或切换网络；期间同一时间只能进行这一项操作，设备和网页端的其他操作会暂时不可用。",
          "What happens: %s will be overwritten; the write is verified afterwards. Do not power off, reboot or switch network; only this operation runs until done.",
          part);
        mk_note_box(ui, c, buf, ui->th.warn_bg, warn, ui->th.warn_text, F_BODY);
        F(ui, buf, sizeof(buf), "确认刷写 %s", "Confirm flash %s", part);
        dlg_actions(ui, c, T(ui, "取消", "Cancel"), buf, BS_ACCENT, 0);
        break;
    }
    case DLG_FLASH_DANGER: {
        netrec_image_t *im = NULL;
        if (st->image_selected >= 0 && st->image_selected < st->image_count)
            im = &st->images[st->image_selected];
        const char *iname = im ? im->name : name;
        const char *imd5 = (im && im->md5_known) ? im->md5 : "--";
        char sz[32], psz[32];
        netrec_fmt_size(im ? im->size : 0, sz, sizeof(sz));
        netrec_fmt_size(ui_part_size(ui, "system"), psz, sizeof(psz));
        dlg_kicker(ui, c, T(ui, "危险操作 · 请再次确认", "Danger · Confirm again"),
                   ui->th.danger_text);
        dlg_title(ui, c, ICON_WARNING, T(ui, "危险：写入 system 分区",
                                         "Danger: write system partition"), danger);
        mk_para(c, T(ui, "system 分区风险很高，需要再次确认；上一步确认不会代替这一步。",
                     "system is high risk and needs another confirmation; the previous step does not replace it."),
                F_BODY, ui->th.muted);
        lv_obj_t *ib = mk_info_box(ui, c);
        F(ui, buf, sizeof(buf), "%s  保存在设备", "%s  on device", iname);
        mk_info_row(ui, ib, T(ui, "镜像", "Image"), buf, F_BOLD, ui->th.text);
        F(ui, buf, sizeof(buf), "system  容量 %s", "system  capacity %s", psz);
        mk_info_row(ui, ib, T(ui, "目标分区", "Target"), buf, F_BOLD, ui->th.text);
        F(ui, buf, sizeof(buf), "%s  ≤ 分区容量", "%s  ≤ capacity", sz);
        mk_info_row(ui, ib, T(ui, "大小", "Size"), buf, F_BOLD, ui->th.text);
        mk_info_row(ui, ib, T(ui, "镜像 md5", "Image md5"), imd5, F_SMALL, ui->th.text);
        mk_note_box(ui, c,
            T(ui, "严重后果：写入失败或镜像有问题可能导致设备无法开机，可能需要重新刷写系统。请确认镜像来源可靠、文件 md5 已核对，并保持供电稳定。",
               "Serious consequence: a failed write or bad image may prevent booting and require reflashing the system. Verify the source and md5 and keep power stable."),
            ui->th.danger_bg, danger, ui->th.danger_text, F_BODY);
        mk_check_row(ui, c, ui->dlg_ack,
            T(ui, "我已知晓刷写 system 的风险，确认镜像与目标分区无误，并愿意承担无法开机的后果",
               "I understand the risk of flashing system, confirm image and target, and accept a possible unbootable device"),
            CK_DLG_ACK, 0, danger);
        lv_obj_t *hn = mk_base(c);
        lv_obj_set_size(hn, LV_PCT(100), 40);
        flex(hn, LV_FLEX_FLOW_ROW);
        lv_obj_set_flex_align(hn, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                              LV_FLEX_ALIGN_CENTER);
        lv_obj_set_style_pad_column(hn, 8, 0);
        mk_lbl(hn, ICON_SCHEDULE, F_ICON_S, ui->th.muted);
        mk_lbl(hn, T(ui, "勾选风险项后，需长按下方按钮 2 秒完成最终确认（防止误触）",
                     "After checking the box, hold the button for 2 seconds to confirm"),
               F_SMALL, ui->th.muted);
        lv_obj_t *act = mk_base(c);
        lv_obj_set_size(act, LV_PCT(100), 104);
        flex(act, LV_FLEX_FLOW_ROW);
        lv_obj_set_style_pad_column(act, 14, 0);
        lv_obj_t *can = mk_btn(ui, act, T(ui, "取消", "Cancel"), BS_NORMAL, 104);
        lv_obj_set_flex_grow(can, 1);
        add_click(can, ui, CK_DLG_CANCEL, 0, NULL);
        lv_obj_t *hc = mk_base(act);
        lv_obj_set_flex_grow(hc, 2);
        lv_obj_set_height(hc, 104);
        dlg_hold_button(ui, hc, T(ui, "长按 2 秒确认写入 system",
                                  "Hold 2 s to confirm system write"),
                        ui->dlg_ack, danger);
        break;
    }
    case DLG_FLASH_MODE_INFO:
        dlg_kicker(ui, c, T(ui, "写入模式 · 说明", "Write mode · Info"), ui->th.muted);
        dlg_title(ui, c, ICON_INFO, T(ui, "试运行与正式刷写", "Dry run and real flash"),
                  accent);
        mk_note_box(ui, c,
            T(ui, "试运行只检查镜像，不会写入设备；正式刷写会把镜像写入所选分区并覆盖原有内容，完成后会自动核对写入结果；system 分区写入失败可能导致无法开机，需要额外确认。",
               "Dry run only checks the image and writes nothing; real flash overwrites the selected partition and verifies the result; system failures can prevent booting and need extra confirmation."),
            ui->th.surface, accent, ui->th.text, F_BODY);
        mk_note_box(ui, c,
            T(ui, "写入期间同一时间只能进行这一项操作，设备和网页端的其他操作会暂时不可用；请保持供电，不要重启或切换网络。",
               "Only one operation runs at a time; other device/web actions pause during writing. Keep power on and do not reboot or switch network."),
            ui->th.surface, accent, ui->th.text, F_BODY);
        dlg_one_action(ui, c, T(ui, "关闭", "Close"));
        break;
    case DLG_UPLOAD_INFO:
        dlg_kicker(ui, c, T(ui, "上传镜像 · 说明", "Upload image · Info"), ui->th.muted);
        dlg_title(ui, c, ICON_FILE_UPLOAD, T(ui, "上传镜像到设备", "Upload an image to the device"),
                  accent);
        F(ui, buf, sizeof(buf),
          "在电脑浏览器打开 http://%s:%d 上传镜像；也可以复制下面的命令在电脑终端上传：",
          "Open http://%s:%d in a browser to upload; or copy this command to a PC terminal:",
          url_ip, st->web_port ? st->web_port : 8080);
        mk_note_box(ui, c, buf, ui->th.surface, accent, ui->th.text, F_BODY);
        F(ui, buf, sizeof(buf),
          "scp netrec-nura.img \\\n  root@%s:/cache/images/", "scp netrec-nura.img \\\n  root@%s:/cache/images/",
          url_ip);
        lv_obj_t *cmd2 = mk_base(c);
        lv_obj_set_size(cmd2, LV_PCT(100), LV_SIZE_CONTENT);
        box(cmd2, ui->th.surface, ui->th.border, 1);
        lv_obj_t *cl2 = mk_para(cmd2, buf, F_SMALL, ui->th.text);
        pad(cl2, 12, 10, 12, 10);
        mk_lbl(c, T(ui, "传输位置（长期保存的目录重启后仍保留；/images 只作临时存放，重启后清空）",
                    "Locations (kept folders survive reboot; /images is temporary and cleared)"),
               F_SMALL, ui->th.muted);
        mk_para(c, T(ui, "/cache/images（长期保存）  ·  /cache/backups（长期保存）  ·  /images（临时存放）",
                     "/cache/images (kept)  ·  /cache/backups (kept)  ·  /images (temporary)"),
                F_SMALL, ui->th.accent);
        mk_note_box(ui, c,
            T(ui, "其他分区请使用 SSH 手动操作；刷写前请先核对镜像文件的 md5。",
               "Use SSH for other partitions; verify the image md5 before flashing."),
            ui->th.surface, accent, ui->th.text, F_SMALL);
        dlg_one_action(ui, c, T(ui, "关闭", "Close"));
        break;
    case DLG_IMAGE_DELETE: {
        int idx = st->image_selected;
        for (int i = 0; i < st->image_count; i++)
            if (strcmp(st->images[i].name, name) == 0) idx = i;
        netrec_image_t *im = (idx >= 0 && idx < st->image_count) ? &st->images[idx] : NULL;
        char sz[32];
        netrec_fmt_size(im ? im->size : 0, sz, sizeof(sz));
        dlg_kicker(ui, c, T(ui, "删除镜像 · 不可恢复", "Delete image · Irreversible"),
                   ui->th.danger_text);
        F(ui, buf, sizeof(buf), "删除镜像 %s？", "Delete image %s?", name);
        dlg_title(ui, c, ICON_DELETE, buf, danger);
        mk_para(c, T(ui, "删除后需要重新上传该镜像文件。",
                     "You will need to upload the image again after deleting."),
                F_BODY, ui->th.muted);
        lv_obj_t *ib = mk_info_box(ui, c);
        mk_info_row(ui, ib, T(ui, "对象", "Object"), name, F_BOLD, ui->th.text);
        mk_info_row(ui, ib, T(ui, "路径", "Path"), im ? im->path : "--", F_SMALL,
                    ui->th.text);
        mk_info_row(ui, ib, T(ui, "大小", "Size"), sz, F_BOLD, ui->th.text);
        mk_info_row(ui, ib, "md5", (im && im->md5[0]) ? im->md5 : "--", F_SMALL,
                    ui->th.text);
        mk_note_box(ui, c,
            T(ui, "将发生什么：从设备存储中永久删除该镜像文件，释放空间；正在使用该镜像的刷写不会继续。",
               "What happens: permanently deletes the image from device storage and frees space."),
            ui->th.danger_bg, danger, ui->th.danger_text, F_BODY);
        dlg_actions(ui, c, T(ui, "取消", "Cancel"), T(ui, "删除镜像", "Delete image"),
                    BS_DANGER, 0);
        break;
    }
    case DLG_BACKUP_STREAM_INFO:
        dlg_kicker(ui, c, T(ui, "备份到电脑 · 说明", "Backup to PC · Info"), ui->th.muted);
        dlg_title(ui, c, ICON_INFO, T(ui, "直接保存到电脑（不占用设备空间）",
                                      "Save directly to PC (no device space)"), accent);
        {
            char psz[32];
            netrec_fmt_size(ui_part_size(ui, "system"), psz, sizeof(psz));
            F(ui, buf, sizeof(buf),
              "备份会直接保存到电脑，不占用设备存储空间，适合较大的分区（如 system %s）。",
              "The backup is saved directly to the PC without using device storage, ideal for large partitions (system %s).",
              psz);
        }
        mk_note_box(ui, c, buf,
            ui->th.surface, accent, ui->th.text, F_BODY);
        mk_note_box(ui, c,
            T(ui, "备份期间请保持设备供电、不要关闭浏览器，完成后浏览器会下载一个 .img 文件；过程中请不要同时进行其他操作。",
               "Keep the device powered and the browser open; the browser downloads an .img file when done. Do not run other operations."),
            ui->th.surface, accent, ui->th.text, F_BODY);
        mk_para(c, T(ui, "不占用设备空间  ·  完成后下载 .img 文件  ·  适合 system 等大分区",
                     "No device space  ·  Downloads .img when done  ·  Good for system"),
                F_SMALL, ui->th.accent);
        mk_note_box(ui, c,
            T(ui, "完成后会显示文件 md5，方便你在电脑上核对文件是否完整。",
               "The file md5 is shown at the end so you can verify the download on the PC."),
            ui->th.surface, accent, ui->th.text, F_SMALL);
        dlg_one_action(ui, c, T(ui, "关闭", "Close"));
        break;
    case DLG_BACKUP_PREPARE:
        dlg_kicker(ui, c, T(ui, "原厂备份 · 如何准备", "Stock backup · How to prepare"),
                   ui->th.muted);
        dlg_title(ui, c, ICON_INFO, T(ui, "准备 recovery-orig.img", "Prepare recovery-orig.img"),
                  accent);
        mk_note_box(ui, c,
            T(ui, "在电脑网页端「备份与恢复」上传 recovery-orig.img，或在电脑终端执行：",
               "Upload recovery-orig.img in the PC web console, or run in a PC terminal:"),
            ui->th.surface, accent, ui->th.text, F_BODY);
        F(ui, buf, sizeof(buf),
          "scp recovery-orig.img \\\n  root@%s:/cache/images/", "scp recovery-orig.img \\\n  root@%s:/cache/images/",
          url_ip);
        lv_obj_t *cmdp = mk_base(c);
        lv_obj_set_size(cmdp, LV_PCT(100), LV_SIZE_CONTENT);
        box(cmdp, ui->th.surface, ui->th.border, 1);
        lv_obj_t *clp = mk_para(cmdp, buf, F_SMALL, ui->th.text);
        pad(clp, 12, 10, 12, 10);
        mk_note_box(ui, c,
            T(ui, "上传后在「镜像与刷写」中选择 recovery 并写入；也可以在当前页面点「开始备份」保存当前 recovery。",
               "After uploading, choose recovery in Images & Flash to write it; or tap Start backup here to save the current recovery."),
            ui->th.surface, accent, ui->th.text, F_BODY);
        dlg_one_action(ui, c, T(ui, "关闭", "Close"));
        break;
    case DLG_BACKUP_OVERWRITE: {
        int idx = find_backup_idx(ui, name);
        netrec_backup_t *bk = idx >= 0 ? &st->backups[idx] : NULL;
        char sz[32], psz[32];
        netrec_fmt_size(bk ? bk->size : ui_part_size(ui, part), sz, sizeof(sz));
        netrec_fmt_size(ui_part_size(ui, part), psz, sizeof(psz));
        dlg_kicker(ui, c, T(ui, "覆盖备份 · 原数据将被替换", "Overwrite backup · Data replaced"),
                   ui->th.danger_text);
        F(ui, buf, sizeof(buf), "覆盖已有备份 %s？", "Overwrite backup %s?", name);
        dlg_title(ui, c, ICON_WARNING, buf, danger);
        mk_para(c, T(ui, "同名备份已存在。继续将以新备份替换原文件，原内容不可恢复。",
                     "A backup with this name exists. Continuing replaces it; the old content is lost."),
                F_BODY, ui->th.muted);
        lv_obj_t *ib = mk_info_box(ui, c);
        F(ui, buf, sizeof(buf), "%s  保存在设备", "%s  on device", name);
        mk_info_row(ui, ib, T(ui, "对象", "Object"), buf, F_BOLD, ui->th.text);
        F(ui, buf, sizeof(buf), "%s  md5 %s", "%s  md5 %s", sz,
          (bk && bk->md5[0]) ? bk->md5 : "--");
        mk_info_row(ui, ib, T(ui, "已有备份", "Existing"), buf, F_SMALL, ui->th.text);
        F(ui, buf, sizeof(buf), "%s 当前内容  %s", "%s current content  %s", part, psz);
        mk_info_row(ui, ib, T(ui, "新备份来源", "New source"), buf, F_BOLD, ui->th.text);
        char fsz[32];
        netrec_fmt_size(st->cache_free, fsz, sizeof(fsz));
        F(ui, buf, sizeof(buf), "需要 %s · 设备可用 %s", "Need %s · free %s", psz, fsz);
        mk_info_row(ui, ib, T(ui, "空间检查", "Space"), buf, F_BOLD, ui->th.text);
        mk_note_box(ui, c,
            T(ui, "将发生什么：新备份会替换原有备份文件，原内容不可恢复；如果覆盖的是唯一一份原厂备份，将无法再恢复回该原厂 recovery。",
               "What happens: the new backup replaces the old file; old content is lost. Overwriting the only stock backup removes stock recovery restore."),
            ui->th.danger_bg, danger, ui->th.danger_text, F_BODY);
        dlg_actions(ui, c, T(ui, "取消", "Cancel"), T(ui, "确认覆盖备份", "Overwrite backup"),
                    BS_DANGER, 0);
        break;
    }
    case DLG_BACKUP_DELETE: {
        int idx = find_backup_idx(ui, name);
        netrec_backup_t *bk = idx >= 0 ? &st->backups[idx] : NULL;
        char sz[32];
        netrec_fmt_size(bk ? bk->size : 0, sz, sizeof(sz));
        dlg_kicker(ui, c, T(ui, "删除备份 · 不可恢复", "Delete backup · Irreversible"),
                   ui->th.danger_text);
        F(ui, buf, sizeof(buf), "删除备份 %s？", "Delete backup %s?", name);
        dlg_title(ui, c, ICON_DELETE, buf, danger);
        mk_para(c, T(ui, "删除后无法从设备恢复该备份，请确认已下载到电脑。",
                     "Once deleted it cannot be restored from the device; make sure it is downloaded to a PC."),
                F_BODY, ui->th.muted);
        lv_obj_t *ib = mk_info_box(ui, c);
        F(ui, buf, sizeof(buf), "%s  保存在设备", "%s  on device", name);
        mk_info_row(ui, ib, T(ui, "对象", "Object"), buf, F_BOLD, ui->th.text);
        F(ui, buf, sizeof(buf), "%s  %s", "%s  %s", bk ? bk->partition : part,
          (bk && bk->stock) ? T(ui, "原厂备份", "stock backup")
                            : T(ui, "设备备份", "device backup"));
        mk_info_row(ui, ib, T(ui, "目标分区", "Target"), buf, F_BOLD, ui->th.text);
        mk_info_row(ui, ib, T(ui, "大小", "Size"), sz, F_BOLD, ui->th.text);
        mk_info_row(ui, ib, "md5", (bk && bk->md5[0]) ? bk->md5 : "--", F_SMALL,
                    ui->th.text);
        F(ui, buf, sizeof(buf),
          "将发生什么：从设备备份中永久删除该文件并腾出 %s 空间；之后「恢复原厂 recovery」入口会提示没有原厂备份。",
          "What happens: permanently deletes the file and frees %s; stock recovery restore will report no stock backup.", sz);
        mk_note_box(ui, c, buf, ui->th.danger_bg, danger, ui->th.danger_text, F_BODY);
        dlg_actions(ui, c, T(ui, "取消", "Cancel"), T(ui, "删除备份", "Delete backup"),
                    BS_DANGER, 0);
        break;
    }
    case DLG_RESTORE_CONFIRM: {
        char sz[32], psz[32];
        netrec_fmt_size(st->restore_total, sz, sizeof(sz));
        netrec_fmt_size(ui_part_size(ui, part), psz, sizeof(psz));
        dlg_kicker(ui, c, T(ui, "恢复 / 回滚 · 二次确认", "Restore / rollback · Confirm"),
                   ui->th.muted);
        F(ui, buf, sizeof(buf), "确认恢复 %s 分区？", "Restore %s partition?", part);
        dlg_title(ui, c, ICON_RESTORE, buf, accent);
        mk_para(c, T(ui, "将用备份文件覆盖目标分区，完成后会自动核对写入结果。",
                     "The backup overwrites the target partition and is verified afterwards."),
                F_BODY, ui->th.muted);
        lv_obj_t *ib = mk_info_box(ui, c);
        F(ui, buf, sizeof(buf), "%s  %s", "%s  %s", st->restore_name,
          st->restore_stock ? T(ui, "原厂备份", "stock backup")
                            : T(ui, "保存在设备", "on device"));
        mk_info_row(ui, ib, T(ui, "备份文件", "Backup file"), buf, F_BOLD, ui->th.text);
        F(ui, buf, sizeof(buf), "%s  容量 %s", "%s  capacity %s", part, psz);
        mk_info_row(ui, ib, T(ui, "目标分区", "Target"), buf, F_BOLD, ui->th.text);
        mk_info_row(ui, ib, T(ui, "大小", "Size"), sz, F_BOLD, ui->th.text);
        mk_info_row(ui, ib, T(ui, "备份 md5", "Backup md5"),
                    st->restore_md5[0] ? st->restore_md5 : "--", F_SMALL, ui->th.text);
        F(ui, buf, sizeof(buf),
          "将发生什么：%s 分区将被该备份替换；写入期间请勿断电，同一时间只能进行这一项操作，其他操作会暂时不可用。如果核对结果不一致，会明确提示失败原因，不会显示成功。",
          "What happens: %s will be replaced by this backup. Do not power off; other operations pause. A mismatch is reported as failure, never success.",
          part);
        mk_note_box(ui, c, buf, ui->th.warn_bg, warn, ui->th.warn_text, F_BODY);
        dlg_actions(ui, c, T(ui, "取消", "Cancel"), T(ui, "确认恢复", "Confirm restore"),
                    BS_ACCENT, 0);
        break;
    }
    case DLG_RESTORE_DANGER: {
        char sz[32], psz[32];
        netrec_fmt_size(st->restore_total, sz, sizeof(sz));
        netrec_fmt_size(ui_part_size(ui, "system"), psz, sizeof(psz));
        dlg_kicker(ui, c, T(ui, "危险操作 · 请再次确认", "Danger · Confirm again"),
                   ui->th.danger_text);
        dlg_title(ui, c, ICON_WARNING, T(ui, "危险：恢复 system 分区",
                                         "Danger: restore system partition"), danger);
        mk_para(c, T(ui, "system 分区风险很高，需要再次确认；上一步确认不会代替这一步。",
                     "system is high risk and needs another confirmation; the previous step does not replace it."),
                F_BODY, ui->th.muted);
        lv_obj_t *ib = mk_info_box(ui, c);
        mk_info_row(ui, ib, T(ui, "备份文件", "Backup file"), st->restore_name,
                    F_BOLD, ui->th.text);
        F(ui, buf, sizeof(buf), "system  容量 %s", "system  capacity %s", psz);
        mk_info_row(ui, ib, T(ui, "目标分区", "Target"), buf, F_BOLD, ui->th.text);
        mk_info_row(ui, ib, T(ui, "大小", "Size"), sz, F_BOLD, ui->th.text);
        mk_info_row(ui, ib, T(ui, "备份 md5", "Backup md5"),
                    st->restore_md5[0] ? st->restore_md5 : "--", F_SMALL, ui->th.text);
        mk_note_box(ui, c,
            T(ui, "严重后果：写入失败或备份有问题可能导致设备无法开机，可能需要重新刷写系统。请确认备份来源可靠、文件 md5 已核对，并保持供电稳定。",
               "Serious consequence: a failed write or bad backup may prevent booting. Verify the source and md5 and keep power stable."),
            ui->th.danger_bg, danger, ui->th.danger_text, F_BODY);
        mk_check_row(ui, c, ui->dlg_ack,
            T(ui, "我已知晓恢复 system 分区的风险，确认备份与目标分区无误，并愿意承担无法开机的后果",
               "I understand the risk of restoring system, confirm backup and target, and accept a possible unbootable device"),
            CK_DLG_ACK, 0, danger);
        lv_obj_t *hn = mk_base(c);
        lv_obj_set_size(hn, LV_PCT(100), 40);
        flex(hn, LV_FLEX_FLOW_ROW);
        lv_obj_set_flex_align(hn, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_CENTER,
                              LV_FLEX_ALIGN_CENTER);
        lv_obj_set_style_pad_column(hn, 8, 0);
        mk_lbl(hn, ICON_SCHEDULE, F_ICON_S, ui->th.muted);
        mk_lbl(hn, T(ui, "勾选风险项后，需长按下方按钮 2 秒完成最终确认（防止误触）",
                     "After checking the box, hold the button for 2 seconds to confirm"),
               F_SMALL, ui->th.muted);
        lv_obj_t *act = mk_base(c);
        lv_obj_set_size(act, LV_PCT(100), 104);
        flex(act, LV_FLEX_FLOW_ROW);
        lv_obj_set_style_pad_column(act, 14, 0);
        lv_obj_t *can = mk_btn(ui, act, T(ui, "取消", "Cancel"), BS_NORMAL, 104);
        lv_obj_set_flex_grow(can, 1);
        add_click(can, ui, CK_DLG_CANCEL, 0, NULL);
        lv_obj_t *hc = mk_base(act);
        lv_obj_set_flex_grow(hc, 2);
        lv_obj_set_height(hc, 104);
        dlg_hold_button(ui, hc, T(ui, "长按 2 秒确认恢复 system",
                                  "Hold 2 s to confirm system restore"),
                        ui->dlg_ack, danger);
        break;
    }
    case DLG_REBOOT_CONFIRM:
        dlg_kicker(ui, c, T(ui, "重启 · 返回 Android", "Reboot · Back to Android"),
                   ui->th.danger_text);
        dlg_title(ui, c, ICON_POWER, T(ui, "重启回 Android？", "Reboot to Android?"),
                  danger);
        mk_para(c, T(ui, "将退出 Nura Recovery 并启动 Android 系统。",
                     "This exits Nura Recovery and starts Android."),
                F_BODY, ui->th.muted);
        {
            lv_obj_t *ib = mk_info_box(ui, c);
            mk_info_row(ui, ib, T(ui, "对象", "Object"),
                        T(ui, "Android 系统  重启设备", "Android system  reboot"),
                        F_BOLD, ui->th.text);
            mk_info_row(ui, ib, T(ui, "当前状态", "State"),
                        ui_lock_busy(ui) ? T(ui, "有操作正在进行", "operation in progress")
                                         : T(ui, "无进行中的刷写 / 备份 / 恢复",
                                             "no flash / backup / restore running"),
                        F_BOLD, ui_lock_busy(ui) ? ui->th.warn_text : ui->th.text);
            mk_info_row(ui, ib, T(ui, "大小", "Size"), T(ui, "—（不适用）", "— (n/a)"),
                        F_BOLD, ui->th.muted);
            mk_info_row(ui, ib, "md5", T(ui, "—（不适用）", "— (n/a)"), F_BOLD,
                        ui->th.muted);
        }
        mk_note_box(ui, c,
            T(ui, "将发生什么：SSH 与网页管理页面会立即断开，当前连接码失效，下次进入 Nura Recovery 时会生成新连接码。已保存的 Wi-Fi 设置和镜像、备份文件会保留。",
               "What happens: SSH and the web page disconnect immediately; the current code expires and a new one is generated next time. Saved Wi-Fi, images and backups are kept."),
            ui->th.danger_bg, danger, ui->th.danger_text, F_BODY);
        dlg_actions(ui, c, T(ui, "取消", "Cancel"),
                    T(ui, "确认重启 Android", "Reboot Android"), BS_DANGER, 0);
        break;
    case DLG_DIAG_HELP:
        dlg_kicker(ui, c, T(ui, "日志 · SSH 查看", "Logs · SSH access"), ui->th.muted);
        dlg_title(ui, c, ICON_TERMINAL, T(ui, "通过 SSH 查看完整日志",
                                          "View full logs over SSH"), accent);
        mk_note_box(ui, c,
            T(ui, "在电脑终端执行 SSH 命令并输入连接码后，可以查看完整日志文件：",
               "Run SSH in a PC terminal and enter the connection code to view the full logs:"),
            ui->th.surface, accent, ui->th.text, F_BODY);
        F(ui, buf, sizeof(buf),
          "ssh root@%s\ntail -n 200 /tmp/netrec.log\ncat /cache/nura-gui.log",
          "ssh root@%s\ntail -n 200 /tmp/netrec.log\ncat /cache/nura-gui.log",
          url_ip);
        {
            lv_obj_t *cmd3 = mk_base(c);
            lv_obj_set_size(cmd3, LV_PCT(100), LV_SIZE_CONTENT);
            box(cmd3, ui->th.surface, ui->th.border, 1);
            lv_obj_t *cl3 = mk_para(cmd3, buf, F_SMALL, ui->th.text);
            pad(cl3, 12, 10, 12, 10);
        }
        dlg_one_action(ui, c, T(ui, "关闭", "Close"));
        break;
    case DLG_LOGS_DOWNLOAD:
        dlg_kicker(ui, c, T(ui, "日志 · 下载", "Logs · Download"), ui->th.muted);
        dlg_title(ui, c, ICON_DOWNLOAD, T(ui, "下载日志到电脑", "Download logs to PC"),
                  accent);
        mk_note_box(ui, c,
            T(ui, "在电脑终端执行下面的命令，把日志复制到电脑当前目录：",
               "Run these commands in a PC terminal to copy logs to the current folder:"),
            ui->th.surface, accent, ui->th.text, F_BODY);
        F(ui, buf, sizeof(buf),
          "scp root@%s:/tmp/netrec.log .\nscp root@%s:/cache/nura-gui.log .",
          "scp root@%s:/tmp/netrec.log .\nscp root@%s:/cache/nura-gui.log .",
          url_ip, url_ip);
        {
            lv_obj_t *cmd4 = mk_base(c);
            lv_obj_set_size(cmd4, LV_PCT(100), LV_SIZE_CONTENT);
            box(cmd4, ui->th.surface, ui->th.border, 1);
            lv_obj_t *cl4 = mk_para(cmd4, buf, F_SMALL, ui->th.text);
            pad(cl4, 12, 10, 12, 10);
        }
        dlg_one_action(ui, c, T(ui, "关闭", "Close"));
        break;
    case DLG_DIAG_COPY:
        dlg_kicker(ui, c, T(ui, "日志 · 诊断信息", "Logs · Diagnostics"), ui->th.muted);
        dlg_title(ui, c, ICON_DESCRIPTION, T(ui, "复制诊断信息", "Copy diagnostics"),
                  accent);
        mk_note_box(ui, c,
            T(ui, "已整理当前网络、服务与日志摘要。设备端未提供剪贴板，可通过 SSH 或下载日志获取完整内容。",
               "Network, services and log summary are ready. The device has no clipboard; use SSH or Download logs for the full text."),
            ui->th.surface, accent, ui->th.text, F_BODY);
        dlg_one_action(ui, c, T(ui, "关闭", "Close"));
        break;
    default:
        break;
    }
}

/* ------------------------------------------------------------------ */
/* click dispatch                                                      */
/* ------------------------------------------------------------------ */

static void stop_hold(ui_t *ui);
static void open_dlg(ui_t *ui, int dlg, const char *name, const char *part,
                     int stock);

static void start_flash(ui_t *ui, int dryrun, int danger)
{
    char arg[64];
    snprintf(arg, sizeof(arg), "dryrun=%d%s", dryrun ? 1 : 0,
             danger ? "\tdanger_ack=1" : "");
    ui->st->flash_view = NETREC_FLASH_VIEW_PROGRESS;
    ui->st->flash_error[0] = '\0';
    ui->st->flash_error_token[0] = '\0';
    ui->st->action_error[0] = '\0';
    backend_action(ui->be, ui->st, NETREC_ACT_FLASH_START, arg);
    ui->force_rebuild = 1;
}

static void start_restore(ui_t *ui, const char *name, const char *part, int danger)
{
    char arg[256];
    snprintf(arg, sizeof(arg), "%s\t%s\t%d", name, part, danger ? 1 : 0);
    ui->st->backup_view = NETREC_BACKUP_VIEW_PROGRESS;
    ui->st->backup_view_restore = 1;
    ui->st->action_error[0] = '\0';
    backend_action(ui->be, ui->st, NETREC_ACT_RESTORE_START, arg);
    ui->force_rebuild = 1;
}

static void start_backup(ui_t *ui, const char *part, int stream,
                         const char *name, int overwrite)
{
    char arg[256];
    snprintf(arg, sizeof(arg), "%s\t%s\t%s\t%d", part,
             stream ? "stream" : "cache", name ? name : "",
             overwrite ? 1 : 0);
    ui->st->backup_view = NETREC_BACKUP_VIEW_PROGRESS;
    ui->st->backup_view_restore = 0;
    ui->st->action_error[0] = '\0';
    backend_action(ui->be, ui->st, NETREC_ACT_BACKUP_START, arg);
    ui->force_rebuild = 1;
}

static void close_dlg(ui_t *ui)
{
    stop_hold(ui);
    ui->dlg = DLG_NONE;
    ui->dlg_name[0] = '\0';
    ui->dlg_part[0] = '\0';
    ui->dlg_ack = 0;
    ui->force_rebuild = 1;
}

static void open_dlg(ui_t *ui, int dlg, const char *name, const char *part,
                     int stock)
{
    stop_hold(ui);
    ui->dlg = dlg;
    ui->dlg_ack = 0;
    ui->dlg_stock = stock;
    netrec_strcpy(ui->dlg_name, sizeof(ui->dlg_name), name ? name : "");
    netrec_strcpy(ui->dlg_part, sizeof(ui->dlg_part), part ? part : "");
    ui->force_rebuild = 1;
}

static void hold_complete(ui_t *ui)
{
    if (ui->dlg == DLG_FLASH_DANGER) {
        close_dlg(ui);
        start_flash(ui, 0, 1);
        ui_rebuild(ui);
    } else if (ui->dlg == DLG_RESTORE_DANGER) {
        char name[NETREC_STR_LEN], part[16];
        netrec_strcpy(name, sizeof(name), ui->st->restore_name);
        netrec_strcpy(part, sizeof(part), ui->st->restore_partition);
        close_dlg(ui);
        start_restore(ui, name, part, 1);
        ui_rebuild(ui);
    }
}

static void dlg_confirm(ui_t *ui)
{
    netrec_state_t *st = ui->st;
    switch (ui->dlg) {
    case DLG_WIFI_SWITCH: {
        char sec[16];
        wifi_sec_of(ui, ui->sel_ssid, sec, sizeof(sec), NULL, NULL);
        char arg[256];
        snprintf(arg, sizeof(arg), "%s\t%s\t%s", ui->sel_ssid, sec, ui->psk);
        close_dlg(ui);
        backend_action(ui->be, st, NETREC_ACT_WIFI_CONNECT, arg);
        ui->psk[0] = '\0';
        ui->hint[0] = '\0';
        ui->force_rebuild = 1;
        break;
    }
    case DLG_WIFI_DISCONNECT:
        close_dlg(ui);
        backend_action(ui->be, st, NETREC_ACT_WIFI_DISCONNECT, NULL);
        ui->force_rebuild = 1;
        break;
    case DLG_FLASH_CONFIRM:
        if (!ui->dryrun && strcmp(st->image_target, "system") == 0) {
            ui->dlg = DLG_FLASH_DANGER;
            ui->dlg_ack = 0;
            stop_hold(ui);
            ui->force_rebuild = 1;
        } else {
            int dr = ui->dryrun;
            close_dlg(ui);
            start_flash(ui, dr, 0);
        }
        break;
    case DLG_IMAGE_DELETE: {
        char name[NETREC_STR_LEN];
        netrec_strcpy(name, sizeof(name), ui->dlg_name);
        close_dlg(ui);
        backend_action(ui->be, st, NETREC_ACT_IMAGE_DELETE, name);
        ui->force_rebuild = 1;
        break;
    }
    case DLG_BACKUP_OVERWRITE: {
        char name[NETREC_STR_LEN], part[16];
        netrec_strcpy(name, sizeof(name), ui->dlg_name);
        netrec_strcpy(part, sizeof(part), ui->dlg_part);
        close_dlg(ui);
        start_backup(ui, part[0] ? part : "recovery", 0, name, 1);
        ui_rebuild(ui);
        break;
    }
    case DLG_BACKUP_DELETE: {
        char name[NETREC_STR_LEN];
        netrec_strcpy(name, sizeof(name), ui->dlg_name);
        close_dlg(ui);
        backend_action(ui->be, st, NETREC_ACT_BACKUP_DELETE, name);
        ui->force_rebuild = 1;
        break;
    }
    case DLG_RESTORE_CONFIRM: {
        char name[NETREC_STR_LEN], part[16];
        netrec_strcpy(name, sizeof(name), st->restore_name);
        netrec_strcpy(part, sizeof(part), st->restore_partition);
        if (strcmp(part, "system") == 0) {
            ui->dlg = DLG_RESTORE_DANGER;
            ui->dlg_ack = 0;
            stop_hold(ui);
            ui->force_rebuild = 1;
        } else {
            close_dlg(ui);
            start_restore(ui, name, part, 0);
        }
        break;
    }
    case DLG_REBOOT_CONFIRM:
        close_dlg(ui);
        backend_action(ui->be, st, NETREC_ACT_REBOOT_SYSTEM, NULL);
        ui->force_rebuild = 1;
        break;
    default:
        close_dlg(ui);
        break;
    }
}

static void click_cb(lv_event_t *e)
{
    ui_bind_t *b = (ui_bind_t *)lv_event_get_user_data(e);
    if (!b || !b->ui)
        return;
    ui_t *ui = b->ui;
    netrec_state_t *st = ui->st;
    char buf[512];

    switch (b->kind) {
    case CK_NAV:
        ui->screen = b->arg;
        ui->hint[0] = '\0';
        ui->force_rebuild = 1;
        break;
    case CK_BACK:
        ui->screen = NETREC_SCREEN_HOME;
        ui->hint[0] = '\0';
        ui->force_rebuild = 1;
        break;
    case CK_THEME: {
        int want_light = b->arg;
        snprintf(buf, sizeof(buf), "theme=%s\tlang=%s",
                 want_light ? "light" : "dark",
                 ui->lang_en ? "en" : "zh");
        backend_action(ui->be, st, NETREC_ACT_PREFS_SET, buf);
        ui->force_rebuild = 1;
        break;
    }
    case CK_LANG: {
        int want_en = b->arg;
        snprintf(buf, sizeof(buf), "theme=%s\tlang=%s",
                 ui->light ? "light" : "dark", want_en ? "en" : "zh");
        backend_action(ui->be, st, NETREC_ACT_PREFS_SET, buf);
        ui->force_rebuild = 1;
        break;
    }
    case CK_OPEN_DLG:
        open_dlg(ui, b->arg, b->str, NULL, 0);
        break;
    case CK_ACTION:
        backend_action(ui->be, st, (netrec_action_t)b->arg, b->str[0] ? b->str : NULL);
        ui->force_rebuild = 1;
        break;
    case CK_AP_SELECT: {
        int idx = b->arg;
        if (idx >= 0 && idx < st->wifi_ap_count) {
            const char *ssid = st->wifi_aps[idx].ssid;
            if (strcmp(ui->sel_ssid, ssid) != 0) {
                netrec_strcpy(ui->sel_ssid, sizeof(ui->sel_ssid), ssid);
                ui->psk[0] = '\0';
                ui->hint[0] = '\0';
            }
        }
        ui->force_rebuild = 1;
        break;
    }
    case CK_AP_BTN: {
        int idx = b->arg;
        if (idx < 0 || idx >= st->wifi_ap_count)
            break;
        netrec_ap_t *ap = &st->wifi_aps[idx];
        if (ap->connected) {
            open_dlg(ui, DLG_WIFI_DISCONNECT, NULL, NULL, 0);
        } else {
            if (strcmp(ui->sel_ssid, ap->ssid) != 0) {
                netrec_strcpy(ui->sel_ssid, sizeof(ui->sel_ssid), ap->ssid);
                ui->psk[0] = '\0';
            }
            int open = strcmp(ap->security, "OPEN") == 0;
            if (!open && !ui->psk[0]) {
                netrec_strcpy(ui->hint, sizeof(ui->hint),
                    T(ui, "请输入密码后点击连接", "Enter the password, then connect"));
            } else {
                ui->hint[0] = '\0';
                open_dlg(ui, DLG_WIFI_SWITCH, NULL, NULL, 0);
            }
        }
        ui->force_rebuild = 1;
        break;
    }
    case CK_KB_CHAR: {
        size_t n = strlen(ui->psk);
        if (n < sizeof(ui->psk) - 2 && b->str[0]) {
            ui->psk[n] = b->str[0];
            ui->psk[n + 1] = '\0';
        }
        ui->hint[0] = '\0';
        ui->force_rebuild = 1;
        break;
    }
    case CK_KB_SPACE: {
        size_t n = strlen(ui->psk);
        if (n < sizeof(ui->psk) - 2) {
            ui->psk[n] = ' ';
            ui->psk[n + 1] = '\0';
        }
        ui->force_rebuild = 1;
        break;
    }
    case CK_KB_BACK: {
        size_t n = strlen(ui->psk);
        if (n > 0)
            ui->psk[n - 1] = '\0';
        ui->force_rebuild = 1;
        break;
    }
    case CK_KB_UPPER:
        ui->kb_upper = !ui->kb_upper;
        ui->force_rebuild = 1;
        break;
    case CK_KB_EYE:
        ui->kb_show_pw = !ui->kb_show_pw;
        ui->force_rebuild = 1;
        break;
    case CK_KB_CANCEL:
        ui->psk[0] = '\0';
        ui->hint[0] = '\0';
        ui->force_rebuild = 1;
        break;
    case CK_KB_CONNECT: {
        int idx = find_ap_idx(ui, ui->sel_ssid);
        if (idx < 0)
            break;
        netrec_ap_t *ap = &st->wifi_aps[idx];
        int open = strcmp(ap->security, "OPEN") == 0;
        if (!open && !ui->psk[0]) {
            netrec_strcpy(ui->hint, sizeof(ui->hint),
                T(ui, "请输入 Wi-Fi 密码后点击连接", "Enter the Wi-Fi password first"));
            ui->force_rebuild = 1;
        } else {
            ui->hint[0] = '\0';
            open_dlg(ui, DLG_WIFI_SWITCH, NULL, NULL, 0);
        }
        break;
    }
    case CK_IMAGE_SELECT:
        backend_action(ui->be, st, NETREC_ACT_SELECT_IMAGE, b->str);
        ui->force_rebuild = 1;
        break;
    case CK_IMAGE_DELETE:
        open_dlg(ui, DLG_IMAGE_DELETE, b->str, NULL, 0);
        break;
    case CK_TARGET_SELECT:
        backend_action(ui->be, st, NETREC_ACT_SELECT_TARGET, b->str);
        ui->force_rebuild = 1;
        break;
    case CK_FLASH_REFRESH:
        backend_action(ui->be, st, NETREC_ACT_RESCAN, NULL);
        ui->force_rebuild = 1;
        break;
    case CK_FLASH_NEXT:
        if (st->image_selected >= 0 && st->image_selected < st->image_count &&
            !ui_lock_busy(ui)) {
            st->flash_view = NETREC_FLASH_VIEW_REVIEW;
            ui->flash_ack = 0;
            st->action_error[0] = '\0';
            backend_action(ui->be, st, NETREC_ACT_IMAGE_CHECK, NULL);
            ui->force_rebuild = 1;
        }
        break;
    case CK_FLASH_BACK:
        st->flash_view = NETREC_FLASH_VIEW_LIST;
        ui->force_rebuild = 1;
        break;
    case CK_MODE_SELECT:
        ui->dryrun = b->arg ? 1 : 0;
        ui->force_rebuild = 1;
        break;
    case CK_FLASH_ACK:
        ui->flash_ack = !ui->flash_ack;
        ui->force_rebuild = 1;
        break;
    case CK_FLASH_CONTINUE:
        if (ui->flash_ack)
            open_dlg(ui, DLG_FLASH_CONFIRM, NULL, NULL, 0);
        break;
    case CK_FLASH_CANCEL:
        backend_action(ui->be, st, NETREC_ACT_FLASH_CANCEL, NULL);
        ui->force_rebuild = 1;
        break;
    case CK_RESULT_CONTINUE:
        if (b->arg == 0) {
            backend_action(ui->be, st, NETREC_ACT_FLASH_CLEAR, NULL);
            st->flash_view = NETREC_FLASH_VIEW_LIST;
            ui->flash_ack = 0;
        } else if (b->arg == 1) {
            st->backup_view = NETREC_BACKUP_VIEW_MAIN;
            st->backup_view_restore = 0;
        } else {
            st->backup_view = NETREC_BACKUP_VIEW_MAIN;
            st->backup_view_restore = 0;
        }
        ui->force_rebuild = 1;
        break;
    case CK_RESULT_FINISH:
        if (b->arg == 0) {
            backend_action(ui->be, st, NETREC_ACT_FLASH_CLEAR, NULL);
            st->flash_view = NETREC_FLASH_VIEW_LIST;
            ui->flash_ack = 0;
        } else {
            st->backup_view = NETREC_BACKUP_VIEW_MAIN;
            st->backup_view_restore = 0;
        }
        ui->force_rebuild = 1;
        break;
    case CK_RESULT_LOGS:
        ui->screen = NETREC_SCREEN_SETTINGS;
        ui->log_tab = 1;
        backend_action(ui->be, st, NETREC_ACT_LOG_READ, "ctl");
        ui->force_rebuild = 1;
        break;
    case CK_REBOOT_OPEN:
        open_dlg(ui, DLG_REBOOT_CONFIRM, NULL, NULL, 0);
        break;
    case CK_BACKUP_DEST:
        ui->backup_dest_stream = b->arg ? 1 : 0;
        ui->force_rebuild = 1;
        break;
    case CK_BACKUP_START: {
        const char *part = b->str;
        int stream = ui->backup_dest_stream;
        if (!stream && strcmp(part, "system") == 0) {
            netrec_strcpy(st->action_error_token, sizeof(st->action_error_token),
                          "stream-only");
            netrec_strcpy(st->action_error, sizeof(st->action_error),
                          netrec_err_text("stream-only", NULL));
            ui->force_rebuild = 1;
            break;
        }
        start_backup(ui, part, stream, "", 0);
        ui_rebuild(ui);
        break;
    }
    case CK_BACKUP_REFRESH:
        backend_action(ui->be, st, NETREC_ACT_BACKUP_REFRESH, NULL);
        ui->force_rebuild = 1;
        break;
    case CK_BACKUP_DOWNLOAD:
        open_dlg(ui, DLG_TRANSFER, NULL, NULL, 0);
        break;
    case CK_BACKUP_RESTORE: {
        char a[160];
        netrec_strcpy(a, sizeof(a), b->str);
        backend_action(ui->be, st, NETREC_ACT_RESTORE_CHECK, a);
        st->backup_view = NETREC_BACKUP_VIEW_RESTORE_REVIEW;
        st->backup_view_restore = 1;
        st->action_error[0] = '\0';
        ui->force_rebuild = 1;
        break;
    }
    case CK_BACKUP_DELETE: {
        const char *name = b->str;
        char part[16] = "recovery";
        int idx = find_backup_idx(ui, name);
        if (idx >= 0)
            netrec_strcpy(part, sizeof(part), st->backups[idx].partition);
        open_dlg(ui, DLG_BACKUP_DELETE, name, part, 0);
        break;
    }
    case CK_BACKUP_CANCEL:
        backend_action(ui->be, st,
                       st->backup_view_restore ? NETREC_ACT_RESTORE_CANCEL
                                               : NETREC_ACT_BACKUP_CANCEL,
                       NULL);
        ui->force_rebuild = 1;
        break;
    case CK_RESTORE_STOCK:
        if (!st->stock_backup) {
            open_dlg(ui, DLG_BACKUP_PREPARE, NULL, NULL, 0);
        } else {
            char a[160];
            snprintf(a, sizeof(a), "%s\trecovery",
                     st->stock_backup_name[0] ? st->stock_backup_name
                                              : "recovery-orig.img");
            backend_action(ui->be, st, NETREC_ACT_RESTORE_CHECK, a);
            st->backup_view = NETREC_BACKUP_VIEW_RESTORE_REVIEW;
            st->backup_view_restore = 1;
            st->action_error[0] = '\0';
            ui->force_rebuild = 1;
        }
        break;
    case CK_RESTORE_OTHER: {
        int idx = -1;
        for (int i = 0; i < st->backup_count; i++)
            if (!st->backups[i].stock) { idx = i; break; }
        if (idx < 0 && st->backup_count > 0)
            idx = 0;
        if (idx >= 0) {
            char a[160];
            snprintf(a, sizeof(a), "%s\t%s", st->backups[idx].name,
                     st->backups[idx].partition);
            backend_action(ui->be, st, NETREC_ACT_RESTORE_CHECK, a);
            st->backup_view = NETREC_BACKUP_VIEW_RESTORE_REVIEW;
            st->backup_view_restore = 1;
            st->action_error[0] = '\0';
            ui->force_rebuild = 1;
        }
        break;
    }
    case CK_RESTORE_BACK:
        st->backup_view = NETREC_BACKUP_VIEW_MAIN;
        st->backup_view_restore = 0;
        ui->force_rebuild = 1;
        break;
    case CK_RESTORE_CONFIRM_OPEN:
        open_dlg(ui, DLG_RESTORE_CONFIRM, st->restore_name, st->restore_partition,
                 st->restore_stock);
        break;
    case CK_DLG_CANCEL:
        close_dlg(ui);
        break;
    case CK_DLG_ACK:
        ui->dlg_ack = !ui->dlg_ack;
        ui->force_rebuild = 1;
        break;
    case CK_DLG_CONFIRM:
        dlg_confirm(ui);
        break;
    case CK_LOG_TAB: {
        ui->log_tab = b->arg;
        const char *ids[4] = { "netrec", "ctl", "gui", "dmesg" };
        backend_action(ui->be, st, NETREC_ACT_LOG_READ, ids[ui->log_tab]);
        ui->force_rebuild = 1;
        break;
    }
    case CK_LOG_REFRESH:
        backend_action(ui->be, st, NETREC_ACT_LOG_REFRESH, NULL);
        ui->force_rebuild = 1;
        break;
    case CK_LOG_DOWNLOAD:
        open_dlg(ui, DLG_LOGS_DOWNLOAD, NULL, NULL, 0);
        break;
    case CK_LOG_CLEAR:
        backend_action(ui->be, st, NETREC_ACT_LOG_REFRESH, NULL);
        ui->force_rebuild = 1;
        break;
    case CK_LOG_COPY:
        open_dlg(ui, DLG_DIAG_COPY, NULL, NULL, 0);
        break;
    case CK_LOG_SSH:
        open_dlg(ui, DLG_DIAG_HELP, NULL, NULL, 0);
        break;
    default:
        break;
    }
    ui_rebuild(ui);
}

/* ------------------------------------------------------------------ */
/* rebuild / refresh                                                   */
/* ------------------------------------------------------------------ */

static void ui_rebuild(ui_t *ui)
{
    stop_hold(ui);
    set_theme(ui);
    if (ui->root) {
        lv_obj_del(ui->root);
        ui->root = NULL;
    }
    ui->overlay = NULL;
    lv_obj_t *scr = lv_scr_act();
    lv_obj_set_style_bg_color(scr, ui->th.bg, 0);
    lv_obj_set_style_bg_opa(scr, LV_OPA_COVER, 0);
    lv_obj_set_style_pad_all(scr, 0, 0);
    ui->root = mk_base(scr);
    lv_obj_set_size(ui->root, SCREEN_W, SCREEN_H);
    lv_obj_set_pos(ui->root, 0, 0);
    lv_obj_set_style_bg_color(ui->root, ui->th.bg, 0);
    lv_obj_set_style_bg_opa(ui->root, LV_OPA_COVER, 0);
    lv_obj_set_style_radius(ui->root, 0, 0);

    build_topbar(ui, ui->root);
    ui->content = mk_base(ui->root);
    lv_obj_set_size(ui->content, SCREEN_W, SCREEN_H - TOPBAR_H);
    lv_obj_set_pos(ui->content, 0, TOPBAR_H);
    flex(ui->content, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(ui->content, LV_FLEX_ALIGN_START, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_START);
    pad(ui->content, 24, 8, 24, 24);
    lv_obj_set_style_pad_row(ui->content, 12, 0);

    switch (ui->screen) {
    case NETREC_SCREEN_CONNECT:
        build_connect(ui, ui->content);
        break;
    case NETREC_SCREEN_FLASH:
        build_flash(ui, ui->content);
        break;
    case NETREC_SCREEN_BACKUP:
        build_backup(ui, ui->content);
        break;
    case NETREC_SCREEN_SETTINGS:
        build_settings(ui, ui->content);
        break;
    default:
        build_home(ui, ui->content);
        break;
    }
    if (ui->dlg != DLG_NONE)
        build_dialog(ui);
    ui->force_rebuild = 0;
}

static uint32_t calc_sig(ui_t *ui)
{
    netrec_state_t tmp = *ui->st;
    tmp.tick = 0;
    tmp.uptime_s = 0;
    uint32_t h = 2166136261u;
    const uint8_t *p = (const uint8_t *)&tmp;
    for (size_t i = 0; i < sizeof(tmp); i++) {
        h ^= p[i];
        h *= 16777619u;
    }
    const uint8_t *q = (const uint8_t *)&ui->screen;
    for (size_t i = 0; i < 64; i++) {
        h ^= q[i];
        h *= 16777619u;
    }
    /* include local UI state explicitly */
    const char *extra = ui->sel_ssid;
    for (const char *s = extra; *s; s++) { h ^= (uint8_t)*s; h *= 16777619u; }
    extra = ui->psk;
    for (const char *s = extra; *s; s++) { h ^= (uint8_t)*s; h *= 16777619u; }
    extra = ui->hint;
    for (const char *s = extra; *s; s++) { h ^= (uint8_t)*s; h *= 16777619u; }
    extra = ui->dlg_name;
    for (const char *s = extra; *s; s++) { h ^= (uint8_t)*s; h *= 16777619u; }
    extra = ui->dlg_part;
    for (const char *s = extra; *s; s++) { h ^= (uint8_t)*s; h *= 16777619u; }
    h ^= (uint32_t)(ui->dlg * 131 + ui->dryrun * 17 + ui->flash_ack * 7 +
                    ui->backup_dest_stream * 5 + ui->log_tab * 3 +
                    ui->kb_upper * 11 + ui->kb_show_pw * 13 +
                    ui->dlg_ack * 19 + ui->dlg_stock * 23 +
                    ui->lang_en * 29 + ui->light * 31);
    return h;
}

void ui_refresh(ui_t *ui)
{
    if (!ui)
        return;
    netrec_state_t *st = ui->st;
    int new_light = strcmp(st->pref_theme, "light") == 0;
    int new_en = strcmp(st->pref_lang, "en") == 0;
    ui->light = new_light;
    ui->lang_en = new_en;

    if (st->flash_view == NETREC_FLASH_VIEW_PROGRESS &&
        (st->flash == NETREC_FLASH_DONE || st->flash == NETREC_FLASH_ERROR ||
         st->flash == NETREC_FLASH_CANCELLED))
        st->flash_view = NETREC_FLASH_VIEW_RESULT;

    if (st->backup_view == NETREC_BACKUP_VIEW_PROGRESS) {
        if (!st->backup_view_restore) {
            if (st->backup_state == NETREC_OP_OFFER)
                st->backup_view = NETREC_BACKUP_VIEW_STREAM_OFFER;
            else if (st->backup_state == NETREC_OP_DONE ||
                     st->backup_state == NETREC_OP_ERROR ||
                     st->backup_state == NETREC_OP_CANCELLED)
                st->backup_view = NETREC_BACKUP_VIEW_RESULT;
        } else {
            if (st->restore_state == NETREC_OP_DONE ||
                st->restore_state == NETREC_OP_ERROR ||
                st->restore_state == NETREC_OP_CANCELLED)
                st->backup_view = NETREC_BACKUP_VIEW_RESULT;
        }
    }
    if (st->backup_view == NETREC_BACKUP_VIEW_STREAM_OFFER &&
        st->backup_state != NETREC_OP_OFFER &&
        (st->backup_state == NETREC_OP_DONE ||
         st->backup_state == NETREC_OP_ERROR ||
         st->backup_state == NETREC_OP_CANCELLED))
        st->backup_view = NETREC_BACKUP_VIEW_RESULT;

    uint32_t sig = calc_sig(ui);
    if (sig != ui->last_sig || ui->force_rebuild) {
        ui->last_sig = sig;
        ui_rebuild(ui);
    }
}

/* ------------------------------------------------------------------ */
/* demo scenario hook                                                  */
/* ------------------------------------------------------------------ */

void ui_demo_scenario(ui_t *ui, int scenario)
{
    if (!ui)
        return;
    netrec_state_t *st = ui->st;
    ui->dlg = DLG_NONE;
    ui->dlg_name[0] = ui->dlg_part[0] = '\0';
    ui->dlg_ack = 0;
    ui->hint[0] = '\0';
    ui->psk[0] = '\0';
    ui->kb_upper = 0;
    ui->kb_show_pw = 0;
    ui->flash_ack = 0;
    ui->dryrun = 1;
    ui->backup_dest_stream = 0;
    ui->log_tab = 0;
    ui->sel_ssid[0] = '\0';
    switch (scenario) {
    case SC_HOME:
    case SC_HOME_LIGHT_EN:
        ui->screen = NETREC_SCREEN_HOME;
        break;
    case SC_CONNECT:
        ui->screen = NETREC_SCREEN_CONNECT;
        netrec_strcpy(ui->sel_ssid, sizeof(ui->sel_ssid), "HomeNet-5G");
        break;
    case SC_WIFI_PASSWORD:
        ui->screen = NETREC_SCREEN_CONNECT;
        netrec_strcpy(ui->sel_ssid, sizeof(ui->sel_ssid), "HomeNet-2.4G");
        netrec_strcpy(ui->psk, sizeof(ui->psk), "changeme");
        break;
    case SC_WIFI_SWITCH_DLG:
        ui->screen = NETREC_SCREEN_CONNECT;
        netrec_strcpy(ui->sel_ssid, sizeof(ui->sel_ssid), "HomeNet-2.4G");
        netrec_strcpy(ui->psk, sizeof(ui->psk), "changeme");
        ui->dlg = DLG_WIFI_SWITCH;
        break;
    case SC_WIFI_DISCONNECT_DLG:
        ui->screen = NETREC_SCREEN_CONNECT;
        netrec_strcpy(ui->sel_ssid, sizeof(ui->sel_ssid), "HomeNet-5G");
        ui->dlg = DLG_WIFI_DISCONNECT;
        break;
    case SC_PC_TRANSFER_DLG:
        ui->screen = NETREC_SCREEN_CONNECT;
        ui->dlg = DLG_TRANSFER;
        break;
    case SC_FLASH_LIST:
        ui->screen = NETREC_SCREEN_FLASH;
        st->flash_view = NETREC_FLASH_VIEW_LIST;
        break;
    case SC_FLASH_REVIEW:
        ui->screen = NETREC_SCREEN_FLASH;
        st->flash_view = NETREC_FLASH_VIEW_REVIEW;
        ui->dryrun = 1;
        ui->flash_ack = 1;
        break;
    case SC_FLASH_CONFIRM_DLG:
        ui->screen = NETREC_SCREEN_FLASH;
        st->flash_view = NETREC_FLASH_VIEW_REVIEW;
        ui->dryrun = 0;
        ui->flash_ack = 1;
        ui->dlg = DLG_FLASH_CONFIRM;
        netrec_strcpy(ui->dlg_part, sizeof(ui->dlg_part), "recovery");
        break;
    case SC_FLASH_DANGER_DLG:
        ui->screen = NETREC_SCREEN_FLASH;
        st->flash_view = NETREC_FLASH_VIEW_REVIEW;
        ui->dryrun = 0;
        ui->flash_ack = 1;
        ui->dlg = DLG_FLASH_DANGER;
        ui->dlg_ack = 1;
        netrec_strcpy(ui->dlg_part, sizeof(ui->dlg_part), "system");
        break;
    case SC_FLASH_PROGRESS:
        ui->screen = NETREC_SCREEN_FLASH;
        st->flash_view = NETREC_FLASH_VIEW_PROGRESS;
        break;
    case SC_FLASH_RESULT_OK:
    case SC_FLASH_RESULT_FAIL:
    case SC_FLASH_RESULT_CANCEL:
        ui->screen = NETREC_SCREEN_FLASH;
        st->flash_view = NETREC_FLASH_VIEW_RESULT;
        break;
    case SC_BACKUP_MAIN:
    case SC_BACKUP_DELETE_DLG:
    case SC_BACKUP_OVERWRITE_DLG:
    case SC_PREPARE_DLG:
        ui->screen = NETREC_SCREEN_BACKUP;
        st->backup_view = NETREC_BACKUP_VIEW_MAIN;
        if (scenario == SC_BACKUP_DELETE_DLG) {
            ui->dlg = DLG_BACKUP_DELETE;
            netrec_strcpy(ui->dlg_name, sizeof(ui->dlg_name), "boot-20261216.img");
            netrec_strcpy(ui->dlg_part, sizeof(ui->dlg_part), "boot");
        } else if (scenario == SC_BACKUP_OVERWRITE_DLG) {
            ui->dlg = DLG_BACKUP_OVERWRITE;
            netrec_strcpy(ui->dlg_name, sizeof(ui->dlg_name), "recovery-orig.img");
            netrec_strcpy(ui->dlg_part, sizeof(ui->dlg_part), "recovery");
        } else if (scenario == SC_PREPARE_DLG) {
            ui->dlg = DLG_BACKUP_PREPARE;
        }
        break;
    case SC_BACKUP_STREAM_OFFER:
        ui->screen = NETREC_SCREEN_BACKUP;
        st->backup_view = NETREC_BACKUP_VIEW_STREAM_OFFER;
        break;
    case SC_BACKUP_RESTORE_REVIEW:
        ui->screen = NETREC_SCREEN_BACKUP;
        st->backup_view = NETREC_BACKUP_VIEW_RESTORE_REVIEW;
        st->backup_view_restore = 1;
        break;
    case SC_RESTORE_CONFIRM_DLG:
        ui->screen = NETREC_SCREEN_BACKUP;
        st->backup_view = NETREC_BACKUP_VIEW_RESTORE_REVIEW;
        st->backup_view_restore = 1;
        ui->dlg = DLG_RESTORE_CONFIRM;
        netrec_strcpy(ui->dlg_name, sizeof(ui->dlg_name), st->restore_name);
        netrec_strcpy(ui->dlg_part, sizeof(ui->dlg_part), st->restore_partition);
        break;
    case SC_RESTORE_DANGER_DLG:
        ui->screen = NETREC_SCREEN_BACKUP;
        st->backup_view = NETREC_BACKUP_VIEW_RESTORE_REVIEW;
        st->backup_view_restore = 1;
        ui->dlg = DLG_RESTORE_DANGER;
        ui->dlg_ack = 1;
        netrec_strcpy(ui->dlg_name, sizeof(ui->dlg_name), st->restore_name);
        netrec_strcpy(ui->dlg_part, sizeof(ui->dlg_part), st->restore_partition);
        break;
    case SC_BACKUP_PROGRESS:
    case SC_RESTORE_PROGRESS:
        ui->screen = NETREC_SCREEN_BACKUP;
        st->backup_view = NETREC_BACKUP_VIEW_PROGRESS;
        break;
    case SC_BACKUP_RESULT_OK:
    case SC_RESTORE_RESULT_OK:
    case SC_RESTORE_RESULT_FAIL:
        ui->screen = NETREC_SCREEN_BACKUP;
        st->backup_view = NETREC_BACKUP_VIEW_RESULT;
        break;
    case SC_SETTINGS:
        ui->screen = NETREC_SCREEN_SETTINGS;
        break;
    case SC_SETTINGS_LOGS_FLASH:
        ui->screen = NETREC_SCREEN_SETTINGS;
        ui->log_tab = 1;
        break;
    case SC_REBOOT_DLG:
        ui->screen = NETREC_SCREEN_HOME;
        ui->dlg = DLG_REBOOT_CONFIRM;
        break;
    case SC_HOME_INFO_DLG:
        ui->screen = NETREC_SCREEN_HOME;
        ui->dlg = DLG_HOME_INFO;
        break;
    case SC_FLASH_MODE_INFO_DLG:
        ui->screen = NETREC_SCREEN_FLASH;
        st->flash_view = NETREC_FLASH_VIEW_REVIEW;
        ui->dlg = DLG_FLASH_MODE_INFO;
        break;
    case SC_UPLOAD_INFO_DLG:
        ui->screen = NETREC_SCREEN_FLASH;
        st->flash_view = NETREC_FLASH_VIEW_LIST;
        ui->dlg = DLG_UPLOAD_INFO;
        break;
    case SC_STREAM_INFO_DLG:
        ui->screen = NETREC_SCREEN_BACKUP;
        st->backup_view = NETREC_BACKUP_VIEW_MAIN;
        ui->dlg = DLG_BACKUP_STREAM_INFO;
        break;
    case SC_LOCK_BUSY:
        ui->screen = NETREC_SCREEN_FLASH;
        st->flash_view = NETREC_FLASH_VIEW_LIST;
        break;
    case SC_DIAG_LOGS_DLG:
        ui->screen = NETREC_SCREEN_SETTINGS;
        ui->dlg = DLG_LOGS_DOWNLOAD;
        break;
    default:
        ui->screen = NETREC_SCREEN_HOME;
        break;
    }
    ui->force_rebuild = 1;
    ui_rebuild(ui);
}

/* ------------------------------------------------------------------ */
/* public API                                                          */
/* ------------------------------------------------------------------ */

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
    ui->screen = NETREC_SCREEN_HOME;
    ui->dlg = DLG_NONE;
    ui->dryrun = 1;
    ui->log_tab = 0;
    ui->light = strcmp(st->pref_theme, "light") == 0;
    ui->lang_en = strcmp(st->pref_lang, "en") == 0;
    set_theme(ui);
    ui->force_rebuild = 1;
    ui_rebuild(ui);
    ui->last_sig = calc_sig(ui);
    return ui;
}

void ui_destroy(ui_t *ui)
{
    if (!ui)
        return;
    stop_hold(ui);
    if (ui->root) {
        lv_obj_del(ui->root);
        ui->root = NULL;
    }
    free(ui);
}

void ui_set_screen(ui_t *ui, int screen)
{
    if (!ui)
        return;
    if (screen < 0 || screen >= NETREC_SCREEN_COUNT)
        screen = NETREC_SCREEN_HOME;
    ui->screen = screen;
    ui->force_rebuild = 1;
}

int ui_get_screen(ui_t *ui)
{
    return ui ? ui->screen : 0;
}

void ui_primary_action(ui_t *ui)
{
    if (!ui)
        return;
    if (ui->dlg != DLG_NONE) {
        dlg_confirm(ui);
        ui_rebuild(ui);
    }
}

/* touch queue */
typedef struct {
    netrec_input_event_t q[32];
    int head, tail;
    int pressed;
    int x, y;
} ui_touch_t;

static ui_touch_t g_touch;

void ui_input(ui_t *ui, const netrec_input_event_t *ev)
{
    if (!ui || !ev)
        return;
    if (ev->type == NETREC_IN_KEY) {
        switch (ev->key) {
        case NETREC_KEY_BACK:
            if (ui->dlg != DLG_NONE) {
                close_dlg(ui);
            } else if (ui->screen != NETREC_SCREEN_HOME) {
                ui->screen = NETREC_SCREEN_HOME;
                ui->force_rebuild = 1;
            }
            ui_rebuild(ui);
            break;
        case NETREC_KEY_ENTER:
            ui_primary_action(ui);
            break;
        case NETREC_KEY_SCREEN_1:
            ui_set_screen(ui, NETREC_SCREEN_HOME);
            ui_rebuild(ui);
            break;
        case NETREC_KEY_SCREEN_2:
            ui_set_screen(ui, NETREC_SCREEN_CONNECT);
            ui_rebuild(ui);
            break;
        case NETREC_KEY_SCREEN_3:
            ui_set_screen(ui, NETREC_SCREEN_FLASH);
            ui_rebuild(ui);
            break;
        case NETREC_KEY_SCREEN_4:
            ui_set_screen(ui, NETREC_SCREEN_BACKUP);
            ui_rebuild(ui);
            break;
        case NETREC_KEY_SCREEN_5:
            ui_set_screen(ui, NETREC_SCREEN_SETTINGS);
            ui_rebuild(ui);
            break;
        case NETREC_KEY_NEXT:
            ui_set_screen(ui, (ui->screen + 1) % NETREC_SCREEN_COUNT);
            ui_rebuild(ui);
            break;
        case NETREC_KEY_PREV:
            ui_set_screen(ui, (ui->screen + NETREC_SCREEN_COUNT - 1) %
                             NETREC_SCREEN_COUNT);
            ui_rebuild(ui);
            break;
        default:
            break;
        }
        return;
    }
    int n = (g_touch.tail + 1) % 32;
    if (n != g_touch.head) {
        g_touch.q[g_touch.tail] = *ev;
        g_touch.tail = n;
    }
}

void ui_indev_read(lv_indev_drv_t *drv, lv_indev_data_t *data)
{
    ui_touch_t *t = &g_touch;
    (void)drv;
    data->point.x = t->x;
    data->point.y = t->y;
    if (t->head == t->tail) {
        data->state = t->pressed ? LV_INDEV_STATE_PRESSED : LV_INDEV_STATE_RELEASED;
        return;
    }
    netrec_input_event_t ev = t->q[t->head];
    t->head = (t->head + 1) % 32;
    if (ev.type == NETREC_IN_TOUCH_DOWN) {
        t->pressed = 1;
        t->x = ev.x;
        t->y = ev.y;
    } else if (ev.type == NETREC_IN_TOUCH_MOVE) {
        t->x = ev.x;
        t->y = ev.y;
    } else if (ev.type == NETREC_IN_TOUCH_UP) {
        t->pressed = 0;
        t->x = ev.x;
        t->y = ev.y;
    }
    data->point.x = t->x;
    data->point.y = t->y;
    data->state = t->pressed ? LV_INDEV_STATE_PRESSED : LV_INDEV_STATE_RELEASED;
}

void ui_render_frames(ui_t *ui, int n)
{
    (void)ui;
    for (int i = 0; i < n; i++) {
        lv_tick_inc(20);
        lv_timer_handler();
    }
}

lv_obj_t *ui_screen(ui_t *ui)
{
    return ui ? ui->root : NULL;
}
