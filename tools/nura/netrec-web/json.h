#ifndef NETREC_JSON_H
#define NETREC_JSON_H

#include <stddef.h>

typedef struct {
    char *data;
    size_t len;
    size_t cap;
} jbuf_t;

void jbuf_init(jbuf_t *b);
void jbuf_free(jbuf_t *b);
int jbuf_append_n(jbuf_t *b, const char *s, size_t n);
int jbuf_append(jbuf_t *b, const char *s);
int jbuf_appendf(jbuf_t *b, const char *fmt, ...);
void jbuf_append_escaped(jbuf_t *b, const char *s);

typedef enum {
    JV_NULL = 0,
    JV_BOOL,
    JV_STR,
    JV_NUM,
    JV_OTHER
} jtype_t;

typedef struct {
    jtype_t type;
    int b;
    double num;
    char *s;
} jval_t;

#define JSON_MAX_PAIRS 32

typedef struct {
    char *keys[JSON_MAX_PAIRS];
    jval_t vals[JSON_MAX_PAIRS];
    int n;
} jobj_t;

/* Parse a JSON object from src[0..len). Returns 0 on success, -1 on error. */
int json_parse_object(const char *src, size_t len, jobj_t *obj);
void json_object_free(jobj_t *obj);
const jval_t *json_get(const jobj_t *obj, const char *key);
int json_get_str(const jobj_t *obj, const char *key, const char **out);
int json_get_truthy(const jobj_t *obj, const char *key);
int json_get_ll(const jobj_t *obj, const char *key, long long *out);

#endif
