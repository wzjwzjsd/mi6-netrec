/*
 * platform.c — platform backend dispatcher.
 */
#include "platform.h"
#include <string.h>

const netrec_platform_t *platform_sdl(void);
const netrec_platform_t *platform_dummy(void);
const netrec_platform_t *platform_fbdev(void);

const netrec_platform_t *platform_get(const char *name)
{
    if (!name || !*name || strcmp(name, "auto") == 0) {
#if defined(NETREC_PLATFORM_FBDEV) && defined(NETREC_TARGET_DEVICE)
        return platform_fbdev();
#elif defined(NETREC_PLATFORM_SDL)
        return platform_sdl();
#elif defined(NETREC_PLATFORM_DUMMY)
        return platform_dummy();
#else
        return NULL;
#endif
    }
    if (strcmp(name, "sdl") == 0) {
#ifdef NETREC_PLATFORM_SDL
        return platform_sdl();
#else
        return NULL;
#endif
    }
    if (strcmp(name, "dummy") == 0) {
#ifdef NETREC_PLATFORM_DUMMY
        return platform_dummy();
#else
        return NULL;
#endif
    }
    if (strcmp(name, "fbdev") == 0) {
#ifdef NETREC_PLATFORM_FBDEV
        return platform_fbdev();
#else
        return NULL;
#endif
    }
    return NULL;
}
