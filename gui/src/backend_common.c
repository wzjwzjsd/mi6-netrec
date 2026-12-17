/*
 * backend_common.c — backend factory/dispatch shared by both implementations.
 */
#include "backend_internal.h"

#include <stdlib.h>
#include <string.h>

void backend_destroy(netrec_backend_t *b)
{
    if (!b)
        return;
    free(b->priv);
    free(b);
}

void backend_poll(netrec_backend_t *b, netrec_state_t *st)
{
    if (!b || !st)
        return;
    if (b->kind == BE_MOCK)
        backend_mock_poll(b, st);
    else
        backend_shell_poll(b, st);
}

int backend_action(netrec_backend_t *b, netrec_state_t *st,
                   netrec_action_t act, const char *arg)
{
    if (!b)
        return -1;
    if (b->kind == BE_MOCK)
        return backend_mock_action(b, st, act, arg);
    return backend_shell_action(b, st, act, arg);
}

int backend_quiescent(netrec_backend_t *b)
{
    if (!b)
        return 1;
    if (b->kind == BE_MOCK)
        return 1;
    return backend_shell_quiescent(b);
}
