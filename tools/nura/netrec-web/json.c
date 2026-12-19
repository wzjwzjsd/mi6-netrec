#include "json.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void jbuf_init(jbuf_t *b) {
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

void jbuf_free(jbuf_t *b) {
    free(b->data);
    b->data = NULL;
    b->len = 0;
    b->cap = 0;
}

static int jbuf_reserve(jbuf_t *b, size_t extra) {
    size_t need = b->len + extra + 1;
    if (need <= b->cap) return 0;
    size_t ncap = b->cap ? b->cap : 256;
    while (ncap < need) {
        if (ncap > (size_t)-1 / 2) return -1;
        ncap *= 2;
    }
    char *p = realloc(b->data, ncap);
    if (!p) return -1;
    b->data = p;
    b->cap = ncap;
    return 0;
}

int jbuf_append_n(jbuf_t *b, const char *s, size_t n) {
    if (jbuf_reserve(b, n) < 0) return -1;
    if (n > 0) memcpy(b->data + b->len, s, n);
    b->len += n;
    b->data[b->len] = '\0';
    return 0;
}

int jbuf_append(jbuf_t *b, const char *s) {
    if (!s) s = "";
    return jbuf_append_n(b, s, strlen(s));
}

int jbuf_appendf(jbuf_t *b, const char *fmt, ...) {
    va_list ap, ap2;
    va_start(ap, fmt);
    va_copy(ap2, ap);
    int need = vsnprintf(NULL, 0, fmt, ap);
    va_end(ap);
    if (need < 0) {
        va_end(ap2);
        return -1;
    }
    if (jbuf_reserve(b, (size_t)need) < 0) {
        va_end(ap2);
        return -1;
    }
    vsnprintf(b->data + b->len, (size_t)need + 1, fmt, ap2);
    va_end(ap2);
    b->len += (size_t)need;
    return 0;
}

void jbuf_append_escaped(jbuf_t *b, const char *s) {
    if (!s) s = "";
    jbuf_append_n(b, "\"", 1);
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        unsigned char c = *p;
        switch (c) {
            case '"': jbuf_append_n(b, "\\\"", 2); break;
            case '\\': jbuf_append_n(b, "\\\\", 2); break;
            case '\b': jbuf_append_n(b, "\\b", 2); break;
            case '\f': jbuf_append_n(b, "\\f", 2); break;
            case '\n': jbuf_append_n(b, "\\n", 2); break;
            case '\r': jbuf_append_n(b, "\\r", 2); break;
            case '\t': jbuf_append_n(b, "\\t", 2); break;
            default:
                if (c < 0x20) {
                    char tmp[8];
                    snprintf(tmp, sizeof(tmp), "\\u%04x", (unsigned)c);
                    jbuf_append(b, tmp);
                } else {
                    jbuf_append_n(b, (const char *)p, 1);
                }
                break;
        }
    }
    jbuf_append_n(b, "\"", 1);
}

/* ------------------------------------------------------------------------- */
/* Minimal JSON parser (top-level object with primitive values; nested
 * objects/arrays are skipped and stored as JV_OTHER).                       */

typedef struct {
    const char *s;
    size_t len;
    size_t pos;
} jparse_t;

static void jp_ws(jparse_t *p) {
    while (p->pos < p->len) {
        char c = p->s[p->pos];
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') p->pos++;
        else break;
    }
}

static int hexval(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static int jp_hex4(jparse_t *p, unsigned int *out) {
    if (p->pos + 4 > p->len) return -1;
    unsigned int v = 0;
    for (int i = 0; i < 4; i++) {
        int h = hexval(p->s[p->pos + (size_t)i]);
        if (h < 0) return -1;
        v = (v << 4) | (unsigned)h;
    }
    p->pos += 4;
    *out = v;
    return 0;
}

static void append_utf8(jbuf_t *b, unsigned int cp) {
    char tmp[4];
    if (cp < 0x80) {
        tmp[0] = (char)cp;
        jbuf_append_n(b, tmp, 1);
    } else if (cp < 0x800) {
        tmp[0] = (char)(0xC0 | (cp >> 6));
        tmp[1] = (char)(0x80 | (cp & 0x3F));
        jbuf_append_n(b, tmp, 2);
    } else if (cp < 0x10000) {
        tmp[0] = (char)(0xE0 | (cp >> 12));
        tmp[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
        tmp[2] = (char)(0x80 | (cp & 0x3F));
        jbuf_append_n(b, tmp, 3);
    } else {
        tmp[0] = (char)(0xF0 | (cp >> 18));
        tmp[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
        tmp[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
        tmp[3] = (char)(0x80 | (cp & 0x3F));
        jbuf_append_n(b, tmp, 4);
    }
}

static int jp_string(jparse_t *p, char **out) {
    if (p->pos >= p->len || p->s[p->pos] != '"') return -1;
    p->pos++;
    jbuf_t b;
    jbuf_init(&b);
    while (p->pos < p->len) {
        unsigned char c = (unsigned char)p->s[p->pos++];
        if (c == '"') {
            if (!b.data) {
                b.data = malloc(1);
                if (!b.data) return -1;
                b.data[0] = '\0';
            }
            *out = b.data;
            return 0;
        }
        if (c < 0x20) {
            jbuf_free(&b);
            return -1;
        }
        if (c == '\\') {
            if (p->pos >= p->len) {
                jbuf_free(&b);
                return -1;
            }
            char e = p->s[p->pos++];
            switch (e) {
                case '"': jbuf_append_n(&b, "\"", 1); break;
                case '\\': jbuf_append_n(&b, "\\", 1); break;
                case '/': jbuf_append_n(&b, "/", 1); break;
                case 'b': jbuf_append_n(&b, "\b", 1); break;
                case 'f': jbuf_append_n(&b, "\f", 1); break;
                case 'n': jbuf_append_n(&b, "\n", 1); break;
                case 'r': jbuf_append_n(&b, "\r", 1); break;
                case 't': jbuf_append_n(&b, "\t", 1); break;
                case 'u': {
                    unsigned int cp = 0;
                    if (jp_hex4(p, &cp) < 0) {
                        jbuf_free(&b);
                        return -1;
                    }
                    if (cp >= 0xD800 && cp <= 0xDBFF) {
                        if (p->pos + 2 <= p->len && p->s[p->pos] == '\\' &&
                            p->s[p->pos + 1] == 'u') {
                            p->pos += 2;
                            unsigned int lo = 0;
                            if (jp_hex4(p, &lo) < 0 || lo < 0xDC00 || lo > 0xDFFF) {
                                jbuf_free(&b);
                                return -1;
                            }
                            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                        } else {
                            jbuf_free(&b);
                            return -1;
                        }
                    } else if (cp >= 0xDC00 && cp <= 0xDFFF) {
                        jbuf_free(&b);
                        return -1;
                    }
                    append_utf8(&b, cp);
                    break;
                }
                default:
                    jbuf_free(&b);
                    return -1;
            }
        } else {
            char ch = (char)c;
            jbuf_append_n(&b, &ch, 1);
        }
    }
    jbuf_free(&b);
    return -1;
}

static int jp_number(jparse_t *p, double *out) {
    size_t start = p->pos;
    if (p->pos < p->len && p->s[p->pos] == '-') p->pos++;
    if (p->pos >= p->len || p->s[p->pos] < '0' || p->s[p->pos] > '9') return -1;
    if (p->s[p->pos] == '0') {
        p->pos++;
    } else {
        while (p->pos < p->len && p->s[p->pos] >= '0' && p->s[p->pos] <= '9') p->pos++;
    }
    if (p->pos < p->len && p->s[p->pos] == '.') {
        p->pos++;
        if (p->pos >= p->len || p->s[p->pos] < '0' || p->s[p->pos] > '9') return -1;
        while (p->pos < p->len && p->s[p->pos] >= '0' && p->s[p->pos] <= '9') p->pos++;
    }
    if (p->pos < p->len && (p->s[p->pos] == 'e' || p->s[p->pos] == 'E')) {
        p->pos++;
        if (p->pos < p->len && (p->s[p->pos] == '+' || p->s[p->pos] == '-')) p->pos++;
        if (p->pos >= p->len || p->s[p->pos] < '0' || p->s[p->pos] > '9') return -1;
        while (p->pos < p->len && p->s[p->pos] >= '0' && p->s[p->pos] <= '9') p->pos++;
    }
    size_t n = p->pos - start;
    if (n >= 64) return -1;
    char tmp[64];
    memcpy(tmp, p->s + start, n);
    tmp[n] = '\0';
    *out = strtod(tmp, NULL);
    return 0;
}

static int jp_skip_value(jparse_t *p, int depth);

static int jp_skip_container(jparse_t *p, char open, char close, int depth) {
    if (depth > 16) return -1;
    if (p->pos >= p->len || p->s[p->pos] != open) return -1;
    p->pos++;
    jp_ws(p);
    if (p->pos < p->len && p->s[p->pos] == close) {
        p->pos++;
        return 0;
    }
    for (;;) {
        jp_ws(p);
        if (open == '{') {
            char *k = NULL;
            if (jp_string(p, &k) < 0) return -1;
            free(k);
            jp_ws(p);
            if (p->pos >= p->len || p->s[p->pos] != ':') return -1;
            p->pos++;
            jp_ws(p);
        }
        if (jp_skip_value(p, depth + 1) < 0) return -1;
        jp_ws(p);
        if (p->pos >= p->len) return -1;
        if (p->s[p->pos] == close) {
            p->pos++;
            return 0;
        }
        if (p->s[p->pos] != ',') return -1;
        p->pos++;
    }
}

static int jp_skip_value(jparse_t *p, int depth) {
    jp_ws(p);
    if (p->pos >= p->len) return -1;
    char c = p->s[p->pos];
    if (c == '"') {
        char *s = NULL;
        if (jp_string(p, &s) < 0) return -1;
        free(s);
        return 0;
    }
    if (c == '{') return jp_skip_container(p, '{', '}', depth);
    if (c == '[') return jp_skip_container(p, '[', ']', depth);
    if (c == 't' && p->pos + 4 <= p->len && memcmp(p->s + p->pos, "true", 4) == 0) {
        p->pos += 4;
        return 0;
    }
    if (c == 'f' && p->pos + 5 <= p->len && memcmp(p->s + p->pos, "false", 5) == 0) {
        p->pos += 5;
        return 0;
    }
    if (c == 'n' && p->pos + 4 <= p->len && memcmp(p->s + p->pos, "null", 4) == 0) {
        p->pos += 4;
        return 0;
    }
    double d;
    return jp_number(p, &d);
}

static int jp_value(jparse_t *p, jval_t *v) {
    memset(v, 0, sizeof(*v));
    jp_ws(p);
    if (p->pos >= p->len) return -1;
    char c = p->s[p->pos];
    if (c == '"') {
        v->type = JV_STR;
        if (jp_string(p, &v->s) < 0) return -1;
        return 0;
    }
    if (c == 't' && p->pos + 4 <= p->len && memcmp(p->s + p->pos, "true", 4) == 0) {
        p->pos += 4;
        v->type = JV_BOOL;
        v->b = 1;
        return 0;
    }
    if (c == 'f' && p->pos + 5 <= p->len && memcmp(p->s + p->pos, "false", 5) == 0) {
        p->pos += 5;
        v->type = JV_BOOL;
        v->b = 0;
        return 0;
    }
    if (c == 'n' && p->pos + 4 <= p->len && memcmp(p->s + p->pos, "null", 4) == 0) {
        p->pos += 4;
        v->type = JV_NULL;
        return 0;
    }
    if (c == '{' || c == '[') {
        if (jp_skip_value(p, 0) < 0) return -1;
        v->type = JV_OTHER;
        return 0;
    }
    v->type = JV_NUM;
    if (jp_number(p, &v->num) < 0) return -1;
    return 0;
}

static void jval_clear(jval_t *v) {
    if (v->type == JV_STR) free(v->s);
    v->s = NULL;
    v->type = JV_NULL;
}

void json_object_free(jobj_t *obj) {
    for (int i = 0; i < obj->n; i++) {
        free(obj->keys[i]);
        jval_clear(&obj->vals[i]);
    }
    obj->n = 0;
}

int json_parse_object(const char *src, size_t len, jobj_t *obj) {
    memset(obj, 0, sizeof(*obj));
    jparse_t p;
    p.s = src;
    p.len = len;
    p.pos = 0;
    jp_ws(&p);
    if (p.pos >= p.len || p.s[p.pos] != '{') return -1;
    p.pos++;
    jp_ws(&p);
    if (p.pos < p.len && p.s[p.pos] == '}') {
        p.pos++;
        jp_ws(&p);
        return (p.pos == p.len) ? 0 : -1;
    }
    for (;;) {
        jp_ws(&p);
        char *key = NULL;
        if (jp_string(&p, &key) < 0) goto fail;
        jp_ws(&p);
        if (p.pos >= p.len || p.s[p.pos] != ':') {
            free(key);
            goto fail;
        }
        p.pos++;
        jval_t v;
        if (jp_value(&p, &v) < 0) {
            free(key);
            goto fail;
        }
        int found = -1;
        for (int i = 0; i < obj->n; i++) {
            if (strcmp(obj->keys[i], key) == 0) {
                found = i;
                break;
            }
        }
        if (found >= 0) {
            free(key);
            jval_clear(&obj->vals[found]);
            obj->vals[found] = v;
        } else if (obj->n < JSON_MAX_PAIRS) {
            obj->keys[obj->n] = key;
            obj->vals[obj->n] = v;
            obj->n++;
        } else {
            free(key);
            jval_clear(&v);
            goto fail;
        }
        jp_ws(&p);
        if (p.pos >= p.len) goto fail;
        if (p.s[p.pos] == '}') {
            p.pos++;
            break;
        }
        if (p.s[p.pos] != ',') goto fail;
        p.pos++;
    }
    jp_ws(&p);
    if (p.pos != p.len) goto fail;
    return 0;
fail:
    json_object_free(obj);
    return -1;
}

const jval_t *json_get(const jobj_t *obj, const char *key) {
    for (int i = 0; i < obj->n; i++) {
        if (strcmp(obj->keys[i], key) == 0) return &obj->vals[i];
    }
    return NULL;
}

int json_get_str(const jobj_t *obj, const char *key, const char **out) {
    const jval_t *v = json_get(obj, key);
    if (!v || v->type != JV_STR) return 0;
    *out = v->s ? v->s : "";
    return 1;
}

int json_get_truthy(const jobj_t *obj, const char *key) {
    const jval_t *v = json_get(obj, key);
    if (!v) return 0;
    switch (v->type) {
        case JV_BOOL: return v->b;
        case JV_NUM: return v->num != 0.0;
        case JV_STR:
            if (!v->s) return 0;
            return strcmp(v->s, "1") == 0 || strcmp(v->s, "true") == 0 ||
                   strcmp(v->s, "yes") == 0;
        default: return 0;
    }
}

int json_get_ll(const jobj_t *obj, const char *key, long long *out) {
    const jval_t *v = json_get(obj, key);
    if (!v) return 0;
    if (v->type == JV_NUM) {
        *out = (long long)v->num;
        return 1;
    }
    if (v->type == JV_STR && v->s) {
        char *end = NULL;
        long long x = strtoll(v->s, &end, 10);
        if (end && *end == '\0') {
            *out = x;
            return 1;
        }
    }
    return 0;
}
