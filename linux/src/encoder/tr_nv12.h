#pragma once

/* SHM frames are upright when delivered by tr_capture. Both encoders use the
 * same limited-range BT.709 conversion and nearest-neighbour fit. */
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define TR_FOURCC(a, b, c, d) \
    ((uint32_t)(a) | ((uint32_t)(b) << 8) | ((uint32_t)(c) << 16) | ((uint32_t)(d) << 24))
#define TR_DRM_FORMAT_ARGB8888 TR_FOURCC('A', 'R', '2', '4')
#define TR_DRM_FORMAT_XRGB8888 TR_FOURCC('X', 'R', '2', '4')
#define TR_DRM_FORMAT_ABGR8888 TR_FOURCC('A', 'B', '2', '4')
#define TR_DRM_FORMAT_XBGR8888 TR_FOURCC('X', 'B', '2', '4')
#define TR_DRM_FORMAT_NV12     TR_FOURCC('N', 'V', '1', '2')

static inline uint8_t clamp_u8(int v, int lo, int hi) {
    if (v < lo) return (uint8_t)lo;
    if (v > hi) return (uint8_t)hi;
    return (uint8_t)v;
}

static void rgb32_to_nv12_bt709(const uint8_t *src, uint32_t src_stride,
                                uint32_t width, uint32_t height,
                                uint32_t drm_format,
                                uint8_t *dst_y, uint32_t y_pitch,
                                uint8_t *dst_uv, uint32_t uv_pitch) {
    const bool is_rgbx = (drm_format == TR_DRM_FORMAT_ABGR8888 ||
                          drm_format == TR_DRM_FORMAT_XBGR8888);
    const int r_off = is_rgbx ? 0 : 2;
    const int g_off = 1;
    const int b_off = is_rgbx ? 2 : 0;

    for (uint32_t y = 0; y < height; y += 2U) {
        const uint8_t *row0 = src + (size_t)y * src_stride;
        const uint8_t *row1 = (y + 1U < height) ? (row0 + src_stride) : row0;
        uint8_t *y0 = dst_y + (size_t)y * y_pitch;
        uint8_t *y1 = (y + 1U < height) ? (y0 + y_pitch) : NULL;
        uint8_t *uv = dst_uv + (size_t)(y >> 1) * uv_pitch;

        for (uint32_t x = 0; x < width; x += 2U) {
            const uint8_t *p00 = row0 + (size_t)x * 4U;
            const uint8_t *p01 = (x + 1U < width) ? (p00 + 4U) : p00;
            const uint8_t *p10 = row1 + (size_t)x * 4U;
            const uint8_t *p11 = (x + 1U < width) ? (p10 + 4U) : p10;

            int r00 = p00[r_off], g00 = p00[g_off], b00 = p00[b_off];
            int r01 = p01[r_off], g01 = p01[g_off], b01 = p01[b_off];
            int r10 = p10[r_off], g10 = p10[g_off], b10 = p10[b_off];
            int r11 = p11[r_off], g11 = p11[g_off], b11 = p11[b_off];

            y0[x] = clamp_u8(((47 * r00 + 157 * g00 + 16 * b00 + 128) >> 8) + 16, 16, 235);
            if (x + 1U < width) {
                y0[x + 1U] = clamp_u8(((47 * r01 + 157 * g01 + 16 * b01 + 128) >> 8) + 16, 16, 235);
            }
            if (y1) {
                y1[x] = clamp_u8(((47 * r10 + 157 * g10 + 16 * b10 + 128) >> 8) + 16, 16, 235);
                if (x + 1U < width) {
                    y1[x + 1U] = clamp_u8(((47 * r11 + 157 * g11 + 16 * b11 + 128) >> 8) + 16, 16, 235);
                }
            }

            int r_avg = (r00 + r01 + r10 + r11 + 2) >> 2;
            int g_avg = (g00 + g01 + g10 + g11 + 2) >> 2;
            int b_avg = (b00 + b01 + b10 + b11 + 2) >> 2;

            uv[x]      = clamp_u8(((-26 * r_avg - 86 * g_avg + 112 * b_avg + 128) >> 8) + 128, 16, 240);
            uv[x + 1U] = clamp_u8(((112 * r_avg - 102 * g_avg - 10 * b_avg + 128) >> 8) + 128, 16, 240);
        }
    }
}

static void rgb32_to_nv12_bt709_scaled(const uint8_t *src, uint32_t src_stride,
                                       uint32_t src_w, uint32_t src_h,
                                       uint32_t dst_w, uint32_t dst_h,
                                       uint32_t drm_format,
                                       uint8_t *dst_y, uint32_t y_pitch,
                                       uint8_t *dst_uv, uint32_t uv_pitch) {
    const bool is_rgbx = (drm_format == TR_DRM_FORMAT_ABGR8888 ||
                          drm_format == TR_DRM_FORMAT_XBGR8888);
    const int r_off = is_rgbx ? 0 : 2;
    const int g_off = 1;
    const int b_off = is_rgbx ? 2 : 0;

    for (uint32_t dy = 0; dy < dst_h; dy += 2U) {
        uint32_t sy0 = (uint32_t)(((uint64_t)dy * src_h) / dst_h);
        uint32_t sy1 = (uint32_t)(((uint64_t)(dy + 1U) * src_h) / dst_h);
        if (sy0 >= src_h) sy0 = src_h - 1U;
        if (sy1 >= src_h) sy1 = src_h - 1U;

        const uint8_t *row0 = src + (size_t)sy0 * src_stride;
        const uint8_t *row1 = src + (size_t)sy1 * src_stride;
        uint8_t *y0 = dst_y + (size_t)dy * y_pitch;
        uint8_t *y1 = (dy + 1U < dst_h) ? (y0 + y_pitch) : NULL;
        uint8_t *uv = dst_uv + (size_t)(dy >> 1) * uv_pitch;

        for (uint32_t dx = 0; dx < dst_w; dx += 2U) {
            uint32_t sx0 = (uint32_t)(((uint64_t)dx * src_w) / dst_w);
            uint32_t sx1 = (uint32_t)(((uint64_t)(dx + 1U) * src_w) / dst_w);
            if (sx0 >= src_w) sx0 = src_w - 1U;
            if (sx1 >= src_w) sx1 = src_w - 1U;

            const uint8_t *p00 = row0 + (size_t)sx0 * 4U;
            const uint8_t *p01 = row0 + (size_t)sx1 * 4U;
            const uint8_t *p10 = row1 + (size_t)sx0 * 4U;
            const uint8_t *p11 = row1 + (size_t)sx1 * 4U;

            int r00 = p00[r_off], g00 = p00[g_off], b00 = p00[b_off];
            int r01 = p01[r_off], g01 = p01[g_off], b01 = p01[b_off];
            int r10 = p10[r_off], g10 = p10[g_off], b10 = p10[b_off];
            int r11 = p11[r_off], g11 = p11[g_off], b11 = p11[b_off];

            y0[dx] = clamp_u8(((47 * r00 + 157 * g00 + 16 * b00 + 128) >> 8) + 16, 16, 235);
            if (dx + 1U < dst_w) {
                y0[dx + 1U] = clamp_u8(((47 * r01 + 157 * g01 + 16 * b01 + 128) >> 8) + 16, 16, 235);
            }
            if (y1) {
                y1[dx] = clamp_u8(((47 * r10 + 157 * g10 + 16 * b10 + 128) >> 8) + 16, 16, 235);
                if (dx + 1U < dst_w) {
                    y1[dx + 1U] = clamp_u8(((47 * r11 + 157 * g11 + 16 * b11 + 128) >> 8) + 16, 16, 235);
                }
            }

            int r_avg = (r00 + r01 + r10 + r11 + 2) >> 2;
            int g_avg = (g00 + g01 + g10 + g11 + 2) >> 2;
            int b_avg = (b00 + b01 + b10 + b11 + 2) >> 2;

            uv[dx]      = clamp_u8(((-26 * r_avg - 86 * g_avg + 112 * b_avg + 128) >> 8) + 128, 16, 240);
            uv[dx + 1U] = clamp_u8(((112 * r_avg - 102 * g_avg - 10 * b_avg + 128) >> 8) + 128, 16, 240);
        }
    }
}
