/*
 * frame.c — full-screen CPU framebuffer shared by the SDL and dummy backends.
 */
#include "frame.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void put_le16(FILE *f, uint16_t v)
{
    fputc(v & 0xFF, f);
    fputc((v >> 8) & 0xFF, f);
}

static void put_le32(FILE *f, uint32_t v)
{
    fputc(v & 0xFF, f);
    fputc((v >> 8) & 0xFF, f);
    fputc((v >> 16) & 0xFF, f);
    fputc((v >> 24) & 0xFF, f);
}

int netrec_frame_init(netrec_frame_t *f, int w, int h)
{
    memset(f, 0, sizeof(*f));
    f->px = (uint32_t *)calloc((size_t)w * (size_t)h, sizeof(uint32_t));
    if (!f->px)
        return -1;
    f->w = w;
    f->h = h;
    return 0;
}

void netrec_frame_free(netrec_frame_t *f)
{
    free(f->px);
    f->px = NULL;
    f->w = f->h = 0;
}

void netrec_frame_clear(netrec_frame_t *f, uint32_t argb)
{
    if (!f->px)
        return;
    for (int i = 0, n = f->w * f->h; i < n; i++)
        f->px[i] = argb;
}

void netrec_frame_flush(netrec_frame_t *f, const lv_area_t *area,
                        const lv_color_t *color_p)
{
    int aw = lv_area_get_width(area);
    int ah = lv_area_get_height(area);

    for (int row = 0; row < ah; row++) {
        int y = area->y1 + row;
        if (y < 0 || y >= f->h)
            continue;
        uint32_t *dst = f->px + (size_t)y * f->w;
        const lv_color_t *src = color_p + (size_t)row * aw;
        for (int col = 0; col < aw; col++) {
            int x = area->x1 + col;
            if (x < 0 || x >= f->w)
                continue;
            dst[x] = 0xFF000000u | (uint32_t)lv_color_to32(src[col]);
        }
    }
}

int netrec_frame_save_bmp(const netrec_frame_t *f, const char *path)
{
    if (!f || !f->px || f->w <= 0 || f->h <= 0)
        return -1;

    FILE *fp = fopen(path, "wb");
    if (!fp)
        return -1;

    const uint32_t row_bytes = ((uint32_t)f->w * 3u + 3u) & ~3u;
    const uint32_t image_size = row_bytes * (uint32_t)f->h;
    const uint32_t header_size = 14 + 40;

    /* BITMAPFILEHEADER */
    fputc('B', fp);
    fputc('M', fp);
    put_le32(fp, header_size + image_size);
    put_le32(fp, 0);
    put_le32(fp, header_size);

    /* BITMAPINFOHEADER (24bpp, bottom-up) */
    put_le32(fp, 40);
    put_le32(fp, (uint32_t)f->w);
    put_le32(fp, (uint32_t)f->h);
    put_le16(fp, 1);
    put_le16(fp, 24);
    put_le32(fp, 0);
    put_le32(fp, image_size);
    put_le32(fp, 2835);
    put_le32(fp, 2835);
    put_le32(fp, 0);
    put_le32(fp, 0);

    uint8_t *row = (uint8_t *)malloc(row_bytes);
    if (!row) {
        fclose(fp);
        return -1;
    }
    for (int y = f->h - 1; y >= 0; y--) {
        const uint32_t *src = f->px + (size_t)y * f->w;
        for (int x = 0; x < f->w; x++) {
            uint32_t p = src[x];
            row[x * 3 + 0] = (uint8_t)(p & 0xFF);         /* B */
            row[x * 3 + 1] = (uint8_t)((p >> 8) & 0xFF);  /* G */
            row[x * 3 + 2] = (uint8_t)((p >> 16) & 0xFF); /* R */
        }
        fwrite(row, 1, row_bytes, fp);
    }
    free(row);
    fclose(fp);
    return 0;
}
