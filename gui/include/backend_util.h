/*
 * backend_util.h — internal helpers shared by the shell backend / main.
 */
#ifndef NETREC_BACKEND_UTIL_H
#define NETREC_BACKEND_UTIL_H

#include <stddef.h>
#include <stdint.h>

/* netrec_cmd_capture() result codes (R22):
 *   0..255        child exit status (WEXITSTATUS) / 128+signal when killed
 *   NETREC_CMD_ERR       -1  usage / fork / pipe / wait error (no child ran)
 *   NETREC_CMD_TIMEOUT   -2  wall-clock timeout hit and child was SIGKILLed
 *   NETREC_CMD_OVERFLOW  -3  output did not fit in the buffer; child killed
 * Callers must treat any non-zero return as failure (the old code returned 0
 * even when the child exited non-zero or was killed for overflow). */
#define NETREC_CMD_ERR       (-1)
#define NETREC_CMD_TIMEOUT   (-2)
#define NETREC_CMD_OVERFLOW  (-3)

/** Run argv and capture stdout (stderr discarded) into out; timeout_ms=0 waits
 *  forever.  Returns the child's exit status (>= 0) or one of the negative
 *  NETREC_CMD_* error codes above.  `out` always holds whatever was read and
 *  is NUL-terminated. */
int netrec_cmd_capture(const char *const argv[], char *out, size_t outsz,
                       int timeout_ms);

/** Run argv detached in the background (double fork); returns 0 if spawned. */
int netrec_cmd_spawn(const char *const argv[]);

/** Start argv asynchronously (single fork, child in its own session) with
 *  stdout redirected to out_path (stderr -> /dev/null), optionally exporting
 *  NETREC_RUN=run_dir in the child.  Returns 0 and stores the pid in *pid_out;
 *  the caller must reap it with netrec_cmd_poll() or kill it.  This is how the
 *  shell backend talks to netrec-ctl.sh without ever blocking the UI. */
int netrec_cmd_start(const char *const argv[], const char *out_path,
                     const char *run_dir, int *pid_out);

/** Non-blocking reap: 1 = finished (*exit_code valid), 0 = still running,
 *  -1 = no such child / already reaped. */
int netrec_cmd_poll(int pid, int *exit_code);

/** SIGKILL + reap a child started by netrec_cmd_start (safe if it finished). */
void netrec_cmd_kill(int pid);

/** Parse "key=value" lines; returns number of parsed pairs.  Keys/values are
 *  passed NUL-terminated but point into a scratch copy. */
int netrec_parse_kv(const char *text,
                    int (*cb)(const char *key, const char *val, void *ud),
                    void *ud);

/** Read a whole file into buf (NUL-terminated).  Returns bytes read or -1. */
long netrec_read_file(const char *path, char *buf, size_t bufsz);

/** Keep only the last max_lines lines of text in out (in place copy). */
void netrec_tail_lines(char *text, int max_lines);

/** Safe string copy that always NUL-terminates; self-copy is a no-op that
 *  only guarantees termination (R22 P2). */
void netrec_strcpy(char *dst, size_t dstsz, const char *src);

/** Format bytes as a short human string: "39.7 MB". */
void netrec_fmt_size(uint64_t bytes, char *out, size_t outsz);

/** Format speed: "18.4 MB/s". */
void netrec_fmt_speed(double bps, char *out, size_t outsz);

/** Monotonic milliseconds. */
uint32_t netrec_now_ms(void);

#endif /* NETREC_BACKEND_UTIL_H */
