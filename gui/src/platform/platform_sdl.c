/*
 * platform_sdl.c — host mock display/input (SDL2).
 *
 * The phone screen is 1080x1920 portrait.  The mock keeps the same logical
 * resolution and shows a scaled-down window (default /2 = 540x960) so it fits
 * on a normal desktop.  Mouse = finger, arrow keys + Enter + digits 1..5 =
 * keyboard fallback (the real device is touch-only).
 */
#include "platform.h"
#include "frame.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <SDL2/SDL.h>

typedef struct {
    netrec_frame_t frame;
    SDL_Window    *win;
    SDL_Renderer  *ren;
    SDL_Texture   *tex;
    int            scale;
    int            win_w, win_h;
    int            mouse_down;
    int            dirty;
    int            quit_sent;
} sdl_priv_t;

static sdl_priv_t g_sdl;

static uint32_t sdl_now_ms(void)
{
    return SDL_GetTicks();
}

static void sdl_msleep(int ms)
{
    SDL_Delay((Uint32)(ms < 0 ? 0 : ms));
}

static int parse_scale(const char *arg)
{
    int scale = 2;
    if (arg && *arg) {
        const char *p = strstr(arg, "scale=");
        if (p)
            scale = atoi(p + 6);
        else
            scale = atoi(arg);
    }
    if (scale < 1 || scale > 4)
        scale = 2;
    return scale;
}

static int sdl_init(netrec_platform_t *p, int w, int h, const char *arg)
{
    memset(&g_sdl, 0, sizeof(g_sdl));
    g_sdl.scale = parse_scale(arg);

    if (netrec_frame_init(&g_sdl.frame, w, h) != 0)
        return -1;
    netrec_frame_clear(&g_sdl.frame, 0xFF0B1220u);

    if (SDL_Init(SDL_INIT_VIDEO | SDL_INIT_TIMER) != 0) {
        fprintf(stderr, "[platform] SDL_Init failed: %s\n", SDL_GetError());
        return -1;
    }

    g_sdl.win_w = w / g_sdl.scale;
    g_sdl.win_h = h / g_sdl.scale;
    g_sdl.win = SDL_CreateWindow("Mi6 NetRecovery GUI (host mock)",
                                 SDL_WINDOWPOS_CENTERED, SDL_WINDOWPOS_CENTERED,
                                 g_sdl.win_w, g_sdl.win_h, SDL_WINDOW_SHOWN);
    if (!g_sdl.win) {
        fprintf(stderr, "[platform] SDL_CreateWindow failed: %s\n", SDL_GetError());
        return -1;
    }

    g_sdl.ren = SDL_CreateRenderer(g_sdl.win, -1,
                                   SDL_RENDERER_ACCELERATED | SDL_RENDERER_PRESENTVSYNC);
    if (!g_sdl.ren)
        g_sdl.ren = SDL_CreateRenderer(g_sdl.win, -1, SDL_RENDERER_SOFTWARE);
    if (!g_sdl.ren) {
        fprintf(stderr, "[platform] SDL_CreateRenderer failed: %s\n", SDL_GetError());
        return -1;
    }

    g_sdl.tex = SDL_CreateTexture(g_sdl.ren, SDL_PIXELFORMAT_ARGB8888,
                                  SDL_TEXTUREACCESS_STREAMING, w, h);
    if (!g_sdl.tex) {
        fprintf(stderr, "[platform] SDL_CreateTexture failed: %s\n", SDL_GetError());
        return -1;
    }
    SDL_SetWindowTitle(g_sdl.win,
                       "Mi6 NetRecovery GUI — mouse=touch, ←/→ page, Enter action, 1-5 jump");
    p->priv = &g_sdl;
    printf("[platform] sdl %dx%d logical, window %dx%d (scale %d)\n",
           w, h, g_sdl.win_w, g_sdl.win_h, g_sdl.scale);
    return 0;
}

static void sdl_shutdown(void)
{
    if (g_sdl.tex)
        SDL_DestroyTexture(g_sdl.tex);
    if (g_sdl.ren)
        SDL_DestroyRenderer(g_sdl.ren);
    if (g_sdl.win)
        SDL_DestroyWindow(g_sdl.win);
    SDL_Quit();
    netrec_frame_free(&g_sdl.frame);
}

static void sdl_flush(lv_disp_drv_t *drv, const lv_area_t *area,
                      lv_color_t *color_p)
{
    netrec_frame_flush(&g_sdl.frame, area, color_p);
    g_sdl.dirty = 1;
    lv_disp_flush_ready(drv);
}

static void sdl_present(void)
{
    if (!g_sdl.dirty)
        return;
    g_sdl.dirty = 0;
    SDL_UpdateTexture(g_sdl.tex, NULL, g_sdl.frame.px, g_sdl.frame.w * 4);
    SDL_RenderClear(g_sdl.ren);
    SDL_RenderCopy(g_sdl.ren, g_sdl.tex, NULL, NULL);
    SDL_RenderPresent(g_sdl.ren);
}

static int push_event(netrec_input_event_t *evs, int n, int max,
                      netrec_input_type_t type, int x, int y, netrec_key_t key)
{
    if (n >= max)
        return n;
    evs[n].type = type;
    evs[n].x = x;
    evs[n].y = y;
    evs[n].key = key;
    return n + 1;
}

static int sdl_poll_input(netrec_input_event_t *evs, int max_events)
{
    SDL_Event e;
    int n = 0;
    const int s = g_sdl.scale;

    while (n < max_events && SDL_PollEvent(&e)) {
        switch (e.type) {
        case SDL_QUIT:
            n = push_event(evs, n, max_events, NETREC_IN_KEY, 0, 0, NETREC_KEY_BACK);
            g_sdl.quit_sent = 1;
            break;
        case SDL_MOUSEBUTTONDOWN:
            if (e.button.button == SDL_BUTTON_LEFT) {
                g_sdl.mouse_down = 1;
                n = push_event(evs, n, max_events, NETREC_IN_TOUCH_DOWN,
                               e.button.x * s, e.button.y * s, NETREC_KEY_NONE);
            }
            break;
        case SDL_MOUSEBUTTONUP:
            if (e.button.button == SDL_BUTTON_LEFT) {
                g_sdl.mouse_down = 0;
                n = push_event(evs, n, max_events, NETREC_IN_TOUCH_UP,
                               e.button.x * s, e.button.y * s, NETREC_KEY_NONE);
            }
            break;
        case SDL_MOUSEMOTION:
            if (g_sdl.mouse_down)
                n = push_event(evs, n, max_events, NETREC_IN_TOUCH_MOVE,
                               e.motion.x * s, e.motion.y * s, NETREC_KEY_NONE);
            break;
        case SDL_KEYDOWN:
            switch (e.key.keysym.sym) {
            case SDLK_LEFT:
            case SDLK_UP:
                n = push_event(evs, n, max_events, NETREC_IN_KEY, 0, 0, NETREC_KEY_PREV);
                break;
            case SDLK_RIGHT:
            case SDLK_DOWN:
                n = push_event(evs, n, max_events, NETREC_IN_KEY, 0, 0, NETREC_KEY_NEXT);
                break;
            case SDLK_RETURN:
            case SDLK_KP_ENTER:
            case SDLK_SPACE:
                n = push_event(evs, n, max_events, NETREC_IN_KEY, 0, 0, NETREC_KEY_ENTER);
                break;
            case SDLK_ESCAPE:
                n = push_event(evs, n, max_events, NETREC_IN_KEY, 0, 0, NETREC_KEY_BACK);
                break;
            case SDLK_1: case SDLK_2: case SDLK_3: case SDLK_4: case SDLK_5: {
                netrec_key_t k = (netrec_key_t)(NETREC_KEY_SCREEN_1 +
                                               (e.key.keysym.sym - SDLK_1));
                n = push_event(evs, n, max_events, NETREC_IN_KEY, 0, 0, k);
                break;
            }
            default:
                break;
            }
            break;
        default:
            break;
        }
    }
    return n;
}

static int sdl_save_frame(const char *path)
{
    return netrec_frame_save_bmp(&g_sdl.frame, path);
}

static netrec_platform_t g_sdl_platform = {
    .name = "sdl",
    .width = 1080,
    .height = 1920,
    .init = sdl_init,
    .shutdown = sdl_shutdown,
    .display_flush = sdl_flush,
    .present = sdl_present,
    .poll_input = sdl_poll_input,
    .save_frame = sdl_save_frame,
    .msleep = sdl_msleep,
    .now_ms = sdl_now_ms,
    .priv = NULL,
};

const netrec_platform_t *platform_sdl(void)
{
    return &g_sdl_platform;
}
