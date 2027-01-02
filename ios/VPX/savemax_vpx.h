// What Swift can't do well itself with libvpx: its macros, and mixing planes fast.
#pragma once
#include "vpx/vpx_decoder.h"
#include "vpx/vp8dx.h"
#include <string.h>

static inline int savemax_vp9_open(vpx_codec_ctx_t *context, int threads) {
    vpx_codec_dec_cfg_t settings = {(unsigned int)threads, 0, 0};
    return vpx_codec_dec_init(context, vpx_codec_vp9_dx(), &settings, 0);
}

static inline void savemax_copy_nv12(const uint8_t *y, int y_row, const uint8_t *u, int u_row, const uint8_t *v, int v_row,
                                     void *luma, int luma_row, void *chroma, int chroma_row, int width, int height) {
    for (int i = 0; i < height; i++) memcpy((uint8_t *)luma + (size_t)i * luma_row, y + (ptrdiff_t)i * y_row, width);
    int w = (width + 1) / 2, h = (height + 1) / 2;
    for (int i = 0; i < h; i++) {
        const uint8_t *a = u + (ptrdiff_t)i * u_row, *b = v + (ptrdiff_t)i * v_row;
        uint8_t *to = (uint8_t *)chroma + (size_t)i * chroma_row;
        for (int j = 0; j < w; j++) { to[2 * j] = a[j]; to[2 * j + 1] = b[j]; }
    }
}
