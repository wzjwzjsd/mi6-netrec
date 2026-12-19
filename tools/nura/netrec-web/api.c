#include "app.h"
#include "ctl.h"
#include "json.h"
#include "md5.h"
#include "session.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <time.h>
#include <unistd.h>

static long long mem_available_bytes(void);
static long long fs_free_bytes(const char *path);
static long long ram_free_for(const ctl_kv_map_t *st);

/* ------------------------------------------------------------------------- */
/* small helpers                                                             */

static int token_like(const char *s) {
    if (!s || !*s) return 0;
    size_t n = strlen(s);
    if (n > 64) return 0;
    for (size_t i = 0; i < n; i++) {
        char c = s[i];
        if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-')) return 0;
    }
    return 1;
}

static const char *token_msg(const char *token) {
    if (!token) return "操作失败";
    if (strcmp(token, "lock-busy") == 0) return "设备当前有操作进行中，请稍候";
    if (strcmp(token, "confirm-required") == 0) return "该操作需要二次确认";
    if (strcmp(token, "danger-ack-required") == 0) return "写入或恢复 system 分区需要额外危险确认";
    if (strcmp(token, "exists") == 0) return "同名文件已存在，需要确认覆盖";
    if (strcmp(token, "no-space") == 0) return "设备存储空间不足";
    if (strcmp(token, "no-memory") == 0) return "设备可用内存不足，无法临时保存该镜像";
    if (strcmp(token, "stream-only") == 0) return "system 分区较大，只能直接保存到电脑";
    if (strcmp(token, "bad-target") == 0) return "不支持的目标分区";
    if (strcmp(token, "bad-name") == 0) return "文件名称不合法";
    if (strcmp(token, "bad-bootimg") == 0) return "镜像格式校验失败";
    if (strcmp(token, "too-large") == 0) return "文件大小超过目标分区容量";
    if (strcmp(token, "empty") == 0) return "文件为空";
    if (strcmp(token, "not-found") == 0) return "文件不存在";
    if (strcmp(token, "no-partition") == 0) return "目标分区设备不存在或容量未知";
    if (strcmp(token, "md5-failed") == 0) return "无法计算或读取文件校验值";
    if (strcmp(token, "io-error") == 0) return "设备存储读写失败";
    if (strcmp(token, "verify-failed") == 0) return "写入后核对不一致";
    if (strcmp(token, "bad-token") == 0) return "流式备份令牌无效、已使用或已过期";
    if (strcmp(token, "token-expired") == 0) return "流式备份令牌已过期";
    if (strcmp(token, "client-abort") == 0) return "客户端已断开";
    if (strcmp(token, "bad-request") == 0) return "请求参数不合法";
    if (strcmp(token, "bad-mode") == 0) return "不支持的操作模式";
    if (strcmp(token, "bad-dest") == 0) return "不支持的备份方式";
    if (strcmp(token, "lock-mismatch") == 0) return "操作锁状态不匹配";
    if (strcmp(token, "wifi-backend-missing") == 0) return "Wi-Fi 后台不可用";
    if (strcmp(token, "psk-required") == 0) return "该网络需要密码";
    if (strcmp(token, "bad-ssid") == 0) return "Wi-Fi 名称不合法";
    if (strcmp(token, "bad-psk") == 0) return "Wi-Fi 密码不合法";
    if (strcmp(token, "bad-security") == 0) return "不支持的加密方式";
    if (strcmp(token, "ssid-required") == 0) return "缺少 Wi-Fi 名称";
    if (strcmp(token, "no-wlan0") == 0) return "Wi-Fi 网卡不可用";
    if (strcmp(token, "misc-write-failed") == 0) return "写入启动控制信息失败";
    if (strcmp(token, "profile-write-failed") == 0) return "保存 Wi-Fi 配置失败";
    if (strcmp(token, "reboot-failed") == 0) return "重启执行失败";
    if (strcmp(token, "snapshot-failed") == 0) return "写入前快照失败";
    if (strcmp(token, "scan-timeout") == 0) return "Wi-Fi 扫描超时";
    if (strcmp(token, "scan-tool-missing") == 0) return "缺少 Wi-Fi 扫描工具";
    return "操作失败";
}

static int token_http_status(const char *token) {
    if (!token) return 500;
    if (strcmp(token, "lock-busy") == 0) return 423;
    if (strcmp(token, "not-found") == 0) return 404;
    if (strcmp(token, "exists") == 0) return 409;
    if (strcmp(token, "no-space") == 0) return 409;
    if (strcmp(token, "verify-failed") == 0) return 409;
    if (strcmp(token, "bad-token") == 0) return 409;
    if (strcmp(token, "token-expired") == 0) return 409;
    if (strcmp(token, "io-error") == 0) return 500;
    if (strcmp(token, "md5-failed") == 0) return 500;
    if (strcmp(token, "snapshot-failed") == 0) return 500;
    if (strcmp(token, "misc-write-failed") == 0) return 500;
    if (strcmp(token, "profile-write-failed") == 0) return 500;
    if (strcmp(token, "reboot-failed") == 0) return 500;
    if (strcmp(token, "wifi-backend-missing") == 0) return 500;
    if (strcmp(token, "scan-tool-missing") == 0) return 500;
    if (strcmp(token, "scan-timeout") == 0) return 500;
    if (strcmp(token, "no-partition") == 0) return 500;
    if (strcmp(token, "ctl-failed") == 0) return 500;
    return 400;
}

static int ci_contains(const char *hay, const char *needle) {
    if (!hay || !needle || !*needle) return 0;
    size_t nl = strlen(needle);
    for (const char *p = hay; *p; p++) {
        size_t i = 0;
        while (i < nl && p[i]) {
            unsigned char a = (unsigned char)p[i];
            unsigned char b = (unsigned char)needle[i];
            if (a >= 'A' && a <= 'Z') a = (unsigned char)(a - 'A' + 'a');
            if (b >= 'A' && b <= 'Z') b = (unsigned char)(b - 'A' + 'a');
            if (a != b) break;
            i++;
        }
        if (i == nl) return 1;
    }
    return 0;
}

static void sanitize_device(const char *in, char *out, size_t cap) {
    if (!in || !*in) {
        snprintf(out, cap, "Android 设备");
        return;
    }
    if (ci_contains(in, "xiaomi") || ci_contains(in, "sagit") ||
        ci_contains(in, "mi 6") || ci_contains(in, "mi6") ||
        strstr(in, "小米") != NULL) {
        snprintf(out, cap, "Android 设备");
        return;
    }
    snprintf(out, cap, "%s", in);
}

static void copy_field(char *dst, size_t cap, const char *src) {
    if (!dst || cap == 0) return;
    if (!src) src = "";
    size_t n = strnlen(src, cap - 1);
    memcpy(dst, src, n);
    dst[n] = '\0';
}

/* ------------------------------------------------------------------------- */
/* JSON builder helpers                                                      */

static void jb_kv_str(jbuf_t *b, int *first, const char *k, const char *v) {
    if (!*first) jbuf_append(b, ",");
    *first = 0;
    jbuf_append_escaped(b, k);
    jbuf_append(b, ":");
    jbuf_append_escaped(b, v ? v : "");
}

static void jb_kv_ll(jbuf_t *b, int *first, const char *k, long long v) {
    if (!*first) jbuf_append(b, ",");
    *first = 0;
    jbuf_append_escaped(b, k);
    jbuf_appendf(b, ":%lld", v);
}

static void jb_kv_bool(jbuf_t *b, int *first, const char *k, int v) {
    if (!*first) jbuf_append(b, ",");
    *first = 0;
    jbuf_append_escaped(b, k);
    jbuf_append(b, v ? ":true" : ":false");
}

static void jb_kv_raw(jbuf_t *b, int *first, const char *k, const char *raw) {
    if (!*first) jbuf_append(b, ",");
    *first = 0;
    jbuf_append_escaped(b, k);
    jbuf_append(b, ":");
    jbuf_append(b, raw ? raw : "null");
}

static void send_jbuf(http_res_t *res, int status, jbuf_t *b, const char *extra_headers) {
    http_send_json(res, status, b->data ? b->data : "{}", b->len, extra_headers);
}

/* ------------------------------------------------------------------------- */
/* lock helpers                                                              */

typedef struct {
    int busy;
    char state[32];
    char owner[16];
    char op[32];
    char opid[64];
    int percent;
    char message[256];
} lock_info_t;

static void build_lock_json(jbuf_t *b, const lock_info_t *li) {
    int f = 1;
    jbuf_append(b, "{");
    jb_kv_str(b, &f, "state", li->state[0] ? li->state : "busy");
    jb_kv_str(b, &f, "owner", li->owner);
    jb_kv_str(b, &f, "op", li->op);
    jb_kv_str(b, &f, "opid", li->opid);
    jb_kv_ll(b, &f, "percent", li->percent);
    jb_kv_str(b, &f, "message", li->message);
    jbuf_append(b, "}");
}

static void lock_to_json_str(const lock_info_t *li, char *out, size_t cap) {
    jbuf_t b;
    jbuf_init(&b);
    build_lock_json(&b, li);
    snprintf(out, cap, "%s", b.data ? b.data : "{}");
    jbuf_free(&b);
}

static void get_lock_info(const web_cfg_t *cfg, lock_info_t *li) {
    memset(li, 0, sizeof(*li));
    strcpy(li->state, "idle");
    ctl_result_t r;
    ctl_kv_map_t m;
    const char *args[] = {"lock-info", NULL};
    if (ctl_run(cfg->ctl, args, 5000, &r) < 0) {
        return;
    }
    ctl_kv_parse(r.out ? r.out : "", r.out_len, &m);
    ctl_result_free(&r);
    const char *st = ctl_kv_get(&m, "lock");
    copy_field(li->state, sizeof(li->state), st ? st : "idle");
    if (strcmp(li->state, "idle") == 0 || li->state[0] == '\0') {
        strcpy(li->state, "idle");
        li->busy = 0;
        return;
    }
    li->busy = 1;
    copy_field(li->owner, sizeof(li->owner), ctl_kv_get(&m, "owner"));
    copy_field(li->op, sizeof(li->op), ctl_kv_get(&m, "op"));
    copy_field(li->opid, sizeof(li->opid), ctl_kv_get(&m, "opid"));
    copy_field(li->message, sizeof(li->message), ctl_kv_get(&m, "message"));
    if (li->op[0] == '\0') copy_field(li->op, sizeof(li->op), li->state);
    li->percent = (int)ctl_kv_get_ll(&m, "percent", 0);
}

static void send_lock_error_li(http_res_t *res, const lock_info_t *li) {
    char lock_json[1024];
    lock_to_json_str(li, lock_json, sizeof(lock_json));
    const char *msg = li->message[0] ? li->message : token_msg("lock-busy");
    http_send_error_ex(res, 423, "lock-busy", msg, lock_json, NULL, NULL);
}

static void lock_from_ctl_map(const web_cfg_t *cfg, const ctl_kv_map_t *m, lock_info_t *li) {
    memset(li, 0, sizeof(*li));
    li->busy = 1;
    const char *st = ctl_kv_get(m, "lock");
    const char *op = ctl_kv_get(m, "op");
    const char *lo = ctl_kv_get(m, "lock_op");
    const char *ow = ctl_kv_get(m, "owner");
    const char *low = ctl_kv_get(m, "lock_owner");
    const char *opid = ctl_kv_get(m, "opid");
    const char *msg = ctl_kv_get(m, "message");
    copy_field(li->state, sizeof(li->state), (st && *st) ? st : ((op && *op) ? op : "busy"));
    copy_field(li->op, sizeof(li->op), (op && *op) ? op : ((lo && *lo) ? lo : li->state));
    copy_field(li->owner, sizeof(li->owner), (ow && *ow) ? ow : (low ? low : ""));
    copy_field(li->opid, sizeof(li->opid), opid ? opid : "");
    copy_field(li->message, sizeof(li->message), msg ? msg : "");
    long long p = ctl_kv_get_ll(m, "percent", -1);
    lock_info_t cur;
    get_lock_info(cfg, &cur);
    if (p < 0) p = (cur.busy ? cur.percent : 0);
    li->percent = (int)p;
    if (strcmp(li->state, "idle") == 0 || li->state[0] == '\0') {
        copy_field(li->state, sizeof(li->state), cur.busy ? cur.state : "busy");
    }
    if (!li->owner[0] && cur.busy) copy_field(li->owner, sizeof(li->owner), cur.owner);
    if ((!li->op[0] || strcmp(li->op, "idle") == 0) && cur.busy)
        copy_field(li->op, sizeof(li->op), cur.op);
    if (!li->opid[0] && cur.busy) copy_field(li->opid, sizeof(li->opid), cur.opid);
    if (!li->message[0]) {
        if (cur.busy && cur.message[0]) copy_field(li->message, sizeof(li->message), cur.message);
        else copy_field(li->message, sizeof(li->message), token_msg("lock-busy"));
    }
}

static int kv_is_lock_busy(const ctl_kv_map_t *m) {
    const char *e = ctl_kv_get(m, "error");
    return e && strcmp(e, "lock-busy") == 0;
}

static void send_lock_error_map(const web_cfg_t *cfg, http_res_t *res, const ctl_kv_map_t *m) {
    lock_info_t li;
    lock_from_ctl_map(cfg, m, &li);
    send_lock_error_li(res, &li);
}

static void send_token_error(http_res_t *res, const char *token, const char *message,
                             const char *extra_json) {
    const char *t = token_like(token) ? token : "bad-request";
    int status = token_http_status(t);
    const char *msg = (message && *message) ? message : token_msg(t);
    http_send_error_ex(res, status, t, msg, NULL, extra_json, NULL);
}

/* ------------------------------------------------------------------------- */
/* ctl command helper                                                        */

static int ctl_kv_cmd(const web_cfg_t *cfg, const char *const *args, int timeout_ms,
                      ctl_result_t *r, ctl_kv_map_t *kv) {
    memset(kv, 0, sizeof(*kv));
    memset(r, 0, sizeof(*r));
    if (ctl_run(cfg->ctl, args, timeout_ms, r) < 0) {
        return -100;
    }
    ctl_kv_parse(r->out ? r->out : "", r->out_len, kv);
    if (r->timed_out || r->exit_code != 0) {
        app_log(cfg, "ctl %s failed rc=%d timeout=%d", args[0] ? args[0] : "?",
                r->exit_code, r->timed_out);
    }
    return r->exit_code;
}

static int req_session(const http_req_t *req, char *sid, size_t cap) {
    if (!http_get_cookie(req, "netrec_session", sid, cap)) return 0;
    return session_validate(sid);
}

static int read_json_body(const web_cfg_t *cfg, http_req_t *req, http_res_t *res,
                          jobj_t *obj, char **buf_out) {
    (void)cfg;
    *buf_out = NULL;
    char *buf = NULL;
    size_t len = 0;
    int rc = http_read_body_all(req, &buf, &len, 256u * 1024u);
    if (rc == -4) {
        http_send_error(res, 400, "chunked-not-supported", "不支持分块传输编码，请提供 Content-Length");
        return -1;
    }
    if (rc == -2) {
        http_send_error(res, 400, "too-large", "请求体过大");
        return -1;
    }
    if (rc < 0) {
        http_send_error(res, 400, "bad-request", "无法读取请求体");
        return -1;
    }
    if (json_parse_object(buf ? buf : "", len, obj) < 0) {
        free(buf);
        http_send_error(res, 400, "bad-request", "JSON 格式错误");
        return -1;
    }
    *buf_out = buf;
    return 0;
}

/* ------------------------------------------------------------------------- */
/* session endpoints                                                         */

static int const_time_eq(const char *a, const char *b) {
    size_t la = strlen(a), lb = strlen(b);
    unsigned char diff = (unsigned char)(la != lb);
    size_t n = la < lb ? la : lb;
    for (size_t i = 0; i < n; i++) diff |= (unsigned char)(a[i] ^ b[i]);
    return diff == 0;
}

static void handle_session_post(const web_cfg_t *cfg, http_req_t *req, http_res_t *res) {
    jobj_t obj;
    char *buf = NULL;
    if (read_json_body(cfg, req, res, &obj, &buf) < 0) return;
    const char *pin = NULL;
    if (!json_get_str(&obj, "pin", &pin)) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 400, "bad-request", "缺少 pin");
        return;
    }
    int retry = 0;
    if (rate_check(req->remote, &retry)) {
        char extra[128];
        snprintf(extra, sizeof(extra), "\"remaining\":0,\"remaining_attempts\":0,\"retry_after\":%d", retry);
        char hdr[64];
        snprintf(hdr, sizeof(hdr), "Retry-After: %d\r\n", retry);
        http_send_error_ex(res, 429, "rate-limited", "尝试次数过多，请稍后再试", NULL, extra, hdr);
        json_object_free(&obj);
        free(buf);
        return;
    }
    ctl_result_t r;
    ctl_kv_map_t st;
    const char *args[] = {"status", NULL};
    int rc = ctl_kv_cmd(cfg, args, 10000, &r, &st);
    const char *code = (rc == 0) ? ctl_kv_get(&st, "SSH_CODE") : NULL;
    char code_copy[32];
    copy_field(code_copy, sizeof(code_copy), code);
    ctl_result_free(&r);
    if (!code_copy[0]) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 500, "pin-unavailable", "设备连接码暂不可用");
        return;
    }
    if (const_time_eq(pin, code_copy)) {
        char sid[128];
        if (!session_create(sid, sizeof(sid))) {
            json_object_free(&obj);
            free(buf);
            http_send_error(res, 500, "session-error", "无法创建会话");
            return;
        }
        rate_reset(req->remote);
        char cookie[512];
        snprintf(cookie, sizeof(cookie),
                 "Set-Cookie: netrec_session=%s; HttpOnly; SameSite=Strict; Path=/; Max-Age=%d\r\n",
                 sid, SESSION_IDLE_SECONDS);
        jbuf_t b;
        jbuf_init(&b);
        jbuf_append(&b, "{\"ok\":true,\"authenticated\":true,\"expires_in\":1800}");
        send_jbuf(res, 200, &b, cookie);
        jbuf_free(&b);
    } else {
        int remaining = 0, locked = 0, ra = 0;
        rate_fail(req->remote, &remaining, &locked, &ra);
        if (locked) {
            char extra[128];
            snprintf(extra, sizeof(extra), "\"remaining\":0,\"remaining_attempts\":0,\"retry_after\":%d", ra);
            char hdr[64];
            snprintf(hdr, sizeof(hdr), "Retry-After: %d\r\n", ra);
            http_send_error_ex(res, 429, "rate-limited", "尝试次数过多，请稍后再试", NULL, extra, hdr);
        } else {
            char extra[128];
            snprintf(extra, sizeof(extra), "\"remaining\":%d,\"remaining_attempts\":%d",
                     remaining, remaining);
            char msg[128];
            snprintf(msg, sizeof(msg), "连接码错误，剩余尝试 %d 次", remaining);
            http_send_error_ex(res, 401, "bad-pin", msg, NULL, extra, NULL);
        }
    }
    json_object_free(&obj);
    free(buf);
}

static void handle_session_get(http_req_t *req, http_res_t *res) {
    char sid[128];
    int ok = req_session(req, sid, sizeof(sid));
    jbuf_t b;
    jbuf_init(&b);
    if (ok) {
        int rem = session_remaining(sid);
        jbuf_appendf(&b, "{\"ok\":true,\"authenticated\":true,\"expires_in\":%d}", rem);
    } else {
        jbuf_append(&b, "{\"ok\":true,\"authenticated\":false}");
    }
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
}

static void handle_session_delete(http_req_t *req, http_res_t *res) {
    char sid[128];
    if (http_get_cookie(req, "netrec_session", sid, sizeof(sid))) {
        session_destroy(sid);
    }
    jbuf_t b;
    jbuf_init(&b);
    jbuf_append(&b, "{\"ok\":true}");
    const char *cookie = "Set-Cookie: netrec_session=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0\r\n";
    send_jbuf(res, 200, &b, cookie);
    jbuf_free(&b);
}

/* ------------------------------------------------------------------------- */
/* status / version                                                          */

static void append_flash_fields(jbuf_t *b, int *f, const ctl_kv_map_t *m) {
    const char *state = ctl_kv_get(m, "state");
    jb_kv_str(b, f, "state", (state && *state) ? state : "idle");
    jb_kv_ll(b, f, "percent", ctl_kv_get_ll(m, "percent", 0));
    jb_kv_ll(b, f, "written", ctl_kv_get_ll(m, "written", 0));
    jb_kv_ll(b, f, "total", ctl_kv_get_ll(m, "total", 0));
    jb_kv_ll(b, f, "speed", ctl_kv_get_ll(m, "speed", 0));
    jb_kv_str(b, f, "image", ctl_kv_get(m, "image"));
    jb_kv_str(b, f, "target", ctl_kv_get(m, "target"));
    jb_kv_bool(b, f, "dryrun", ctl_kv_bool(m, "dryrun"));
    jb_kv_str(b, f, "phase", ctl_kv_get(m, "phase"));
    jb_kv_str(b, f, "verify_md5", ctl_kv_get(m, "verify_md5"));
    jb_kv_str(b, f, "image_md5", ctl_kv_get(m, "image_md5"));
    jb_kv_str(b, f, "error", ctl_kv_get(m, "error"));
    jb_kv_str(b, f, "error_token", ctl_kv_get(m, "error_token"));
    jb_kv_str(b, f, "message", ctl_kv_get(m, "message"));
    jb_kv_str(b, f, "opid", ctl_kv_get(m, "opid"));
    jb_kv_str(b, f, "owner", ctl_kv_get(m, "owner"));
    jb_kv_bool(b, f, "simulated", ctl_kv_bool(m, "simulated"));
    jb_kv_str(b, f, "snapshot", ctl_kv_get(m, "snapshot"));
}

static void append_backup_fields(jbuf_t *b, int *f, const ctl_kv_map_t *m) {
    const char *state = ctl_kv_get(m, "state");
    if (!state || !*state) state = "idle";
    jb_kv_str(b, f, "state", state);
    jb_kv_ll(b, f, "percent", ctl_kv_get_ll(m, "percent", 0));
    jb_kv_ll(b, f, "written", ctl_kv_get_ll(m, "written", 0));
    jb_kv_ll(b, f, "total", ctl_kv_get_ll(m, "total", 0));
    jb_kv_ll(b, f, "speed", ctl_kv_get_ll(m, "speed", 0));
    jb_kv_str(b, f, "partition", ctl_kv_get(m, "partition"));
    jb_kv_str(b, f, "name", ctl_kv_get(m, "name"));
    jb_kv_str(b, f, "dest", ctl_kv_get(m, "dest"));
    jb_kv_str(b, f, "md5", ctl_kv_get(m, "md5"));
    jb_kv_str(b, f, "phase", ctl_kv_get(m, "phase"));
    jb_kv_str(b, f, "error", ctl_kv_get(m, "error"));
    jb_kv_str(b, f, "message", ctl_kv_get(m, "message"));
    jb_kv_str(b, f, "opid", ctl_kv_get(m, "opid"));
    jb_kv_str(b, f, "owner", ctl_kv_get(m, "owner"));
    jb_kv_ll(b, f, "expires_in", ctl_kv_get_ll(m, "expires_in", 0));
    jb_kv_str(b, f, "expires_at", ctl_kv_get(m, "expires_at"));
    jb_kv_str(b, f, "url", ctl_kv_get(m, "url"));
    if (strcmp(state, "offer") == 0) {
        const char *tok = ctl_kv_get(m, "token");
        if (tok && *tok) {
            char dl[256];
            snprintf(dl, sizeof(dl), "/api/backups/stream?token=%s", tok);
            jb_kv_str(b, f, "offer_token", tok);
            jb_kv_str(b, f, "download_url", dl);
        }
    }
}

static void append_restore_fields(jbuf_t *b, int *f, const ctl_kv_map_t *m) {
    const char *state = ctl_kv_get(m, "state");
    jb_kv_str(b, f, "state", (state && *state) ? state : "idle");
    jb_kv_ll(b, f, "percent", ctl_kv_get_ll(m, "percent", 0));
    jb_kv_ll(b, f, "written", ctl_kv_get_ll(m, "written", 0));
    jb_kv_ll(b, f, "total", ctl_kv_get_ll(m, "total", 0));
    jb_kv_ll(b, f, "speed", ctl_kv_get_ll(m, "speed", 0));
    jb_kv_str(b, f, "name", ctl_kv_get(m, "name"));
    jb_kv_str(b, f, "partition", ctl_kv_get(m, "partition"));
    jb_kv_str(b, f, "phase", ctl_kv_get(m, "phase"));
    jb_kv_str(b, f, "verify_md5", ctl_kv_get(m, "verify_md5"));
    jb_kv_str(b, f, "md5", ctl_kv_get(m, "md5"));
    jb_kv_str(b, f, "error", ctl_kv_get(m, "error"));
    jb_kv_str(b, f, "message", ctl_kv_get(m, "message"));
    jb_kv_str(b, f, "opid", ctl_kv_get(m, "opid"));
    jb_kv_str(b, f, "owner", ctl_kv_get(m, "owner"));
}

static void build_lock_object(jbuf_t *b, const lock_info_t *li) {
    int lf = 1;
    jbuf_append(b, "{\"state\":");
    jbuf_append_escaped(b, li->state[0] ? li->state : "idle");
    jbuf_append(b, ",\"owner\":");
    jbuf_append_escaped(b, li->owner);
    jbuf_append(b, ",\"op\":");
    jbuf_append_escaped(b, li->op);
    jbuf_append(b, ",\"opid\":");
    jbuf_append_escaped(b, li->opid);
    jbuf_appendf(b, ",\"percent\":%d", li->percent);
    jbuf_append(b, ",\"message\":");
    jbuf_append_escaped(b, li->message);
    jbuf_append(b, "}");
    (void)lf;
}

/* Free bytes on the filesystem holding path (0 if unavailable). */
static long long fs_free_bytes(const char *path) {
    struct statvfs vfs;
    if (!path || !*path) return 0;
    if (statvfs(path, &vfs) != 0) return 0;
    if (vfs.f_frsize == 0 || vfs.f_bavail == 0) return 0;
    return (long long)vfs.f_bavail * (long long)vfs.f_frsize;
}

/* Usable space for RAM-backed image uploads: the smaller of free physical RAM
 * and the capacity left on the /images RAM disk (tmpfs in the real image).
 * NETREC_ROOT is honoured for sandbox tests. */
static long long ram_free_for(const ctl_kv_map_t *st) {
    long long mem = mem_available_bytes();
    const char *dir = ctl_kv_get(st, "images_dir");
    if (!dir || !*dir) dir = "/images";
    char full[2300];
    const char *root = getenv("NETREC_ROOT");
    if (root && *root && dir[0] == '/') snprintf(full, sizeof(full), "%s%s", root, dir);
    else snprintf(full, sizeof(full), "%s", dir);
    long long disk = fs_free_bytes(full);
    if (disk > 0 && (mem <= 0 || disk < mem)) return disk;
    return mem;
}

static void handle_status(const web_cfg_t *cfg, http_res_t *res) {
    ctl_result_t r_st, r_fl, r_bk, r_rs;
    ctl_kv_map_t *stp = calloc(1, sizeof(*stp));
    ctl_kv_map_t *flp = calloc(1, sizeof(*flp));
    ctl_kv_map_t *bkp = calloc(1, sizeof(*bkp));
    ctl_kv_map_t *rsp = calloc(1, sizeof(*rsp));
    if (!stp || !flp || !bkp || !rsp) {
        free(stp); free(flp); free(bkp); free(rsp);
        http_send_error(res, 500, "oom", "内存不足");
        return;
    }
    ctl_kv_map_t *st = stp, *fl = flp, *bk = bkp, *rs = rsp;
    const char *a_st[] = {"status", NULL};
    const char *a_fl[] = {"flash-status", NULL};
    const char *a_bk[] = {"backup-status", NULL};
    const char *a_rs[] = {"restore-status", NULL};
    int rc = ctl_kv_cmd(cfg, a_st, 15000, &r_st, st);
    if (rc == -100 || r_st.timed_out) {
        ctl_result_free(&r_st);
        free(stp); free(flp); free(bkp); free(rsp);
        http_send_error(res, 500, "ctl-failed", "无法读取设备状态");
        return;
    }
    ctl_kv_cmd(cfg, a_fl, 8000, &r_fl, fl);
    ctl_kv_cmd(cfg, a_bk, 8000, &r_bk, bk);
    ctl_kv_cmd(cfg, a_rs, 8000, &r_rs, rs);
    lock_info_t li;
    get_lock_info(cfg, &li);

    char dev[128];
    sanitize_device(ctl_kv_get(st, "device"), dev, sizeof(dev));
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    jb_kv_str(&b, &f, "device", dev);
    jb_kv_str(&b, &f, "version", ctl_kv_get(st, "version"));
    jb_kv_str(&b, &f, "gui_version", ctl_kv_get(st, "gui_version"));
    jb_kv_str(&b, &f, "build", ctl_kv_get(st, "build"));
    jb_kv_str(&b, &f, "git", ctl_kv_get(st, "git"));
    jb_kv_str(&b, &f, "kernel", ctl_kv_get(st, "kernel"));

    /* network */
    jbuf_append(&b, ",\"network\":{");
    int nf = 1;
    jb_kv_str(&b, &nf, "wifi", ctl_kv_get(st, "wifi"));
    jb_kv_str(&b, &nf, "ssid", ctl_kv_get(st, "ssid"));
    jb_kv_str(&b, &nf, "ip", ctl_kv_get(st, "ip"));
    const char *gw = ctl_kv_get(st, "gateway");
    jb_kv_str(&b, &nf, "gw", gw ? gw : "");
    jb_kv_str(&b, &nf, "gateway", gw ? gw : "");
    jb_kv_ll(&b, &nf, "signal", ctl_kv_get_ll(st, "wifi_signal", -1));
    jb_kv_str(&b, &nf, "iface", ctl_kv_get(st, "iface"));
    jbuf_append(&b, "}");

    /* services */
    jbuf_append(&b, ",\"services\":{");
    int sf = 1;
    jb_kv_bool(&b, &sf, "ssh", ctl_kv_bool(st, "ssh_up"));
    jb_kv_bool(&b, &sf, "web", 1);
    jb_kv_ll(&b, &sf, "web_port", ctl_kv_get_ll(st, "web_port", cfg->port));
    jbuf_append(&b, ",\"ssh_ports\":[");
    const char *ports = ctl_kv_get(st, "ssh_ports");
    int pcount = 0;
    if (ports) {
        const char *p = ports;
        while (*p) {
            while (*p == ' ' || *p == '\t') p++;
            if (!*p) break;
            char *end = NULL;
            long v = strtol(p, &end, 10);
            if (end == p) {
                p++;
                continue;
            }
            if (pcount > 0) jbuf_append(&b, ",");
            jbuf_appendf(&b, "%ld", v);
            pcount++;
            p = end;
        }
    }
    jbuf_append(&b, "]}");

    /* storage */
    jbuf_append(&b, ",\"storage\":{");
    int stf = 1;
    jb_kv_ll(&b, &stf, "cache_free", ctl_kv_get_ll(st, "cache_free", 0));
    jb_kv_ll(&b, &stf, "ram_free", ram_free_for(st));
    jb_kv_ll(&b, &stf, "free_space", ctl_kv_get_ll(st, "free_space", 0));
    jb_kv_ll(&b, &stf, "images_count", ctl_kv_get_ll(st, "images_count", 0));
    jb_kv_ll(&b, &stf, "backups_count", ctl_kv_get_ll(st, "backups_count", 0));
    jb_kv_str(&b, &stf, "images_dir", ctl_kv_get(st, "images_dir"));
    const char *bdir = ctl_kv_get(st, "backup_dir");
    jb_kv_str(&b, &stf, "backups_dir", bdir ? bdir : "");
    jb_kv_str(&b, &stf, "backup_dir", bdir ? bdir : "");
    jbuf_append(&b, "}");

    /* real partition sizes for the three allowed flash/restore targets */
    jbuf_append(&b, ",\"partitions\":{");
    {
        static const char *const pnames[3] = {"boot", "recovery", "system"};
        int pf = 1;
        for (int i = 0; i < 3; i++) {
            char ksize[48], kdev[48];
            snprintf(ksize, sizeof(ksize), "part_%s_size", pnames[i]);
            snprintf(kdev, sizeof(kdev), "part_%s_dev", pnames[i]);
            if (!pf) jbuf_append(&b, ",");
            pf = 0;
            jbuf_append_escaped(&b, pnames[i]);
            jbuf_append(&b, ":{\"size\":");
            jbuf_appendf(&b, "%lld", ctl_kv_get_ll(st, ksize, 0));
            jbuf_append(&b, ",\"dev\":");
            jbuf_append_escaped(&b, ctl_kv_get(st, kdev));
            jbuf_append(&b, "}");
        }
    }
    jbuf_append(&b, "}");

    /* lock */
    jbuf_append(&b, ",\"lock\":");
    build_lock_object(&b, &li);

    /* op states */
    jbuf_append(&b, ",\"flash\":{");
    int ff = 1;
    append_flash_fields(&b, &ff, fl);
    jbuf_append(&b, "},\"backup\":{");
    int bf = 1;
    append_backup_fields(&b, &bf, bk);
    jbuf_append(&b, "},\"restore\":{");
    int rf = 1;
    append_restore_fields(&b, &rf, rs);
    jbuf_append(&b, "}");

    /* stock backup */
    int stock = ctl_kv_bool(st, "stock_backup");
    jbuf_append(&b, ",\"stock_backup\":{");
    int kf = 1;
    jb_kv_bool(&b, &kf, "available", stock);
    const char *sbn = ctl_kv_get(st, "stock_backup_name");
    jb_kv_str(&b, &kf, "name", (sbn && *sbn) ? sbn : "recovery-orig.img");
    jb_kv_str(&b, &kf, "md5", ctl_kv_get(st, "stock_backup_md5"));
    jb_kv_str(&b, &kf, "source", ctl_kv_get(st, "stock_backup_source"));
    jbuf_append(&b, "}}");

    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
    ctl_result_free(&r_st);
    ctl_result_free(&r_fl);
    ctl_result_free(&r_bk);
    ctl_result_free(&r_rs);
    free(stp); free(flp); free(bkp); free(rsp);
}

static void handle_version(const web_cfg_t *cfg, http_res_t *res) {
    ctl_result_t r;
    ctl_kv_map_t m;
    const char *args[] = {"version", NULL};
    int rc = ctl_kv_cmd(cfg, args, 10000, &r, &m);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "无法读取版本信息");
        return;
    }
    char dev[128];
    sanitize_device(ctl_kv_get(&m, "device"), dev, sizeof(dev));
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    jb_kv_str(&b, &f, "version", ctl_kv_get(&m, "version"));
    jb_kv_str(&b, &f, "build", ctl_kv_get(&m, "build"));
    jb_kv_str(&b, &f, "git", ctl_kv_get(&m, "git"));
    jb_kv_str(&b, &f, "device", dev);
    jb_kv_str(&b, &f, "kernel", ctl_kv_get(&m, "kernel"));
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
    ctl_result_free(&r);
}

/* ------------------------------------------------------------------------- */
/* Wi-Fi                                                                     */

static void kv_set(ctl_kv_map_t *m, const char *key, const char *val) {
    if (strlen(key) >= sizeof(m->kv[0].key)) return;
    for (int i = 0; i < m->n; i++) {
        if (strcmp(m->kv[i].key, key) == 0) {
            copy_field(m->kv[i].val, sizeof(m->kv[i].val), val);
            return;
        }
    }
    if (m->n < (int)(sizeof(m->kv) / sizeof(m->kv[0]))) {
        copy_field(m->kv[m->n].key, sizeof(m->kv[0].key), key);
        copy_field(m->kv[m->n].val, sizeof(m->kv[0].val), val);
        m->n++;
    }
}

/* split a pipe-separated line (non-empty fields) */
static int split_pipe(const char *line, char fields[][1024], int max_fields) {
    int n = 0;
    const char *p = line;
    while (n < max_fields) {
        const char *bar = strchr(p, '|');
        size_t len = bar ? (size_t)(bar - p) : strlen(p);
        if (len >= 1024) len = 1023;
        memcpy(fields[n], p, len);
        fields[n][len] = '\0';
        n++;
        if (!bar) break;
        p = bar + 1;
    }
    return n;
}

static void handle_wifi_get(const web_cfg_t *cfg, http_res_t *res) {
    ctl_result_t r;
    ctl_kv_map_t st;
    const char *args[] = {"status", NULL};
    int rc = ctl_kv_cmd(cfg, args, 10000, &r, &st);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "无法读取网络状态");
        return;
    }
    const char *wifi = ctl_kv_get(&st, "wifi");
    const char *gw = ctl_kv_get(&st, "gateway");
    long long sig = ctl_kv_get_ll(&st, "wifi_signal", -1);
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    jb_kv_bool(&b, &f, "connected", wifi && strcmp(wifi, "up") == 0);
    jb_kv_str(&b, &f, "wifi", wifi);
    jb_kv_str(&b, &f, "ssid", ctl_kv_get(&st, "ssid"));
    jb_kv_str(&b, &f, "ip", ctl_kv_get(&st, "ip"));
    jb_kv_str(&b, &f, "gw", gw ? gw : "");
    jb_kv_ll(&b, &f, "signal", sig);
    jb_kv_ll(&b, &f, "signal_pct", sig);
    jb_kv_str(&b, &f, "iface", ctl_kv_get(&st, "iface"));
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
    ctl_result_free(&r);
}

static void handle_wifi_scan(const web_cfg_t *cfg, http_res_t *res) {
    ctl_result_t r;
    memset(&r, 0, sizeof(r));
    const char *args[] = {"wifi-scan", NULL};
    int spawn_fail = ctl_run(cfg->ctl, args, 30000, &r) < 0;
    if (spawn_fail || r.timed_out) {
        app_log(cfg, "ctl wifi-scan failed %s", r.timed_out ? "timeout" : "spawn");
        ctl_result_free(&r);
        http_send_error(res, 500, "scan-timeout", "Wi-Fi 扫描失败");
        return;
    }
    char err_token[64] = "";
    jbuf_t aps;
    jbuf_init(&aps);
    jbuf_append(&aps, "[");
    int count = 0;
    const char *out = r.out ? r.out : "";
    size_t len = r.out_len;
    size_t pos = 0;
    while (pos < len) {
        size_t end = pos;
        while (end < len && out[end] != '\n') end++;
        size_t ll = end - pos;
        char line[2048];
        if (ll >= sizeof(line)) ll = sizeof(line) - 1;
        memcpy(line, out + pos, ll);
        line[ll] = '\0';
        if (ll > 0 && line[ll - 1] == '\r') line[ll - 1] = '\0';
        if (strncmp(line, "wifi|", 5) == 0) {
            char fields[10][1024];
            int nf = split_pipe(line, fields, 10);
            if (nf >= 7) {
                if (count > 0) jbuf_append(&aps, ",");
                int af = 1;
                jbuf_append(&aps, "{");
                jb_kv_str(&aps, &af, "ssid", fields[1]);
                jb_kv_ll(&aps, &af, "signal_dbm", strtoll(fields[2], NULL, 10));
                jb_kv_ll(&aps, &af, "signal_pct", strtoll(fields[3], NULL, 10));
                jb_kv_str(&aps, &af, "security", fields[4]);
                jb_kv_ll(&aps, &af, "freq", strtoll(fields[5], NULL, 10));
                jb_kv_bool(&aps, &af, "connected", strcmp(fields[6], "1") == 0);
                jbuf_append(&aps, "}");
                count++;
            }
        } else if (strncmp(line, "wifi-scan|fail", 14) == 0) {
            const char *ep = strstr(line, "error=");
            if (ep) copy_field(err_token, sizeof(err_token), ep + 6);
        }
        pos = end + 1;
    }
    jbuf_append(&aps, "]");
    if (err_token[0] || r.exit_code != 0) {
        ctl_result_free(&r);
        jbuf_free(&aps);
        const char *tok = err_token[0] ? err_token : "scan-failed";
        send_token_error(res, tok, NULL, NULL);
        return;
    }
    jbuf_t b;
    jbuf_init(&b);
    jbuf_append(&b, "{\"ok\":true,\"count\":");
    jbuf_appendf(&b, "%d", count);
    jbuf_append(&b, ",\"aps\":");
    jbuf_append_n(&b, aps.data ? aps.data : "[]", aps.len);
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
    jbuf_free(&aps);
    ctl_result_free(&r);
}

static int has_ctrl_chars(const char *s) {
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        if (*p < 0x20 || *p == 0x7f) return 1;
    }
    return 0;
}

static void handle_wifi_connect(const web_cfg_t *cfg, http_req_t *req, http_res_t *res) {
    jobj_t obj;
    char *buf = NULL;
    if (read_json_body(cfg, req, res, &obj, &buf) < 0) return;
    const char *ssid = NULL, *security = NULL, *psk = NULL;
    int ok_parse = 1;
    if (!json_get_str(&obj, "ssid", &ssid) || !*ssid) ok_parse = 0;
    if (!json_get_str(&obj, "security", &security)) security = "OPEN";
    if (!json_get_str(&obj, "psk", &psk)) psk = "";
    if (!json_get_truthy(&obj, "confirm")) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 400, "confirm-required", "切换 Wi-Fi 需要确认");
        return;
    }
    if (!ok_parse || strlen(ssid) > 128 || has_ctrl_chars(ssid)) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 400, "bad-ssid", token_msg("bad-ssid"));
        return;
    }
    if (strlen(security) > 32 || strlen(psk) > 256 || has_ctrl_chars(security) ||
        has_ctrl_chars(psk)) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 400, "bad-psk", token_msg("bad-psk"));
        return;
    }
    char ssid_c[160], sec_c[40], psk_c[300];
    copy_field(ssid_c, sizeof(ssid_c), ssid);
    copy_field(sec_c, sizeof(sec_c), security);
    copy_field(psk_c, sizeof(psk_c), psk);
    json_object_free(&obj);
    free(buf);

    ctl_result_t r;
    memset(&r, 0, sizeof(r));
    const char *args[] = {"wifi-connect", ssid_c, sec_c, psk_c, NULL};
    int spawn_fail = ctl_run(cfg->ctl, args, 60000, &r) < 0;
    if (spawn_fail || r.timed_out) {
        app_log(cfg, "ctl wifi-connect failed %s", r.timed_out ? "timeout" : "spawn");
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "Wi-Fi 连接请求失败");
        return;
    }
    ctl_kv_map_t fields;
    memset(&fields, 0, sizeof(fields));
    int saw_ok = 0, saw_fail = 0;
    const char *out = r.out ? r.out : "";
    size_t len = r.out_len;
    size_t pos = 0;
    while (pos < len) {
        size_t end = pos;
        while (end < len && out[end] != '\n') end++;
        size_t ll = end - pos;
        char line[1024];
        if (ll >= sizeof(line)) ll = sizeof(line) - 1;
        memcpy(line, out + pos, ll);
        line[ll] = '\0';
        if (ll > 0 && line[ll - 1] == '\r') line[ll - 1] = '\0';
        if (strncmp(line, "wifi-connect|", 13) == 0) {
            char parts[12][1024];
            int np = split_pipe(line, parts, 12);
            if (np >= 2) {
                if (strcmp(parts[1], "ok") == 0) saw_ok = 1;
                else if (strcmp(parts[1], "fail") == 0) saw_fail = 1;
                for (int i = 2; i < np; i++) {
                    char *eq = strchr(parts[i], '=');
                    if (!eq) continue;
                    *eq = '\0';
                    kv_set(&fields, parts[i], eq + 1);
                }
            }
        }
        pos = end + 1;
    }
    int rc = r.exit_code;
    ctl_result_free(&r);
    if (saw_ok) {
        const char *rssid = ctl_kv_get(&fields, "ssid");
        const char *rip = ctl_kv_get(&fields, "ip");
        int reboot = ctl_kv_bool(&fields, "reboot");
        jbuf_t b;
        jbuf_init(&b);
        int f = 1;
        jbuf_append(&b, "{");
        jb_kv_bool(&b, &f, "ok", 1);
        jb_kv_bool(&b, &f, "reboot_required", reboot);
        jb_kv_bool(&b, &f, "reboot", reboot);
        jb_kv_str(&b, &f, "ssid", (rssid && *rssid) ? rssid : ssid_c);
        jb_kv_str(&b, &f, "ip", rip ? rip : "");
        jbuf_append(&b, "}");
        send_jbuf(res, 200, &b, NULL);
        jbuf_free(&b);
        return;
    }
    const char *err = ctl_kv_get(&fields, "error");
    if (saw_fail || rc != 0) {
        if (err && strcmp(err, "lock-busy") == 0) {
            send_lock_error_map(cfg, res, &fields);
            return;
        }
        const char *tok = (err && *err) ? err : "wifi-connect-failed";
        int status = token_http_status(tok);
        if (strcmp(tok, "wifi-connect-failed") == 0) status = 500;
        const char *msg = token_msg(tok);
        if (strcmp(tok, "wifi-connect-failed") == 0) msg = "Wi-Fi 连接失败";
        http_send_error(res, status, tok, msg);
        return;
    }
    http_send_error(res, 500, "ctl-failed", "Wi-Fi 连接请求失败");
}

static void handle_wifi_disconnect(const web_cfg_t *cfg, http_req_t *req, http_res_t *res) {
    jobj_t obj;
    char *buf = NULL;
    if (read_json_body(cfg, req, res, &obj, &buf) < 0) return;
    int confirm = json_get_truthy(&obj, "confirm");
    json_object_free(&obj);
    free(buf);
    if (!confirm) {
        http_send_error(res, 400, "confirm-required", "断开 Wi-Fi 需要确认");
        return;
    }
    ctl_result_t r;
    memset(&r, 0, sizeof(r));
    const char *args[] = {"wifi-disconnect", NULL};
    int spawn_fail = ctl_run(cfg->ctl, args, 60000, &r) < 0;
    if (spawn_fail || r.timed_out) {
        app_log(cfg, "ctl wifi-disconnect failed %s", r.timed_out ? "timeout" : "spawn");
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "Wi-Fi 断开请求失败");
        return;
    }
    ctl_kv_map_t fields;
    memset(&fields, 0, sizeof(fields));
    int saw_ok = 0, saw_fail = 0;
    const char *out = r.out ? r.out : "";
    size_t len = r.out_len;
    size_t pos = 0;
    while (pos < len) {
        size_t end = pos;
        while (end < len && out[end] != '\n') end++;
        size_t ll = end - pos;
        char line[1024];
        if (ll >= sizeof(line)) ll = sizeof(line) - 1;
        memcpy(line, out + pos, ll);
        line[ll] = '\0';
        if (ll > 0 && line[ll - 1] == '\r') line[ll - 1] = '\0';
        if (strncmp(line, "wifi-disconnect|", 16) == 0) {
            char parts[12][1024];
            int np = split_pipe(line, parts, 12);
            if (np >= 2) {
                if (strcmp(parts[1], "ok") == 0) saw_ok = 1;
                else if (strcmp(parts[1], "fail") == 0) saw_fail = 1;
                for (int i = 2; i < np; i++) {
                    char *eq = strchr(parts[i], '=');
                    if (!eq) continue;
                    *eq = '\0';
                    kv_set(&fields, parts[i], eq + 1);
                }
            }
        }
        pos = end + 1;
    }
    int rc = r.exit_code;
    ctl_result_free(&r);
    if (saw_ok) {
        jbuf_t b;
        jbuf_init(&b);
        jbuf_append(&b, "{\"ok\":true,\"reboot_required\":true,\"reboot\":true}");
        send_jbuf(res, 200, &b, NULL);
        jbuf_free(&b);
        return;
    }
    const char *err = ctl_kv_get(&fields, "error");
    if (saw_fail || rc != 0) {
        if (err && strcmp(err, "lock-busy") == 0) {
            send_lock_error_map(cfg, res, &fields);
            return;
        }
        const char *tok = (err && *err) ? err : "wifi-disconnect-failed";
        int status = token_http_status(tok);
        if (strcmp(tok, "wifi-disconnect-failed") == 0) status = 500;
        const char *msg = token_msg(tok);
        if (strcmp(tok, "wifi-disconnect-failed") == 0) msg = "Wi-Fi 断开失败";
        http_send_error(res, status, tok, msg);
        return;
    }
    http_send_error(res, 500, "ctl-failed", "Wi-Fi 断开请求失败");
}

/* ------------------------------------------------------------------------- */
/* static helpers: names, host paths, downloads                              */

static int name_valid(const char *name) {
    if (!name || !*name) return 0;
    size_t n = strlen(name);
    if (n < 5 || n > 128) return 0;
    if (strstr(name, "..") != NULL) return 0;
    for (size_t i = 0; i < n; i++) {
        char c = name[i];
        if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
              (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-'))
            return 0;
    }
    return n > 4 && strcmp(name + n - 4, ".img") == 0;
}

static void host_path(const char *logical, char *out, size_t cap) {
    const char *root = getenv("NETREC_ROOT");
    if (root && *root && logical && logical[0] == '/') {
        snprintf(out, cap, "%s%s", root, logical);
    } else {
        snprintf(out, cap, "%s", logical ? logical : "");
    }
}

static int serve_file_download(http_res_t *res, const char *path, const char *filename,
                               const char *md5) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        if (errno == ENOENT) http_send_error(res, 404, "not-found", "文件不存在");
        else http_send_error(res, 500, "io-error", "无法打开文件");
        return -1;
    }
    struct stat st;
    if (fstat(fd, &st) < 0 || !S_ISREG(st.st_mode)) {
        close(fd);
        http_send_error(res, 404, "not-found", "文件不存在");
        return -1;
    }
    char extra[1024];
    size_t off = 0;
    if (md5 && *md5) {
        int n = snprintf(extra + off, sizeof(extra) - off,
                         "Content-Disposition: attachment; filename=\"%s\"\r\n"
                         "X-Netrec-Md5: %s\r\n",
                         filename, md5);
        if (n > 0) off += (size_t)n;
    } else {
        int n = snprintf(extra + off, sizeof(extra) - off,
                         "Content-Disposition: attachment; filename=\"%s\"\r\n", filename);
        if (n > 0) off += (size_t)n;
    }
    http_send_headers(res, 200, "application/octet-stream", (long long)st.st_size,
                      "no-store", extra);
    if (res->head_only || res->failed) {
        close(fd);
        return 0;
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
    return 0;
}

/* ------------------------------------------------------------------------- */
/* images                                                                    */

static int images_lookup(const web_cfg_t *cfg, const char *name, char *path_out,
                         size_t path_cap, char *md5_out, size_t md5_cap,
                         long long *size_out, char *source_out, size_t source_cap) {
    ctl_result_t r;
    memset(&r, 0, sizeof(r));
    const char *args[] = {"images", NULL};
    int rc = ctl_run(cfg->ctl, args, 15000, &r);
    if (rc < 0 || r.timed_out) {
        ctl_result_free(&r);
        return -1;
    }
    int found = 0;
    const char *out = r.out ? r.out : "";
    size_t len = r.out_len;
    size_t pos = 0;
    while (pos < len) {
        size_t end = pos;
        while (end < len && out[end] != '\n') end++;
        size_t ll = end - pos;
        char line[2048];
        if (ll >= sizeof(line)) ll = sizeof(line) - 1;
        memcpy(line, out + pos, ll);
        line[ll] = '\0';
        if (ll > 0 && line[ll - 1] == '\r') line[ll - 1] = '\0';
        if (strncmp(line, "image|", 6) == 0 && !found) {
            char parts[8][1024];
            int np = split_pipe(line, parts, 8);
            if (np >= 6 && strcmp(parts[1], name) == 0) {
                if (path_out) copy_field(path_out, path_cap, parts[4]);
                if (md5_out) copy_field(md5_out, md5_cap, parts[3]);
                if (size_out) *size_out = strtoll(parts[2], NULL, 10);
                if (source_out) {
                    const char *src = strstr(parts[4], "/cache/images") ? "cache" : "ram";
                    copy_field(source_out, source_cap, src);
                }
                found = 1;
            }
        }
        pos = end + 1;
    }
    ctl_result_free(&r);
    return found ? 0 : -2;
}

static void handle_images_list(const web_cfg_t *cfg, http_res_t *res) {
    ctl_result_t r;
    memset(&r, 0, sizeof(r));
    const char *args[] = {"images", NULL};
    int rc = ctl_run(cfg->ctl, args, 15000, &r);
    if (rc < 0 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "无法读取镜像列表");
        return;
    }
    jbuf_t arr;
    jbuf_init(&arr);
    jbuf_append(&arr, "[");
    int count = 0;
    const char *out = r.out ? r.out : "";
    size_t len = r.out_len;
    size_t pos = 0;
    while (pos < len) {
        size_t end = pos;
        while (end < len && out[end] != '\n') end++;
        size_t ll = end - pos;
        char line[2048];
        if (ll >= sizeof(line)) ll = sizeof(line) - 1;
        memcpy(line, out + pos, ll);
        line[ll] = '\0';
        if (ll > 0 && line[ll - 1] == '\r') line[ll - 1] = '\0';
        if (strncmp(line, "image|", 6) == 0) {
            char parts[8][1024];
            int np = split_pipe(line, parts, 8);
            if (np >= 6) {
                if (count > 0) jbuf_append(&arr, ",");
                int f = 1;
                jbuf_append(&arr, "{");
                jb_kv_str(&arr, &f, "name", parts[1]);
                jb_kv_ll(&arr, &f, "size", strtoll(parts[2], NULL, 10));
                jb_kv_str(&arr, &f, "md5", parts[3]);
                jb_kv_str(&arr, &f, "path", parts[4]);
                jb_kv_ll(&arr, &f, "mtime", strtoll(parts[5], NULL, 10));
                jb_kv_str(&arr, &f, "source",
                          strstr(parts[4], "/cache/images") ? "cache" : "ram");
                jbuf_append(&arr, "}");
                count++;
            }
        }
        pos = end + 1;
    }
    jbuf_append(&arr, "]");
    jbuf_t b;
    jbuf_init(&b);
    jbuf_append(&b, "{\"ok\":true,\"images\":");
    jbuf_append_n(&b, arr.data ? arr.data : "[]", arr.len);
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
    jbuf_free(&arr);
    ctl_result_free(&r);
}

static void handle_image_download(const web_cfg_t *cfg, http_req_t *req, http_res_t *res,
                                  const char *name) {
    (void)req;
    if (!name_valid(name)) {
        http_send_error(res, 400, "bad-name", token_msg("bad-name"));
        return;
    }
    char path[2048], md5[64], src[16];
    long long size = 0;
    int rc = images_lookup(cfg, name, path, sizeof(path), md5, sizeof(md5), &size, src, sizeof(src));
    if (rc == -1) {
        http_send_error(res, 500, "ctl-failed", "无法读取镜像列表");
        return;
    }
    if (rc < 0) {
        http_send_error(res, 404, "not-found", token_msg("not-found"));
        return;
    }
    char filename[256];
    copy_field(filename, sizeof(filename), name);
    if (serve_file_download(res, path, filename, md5) < 0) return;
}

static void handle_image_delete(const web_cfg_t *cfg, http_res_t *res, const char *name) {
    if (!name_valid(name)) {
        http_send_error(res, 400, "bad-name", token_msg("bad-name"));
        return;
    }
    ctl_result_t r;
    ctl_kv_map_t m;
    const char *args[] = {"image-delete", name, NULL};
    int rc = ctl_kv_cmd(cfg, args, 10000, &r, &m);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "删除镜像失败");
        return;
    }
    if (kv_is_lock_busy(&m)) {
        ctl_result_free(&r);
        send_lock_error_map(cfg, res, &m);
        return;
    }
    int ok = ctl_kv_bool(&m, "ok");
    const char *err = ctl_kv_get(&m, "error");
    ctl_result_free(&r);
    if (ok) {
        jbuf_t b;
        jbuf_init(&b);
        int f = 1;
        jbuf_append(&b, "{");
        jb_kv_bool(&b, &f, "ok", 1);
        jb_kv_str(&b, &f, "name", name);
        jbuf_append(&b, "}");
        send_jbuf(res, 200, &b, NULL);
        jbuf_free(&b);
        return;
    }
    send_token_error(res, err ? err : "io-error", NULL, NULL);
}

static int mkdir_p(const char *path) {
    char tmp[2048];
    snprintf(tmp, sizeof(tmp), "%s", path);
    size_t n = strlen(tmp);
    while (n > 1 && tmp[n - 1] == '/') tmp[--n] = '\0';
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            if (mkdir(tmp, 0755) < 0 && errno != EEXIST) return -1;
            *p = '/';
        }
    }
    if (mkdir(tmp, 0755) < 0 && errno != EEXIST) return -1;
    return 0;
}

/* Available RAM in bytes (MemAvailable from /proc/meminfo).  Used for uploads
 * to the RAM-backed /images directory (large images that cannot fit /cache).
 * NETREC_MEMINFO overrides the path for sandbox tests. */
static long long mem_available_bytes(void) {
    const char *path = getenv("NETREC_MEMINFO");
    if (!path || !*path) path = "/proc/meminfo";
    FILE *f = fopen(path, "r");
    if (!f) return 0;
    char line[256];
    long long kb = 0;
    while (fgets(line, sizeof(line), f)) {
        if (strncmp(line, "MemAvailable:", 13) == 0) {
            kb = strtoll(line + 13, NULL, 10);
            break;
        }
    }
    fclose(f);
    if (kb <= 0) return 0;
    return kb * 1024LL;
}

static int parse_overwrite(const char *s, int *out) {
    if (!s || !*s) {
        *out = 0;
        return 0;
    }
    if (strcmp(s, "1") == 0 || strcmp(s, "true") == 0) {
        *out = 1;
        return 0;
    }
    if (strcmp(s, "0") == 0 || strcmp(s, "false") == 0) {
        *out = 0;
        return 0;
    }
    return -1;
}

static void handle_upload(const web_cfg_t *cfg, http_req_t *req, http_res_t *res) {
    char name[160];
    int qrc = http_query_get(req->query, "name", name, sizeof(name));
    if (qrc < 0) {
        http_send_error(res, 400, "bad-request", "查询参数编码错误");
        return;
    }
    if (qrc == 0 || !name_valid(name)) {
        http_send_error(res, 400, "bad-name", token_msg("bad-name"));
        return;
    }
    char owbuf[16];
    int overwrite = 0;
    if (http_query_get(req->query, "overwrite", owbuf, sizeof(owbuf)) == 1) {
        if (parse_overwrite(owbuf, &overwrite) < 0) {
            http_send_error(res, 400, "bad-request", "overwrite 参数不合法");
            return;
        }
    }
    /* destination: cache (/cache/images, persistent) or ram (/images, RAM
     * backed, cleared on reboot; needed for system-sized images because the
     * real cache partition is only 256 MiB). */
    char destbuf[16];
    int dest_ram = 0;
    if (http_query_get(req->query, "dest", destbuf, sizeof(destbuf)) == 1) {
        if (strcmp(destbuf, "cache") == 0) dest_ram = 0;
        else if (strcmp(destbuf, "ram") == 0) dest_ram = 1;
        else {
            http_send_error(res, 400, "bad-dest", "dest 仅支持 cache 或 ram");
            return;
        }
    }
    if (req->chunked) {
        http_send_error(res, 400, "chunked-not-supported", "上传需要提供 Content-Length");
        return;
    }
    if (!req->has_content_length) {
        http_send_error(res, 400, "length-required", "上传需要提供 Content-Length");
        return;
    }
    if (req->content_length <= 0) {
        http_send_error(res, 400, "empty", token_msg("empty"));
        return;
    }
    if (req->content_length > 4LL * 1024 * 1024 * 1024) {
        http_send_error(res, 400, "too-large", "镜像文件超过 4 GiB 上限");
        return;
    }
    lock_info_t li;
    get_lock_info(cfg, &li);
    if (li.busy) {
        send_lock_error_li(res, &li);
        return;
    }
    const char *root = getenv("NETREC_ROOT");
    char dir[2048];
    if (dest_ram) {
        if (root && *root) snprintf(dir, sizeof(dir), "%s/images", root);
        else snprintf(dir, sizeof(dir), "/images");
    } else {
        if (root && *root) snprintf(dir, sizeof(dir), "%s/cache/images", root);
        else snprintf(dir, sizeof(dir), "/cache/images");
    }
    if (mkdir_p(dir) < 0) {
        http_send_error(res, 500, "io-error", "无法创建镜像目录");
        return;
    }
    if (dest_ram) {
        /* keep a safety margin for the running system / ctl workers; respect
         * both free RAM and the /images RAM-disk capacity (tmpfs on device) */
        long long mem_free = mem_available_bytes();
        long long disk_free = fs_free_bytes(dir);
        long long avail = mem_free;
        if (disk_free > 0 && (avail <= 0 || disk_free < avail)) avail = disk_free;
        if (avail > 0 && req->content_length + 256LL * 1024 * 1024 > avail) {
            http_send_error(res, 409, "no-memory",
                "内存不足，无法临时保存该镜像；请清理后重试或改用其它方式");
            return;
        }
    } else {
        /* space check via ctl status cache_free */
        ctl_result_t r;
        ctl_kv_map_t st;
        const char *args[] = {"status", NULL};
        int rc = ctl_kv_cmd(cfg, args, 10000, &r, &st);
        if (rc == -100 || r.timed_out) {
            ctl_result_free(&r);
            http_send_error(res, 500, "ctl-failed", "无法检查设备存储空间");
            return;
        }
        const char *cf = ctl_kv_get(&st, "cache_free");
        if (cf && *cf) {
            long long free_b = strtoll(cf, NULL, 10);
            if (free_b >= 0 && req->content_length > free_b) {
                ctl_result_free(&r);
                http_send_error(res, 409, "no-space", "设备存储空间不足；可改用「临时保存到内存」或清理旧镜像后重试");
                return;
            }
        }
        ctl_result_free(&r);
    }
    char dest[2300];
    snprintf(dest, sizeof(dest), "%s/%s", dir, name);
    if (!overwrite && access(dest, F_OK) == 0) {
        http_send_error(res, 409, "exists", "镜像已存在，需要确认覆盖");
        return;
    }
    if (req->expect_continue) {
        if (http_write_all(req->fd, "HTTP/1.1 100 Continue\r\n\r\n", 25) < 0) return;
    }
    char rnd[33];
    random_hex(rnd, 16);
    char tmp[2400];
    snprintf(tmp, sizeof(tmp), "%s/.upload-%s.part", dir, rnd);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (fd < 0) {
        if (errno == EEXIST) {
            random_hex(rnd, 16);
            snprintf(tmp, sizeof(tmp), "%s/.upload-%s.part", dir, rnd);
            fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL, 0644);
        }
        if (fd < 0) {
            http_send_error(res, 500, "io-error", "无法创建上传临时文件");
            return;
        }
    }
    md5_ctx_t md5;
    md5_init(&md5);
    long long remaining = req->content_length;
    int fail = 0;
    char buf[65536];
    while (remaining > 0) {
        size_t want = remaining > (long long)sizeof(buf) ? sizeof(buf) : (size_t)remaining;
        int n = http_recv_body(req, buf, want);
        if (n <= 0) {
            fail = 1;
            break;
        }
        int off = 0;
        while (off < n) {
            ssize_t w = write(fd, buf + off, (size_t)(n - off));
            if (w < 0) {
                if (errno == EINTR) continue;
                fail = 2;
                break;
            }
            off += (int)w;
        }
        if (fail) break;
        md5_update(&md5, buf, (size_t)n);
        remaining -= n;
    }
    if (fail) {
        close(fd);
        unlink(tmp);
        if (fail == 2) http_send_error(res, 500, "io-error", "写入镜像文件失败");
        return;
    }
    if (fsync(fd) < 0) {
        close(fd);
        unlink(tmp);
        http_send_error(res, 500, "io-error", "同步镜像文件失败");
        return;
    }
    if (close(fd) < 0) {
        unlink(tmp);
        http_send_error(res, 500, "io-error", "写入镜像文件失败");
        return;
    }
    unsigned char digest[16];
    char md5hex[33];
    md5_final(&md5, digest);
    md5_hex(digest, md5hex);
    if (overwrite) {
        if (rename(tmp, dest) < 0) {
            unlink(tmp);
            http_send_error(res, 500, "io-error", "保存镜像文件失败");
            return;
        }
    } else {
        if (link(tmp, dest) < 0) {
            int e = errno;
            unlink(tmp);
            if (e == EEXIST) http_send_error(res, 409, "exists", "镜像已存在，需要确认覆盖");
            else http_send_error(res, 500, "io-error", "保存镜像文件失败");
            return;
        }
        unlink(tmp);
    }
    int dfd = open(dir, O_RDONLY);
    if (dfd >= 0) {
        fsync(dfd);
        close(dfd);
    }
    app_log(cfg, "upload ok name=%s dest=%s size=%lld md5=%s", name,
            dest_ram ? "ram" : "cache", req->content_length, md5hex);
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    jb_kv_str(&b, &f, "name", name);
    jb_kv_ll(&b, &f, "size", req->content_length);
    jb_kv_str(&b, &f, "md5", md5hex);
    jb_kv_str(&b, &f, "source", dest_ram ? "ram" : "cache");
    jb_kv_str(&b, &f, "dest", dest_ram ? "ram" : "cache");
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
}

/* ------------------------------------------------------------------------- */
/* flash                                                                     */

static void append_bootimg_field(jbuf_t *b, int *f, const char *v) {
    if (!v || strcmp(v, "na") == 0) jb_kv_raw(b, f, "bootimg", "null");
    else jb_kv_bool(b, f, "bootimg", strcmp(v, "1") == 0);
}

static void handle_flash_check(const web_cfg_t *cfg, http_req_t *req, http_res_t *res) {
    jobj_t obj;
    char *buf = NULL;
    if (read_json_body(cfg, req, res, &obj, &buf) < 0) return;
    const char *image = NULL, *target = NULL;
    if (!json_get_str(&obj, "image", &image) || !*image ||
        !json_get_str(&obj, "target", &target) || !*target) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 400, "bad-request", "缺少 image 或 target");
        return;
    }
    char image_c[160], target_c[32];
    copy_field(image_c, sizeof(image_c), image);
    copy_field(target_c, sizeof(target_c), target);
    json_object_free(&obj);
    free(buf);
    ctl_result_t r;
    ctl_kv_map_t m;
    const char *args[] = {"image-check", image_c, target_c, NULL};
    int rc = ctl_kv_cmd(cfg, args, 30000, &r, &m);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "镜像检查失败");
        return;
    }
    ctl_result_free(&r);
    int ok = ctl_kv_bool(&m, "ok");
    const char *tok = ctl_kv_get(&m, "error");
    if (!tok) tok = "";
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", ok);
    if (!ok) {
        const char *t = token_like(tok) ? tok : "bad-request";
        jb_kv_str(&b, &f, "error", t);
        const char *msg = token_like(tok) ? token_msg(t) : (tok[0] ? tok : token_msg(t));
        jb_kv_str(&b, &f, "message", msg);
    } else {
        jb_kv_str(&b, &f, "error", "");
    }
    jb_kv_str(&b, &f, "name", ctl_kv_get(&m, "name"));
    jb_kv_ll(&b, &f, "size", ctl_kv_get_ll(&m, "size", 0));
    jb_kv_str(&b, &f, "md5", ctl_kv_get(&m, "md5"));
    jb_kv_str(&b, &f, "target", ctl_kv_get(&m, "target"));
    jb_kv_ll(&b, &f, "part_size", ctl_kv_get_ll(&m, "part_size", 0));
    jb_kv_str(&b, &f, "part_dev", ctl_kv_get(&m, "part_dev"));
    append_bootimg_field(&b, &f, ctl_kv_get(&m, "bootimg"));
    jb_kv_str(&b, &f, "risk", ctl_kv_get(&m, "risk"));
    jb_kv_raw(&b, &f, "errors", ok ? "[]" : "[]");
    if (!ok) {
        /* replace empty errors with [token] */
        size_t cut = b.len;
        /* find last ,"errors":[] */
        const char *needle = ",\"errors\":[]";
        char *pos = strstr(b.data, needle);
        if (pos && (size_t)(pos - b.data) < cut) {
            size_t pre = (size_t)(pos - b.data);
            b.len = pre;
            jbuf_append(&b, ",\"errors\":[");
            const char *t = token_like(tok) ? tok : "bad-request";
            jbuf_append_escaped(&b, t);
            jbuf_append(&b, "]");
        }
    }
    jbuf_append(&b, "}");
    if (ok) send_jbuf(res, 200, &b, NULL);
    else {
        const char *t = token_like(tok) ? tok : "bad-request";
        send_jbuf(res, token_http_status(t), &b, NULL);
    }
    jbuf_free(&b);
}

static int target_valid(const char *t) {
    return strcmp(t, "boot") == 0 || strcmp(t, "recovery") == 0 ||
           strcmp(t, "system") == 0;
}

static void handle_flash_start(const web_cfg_t *cfg, http_req_t *req, http_res_t *res) {
    jobj_t obj;
    char *buf = NULL;
    if (read_json_body(cfg, req, res, &obj, &buf) < 0) return;
    const char *image = NULL, *target = NULL, *mode = NULL;
    int has_img = json_get_str(&obj, "image", &image) && *image;
    int has_tgt = json_get_str(&obj, "target", &target) && *target;
    int has_mode = json_get_str(&obj, "mode", &mode) && *mode;
    int confirm = json_get_truthy(&obj, "confirm");
    int danger = json_get_truthy(&obj, "danger_ack");
    if (!has_img || !has_tgt) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 400, "bad-request", "缺少 image 或 target");
        return;
    }
    if (!target_valid(target)) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 400, "bad-target", token_msg("bad-target"));
        return;
    }
    if (!has_mode || (strcmp(mode, "dryrun") != 0 && strcmp(mode, "real") != 0)) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 400, "bad-mode", "mode 必须为 dryrun 或 real");
        return;
    }
    int real = (strcmp(mode, "real") == 0);
    if (real && !confirm) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 400, "confirm-required", token_msg("confirm-required"));
        return;
    }
    if (real && strcmp(target, "system") == 0 && !danger) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 400, "danger-ack-required", token_msg("danger-ack-required"));
        return;
    }
    char image_c[160], target_c[32];
    copy_field(image_c, sizeof(image_c), image);
    copy_field(target_c, sizeof(target_c), target);
    json_object_free(&obj);
    free(buf);

    const char *args[10];
    int ai = 0;
    args[ai++] = "flash-start";
    args[ai++] = image_c;
    args[ai++] = target_c;
    args[ai++] = real ? "dryrun=0" : "dryrun=1";
    if (real) args[ai++] = "confirm=1";
    if (danger) args[ai++] = "danger_ack=1";
    args[ai++] = "owner=web";
    args[ai] = NULL;

    ctl_result_t r;
    ctl_kv_map_t m;
    int rc = ctl_kv_cmd(cfg, args, 120000, &r, &m);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "刷写请求失败");
        return;
    }
    if (kv_is_lock_busy(&m)) {
        ctl_result_free(&r);
        send_lock_error_map(cfg, res, &m);
        return;
    }
    const char *err = ctl_kv_get(&m, "error");
    const char *state = ctl_kv_get(&m, "state");
    int failed = (rc != 0) || (err && *err) || (state && strcmp(state, "error") == 0);
    ctl_result_free(&r);

    ctl_result_t r_st;
    ctl_kv_map_t st;
    const char *a_st[] = {"flash-status", NULL};
    ctl_kv_cmd(cfg, a_st, 8000, &r_st, &st);
    if (failed) {
        const char *etok = ctl_kv_get(&st, "error_token");
        const char *emsg = ctl_kv_get(&st, "message");
        const char *serr = ctl_kv_get(&st, "error");
        if (etok && strcmp(etok, "lock-busy") == 0) {
            ctl_result_free(&r_st);
            send_lock_error_map(cfg, res, &st);
            return;
        }
        char tokbuf[80];
        if (etok && token_like(etok)) copy_field(tokbuf, sizeof(tokbuf), etok);
        else if (err && token_like(err)) copy_field(tokbuf, sizeof(tokbuf), err);
        else copy_field(tokbuf, sizeof(tokbuf), "flash-failed");
        char msg[256];
        if (emsg && *emsg) copy_field(msg, sizeof(msg), emsg);
        else if (serr && *serr && !token_like(serr)) copy_field(msg, sizeof(msg), serr);
        else if (err && *err && !token_like(err)) copy_field(msg, sizeof(msg), err);
        else copy_field(msg, sizeof(msg), token_msg(tokbuf));
        ctl_result_free(&r_st);
        int status = token_http_status(tokbuf);
        if (strcmp(tokbuf, "flash-failed") == 0) status = 500;
        http_send_error(res, status, tokbuf, msg);
        return;
    }
    const char *opid = ctl_kv_get(&st, "opid");
    const char *st_state = ctl_kv_get(&st, "state");
    const char *st_image = ctl_kv_get(&st, "image");
    const char *st_target = ctl_kv_get(&st, "target");
    const char *st_dry = ctl_kv_get(&st, "dryrun");
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    jb_kv_str(&b, &f, "opid", opid ? opid : "");
    jb_kv_str(&b, &f, "state", (st_state && *st_state) ? st_state : "precheck");
    jb_kv_str(&b, &f, "image", (st_image && *st_image) ? st_image : image_c);
    jb_kv_str(&b, &f, "target", (st_target && *st_target) ? st_target : target_c);
    jb_kv_bool(&b, &f, "dryrun", st_dry ? strcmp(st_dry, "1") == 0 : !real);
    jbuf_append(&b, "}");
    ctl_result_free(&r_st);
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
}

static void handle_flash_status(const web_cfg_t *cfg, http_res_t *res) {
    ctl_result_t r;
    ctl_kv_map_t m;
    const char *args[] = {"flash-status", NULL};
    int rc = ctl_kv_cmd(cfg, args, 8000, &r, &m);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "无法读取刷写状态");
        return;
    }
    ctl_result_free(&r);
    lock_info_t li;
    get_lock_info(cfg, &li);
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    append_flash_fields(&b, &f, &m);
    jb_kv_raw(&b, &f, "lock", "{}");
    size_t cut = b.len;
    char *pos = strstr(b.data, ",\"lock\":{}");
    if (pos && (size_t)(pos - b.data) < cut) {
        b.len = (size_t)(pos - b.data);
        jbuf_append(&b, ",\"lock\":");
        build_lock_object(&b, &li);
    }
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
}

static void handle_flash_cancel(const web_cfg_t *cfg, http_res_t *res) {
    lock_info_t li;
    get_lock_info(cfg, &li);
    if (!li.busy) {
        http_send_error(res, 409, "not-busy", "当前没有进行中的刷写");
        return;
    }
    if (strcmp(li.op, "flash") != 0 || strcmp(li.owner, "web") != 0) {
        char lock_json[1024];
        lock_to_json_str(&li, lock_json, sizeof(lock_json));
        const char *msg = li.message[0] ? li.message : token_msg("lock-busy");
        http_send_error_ex(res, 423, "lock-busy", msg, lock_json, NULL, NULL);
        return;
    }
    ctl_result_t r;
    ctl_kv_map_t m;
    const char *args[] = {"flash-cancel", NULL};
    int rc = ctl_kv_cmd(cfg, args, 10000, &r, &m);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "取消刷写失败");
        return;
    }
    ctl_result_free(&r);
    const char *state = ctl_kv_get(&m, "state");
    const char *msg = ctl_kv_get(&m, "message");
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    jb_kv_str(&b, &f, "state", (state && *state) ? state : "cancelled");
    jb_kv_ll(&b, &f, "percent", ctl_kv_get_ll(&m, "percent", 0));
    jb_kv_ll(&b, &f, "written", ctl_kv_get_ll(&m, "written", 0));
    jb_kv_ll(&b, &f, "total", ctl_kv_get_ll(&m, "total", 0));
    jb_kv_str(&b, &f, "image", ctl_kv_get(&m, "image"));
    jb_kv_str(&b, &f, "target", ctl_kv_get(&m, "target"));
    jb_kv_str(&b, &f, "message", msg ? msg : "");
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
}

/* ------------------------------------------------------------------------- */
/* backups                                                                   */

static void handle_backups_list(const web_cfg_t *cfg, http_res_t *res) {
    ctl_result_t r;
    memset(&r, 0, sizeof(r));
    const char *args[] = {"backup-list", NULL};
    int rc = ctl_run(cfg->ctl, args, 15000, &r);
    if (rc < 0 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "无法读取备份列表");
        return;
    }
    jbuf_t arr;
    jbuf_init(&arr);
    jbuf_append(&arr, "[");
    int count = 0;
    const char *out = r.out ? r.out : "";
    size_t len = r.out_len;
    size_t pos = 0;
    while (pos < len) {
        size_t end = pos;
        while (end < len && out[end] != '\n') end++;
        size_t ll = end - pos;
        char line[2048];
        if (ll >= sizeof(line)) ll = sizeof(line) - 1;
        memcpy(line, out + pos, ll);
        line[ll] = '\0';
        if (ll > 0 && line[ll - 1] == '\r') line[ll - 1] = '\0';
        if (strncmp(line, "backup|", 7) == 0) {
            char parts[12][1024];
            int np = split_pipe(line, parts, 12);
            if (np >= 6) {
                int stock = 0;
                const char *source = "";
                for (int i = 6; i < np; i++) {
                    if (strncmp(parts[i], "stock=", 6) == 0)
                        stock = strcmp(parts[i] + 6, "1") == 0;
                    else if (strncmp(parts[i], "source=", 7) == 0)
                        source = parts[i] + 7;
                }
                if (count > 0) jbuf_append(&arr, ",");
                int f = 1;
                jbuf_append(&arr, "{");
                jb_kv_str(&arr, &f, "name", parts[1]);
                jb_kv_str(&arr, &f, "partition", parts[2]);
                jb_kv_ll(&arr, &f, "size", strtoll(parts[3], NULL, 10));
                jb_kv_str(&arr, &f, "md5", parts[4]);
                jb_kv_ll(&arr, &f, "mtime", strtoll(parts[5], NULL, 10));
                jb_kv_bool(&arr, &f, "stock", stock);
                jb_kv_str(&arr, &f, "path", source);
                jb_kv_str(&arr, &f, "source", source);
                jbuf_append(&arr, "}");
                count++;
            }
        }
        pos = end + 1;
    }
    jbuf_append(&arr, "]");
    jbuf_t b;
    jbuf_init(&b);
    jbuf_append(&b, "{\"ok\":true,\"backups\":");
    jbuf_append_n(&b, arr.data ? arr.data : "[]", arr.len);
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
    jbuf_free(&arr);
    ctl_result_free(&r);
}

static int backups_lookup(const web_cfg_t *cfg, const char *name, char *part_out,
                          size_t part_cap, char *source_out, size_t source_cap) {
    ctl_result_t r;
    memset(&r, 0, sizeof(r));
    const char *args[] = {"backup-list", NULL};
    int rc = ctl_run(cfg->ctl, args, 15000, &r);
    if (rc < 0 || r.timed_out) {
        ctl_result_free(&r);
        return -1;
    }
    int found = 0;
    const char *out = r.out ? r.out : "";
    size_t len = r.out_len;
    size_t pos = 0;
    while (pos < len) {
        size_t end = pos;
        while (end < len && out[end] != '\n') end++;
        size_t ll = end - pos;
        char line[2048];
        if (ll >= sizeof(line)) ll = sizeof(line) - 1;
        memcpy(line, out + pos, ll);
        line[ll] = '\0';
        if (ll > 0 && line[ll - 1] == '\r') line[ll - 1] = '\0';
        if (strncmp(line, "backup|", 7) == 0 && !found) {
            char parts[12][1024];
            int np = split_pipe(line, parts, 12);
            if (np >= 6 && strcmp(parts[1], name) == 0) {
                if (part_out) copy_field(part_out, part_cap, parts[2]);
                const char *src = "";
                for (int i = 6; i < np; i++) {
                    if (strncmp(parts[i], "source=", 7) == 0) src = parts[i] + 7;
                }
                if (source_out) copy_field(source_out, source_cap, src);
                found = 1;
            }
        }
        pos = end + 1;
    }
    ctl_result_free(&r);
    return found ? 0 : -2;
}

static void handle_backups_create(const web_cfg_t *cfg, http_req_t *req, http_res_t *res) {
    jobj_t obj;
    char *buf = NULL;
    if (read_json_body(cfg, req, res, &obj, &buf) < 0) return;
    const char *partition = NULL, *dest = NULL, *name = NULL;
    int has_part = json_get_str(&obj, "partition", &partition) && *partition;
    int has_dest = json_get_str(&obj, "dest", &dest) && *dest;
    int has_name = json_get_str(&obj, "name", &name) && *name;
    int overwrite = json_get_truthy(&obj, "overwrite");
    if (!has_part || !has_dest) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 400, "bad-request", "缺少 partition 或 dest");
        return;
    }
    if (!target_valid(partition)) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 400, "bad-target", token_msg("bad-target"));
        return;
    }
    if (strcmp(dest, "cache") != 0 && strcmp(dest, "stream") != 0) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 400, "bad-dest", token_msg("bad-dest"));
        return;
    }
    if (strcmp(dest, "cache") == 0 && strcmp(partition, "system") == 0) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 400, "stream-only", token_msg("stream-only"));
        return;
    }
    if (has_name && !name_valid(name)) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 400, "bad-name", token_msg("bad-name"));
        return;
    }
    char part_c[32], dest_c[16], name_c[160];
    copy_field(part_c, sizeof(part_c), partition);
    copy_field(dest_c, sizeof(dest_c), dest);
    if (has_name) copy_field(name_c, sizeof(name_c), name);
    else name_c[0] = '\0';
    json_object_free(&obj);
    free(buf);

    char dest_arg[32], name_arg[192];
    snprintf(dest_arg, sizeof(dest_arg), "dest=%s", dest_c);
    const char *args[10];
    int ai = 0;
    args[ai++] = "backup-start";
    args[ai++] = part_c;
    args[ai++] = dest_arg;
    if (name_c[0]) {
        snprintf(name_arg, sizeof(name_arg), "name=%s", name_c);
        args[ai++] = name_arg;
    }
    if (overwrite) args[ai++] = "overwrite=1";
    args[ai++] = "owner=web";
    args[ai] = NULL;

    ctl_result_t r;
    ctl_kv_map_t m;
    int rc = ctl_kv_cmd(cfg, args, 60000, &r, &m);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "备份请求失败");
        return;
    }
    if (kv_is_lock_busy(&m)) {
        ctl_result_free(&r);
        send_lock_error_map(cfg, res, &m);
        return;
    }
    int ok = ctl_kv_bool(&m, "ok");
    const char *err = ctl_kv_get(&m, "error");
    if (!ok) {
        ctl_result_free(&r);
        send_token_error(res, err ? err : "io-error", NULL, NULL);
        return;
    }
    const char *opid = ctl_kv_get(&m, "opid");
    const char *mname = ctl_kv_get(&m, "name");
    const char *state = ctl_kv_get(&m, "state");
    long long total = ctl_kv_get_ll(&m, "total", 0);
    const char *tok = ctl_kv_get(&m, "token");
    long long expires_in = ctl_kv_get_ll(&m, "expires_in", 300);
    char token_copy[160];
    copy_field(token_copy, sizeof(token_copy), tok ? tok : "");
    char name_copy[160];
    copy_field(name_copy, sizeof(name_copy), (mname && *mname) ? mname : name_c);
    char opid_copy[80];
    copy_field(opid_copy, sizeof(opid_copy), opid ? opid : "");
    char state_copy[32];
    copy_field(state_copy, sizeof(state_copy), (state && *state) ? state : "running");
    ctl_result_free(&r);

    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    if (strcmp(dest_c, "stream") == 0) {
        char dl[256];
        snprintf(dl, sizeof(dl), "/api/backups/stream?token=%s", token_copy);
        jb_kv_str(&b, &f, "state", strcmp(state_copy, "offer") == 0 ? "offer" : state_copy);
        jb_kv_str(&b, &f, "opid", opid_copy);
        jb_kv_str(&b, &f, "partition", part_c);
        jb_kv_str(&b, &f, "dest", "stream");
        jb_kv_str(&b, &f, "name", name_copy);
        jb_kv_ll(&b, &f, "total", total);
        jb_kv_str(&b, &f, "download_url", dl);
        jb_kv_ll(&b, &f, "expires_in", expires_in);
        jb_kv_str(&b, &f, "owner", "web");
    } else {
        jb_kv_str(&b, &f, "state", strcmp(state_copy, "idle") == 0 ? "running" : state_copy);
        jb_kv_str(&b, &f, "opid", opid_copy);
        jb_kv_str(&b, &f, "partition", part_c);
        jb_kv_str(&b, &f, "dest", "cache");
        jb_kv_str(&b, &f, "name", name_copy);
        jb_kv_ll(&b, &f, "total", total);
        jb_kv_str(&b, &f, "owner", "web");
    }
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
}

static void handle_backup_status(const web_cfg_t *cfg, http_res_t *res) {
    ctl_result_t r;
    ctl_kv_map_t m;
    const char *args[] = {"backup-status", NULL};
    int rc = ctl_kv_cmd(cfg, args, 8000, &r, &m);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "无法读取备份状态");
        return;
    }
    ctl_result_free(&r);
    lock_info_t li;
    get_lock_info(cfg, &li);
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    append_backup_fields(&b, &f, &m);
    jbuf_append(&b, ",\"lock\":");
    build_lock_object(&b, &li);
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
}

static int parse_stream_error_token(const char *errbuf, char *out, size_t cap) {
    if (!errbuf) return 0;
    const char *p = strstr(errbuf, "error=");
    if (!p) return 0;
    p += 6;
    size_t i = 0;
    while (p[i] && p[i] != '\n' && p[i] != '\r' && p[i] != ' ' && i + 1 < cap) {
        out[i] = p[i];
        i++;
    }
    out[i] = '\0';
    return out[0] != '\0';
}

static void handle_stream_get(const web_cfg_t *cfg, http_req_t *req, http_res_t *res) {
    char token[160];
    int qrc = http_query_get(req->query, "token", token, sizeof(token));
    if (qrc < 0 || qrc == 0 || !token[0] || strlen(token) > 128) {
        http_send_error(res, 400, "bad-token", token_msg("bad-token"));
        return;
    }
    for (const char *p = token; *p; p++) {
        char c = *p;
        if (!((c >= 'a' && c <= 'f') || (c >= '0' && c <= '9') ||
              (c >= 'A' && c <= 'F'))) {
            http_send_error(res, 400, "bad-token", token_msg("bad-token"));
            return;
        }
    }
    ctl_result_t r;
    ctl_kv_map_t m;
    const char *a_bs[] = {"backup-status", NULL};
    int rc = ctl_kv_cmd(cfg, a_bs, 8000, &r, &m);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "无法读取备份状态");
        return;
    }
    ctl_result_free(&r);
    const char *state = ctl_kv_get(&m, "state");
    const char *stok = ctl_kv_get(&m, "token");
    if (!state || strcmp(state, "offer") != 0 || !stok || strcmp(stok, token) != 0) {
        http_send_error(res, 409, "bad-token", token_msg("bad-token"));
        return;
    }
    char part[32], name[160];
    copy_field(part, sizeof(part), ctl_kv_get(&m, "partition"));
    copy_field(name, sizeof(name), ctl_kv_get(&m, "name"));
    long long total = ctl_kv_get_ll(&m, "total", 0);
    if (!target_valid(part) || total <= 0) {
        http_send_error(res, 500, "ctl-failed", "备份参数不完整");
        return;
    }
    if (!name_valid(name)) {
        time_t now = time(NULL);
        struct tm tmv;
        localtime_r(&now, &tmv);
        char ts[32];
        strftime(ts, sizeof(ts), "%Y%m%d-%H%M%S", &tmv);
        snprintf(name, sizeof(name), "%s-%s.img", part, ts);
    }

    int errpipe[2] = {-1, -1};
    if (pipe(errpipe) < 0) {
        http_send_error(res, 500, "io-error", "无法启动备份流");
        return;
    }
    const char *args[] = {"backup-stream-read", part, token, NULL};
    pid_t pid = -1;
    int outfd = -1;
    if (ctl_spawn_stream(cfg->ctl, args, errpipe[1], &pid, &outfd) < 0) {
        close(errpipe[0]);
        close(errpipe[1]);
        http_send_error(res, 500, "ctl-failed", "无法启动备份流");
        return;
    }
    close(errpipe[1]);

    /* Wait for the first bytes (or early failure). */
    unsigned char first[65536];
    ssize_t first_len = 0;
    int early_fail = 0;
    long long deadline_ms = 15000;
    struct timespec ts0;
    clock_gettime(CLOCK_MONOTONIC, &ts0);
    for (;;) {
        struct timespec tsn;
        clock_gettime(CLOCK_MONOTONIC, &tsn);
        long long elapsed = (long long)(tsn.tv_sec - ts0.tv_sec) * 1000LL +
                            (tsn.tv_nsec - ts0.tv_nsec) / 1000000LL;
        if (elapsed >= deadline_ms) {
            early_fail = 1;
            break;
        }
        struct pollfd pfd;
        pfd.fd = outfd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int pr = poll(&pfd, 1, (int)(deadline_ms - elapsed));
        if (pr < 0) {
            if (errno == EINTR) continue;
            early_fail = 1;
            break;
        }
        if (pr == 0) {
            early_fail = 1;
            break;
        }
        if (pfd.revents & (POLLIN | POLLHUP | POLLERR)) {
            ssize_t n = read(outfd, first, sizeof(first));
            if (n > 0) {
                first_len = n;
                break;
            }
            if (n == 0) {
                early_fail = 1;
                break;
            }
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) continue;
            early_fail = 1;
            break;
        }
    }
    if (early_fail) {
        int code = -1;
        ctl_terminate_wait(pid, 3000, &code);
        close(outfd);
        char errbuf[512] = "";
        ssize_t en = read(errpipe[0], errbuf, sizeof(errbuf) - 1);
        if (en > 0) errbuf[en] = '\0';
        close(errpipe[0]);
        char tok[64] = "";
        parse_stream_error_token(errbuf, tok, sizeof(tok));
        if (tok[0]) send_token_error(res, tok, NULL, NULL);
        else http_send_error(res, 500, "io-error", "流式备份启动失败");
        return;
    }

    char filename[180];
    snprintf(filename, sizeof(filename), "%s", name);
    char extra[1024];
    snprintf(extra, sizeof(extra),
             "Content-Disposition: attachment; filename=\"%s\"\r\n"
             "X-Netrec-Partition: %s\r\n",
             filename, part);
    http_send_headers(res, 200, "application/octet-stream", total, "no-store", extra);
    int aborted = 0;
    long long sent = 0;
    if (!res->head_only) {
        if (http_write_all(req->fd, first, (size_t)first_len) < 0) {
            aborted = 1;
        } else {
            sent += first_len;
        }
        while (!aborted) {
            if (sent >= total) {
                /* Drain until EOF to let ctl finish and compute md5. */
            }
            struct pollfd pfds[2];
            nfds_t npfds = 1;
            pfds[0].fd = outfd;
            pfds[0].events = POLLIN;
            pfds[0].revents = 0;
            if (sent < total) {
                pfds[1].fd = req->fd;
                pfds[1].events = POLLIN;
                pfds[1].revents = 0;
                npfds = 2;
            }
            int pr = poll(pfds, npfds, 1000);
            if (pr < 0) {
                if (errno == EINTR) continue;
                aborted = 1;
                break;
            }
            if (pr == 0) continue;
            if (npfds == 2) {
                if (pfds[1].revents & (POLLHUP | POLLERR | POLLNVAL)) {
                    aborted = 1;
                    break;
                }
                if (pfds[1].revents & POLLIN) {
                    char peek;
                    ssize_t pn = recv(req->fd, &peek, 1, MSG_PEEK);
                    if (pn <= 0) {
                        aborted = 1;
                        break;
                    }
                }
            }
            if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
                unsigned char buf[65536];
                ssize_t n = read(outfd, buf, sizeof(buf));
                if (n > 0) {
                    if (http_write_all(req->fd, buf, (size_t)n) < 0) {
                        aborted = 1;
                        break;
                    }
                    sent += n;
                } else if (n == 0) {
                    break;
                } else {
                    if (errno == EINTR) continue;
                    if (errno == EAGAIN || errno == EWOULDBLOCK) continue;
                    aborted = 1;
                    break;
                }
            }
        }
    }
    close(outfd);
    int child_code = -1;
    if (aborted) {
        ctl_terminate_wait(pid, 5000, &child_code);
        app_log(cfg, "stream aborted token=%s sent=%lld/%lld", token[0] ? "***" : "", sent, total);
    } else {
        if (ctl_wait_exit(pid, 20000, &child_code) < 0) {
            ctl_terminate_wait(pid, 3000, &child_code);
        }
    }
    char errbuf[512] = "";
    ssize_t en = read(errpipe[0], errbuf, sizeof(errbuf) - 1);
    if (en > 0) errbuf[en] = '\0';
    close(errpipe[0]);
    if (child_code != 0 || sent != total) {
        res->failed = 1;
        app_log(cfg, "stream finished code=%d sent=%lld total=%lld err=%.120s",
                child_code, sent, total, errbuf);
    }
}

static void handle_backup_cancel(const web_cfg_t *cfg, http_req_t *req, http_res_t *res,
                                 int stream_variant) {
    (void)req;
    lock_info_t li;
    get_lock_info(cfg, &li);
    if (!li.busy) {
        http_send_error(res, 409, "not-busy", "当前没有进行中的备份");
        return;
    }
    int is_backup = strcmp(li.op, "backup") == 0;
    int is_stream = strcmp(li.op, "backup-stream") == 0;
    if (!is_backup && !is_stream) {
        char lock_json[1024];
        lock_to_json_str(&li, lock_json, sizeof(lock_json));
        http_send_error_ex(res, 423, "lock-busy",
                           li.message[0] ? li.message : token_msg("lock-busy"),
                           lock_json, NULL, NULL);
        return;
    }
    int allowed = 0;
    if (stream_variant) {
        allowed = is_stream;
    } else {
        if (strcmp(li.owner, "web") == 0) allowed = 1;
        else if (is_stream) {
            /* allow cancelling a pending device offer */
            ctl_result_t r;
            ctl_kv_map_t m;
            const char *a[] = {"backup-status", NULL};
            ctl_kv_cmd(cfg, a, 8000, &r, &m);
            const char *st = ctl_kv_get(&m, "state");
            if (st && strcmp(st, "offer") == 0) allowed = 1;
            ctl_result_free(&r);
        }
    }
    if (!allowed) {
        char lock_json[1024];
        lock_to_json_str(&li, lock_json, sizeof(lock_json));
        http_send_error_ex(res, 423, "lock-busy",
                           li.message[0] ? li.message : token_msg("lock-busy"),
                           lock_json, NULL, NULL);
        return;
    }
    ctl_result_t r;
    ctl_kv_map_t m;
    const char *args[] = {"backup-cancel", NULL};
    int rc = ctl_kv_cmd(cfg, args, 15000, &r, &m);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "取消备份失败");
        return;
    }
    ctl_result_free(&r);
    const char *state = ctl_kv_get(&m, "state");
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    jb_kv_str(&b, &f, "state", (state && *state) ? state : "cancelled");
    jb_kv_str(&b, &f, "partition", ctl_kv_get(&m, "partition"));
    jb_kv_str(&b, &f, "name", ctl_kv_get(&m, "name"));
    jb_kv_str(&b, &f, "message", ctl_kv_get(&m, "message"));
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
}

static void handle_backup_download(const web_cfg_t *cfg, http_res_t *res, const char *name) {
    if (!name_valid(name)) {
        http_send_error(res, 400, "bad-name", token_msg("bad-name"));
        return;
    }
    char part[32], logical[1024];
    int rc = backups_lookup(cfg, name, part, sizeof(part), logical, sizeof(logical));
    if (rc == -1) {
        http_send_error(res, 500, "ctl-failed", "无法读取备份列表");
        return;
    }
    if (rc < 0) {
        http_send_error(res, 404, "not-found", token_msg("not-found"));
        return;
    }
    char path[2048];
    host_path(logical, path, sizeof(path));
    /* md5 from backup list */
    char md5[64] = "";
    {
        ctl_result_t r;
        memset(&r, 0, sizeof(r));
        const char *args[] = {"backup-list", NULL};
        if (ctl_run(cfg->ctl, args, 15000, &r) >= 0) {
            const char *out = r.out ? r.out : "";
            size_t len = r.out_len, pos = 0;
            while (pos < len) {
                size_t end = pos;
                while (end < len && out[end] != '\n') end++;
                size_t ll = end - pos;
                char line[2048];
                if (ll >= sizeof(line)) ll = sizeof(line) - 1;
                memcpy(line, out + pos, ll);
                line[ll] = '\0';
                if (ll > 0 && line[ll - 1] == '\r') line[ll - 1] = '\0';
                if (strncmp(line, "backup|", 7) == 0) {
                    char parts[12][1024];
                    int np = split_pipe(line, parts, 12);
                    if (np >= 6 && strcmp(parts[1], name) == 0) {
                        copy_field(md5, sizeof(md5), parts[4]);
                        break;
                    }
                }
                pos = end + 1;
            }
        }
        ctl_result_free(&r);
    }
    serve_file_download(res, path, name, md5);
}

static void handle_backup_delete(const web_cfg_t *cfg, http_res_t *res, const char *name) {
    if (!name_valid(name)) {
        http_send_error(res, 400, "bad-name", token_msg("bad-name"));
        return;
    }
    ctl_result_t r;
    ctl_kv_map_t m;
    const char *args[] = {"backup-delete", name, NULL};
    int rc = ctl_kv_cmd(cfg, args, 10000, &r, &m);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "删除备份失败");
        return;
    }
    if (kv_is_lock_busy(&m)) {
        ctl_result_free(&r);
        send_lock_error_map(cfg, res, &m);
        return;
    }
    int ok = ctl_kv_bool(&m, "ok");
    const char *err = ctl_kv_get(&m, "error");
    ctl_result_free(&r);
    if (ok) {
        jbuf_t b;
        jbuf_init(&b);
        int f = 1;
        jbuf_append(&b, "{");
        jb_kv_bool(&b, &f, "ok", 1);
        jb_kv_str(&b, &f, "name", name);
        jbuf_append(&b, "}");
        send_jbuf(res, 200, &b, NULL);
        jbuf_free(&b);
        return;
    }
    send_token_error(res, err ? err : "io-error", NULL, NULL);
}

/* ------------------------------------------------------------------------- */
/* restore                                                                   */

static void handle_restore_start(const web_cfg_t *cfg, http_req_t *req, http_res_t *res,
                                 const char *name) {
    if (!name_valid(name)) {
        http_send_error(res, 400, "bad-name", token_msg("bad-name"));
        return;
    }
    jobj_t obj;
    char *buf = NULL;
    if (read_json_body(cfg, req, res, &obj, &buf) < 0) return;
    const char *partition = NULL;
    int has_part = json_get_str(&obj, "partition", &partition) && *partition;
    int confirm = json_get_truthy(&obj, "confirm");
    int danger = json_get_truthy(&obj, "danger_ack");
    char part_c[32];
    if (has_part) {
        copy_field(part_c, sizeof(part_c), partition);
    } else {
        char inferred[32] = "";
        if (backups_lookup(cfg, name, inferred, sizeof(inferred), NULL, 0) == 0 && inferred[0])
            copy_field(part_c, sizeof(part_c), inferred);
        else
            part_c[0] = '\0';
    }
    json_object_free(&obj);
    free(buf);
    if (!part_c[0] || !target_valid(part_c)) {
        http_send_error(res, 400, "bad-target", token_msg("bad-target"));
        return;
    }
    if (!confirm) {
        http_send_error(res, 400, "confirm-required", token_msg("confirm-required"));
        return;
    }
    if (strcmp(part_c, "system") == 0 && !danger) {
        http_send_error(res, 400, "danger-ack-required", token_msg("danger-ack-required"));
        return;
    }
    const char *args[10];
    int ai = 0;
    args[ai++] = "restore-start";
    args[ai++] = name;
    args[ai++] = part_c;
    args[ai++] = "confirm=1";
    if (danger) args[ai++] = "danger_ack=1";
    args[ai++] = "owner=web";
    args[ai] = NULL;
    ctl_result_t r;
    ctl_kv_map_t m;
    int rc = ctl_kv_cmd(cfg, args, 60000, &r, &m);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "恢复请求失败");
        return;
    }
    if (kv_is_lock_busy(&m)) {
        ctl_result_free(&r);
        send_lock_error_map(cfg, res, &m);
        return;
    }
    int ok = ctl_kv_bool(&m, "ok");
    const char *err = ctl_kv_get(&m, "error");
    if (!ok || rc != 0) {
        ctl_result_free(&r);
        send_token_error(res, err ? err : "io-error", NULL, NULL);
        return;
    }
    const char *opid = ctl_kv_get(&m, "opid");
    const char *state = ctl_kv_get(&m, "state");
    const char *mname = ctl_kv_get(&m, "name");
    const char *mpart = ctl_kv_get(&m, "partition");
    long long total = ctl_kv_get_ll(&m, "total", 0);
    char opid_c[80], state_c[32], name2[160], part2[32];
    copy_field(opid_c, sizeof(opid_c), opid ? opid : "");
    copy_field(state_c, sizeof(state_c), (state && *state) ? state : "running");
    copy_field(name2, sizeof(name2), (mname && *mname) ? mname : name);
    copy_field(part2, sizeof(part2), (mpart && *mpart) ? mpart : part_c);
    ctl_result_free(&r);
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    jb_kv_str(&b, &f, "opid", opid_c);
    jb_kv_str(&b, &f, "state", state_c);
    jb_kv_str(&b, &f, "name", name2);
    jb_kv_str(&b, &f, "partition", part2);
    jb_kv_ll(&b, &f, "total", total);
    jb_kv_str(&b, &f, "owner", "web");
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
}

static void handle_restore_status(const web_cfg_t *cfg, http_res_t *res) {
    ctl_result_t r;
    ctl_kv_map_t m;
    const char *args[] = {"restore-status", NULL};
    int rc = ctl_kv_cmd(cfg, args, 8000, &r, &m);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "无法读取恢复状态");
        return;
    }
    ctl_result_free(&r);
    lock_info_t li;
    get_lock_info(cfg, &li);
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    append_restore_fields(&b, &f, &m);
    jbuf_append(&b, ",\"lock\":");
    build_lock_object(&b, &li);
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
}

static void handle_restore_cancel(const web_cfg_t *cfg, http_res_t *res) {
    lock_info_t li;
    get_lock_info(cfg, &li);
    if (!li.busy) {
        http_send_error(res, 409, "not-busy", "当前没有进行中的恢复");
        return;
    }
    if (strcmp(li.op, "restore") != 0 || strcmp(li.owner, "web") != 0) {
        char lock_json[1024];
        lock_to_json_str(&li, lock_json, sizeof(lock_json));
        http_send_error_ex(res, 423, "lock-busy",
                           li.message[0] ? li.message : token_msg("lock-busy"),
                           lock_json, NULL, NULL);
        return;
    }
    ctl_result_t r;
    ctl_kv_map_t m;
    const char *args[] = {"restore-cancel", NULL};
    int rc = ctl_kv_cmd(cfg, args, 10000, &r, &m);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "取消恢复失败");
        return;
    }
    ctl_result_free(&r);
    const char *state = ctl_kv_get(&m, "state");
    const char *msg = ctl_kv_get(&m, "message");
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    jb_kv_str(&b, &f, "state", (state && *state) ? state : "cancelled");
    jb_kv_ll(&b, &f, "percent", ctl_kv_get_ll(&m, "percent", 0));
    jb_kv_ll(&b, &f, "written", ctl_kv_get_ll(&m, "written", 0));
    jb_kv_ll(&b, &f, "total", ctl_kv_get_ll(&m, "total", 0));
    jb_kv_str(&b, &f, "name", ctl_kv_get(&m, "name"));
    jb_kv_str(&b, &f, "partition", ctl_kv_get(&m, "partition"));
    jb_kv_str(&b, &f, "message", msg ? msg : "");
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
}

/* ------------------------------------------------------------------------- */
/* logs / dmesg / prefs                                                      */

static const char *normalize_log_source(const char *s) {
    if (!s) return NULL;
    if (strcmp(s, "netrec") == 0 || strcmp(s, "/tmp/netrec.log") == 0) return "netrec";
    if (strcmp(s, "gui") == 0 || strcmp(s, "/cache/nura-gui.log") == 0) return "gui";
    if (strcmp(s, "ctl") == 0 || strcmp(s, "/tmp/netrec/netrec-ctl.log") == 0 ||
        strcmp(s, "netrec-ctl.log") == 0) return "ctl";
    if (strcmp(s, "web") == 0 || strcmp(s, "/tmp/netrec-web.log") == 0) return "web";
    return NULL;
}

static int log_total_lines(const web_cfg_t *cfg, const char *id, long long *total_out) {
    ctl_result_t r;
    memset(&r, 0, sizeof(r));
    const char *args[] = {"log-list", NULL};
    if (ctl_run(cfg->ctl, args, 8000, &r) < 0 || r.timed_out) {
        ctl_result_free(&r);
        return -1;
    }
    int found = 0;
    const char *out = r.out ? r.out : "";
    size_t len = r.out_len, pos = 0;
    while (pos < len) {
        size_t end = pos;
        while (end < len && out[end] != '\n') end++;
        size_t ll = end - pos;
        char line[1024];
        if (ll >= sizeof(line)) ll = sizeof(line) - 1;
        memcpy(line, out + pos, ll);
        line[ll] = '\0';
        if (ll > 0 && line[ll - 1] == '\r') line[ll - 1] = '\0';
        if (strncmp(line, "log|", 4) == 0) {
            char parts[8][1024];
            int np = split_pipe(line, parts, 8);
            if (np >= 5 && strcmp(parts[1], id) == 0) {
                *total_out = strtoll(parts[4], NULL, 10);
                found = 1;
                break;
            }
        }
        pos = end + 1;
    }
    ctl_result_free(&r);
    return found ? 0 : -1;
}

static size_t count_lines(const char *s, size_t len) {
    size_t lines = 0;
    for (size_t i = 0; i < len; i++) {
        if (s[i] == '\n') lines++;
    }
    if (len > 0 && s[len - 1] != '\n') lines++;
    return lines;
}

static void handle_logs(const web_cfg_t *cfg, http_req_t *req, http_res_t *res) {
    char srcbuf[128];
    const char *src = "netrec";
    if (http_query_get(req->query, "source", srcbuf, sizeof(srcbuf)) == 1) src = srcbuf;
    else if (strstr(req->query, "source=")) {
        http_send_error(res, 400, "bad-source", "日志来源不合法");
        return;
    }
    const char *id = normalize_log_source(src);
    if (!id) {
        http_send_error(res, 400, "bad-source", "日志来源不合法");
        return;
    }
    char lbuf[32];
    long long lines_req = 200;
    if (http_query_get(req->query, "lines", lbuf, sizeof(lbuf)) == 1) {
        char *end = NULL;
        long long v = strtoll(lbuf, &end, 10);
        if (!end || *end != '\0' || v < 1 || v > 5000) {
            http_send_error(res, 400, "bad-request", "lines 参数不合法");
            return;
        }
        lines_req = v;
    } else if (strstr(req->query, "lines=")) {
        http_send_error(res, 400, "bad-request", "lines 参数不合法");
        return;
    }
    char lstr[32];
    snprintf(lstr, sizeof(lstr), "%lld", lines_req);
    ctl_result_t r;
    memset(&r, 0, sizeof(r));
    const char *args[] = {"log-read", id, lstr, NULL};
    int rc = ctl_run(cfg->ctl, args, 10000, &r);
    if (rc < 0 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "无法读取日志");
        return;
    }
    size_t text_len = r.out_len;
    const char *text = r.out ? r.out : "";
    int want_text = req->accept[0] && strstr(req->accept, "text/plain") != NULL;
    if (want_text) {
        http_send_headers(res, 200, "text/plain; charset=utf-8", (long long)text_len,
                          "no-store", NULL);
        if (!res->head_only && text_len > 0 && !res->failed) {
            if (http_write_all(res->fd, text, text_len) < 0) res->failed = 1;
        }
        ctl_result_free(&r);
        return;
    }
    long long total = 0;
    if (log_total_lines(cfg, id, &total) < 0) total = (long long)count_lines(text, text_len);
    long long returned = (long long)count_lines(text, text_len);
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    jb_kv_str(&b, &f, "source", id);
    jb_kv_ll(&b, &f, "lines", returned);
    jb_kv_ll(&b, &f, "total", total);
    if (req->accept[0] && strstr(req->accept, "application/json") == NULL &&
        strstr(req->accept, "*/*") == NULL) {
        /* default JSON anyway */
    }
    jbuf_append(&b, ",\"text\":");
    jbuf_append_escaped(&b, text);
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
    ctl_result_free(&r);
}

static void handle_logs_sources(const web_cfg_t *cfg, http_res_t *res) {
    ctl_result_t r;
    memset(&r, 0, sizeof(r));
    const char *args[] = {"log-list", NULL};
    int rc = ctl_run(cfg->ctl, args, 10000, &r);
    if (rc < 0 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "无法读取日志源");
        return;
    }
    jbuf_t arr;
    jbuf_init(&arr);
    jbuf_append(&arr, "[");
    int count = 0;
    const char *out = r.out ? r.out : "";
    size_t len = r.out_len, pos = 0;
    while (pos < len) {
        size_t end = pos;
        while (end < len && out[end] != '\n') end++;
        size_t ll = end - pos;
        char line[1024];
        if (ll >= sizeof(line)) ll = sizeof(line) - 1;
        memcpy(line, out + pos, ll);
        line[ll] = '\0';
        if (ll > 0 && line[ll - 1] == '\r') line[ll - 1] = '\0';
        if (strncmp(line, "log|", 4) == 0) {
            char parts[8][1024];
            int np = split_pipe(line, parts, 8);
            if (np >= 5) {
                if (count > 0) jbuf_append(&arr, ",");
                int f = 1;
                jbuf_append(&arr, "{");
                jb_kv_str(&arr, &f, "id", parts[1]);
                jb_kv_str(&arr, &f, "path", parts[2]);
                jb_kv_ll(&arr, &f, "size", strtoll(parts[3], NULL, 10));
                jb_kv_ll(&arr, &f, "lines", strtoll(parts[4], NULL, 10));
                jbuf_append(&arr, "}");
                count++;
            }
        }
        pos = end + 1;
    }
    jbuf_append(&arr, "]");
    jbuf_t b;
    jbuf_init(&b);
    jbuf_append(&b, "{\"ok\":true,\"sources\":");
    jbuf_append_n(&b, arr.data ? arr.data : "[]", arr.len);
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
    jbuf_free(&arr);
    ctl_result_free(&r);
}

static void handle_logs_download(const web_cfg_t *cfg, http_req_t *req, http_res_t *res) {
    char srcbuf[128];
    const char *src = NULL;
    int has_src = http_query_get(req->query, "source", srcbuf, sizeof(srcbuf)) == 1;
    if (strstr(req->query, "source=") && !has_src) {
        http_send_error(res, 400, "bad-source", "日志来源不合法");
        return;
    }
    if (has_src) src = srcbuf;
    const char *id = NULL;
    int all = 0;
    if (!src || strcmp(src, "all") == 0) {
        all = 1;
    } else {
        id = normalize_log_source(src);
        if (!id) {
            http_send_error(res, 400, "bad-source", "日志来源不合法");
            return;
        }
    }
    jbuf_t b;
    jbuf_init(&b);
    if (all) {
        const char *ids[] = {"netrec", "gui", "ctl", "web"};
        const char *paths[] = {"/tmp/netrec.log", "/cache/nura-gui.log",
                               "/tmp/netrec/netrec-ctl.log", "/tmp/netrec-web.log"};
        for (int i = 0; i < 4; i++) {
            ctl_result_t r;
            memset(&r, 0, sizeof(r));
            const char *args[] = {"log-read", ids[i], "0", NULL};
            if (ctl_run(cfg->ctl, args, 10000, &r) >= 0 && !r.timed_out) {
                jbuf_appendf(&b, "===== %s (%s) =====\n", ids[i], paths[i]);
                if (r.out && r.out_len) jbuf_append_n(&b, r.out, r.out_len);
                if (b.len > 0 && b.data[b.len - 1] != '\n') jbuf_append(&b, "\n");
            }
            ctl_result_free(&r);
        }
    } else {
        ctl_result_t r;
        memset(&r, 0, sizeof(r));
        const char *args[] = {"log-read", id, "0", NULL};
        int rc = ctl_run(cfg->ctl, args, 15000, &r);
        if (rc < 0 || r.timed_out) {
            ctl_result_free(&r);
            jbuf_free(&b);
            http_send_error(res, 500, "ctl-failed", "无法读取日志");
            return;
        }
        if (r.out && r.out_len) jbuf_append_n(&b, r.out, r.out_len);
        ctl_result_free(&r);
    }
    char fname[64];
    if (all) snprintf(fname, sizeof(fname), "netrec-logs.txt");
    else snprintf(fname, sizeof(fname), "%s.log", id);
    char extra[256];
    snprintf(extra, sizeof(extra),
             "Content-Disposition: attachment; filename=\"%s\"\r\n", fname);
    http_send_headers(res, 200, "text/plain; charset=utf-8", (long long)b.len,
                      "no-store", extra);
    if (!res->head_only && b.len > 0 && !res->failed) {
        if (http_write_all(res->fd, b.data, b.len) < 0) res->failed = 1;
    }
    jbuf_free(&b);
}

static void handle_dmesg(const web_cfg_t *cfg, http_req_t *req, http_res_t *res) {
    char lbuf[32];
    long long n = 40;
    if (http_query_get(req->query, "lines", lbuf, sizeof(lbuf)) == 1) {
        char *end = NULL;
        long long v = strtoll(lbuf, &end, 10);
        if (!end || *end != '\0' || v < 1 || v > 500) {
            http_send_error(res, 400, "bad-request", "lines 参数不合法");
            return;
        }
        n = v;
    }
    char nstr[32];
    snprintf(nstr, sizeof(nstr), "%lld", n);
    ctl_result_t r;
    memset(&r, 0, sizeof(r));
    const char *args[] = {"dmesg-summary", nstr, NULL};
    int rc = ctl_run(cfg->ctl, args, 10000, &r);
    if (rc < 0 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "无法读取系统日志");
        return;
    }
    size_t len = r.out_len;
    const char *text = r.out ? r.out : "";
    int want_text = req->accept[0] && strstr(req->accept, "text/plain") != NULL;
    if (want_text) {
        http_send_headers(res, 200, "text/plain; charset=utf-8", (long long)len,
                          "no-store", NULL);
        if (!res->head_only && len > 0 && !res->failed) {
            if (http_write_all(res->fd, text, len) < 0) res->failed = 1;
        }
        ctl_result_free(&r);
        return;
    }
    jbuf_t arr;
    jbuf_init(&arr);
    jbuf_append(&arr, "[");
    int count = 0;
    size_t pos = 0;
    while (pos < len) {
        size_t end = pos;
        while (end < len && text[end] != '\n') end++;
        size_t ll = end - pos;
        if (ll > 0 && text[pos + ll - 1] == '\r') ll--;
        if (ll > 0) {
            if (count > 0) jbuf_append(&arr, ",");
            char line[2048];
            size_t c = ll < sizeof(line) - 1 ? ll : sizeof(line) - 1;
            memcpy(line, text + pos, c);
            line[c] = '\0';
            jbuf_append_escaped(&arr, line);
            count++;
        }
        pos = end + 1;
    }
    jbuf_append(&arr, "]");
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    jb_kv_str(&b, &f, "source", "dmesg");
    jbuf_append(&b, ",\"text\":");
    jbuf_append_escaped(&b, text);
    jbuf_append(&b, ",\"lines\":");
    jbuf_append_n(&b, arr.data ? arr.data : "[]", arr.len);
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
    jbuf_free(&arr);
    ctl_result_free(&r);
}

static void handle_prefs_get(const web_cfg_t *cfg, http_res_t *res) {
    ctl_result_t r;
    ctl_kv_map_t m;
    const char *args[] = {"ui-prefs", NULL};
    int rc = ctl_kv_cmd(cfg, args, 8000, &r, &m);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "无法读取偏好设置");
        return;
    }
    ctl_result_free(&r);
    const char *theme = ctl_kv_get(&m, "theme");
    const char *lang = ctl_kv_get(&m, "lang");
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    jb_kv_str(&b, &f, "theme", (theme && *theme) ? theme : "dark");
    jb_kv_str(&b, &f, "lang", (lang && *lang) ? lang : "zh");
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
}

static void handle_prefs_put(const web_cfg_t *cfg, http_req_t *req, http_res_t *res) {
    jobj_t obj;
    char *buf = NULL;
    if (read_json_body(cfg, req, res, &obj, &buf) < 0) return;
    const char *theme = NULL, *lang = NULL;
    int has_t = json_get_str(&obj, "theme", &theme);
    int has_l = json_get_str(&obj, "lang", &lang);
    if (!has_t && !has_l) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 400, "bad-request", "缺少 theme 或 lang");
        return;
    }
    const char *args[5];
    int ai = 0;
    char targ[64], larg[64];
    args[ai++] = "ui-prefs-set";
    if (has_t) {
        if (strcmp(theme, "dark") != 0 && strcmp(theme, "light") != 0) {
            json_object_free(&obj);
            free(buf);
            http_send_error(res, 400, "bad-value", "theme 取值不合法");
            return;
        }
        snprintf(targ, sizeof(targ), "theme=%s", theme);
        args[ai++] = targ;
    }
    if (has_l) {
        if (strcmp(lang, "zh") != 0 && strcmp(lang, "en") != 0) {
            json_object_free(&obj);
            free(buf);
            http_send_error(res, 400, "bad-value", "lang 取值不合法");
            return;
        }
        snprintf(larg, sizeof(larg), "lang=%s", lang);
        args[ai++] = larg;
    }
    args[ai] = NULL;
    json_object_free(&obj);
    free(buf);
    ctl_result_t r;
    ctl_kv_map_t m;
    int rc = ctl_kv_cmd(cfg, args, 8000, &r, &m);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "保存偏好设置失败");
        return;
    }
    int ok = ctl_kv_bool(&m, "ok");
    const char *err = ctl_kv_get(&m, "error");
    const char *mt = ctl_kv_get(&m, "theme");
    const char *ml = ctl_kv_get(&m, "lang");
    ctl_result_free(&r);
    if (!ok) {
        send_token_error(res, err ? err : "bad-request", NULL, NULL);
        return;
    }
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    jb_kv_str(&b, &f, "theme", mt ? mt : "");
    jb_kv_str(&b, &f, "lang", ml ? ml : "");
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
}

/* ------------------------------------------------------------------------- */
/* reboot                                                                    */

static void handle_reboot(const web_cfg_t *cfg, http_req_t *req, http_res_t *res) {
    jobj_t obj;
    char *buf = NULL;
    if (read_json_body(cfg, req, res, &obj, &buf) < 0) return;
    const char *target = "system";
    int has_t = json_get_str(&obj, "target", &target);
    int confirm = json_get_truthy(&obj, "confirm");
    if (!has_t || !*target) target = "system";
    if (strcmp(target, "system") != 0 && strcmp(target, "recovery") != 0) {
        json_object_free(&obj);
        free(buf);
        http_send_error(res, 400, "bad-target", token_msg("bad-target"));
        return;
    }
    char target_c[32];
    copy_field(target_c, sizeof(target_c), target);
    json_object_free(&obj);
    free(buf);
    if (!confirm) {
        http_send_error(res, 400, "confirm-required", token_msg("confirm-required"));
        return;
    }
    ctl_result_t r;
    ctl_kv_map_t m;
    const char *args[] = {"reboot", target_c, NULL};
    int rc = ctl_kv_cmd(cfg, args, 15000, &r, &m);
    if (rc == -100 || r.timed_out) {
        ctl_result_free(&r);
        http_send_error(res, 500, "ctl-failed", "重启请求失败");
        return;
    }
    if (kv_is_lock_busy(&m)) {
        ctl_result_free(&r);
        send_lock_error_map(cfg, res, &m);
        return;
    }
    const char *err = ctl_kv_get(&m, "error");
    if (rc != 0 || (err && *err)) {
        char msg[256];
        copy_field(msg, sizeof(msg), (err && *err) ? err : "重启执行失败");
        ctl_result_free(&r);
        http_send_error(res, 500, "reboot-failed", msg);
        return;
    }
    ctl_result_free(&r);
    jbuf_t b;
    jbuf_init(&b);
    int f = 1;
    jbuf_append(&b, "{");
    jb_kv_bool(&b, &f, "ok", 1);
    jb_kv_str(&b, &f, "target", target_c);
    jb_kv_bool(&b, &f, "reboot", 1);
    jbuf_append(&b, "}");
    send_jbuf(res, 200, &b, NULL);
    jbuf_free(&b);
}

/* ------------------------------------------------------------------------- */
/* router                                                                    */

static int match_name(const char *path, const char *prefix, const char *suffix,
                      char *name, size_t cap) {
    size_t plen = strlen(prefix);
    if (strncmp(path, prefix, plen) != 0) return 0;
    const char *rest = path + plen;
    size_t rlen = strlen(rest);
    size_t slen = suffix ? strlen(suffix) : 0;
    if (slen > 0) {
        if (rlen <= slen || strcmp(rest + rlen - slen, suffix) != 0) return 0;
        rlen -= slen;
    }
    if (rlen == 0 || rlen >= cap) return 0;
    if (memchr(rest, '/', rlen) != NULL) return 0;
    memcpy(name, rest, rlen);
    name[rlen] = '\0';
    return 1;
}

int api_handle(const web_cfg_t *cfg, http_req_t *req, http_res_t *res) {
    const char *path = req->path;
    int is_get = strcmp(req->method, "GET") == 0;
    int is_head = strcmp(req->method, "HEAD") == 0;
    int is_post = strcmp(req->method, "POST") == 0;
    int is_put = strcmp(req->method, "PUT") == 0;
    int is_del = strcmp(req->method, "DELETE") == 0;

    /* public session endpoints */
    if (strcmp(path, "/api/session") == 0) {
        if (is_post) handle_session_post(cfg, req, res);
        else if (is_get || is_head) handle_session_get(req, res);
        else if (is_del) handle_session_delete(req, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }

    char sid[128];
    if (!req_session(req, sid, sizeof(sid))) {
        http_send_error(res, 401, "unauthorized", "请先登录");
        return 0;
    }

    if (strcmp(path, "/api/status") == 0) {
        if (is_get || is_head) handle_status(cfg, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/version") == 0) {
        if (is_get || is_head) handle_version(cfg, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/reboot") == 0) {
        if (is_post) handle_reboot(cfg, req, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/wifi") == 0) {
        if (is_get || is_head) handle_wifi_get(cfg, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/wifi/scan") == 0) {
        if (is_post) handle_wifi_scan(cfg, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/wifi/connect") == 0) {
        if (is_post) handle_wifi_connect(cfg, req, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/wifi/disconnect") == 0) {
        if (is_post) handle_wifi_disconnect(cfg, req, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/images") == 0) {
        if (is_get || is_head) handle_images_list(cfg, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/images/upload") == 0) {
        if (is_post) handle_upload(cfg, req, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/flash/check") == 0) {
        if (is_post) handle_flash_check(cfg, req, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/flash/start") == 0) {
        if (is_post) handle_flash_start(cfg, req, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/flash/status") == 0) {
        if (is_get || is_head) handle_flash_status(cfg, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/flash/cancel") == 0) {
        if (is_post) handle_flash_cancel(cfg, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/backups") == 0) {
        if (is_get || is_head) handle_backups_list(cfg, res);
        else if (is_post) handle_backups_create(cfg, req, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/backups/stream") == 0) {
        if (is_get || is_head) handle_stream_get(cfg, req, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/backups/stream-cancel") == 0) {
        if (is_post) handle_backup_cancel(cfg, req, res, 1);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/backup/status") == 0 || strcmp(path, "/api/backups/status") == 0) {
        if (is_get || is_head) handle_backup_status(cfg, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/backup/cancel") == 0) {
        if (is_post) handle_backup_cancel(cfg, req, res, 0);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/restore/status") == 0) {
        if (is_get || is_head) handle_restore_status(cfg, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/restore/cancel") == 0) {
        if (is_post) handle_restore_cancel(cfg, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/logs/sources") == 0) {
        if (is_get || is_head) handle_logs_sources(cfg, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/logs/download") == 0) {
        if (is_get || is_head) handle_logs_download(cfg, req, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/logs") == 0) {
        if (is_get || is_head) handle_logs(cfg, req, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/dmesg") == 0) {
        if (is_get || is_head) handle_dmesg(cfg, req, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (strcmp(path, "/api/prefs") == 0) {
        if (is_get || is_head) handle_prefs_get(cfg, res);
        else if (is_put) handle_prefs_put(cfg, req, res);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }

    char name[256];
    if (match_name(path, "/api/images/", "/download", name, sizeof(name))) {
        if (is_get || is_head) handle_image_download(cfg, req, res, name);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (match_name(path, "/api/images/", NULL, name, sizeof(name))) {
        if (is_del) handle_image_delete(cfg, res, name);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (match_name(path, "/api/backups/", "/download", name, sizeof(name))) {
        if (is_get || is_head) handle_backup_download(cfg, res, name);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (match_name(path, "/api/backups/", "/restore", name, sizeof(name))) {
        if (is_post) handle_restore_start(cfg, req, res, name);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }
    if (match_name(path, "/api/backups/", NULL, name, sizeof(name))) {
        if (is_del) handle_backup_delete(cfg, res, name);
        else http_send_error(res, 400, "bad-request", "不支持的请求方法");
        return 0;
    }

    http_send_error(res, 404, "not-found", "接口不存在");
    return 0;
}
