#include "ctl.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

static long long now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (long long)ts.tv_sec * 1000LL + ts.tv_nsec / 1000000LL;
}

static void set_nonblock(int fd) {
    int fl = fcntl(fd, F_GETFL, 0);
    if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
}

static void set_cloexec(int fd) {
    int fl = fcntl(fd, F_GETFD, 0);
    if (fl >= 0) fcntl(fd, F_SETFD, fl | FD_CLOEXEC);
}

void ctl_result_free(ctl_result_t *r) {
    if (!r) return;
    free(r->out);
    free(r->err);
    memset(r, 0, sizeof(*r));
}

static char **build_argv(const char *ctl_path, const char *const *args, size_t *count_out) {
    size_t n = 0;
    while (args && args[n]) n++;
    char **argv = calloc(n + 2, sizeof(char *));
    if (!argv) return NULL;
    argv[0] = strdup(ctl_path);
    if (!argv[0]) {
        free(argv);
        return NULL;
    }
    for (size_t i = 0; i < n; i++) {
        argv[i + 1] = strdup(args[i]);
        if (!argv[i + 1]) {
            for (size_t j = 0; j <= i; j++) free(argv[j]);
            free(argv);
            return NULL;
        }
    }
    argv[n + 1] = NULL;
    if (count_out) *count_out = n + 1;
    return argv;
}

static void free_argv(char **argv) {
    if (!argv) return;
    for (size_t i = 0; argv[i]; i++) free(argv[i]);
    free(argv);
}

static int spawn_common(const char *ctl_path, char **argv, int out_w, int err_w,
                        int close_fd1, int close_fd2, pid_t *pid_out) {
    posix_spawn_file_actions_t fa;
    posix_spawnattr_t attr;
    int rc;
    if (posix_spawn_file_actions_init(&fa) != 0) return -1;
    if (posix_spawnattr_init(&attr) != 0) {
        posix_spawn_file_actions_destroy(&fa);
        return -1;
    }
    sigset_t defs;
    sigemptyset(&defs);
    sigaddset(&defs, SIGPIPE);
    sigaddset(&defs, SIGTERM);
    sigaddset(&defs, SIGINT);
    sigaddset(&defs, SIGHUP);
    sigaddset(&defs, SIGCHLD);
    posix_spawnattr_setsigdefault(&attr, &defs);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSIGDEF);

    if (out_w >= 0) {
        posix_spawn_file_actions_adddup2(&fa, out_w, STDOUT_FILENO);
        if (out_w != STDOUT_FILENO) posix_spawn_file_actions_addclose(&fa, out_w);
    }
    if (err_w >= 0) {
        posix_spawn_file_actions_adddup2(&fa, err_w, STDERR_FILENO);
        if (err_w != STDERR_FILENO) posix_spawn_file_actions_addclose(&fa, err_w);
    } else {
        posix_spawn_file_actions_addopen(&fa, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    }
    if (close_fd1 >= 0) posix_spawn_file_actions_addclose(&fa, close_fd1);
    if (close_fd2 >= 0 && close_fd2 != close_fd1)
        posix_spawn_file_actions_addclose(&fa, close_fd2);

    if (strchr(ctl_path, '/')) {
        rc = posix_spawn(pid_out, ctl_path, &fa, &attr, argv, environ);
    } else {
        rc = posix_spawnp(pid_out, ctl_path, &fa, &attr, argv, environ);
    }
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&attr);
    if (rc != 0) {
        errno = rc;
        return -1;
    }
    return 0;
}

static void append_capture(char **buf, size_t *len, size_t *cap, const char *data,
                           size_t n, size_t limit) {
    if (*len + n + 1 > limit) {
        if (*len + 1 >= limit) return;
        n = limit - *len - 1;
    }
    if (*len + n + 1 > *cap) {
        size_t ncap = *cap ? *cap : 4096;
        while (ncap < *len + n + 1) ncap *= 2;
        if (ncap > limit) ncap = limit;
        char *p = realloc(*buf, ncap);
        if (!p) return;
        *buf = p;
        *cap = ncap;
    }
    memcpy(*buf + *len, data, n);
    *len += n;
    (*buf)[*len] = '\0';
}

int ctl_run(const char *ctl_path, const char *const *args, int timeout_ms, ctl_result_t *res) {
    memset(res, 0, sizeof(*res));
    res->exit_code = -1;
    int out_pipe[2] = {-1, -1}, err_pipe[2] = {-1, -1};
    if (pipe(out_pipe) < 0) {
        res->spawn_error = errno;
        return -1;
    }
    if (pipe(err_pipe) < 0) {
        res->spawn_error = errno;
        close(out_pipe[0]);
        close(out_pipe[1]);
        return -1;
    }
    set_cloexec(out_pipe[0]);
    set_cloexec(err_pipe[0]);
    set_cloexec(out_pipe[1]);
    set_cloexec(err_pipe[1]);
    char **argv = build_argv(ctl_path, args, NULL);
    if (!argv) {
        res->spawn_error = ENOMEM;
        close(out_pipe[0]); close(out_pipe[1]);
        close(err_pipe[0]); close(err_pipe[1]);
        return -1;
    }
    pid_t pid = -1;
    int rc = spawn_common(ctl_path, argv, out_pipe[1], err_pipe[1],
                          out_pipe[0], err_pipe[0], &pid);
    free_argv(argv);
    if (rc < 0) {
        res->spawn_error = errno;
        close(out_pipe[0]); close(out_pipe[1]);
        close(err_pipe[0]); close(err_pipe[1]);
        return -1;
    }
    close(out_pipe[1]);
    close(err_pipe[1]);
    set_nonblock(out_pipe[0]);
    set_nonblock(err_pipe[0]);
    int out_open = 1, err_open = 1;
    size_t out_cap = 0, err_cap = 0;
    const size_t OUT_LIMIT = 16u * 1024u * 1024u;
    const size_t ERR_LIMIT = 256u * 1024u;
    long long deadline = now_ms() + (timeout_ms > 0 ? timeout_ms : 10000);
    while (out_open || err_open) {
        long long remain = deadline - now_ms();
        if (remain <= 0) {
            res->timed_out = 1;
            break;
        }
        struct pollfd pfds[2];
        int idx_out = -1, nf = 0;
        if (out_open) {
            pfds[nf].fd = out_pipe[0];
            pfds[nf].events = POLLIN;
            pfds[nf].revents = 0;
            idx_out = nf++;
        }
        if (err_open) {
            pfds[nf].fd = err_pipe[0];
            pfds[nf].events = POLLIN;
            pfds[nf].revents = 0;
            nf++;
        }
        int pr = poll(pfds, (nfds_t)nf, (int)remain);
        if (pr < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (pr == 0) {
            res->timed_out = 1;
            break;
        }
        for (int k = 0; k < nf; k++) {
            if (pfds[k].revents == 0) continue;
            int is_out = (k == idx_out);
            int fd = pfds[k].fd;
            for (;;) {
                char tmp[8192];
                ssize_t n = read(fd, tmp, sizeof(tmp));
                if (n > 0) {
                    if (is_out) append_capture(&res->out, &res->out_len, &out_cap, tmp, (size_t)n, OUT_LIMIT);
                    else append_capture(&res->err, &res->err_len, &err_cap, tmp, (size_t)n, ERR_LIMIT);
                } else if (n == 0) {
                    if (is_out) { close(out_pipe[0]); out_pipe[0] = -1; out_open = 0; }
                    else { close(err_pipe[0]); err_pipe[0] = -1; err_open = 0; }
                    break;
                } else {
                    if (errno == EINTR) continue;
                    if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                    if (is_out) { close(out_pipe[0]); out_pipe[0] = -1; out_open = 0; }
                    else { close(err_pipe[0]); err_pipe[0] = -1; err_open = 0; }
                    break;
                }
            }
        }
    }
    if (out_pipe[0] >= 0) close(out_pipe[0]);
    if (err_pipe[0] >= 0) close(err_pipe[0]);
    if (!res->out) {
        res->out = malloc(1);
        if (res->out) res->out[0] = '\0';
    }
    if (!res->err) {
        res->err = malloc(1);
        if (res->err) res->err[0] = '\0';
    }

    int status = 0;
    for (;;) {
        pid_t w = waitpid(pid, &status, WNOHANG);
        if (w == pid) break;
        if (w < 0) {
            if (errno == EINTR) continue;
            status = 0;
            break;
        }
        if (res->timed_out || now_ms() >= deadline) {
            res->timed_out = 1;
            kill(pid, SIGKILL);
            while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
            break;
        }
        struct timespec ts = {0, 10 * 1000 * 1000};
        nanosleep(&ts, NULL);
    }
    if (res->timed_out) {
        res->exit_code = -1;
    } else if (WIFEXITED(status)) {
        res->exit_code = WEXITSTATUS(status);
    } else if (WIFSIGNALED(status)) {
        res->exit_code = 128 + WTERMSIG(status);
    } else {
        res->exit_code = -1;
    }
    return 0;
}

int ctl_spawn_stream(const char *ctl_path, const char *const *args, int stderr_fd,
                     pid_t *pid_out, int *out_fd) {
    int out_pipe[2];
    if (pipe(out_pipe) < 0) return -1;
    set_cloexec(out_pipe[0]);
    set_cloexec(out_pipe[1]);
    char **argv = build_argv(ctl_path, args, NULL);
    if (!argv) {
        close(out_pipe[0]);
        close(out_pipe[1]);
        return -1;
    }
    pid_t pid = -1;
    int rc = spawn_common(ctl_path, argv, out_pipe[1], stderr_fd, out_pipe[0], -1, &pid);
    int saved = errno;
    free_argv(argv);
    if (rc < 0) {
        close(out_pipe[0]);
        close(out_pipe[1]);
        errno = saved;
        return -1;
    }
    close(out_pipe[1]);
    set_nonblock(out_pipe[0]);
    *pid_out = pid;
    *out_fd = out_pipe[0];
    return 0;
}

int ctl_wait_exit(pid_t pid, int timeout_ms, int *exit_code) {
    long long deadline = now_ms() + (timeout_ms > 0 ? timeout_ms : 1000);
    for (;;) {
        int status = 0;
        pid_t w = waitpid(pid, &status, WNOHANG);
        if (w == pid) {
            if (WIFEXITED(status)) *exit_code = WEXITSTATUS(status);
            else if (WIFSIGNALED(status)) *exit_code = 128 + WTERMSIG(status);
            else *exit_code = -1;
            return 0;
        }
        if (w < 0) {
            if (errno == EINTR) continue;
            *exit_code = -1;
            return 0;
        }
        if (now_ms() >= deadline) return -1;
        struct timespec ts = {0, 10 * 1000 * 1000};
        nanosleep(&ts, NULL);
    }
}

void ctl_terminate_wait(pid_t pid, int grace_ms, int *exit_code) {
    int code = -1;
    if (ctl_wait_exit(pid, 0, &code) == 0) {
        if (exit_code) *exit_code = code;
        return;
    }
    kill(pid, SIGTERM);
    if (ctl_wait_exit(pid, grace_ms, &code) == 0) {
        if (exit_code) *exit_code = code;
        return;
    }
    kill(pid, SIGKILL);
    while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) {}
    if (exit_code) *exit_code = -1;
}

void ctl_kv_parse(const char *out, size_t len, ctl_kv_map_t *m) {
    memset(m, 0, sizeof(*m));
    if (!out) return;
    size_t pos = 0;
    while (pos < len) {
        size_t end = pos;
        while (end < len && out[end] != '\n') end++;
        size_t line_len = end - pos;
        if (line_len > 0 && out[pos + line_len - 1] == '\r') line_len--;
        if (line_len > 0) {
            char line[2048];
            size_t copy = line_len < sizeof(line) - 1 ? line_len : sizeof(line) - 1;
            memcpy(line, out + pos, copy);
            line[copy] = '\0';
            char *eq = strchr(line, '=');
            if (eq && eq != line) {
                *eq = '\0';
                char *key = line;
                char *val = eq + 1;
                if (!strchr(key, '|') && strlen(key) < sizeof(m->kv[0].key)) {
                    int found = -1;
                    for (int i = 0; i < m->n; i++) {
                        if (strcmp(m->kv[i].key, key) == 0) {
                            found = i;
                            break;
                        }
                    }
                    if (found < 0 && m->n < (int)(sizeof(m->kv) / sizeof(m->kv[0]))) {
                        found = m->n++;
                    }
                    if (found >= 0) {
                        strcpy(m->kv[found].key, key);
                        size_t vl = strlen(val);
                        if (vl >= sizeof(m->kv[found].val)) vl = sizeof(m->kv[found].val) - 1;
                        memcpy(m->kv[found].val, val, vl);
                        m->kv[found].val[vl] = '\0';
                    }
                }
            }
        }
        pos = end + 1;
    }
}

const char *ctl_kv_get(const ctl_kv_map_t *m, const char *key) {
    for (int i = 0; i < m->n; i++) {
        if (strcmp(m->kv[i].key, key) == 0) return m->kv[i].val;
    }
    return NULL;
}

long long ctl_kv_get_ll(const ctl_kv_map_t *m, const char *key, long long def) {
    const char *v = ctl_kv_get(m, key);
    if (!v || !*v) return def;
    char *end = NULL;
    long long x = strtoll(v, &end, 10);
    if (!end || *end != '\0') return def;
    return x;
}

int ctl_kv_bool(const ctl_kv_map_t *m, const char *key) {
    const char *v = ctl_kv_get(m, key);
    if (!v) return 0;
    return strcmp(v, "1") == 0 || strcmp(v, "true") == 0 || strcmp(v, "yes") == 0;
}
