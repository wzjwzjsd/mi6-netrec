/**
 * platform.h — display/input HAL of the GUI.
 *
 * Three implementations:
 *   platform_sdl    host mock: SDL2 window (scaled), mouse = touch, keyboard
 *                   arrows/enter/1-5 = navigation.  Built only on the host.
 *   platform_fbdev  target: /dev/fb0 + /dev/input/event* (rmi4 touch), used by
 *                   the aarch64 static binary in the recovery initramfs.
 *   platform_dummy  headless: renders into RAM, saves BMP frames.  Used for
 *                   screenshots on the host and for --shot validation of the
 *                   aarch64 binary under qemu.
 */
#ifndef NETREC_PLATFORM_H
#define NETREC_PLATFORM_H

#include <stdint.h>
#include "lvgl.h"

typedef enum {
    NETREC_IN_TOUCH_DOWN = 0,
    NETREC_IN_TOUCH_MOVE,
    NETREC_IN_TOUCH_UP,
    NETREC_IN_KEY
} netrec_input_type_t;

typedef enum {
    NETREC_KEY_NONE = 0,
    NETREC_KEY_NEXT,
    NETREC_KEY_PREV,
    NETREC_KEY_ENTER,
    NETREC_KEY_BACK,
    NETREC_KEY_SCREEN_1,
    NETREC_KEY_SCREEN_2,
    NETREC_KEY_SCREEN_3,
    NETREC_KEY_SCREEN_4,
    NETREC_KEY_SCREEN_5
} netrec_key_t;

typedef struct {
    netrec_input_type_t type;
    int                 x;
    int                 y;
    netrec_key_t        key;
} netrec_input_event_t;

typedef struct netrec_platform {
    const char *name;
    int         width;
    int         height;

    int  (*init)(struct netrec_platform *p, int w, int h, const char *arg);
    void (*shutdown)(void);
    void (*display_flush)(lv_disp_drv_t *drv, const lv_area_t *area, lv_color_t *color_p);
    void (*present)(void);
    int  (*poll_input)(netrec_input_event_t *evs, int max_events);
    int  (*save_frame)(const char *path);
    void (*msleep)(int ms);
    uint32_t (*now_ms)(void);

    void *priv;
} netrec_platform_t;

/** Resolve "auto" | "sdl" | "dummy" | "fbdev" (auto: build-dependent default). */
const netrec_platform_t *platform_get(const char *name);

#endif /* NETREC_PLATFORM_H */
