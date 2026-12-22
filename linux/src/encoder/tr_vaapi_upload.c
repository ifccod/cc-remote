#include "tr_vaapi_internal.h"
#include "tr_nv12.h"

#include <stdio.h>
#include <string.h>
#include <unistd.h>

static void convert_frame_to_nv12(const tr_vaapi_ctx_t *enc, const tr_frame_t *frame,
                                  uint32_t src_stride,
                                  uint8_t *dst_y, uint32_t y_pitch,
                                  uint8_t *dst_uv, uint32_t uv_pitch) {
    if (frame->width == enc->enc_w && frame->height == enc->enc_h) {
        rgb32_to_nv12_bt709(frame->shm_data, src_stride,
                            frame->width, frame->height, frame->drm_format,
                            dst_y, y_pitch, dst_uv, uv_pitch);
    } else {
        rgb32_to_nv12_bt709_scaled(frame->shm_data, src_stride,
                                   frame->width, frame->height,
                                   enc->enc_w, enc->enc_h, frame->drm_format,
                                   dst_y, y_pitch, dst_uv, uv_pitch);
    }
}

static int ensure_upload_image(tr_vaapi_ctx_t *enc) {
    if (enc->has_upload_image) {
        return 0;
    }

    int max_fmt = enc->libs.vaMaxNumImageFormats(enc->dpy);
    if (max_fmt <= 0 || max_fmt > 64) {
        return -1;
    }
    VAImageFormat fmts[64];
    int count = 0;
    if (enc->libs.vaQueryImageFormats(enc->dpy, fmts, &count) != VA_STATUS_SUCCESS) {
        return -1;
    }

    VAImageFormat *nv12 = NULL;
    for (int i = 0; i < count; i++) {
        if (fmts[i].fourcc == VA_FOURCC_NV12) {
            nv12 = &fmts[i];
            break;
        }
    }
    if (!nv12) {
        fprintf(stderr, "[vaapi] NV12 image format not advertised by driver\n");
        return -1;
    }

    if (enc->libs.vaCreateImage(enc->dpy, nv12, (int)enc->aligned_w, (int)enc->aligned_h,
                                &enc->upload_image) != VA_STATUS_SUCCESS) {
        fprintf(stderr, "[vaapi] vaCreateImage(NV12) failed\n");
        return -1;
    }
    enc->has_upload_image = true;
    return 0;
}

int tr_vaapi_upload_shm_to_nv12(tr_vaapi_ctx_t *enc, const tr_frame_t *frame) {
    uint32_t src_stride = frame->stride ? frame->stride : frame->width * 4U;

    /* Fast path: try vaDeriveImage once if linear NV12 is directly mappable */
    if (!enc->derive_image_disabled && enc->libs.vaDeriveImage) {
        VAImage img;
        memset(&img, 0, sizeof(img));
        if (enc->libs.vaDeriveImage(enc->dpy, enc->input_surface, &img) == VA_STATUS_SUCCESS) {
            if (img.format.fourcc == VA_FOURCC_NV12 && img.num_planes >= 2) {
                void *mapped = NULL;
                if (enc->libs.vaMapBuffer(enc->dpy, img.buf, &mapped) == VA_STATUS_SUCCESS && mapped) {
                    uint8_t *base = (uint8_t *)mapped;
                    convert_frame_to_nv12(enc, frame, src_stride,
                                          base + img.offsets[0], img.pitches[0],
                                          base + img.offsets[1], img.pitches[1]);
                    enc->libs.vaUnmapBuffer(enc->dpy, img.buf);
                    enc->libs.vaDestroyImage(enc->dpy, img.image_id);
                    return 0;
                }
            }
            enc->libs.vaDestroyImage(enc->dpy, img.image_id);
        }
        enc->derive_image_disabled = true;
    }

    /* Universal fallback: vaCreateImage + vaPutImage */
    if (ensure_upload_image(enc) != 0) {
        return -1;
    }

    void *mapped = NULL;
    if (enc->libs.vaMapBuffer(enc->dpy, enc->upload_image.buf, &mapped) != VA_STATUS_SUCCESS || !mapped) {
        fprintf(stderr, "[vaapi] vaMapBuffer(upload_image) failed\n");
        return -1;
    }

    uint8_t *base = (uint8_t *)mapped;
    convert_frame_to_nv12(enc, frame, src_stride,
                          base + enc->upload_image.offsets[0], enc->upload_image.pitches[0],
                          base + enc->upload_image.offsets[1], enc->upload_image.pitches[1]);
    enc->libs.vaUnmapBuffer(enc->dpy, enc->upload_image.buf);

    VAStatus st = enc->libs.vaPutImage(enc->dpy, enc->input_surface, enc->upload_image.image_id,
                                       0, 0, enc->enc_w, enc->enc_h,
                                       0, 0, enc->enc_w, enc->enc_h);
    if (st != VA_STATUS_SUCCESS) {
        fprintf(stderr, "[vaapi] vaPutImage failed: %d\n", st);
        return -1;
    }
    return 0;
}

static uint32_t drm_format_to_va_fourcc(uint32_t drm_format) {
    switch (drm_format) {
        case TR_DRM_FORMAT_ARGB8888: return VA_FOURCC_BGRA;
        case TR_DRM_FORMAT_XRGB8888: return VA_FOURCC_BGRX;
        case TR_DRM_FORMAT_ABGR8888: return VA_FOURCC_RGBA;
        case TR_DRM_FORMAT_XBGR8888: return VA_FOURCC_RGBX;
        case TR_DRM_FORMAT_NV12:     return VA_FOURCC_NV12;
        default:                     return VA_FOURCC_BGRX;
    }
}

static bool init_vpp(tr_vaapi_ctx_t *enc) {
    if (enc->vpp_ready) {
        return true;
    }

    if (enc->libs.vaCreateConfig(enc->dpy, VAProfileNone, VAEntrypointVideoProc,
                                 NULL, 0, &enc->vpp_cfg_id) != VA_STATUS_SUCCESS) {
        return false;
    }

    if (enc->libs.vaCreateContext(enc->dpy, enc->vpp_cfg_id,
                                  (int)enc->aligned_w, (int)enc->aligned_h,
                                  VA_PROGRESSIVE, &enc->input_surface, 1,
                                  &enc->vpp_ctx_id) != VA_STATUS_SUCCESS) {
        enc->libs.vaDestroyConfig(enc->dpy, enc->vpp_cfg_id);
        enc->vpp_cfg_id = VA_INVALID_ID;
        return false;
    }

    enc->vpp_ready = true;
    return true;
}

void tr_vaapi_dmabuf_cache_clear(tr_vaapi_ctx_t *enc) {
    for (int i = 0; i < TR_VAAPI_DMABUF_CACHE_SIZE; i++) {
        if (enc->dmabuf_cache[i].surface != VA_INVALID_SURFACE) {
            enc->libs.vaDestroySurfaces(enc->dpy, &enc->dmabuf_cache[i].surface, 1);
            enc->dmabuf_cache[i].surface = VA_INVALID_SURFACE;
        }
        enc->dmabuf_cache[i].fd = -1;
        enc->dmabuf_cache[i].id = 0;
        enc->dmabuf_cache[i].last_used = 0;
    }
}

static int dmabuf_cache_acquire(tr_vaapi_ctx_t *enc, const tr_frame_t *frame,
                                uint32_t stride, uint32_t va_fourcc,
                                unsigned int rt_fmt, VASurfaceID *out_surf) {
    for (int i = 0; i < TR_VAAPI_DMABUF_CACHE_SIZE; i++) {
        va_dmabuf_cache_entry_t *e = &enc->dmabuf_cache[i];
        if (e->surface != VA_INVALID_SURFACE &&
            e->fd == frame->dmabuf_fd &&
            e->id == frame->dmabuf_id &&
            frame->dmabuf_id != 0 &&
            e->width == frame->width &&
            e->height == frame->height &&
            e->stride == stride &&
            e->drm_format == frame->drm_format &&
            e->drm_modifier == frame->drm_modifier) {
            e->last_used = ++enc->dmabuf_cache_seq;
            *out_surf = e->surface;
            return i;
        }
    }

    off_t fd_size = lseek(frame->dmabuf_fd, 0, SEEK_END);
    uint32_t obj_size = (fd_size > 0) ? (uint32_t)fd_size : (stride * frame->height);

    VADRMPRIMESurfaceDescriptor desc;
    memset(&desc, 0, sizeof(desc));
    desc.fourcc                         = va_fourcc;
    desc.width                          = frame->width;
    desc.height                         = frame->height;
    desc.num_objects                    = 1;
    desc.objects[0].fd                  = frame->dmabuf_fd;
    desc.objects[0].size                = obj_size;
    desc.objects[0].drm_format_modifier = frame->drm_modifier;
    desc.num_layers                     = 1;
    desc.layers[0].drm_format           = frame->drm_format;
    desc.layers[0].num_planes           = 1;
    desc.layers[0].object_index[0]      = 0;
    desc.layers[0].offset[0]            = 0;
    desc.layers[0].pitch[0]             = stride;

    VASurfaceAttrib attribs[2];
    memset(attribs, 0, sizeof(attribs));
    attribs[0].type          = VASurfaceAttribMemoryType;
    attribs[0].flags         = VA_SURFACE_ATTRIB_SETTABLE;
    attribs[0].value.type    = VAGenericValueTypeInteger;
    attribs[0].value.value.i = (int32_t)VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2;

    attribs[1].type          = VASurfaceAttribExternalBufferDescriptor;
    attribs[1].flags         = VA_SURFACE_ATTRIB_SETTABLE;
    attribs[1].value.type    = VAGenericValueTypePointer;
    attribs[1].value.value.p = &desc;

    VASurfaceID src_surf = VA_INVALID_SURFACE;
    VAStatus st = enc->libs.vaCreateSurfaces(enc->dpy, rt_fmt, frame->width, frame->height,
                                             &src_surf, 1, attribs, 2);
    if (st != VA_STATUS_SUCCESS || src_surf == VA_INVALID_SURFACE) {
        fprintf(stderr, "[vaapi] vaCreateSurfaces(DRM_PRIME_2) failed: %d\n", st);
        return -1;
    }

    int slot = 0;
    for (int i = 0; i < TR_VAAPI_DMABUF_CACHE_SIZE; i++) {
        if (enc->dmabuf_cache[i].surface == VA_INVALID_SURFACE) {
            slot = i;
            break;
        }
        if (enc->dmabuf_cache[i].last_used < enc->dmabuf_cache[slot].last_used) {
            slot = i;
        }
    }

    va_dmabuf_cache_entry_t *dst = &enc->dmabuf_cache[slot];
    if (dst->surface != VA_INVALID_SURFACE) {
        enc->libs.vaDestroySurfaces(enc->dpy, &dst->surface, 1);
    }
    dst->fd           = frame->dmabuf_fd;
    dst->id           = frame->dmabuf_id;
    dst->width        = frame->width;
    dst->height       = frame->height;
    dst->stride       = stride;
    dst->drm_format   = frame->drm_format;
    dst->drm_modifier = frame->drm_modifier;
    dst->surface      = src_surf;
    dst->last_used    = ++enc->dmabuf_cache_seq;
    *out_surf = src_surf;
    return slot;
}

int tr_vaapi_import_dmabuf_via_vpp(tr_vaapi_ctx_t *enc, const tr_frame_t *frame) {
    if (!init_vpp(enc)) {
        fprintf(stderr, "[vaapi] VA-VPP not available for DMA-BUF conversion\n");
        return -1;
    }

    uint32_t stride = frame->stride ? frame->stride : frame->width * 4U;
    uint32_t va_fourcc = drm_format_to_va_fourcc(frame->drm_format);
    unsigned int rt_fmt = (va_fourcc == VA_FOURCC_NV12) ? VA_RT_FORMAT_YUV420 : VA_RT_FORMAT_RGB32;

    VASurfaceID src_surf = VA_INVALID_SURFACE;
    int cache_slot = dmabuf_cache_acquire(enc, frame, stride, va_fourcc, rt_fmt, &src_surf);
    if (cache_slot < 0 || src_surf == VA_INVALID_SURFACE) {
        return -1;
    }

    VARectangle src_region;
    src_region.x      = 0;
    src_region.y      = 0;
    src_region.width  = (uint16_t)frame->width;
    src_region.height = (uint16_t)frame->height;

    VARectangle dst_region;
    dst_region.x      = 0;
    dst_region.y      = 0;
    dst_region.width  = (uint16_t)enc->enc_w;
    dst_region.height = (uint16_t)enc->enc_h;

    VAProcPipelineParameterBuffer pp;
    memset(&pp, 0, sizeof(pp));
    pp.surface                = src_surf;
    pp.surface_region         = &src_region;
    pp.surface_color_standard = VAProcColorStandardBT709;
    pp.output_region          = &dst_region;
    pp.output_color_standard  = VAProcColorStandardBT709;
    pp.filter_flags           = VA_FILTER_SCALING_DEFAULT;
    pp.mirror_state           = frame->y_invert ? VA_MIRROR_VERTICAL : VA_MIRROR_NONE;
    pp.processing_mode        = VAProcPerformanceMode;

    pp.input_color_properties.color_range              = (va_fourcc == VA_FOURCC_NV12)
        ? VA_SOURCE_RANGE_REDUCED
        : VA_SOURCE_RANGE_FULL;
    pp.input_color_properties.colour_primaries         = 1; /* BT.709 */
    pp.input_color_properties.transfer_characteristics = 13; /* sRGB */
    pp.input_color_properties.matrix_coefficients      = (va_fourcc == VA_FOURCC_NV12) ? 1 : 0;

    pp.output_color_properties.color_range              = VA_SOURCE_RANGE_REDUCED;
    pp.output_color_properties.colour_primaries         = 1; /* BT.709 */
    pp.output_color_properties.transfer_characteristics = 13; /* sRGB */
    pp.output_color_properties.matrix_coefficients      = 1; /* BT.709 */

    VABufferID pp_buf = VA_INVALID_ID;
    int rc = -1;

    VAStatus st = enc->libs.vaCreateBuffer(enc->dpy, enc->vpp_ctx_id, VAProcPipelineParameterBufferType,
                                           (unsigned int)sizeof(pp), 1, &pp, &pp_buf);
    if (st != VA_STATUS_SUCCESS) {
        goto cleanup;
    }

    if (enc->libs.vaBeginPicture(enc->dpy, enc->vpp_ctx_id, enc->input_surface) != VA_STATUS_SUCCESS) {
        goto cleanup;
    }
    if (enc->libs.vaRenderPicture(enc->dpy, enc->vpp_ctx_id, &pp_buf, 1) != VA_STATUS_SUCCESS) {
        enc->libs.vaEndPicture(enc->dpy, enc->vpp_ctx_id);
        goto cleanup;
    }
    if (enc->libs.vaEndPicture(enc->dpy, enc->vpp_ctx_id) != VA_STATUS_SUCCESS) {
        goto cleanup;
    }

    rc = 0;

cleanup:
    if (pp_buf != VA_INVALID_ID) {
        enc->libs.vaDestroyBuffer(enc->dpy, pp_buf);
    }
    if (rc != 0 && cache_slot >= 0 && cache_slot < TR_VAAPI_DMABUF_CACHE_SIZE) {
        va_dmabuf_cache_entry_t *e = &enc->dmabuf_cache[cache_slot];
        if (e->surface != VA_INVALID_SURFACE) {
            enc->libs.vaDestroySurfaces(enc->dpy, &e->surface, 1);
            e->surface = VA_INVALID_SURFACE;
        }
        e->fd = -1;
        e->id = 0;
    }
    return rc;
}
