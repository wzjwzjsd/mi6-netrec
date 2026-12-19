#ifndef NETREC_SESSION_H
#define NETREC_SESSION_H

#include <stddef.h>
#include <time.h>

#define SESSION_IDLE_SECONDS 1800
#define SESSION_MAX_FAILS 5
#define SESSION_COOLDOWN_SECONDS 30

void session_init(void);
int session_create(char *id_out, size_t cap);
int session_validate(const char *id);
void session_destroy(const char *id);
int session_remaining(const char *id);

/* Returns 1 when key is cooling down; sets retry_after. */
int rate_check(const char *key, int *retry_after);
/* Record a failed attempt. Sets remaining and locked/retry_after. */
void rate_fail(const char *key, int *remaining, int *locked, int *retry_after);
void rate_reset(const char *key);

void random_hex(char *out, size_t bytes);

#endif
