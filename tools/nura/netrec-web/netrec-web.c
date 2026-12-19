#include "app.h"
#include "ctl.h"
#include "http.h"
#include "json.h"
#include "session.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define MAX_CONN 64
#define CONN_STACK_SIZE (512 * 1024)

static web_cfg_t g_cfg;
static volatile sig_atomic_t g_stop = 0;
static int g_listen_fd = -1;
static pthread_mutex_t g_log_mu = PTHREAD_MUTEX_INITIALIZER;

static pthread_mutex_t g_conn_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_conn_cv;
static int g_active_conns = 0;
static int g_conn_fds[MAX_CONN];

void app_log(const web_cfg_t *cfg, const char *fmt, ...) {
    char msg[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    char ts[32];
    time_t now = time(NULL);
    struct tm tmv;
    localtime_r(&now, &tmv);
    strftime(ts, sizeof(ts), "%Y-%m-%d %H:%M:%S", &tmv);
    char line[1200];
    int n = snprintf(line, sizeof(line), "%s %s\n", ts, msg);
    if (n < 0) return;
    if ((size_t)n >= sizeof(line)) n = (int)sizeof(line) - 1;
    pthread_mutex_lock(&g_log_mu);
    int fd = cfg ? cfg->log_fd : -1;
    if (fd >= 0) {
        size_t off = 0;
        while (off < (size_t)n) {
            ssize_t w = write(fd, line + off, (size_t)n - off);
            if (w < 0) {
                if (errno == EINTR) continue;
                break;
            }
            off += (size_t)w;
        }
    } else {
        size_t off = 0;
        while (off < (size_t)n) {
            ssize_t w = write(STDERR_FILENO, line + off, (size_t)n - off);
            if (w < 0) {
                if (errno == EINTR) continue;
                break;
            }
            off += (size_t)w;
        }
    }
    pthread_mutex_unlock(&g_log_mu);
}

static void on_signal(int sig) {
    (void)sig;
    g_stop = 1;
    if (g_listen_fd >= 0) {
        close(g_listen_fd);
        g_listen_fd = -1;
    }
}

/* ------------------------------------------------------------------------- */
/* static file serving                                                       */

static void mime_for_static(const char *path, char *out, size_t cap) {
    const char *dot = strrchr(path, '.');
    if (!dot) {
        snprintf(out, cap, "application/octet-stream");
        return;
    }
    if (strcmp(dot, ".html") == 0 || strcmp(dot, ".htm") == 0)
        snprintf(out, cap, "text/html; charset=utf-8");
    else if (strcmp(dot, ".css") == 0)
        snprintf(out, cap, "text/css; charset=utf-8");
    else if (strcmp(dot, ".js") == 0)
        snprintf(out, cap, "application/javascript; charset=utf-8");
    else if (strcmp(dot, ".json") == 0)
        snprintf(out, cap, "application/json; charset=utf-8");
    else if (strcmp(dot, ".svg") == 0)
        snprintf(out, cap, "image/svg+xml");
    else if (strcmp(dot, ".png") == 0)
        snprintf(out, cap, "image/png");
    else if (strcmp(dot, ".jpg") == 0 || strcmp(dot, ".jpeg") == 0)
        snprintf(out, cap, "image/jpeg");
    else if (strcmp(dot, ".ico") == 0)
        snprintf(out, cap, "image/x-icon");
    else if (strcmp(dot, ".txt") == 0 || strcmp(dot, ".log") == 0)
        snprintf(out, cap, "text/plain; charset=utf-8");
    else if (strcmp(dot, ".woff2") == 0)
        snprintf(out, cap, "font/woff2");
    else if (strcmp(dot, ".woff") == 0)
        snprintf(out, cap, "font/woff");
    else
        snprintf(out, cap, "application/octet-stream");
}

static int static_public_path(const char *path) {
    if (strcmp(path, "/login") == 0 || strcmp(path, "/login/") == 0 ||
        strcmp(path, "/login.html") == 0 || strcmp(path, "/favicon.ico") == 0)
        return 1;
    if (strncmp(path, "/assets/", 8) == 0) return 1;
    return 0;
}

static int req_has_session(const http_req_t *req) {
    char sid[128];
    if (!http_get_cookie(req, "netrec_session", sid, sizeof(sid))) return 0;
    return session_validate(sid);
}

static int open_static_file(const char *root, const char *rel, char *resolved,
                            size_t resolved_cap, struct stat *st) {
    char path[4096];
    int n = snprintf(path, sizeof(path), "%s/%s", root, rel);
    if (n <= 0 || (size_t)n >= sizeof(path)) return -1;
    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return -1;
    if (fstat(fd, st) < 0) {
        close(fd);
        return -1;
    }
    if (S_ISDIR(st->st_mode)) {
        close(fd);
        char idx[4096];
        n = snprintf(idx, sizeof(idx), "%s/%s/index.html", root, rel);
        if (n <= 0 || (size_t)n >= sizeof(idx)) return -1;
        fd = open(idx, O_RDONLY | O_NOFOLLOW);
        if (fd < 0) return -1;
        if (fstat(fd, st) < 0) {
            close(fd);
            return -1;
        }
        if (!S_ISREG(st->st_mode)) {
            close(fd);
            return -1;
        }
        snprintf(resolved, resolved_cap, "%s", idx);
        return fd;
    }
    if (!S_ISREG(st->st_mode)) {
        close(fd);
        return -1;
    }
    snprintf(resolved, resolved_cap, "%s", path);
    return fd;
}

static void handle_static(const web_cfg_t *cfg, http_req_t *req, http_res_t *res) {
    int is_get = strcmp(req->method, "GET") == 0;
    int is_head = strcmp(req->method, "HEAD") == 0;
    if (!is_get && !is_head) {
        http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return;
    }
    int pub = static_public_path(req->path);
    if (!pub && !req_has_session(req)) {
        http_send_redirect(res, "/login");
        return;
    }
    char rel[HTTP_MAX_PATH];
    if (strcmp(req->path, "/") == 0) {
        snprintf(rel, sizeof(rel), "index.html");
    } else if (strcmp(req->path, "/login") == 0 || strcmp(req->path, "/login/") == 0) {
        snprintf(rel, sizeof(rel), "login.html");
    } else {
        const char *p = req->path;
        while (*p == '/') p++;
        snprintf(rel, sizeof(rel), "%s", p);
    }
    for (char *q = rel; *q; q++) {
        if (*q == '\\') {
            http_send_error(res, 400, "bad-request", "路径不合法");
            return;
        }
    }
    size_t rl = strlen(rel);
    if (rl == 0) snprintf(rel, sizeof(rel), "index.html");
    else if (rel[rl - 1] == '/') strncat(rel, "index.html", sizeof(rel) - rl - 1);
    char resolved[4096];
    struct stat st;
    int fd = open_static_file(cfg->root, rel, resolved, sizeof(resolved), &st);
    if (fd < 0 && strcmp(rel, "index.html") == 0) {
        fd = open_static_file(cfg->root, "dashboard.html", resolved, sizeof(resolved), &st);
    }
    if (fd < 0 && strchr(rel, '.') == NULL) {
        char alt[HTTP_MAX_PATH + 8];
        snprintf(alt, sizeof(alt), "%s.html", rel);
        fd = open_static_file(cfg->root, alt, resolved, sizeof(resolved), &st);
    }
    if (fd < 0) {
        http_send_error(res, 404, "not-found", "页面不存在");
        return;
    }
    char ctype[128];
    mime_for_static(resolved, ctype, sizeof(ctype));
    http_send_headers(res, 200, ctype, (long long)st.st_size, "no-cache", NULL);
    if (res->head_only || res->failed) {
        close(fd);
        return;
    }
    char buf[65536];
    for (;;) {
        ssize_t n = read(fd, buf, sizeof(buf));
        if (n < 0) {
            if (errno == EINTR) continue;
            res->failed = 1;
            break;
        }
        if (n == 0) break;
        if (http_write_all(res->fd, buf, (size_t)n) < 0) {
            res->failed = 1;
            break;
        }
    }
    close(fd);
}

/* ------------------------------------------------------------------------- */
/* connection handling                                                       */

typedef struct {
    int fd;
    char remote[64];
    const web_cfg_t *cfg;
} conn_ctx_t;

static int conn_register(int fd) {
    pthread_mutex_lock(&g_conn_mu);
    if (g_active_conns >= MAX_CONN) {
        pthread_mutex_unlock(&g_conn_mu);
        return 0;
    }
    int slot = -1;
    for (int i = 0; i < MAX_CONN; i++) {
        if (g_conn_fds[i] == -1) {
            slot = i;
            break;
        }
    }
    if (slot < 0) {
        pthread_mutex_unlock(&g_conn_mu);
        return 0;
    }
    g_conn_fds[slot] = fd;
    g_active_conns++;
    pthread_mutex_unlock(&g_conn_mu);
    return 1;
}

static void conn_unregister(int fd) {
    pthread_mutex_lock(&g_conn_mu);
    for (int i = 0; i < MAX_CONN; i++) {
        if (g_conn_fds[i] == fd) g_conn_fds[i] = -1;
    }
    if (g_active_conns > 0) g_active_conns--;
    pthread_cond_broadcast(&g_conn_cv);
    pthread_mutex_unlock(&g_conn_mu);
}

static void *conn_thread(void *arg) {
    conn_ctx_t *ctx = (conn_ctx_t *)arg;
    int fd = ctx->fd;
    const web_cfg_t *cfg = ctx->cfg;
    char remote[64];
    snprintf(remote, sizeof(remote), "%s", ctx->remote);
    free(ctx);

    http_req_t *req = calloc(1, sizeof(*req));
    if (!req) {
        close(fd);
        conn_unregister(fd);
        return NULL;
    }
    http_res_t res;
    http_res_init(&res, fd, 0);
    int rc = http_read_request(fd, req, 15000);
    snprintf(req->remote, sizeof(req->remote), "%s", remote);
    if (rc == HTTP_REQ_OK) {
        res.head_only = (strcmp(req->method, "HEAD") == 0);
        if (req->origin[0] && !http_origin_same_as_host(req)) {
            http_send_error(&res, 403, "forbidden", "跨站请求被拒绝");
        } else if (strcmp(req->path, "/api") == 0 || strncmp(req->path, "/api/", 5) == 0) {
            api_handle(cfg, req, &res);
        } else {
            handle_static(cfg, req, &res);
        }
        app_log(cfg, "%s %s %s -> %d", remote, req->method, req->path,
                res.status ? res.status : 0);
    } else if (rc == HTTP_REQ_BAD || rc == HTTP_REQ_TOO_LARGE) {
        http_send_error(&res, 400, "bad-request", "请求格式错误");
        app_log(cfg, "%s bad-request -> 400", remote);
    } else {
        app_log(cfg, "%s connection closed", remote);
    }
    close(fd);
    conn_unregister(fd);
    free(req);
    return NULL;
}

static int parse_port(const char *s, int *out) {
    if (!s || !*s) return -1;
    char *end = NULL;
    long v = strtol(s, &end, 10);
    if (!end || *end != '\0' || v < 1 || v > 65535) return -1;
    *out = (int)v;
    return 0;
}

static void usage(const char *prog) {
    fprintf(stderr,
            "usage: %s [--port N] [--root DIR] [--ctl PATH] [--log PATH]\n"
            "env: NETREC_WEB_PORT, NETREC_WEB_ROOT, NETREC_CTL, NETREC_WEB_LOG\n",
            prog);
}

int main(int argc, char **argv) {
    int port = 8080;
    const char *root = "/usr/share/netrec-web";
    const char *ctl = "/usr/share/netrec/netrec-ctl.sh";
    const char *log_path = "/tmp/netrec-web.log";
    const char *env;
    if ((env = getenv("NETREC_WEB_PORT")) && *env) {
        if (parse_port(env, &port) < 0) {
            fprintf(stderr, "netrec-web: invalid NETREC_WEB_PORT\n");
            return 2;
        }
    }
    if ((env = getenv("NETREC_WEB_ROOT")) && *env) root = env;
    if ((env = getenv("NETREC_CTL")) && *env) ctl = env;
    if ((env = getenv("NETREC_WEB_LOG")) && *env) log_path = env;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-h") == 0) {
            usage(argv[0]);
            return 0;
        } else if (strcmp(argv[i], "--port") == 0 && i + 1 < argc) {
            if (parse_port(argv[++i], &port) < 0) {
                fprintf(stderr, "netrec-web: invalid port\n");
                return 2;
            }
        } else if (strncmp(argv[i], "--port=", 7) == 0) {
            if (parse_port(argv[i] + 7, &port) < 0) {
                fprintf(stderr, "netrec-web: invalid port\n");
                return 2;
            }
        } else if (strcmp(argv[i], "--root") == 0 && i + 1 < argc) {
            root = argv[++i];
        } else if (strncmp(argv[i], "--root=", 7) == 0) {
            root = argv[i] + 7;
        } else if (strcmp(argv[i], "--ctl") == 0 && i + 1 < argc) {
            ctl = argv[++i];
        } else if (strncmp(argv[i], "--ctl=", 6) == 0) {
            ctl = argv[i] + 6;
        } else if (strcmp(argv[i], "--log") == 0 && i + 1 < argc) {
            log_path = argv[++i];
        } else if (strncmp(argv[i], "--log=", 6) == 0) {
            log_path = argv[i] + 6;
        } else {
            fprintf(stderr, "netrec-web: unknown option %s\n", argv[i]);
            usage(argv[0]);
            return 2;
        }
    }

    g_cfg.port = port;
    g_cfg.root = root;
    g_cfg.ctl = ctl;
    g_cfg.log_path = log_path;
    g_cfg.log_fd = open(log_path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (g_cfg.log_fd < 0) {
        fprintf(stderr, "netrec-web: cannot open log %s: %s\n", log_path, strerror(errno));
    }
    if (!getenv("NETREC_LOCK_OWNER") || !*getenv("NETREC_LOCK_OWNER")) {
        setenv("NETREC_LOCK_OWNER", "web", 1);
    }
    for (int i = 0; i < MAX_CONN; i++) g_conn_fds[i] = -1;
    pthread_cond_init(&g_conn_cv, NULL);
    session_init();
    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_signal;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);

    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    if (lfd < 0) {
        app_log(&g_cfg, "socket failed: %s", strerror(errno));
        return 1;
    }
    int one = 1;
    setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons((uint16_t)port);
    if (bind(lfd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        app_log(&g_cfg, "bind 0.0.0.0:%d failed: %s", port, strerror(errno));
        fprintf(stderr, "netrec-web: bind 0.0.0.0:%d failed: %s\n", port, strerror(errno));
        close(lfd);
        return 1;
    }
    if (listen(lfd, 64) < 0) {
        app_log(&g_cfg, "listen failed: %s", strerror(errno));
        close(lfd);
        return 1;
    }
    g_listen_fd = lfd;
    app_log(&g_cfg, "started port=%d root=%s ctl=%s", port, root, ctl);
    fprintf(stderr, "netrec-web listening on 0.0.0.0:%d\n", port);

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_attr_setstacksize(&attr, CONN_STACK_SIZE);

    while (!g_stop) {
        struct sockaddr_in peer;
        socklen_t plen = sizeof(peer);
        int cfd = accept(lfd, (struct sockaddr *)&peer, &plen);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            if (g_stop || g_listen_fd < 0) break;
            if (errno == EBADF || errno == EINVAL) break;
            struct timespec ts = {0, 20 * 1000 * 1000};
            nanosleep(&ts, NULL);
            continue;
        }
        struct timeval tv;
        tv.tv_sec = 30;
        tv.tv_usec = 0;
        setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
        if (!conn_register(cfd)) {
            const char *msg = "HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\nContent-Length: 0\r\n\r\n";
            http_write_all(cfd, msg, strlen(msg));
            close(cfd);
            continue;
        }
        conn_ctx_t *ctx = calloc(1, sizeof(*ctx));
        if (!ctx) {
            close(cfd);
            conn_unregister(cfd);
            continue;
        }
        ctx->fd = cfd;
        ctx->cfg = &g_cfg;
        inet_ntop(AF_INET, &peer.sin_addr, ctx->remote, sizeof(ctx->remote));
        pthread_t tid;
        if (pthread_create(&tid, &attr, conn_thread, ctx) != 0) {
            free(ctx);
            close(cfd);
            conn_unregister(cfd);
        }
    }
    pthread_attr_destroy(&attr);
    app_log(&g_cfg, "shutting down");
    pthread_mutex_lock(&g_conn_mu);
    for (int i = 0; i < MAX_CONN; i++) {
        if (g_conn_fds[i] >= 0) shutdown(g_conn_fds[i], SHUT_RDWR);
    }
    struct timespec deadline;
    clock_gettime(CLOCK_REALTIME, &deadline);
    deadline.tv_sec += 3;
    while (g_active_conns > 0) {
        if (pthread_cond_timedwait(&g_conn_cv, &g_conn_mu, &deadline) == ETIMEDOUT) break;
    }
    pthread_mutex_unlock(&g_conn_mu);
    if (g_cfg.log_fd >= 0) close(g_cfg.log_fd);
    return 0;
}
