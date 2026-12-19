#ifndef NETREC_APP_H
#define NETREC_APP_H

#include "http.h"

typedef struct {
    int port;
    const char *root;
    const char *ctl;
    const char *log_path;
    int log_fd;
} web_cfg_t;

void app_log(const web_cfg_t *cfg, const char *fmt, ...)
#if defined(__GNUC__)
    __attribute__((format(printf, 2, 3)))
#endif
    ;

int api_handle(const web_cfg_t *cfg, http_req_t *req, http_res_t *res);

#endif
