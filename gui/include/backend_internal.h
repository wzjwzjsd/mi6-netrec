/*
 * backend_internal.h — shared backend handle layout (not installed).
 */
#ifndef NETREC_BACKEND_INTERNAL_H
#define NETREC_BACKEND_INTERNAL_H

#include <stdint.h>
#include "netrec.h"

typedef enum {
    BE_MOCK = 0,
    BE_SHELL = 1
} backend_kind_t;

struct netrec_backend {
    backend_kind_t kind;
    void          *priv;       /* implementation private data */
    char           ctl[NETREC_PATH_LEN];  /* netrec-ctl.sh path (shell)   */
    char           images_dir[160];       /* override (empty = from ctl)  */
    uint32_t       last_status_ms;
    uint32_t       last_images_ms;
    uint32_t       last_flash_ms;
    uint32_t       last_log_ms;
};

/* mock implementation */
void backend_mock_init(netrec_backend_t *b, netrec_state_t *st);
void backend_mock_poll(netrec_backend_t *b, netrec_state_t *st);
int  backend_mock_action(netrec_backend_t *b, netrec_state_t *st,
                         netrec_action_t act, const char *arg);

/* shell implementation */
void backend_shell_init(netrec_backend_t *b, netrec_state_t *st);
void backend_shell_poll(netrec_backend_t *b, netrec_state_t *st);
int  backend_shell_action(netrec_backend_t *b, netrec_state_t *st,
                          netrec_action_t act, const char *arg);
int  backend_shell_quiescent(netrec_backend_t *b);

#endif /* NETREC_BACKEND_INTERNAL_H */
