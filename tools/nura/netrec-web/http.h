#ifndef NETREC_HTTP_H
#define NETREC_HTTP_H

#include <stddef.h>

#define HTTP_MAX_PATH 2048
#define HTTP_MAX_QUERY 4096
#define HTTP_MAX_HDR_BUF 65536

typedef struct {
    int fd;
    char method[16];
    char path[HTTP_MAX_PATH];
    char query[HTTP_MAX_QUERY];
    char version[16];
    char host[256];
    char origin[512];
    char cookie[4096];
    char accept[128];
    char content_type[128];
    char expect[64];
    int has_content_length;
    long long content_length;
    int chunked;
    int expect_continue;
    unsigned char buf[HTTP_MAX_HDR_BUF];
    size_t buf_len;
    size_t buf_pos;
    char remote[64];
} http_req_t;

typedef struct {
    int fd;
    int status;
    int headers_sent;
    int head_only;
    int failed;
    int log_status;
} http_res_t;

/* Return codes for http_read_request. */
#define HTTP_REQ_OK 0
#define HTTP_REQ_EOF (-1)
#define HTTP_REQ_BAD (-2)
#define HTTP_REQ_TOO_LARGE (-3)

int http_read_request(int fd, http_req_t *req, int timeout_ms);
int http_recv_body(http_req_t *req, void *buf, size_t cap);
int http_read_body_all(http_req_t *req, char **out, size_t *out_len, size_t max);
int http_query_get(const char *query, const char *key, char *out, size_t cap);
int http_get_cookie(const http_req_t *req, const char *name, char *out, size_t cap);
int http_origin_same_as_host(const http_req_t *req);

int http_write_all(int fd, const void *buf, size_t len);
void http_res_init(http_res_t *res, int fd, int head_only);
void http_send_headers(http_res_t *res, int status, const char *content_type,
                       long long content_length, const char *cache_control,
                       const char *extra_headers);
void http_send_json(http_res_t *res, int status, const char *body, size_t len,
                    const char *extra_headers);
void http_send_json_str(http_res_t *res, int status, const char *body,
                        const char *extra_headers);
void http_send_error(http_res_t *res, int status, const char *error,
                     const char *message);
void http_send_error_ex(http_res_t *res, int status, const char *error,
                        const char *message, const char *lock_json,
                        const char *extra_json, const char *extra_headers);
void http_send_text(http_res_t *res, int status, const char *content_type,
                    const char *body, size_t len, const char *extra_headers);
void http_send_redirect(http_res_t *res, const char *location);

#endif
