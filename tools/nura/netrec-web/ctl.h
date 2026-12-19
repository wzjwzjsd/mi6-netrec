#ifndef NETREC_CTL_H
#define NETREC_CTL_H

#include <stddef.h>
#include <sys/types.h>

typedef struct {
    char *out;
    size_t out_len;
    char *err;
    size_t err_len;
    int exit_code;
    int timed_out;
    int spawn_error;
} ctl_result_t;

void ctl_result_free(ctl_result_t *r);

/* Run ctl command (args[0] is the subcommand, NULL terminated). Captures
 * stdout/stderr. Returns 0 if child was spawned and waited, -1 if spawn failed. */
int ctl_run(const char *ctl_path, const char *const *args, int timeout_ms, ctl_result_t *res);

/* Spawn a ctl command with stdout connected to a pipe. stderr is connected to
 * stderr_fd if >= 0, otherwise /dev/null. Returns 0 on success. */
int ctl_spawn_stream(const char *ctl_path, const char *const *args, int stderr_fd,
                     pid_t *pid_out, int *out_fd);

/* Wait for a child with timeout; returns 0 if exited (exit_code set), -1 on timeout. */
int ctl_wait_exit(pid_t pid, int timeout_ms, int *exit_code);

/* Terminate child (SIGTERM, then SIGKILL after grace_ms) and reap it. */
void ctl_terminate_wait(pid_t pid, int grace_ms, int *exit_code);

typedef struct {
    char key[48];
    char val[512];
} ctl_kv_t;

typedef struct {
    ctl_kv_t kv[80];
    int n;
} ctl_kv_map_t;

void ctl_kv_parse(const char *out, size_t len, ctl_kv_map_t *m);
const char *ctl_kv_get(const ctl_kv_map_t *m, const char *key);
long long ctl_kv_get_ll(const ctl_kv_map_t *m, const char *key, long long def);
int ctl_kv_bool(const ctl_kv_map_t *m, const char *key);

#endif
