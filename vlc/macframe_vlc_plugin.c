/*
 * MacFrame — Apple Silicon Native Frame Interpolation Plugin for VLC 3.0.x
 * Copyright (c) 2026 pseudoomer
 *
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

#define MODULE_STRING "macframe"
#define __PLUGIN__
#define DOMAIN "vlc"
#define _(str) (str)
#define N_(str) (str)

#include <CoreGraphics/CoreGraphics.h>
#include <CoreVideo/CoreVideo.h>
#include <arm_neon.h>
#include <dlfcn.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include <vlc_common.h>
#include <vlc_filter.h>
#include <vlc_picture.h>
#include <vlc_plugin.h>

#include "macframe/macframe.h"
#include "macframe/mf_ipc.h"

/* --- VLC 3.0.x CVPX context layout (matches modules/codec/vt_utils.c) --- */
struct cvpxpic_ctx {
    picture_context_t s;
    CVPixelBufferRef cvpx;
    unsigned nb_fields;
    atomic_uint ref_count;
    void (*on_released_cb)(CVPixelBufferRef, void *, unsigned);
    void *on_released_data;
};

static void mf_cvpx_destroy_cb(picture_context_t *opaque)
{
    struct cvpxpic_ctx *ctx = (struct cvpxpic_ctx *)opaque;
    if (atomic_fetch_sub(&ctx->ref_count, 1) == 1) {
        if (ctx->cvpx) CFRelease(ctx->cvpx);
        if (ctx->on_released_cb) {
            ctx->on_released_cb(ctx->cvpx, ctx->on_released_data, ctx->nb_fields);
        }
        free(opaque);
    }
}

static picture_context_t *mf_cvpx_copy_cb(picture_context_t *opaque)
{
    struct cvpxpic_ctx *ctx = (struct cvpxpic_ctx *)opaque;
    atomic_fetch_add(&ctx->ref_count, 1);
    return opaque;
}

static CVPixelBufferRef mf_cvpx_get_ref(picture_t *pic)
{
    if (!pic || !pic->context) return NULL;
    struct cvpxpic_ctx *ctx = (struct cvpxpic_ctx *)pic->context;
    return ctx->cvpx;
}

static int mf_cvpx_attach(picture_t *p_pic, CVPixelBufferRef cvpx)
{
    struct cvpxpic_ctx *ctx = (struct cvpxpic_ctx *)malloc(sizeof(struct cvpxpic_ctx));
    if (!ctx) {
        picture_Release(p_pic);
        return VLC_ENOMEM;
    }
    ctx->s.destroy = mf_cvpx_destroy_cb;
    ctx->s.copy    = mf_cvpx_copy_cb;
    ctx->cvpx      = CVPixelBufferRetain(cvpx);
    ctx->nb_fields = p_pic->i_nb_fields;
    atomic_init(&ctx->ref_count, 1);
    ctx->on_released_cb   = NULL;
    ctx->on_released_data = NULL;
    p_pic->context = &ctx->s;
    return VLC_SUCCESS;
}

/* --- Dynamic libmacframe.dylib bindings --- */
struct filter_sys_t {
    void                     *dl_handle;
    mf_config_init_default_fn fn_init_default;
    mf_engine_create_fn       fn_create;
    mf_engine_push_fn         fn_push;
    mf_engine_pull_fn         fn_pull;
    mf_engine_flush_fn        fn_flush;
    mf_engine_reset_fn        fn_reset;
    mf_engine_get_stats_fn    fn_get_stats;
    mf_engine_enable_ipc_fn   fn_enable_ipc;
    mf_engine_destroy_fn      fn_destroy;
    mf_ipc_open_fn            fn_ipc_open;
    mf_ipc_close_fn           fn_ipc_close;

    mf_engine    *engine;
    mf_ipc_state *ipc_state;
    double        in_fps;
    double        target_fps;
    int           width;
    int           height;
    uint32_t      cv_pixfmt;
    vlc_tick_t    last_in_date;
    bool          was_enabled;
    picture_t    *last_tmpl;
};

static bool is_cvpx_chroma(vlc_fourcc_t c)
{
    return c == VLC_CODEC_CVPX_NV12 || c == VLC_CODEC_CVPX_P010 || c == VLC_CODEC_CVPX_BGRA;
}

static bool is_supported_chroma(vlc_fourcc_t c)
{
    return is_cvpx_chroma(c) || c == VLC_CODEC_I420 || c == VLC_CODEC_YV12 || c == VLC_CODEC_NV12;
}

static double query_display_refresh(void)
{
    double hz = 120.0;
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(CGMainDisplayID());
    if (mode) {
        double r = CGDisplayModeGetRefreshRate(mode);
        CGDisplayModeRelease(mode);
        if (r >= 48.0) hz = r;
    }
    return hz;
}

static double compute_target_fps(const mf_ipc_state *ipc, double in_fps)
{
    double disp = query_display_refresh();
    if (!ipc || ipc->magic != MF_IPC_MAGIC) return disp;
    double cap = (ipc->max_fps_cap >= 24.0) ? ipc->max_fps_cap : 120.0;
    if (ipc->fps_mode == MF_FPS_MODE_FIXED) {
        return cap;
    } else if (ipc->fps_mode == MF_FPS_MODE_DOUBLE) {
        double d = in_fps * 2.0;
        return (d < cap) ? d : cap;
    }
    return (disp < cap) ? disp : cap;
}

static bool load_macframe_lib(filter_t *p_filter, filter_sys_t *sys)
{
    char sibling[1024] = {0};
    char vlc_lib[1024] = {0};
    Dl_info dli;
    if (dladdr((const void *)&load_macframe_lib, &dli) && dli.dli_fname) {
        const char *slash = strrchr(dli.dli_fname, '/');
        if (slash) {
            size_t len = (size_t)(slash - dli.dli_fname);
            if (len + 32 < sizeof(sibling)) {
                memcpy(sibling, dli.dli_fname, len);
                strcpy(sibling + len, "/libmacframe.dylib");
                memcpy(vlc_lib, dli.dli_fname, len);
                strcpy(vlc_lib + len, "/../lib/libmacframe.dylib");
            }
        }
    }

    const char *cands[6] = {
        getenv("MACFRAME_LIB"),
        vlc_lib[0] ? vlc_lib : NULL,
        sibling[0] ? sibling : NULL,
        "/Applications/VLC.app/Contents/MacOS/lib/libmacframe.dylib",
        "/opt/homebrew/lib/libmacframe.dylib",
        "/usr/local/lib/libmacframe.dylib",
    };

    for (size_t i = 0; i < 6; ++i) {
        if (!cands[i] || !cands[i][0]) continue;
        sys->dl_handle = dlopen(cands[i], RTLD_NOW | RTLD_LOCAL);
        if (sys->dl_handle) {
            msg_Info(p_filter, "Loaded MacFrame engine from %s", cands[i]);
            break;
        }
    }
    if (!sys->dl_handle) {
        msg_Warn(p_filter, "Could not load libmacframe.dylib (%s)", dlerror());
        return false;
    }

#define LOAD_SYM(field, name)                                               \
    do {                                                                    \
        sys->field = (name##_fn)dlsym(sys->dl_handle, #name);               \
        if (!sys->field) {                                                  \
            msg_Err(p_filter, "Missing symbol %s in libmacframe", #name);   \
            dlclose(sys->dl_handle);                                        \
            sys->dl_handle = NULL;                                          \
            return false;                                                   \
        }                                                                   \
    } while (0)

    LOAD_SYM(fn_init_default, mf_config_init_default);
    LOAD_SYM(fn_create,       mf_engine_create);
    LOAD_SYM(fn_push,         mf_engine_push);
    LOAD_SYM(fn_pull,         mf_engine_pull);
    LOAD_SYM(fn_flush,        mf_engine_flush);
    LOAD_SYM(fn_reset,        mf_engine_reset);
    LOAD_SYM(fn_get_stats,    mf_engine_get_stats);
    LOAD_SYM(fn_enable_ipc,   mf_engine_enable_ipc);
    LOAD_SYM(fn_destroy,      mf_engine_destroy);
    LOAD_SYM(fn_ipc_open,     mf_ipc_open);
    LOAD_SYM(fn_ipc_close,    mf_ipc_close);
#undef LOAD_SYM
    return true;
}

static void attach_vlc_color_metadata(CVPixelBufferRef pb, const video_format_t *fmt)
{
    if (!pb || !fmt) return;
    if (fmt->primaries == COLOR_PRIMARIES_BT2020) {
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, kCVAttachmentMode_ShouldPropagate);
    } else if (fmt->primaries == COLOR_PRIMARIES_BT709) {
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    }
    if (fmt->transfer == TRANSFER_FUNC_SMPTE_ST2084) {
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, kCVAttachmentMode_ShouldPropagate);
    } else if (fmt->transfer == TRANSFER_FUNC_HLG) {
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, kCVAttachmentMode_ShouldPropagate);
    } else if (fmt->transfer == TRANSFER_FUNC_BT709) {
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    }
    if (fmt->space == COLOR_SPACE_BT2020) {
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, kCVAttachmentMode_ShouldPropagate);
    } else if (fmt->space == COLOR_SPACE_BT709) {
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    } else if (fmt->space == COLOR_SPACE_BT601) {
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_601_4, kCVAttachmentMode_ShouldPropagate);
    }
}

static CVPixelBufferRef vlc_pic_to_cvpixelbuffer(picture_t *pic)
{
    const video_format_t *fmt = &pic->format;
    int w = (int)fmt->i_visible_width ? (int)fmt->i_visible_width : (int)fmt->i_width;
    int h = (int)fmt->i_visible_height ? (int)fmt->i_visible_height : (int)fmt->i_height;
    bool full = fmt->b_color_range_full;
    OSType cv_fmt = full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;

    CFMutableDictionaryRef attrs = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFMutableDictionaryRef io = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(attrs, kCVPixelBufferIOSurfacePropertiesKey, io);
    CFDictionarySetValue(attrs, kCVPixelBufferMetalCompatibilityKey, kCFBooleanTrue);

    CVPixelBufferRef pb = NULL;
    CVReturn cr = CVPixelBufferCreate(kCFAllocatorDefault, w, h, cv_fmt, attrs, &pb);
    CFRelease(io);
    CFRelease(attrs);
    if (cr != kCVReturnSuccess || !pb) return NULL;

    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *dst_y = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    size_t sy = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    uint8_t *dst_uv = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    size_t suv = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);

    for (int y = 0; y < h; ++y) {
        memcpy(dst_y + y * sy, pic->p[Y_PLANE].p_pixels + y * pic->p[Y_PLANE].i_pitch, (size_t)w);
    }

    if (fmt->i_chroma == VLC_CODEC_NV12) {
        for (int y = 0; y < h / 2; ++y) {
            memcpy(dst_uv + y * suv, pic->p[U_PLANE].p_pixels + y * pic->p[U_PLANE].i_pitch, (size_t)w);
        }
    } else {
        int u_idx = (fmt->i_chroma == VLC_CODEC_YV12) ? V_PLANE : U_PLANE;
        int v_idx = (fmt->i_chroma == VLC_CODEC_YV12) ? U_PLANE : V_PLANE;
        int hw = w / 2;
        for (int y = 0; y < h / 2; ++y) {
            const uint8_t *su = pic->p[u_idx].p_pixels + y * pic->p[u_idx].i_pitch;
            const uint8_t *sv = pic->p[v_idx].p_pixels + y * pic->p[v_idx].i_pitch;
            uint8_t *duv = dst_uv + y * suv;
            int x = 0;
            for (; x + 16 <= hw; x += 16) {
                uint8x16x2_t pair;
                pair.val[0] = vld1q_u8(su + x);
                pair.val[1] = vld1q_u8(sv + x);
                vst2q_u8(duv + x * 2, pair);
            }
            for (; x < hw; ++x) {
                duv[2 * x + 0] = su[x];
                duv[2 * x + 1] = sv[x];
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
    attach_vlc_color_metadata(pb, fmt);
    return pb;
}

static picture_t *cvpixelbuffer_to_vlc_pic(filter_t *p_filter, const picture_t *tmpl, CVPixelBufferRef pb, double pts_sec)
{
    picture_t *out = NULL;
    if (is_cvpx_chroma(p_filter->fmt_out.video.i_chroma)) {
        out = picture_NewFromFormat(&p_filter->fmt_out.video);
        if (!out) {
            CVPixelBufferRelease(pb);
            return NULL;
        }
        if (mf_cvpx_attach(out, pb) != VLC_SUCCESS) {
            CVPixelBufferRelease(pb);
            return NULL;
        }
        CVPixelBufferRelease(pb);
    } else {
        out = filter_NewPicture(p_filter);
        if (!out) {
            CVPixelBufferRelease(pb);
            return NULL;
        }
        int w = (int)out->format.i_visible_width ? (int)out->format.i_visible_width : (int)out->format.i_width;
        int h = (int)out->format.i_visible_height ? (int)out->format.i_visible_height : (int)out->format.i_height;
        CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        const uint8_t *src_y = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
        size_t sy = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
        const uint8_t *src_uv = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
        size_t suv = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);

        for (int y = 0; y < h; ++y) {
            memcpy(out->p[Y_PLANE].p_pixels + y * out->p[Y_PLANE].i_pitch, src_y + y * sy, (size_t)w);
        }
        if (out->format.i_chroma == VLC_CODEC_NV12) {
            for (int y = 0; y < h / 2; ++y) {
                memcpy(out->p[U_PLANE].p_pixels + y * out->p[U_PLANE].i_pitch, src_uv + y * suv, (size_t)w);
            }
        } else {
            int u_idx = (out->format.i_chroma == VLC_CODEC_YV12) ? V_PLANE : U_PLANE;
            int v_idx = (out->format.i_chroma == VLC_CODEC_YV12) ? U_PLANE : V_PLANE;
            int hw = w / 2;
            for (int y = 0; y < h / 2; ++y) {
                const uint8_t *suv_row = src_uv + y * suv;
                uint8_t *du = out->p[u_idx].p_pixels + y * out->p[u_idx].i_pitch;
                uint8_t *dv = out->p[v_idx].p_pixels + y * out->p[v_idx].i_pitch;
                int x = 0;
                for (; x + 16 <= hw; x += 16) {
                    uint8x16x2_t pair = vld2q_u8(suv_row + x * 2);
                    vst1q_u8(du + x, pair.val[0]);
                    vst1q_u8(dv + x, pair.val[1]);
                }
                for (; x < hw; ++x) {
                    du[x] = suv_row[2 * x + 0];
                    dv[x] = suv_row[2 * x + 1];
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferRelease(pb);
    }

    if (tmpl) {
        picture_CopyProperties(out, tmpl);
    }
    out->date = (vlc_tick_t)llround(pts_sec * (double)CLOCK_FREQ);
    out->b_progressive = true;
    out->p_next = NULL;
    return out;
}

static bool ensure_engine(filter_t *p_filter, filter_sys_t *sys, uint32_t cv_fmt, int w, int h)
{
    double desired_fps = compute_target_fps(sys->ipc_state, sys->in_fps);
    if (sys->engine && sys->width == w && sys->height == h &&
        sys->cv_pixfmt == cv_fmt && fabs(sys->target_fps - desired_fps) < 0.5) {
        return true;
    }

    if (sys->engine) {
        sys->fn_destroy(sys->engine);
        sys->engine = NULL;
    }

    mf_config cfg;
    sys->fn_init_default(&cfg, MF_PRESET_FILM);
    cfg.width           = w;
    cfg.height          = h;
    cfg.cv_pixel_format = cv_fmt;
    cfg.in_fps          = sys->in_fps;
    cfg.out_fps         = desired_fps;
    cfg.backend         = MF_BACKEND_MFLOW;

    char errbuf[256] = {0};
    sys->engine = sys->fn_create(&cfg, errbuf, sizeof(errbuf));
    if (!sys->engine) {
        msg_Warn(p_filter, "mf_engine_create failed: %s", errbuf);
        return false;
    }
    sys->fn_enable_ipc(sys->engine, 1);
    sys->width      = w;
    sys->height     = h;
    sys->cv_pixfmt  = cv_fmt;
    sys->target_fps = desired_fps;
    msg_Info(p_filter, "MacFrame VLC active: %dx%d %.2f->%.2ffps", w, h, sys->in_fps, desired_fps);
    return true;
}

static picture_t *Filter(filter_t *p_filter, picture_t *p_pic)
{
    if (!p_pic) return NULL;
    filter_sys_t *sys = p_filter->p_sys;
    if (!sys || !sys->dl_handle) return p_pic;

    bool enabled = (!sys->ipc_state || sys->ipc_state->enabled != 0);
    if (!enabled) {
        if (sys->was_enabled && sys->engine) {
            sys->fn_reset(sys->engine);
        }
        sys->was_enabled = false;
        return p_pic;
    }
    sys->was_enabled = true;

    CVPixelBufferRef in_pb = NULL;
    bool release_in_pb = false;
    if (is_cvpx_chroma(p_pic->format.i_chroma)) {
        in_pb = mf_cvpx_get_ref(p_pic);
    } else {
        in_pb = vlc_pic_to_cvpixelbuffer(p_pic);
        release_in_pb = true;
    }
    if (!in_pb) {
        return p_pic;
    }

    int w = (int)CVPixelBufferGetWidth(in_pb);
    int h = (int)CVPixelBufferGetHeight(in_pb);
    uint32_t cv_fmt = (uint32_t)CVPixelBufferGetPixelFormatType(in_pb);

    if (!ensure_engine(p_filter, sys, cv_fmt, w, h)) {
        if (release_in_pb) CVPixelBufferRelease(in_pb);
        return p_pic;
    }

    if (sys->last_in_date != VLC_TICK_INVALID && p_pic->date != VLC_TICK_INVALID) {
        double dt = (double)(p_pic->date - sys->last_in_date) / (double)CLOCK_FREQ;
        if (dt < 0.0 || dt > 2.0) {
            sys->fn_reset(sys->engine);
        }
    }
    sys->last_in_date = p_pic->date;

    double pts_sec = (p_pic->date != VLC_TICK_INVALID) ? ((double)p_pic->date / (double)CLOCK_FREQ) : 0.0;
    sys->fn_push(sys->engine, in_pb, pts_sec);
    if (release_in_pb) {
        CVPixelBufferRelease(in_pb);
    }

    if (sys->last_tmpl) {
        picture_Release(sys->last_tmpl);
    }
    sys->last_tmpl = p_pic; /* keep last picture properties, released on next frame or close */

    picture_t *p_head = NULL;
    picture_t **pp_tail = &p_head;
    CVPixelBufferRef out_pb = NULL;
    double out_pts = 0.0;
    while (sys->fn_pull(sys->engine, &out_pb, &out_pts) == MF_OK && out_pb) {
        picture_t *out = cvpixelbuffer_to_vlc_pic(p_filter, sys->last_tmpl, out_pb, out_pts);
        if (out) {
            *pp_tail = out;
            pp_tail = &out->p_next;
        }
    }
    return p_head;
}

static void Flush(filter_t *p_filter)
{
    filter_sys_t *sys = p_filter->p_sys;
    if (sys && sys->engine) {
        sys->fn_reset(sys->engine);
    }
    if (sys && sys->last_tmpl) {
        picture_Release(sys->last_tmpl);
        sys->last_tmpl = NULL;
    }
    if (sys) {
        sys->last_in_date = VLC_TICK_INVALID;
    }
}

static int Open(vlc_object_t *p_this)
{
    filter_t *p_filter = (filter_t *)p_this;
    if (p_filter->fmt_in.video.i_chroma != p_filter->fmt_out.video.i_chroma ||
        !is_supported_chroma(p_filter->fmt_in.video.i_chroma)) {
        return VLC_EGENERIC;
    }

    filter_sys_t *sys = (filter_sys_t *)calloc(1, sizeof(*sys));
    if (!sys) return VLC_ENOMEM;

    if (!load_macframe_lib(p_filter, sys)) {
        free(sys);
        return VLC_EGENERIC;
    }
    sys->ipc_state = sys->fn_ipc_open ? sys->fn_ipc_open() : NULL;
    if (sys->ipc_state && sys->ipc_state->magic == MF_IPC_MAGIC) {
        snprintf(sys->ipc_state->active_client, sizeof(sys->ipc_state->active_client), "%s", "VLC");
    }

    if (p_filter->fmt_in.video.i_frame_rate > 0 && p_filter->fmt_in.video.i_frame_rate_base > 0) {
        sys->in_fps = (double)p_filter->fmt_in.video.i_frame_rate /
                      (double)p_filter->fmt_in.video.i_frame_rate_base;
    } else {
        sys->in_fps = 24.0;
    }
    sys->last_in_date = VLC_TICK_INVALID;

    p_filter->p_sys           = sys;
    p_filter->pf_video_filter = Filter;
    p_filter->pf_flush        = Flush;
    return VLC_SUCCESS;
}

static void Close(vlc_object_t *p_this)
{
    filter_t *p_filter = (filter_t *)p_this;
    filter_sys_t *sys = p_filter->p_sys;
    if (!sys) return;

    if (sys->last_tmpl) {
        picture_Release(sys->last_tmpl);
        sys->last_tmpl = NULL;
    }
    if (sys->ipc_state && sys->fn_ipc_close) {
        sys->fn_ipc_close(sys->ipc_state);
    }
    if (sys->engine && sys->fn_destroy) {
        sys->fn_destroy(sys->engine);
    }
    if (sys->dl_handle) {
        dlclose(sys->dl_handle);
    }
    free(sys);
}

vlc_module_begin()
    set_shortname(N_("MacFrame"))
    set_description(N_("Apple Silicon Metal real-time frame interpolation"))
    set_capability("video filter", 0)
    set_category(CAT_VIDEO)
    set_subcategory(SUBCAT_VIDEO_VFILTER)
    add_shortcut("macframe")
    set_callbacks(Open, Close)
vlc_module_end()
