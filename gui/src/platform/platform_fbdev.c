/*
 * platform_fbdev.c — target display/input: /dev/fb0 + evdev touch.
 *
 * This is the backend used by the aarch64 static binary inside the recovery
 * initramfs.  It assumes the kernel exposes a framebuffer (the Nura 6.0 /
 * stock 4.4 kernels both have fbdev emulation for the JDI R63452 panel) and
 * an evdev touchscreen node (rmi4).
 *
 * Supported framebuffer formats: 32bpp XRGB8888 and 16bpp RGB565.
 * Touch axes are scaled from the evdev ABS range to the display and can be
 * rotated (--touch rotate=0|90|180|270) / inverted for calibration.
 *
 * NOTE: only tested for compilation so far; first on-device validation is
 * listed in docs/gui-design.md ("真机集成步骤").
 */
#include "platform.h"
#include "frame.h"

#include <errno.h>
#include <fcntl.h>
#include <linux/fb.h>
#include <linux/input.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

typedef struct {
    /* framebuffer */
    int  fb_fd;
    struct fb_var_screeninfo var;
    struct fb_fix_screeninfo fix;
    uint8_t *fb_mem;
    size_t   fb_size;
    int      bpp;         /* bytes per pixel: 2 or 4 */
    int      rotate;      /* display rotation, usually 0 */
    /* touch */
    int  ts_fd;
    int  ts_min_x, ts_max_x, ts_min_y, ts_max_y;
    int  touch_rotate;    /* 0/90/180/270 */
    int  invert_x, invert_y;
    int  last_x, last_y, pressed;
} fbdev_priv_t;

static fbdev_priv_t g_fb;

static uint32_t fb_now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint32_t)(ts.tv_sec * 1000u + ts.tv_nsec / 1000000u);
}

static void fb_msleep(int ms)
{
    struct timespec ts;
    if (ms <= 0)
        return;
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = (long)(ms % 1000) * 1000000L;
    nanosleep(&ts, NULL);
}

/* ---- arg parsing: "fb=/dev/fb0,touch=/dev/input/event2,rotate=0,..." ---- */
static void cfg_get(const char *arg, const char *key, char *out, size_t outsz)
{
    out[0] = '\0';
    if (!arg)
        return;
    const char *p = arg;
    size_t klen = strlen(key);
    while (p && *p) {
        const char *comma = strchr(p, ',');
        size_t len = comma ? (size_t)(comma - p) : strlen(p);
        if (len > klen && strncmp(p, key, klen) == 0 && p[klen] == '=') {
            size_t vlen = len - klen - 1;
            if (vlen >= outsz)
                vlen = outsz - 1;
            memcpy(out, p + klen + 1, vlen);
            out[vlen] = '\0';
            return;
        }
        p = comma ? comma + 1 : NULL;
    }
}

static int fb_open(void)
{
    if (ioctl(g_fb.fb_fd, FBIOGET_VSCREENINFO, &g_fb.var) < 0) {
        perror("[platform] FBIOGET_VSCREENINFO");
        return -1;
    }
    if (ioctl(g_fb.fb_fd, FBIOGET_FSCREENINFO, &g_fb.fix) < 0) {
        perror("[platform] FBIOGET_FSCREENINFO");
        return -1;
    }
    if (g_fb.var.bits_per_pixel != 32 && g_fb.var.bits_per_pixel != 16) {
        fprintf(stderr, "[platform] unsupported fb bpp=%u (need 16 or 32)\n",
                g_fb.var.bits_per_pixel);
        return -1;
    }
    g_fb.bpp = g_fb.var.bits_per_pixel / 8;
    g_fb.fb_size = (size_t)g_fb.fix.line_length * g_fb.var.yres_virtual;
    g_fb.fb_mem = (uint8_t *)mmap(NULL, g_fb.fb_size, PROT_READ | PROT_WRITE,
                                  MAP_SHARED, g_fb.fb_fd, 0);
    if (g_fb.fb_mem == MAP_FAILED) {
        perror("[platform] mmap /dev/fb0");
        g_fb.fb_mem = NULL;
        return -1;
    }
    printf("[platform] fbdev %dx%d bpp=%u line=%u yres_virt=%u\n",
           g_fb.var.xres, g_fb.var.yres, g_fb.var.bits_per_pixel,
           g_fb.fix.line_length, g_fb.var.yres_virtual);
    /* clear to the UI background colour */
    for (size_t i = 0; i < g_fb.fb_size; i += (size_t)g_fb.bpp) {
        if (g_fb.bpp == 4) {
            g_fb.fb_mem[i + 0] = 0x20;
            g_fb.fb_mem[i + 1] = 0x12;
            g_fb.fb_mem[i + 2] = 0x0B;
            g_fb.fb_mem[i + 3] = 0x00;
        } else {
            g_fb.fb_mem[i + 0] = 0x00;
            g_fb.fb_mem[i + 1] = 0x09;
        }
    }
    return 0;
}

static int ts_probe_caps(void)
{
    struct input_absinfo ai;
    memset(&ai, 0, sizeof(ai));
    if (ioctl(g_fb.ts_fd, EVIOCGABS(ABS_MT_POSITION_X), &ai) == 0) {
        g_fb.ts_min_x = ai.minimum;
        g_fb.ts_max_x = ai.maximum;
    } else if (ioctl(g_fb.ts_fd, EVIOCGABS(ABS_X), &ai) == 0) {
        g_fb.ts_min_x = ai.minimum;
        g_fb.ts_max_x = ai.maximum;
    } else {
        return -1;
    }
    memset(&ai, 0, sizeof(ai));
    if (ioctl(g_fb.ts_fd, EVIOCGABS(ABS_MT_POSITION_Y), &ai) == 0) {
        g_fb.ts_min_y = ai.minimum;
        g_fb.ts_max_y = ai.maximum;
    } else if (ioctl(g_fb.ts_fd, EVIOCGABS(ABS_Y), &ai) == 0) {
        g_fb.ts_min_y = ai.minimum;
        g_fb.ts_max_y = ai.maximum;
    } else {
        return -1;
    }
    if (g_fb.ts_max_x <= g_fb.ts_min_x || g_fb.ts_max_y <= g_fb.ts_min_y)
        return -1;
    printf("[platform] touch range x=%d..%d y=%d..%d\n",
           g_fb.ts_min_x, g_fb.ts_max_x, g_fb.ts_min_y, g_fb.ts_max_y);
    return 0;
}

/* Close the touch node (if open) and forget it.  Every failure path of
 * ts_open() goes through here so a rejected device never keeps an fd open
 * while the log says "running without touch input" (R22 P1-16). */
static void ts_close(void)
{
    if (g_fb.ts_fd >= 0)
        close(g_fb.ts_fd);
    g_fb.ts_fd = -1;
}

static int ts_open(const char *path)
{
    char name[64] = "?";
    if (path && *path) {
        g_fb.ts_fd = open(path, O_RDONLY | O_NONBLOCK);
        if (g_fb.ts_fd < 0) {
            perror("[platform] open touch device");
            g_fb.ts_fd = -1;
            return -1;
        }
        ioctl(g_fb.ts_fd, EVIOCGNAME(sizeof(name)), name);
        if (ts_probe_caps() != 0) {
            fprintf(stderr, "[platform] %s has no touch axes\n", path);
            ts_close();
            return -1;
        }
        printf("[platform] touch device %s (%s)\n", path, name);
        return 0;
    }
    for (int i = 0; i < 32; i++) {
        char dev[64];
        snprintf(dev, sizeof(dev), "/dev/input/event%d", i);
        int fd = open(dev, O_RDONLY | O_NONBLOCK);
        if (fd < 0)
            continue;
        g_fb.ts_fd = fd;
        memset(name, 0, sizeof(name));
        ioctl(fd, EVIOCGNAME(sizeof(name) - 1), name);
        if (ts_probe_caps() == 0 && strstr(name, "key") == NULL) {
            printf("[platform] autodetected touch %s (%s)\n", dev, name);
            return 0;
        }
        ts_close();
    }
    fprintf(stderr, "[platform] no evdev touchscreen found "
                    "(use --touch /dev/input/eventN)\n");
    return -1;
}

static int fbdev_init(netrec_platform_t *p, int w, int h, const char *arg)
{
    char path[128];
    memset(&g_fb, 0, sizeof(g_fb));
    g_fb.fb_fd = -1;
    g_fb.ts_fd = -1;

    cfg_get(arg, "fb", path, sizeof(path));
    if (!path[0])
        snprintf(path, sizeof(path), "/dev/fb0");
    g_fb.fb_fd = open(path, O_RDWR);
    if (g_fb.fb_fd < 0) {
        perror("[platform] open framebuffer");
        return -1;
    }
    if (fb_open() != 0) {
        close(g_fb.fb_fd);
        g_fb.fb_fd = -1;
        return -1;
    }

    p->width = (int)g_fb.var.xres;
    p->height = (int)g_fb.var.yres;

    cfg_get(arg, "touch", path, sizeof(path));
    if (ts_open(path[0] ? path : NULL) != 0) {
        g_fb.ts_fd = -1;
        fprintf(stderr, "[platform] WARNING: touch unavailable - running "
                        "without touch input (pass --touch /dev/input/eventN)\n");
    }

    cfg_get(arg, "touch_rotate", path, sizeof(path));
    if (path[0])
        g_fb.touch_rotate = atoi(path) % 360;
    cfg_get(arg, "invert_x", path, sizeof(path));
    if (path[0])
        g_fb.invert_x = atoi(path);
    cfg_get(arg, "invert_y", path, sizeof(path));
    if (path[0])
        g_fb.invert_y = atoi(path);
    cfg_get(arg, "rotate", path, sizeof(path));
    if (path[0])
        g_fb.rotate = atoi(path);

    (void)w;
    (void)h;
    printf("[platform] fbdev ready %dx%d (touch_rotate=%d invert=%d,%d)\n",
           p->width, p->height, g_fb.touch_rotate, g_fb.invert_x, g_fb.invert_y);
    return 0;
}

static void fbdev_shutdown(void)
{
    if (g_fb.fb_mem) {
        munmap(g_fb.fb_mem, g_fb.fb_size);
        g_fb.fb_mem = NULL;
    }
    if (g_fb.fb_fd >= 0)
        close(g_fb.fb_fd);
    if (g_fb.ts_fd >= 0)
        close(g_fb.ts_fd);
}

static inline void fb_put_pixel(int x, int y, uint32_t argb)
{
    if (x < 0 || x >= (int)g_fb.var.xres || y < 0 || y >= (int)g_fb.var.yres)
        return;
    /* direct write to the currently displayed buffer (no panning for now) */
    uint8_t *dst = g_fb.fb_mem + (size_t)(y + g_fb.var.yoffset) * g_fb.fix.line_length +
                   (size_t)x * (size_t)g_fb.bpp;
    if (g_fb.bpp == 4) {
        dst[0] = (uint8_t)(argb & 0xFF);
        dst[1] = (uint8_t)((argb >> 8) & 0xFF);
        dst[2] = (uint8_t)((argb >> 16) & 0xFF);
        dst[3] = 0xFF;
    } else {
        uint16_t v = (uint16_t)((((argb >> 16) & 0xF8) << 8) |
                                (((argb >> 8) & 0xFC) << 3) |
                                ((argb & 0xF8) >> 3));
        dst[0] = (uint8_t)(v & 0xFF);
        dst[1] = (uint8_t)(v >> 8);
    }
}

static void fbdev_flush(lv_disp_drv_t *drv, const lv_area_t *area,
                        lv_color_t *color_p)
{
    int aw = lv_area_get_width(area);
    int ah = lv_area_get_height(area);
    for (int row = 0; row < ah; row++) {
        int y = area->y1 + row;
        const lv_color_t *src = color_p + (size_t)row * aw;
        for (int col = 0; col < aw; col++)
            fb_put_pixel(area->x1 + col, y, (uint32_t)lv_color_to32(src[col]));
    }
    lv_disp_flush_ready(drv);
}

static void fbdev_present(void)
{
    /* Command-mode DSI panels (JDI R63452 on sagit) only refresh from their
     * internal GRAM when the display controller is kicked off.  fbcon used to
     * do that implicitly for every console redraw, but with fbcon unbound and
     * LVGL drawing straight into the framebuffer mapping nothing would tell
     * msm/mdp to flush.  The panel then keeps showing the last console frame
     * while /dev/fb0 already contains the GUI.  FBIOPAN_DISPLAY goes through
     * drm_fb_helper_pan_display() -> drm_client_modeset_commit_locked(), i.e.
     * one atomic commit per frame, which is exactly the missing kickoff.
     */
    struct fb_var_screeninfo var;

    if (g_fb.fb_fd < 0 || !g_fb.fb_mem)
        return;

    var = g_fb.var;
    var.xoffset = 0;
    var.yoffset = 0;
    var.activate = FB_ACTIVATE_NOW;
    if (ioctl(g_fb.fb_fd, FBIOPAN_DISPLAY, &var) < 0) {
        static int warned;
        if (!warned) {
            perror("[platform] FBIOPAN_DISPLAY (display may not refresh)");
            warned = 1;
        }
    }
}

static void touch_map(int raw_x, int raw_y, int *out_x, int *out_y)
{
    /* normalise to 0..1000 */
    int nx = (raw_x - g_fb.ts_min_x) * 1000 / (g_fb.ts_max_x - g_fb.ts_min_x);
    int ny = (raw_y - g_fb.ts_min_y) * 1000 / (g_fb.ts_max_y - g_fb.ts_min_y);
    if (g_fb.invert_x)
        nx = 1000 - nx;
    if (g_fb.invert_y)
        ny = 1000 - ny;
    switch (g_fb.touch_rotate) {
    case 90: {
        int t = nx;
        nx = ny;
        ny = 1000 - t;
        break;
    }
    case 180:
        nx = 1000 - nx;
        ny = 1000 - ny;
        break;
    case 270: {
        int t = nx;
        nx = 1000 - ny;
        ny = t;
        break;
    }
    default:
        break;
    }
    int w = g_fb.var.xres, h = g_fb.var.yres;
    *out_x = nx * (w - 1) / 1000;
    *out_y = ny * (h - 1) / 1000;
}

static int fbdev_poll_input(netrec_input_event_t *evs, int max_events)
{
    int n = 0;
    struct input_event ev;

    if (g_fb.ts_fd < 0)
        return 0;

    while (n < max_events && read(g_fb.ts_fd, &ev, sizeof(ev)) == (ssize_t)sizeof(ev)) {
        if (ev.type == EV_ABS) {
            if (ev.code == ABS_MT_POSITION_X || ev.code == ABS_X) {
                g_fb.last_x = ev.value;
                if (g_fb.pressed && n < max_events) {
                    touch_map(g_fb.last_x, g_fb.last_y, &evs[n].x, &evs[n].y);
                    evs[n].type = NETREC_IN_TOUCH_MOVE;
                    evs[n].key = NETREC_KEY_NONE;
                    n++;
                }
            } else if (ev.code == ABS_MT_POSITION_Y || ev.code == ABS_Y) {
                g_fb.last_y = ev.value;
                if (g_fb.pressed && n < max_events) {
                    touch_map(g_fb.last_x, g_fb.last_y, &evs[n].x, &evs[n].y);
                    evs[n].type = NETREC_IN_TOUCH_MOVE;
                    evs[n].key = NETREC_KEY_NONE;
                    n++;
                }
            } else if (ev.code == ABS_MT_TRACKING_ID) {
                int down = (ev.value >= 0);
                if (down != g_fb.pressed && n < max_events) {
                    g_fb.pressed = down;
                    touch_map(g_fb.last_x, g_fb.last_y, &evs[n].x, &evs[n].y);
                    evs[n].type = down ? NETREC_IN_TOUCH_DOWN : NETREC_IN_TOUCH_UP;
                    evs[n].key = NETREC_KEY_NONE;
                    n++;
                }
            }
        } else if (ev.type == EV_KEY && n < max_events) {
            if (ev.code == BTN_TOUCH) {
                int down = (ev.value != 0);
                if (down != g_fb.pressed) {
                    g_fb.pressed = down;
                    touch_map(g_fb.last_x, g_fb.last_y, &evs[n].x, &evs[n].y);
                    evs[n].type = down ? NETREC_IN_TOUCH_DOWN : NETREC_IN_TOUCH_UP;
                    evs[n].key = NETREC_KEY_NONE;
                    n++;
                }
            } else if (ev.value == 1) {
                netrec_key_t k = NETREC_KEY_NONE;
                if (ev.code == KEY_VOLUMEUP)
                    k = NETREC_KEY_ENTER;
                else if (ev.code == KEY_VOLUMEDOWN)
                    k = NETREC_KEY_NEXT;
                else if (ev.code == KEY_BACK)
                    k = NETREC_KEY_BACK;
                if (k != NETREC_KEY_NONE) {
                    evs[n].type = NETREC_IN_KEY;
                    evs[n].x = evs[n].y = 0;
                    evs[n].key = k;
                    n++;
                }
            }
        }
    }
    return n;
}

static int fbdev_save_frame(const char *path)
{
    netrec_frame_t f;
    if (netrec_frame_init(&f, (int)g_fb.var.xres, (int)g_fb.var.yres) != 0)
        return -1;
    for (uint32_t y = 0; y < g_fb.var.yres; y++) {
        for (uint32_t x = 0; x < g_fb.var.xres; x++) {
            const uint8_t *src = g_fb.fb_mem +
                                 (size_t)(y + g_fb.var.yoffset) * g_fb.fix.line_length +
                                 (size_t)x * (size_t)g_fb.bpp;
            uint32_t argb;
            if (g_fb.bpp == 4)
                argb = 0xFF000000u | ((uint32_t)src[2] << 16) |
                       ((uint32_t)src[1] << 8) | src[0];
            else {
                uint16_t v = (uint16_t)(src[0] | ((uint16_t)src[1] << 8));
                uint32_t r = (v >> 11) & 0x1F, g = (v >> 5) & 0x3F, b = v & 0x1F;
                argb = 0xFF000000u | ((r * 255 / 31) << 16) |
                       ((g * 255 / 63) << 8) | (b * 255 / 31);
            }
            f.px[(size_t)y * f.w + x] = argb;
        }
    }
    int rc = netrec_frame_save_bmp(&f, path);
    netrec_frame_free(&f);
    return rc;
}

static netrec_platform_t g_fbdev_platform = {
    .name = "fbdev",
    .width = 1080,
    .height = 1920,
    .init = fbdev_init,
    .shutdown = fbdev_shutdown,
    .display_flush = fbdev_flush,
    .present = fbdev_present,
    .poll_input = fbdev_poll_input,
    .save_frame = fbdev_save_frame,
    .msleep = fb_msleep,
    .now_ms = fb_now_ms,
    .priv = NULL,
};

const netrec_platform_t *platform_fbdev(void)
{
    return &g_fbdev_platform;
}
