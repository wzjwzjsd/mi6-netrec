/*
 * platform_dummy.c — headless platform: renders into a RAM framebuffer and
 * saves BMP snapshots.  Used by `--shot` on the host and to validate the
 * aarch64 static binary under qemu-aarch64-static.
 */
#include "platform.h"
#include "frame.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef struct {
    netrec_frame_t frame;
    uint32_t       base_ms;
} dummy_priv_t;

static dummy_priv_t g_dummy;

static uint32_t dummy_now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint32_t)(ts.tv_sec * 1000u + ts.tv_nsec / 1000000u);
}

static void dummy_msleep(int ms)
{
    struct timespec ts;
    if (ms <= 0)
        return;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (long)(ms % 1000) * 1000000L;
    nanosleep(&ts, NULL);
}

static int dummy_init(netrec_platform_t *p, int w, int h, const char *arg)
{
    (void)arg;
    memset(&g_dummy, 0, sizeof(g_dummy));
    if (netrec_frame_init(&g_dummy.frame, w, h) != 0)
        return -1;
    netrec_frame_clear(&g_dummy.frame, 0xFF0B1220u);
    g_dummy.base_ms = dummy_now_ms();
    p->priv = &g_dummy;
    printf("[platform] dummy %dx%d (headless, BMP snapshots)\n", w, h);
    return 0;
}

static void dummy_shutdown(void)
{
    netrec_frame_free(&g_dummy.frame);
}

static void dummy_flush(lv_disp_drv_t *drv, const lv_area_t *area,
                        lv_color_t *color_p)
{
    (void)drv;
    netrec_frame_flush(&g_dummy.frame, area, color_p);
    lv_disp_flush_ready(drv);
}

static void dummy_present(void)
{
}

static int dummy_poll_input(netrec_input_event_t *evs, int max_events)
{
    (void)evs;
    (void)max_events;
    return 0;
}

static int dummy_save_frame(const char *path)
{
    return netrec_frame_save_bmp(&g_dummy.frame, path);
}

static netrec_platform_t g_dummy_platform = {
    .name = "dummy",
    .width = 1080,
    .height = 1920,
    .init = dummy_init,
    .shutdown = dummy_shutdown,
    .display_flush = dummy_flush,
    .present = dummy_present,
    .poll_input = dummy_poll_input,
    .save_frame = dummy_save_frame,
    .msleep = dummy_msleep,
    .now_ms = dummy_now_ms,
    .priv = NULL,
};

const netrec_platform_t *platform_dummy(void)
{
    return &g_dummy_platform;
}
