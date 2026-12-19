#include "http.h"
#include "json.h"

#include <ctype.h>
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static void strip_crlf(char *s) {
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == '\r' || s[n - 1] == '\n')) s[--n] = '\0';
}

static int ascii_casecmp_n(const char *a, const char *b, size_t n) {
    for (size_t i = 0; i < n; i++) {
        unsigned char ca = (unsigned char)a[i];
        unsigned char cb = (unsigned char)b[i];
        if (ca >= 'A' && ca <= 'Z') ca = (unsigned char)(ca - 'A' + 'a');
        if (cb >= 'A' && cb <= 'Z') cb = (unsigned char)(cb - 'A' + 'a');
        if (ca != cb) return (int)ca - (int)cb;
    }
    return 0;
}

static int ascii_casecmp(const char *a, const char *b) {
    size_t la = strlen(a), lb = strlen(b);
    if (la != lb) return (int)la - (int)lb;
    return ascii_casecmp_n(a, b, la);
}

static int hexv(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static int url_decode(const char *in, size_t inlen, char *out, size_t cap, int plus_space) {
    size_t o = 0;
    for (size_t i = 0; i < inlen; i++) {
        char c = in[i];
        if (c == '%' ) {
            if (i + 2 >= inlen) return -1;
            int h1 = hexv(in[i + 1]);
            int h2 = hexv(in[i + 2]);
            if (h1 < 0 || h2 < 0) return -1;
            unsigned char v = (unsigned char)((h1 << 4) | h2);
            if (v == 0) return -1;
            if (o + 1 >= cap) return -1;
            out[o++] = (char)v;
            i += 2;
        } else if (c == '+' && plus_space) {
            if (o + 1 >= cap) return -1;
            out[o++] = ' ';
        } else {
            if (o + 1 >= cap) return -1;
            out[o++] = c;
        }
    }
    out[o] = '\0';
    return 0;
}

static int path_is_safe(const char *path) {
    if (path[0] != '/') return 0;
    for (const unsigned char *p = (const unsigned char *)path; *p; p++) {
        if (*p < 0x20 || *p == 0x7f || *p == '\\') return 0;
    }
    const char *p = path;
    while (*p) {
        while (*p == '/') p++;
        if (!*p) break;
        const char *seg = p;
        while (*p && *p != '/') p++;
        size_t n = (size_t)(p - seg);
        if (n == 2 && seg[0] == '.' && seg[1] == '.') return 0;
    }
    return 1;
}

static const unsigned char *find_header_end(const unsigned char *buf, size_t len, size_t *end_len) {
    for (size_t i = 0; i + 3 < len; i++) {
        if (buf[i] == '\r' && buf[i + 1] == '\n' && buf[i + 2] == '\r' && buf[i + 3] == '\n') {
            *end_len = i + 4;
            return buf + i;
        }
    }
    for (size_t i = 0; i + 1 < len; i++) {
        if (buf[i] == '\n' && buf[i + 1] == '\n') {
            *end_len = i + 2;
            return buf + i;
        }
    }
    return NULL;
}

int http_read_request(int fd, http_req_t *req, int timeout_ms) {
    memset(req, 0, sizeof(*req));
    req->fd = fd;
    req->content_length = 0;
    /* Read until end of headers. */
    size_t hdr_end_len = 0;
    int found = 0;
    for (;;) {
        size_t need = sizeof(req->buf) - req->buf_len;
        if (need == 0) return HTTP_REQ_TOO_LARGE;
        /* poll first so a slow idle client times out cleanly */
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, timeout_ms);
        if (pr < 0) {
            if (errno == EINTR) continue;
            return HTTP_REQ_EOF;
        }
        if (pr == 0) return HTTP_REQ_EOF;
        if (pfd.revents & (POLLERR | POLLNVAL)) return HTTP_REQ_EOF;
        ssize_t n = recv(fd, req->buf + req->buf_len, need, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return HTTP_REQ_EOF;
        }
        if (n == 0) {
            return req->buf_len == 0 ? HTTP_REQ_EOF : HTTP_REQ_BAD;
        }
        req->buf_len += (size_t)n;
        if (find_header_end(req->buf, req->buf_len, &hdr_end_len)) {
            found = 1;
            break;
        }
        if (req->buf_len >= 32768) return HTTP_REQ_TOO_LARGE;
    }
    if (!found) return HTTP_REQ_BAD;
    if (hdr_end_len > 32768) return HTTP_REQ_TOO_LARGE;

    char *hdr = malloc(hdr_end_len + 1);
    if (!hdr) return HTTP_REQ_EOF;
    memcpy(hdr, req->buf, hdr_end_len);
    hdr[hdr_end_len] = '\0';

    /* Leave remaining bytes (body) at the start of req->buf. */
    size_t leftover = req->buf_len - hdr_end_len;
    if (leftover > 0) memmove(req->buf, req->buf + hdr_end_len, leftover);
    req->buf_len = leftover;
    req->buf_pos = 0;

    int ret = HTTP_REQ_BAD;
    char *save = NULL;
    char *line = strtok_r(hdr, "\n", &save);
    if (!line) goto done;
    strip_crlf(line);
    /* Request line: METHOD SP TARGET SP VERSION */
    {
        char *sp1 = strchr(line, ' ');
        if (!sp1) goto done;
        *sp1 = '\0';
        char *target = sp1 + 1;
        char *sp2 = strchr(target, ' ');
        if (!sp2) goto done;
        *sp2 = '\0';
        char *ver = sp2 + 1;
        if (strchr(ver, ' ')) goto done;
        size_t mlen = strlen(line);
        if (mlen == 0 || mlen >= sizeof(req->method)) goto done;
        for (size_t i = 0; i < mlen; i++) {
            char c = line[i];
            if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '-' || c == '_')) goto done;
        }
        strcpy(req->method, line);
        if (strcmp(ver, "HTTP/1.1") != 0 && strcmp(ver, "HTTP/1.0") != 0) goto done;
        strncpy(req->version, ver, sizeof(req->version) - 1);
        if (!target || target[0] != '/') goto done;
        char *q = strchr(target, '?');
        size_t raw_path_len;
        if (q) {
            raw_path_len = (size_t)(q - target);
            if (strlen(q + 1) >= sizeof(req->query)) goto done;
            strcpy(req->query, q + 1);
        } else {
            raw_path_len = strlen(target);
        }
        if (raw_path_len == 0 || raw_path_len > 2048) goto done;
        if (url_decode(target, raw_path_len, req->path, sizeof(req->path), 0) < 0) goto done;
        if (!path_is_safe(req->path)) goto done;
    }

    int hdr_count = 0;
    while ((line = strtok_r(NULL, "\n", &save)) != NULL) {
        strip_crlf(line);
        if (line[0] == '\0') break;
        if (++hdr_count > 64) goto done;
        if ((line[0] == ' ' || line[0] == '\t')) goto done;
        char *colon = strchr(line, ':');
        if (!colon) goto done;
        *colon = '\0';
        char *name = line;
        char *val = colon + 1;
        while (*val == ' ' || *val == '\t') val++;
        size_t vlen = strlen(val);
        while (vlen > 0 && (val[vlen - 1] == ' ' || val[vlen - 1] == '\t')) val[--vlen] = '\0';
        /* reject control characters in header names/values */
        for (const unsigned char *p = (const unsigned char *)val; *p; p++) {
            if (*p < 0x20 && *p != '\t') goto done;
        }
        if (ascii_casecmp(name, "Host") == 0) {
            if (vlen == 0 || vlen >= sizeof(req->host)) goto done;
            strcpy(req->host, val);
        } else if (ascii_casecmp(name, "Origin") == 0) {
            if (vlen >= sizeof(req->origin)) goto done;
            strcpy(req->origin, val);
        } else if (ascii_casecmp(name, "Cookie") == 0) {
            size_t cur = strlen(req->cookie);
            size_t add = strlen(val);
            if (cur + add + 2 >= sizeof(req->cookie)) goto done;
            if (cur > 0) {
                req->cookie[cur++] = ';';
                req->cookie[cur++] = ' ';
            }
            memcpy(req->cookie + cur, val, add + 1);
        } else if (ascii_casecmp(name, "Content-Length") == 0) {
            if (vlen == 0) goto done;
            long long cl = 0;
            for (size_t i = 0; i < vlen; i++) {
                if (val[i] < '0' || val[i] > '9') goto done;
                if (cl > (1LL << 40)) goto done;
                cl = cl * 10 + (val[i] - '0');
            }
            req->has_content_length = 1;
            req->content_length = cl;
        } else if (ascii_casecmp(name, "Transfer-Encoding") == 0) {
            if (strstr(val, "chunked") || strstr(val, "Chunked")) req->chunked = 1;
        } else if (ascii_casecmp(name, "Expect") == 0) {
            if (vlen < sizeof(req->expect)) strcpy(req->expect, val);
            if (strstr(val, "100-continue")) req->expect_continue = 1;
        } else if (ascii_casecmp(name, "Accept") == 0) {
            if (vlen < sizeof(req->accept)) strcpy(req->accept, val);
        } else if (ascii_casecmp(name, "Content-Type") == 0) {
            if (vlen < sizeof(req->content_type)) strcpy(req->content_type, val);
        }
    }

    if (strcmp(req->version, "HTTP/1.1") == 0 && req->host[0] == '\0') goto done;
    ret = HTTP_REQ_OK;

done:
    free(hdr);
    return ret;
}

int http_recv_body(http_req_t *req, void *buf, size_t cap) {
    if (cap == 0) return 0;
    if (req->buf_pos < req->buf_len) {
        size_t avail = req->buf_len - req->buf_pos;
        size_t take = avail < cap ? avail : cap;
        memcpy(buf, req->buf + req->buf_pos, take);
        req->buf_pos += take;
        return (int)take;
    }
    for (;;) {
        ssize_t n = recv(req->fd, buf, cap, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return 0;
        return (int)n;
    }
}

int http_read_body_all(http_req_t *req, char **out, size_t *out_len, size_t max) {
    *out = NULL;
    *out_len = 0;
    if (req->chunked) return -4;
    if (!req->has_content_length) {
        if (req->buf_len > req->buf_pos) {
            *out = malloc(1);
            if (!*out) return -1;
            (*out)[0] = '\0';
            return 0;
        }
        *out = malloc(1);
        if (!*out) return -1;
        (*out)[0] = '\0';
        return 0;
    }
    if (req->content_length < 0) return -2;
    if ((unsigned long long)req->content_length > (unsigned long long)max) return -2;
    size_t len = (size_t)req->content_length;
    char *buf = malloc(len + 1);
    if (!buf) return -1;
    size_t got = 0;
    while (got < len) {
        int n = http_recv_body(req, buf + got, len - got);
        if (n < 0) {
            free(buf);
            return -1;
        }
        if (n == 0) {
            free(buf);
            return -1;
        }
        got += (size_t)n;
    }
    buf[len] = '\0';
    *out = buf;
    *out_len = len;
    return 0;
}

int http_query_get(const char *query, const char *key, char *out, size_t cap) {
    if (!query || !*query) return 0;
    size_t klen = strlen(key);
    const char *p = query;
    while (*p) {
        const char *amp = strchr(p, '&');
        size_t pair_len = amp ? (size_t)(amp - p) : strlen(p);
        const char *eq = memchr(p, '=', pair_len);
        size_t this_klen = eq ? (size_t)(eq - p) : pair_len;
        if (this_klen == klen && memcmp(p, key, klen) == 0) {
            const char *v = eq ? eq + 1 : "";
            size_t vlen = eq ? pair_len - this_klen - 1 : 0;
            if (url_decode(v, vlen, out, cap, 1) < 0) return -1;
            return 1;
        }
        if (!amp) break;
        p = amp + 1;
    }
    return 0;
}

int http_get_cookie(const http_req_t *req, const char *name, char *out, size_t cap) {
    if (!req->cookie[0]) return 0;
    size_t nlen = strlen(name);
    const char *p = req->cookie;
    while (*p) {
        while (*p == ' ' || *p == '\t' || *p == ';') p++;
        if (!*p) break;
        const char *semi = strchr(p, ';');
        size_t plen = semi ? (size_t)(semi - p) : strlen(p);
        while (plen > 0 && (p[plen - 1] == ' ' || p[plen - 1] == '\t')) plen--;
        const char *eq = memchr(p, '=', plen);
        if (eq) {
            size_t klen = (size_t)(eq - p);
            if (klen == nlen && memcmp(p, name, nlen) == 0) {
                size_t vlen = plen - klen - 1;
                if (vlen + 1 > cap) return 0;
                memcpy(out, eq + 1, vlen);
                out[vlen] = '\0';
                return 1;
            }
        }
        if (!semi) break;
        p = semi + 1;
    }
    return 0;
}

static void lower_copy(char *dst, size_t cap, const char *src, size_t n) {
    size_t i = 0;
    for (; i < n && i + 1 < cap; i++) {
        unsigned char c = (unsigned char)src[i];
        if (c >= 'A' && c <= 'Z') c = (unsigned char)(c - 'A' + 'a');
        dst[i] = (char)c;
    }
    dst[i] = '\0';
}

int http_origin_same_as_host(const http_req_t *req) {
    if (!req->origin[0]) return 1;
    const char *origin = req->origin;
    const char *p;
    int https = 0;
    if (strncmp(origin, "http://", 7) == 0) {
        p = origin + 7;
    } else if (strncmp(origin, "https://", 8) == 0) {
        https = 1;
        p = origin + 8;
    } else {
        return 0;
    }
    const char *slash = strchr(p, '/');
    size_t oa_len = slash ? (size_t)(slash - p) : strlen(p);
    if (oa_len == 0 || oa_len >= 256) return 0;
    char oa[256];
    lower_copy(oa, sizeof(oa), p, oa_len);
    char host[256];
    lower_copy(host, sizeof(host), req->host, strlen(req->host));
    if (strcmp(oa, host) == 0) return 1;
    /* allow default port omission in one side */
    const char *def_port = https ? ":443" : ":80";
    size_t dlen = strlen(def_port);
    size_t hlen = strlen(host);
    if (hlen > dlen && strcmp(host + hlen - dlen, def_port) == 0) {
        host[hlen - dlen] = '\0';
        if (strcmp(oa, host) == 0) return 1;
    }
    size_t olen = strlen(oa);
    if (olen > dlen && strcmp(oa + olen - dlen, def_port) == 0) {
        oa[olen - dlen] = '\0';
        if (strcmp(oa, host) == 0) return 1;
    }
    return 0;
}

int http_write_all(int fd, const void *buf, size_t len) {
    const unsigned char *p = (const unsigned char *)buf;
    size_t off = 0;
    while (off < len) {
        ssize_t n;
#ifdef MSG_NOSIGNAL
        n = send(fd, p + off, len - off, MSG_NOSIGNAL);
#else
        n = send(fd, p + off, len - off, 0);
#endif
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return -1;
        off += (size_t)n;
    }
    return 0;
}

void http_res_init(http_res_t *res, int fd, int head_only) {
    memset(res, 0, sizeof(*res));
    res->fd = fd;
    res->head_only = head_only;
}

static const char *status_text(int status) {
    switch (status) {
        case 200: return "OK";
        case 302: return "Found";
        case 400: return "Bad Request";
        case 401: return "Unauthorized";
        case 403: return "Forbidden";
        case 404: return "Not Found";
        case 405: return "Method Not Allowed";
        case 409: return "Conflict";
        case 423: return "Locked";
        case 429: return "Too Many Requests";
        case 500: return "Internal Server Error";
        case 503: return "Service Unavailable";
        default: return "Error";
    }
}

void http_send_headers(http_res_t *res, int status, const char *content_type,
                       long long content_length, const char *cache_control,
                       const char *extra_headers) {
    if (res->headers_sent) return;
    jbuf_t b;
    jbuf_init(&b);
    jbuf_appendf(&b, "HTTP/1.1 %d %s\r\n", status, status_text(status));
    if (content_type && *content_type) {
        jbuf_appendf(&b, "Content-Type: %s\r\n", content_type);
    }
    jbuf_appendf(&b, "Content-Length: %lld\r\n", content_length);
    jbuf_appendf(&b, "Connection: close\r\n");
    jbuf_appendf(&b, "Cache-Control: %s\r\n",
                 (cache_control && *cache_control) ? cache_control : "no-store");
    jbuf_append(&b, "X-Content-Type-Options: nosniff\r\n");
    jbuf_append(&b, "Referrer-Policy: no-referrer\r\n");
    if (extra_headers && *extra_headers) jbuf_append(&b, extra_headers);
    jbuf_append(&b, "\r\n");
    res->status = status;
    res->log_status = status;
    res->headers_sent = 1;
    if (http_write_all(res->fd, b.data, b.len) < 0) res->failed = 1;
    jbuf_free(&b);
}

void http_send_json(http_res_t *res, int status, const char *body, size_t len,
                    const char *extra_headers) {
    http_send_headers(res, status, "application/json; charset=utf-8", (long long)len,
                      "no-store", extra_headers);
    if (!res->head_only && len > 0 && !res->failed) {
        if (http_write_all(res->fd, body, len) < 0) res->failed = 1;
    }
}

void http_send_json_str(http_res_t *res, int status, const char *body,
                        const char *extra_headers) {
    http_send_json(res, status, body, body ? strlen(body) : 0, extra_headers);
}

void http_send_error_ex(http_res_t *res, int status, const char *error,
                        const char *message, const char *lock_json,
                        const char *extra_json, const char *extra_headers) {
    jbuf_t b;
    jbuf_init(&b);
    jbuf_append(&b, "{\"ok\":false,\"error\":");
    jbuf_append_escaped(&b, error ? error : "error");
    jbuf_append(&b, ",\"message\":");
    jbuf_append_escaped(&b, message ? message : "");
    if (extra_json && *extra_json) {
        jbuf_append(&b, ",");
        jbuf_append(&b, extra_json);
    }
    if (lock_json && *lock_json) {
        jbuf_append(&b, ",\"lock\":");
        jbuf_append(&b, lock_json);
    }
    jbuf_append(&b, "}");
    http_send_json(res, status, b.data ? b.data : "{}", b.len, extra_headers);
    jbuf_free(&b);
}

void http_send_error(http_res_t *res, int status, const char *error,
                     const char *message) {
    http_send_error_ex(res, status, error, message, NULL, NULL, NULL);
}

void http_send_text(http_res_t *res, int status, const char *content_type,
                    const char *body, size_t len, const char *extra_headers) {
    http_send_headers(res, status, content_type, (long long)len, "no-store", extra_headers);
    if (!res->head_only && len > 0 && !res->failed) {
        if (http_write_all(res->fd, body, len) < 0) res->failed = 1;
    }
}

void http_send_redirect(http_res_t *res, const char *location) {
    char extra[512];
    snprintf(extra, sizeof(extra), "Location: %s\r\n", location);
    http_send_headers(res, 302, "text/plain; charset=utf-8", 0, "no-store", extra);
}
