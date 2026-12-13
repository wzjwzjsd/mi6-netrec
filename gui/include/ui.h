/**
 * ui.h — LVGL screens and their interaction with the backend state.
 */
#ifndef NETREC_UI_H
#define NETREC_UI_H

#include "netrec.h"
#include "platform.h"

typedef struct ui ui_t;

ui_t *ui_create(netrec_backend_t *be, netrec_state_t *st,
                const netrec_platform_t *plat, int *quit);
void  ui_destroy(ui_t *ui);

/** Build/refresh LVGL widgets from the current state (cheap, call on change). */
void  ui_refresh(ui_t *ui);

/** Switch the visible page (0..5; 5 = Wi-Fi sub-page). */
void  ui_set_screen(ui_t *ui, int screen);
int   ui_get_screen(ui_t *ui);

/** Feed an input event from the platform (touch queue / keyboard). */
void  ui_input(ui_t *ui, const netrec_input_event_t *ev);

/** Mock/demo hook: open the WPA password dialog for an AP (screenshots). */
void  ui_wifi_demo_password(ui_t *ui, const char *ssid);

/** Primary action for Enter on the current page. */
void  ui_primary_action(ui_t *ui);

/** Run n frames of the LVGL timer loop without any input (screenshot mode). */
void  ui_render_frames(ui_t *ui, int n);

/** The LVGL screen object (needed by main for the display/indev drivers). */
lv_obj_t *ui_screen(ui_t *ui);

/** Pointer-indev read callback (LVGL calls it from lv_timer_handler). */
void  ui_indev_read(lv_indev_drv_t *drv, lv_indev_data_t *data);

#endif /* NETREC_UI_H */
