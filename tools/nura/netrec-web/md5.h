#ifndef NETREC_MD5_H
#define NETREC_MD5_H

#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint32_t state[4];
    uint64_t bitcount;
    unsigned char buf[64];
    size_t buflen;
} md5_ctx_t;

void md5_init(md5_ctx_t *ctx);
void md5_update(md5_ctx_t *ctx, const void *data, size_t len);
void md5_final(md5_ctx_t *ctx, unsigned char digest[16]);
void md5_hex(const unsigned char digest[16], char out[33]);
void md5_buffer_hex(const void *data, size_t len, char out[33]);

#endif
