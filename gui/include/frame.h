/**
 * frame.h — shared CPU framebuffer used by the SDL / dummy backends.
 *
 * LVGL renders into its own partial draw buffers; every flush copies the
 * updated rectangle into this full 1080x1920 ARGB8888 frame.  From there the
 * SDL backend uploads a texture and the dummy backend writes BMP snapshots.
 */
#ifndef NETREC_FRAME_H
#define NETREC_FRAME_H

#include <stdint.h>
#include "lvgl.h"

typedef struct {
    int       w;
    int       h;
    uint32_t *px;   /* ARGB8888, w*h, row major */
} netrec_frame_t;

int  netrec_frame_init(netrec_frame_t *f, int w, int h);
void netrec_frame_free(netrec_frame_t *f);
void netrec_frame_clear(netrec_frame_t *f, uint32_t argb);
void netrec_frame_flush(netrec_frame_t *f, const lv_area_t *area,
                        const lv_color_t *color_p);
int  netrec_frame_save_bmp(const netrec_frame_t *f, const char *path);

#endif /* NETREC_FRAME_H */
