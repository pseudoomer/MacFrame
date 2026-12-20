// SPDX-License-Identifier: LicenseRef-MITNC-1.0
#include "macframe/macframe.h"

#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <memory>
#include <string>
#include <unistd.h>
#include <vector>

namespace {

static CVPixelBufferRef create_nv12_buffer(int w, int h) {
    NSDictionary *attrs = @{
        (id)kCVPixelBufferMetalCompatibilityKey : @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey : @{}
    };
    CVPixelBufferRef pb = nullptr;
    CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                        (__bridge CFDictionaryRef)attrs, &pb);
    return pb;
}

static inline uint8_t float_to_video_y(float v) {
    v = std::clamp(v, 0.0f, 1.0f);
    return static_cast<uint8_t>(std::round(16.0f + v * 219.0f));
}

// Smooth band-limited procedural texture so sub-pixel ground-truth at any float (x, y) is exact
static float procedural_bg(float x, float y) {
    float v = 0.50f
            + 0.22f * std::sin(x * 0.045f) * std::cos(y * 0.040f)
            + 0.14f * std::sin((x + y) * 0.085f)
            + 0.09f * std::cos((x - y * 1.3f) * 0.12f);
    return std::clamp(v, 0.05f, 0.95f);
}

static void fill_synthetic_pan(CVPixelBufferRef pb, float shift_x, float shift_y, float gain = 1.0f) {
    CVPixelBufferLockBaseAddress(pb, 0);
    int w = (int)CVPixelBufferGetWidthOfPlane(pb, 0);
    int h = (int)CVPixelBufferGetHeightOfPlane(pb, 0);
    size_t stride_y = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    uint8_t *base_y = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);

    for (int y = 0; y < h; ++y) {
        uint8_t *row = base_y + y * stride_y;
        for (int x = 0; x < w; ++x) {
            float val = procedural_bg(float(x) - shift_x, float(y) - shift_y) * gain;
            row[x] = float_to_video_y(val);
        }
    }

    int uw = (int)CVPixelBufferGetWidthOfPlane(pb, 1);
    int uh = (int)CVPixelBufferGetHeightOfPlane(pb, 1);
    size_t stride_uv = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    uint8_t *base_uv = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    for (int y = 0; y < uh; ++y) {
        std::memset(base_uv + y * stride_uv, 128, uw * 2);
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
}

// Moving foreground disc occluding a moving background + optional static HUD logo & letterbox
static void fill_synthetic_scene(CVPixelBufferRef pb,
                                 float t,
                                 bool with_logo,
                                 bool with_letterbox) {
    CVPixelBufferLockBaseAddress(pb, 0);
    int w = (int)CVPixelBufferGetWidthOfPlane(pb, 0);
    int h = (int)CVPixelBufferGetHeightOfPlane(pb, 0);
    size_t stride_y = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    uint8_t *base_y = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);

    float bg_dx = 4.0f * t;
    float bg_dy = -2.0f * t;
    float fg_cx = w * 0.45f - 8.0f * t;
    float fg_cy = h * 0.52f + 4.0f * t;
    float fg_r  = std::min(w, h) * 0.16f;

    int bar_h = with_letterbox ? (h / 8) : 0;

    for (int y = 0; y < h; ++y) {
        uint8_t *row = base_y + y * stride_y;
        if (with_letterbox && (y < bar_h || y >= h - bar_h)) {
            std::memset(row, 16, w);
            continue;
        }
        for (int x = 0; x < w; ++x) {
            float val = procedural_bg(float(x) - bg_dx, float(y) - bg_dy);
            float dx = float(x) - fg_cx;
            float dy = float(y) - fg_cy;
            float dist = std::sqrt(dx * dx + dy * dy);
            if (dist < fg_r) {
                float fg_val = 0.65f + 0.25f * std::cos(dx * 0.15f) * std::sin(dy * 0.15f);
                float edge_w = std::clamp(fg_r - dist, 0.0f, 1.0f);
                val = val * (1.0f - edge_w) + fg_val * edge_w;
            }
            // High-contrast static HUD logo box in top-right corner
            if (with_logo && x >= w - 160 && x < w - 40 && y >= 40 && y < 100) {
                bool checker = (((x / 8) + (y / 8)) & 1) == 0;
                val = checker ? 0.92f : 0.12f;
            }
            row[x] = float_to_video_y(val);
        }
    }

    int uw = (int)CVPixelBufferGetWidthOfPlane(pb, 1);
    int uh = (int)CVPixelBufferGetHeightOfPlane(pb, 1);
    size_t stride_uv = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    uint8_t *base_uv = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    for (int y = 0; y < uh; ++y) {
        std::memset(base_uv + y * stride_uv, 128, uw * 2);
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);
}

struct QualityMetrics {
    double psnr_db = 0.0;
    double ssim = 0.0;
};

static QualityMetrics compute_luma_metrics(CVPixelBufferRef a,
                                           CVPixelBufferRef b,
                                           int x0 = 0, int y0 = 0,
                                           int x1 = -1, int y1 = -1) {
    CVPixelBufferLockBaseAddress(a, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(b, kCVPixelBufferLock_ReadOnly);

    int w = (int)CVPixelBufferGetWidthOfPlane(a, 0);
    int h = (int)CVPixelBufferGetHeightOfPlane(a, 0);
    if (x1 < 0) x1 = w;
    if (y1 < 0) y1 = h;

    size_t sa = CVPixelBufferGetBytesPerRowOfPlane(a, 0);
    size_t sb = CVPixelBufferGetBytesPerRowOfPlane(b, 0);
    const uint8_t *pa = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(a, 0);
    const uint8_t *pb = (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(b, 0);

    double mse_sum = 0.0;
    double ssim_sum = 0.0;
    size_t ssim_blocks = 0;
    size_t count = 0;

    for (int y = y0; y < y1; ++y) {
        const uint8_t *ra = pa + y * sa;
        const uint8_t *rb = pb + y * sb;
        for (int x = x0; x < x1; ++x) {
            double d = double(ra[x]) - double(rb[x]);
            mse_sum += d * d;
            count++;
        }
    }

    // 8x8 block SSIM
    const double C1 = (0.01 * 255.0) * (0.01 * 255.0);
    const double C2 = (0.03 * 255.0) * (0.03 * 255.0);
    for (int by = y0; by + 8 <= y1; by += 8) {
        for (int bx = x0; bx + 8 <= x1; bx += 8) {
            double ma = 0.0, mb = 0.0;
            for (int dy = 0; dy < 8; ++dy) {
                for (int dx = 0; dx < 8; ++dx) {
                    ma += pa[(by + dy) * sa + (bx + dx)];
                    mb += pb[(by + dy) * sb + (bx + dx)];
                }
            }
            ma /= 64.0;
            mb /= 64.0;
            double va = 0.0, vb = 0.0, cov = 0.0;
            for (int dy = 0; dy < 8; ++dy) {
                for (int dx = 0; dx < 8; ++dx) {
                    double da = pa[(by + dy) * sa + (bx + dx)] - ma;
                    double db = pb[(by + dy) * sb + (bx + dx)] - mb;
                    va  += da * da;
                    vb  += db * db;
                    cov += da * db;
                }
            }
            va /= 63.0;
            vb /= 63.0;
            cov /= 63.0;
            double num = (2.0 * ma * mb + C1) * (2.0 * cov + C2);
            double den = (ma * ma + mb * mb + C1) * (va + vb + C2);
            ssim_sum += num / den;
            ssim_blocks++;
        }
    }

    CVPixelBufferUnlockBaseAddress(b, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferUnlockBaseAddress(a, kCVPixelBufferLock_ReadOnly);

    double mse = mse_sum / std::max<size_t>(count, 1);
    double psnr = (mse <= 1e-6) ? 99.0 : (10.0 * std::log10((255.0 * 255.0) / mse));
    double ssim = ssim_blocks ? (ssim_sum / double(ssim_blocks)) : 1.0;
    return {psnr, ssim};
}

static int cmd_synth() {
    const int W = 960, H = 540;
    printf("=== MacFrame Synthetic Ground-Truth Benchmark (%dx%d) ===\n", W, H);

    // 1. Sub-pixel translation EPE & PSNR (Blend vs MF-Flow vs VT-FRC)
    const float gt_dx = 4.5f;
    const float gt_dy = -2.25f;
    CVPixelBufferRef f0 = create_nv12_buffer(W, H);
    CVPixelBufferRef f1 = create_nv12_buffer(W, H);
    CVPixelBufferRef f_gt = create_nv12_buffer(W, H);
    fill_synthetic_pan(f0, 0.0f, 0.0f);
    fill_synthetic_pan(f1, gt_dx, gt_dy);
    fill_synthetic_pan(f_gt, gt_dx * 0.5f, gt_dy * 0.5f);

    auto eval_backend_pan = [&](mf_backend backend, const char *name, double &out_psnr, double &out_epe) {
        mf_config cfg;
        mf_config_init_default(&cfg, MF_PRESET_FILM);
        cfg.width = W;
        cfg.height = H;
        cfg.backend = backend;
        cfg.governor = 0;
        cfg.quality = 1.0f;

        char err[256]{};
        mf_engine *eng = mf_engine_create(&cfg, err, sizeof(err));
        if (!eng) {
            printf("  [FAIL] %s init failed: %s\n", name, err);
            return;
        }
        std::vector<float> flow(W * H * 2, 0.0f);
        CVPixelBufferRef out = nullptr;
        mf_engine_interpolate_pair(eng, f0, f1, 0.5f, &out,
                                   (backend == MF_BACKEND_MFLOW) ? flow.data() : nullptr);

        QualityMetrics qm = compute_luma_metrics(out, f_gt, 24, 24, W - 24, H - 24);
        out_psnr = qm.psnr_db;
        out_epe = 0.0;
        if (backend == MF_BACKEND_MFLOW) {
            double epe_sum = 0.0;
            size_t cnt = 0;
            for (int y = 24; y < H - 24; ++y) {
                for (int x = 24; x < W - 24; ++x) {
                    size_t idx = (size_t(y) * W + x) * 2;
                    // Flow F01 maps x in I0 to x + F01 in I1; since I1(x) = I0(x - d), F01 == (gt_dx, gt_dy)
                    double ex = flow[idx + 0] - gt_dx;
                    double ey = flow[idx + 1] - gt_dy;
                    epe_sum += std::hypot(ex, ey);
                    cnt++;
                }
            }
            out_epe = epe_sum / std::max<size_t>(cnt, 1);
            printf("  %-12s Pan PSNR: %6.2f dB | SSIM: %.4f | Flow EPE: %.3f px\n",
                   name, qm.psnr_db, qm.ssim, out_epe);
        } else {
            printf("  %-12s Pan PSNR: %6.2f dB | SSIM: %.4f\n",
                   name, qm.psnr_db, qm.ssim);
        }
        CVPixelBufferRelease(out);
        mf_engine_destroy(eng);
    };

    double psnr_blend = 0, epe_blend = 0;
    double psnr_mflow = 0, epe_mflow = 0;
    double psnr_vtfrc = 0, epe_vtfrc = 0;
    eval_backend_pan(MF_BACKEND_BLEND,  "Blend",   psnr_blend, epe_blend);
    eval_backend_pan(MF_BACKEND_MFLOW,  "MF-Flow", psnr_mflow, epe_mflow);
    eval_backend_pan(MF_BACKEND_VT_FRC, "VT-FRC",  psnr_vtfrc, epe_vtfrc);

    // 2. Occlusion + Static Logo + Letterbox test
    mf_config cfg;
    mf_config_init_default(&cfg, MF_PRESET_FILM);
    cfg.width = W;
    cfg.height = H;
    cfg.backend = MF_BACKEND_MFLOW;
    cfg.governor = 0;
    mf_engine *eng = mf_engine_create(&cfg, nullptr, 0);

    // Warm up static logo mask across 4 frames so static_lock engages
    for (int i = 0; i < 4; ++i) {
        fill_synthetic_scene(f0, float(i), true, true);
        fill_synthetic_scene(f1, float(i + 1), true, true);
        CVPixelBufferRef tmp = nullptr;
        mf_engine_interpolate_pair(eng, f0, f1, 0.5f, &tmp, nullptr);
        if (tmp) CVPixelBufferRelease(tmp);
    }

    fill_synthetic_scene(f0, 4.0f, true, true);
    fill_synthetic_scene(f1, 5.0f, true, true);
    fill_synthetic_scene(f_gt, 4.5f, true, true);
    CVPixelBufferRef out_occ = nullptr;
    mf_engine_interpolate_pair(eng, f0, f1, 0.5f, &out_occ, nullptr);

    QualityMetrics occ_all  = compute_luma_metrics(out_occ, f_gt, 16, H / 8, W - 16, H - H / 8);
    QualityMetrics occ_logo = compute_luma_metrics(out_occ, f_gt, W - 160, 40, W - 40, 100);
    QualityMetrics occ_bar  = compute_luma_metrics(out_occ, f_gt, 0, 0, W, H / 8 - 4);
    printf("  MF-Flow Occlusion Scene PSNR: %6.2f dB | Static Logo PSNR: %6.2f dB | Letterbox Bar PSNR: %6.2f dB\n",
           occ_all.psnr_db, occ_logo.psnr_db, occ_bar.psnr_db);
    CVPixelBufferRelease(out_occ);

    // 3. Brightness fade resilience test
    fill_synthetic_pan(f0, 0.0f, 0.0f, 0.85f);
    fill_synthetic_pan(f1, gt_dx, gt_dy, 1.00f);
    fill_synthetic_pan(f_gt, gt_dx * 0.5f, gt_dy * 0.5f, 0.925f);
    CVPixelBufferRef out_fade = nullptr;
    mf_engine_interpolate_pair(eng, f0, f1, 0.5f, &out_fade, nullptr);
    QualityMetrics qm_fade = compute_luma_metrics(out_fade, f_gt, 24, 24, W - 24, H - 24);
    printf("  MF-Flow Fade+Pan Scene  PSNR: %6.2f dB | SSIM: %.4f\n", qm_fade.psnr_db, qm_fade.ssim);
    CVPixelBufferRelease(out_fade);
    mf_engine_destroy(eng);

    CVPixelBufferRelease(f0);
    CVPixelBufferRelease(f1);
    CVPixelBufferRelease(f_gt);

    bool ok = (epe_mflow < 0.50) && ((psnr_mflow - psnr_blend) >= 4.0) && (occ_logo.psnr_db >= 45.0);
    printf("=== Synthetic Suite Result: %s ===\n", ok ? "PASS" : "FAIL");
    return ok ? 0 : 1;
}

static NSArray<AVAssetTrack *> *sync_tracks(AVAsset *asset, AVMediaType mediaType);

static std::vector<CVPixelBufferRef> decode_clip_frames(const char *path, int max_frames, double &out_fps) {
    std::vector<CVPixelBufferRef> frames;
    @autoreleasepool {
        NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]];
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
        NSArray<AVAssetTrack *> *tracks = sync_tracks(asset, AVMediaTypeVideo);
        if (tracks.count == 0) return frames;
        AVAssetTrack *track = tracks[0];
        out_fps = track.nominalFrameRate > 0 ? track.nominalFrameRate : 60.0;

        NSError *err = nil;
        AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&err];
        if (!reader) return frames;

        NSDictionary *out_settings = @{
            (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            (id)kCVPixelBufferMetalCompatibilityKey : @YES,
            (id)kCVPixelBufferIOSurfacePropertiesKey : @{}
        };
        AVAssetReaderTrackOutput *output =
            [[AVAssetReaderTrackOutput alloc] initWithTrack:track outputSettings:out_settings];
        [reader addOutput:output];
        [reader startReading];

        while ((int)frames.size() < max_frames) {
            CMSampleBufferRef sb = [output copyNextSampleBuffer];
            if (!sb) break;
            CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
            if (pb) {
                frames.push_back(CVPixelBufferRetain(pb));
            }
            CFRelease(sb);
        }
    }
    return frames;
}

static mf_backend parse_backend(const std::string &s) {
    if (s == "vtfrc" || s == "vt") return MF_BACKEND_VT_FRC;
    if (s == "blend") return MF_BACKEND_BLEND;
    if (s == "auto") return MF_BACKEND_AUTO;
    return MF_BACKEND_MFLOW;
}

static mf_preset parse_preset(const std::string &s) {
    if (s == "anime") return MF_PRESET_ANIME;
    if (s == "sports") return MF_PRESET_SPORTS;
    return MF_PRESET_FILM;
}

static int cmd_eval(const char *path, const std::string &backend_str, const std::string &preset_str, int max_pairs) {
    double fps = 60.0;
    auto frames = decode_clip_frames(path, max_pairs * 2 + 1, fps);
    if (frames.size() < 3) {
        fprintf(stderr, "Failed to decode enough frames from %s\n", path);
        return 1;
    }
    int w = (int)CVPixelBufferGetWidth(frames[0]);
    int h = (int)CVPixelBufferGetHeight(frames[0]);

    mf_config cfg;
    mf_config_init_default(&cfg, parse_preset(preset_str));
    cfg.width = w;
    cfg.height = h;
    cfg.backend = parse_backend(backend_str);
    cfg.governor = 0;

    mf_engine *eng = mf_engine_create(&cfg, nullptr, 0);
    if (!eng) return 1;

    double psnr_sum = 0.0, ssim_sum = 0.0;
    int pairs = 0;
    auto t0 = std::chrono::steady_clock::now();

    for (size_t i = 0; i + 2 < frames.size(); i += 2) {
        CVPixelBufferRef out = nullptr;
        mf_engine_interpolate_pair(eng, frames[i], frames[i + 2], 0.5f, &out, nullptr);
        if (out) {
            QualityMetrics qm = compute_luma_metrics(out, frames[i + 1]);
            psnr_sum += qm.psnr_db;
            ssim_sum += qm.ssim;
            pairs++;
            CVPixelBufferRelease(out);
        }
    }

    auto t1 = std::chrono::steady_clock::now();
    double ms_per_frame = std::chrono::duration<double, std::milli>(t1 - t0).count() / std::max(pairs, 1);

    printf("Eval [%s | preset=%s] on %s (%dx%d, %d held-out frames):\n",
           backend_str.c_str(), preset_str.c_str(), path, w, h, pairs);
    printf("  Mean PSNR: %6.2f dB | Mean SSIM: %.4f | Avg Time: %.2f ms/frame\n",
           psnr_sum / std::max(pairs, 1), ssim_sum / std::max(pairs, 1), ms_per_frame);

    for (auto pb : frames) CVPixelBufferRelease(pb);
    mf_engine_destroy(eng);
    return 0;
}

static int cmd_perf(const char *path, double out_fps, const std::string &backend_str, const std::string &preset_str, int in_count) {
    double src_fps = 24.0;
    auto frames = decode_clip_frames(path, in_count, src_fps);
    if (frames.size() < 4) {
        fprintf(stderr, "Failed to decode frames from %s\n", path);
        return 1;
    }
    // Simulate 24fps input -> out_fps (e.g. 120fps = 5x interpolation)
    src_fps = 24.0;
    int w = (int)CVPixelBufferGetWidth(frames[0]);
    int h = (int)CVPixelBufferGetHeight(frames[0]);

    mf_config cfg;
    mf_config_init_default(&cfg, parse_preset(preset_str));
    cfg.width = w;
    cfg.height = h;
    cfg.in_fps = src_fps;
    cfg.out_fps = out_fps;
    cfg.backend = parse_backend(backend_str);
    cfg.governor = 1;

    mf_engine *eng = mf_engine_create(&cfg, nullptr, 0);
    if (!eng) return 1;

    auto t0 = std::chrono::steady_clock::now();
    int total_out = 0;
    for (size_t i = 0; i < frames.size(); ++i) {
        mf_engine_push(eng, frames[i], double(i) / src_fps);
        CVPixelBufferRef out = nullptr;
        double pts = 0.0;
        while (mf_engine_pull(eng, &out, &pts) == MF_OK) {
            total_out++;
            CVPixelBufferRelease(out);
        }
    }
    mf_engine_flush(eng);
    CVPixelBufferRef out = nullptr;
    double pts = 0.0;
    while (mf_engine_pull(eng, &out, &pts) == MF_OK) {
        total_out++;
        CVPixelBufferRelease(out);
    }
    auto t1 = std::chrono::steady_clock::now();
    double wall_s = std::chrono::duration<double>(t1 - t0).count();

    mf_stats st{};
    mf_engine_get_stats(eng, &st);

    printf("Perf [%s | preset=%s | %.0f->%.0ffps] on %s (%dx%d):\n",
           backend_str.c_str(), preset_str.c_str(), src_fps, out_fps, path, w, h);
    printf("  Frames In: %llu | Frames Out: %d | Effective Throughput: %.1f fps (wall %.2fs)\n",
           st.frames_in, total_out, total_out / std::max(wall_s, 1e-6), wall_s);
    printf("  GPU Synth Avg: %.2f ms | P99: %.2f ms | Final Tier: Q%d | Mean Conf: %.2f | Fallback: %.1f%%\n",
           st.gpu_time_ms_avg, st.gpu_time_ms_p99, st.current_tier,
           st.mean_confidence, st.fallback_ratio * 100.0f);

    for (auto pb : frames) CVPixelBufferRelease(pb);
    mf_engine_destroy(eng);
    return 0;
}

struct ExportOptions {
    std::string input_path;
    std::string output_path;
    std::string fps_spec = "2x";
    std::string backend = "mflow";
    std::string preset = "film";
    std::string codec = "hevc"; // hevc | h264 | prores
    double bitrate_mbps = 0.0;  // 0 = auto
    float quality = 1.0f;
    int has_guard = 0;
    float guard = 0.72f;
    int has_smoothness = 0;
    float smoothness = 1.0f;
    int has_scene = 0;
    int scene_detect = 1;
    int has_dedup = 0;
    int dedup = 0;
    int has_static_lock = 0;
    int static_lock = 1;
    int has_letterbox = 0;
    int letterbox = 1;
    bool progress_json = false;
};

static std::string lowercase_ext(const std::string &path) {
    std::string ext = std::filesystem::path(path).extension().string();
    std::transform(ext.begin(), ext.end(), ext.begin(),
                   [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
    return ext;
}

static std::string json_escape(const std::string &s) {
    std::string out;
    out.reserve(s.size() + 8);
    for (char c : s) {
        if (c == '\\') out += "\\\\";
        else if (c == '"') out += "\\\"";
        else if (c == '\n') out += "\\n";
        else if (c == '\r') out += "\\r";
        else out += c;
    }
    return out;
}

static void emit_error(bool json, const std::string &msg) {
    if (json) {
        printf("{\"event\":\"error\",\"message\":\"%s\"}\n", json_escape(msg).c_str());
        fflush(stdout);
    } else {
        fprintf(stderr, "Error: %s\n", msg.c_str());
    }
}

static std::string find_ffmpeg_bin() {
    if (const char *envp = std::getenv("MACFRAME_FFMPEG_PATH")) {
        if (std::strcmp(envp, "none") == 0) return "";
        if (envp[0] && access(envp, X_OK) == 0) return envp;
    }
    const char *fixed[] = {"/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"};
    for (const char *p : fixed) {
        if (access(p, X_OK) == 0) return p;
    }
    if (const char *path_env = std::getenv("PATH")) {
        std::string all = path_env;
        size_t pos = 0;
        while (pos <= all.size()) {
            size_t next = all.find(':', pos);
            std::string dir = (next == std::string::npos) ? all.substr(pos) : all.substr(pos, next - pos);
            if (!dir.empty()) {
                std::string cand = dir + "/ffmpeg";
                if (access(cand.c_str(), X_OK) == 0) return cand;
            }
            if (next == std::string::npos) break;
            pos = next + 1;
        }
    }
    return "";
}

static int run_tool(const std::string &exe, NSArray<NSString *> *args, std::string &err_out) {
    @autoreleasepool {
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:exe.c_str()]];
        task.arguments = args;
        NSPipe *errPipe = [NSPipe pipe];
        task.standardInput = [NSFileHandle fileHandleWithNullDevice];
        task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
        task.standardError = errPipe;
        NSError *launchErr = nil;
        if (![task launchAndReturnError:&launchErr]) {
            err_out = launchErr ? launchErr.localizedDescription.UTF8String : "Failed to launch process";
            return -1;
        }
        NSFileHandle *errHandle = [errPipe fileHandleForReading];
        __block NSData *errData = nil;
        dispatch_semaphore_t errSem = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            errData = [errHandle readDataToEndOfFile];
            dispatch_semaphore_signal(errSem);
        });
        [task waitUntilExit];
        dispatch_semaphore_wait(errSem, DISPATCH_TIME_FOREVER);
        if (errData.length > 0) {
            NSString *s = [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding];
            if (s) err_out = s.UTF8String;
        }
        return task.terminationStatus;
    }
}

static double resolve_target_fps(const std::string &spec, double src_fps) {
    if (spec.empty() || spec == "auto" || spec == "2x" || spec == "2.0x") {
        return std::clamp(src_fps * 2.0, 1.0, 240.0);
    }
    if (spec.back() == 'x' || spec.back() == 'X') {
        try {
            double mult = std::stod(spec.substr(0, spec.size() - 1));
            if (mult > 0.1) return std::clamp(src_fps * mult, 1.0, 240.0);
        } catch (...) {}
    }
    try {
        double f = std::stod(spec);
        if (f > 1.0) return std::clamp(f, 1.0, 240.0);
    } catch (...) {}
    return std::clamp(src_fps * 2.0, 1.0, 240.0);
}

static NSArray<AVAssetTrack *> *sync_tracks(AVAsset *asset, AVMediaType mediaType) {
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSArray<AVAssetTrack *> *found = @[];
    [asset loadTracksWithMediaType:mediaType
                 completionHandler:^(NSArray<AVAssetTrack *> *tracks, NSError *error) {
                     (void)error;
                     found = tracks ?: @[];
                     dispatch_semaphore_signal(sem);
                 }];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    return found;
}

static AVAssetTrack *sync_first_track(AVAsset *asset, AVMediaType mediaType) {
    return sync_tracks(asset, mediaType).firstObject;
}

static int cmd_export(const ExportOptions &opt) {
    @autoreleasepool {
        if (opt.input_path.empty() || opt.output_path.empty()) {
            emit_error(opt.progress_json, "Both input path and --output path are required");
            return 1;
        }
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *inPath = [NSString stringWithUTF8String:opt.input_path.c_str()];
        NSString *outPath = [NSString stringWithUTF8String:opt.output_path.c_str()];
        if (![fm fileExistsAtPath:inPath]) {
            emit_error(opt.progress_json, "Input file does not exist: " + opt.input_path);
            return 1;
        }

        std::string in_ext = lowercase_ext(opt.input_path);
        std::string out_ext = lowercase_ext(opt.output_path);
        bool in_needs_remux = (in_ext == ".mkv" || in_ext == ".webm" || in_ext == ".ts" || in_ext == ".avi");
        bool out_is_mkv = (out_ext == ".mkv");

        if (opt.codec == "prores" && !out_is_mkv && out_ext != ".mov") {
            emit_error(opt.progress_json, "Apple ProRes output requires .mov or .mkv container");
            return 1;
        }

        std::string ffmpeg_bin = find_ffmpeg_bin();
        if ((in_needs_remux || out_is_mkv) && ffmpeg_bin.empty()) {
            emit_error(opt.progress_json,
                       "ffmpeg is required for MKV / container remux export (install via `brew install ffmpeg`).");
            return 1;
        }

        NSString *outDir = [outPath stringByDeletingLastPathComponent];
        if (outDir.length > 0 && ![fm fileExistsAtPath:outDir]) {
            NSError *dirErr = nil;
            if (![fm createDirectoryAtPath:outDir withIntermediateDirectories:YES attributes:nil error:&dirErr]) {
                emit_error(opt.progress_json,
                           std::string("Failed to create output directory: ") +
                               (dirErr ? dirErr.localizedDescription.UTF8String : "unknown error"));
                return 1;
            }
        }

        std::string tmp_id = std::to_string((unsigned long)getpid()) + "_" +
                             std::to_string((unsigned long)std::chrono::steady_clock::now().time_since_epoch().count());
        NSString *tmpInMov = [NSTemporaryDirectory()
            stringByAppendingPathComponent:[NSString stringWithFormat:@"mf_in_%s.mov", tmp_id.c_str()]];
        NSString *tmpInMp4 = [NSTemporaryDirectory()
            stringByAppendingPathComponent:[NSString stringWithFormat:@"mf_in_%s.mp4", tmp_id.c_str()]];
        NSString *tmpOutMov = [NSTemporaryDirectory()
            stringByAppendingPathComponent:[NSString stringWithFormat:@"mf_out_%s.mov", tmp_id.c_str()]];
        auto cleanup_temps = [&]() {
            [fm removeItemAtPath:tmpInMov error:nil];
            [fm removeItemAtPath:tmpInMp4 error:nil];
            [fm removeItemAtPath:tmpOutMov error:nil];
        };

        bool used_prores_fallback = false;
        bool src_is_8bit_sdr = false;
        bool probed_src_pixfmt = false;
        auto probe_source_8bit_sdr = [&]() {
            if (probed_src_pixfmt || ffmpeg_bin.empty()) return;
            probed_src_pixfmt = true;
            std::string probeOut;
            (void)run_tool(ffmpeg_bin, @[@"-nostdin", @"-hide_banner", @"-i", inPath], probeOut);
            size_t pos = 0;
            while ((pos = probeOut.find("Video:", pos)) != std::string::npos) {
                size_t nl = probeOut.find('\n', pos);
                std::string line = probeOut.substr(pos, nl == std::string::npos ? std::string::npos : nl - pos);
                if (line.find("attached pic") != std::string::npos) {
                    pos = (nl == std::string::npos) ? probeOut.size() : nl + 1;
                    continue;
                }
                bool ten_bit = (line.find("p10") != std::string::npos ||
                                line.find("p12") != std::string::npos ||
                                line.find("p16") != std::string::npos ||
                                line.find("p010") != std::string::npos ||
                                line.find("10le") != std::string::npos ||
                                line.find("10be") != std::string::npos ||
                                line.find("12le") != std::string::npos ||
                                line.find("12be") != std::string::npos ||
                                line.find("rgb48") != std::string::npos);
                bool hdr_sig = (line.find("smpte2084") != std::string::npos ||
                                line.find("arib-std-b67") != std::string::npos ||
                                line.find("bt2020") != std::string::npos);
                src_is_8bit_sdr = (!ten_bit && !hdr_sig);
                break;
            }
        };
        auto transcode_to_prores_tmp = [&](std::string &outErr) -> bool {
            probe_source_8bit_sdr();
            [fm removeItemAtPath:tmpInMov error:nil];
            int rc = run_tool(ffmpeg_bin,
                              @[@"-nostdin", @"-y", @"-v", @"error", @"-i", inPath, @"-map", @"0:v:0",
                                @"-c:v", @"prores_videotoolbox", @"-profile:v", @"hq", tmpInMov],
                              outErr);
            if (rc == 0 && [fm fileExistsAtPath:tmpInMov]) {
                used_prores_fallback = true;
                return true;
            }
            std::string ksErr;
            rc = run_tool(ffmpeg_bin,
                          @[@"-nostdin", @"-y", @"-v", @"error", @"-i", inPath, @"-map", @"0:v:0",
                            @"-c:v", @"prores_ks", @"-profile:v", @"3", tmpInMov],
                          ksErr);
            if (rc == 0 && [fm fileExistsAtPath:tmpInMov]) {
                used_prores_fallback = true;
                return true;
            }
            if (!ksErr.empty()) outErr = ksErr;
            return false;
        };

        NSString *readPath = inPath;
        if (in_needs_remux) {
            std::string ffErr;
            int rc = run_tool(ffmpeg_bin,
                              @[@"-nostdin", @"-y", @"-v", @"error", @"-i", inPath, @"-map", @"0:v:0", @"-c:v", @"copy", tmpInMov],
                              ffErr);
            if (rc == 0 && [fm fileExistsAtPath:tmpInMov]) {
                readPath = tmpInMov;
            } else {
                // .mov rejects VP9/AV1; try lossless stream-copy into .mp4 first (hardware AV1 can decode natively).
                std::string mp4Err;
                int rc2 = run_tool(ffmpeg_bin,
                                   @[@"-nostdin", @"-y", @"-v", @"error", @"-i", inPath, @"-map", @"0:v:0", @"-c:v", @"copy", tmpInMp4],
                                   mp4Err);
                if (rc2 == 0 && [fm fileExistsAtPath:tmpInMp4]) {
                    readPath = tmpInMp4;
                } else {
                    std::string proresErr;
                    if (!transcode_to_prores_tmp(proresErr)) {
                        cleanup_temps();
                        emit_error(opt.progress_json, "ffmpeg demux failed for input: " + (proresErr.empty() ? ffErr : proresErr));
                        return 1;
                    }
                    readPath = tmpInMov;
                }
            }
        }

        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:readPath] options:nil];
        AVAssetTrack *videoTrack = sync_first_track(asset, AVMediaTypeVideo);
        if (!videoTrack && in_needs_remux && !used_prores_fallback) {
            std::string proresErr;
            if (transcode_to_prores_tmp(proresErr)) {
                asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:tmpInMov] options:nil];
                videoTrack = sync_first_track(asset, AVMediaTypeVideo);
            }
        }
        if (!videoTrack) {
            cleanup_temps();
            emit_error(opt.progress_json, "No readable video track found in input");
            return 1;
        }

        // Preserve soft subtitles/chapters in MP4/MOV inputs when ffmpeg is available.
        bool src_has_subtitles = false;
        if (!in_needs_remux && !out_is_mkv) {
            NSArray<AVAssetTrack *> *subTracks = sync_tracks(asset, AVMediaTypeSubtitle);
            NSArray<AVAssetTrack *> *txtTracks = sync_tracks(asset, AVMediaTypeText);
            src_has_subtitles = (subTracks.count > 0 || txtTracks.count > 0);
        }
        bool use_ffmpeg_mux = (in_needs_remux || out_is_mkv || (src_has_subtitles && !ffmpeg_bin.empty()));
        NSString *writePath = use_ffmpeg_mux ? tmpOutMov : outPath;
        AVFileType writeFileType = AVFileTypeQuickTimeMovie;
        if (!use_ffmpeg_mux) {
            if (out_ext == ".mp4") writeFileType = AVFileTypeMPEG4;
            else if (out_ext == ".m4v") writeFileType = AVFileTypeAppleM4V;
            else writeFileType = AVFileTypeQuickTimeMovie;
        }

        CMFormatDescriptionRef fmtDesc =
            (__bridge CMFormatDescriptionRef)videoTrack.formatDescriptions.firstObject;
        if (in_needs_remux && !used_prores_fallback && fmtDesc && CMFormatDescriptionGetMediaSubType(fmtDesc) == 'hev1') {
            std::string ffErr;
            if (run_tool(ffmpeg_bin,
                         @[@"-nostdin", @"-y", @"-v", @"error", @"-i", inPath, @"-map", @"0:v:0", @"-c:v", @"copy", @"-tag:v", @"hvc1", tmpInMov],
                         ffErr) == 0) {
                asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:tmpInMov] options:nil];
                AVAssetTrack *reloadedTrack = sync_first_track(asset, AVMediaTypeVideo);
                if (reloadedTrack) {
                    videoTrack = reloadedTrack;
                    fmtDesc = (__bridge CMFormatDescriptionRef)videoTrack.formatDescriptions.firstObject;
                }
            }
        }

        NSArray<AVAssetTrack *> *audioTracks = use_ffmpeg_mux ? @[] : sync_tracks(asset, AVMediaTypeAudio);

        double src_fps = videoTrack.nominalFrameRate > 1.0f ? (double)videoTrack.nominalFrameRate : 24.0;
        double target_fps = resolve_target_fps(opt.fps_spec, src_fps);
        double duration_s = CMTimeGetSeconds(asset.duration);
        if (!std::isfinite(duration_s) || duration_s <= 0.0) {
            duration_s = CMTimeGetSeconds(videoTrack.timeRange.duration);
        }
        if (!std::isfinite(duration_s) || duration_s <= 0.0) duration_s = 1.0;

        bool is_pq = false;
        bool is_hlg = false;
        bool is_bt2020 = false;
        int bpc = 8;
        CFDataRef mdcv_data = nullptr;
        CFDataRef clli_data = nullptr;
        CFPropertyListRef ext_primaries = nullptr;
        CFPropertyListRef ext_transfer = nullptr;
        std::vector<CFTypeRef> owned_cf_refs;
        auto release_cf_refs = [&]() {
            for (CFTypeRef r : owned_cf_refs) {
                if (r) CFRelease(r);
            }
            owned_cf_refs.clear();
        };
        auto inspect_fmt = [&]() {
            is_pq = false;
            is_hlg = false;
            is_bt2020 = false;
            bpc = 8;
            mdcv_data = nullptr;
            clli_data = nullptr;
            ext_primaries = nullptr;
            ext_transfer = nullptr;
            if (fmtDesc) {
                ext_primaries = CMFormatDescriptionGetExtension(fmtDesc, kCMFormatDescriptionExtension_ColorPrimaries);
                ext_transfer = CMFormatDescriptionGetExtension(fmtDesc, kCMFormatDescriptionExtension_TransferFunction);
                mdcv_data = (CFDataRef)CMFormatDescriptionGetExtension(fmtDesc, kCMFormatDescriptionExtension_MasteringDisplayColorVolume);
                clli_data = (CFDataRef)CMFormatDescriptionGetExtension(fmtDesc, kCMFormatDescriptionExtension_ContentLightLevelInfo);
                CFNumberRef bpcRef = (CFNumberRef)CMFormatDescriptionGetExtension(fmtDesc, kCMFormatDescriptionExtension_BitsPerComponent);
                if (bpcRef) CFNumberGetValue(bpcRef, kCFNumberIntType, &bpc);
                if (ext_transfer && CFEqual(ext_transfer, kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ)) is_pq = true;
                if (ext_transfer && CFEqual(ext_transfer, kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG)) is_hlg = true;
                if (ext_primaries && CFEqual(ext_primaries, kCMFormatDescriptionColorPrimaries_ITU_R_2020)) is_bt2020 = true;
            }
        };
        inspect_fmt();

        auto create_video_reader = [&](AVAssetReader **outReader, AVAssetReaderTrackOutput **outOutput,
                                       CMSampleBufferRef *outFirst, NSError **outErr) -> bool {
            bool want_10bit = used_prores_fallback
                ? (is_pq || is_hlg || is_bt2020 || opt.codec == "prores" || (!src_is_8bit_sdr && opt.codec != "h264"))
                : (is_pq || is_hlg || is_bt2020 || bpc >= 10);
            OSType decode_pixfmt = want_10bit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                                              : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
            AVAssetReader *r = [[AVAssetReader alloc] initWithAsset:asset error:outErr];
            if (!r) return false;
            NSDictionary *videoOutSettings = @{
                (id)kCVPixelBufferPixelFormatTypeKey : @(decode_pixfmt),
                (id)kCVPixelBufferMetalCompatibilityKey : @YES,
                (id)kCVPixelBufferIOSurfacePropertiesKey : @{}
            };
            AVAssetReaderTrackOutput *vo =
                [[AVAssetReaderTrackOutput alloc] initWithTrack:videoTrack outputSettings:videoOutSettings];
            vo.alwaysCopiesSampleData = NO;
            if (![r canAddOutput:vo]) return false;
            [r addOutput:vo];
            if (![r startReading]) {
                if (outErr) *outErr = r.error;
                return false;
            }
            CMSampleBufferRef fs = [vo copyNextSampleBuffer];
            if (!fs) {
                if (outErr) *outErr = r.error;
                [r cancelReading];
                return false;
            }
            *outReader = r;
            *outOutput = vo;
            *outFirst = fs;
            return true;
        };

        NSError *readerErr = nil;
        AVAssetReader *reader = nil;
        AVAssetReaderTrackOutput *videoOut = nil;
        CMSampleBufferRef firstSample = nullptr;
        if (!create_video_reader(&reader, &videoOut, &firstSample, &readerErr) && in_needs_remux && !used_prores_fallback) {
            if (fmtDesc && !is_pq && !is_hlg && !is_bt2020 && bpc <= 8) {
                src_is_8bit_sdr = true;
                probed_src_pixfmt = true;
            }
            // Fallback for MKV/WebM/TS/AVI codecs AVAssetReader cannot natively decode (e.g. VP9/AV1/MPEG-2).
            std::string ffErr;
            if (transcode_to_prores_tmp(ffErr)) {
                asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:tmpInMov] options:nil];
                AVAssetTrack *reloadedTrack = sync_first_track(asset, AVMediaTypeVideo);
                if (reloadedTrack) {
                    videoTrack = reloadedTrack;
                    fmtDesc = (__bridge CMFormatDescriptionRef)videoTrack.formatDescriptions.firstObject;
                    inspect_fmt();
                    readerErr = nil;
                    create_video_reader(&reader, &videoOut, &firstSample, &readerErr);
                }
            }
        }
        if (!reader || !videoOut || !firstSample) {
            release_cf_refs();
            cleanup_temps();
            emit_error(opt.progress_json,
                       std::string("AVAssetReader failed to decode video: ") +
                           (readerErr ? readerErr.localizedDescription.UTF8String : "unsupported stream"));
            return 1;
        }

        // Separate reader for multi-audio passthrough so AVAssetWriter interleaving stays deadlock-free.
        AVAssetReader *audioReader = nil;
        NSMutableArray<AVAssetReaderTrackOutput *> *audioOuts = [NSMutableArray array];
        NSMutableArray<AVAssetTrack *> *selectedAudioTracks = [NSMutableArray array];
        if (audioTracks.count > 0) {
            NSError *arErr = nil;
            audioReader = [[AVAssetReader alloc] initWithAsset:asset error:&arErr];
            if (audioReader) {
                for (AVAssetTrack *at in audioTracks) {
                    AVAssetReaderTrackOutput *ao = [[AVAssetReaderTrackOutput alloc] initWithTrack:at outputSettings:nil];
                    ao.alwaysCopiesSampleData = NO;
                    if ([audioReader canAddOutput:ao]) {
                        [audioReader addOutput:ao];
                        [audioOuts addObject:ao];
                        [selectedAudioTracks addObject:at];
                    }
                }
                if (audioOuts.count == 0) {
                    audioReader = nil;
                }
            }
        }
        CVImageBufferRef firstImg = CMSampleBufferGetImageBuffer(firstSample);
        if (!firstImg) {
            CFRelease(firstSample);
            [reader cancelReading];
            release_cf_refs();
            cleanup_temps();
            emit_error(opt.progress_json, "First sample buffer contains no pixel buffer");
            return 1;
        }

        CVPixelBufferRef firstPB = (CVPixelBufferRef)firstImg;
        int width = (int)CVPixelBufferGetWidth(firstPB);
        int height = (int)CVPixelBufferGetHeight(firstPB);
        OSType actual_pixfmt = CVPixelBufferGetPixelFormatType(firstPB);
        bool is_10bit = (actual_pixfmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);

        // Fallback color inspection from decoded CVPixelBuffer attachments if format description omitted them.
        if (!ext_transfer) {
            ext_transfer = CVBufferCopyAttachment(firstPB, kCVImageBufferTransferFunctionKey, nullptr);
            if (ext_transfer) owned_cf_refs.push_back(ext_transfer);
            if (ext_transfer && CFEqual(ext_transfer, kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ)) is_pq = true;
            if (ext_transfer && CFEqual(ext_transfer, kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG)) is_hlg = true;
        }
        if (!ext_primaries) {
            ext_primaries = CVBufferCopyAttachment(firstPB, kCVImageBufferColorPrimariesKey, nullptr);
            if (ext_primaries) owned_cf_refs.push_back(ext_primaries);
            if (ext_primaries && CFEqual(ext_primaries, kCMFormatDescriptionColorPrimaries_ITU_R_2020)) is_bt2020 = true;
        }
        if (!mdcv_data) {
            mdcv_data = (CFDataRef)CVBufferCopyAttachment(firstPB, kCVImageBufferMasteringDisplayColorVolumeKey, nullptr);
            if (mdcv_data) owned_cf_refs.push_back(mdcv_data);
        }
        if (!clli_data) {
            clli_data = (CFDataRef)CVBufferCopyAttachment(firstPB, kCVImageBufferContentLightLevelInfoKey, nullptr);
            if (clli_data) owned_cf_refs.push_back(clli_data);
        }

        if (opt.codec == "h264" && (is_10bit || is_pq || is_hlg)) {
            CFRelease(firstSample);
            [reader cancelReading];
            release_cf_refs();
            cleanup_temps();
            emit_error(opt.progress_json, "H.264 encoder is 8-bit only; select HEVC or ProRes for 10-bit/HDR sources");
            return 1;
        }

        [fm removeItemAtPath:writePath error:nil];
        NSError *writerErr = nil;
        AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:[NSURL fileURLWithPath:writePath]
                                                          fileType:writeFileType
                                                             error:&writerErr];
        if (!writer) {
            CFRelease(firstSample);
            [reader cancelReading];
            release_cf_refs();
            cleanup_temps();
            emit_error(opt.progress_json,
                       std::string("Failed to initialize AVAssetWriter: ") +
                           (writerErr ? writerErr.localizedDescription.UTF8String : "unknown"));
            return 1;
        }

        AVVideoCodecType avCodec = AVVideoCodecTypeHEVC;
        if (opt.codec == "h264") avCodec = AVVideoCodecTypeH264;
        else if (opt.codec == "prores") avCodec = is_10bit ? AVVideoCodecTypeAppleProRes422HQ : AVVideoCodecTypeAppleProRes422;

        NSMutableDictionary *videoSettings = [@{
            AVVideoCodecKey : avCodec,
            AVVideoWidthKey : @(width),
            AVVideoHeightKey : @(height)
        } mutableCopy];

        if (opt.codec != "prores") {
            long long bitrate_bps = 0;
            if (opt.bitrate_mbps > 0.1) {
                bitrate_bps = llround(opt.bitrate_mbps * 1000000.0);
            } else {
                double bits_per_pixel_factor = (opt.codec == "hevc") ? (is_10bit ? 0.13 : 0.10) : 0.16;
                bitrate_bps = llround((double)width * (double)height * target_fps * bits_per_pixel_factor);
                bitrate_bps = std::clamp(bitrate_bps, 6000000LL, 120000000LL);
            }
            NSMutableDictionary *compProps = [@{
                AVVideoAverageBitRateKey : @(bitrate_bps),
                AVVideoExpectedSourceFrameRateKey : @(target_fps)
            } mutableCopy];
            if (opt.codec == "hevc" && (is_10bit || is_pq || is_hlg)) {
                compProps[(id)kVTCompressionPropertyKey_ProfileLevel] =
                    (__bridge id)kVTProfileLevel_HEVC_Main10_AutoLevel;
            }
            if (opt.codec == "hevc" && mdcv_data) {
                compProps[(id)kVTCompressionPropertyKey_MasteringDisplayColorVolume] = (__bridge NSData *)mdcv_data;
            }
            if (opt.codec == "hevc" && clli_data) {
                compProps[(id)kVTCompressionPropertyKey_ContentLightLevelInfo] = (__bridge NSData *)clli_data;
            }
            videoSettings[AVVideoCompressionPropertiesKey] = compProps;
        }

        NSMutableDictionary *colorProps = [NSMutableDictionary dictionary];
        if (is_pq || is_hlg || is_bt2020) {
            colorProps[AVVideoColorPrimariesKey] = AVVideoColorPrimaries_ITU_R_2020;
            colorProps[AVVideoYCbCrMatrixKey] = AVVideoYCbCrMatrix_ITU_R_2020;
            if (is_pq) colorProps[AVVideoTransferFunctionKey] = AVVideoTransferFunction_SMPTE_ST_2084_PQ;
            else if (is_hlg) colorProps[AVVideoTransferFunctionKey] = AVVideoTransferFunction_ITU_R_2100_HLG;
            else colorProps[AVVideoTransferFunctionKey] = AVVideoTransferFunction_ITU_R_709_2;
        } else {
            colorProps[AVVideoColorPrimariesKey] = AVVideoColorPrimaries_ITU_R_709_2;
            colorProps[AVVideoYCbCrMatrixKey] = AVVideoYCbCrMatrix_ITU_R_709_2;
            colorProps[AVVideoTransferFunctionKey] = AVVideoTransferFunction_ITU_R_709_2;
        }
        videoSettings[AVVideoColorPropertiesKey] = colorProps;

        AVAssetWriterInput *videoIn =
            [[AVAssetWriterInput alloc] initWithMediaType:AVMediaTypeVideo outputSettings:videoSettings];
        videoIn.expectsMediaDataInRealTime = NO;
        videoIn.transform = videoTrack.preferredTransform;

        NSDictionary *adaptorAttrs = @{
            (id)kCVPixelBufferPixelFormatTypeKey : @(actual_pixfmt),
            (id)kCVPixelBufferWidthKey : @(width),
            (id)kCVPixelBufferHeightKey : @(height)
        };
        AVAssetWriterInputPixelBufferAdaptor *adaptor =
            [[AVAssetWriterInputPixelBufferAdaptor alloc] initWithAssetWriterInput:videoIn
                                                       sourcePixelBufferAttributes:adaptorAttrs];

        if (![writer canAddInput:videoIn]) {
            CFRelease(firstSample);
            [reader cancelReading];
            release_cf_refs();
            cleanup_temps();
            emit_error(opt.progress_json, "AVAssetWriter rejected output video settings");
            return 1;
        }
        [writer addInput:videoIn];

        NSMutableArray<AVAssetWriterInput *> *audioIns = [NSMutableArray array];
        NSMutableArray<AVAssetReaderTrackOutput *> *activeAudioOuts = [NSMutableArray array];
        if (audioReader && audioOuts.count > 0) {
            for (NSUInteger idx = 0; idx < audioOuts.count; ++idx) {
                AVAssetTrack *at = selectedAudioTracks[idx];
                AVAssetReaderTrackOutput *ao = audioOuts[idx];
                CMFormatDescriptionRef afmt =
                    (__bridge CMFormatDescriptionRef)at.formatDescriptions.firstObject;
                AVAssetWriterInput *cand =
                    [[AVAssetWriterInput alloc] initWithMediaType:AVMediaTypeAudio
                                                   outputSettings:nil
                                                 sourceFormatHint:afmt];
                cand.expectsMediaDataInRealTime = NO;
                if (at.languageCode) cand.languageCode = at.languageCode;
                if ([writer canAddInput:cand]) {
                    [writer addInput:cand];
                    [audioIns addObject:cand];
                    [activeAudioOuts addObject:ao];
                }
            }
            if (audioIns.count == 0 || ![audioReader startReading]) {
                [audioReader cancelReading];
                [audioIns removeAllObjects];
                [activeAudioOuts removeAllObjects];
                audioReader = nil;
            }
        }

        if (![writer startWriting]) {
            CFRelease(firstSample);
            [reader cancelReading];
            if (audioReader) [audioReader cancelReading];
            release_cf_refs();
            cleanup_temps();
            emit_error(opt.progress_json,
                       std::string("AVAssetWriter failed to start: ") +
                           (writer.error ? writer.error.localizedDescription.UTF8String : "unknown"));
            return 1;
        }

        CMTime firstPTS = CMSampleBufferGetPresentationTimeStamp(firstSample);
        double first_pts_s = CMTimeGetSeconds(firstPTS);
        if (!std::isfinite(first_pts_s)) first_pts_s = 0.0;
        [writer startSessionAtSourceTime:CMTimeMakeWithSeconds(first_pts_s, 600000)];

        mf_config cfg;
        mf_config_init_default(&cfg, parse_preset(opt.preset));
        cfg.width = width;
        cfg.height = height;
        cfg.cv_pixel_format = actual_pixfmt;
        cfg.in_fps = src_fps;
        cfg.out_fps = target_fps;
        cfg.backend = parse_backend(opt.backend);
        cfg.quality = std::clamp(opt.quality, 0.0f, 1.0f);
        if (opt.has_guard) cfg.artifact_guard = std::clamp(opt.guard, 0.0f, 1.0f);
        if (opt.has_smoothness) cfg.smoothness = std::clamp(opt.smoothness, 0.0f, 1.0f);
        if (opt.has_scene) cfg.scene_detect = opt.scene_detect ? 1 : 0;
        if (opt.has_dedup) cfg.dedup = opt.dedup ? 1 : 0;
        if (opt.has_static_lock) cfg.static_lock = opt.static_lock ? 1 : 0;
        if (opt.has_letterbox) cfg.letterbox_guard = opt.letterbox ? 1 : 0;
        cfg.governor = 0; // Export mode always locks Q4 maximum quality (offline, never degrades).
        cfg.debug_osd = 0;
        cfg.ab_mode = MF_AB_OFF;

        char errbuf[256] = {0};
        mf_engine *eng = mf_engine_create(&cfg, errbuf, sizeof(errbuf));
        if (!eng) {
            CFRelease(firstSample);
            [reader cancelReading];
            if (audioReader) [audioReader cancelReading];
            [writer cancelWriting];
            release_cf_refs();
            cleanup_temps();
            emit_error(opt.progress_json, std::string("mf_engine_create failed: ") + errbuf);
            return 1;
        }
        mf_engine_enable_ipc(eng, 0);

        if (opt.progress_json) {
            printf("{\"event\":\"start\",\"width\":%d,\"height\":%d,\"src_fps\":%.3f,\"target_fps\":%.3f,"
                   "\"duration_s\":%.3f,\"hdr\":%d,\"codec\":\"%s\"}\n",
                   width, height, src_fps, target_fps, duration_s, (is_pq || is_hlg) ? 1 : 0, opt.codec.c_str());
            fflush(stdout);
        } else {
            printf("MacFrame Export: %s -> %s (%dx%d, %.2f -> %.2f fps, %s, %s, Q4 locked)\n",
                   opt.input_path.c_str(), opt.output_path.c_str(), width, height, src_fps, target_fps,
                   opt.codec.c_str(), is_pq ? "HDR10/PQ" : (is_hlg ? "HLG" : (is_10bit ? "10-bit" : "8-bit SDR")));
        }

        auto t_start = std::chrono::steady_clock::now();
        auto t_last_report = t_start;
        uint64_t frames_in = 0;
        uint64_t frames_out = 0;
        CMTime last_written_pts = kCMTimeInvalid;
        auto write_failed = std::make_shared<std::atomic<bool>>(false);
        std::string write_err_msg;

        dispatch_group_t audioGroup = dispatch_group_create();
        for (NSUInteger idx = 0; idx < audioIns.count; ++idx) {
            AVAssetWriterInput *aIn = audioIns[idx];
            AVAssetReaderTrackOutput *aOut = activeAudioOuts[idx];
            dispatch_group_enter(audioGroup);
            std::string qname = "macframe.export.audio." + std::to_string((unsigned long)idx);
            dispatch_queue_t audioQueue = dispatch_queue_create(qname.c_str(), DISPATCH_QUEUE_SERIAL);
            __block bool trackFinished = false;
            [aIn requestMediaDataWhenReadyOnQueue:audioQueue
                                       usingBlock:^{
                if (trackFinished) return;
                while (aIn.readyForMoreMediaData) {
                    if (write_failed->load() || writer.status == AVAssetWriterStatusFailed ||
                        writer.status == AVAssetWriterStatusCancelled) {
                        [aIn markAsFinished];
                        trackFinished = true;
                        dispatch_group_leave(audioGroup);
                        return;
                    }
                    CMSampleBufferRef abuf = [aOut copyNextSampleBuffer];
                    if (abuf) {
                        BOOL ok = [aIn appendSampleBuffer:abuf];
                        CFRelease(abuf);
                        if (!ok) {
                            write_failed->store(true);
                            [aIn markAsFinished];
                            trackFinished = true;
                            dispatch_group_leave(audioGroup);
                            return;
                        }
                    } else {
                        [aIn markAsFinished];
                        trackFinished = true;
                        dispatch_group_leave(audioGroup);
                        return;
                    }
                }
            }];
        }

        auto drain_pulled_frames = [&]() {
            CVPixelBufferRef outPB = nullptr;
            double out_pts_s = 0.0;
            while (!write_failed->load() && mf_engine_pull(eng, &outPB, &out_pts_s) == MF_OK) {
                if (mdcv_data && !CVBufferHasAttachment(outPB, kCVImageBufferMasteringDisplayColorVolumeKey)) {
                    CVBufferSetAttachment(outPB, kCVImageBufferMasteringDisplayColorVolumeKey, mdcv_data,
                                          kCVAttachmentMode_ShouldPropagate);
                }
                if (clli_data && !CVBufferHasAttachment(outPB, kCVImageBufferContentLightLevelInfoKey)) {
                    CVBufferSetAttachment(outPB, kCVImageBufferContentLightLevelInfoKey, clli_data,
                                          kCVAttachmentMode_ShouldPropagate);
                }

                CMTime pts = CMTimeMakeWithSeconds(out_pts_s, 600000);
                if (CMTIME_IS_VALID(last_written_pts) && CMTimeCompare(pts, last_written_pts) <= 0) {
                    pts = CMTimeAdd(last_written_pts, CMTimeMake(1, 600000));
                }

                while (!videoIn.readyForMoreMediaData) {
                    if (write_failed->load() || writer.status == AVAssetWriterStatusFailed ||
                        writer.status == AVAssetWriterStatusCancelled) {
                        write_failed->store(true);
                        if (write_err_msg.empty()) {
                            write_err_msg = writer.error ? writer.error.localizedDescription.UTF8String : "writer failed";
                        }
                        break;
                    }
                    [NSThread sleepForTimeInterval:0.002];
                }
                if (!write_failed->load()) {
                    if (![adaptor appendPixelBuffer:outPB withPresentationTime:pts]) {
                        write_failed->store(true);
                        write_err_msg = writer.error ? writer.error.localizedDescription.UTF8String : "appendPixelBuffer failed";
                    } else {
                        last_written_pts = pts;
                        frames_out++;
                    }
                }
                CVPixelBufferRelease(outPB);
                outPB = nullptr;
            }
        };

        // Process first frame + remaining frames.
        CMSampleBufferRef sb = firstSample;
        double last_in_pts_s = first_pts_s - (1.0 / src_fps);
        while (sb && !write_failed->load()) {
            CVImageBufferRef img = CMSampleBufferGetImageBuffer(sb);
            if (img) {
                CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
                double pts_s = CMTimeGetSeconds(pts);
                if (!std::isfinite(pts_s) || pts_s <= last_in_pts_s) {
                    pts_s = last_in_pts_s + (1.0 / src_fps);
                }
                last_in_pts_s = pts_s;
                mf_engine_push(eng, (CVPixelBufferRef)img, pts_s);
                frames_in++;
                drain_pulled_frames();

                auto now = std::chrono::steady_clock::now();
                double since_report = std::chrono::duration<double>(now - t_last_report).count();
                if (since_report >= 0.25) {
                    t_last_report = now;
                    double elapsed = std::max(0.001, std::chrono::duration<double>(now - t_start).count());
                    double prog = std::clamp((pts_s - first_pts_s) / std::max(duration_s, 0.001), 0.0, 0.99);
                    double fps_speed = (double)frames_out / elapsed;
                    double eta_s = (prog > 0.01) ? (elapsed * (1.0 - prog) / prog) : 0.0;
                    if (opt.progress_json) {
                        printf("{\"event\":\"progress\",\"progress\":%.4f,\"frames_in\":%llu,\"frames_out\":%llu,"
                               "\"fps\":%.2f,\"eta_s\":%.1f}\n",
                               prog, frames_in, frames_out, fps_speed, eta_s);
                        fflush(stdout);
                    }
                }
            }
            CFRelease(sb);
            sb = [videoOut copyNextSampleBuffer];
        }
        if (sb) CFRelease(sb);

        if (!write_failed->load()) {
            mf_engine_flush(eng);
            drain_pulled_frames();
        }

        mf_stats st{};
        mf_engine_get_stats(eng, &st);
        mf_engine_destroy(eng);

        if (write_failed->load()) {
            [reader cancelReading];
            if (audioReader) [audioReader cancelReading];
            [writer cancelWriting];
            dispatch_group_wait(audioGroup, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
            release_cf_refs();
            cleanup_temps();
            if (write_err_msg.empty()) {
                write_err_msg = writer.error ? writer.error.localizedDescription.UTF8String : "audio/video append failed";
            }
            emit_error(opt.progress_json, "Export failed during encoding: " + write_err_msg);
            return 1;
        }

        [videoIn markAsFinished];
        dispatch_group_wait(audioGroup, DISPATCH_TIME_FOREVER);
        dispatch_semaphore_t finSem = dispatch_semaphore_create(0);
        [writer finishWritingWithCompletionHandler:^{
            dispatch_semaphore_signal(finSem);
        }];
        dispatch_semaphore_wait(finSem, DISPATCH_TIME_FOREVER);

        if (writer.status != AVAssetWriterStatusCompleted) {
            release_cf_refs();
            cleanup_temps();
            emit_error(opt.progress_json,
                       std::string("AVAssetWriter finish failed: ") +
                           (writer.error ? writer.error.localizedDescription.UTF8String : "unknown"));
            return 1;
        }

        if (use_ffmpeg_mux) {
            std::string ffErr;
            [fm removeItemAtPath:outPath error:nil];
            int rc = -1;
            if (out_is_mkv) {
                // 1. Try lossless stream copy first (MKV -> MKV, etc.)
                rc = run_tool(ffmpeg_bin, @[
                    @"-nostdin", @"-y", @"-v", @"error",
                    @"-i", tmpOutMov, @"-i", inPath,
                    @"-map", @"0:v:0", @"-map", @"1:a?", @"-map", @"1:s?", @"-map", @"1:t?",
                    @"-c", @"copy", outPath
                ], ffErr);
                if (rc != 0) {
                    // 2. Retry converting incompatible subtitle codecs (e.g. MP4 mov_text -> Matroska srt)
                    ffErr.clear();
                    rc = run_tool(ffmpeg_bin, @[
                        @"-nostdin", @"-y", @"-v", @"error",
                        @"-i", tmpOutMov, @"-i", inPath,
                        @"-map", @"0:v:0", @"-map", @"1:a?", @"-map", @"1:s?", @"-map", @"1:t?",
                        @"-c:v", @"copy", @"-c:a", @"copy", @"-c:s", @"srt", outPath
                    ], ffErr);
                }
                if (rc != 0) {
                    // 3. Retry without unconvertible subtitles while preserving video & audio
                    ffErr.clear();
                    rc = run_tool(ffmpeg_bin, @[
                        @"-nostdin", @"-y", @"-v", @"error",
                        @"-i", tmpOutMov, @"-i", inPath,
                        @"-map", @"0:v:0", @"-map", @"1:a?", @"-map", @"1:t?",
                        @"-c", @"copy", outPath
                    ], ffErr);
                }
            } else {
                // 1. Try lossless audio + compatible text subtitle remux (mov_text)
                rc = run_tool(ffmpeg_bin, @[
                    @"-nostdin", @"-y", @"-v", @"error",
                    @"-i", tmpOutMov, @"-i", inPath,
                    @"-map", @"0:v:0", @"-map", @"1:a?", @"-map", @"1:s?",
                    @"-c:v", @"copy", @"-c:a", @"copy", @"-c:s", @"mov_text", outPath
                ], ffErr);
                if (rc != 0) {
                    // 2. Retry re-encoding incompatible audio (e.g. Opus/FLAC -> AAC) while preserving text subtitles
                    ffErr.clear();
                    rc = run_tool(ffmpeg_bin, @[
                        @"-nostdin", @"-y", @"-v", @"error",
                        @"-i", tmpOutMov, @"-i", inPath,
                        @"-map", @"0:v:0", @"-map", @"1:a?", @"-map", @"1:s?",
                        @"-c:v", @"copy", @"-c:a", @"aac", @"-b:a", @"256k", @"-c:s", @"mov_text", outPath
                    ], ffErr);
                }
                if (rc != 0) {
                    // 3. Retry skipping non-text subtitles (e.g. PGS bitmap) with lossless audio copy, then AAC
                    ffErr.clear();
                    rc = run_tool(ffmpeg_bin, @[
                        @"-nostdin", @"-y", @"-v", @"error",
                        @"-i", tmpOutMov, @"-i", inPath,
                        @"-map", @"0:v:0", @"-map", @"1:a?",
                        @"-c", @"copy", outPath
                    ], ffErr);
                    if (rc != 0) {
                        ffErr.clear();
                        rc = run_tool(ffmpeg_bin, @[
                            @"-nostdin", @"-y", @"-v", @"error",
                            @"-i", tmpOutMov, @"-i", inPath,
                            @"-map", @"0:v:0", @"-map", @"1:a?",
                            @"-c:v", @"copy", @"-c:a", @"aac", @"-b:a", @"256k", outPath
                        ], ffErr);
                    }
                }
            }
            if (rc != 0 || ![fm fileExistsAtPath:outPath]) {
                release_cf_refs();
                cleanup_temps();
                emit_error(opt.progress_json, "ffmpeg mux failed: " + ffErr);
                return 1;
            }
        }

        release_cf_refs();
        cleanup_temps();
        double wall_s = std::max(0.001, std::chrono::duration<double>(std::chrono::steady_clock::now() - t_start).count());
        if (opt.progress_json) {
            printf("{\"event\":\"done\",\"progress\":1.0,\"frames_in\":%llu,\"frames_out\":%llu,"
                   "\"wall_s\":%.2f,\"fps\":%.2f,\"hdr\":%d,\"output\":\"%s\"}\n",
                   frames_in, frames_out, wall_s, (double)frames_out / wall_s, st.is_hdr,
                   json_escape(opt.output_path).c_str());
            fflush(stdout);
        } else {
            printf("  Done: %llu -> %llu frames in %.2fs (%.1f fps) | HDR=%d | Output: %s\n",
                   frames_in, frames_out, wall_s, (double)frames_out / wall_s, st.is_hdr,
                   opt.output_path.c_str());
        }
        return 0;
    }
}

} // namespace

int main(int argc, char **argv) {
    if (argc < 2) {
        printf("Usage:\n"
               "  mfbench synth\n"
               "  mfbench eval <video.mp4> [--backend mflow|vtfrc|blend] [--preset film|anime|sports] [--pairs N]\n"
               "  mfbench perf <video.mp4> [--fps 120] [--backend mflow|vtfrc] [--preset film|anime|sports] [--frames N]\n"
               "  mfbench export <input> --output <out> [--fps 2x|60|120] [--backend mflow|vtfrc|blend]\n"
               "                 [--preset film|anime|sports] [--codec hevc|h264|prores] [--bitrate Mbps]\n"
               "                 [--quality 0..1] [--guard 0..1] [--smoothness 0..1] [--scene 0|1]\n"
               "                 [--dedup 0|1] [--static-lock 0|1] [--letterbox 0|1] [--progress-json]\n");
        return 1;
    }

    std::string sub = argv[1];
    if (sub == "synth") {
        return cmd_synth();
    }

    if (argc < 3) {
        fprintf(stderr, "Missing input video file path\n");
        return 1;
    }
    const char *path = argv[2];

    if (sub == "export") {
        ExportOptions opt;
        opt.input_path = path;
        for (int i = 3; i < argc; ++i) {
            std::string arg = argv[i];
            if ((arg == "--output" || arg == "-o") && i + 1 < argc) opt.output_path = argv[++i];
            else if (arg == "--fps" && i + 1 < argc) opt.fps_spec = argv[++i];
            else if (arg == "--backend" && i + 1 < argc) opt.backend = argv[++i];
            else if (arg == "--preset" && i + 1 < argc) opt.preset = argv[++i];
            else if (arg == "--codec" && i + 1 < argc) opt.codec = argv[++i];
            else if (arg == "--bitrate" && i + 1 < argc) opt.bitrate_mbps = std::stod(argv[++i]);
            else if (arg == "--quality" && i + 1 < argc) opt.quality = std::stof(argv[++i]);
            else if (arg == "--guard" && i + 1 < argc) { opt.has_guard = 1; opt.guard = std::stof(argv[++i]); }
            else if (arg == "--smoothness" && i + 1 < argc) { opt.has_smoothness = 1; opt.smoothness = std::stof(argv[++i]); }
            else if (arg == "--scene" && i + 1 < argc) { opt.has_scene = 1; opt.scene_detect = std::stoi(argv[++i]); }
            else if (arg == "--dedup" && i + 1 < argc) { opt.has_dedup = 1; opt.dedup = std::stoi(argv[++i]); }
            else if (arg == "--static-lock" && i + 1 < argc) { opt.has_static_lock = 1; opt.static_lock = std::stoi(argv[++i]); }
            else if (arg == "--letterbox" && i + 1 < argc) { opt.has_letterbox = 1; opt.letterbox = std::stoi(argv[++i]); }
            else if (arg == "--progress-json") opt.progress_json = true;
        }
        return cmd_export(opt);
    }

    std::string backend = "mflow";
    std::string preset = "film";
    double fps = 120.0;
    int count = 40;

    for (int i = 3; i < argc; ++i) {
        std::string arg = argv[i];
        if (arg == "--backend" && i + 1 < argc) backend = argv[++i];
        else if (arg == "--preset" && i + 1 < argc) preset = argv[++i];
        else if (arg == "--fps" && i + 1 < argc) fps = std::stod(argv[++i]);
        else if ((arg == "--pairs" || arg == "--frames") && i + 1 < argc) count = std::stoi(argv[++i]);
    }

    if (sub == "eval") {
        return cmd_eval(path, backend, preset, count);
    } else if (sub == "perf") {
        return cmd_perf(path, fps, backend, preset, count);
    }

    fprintf(stderr, "Unknown command: %s\n", sub.c_str());
    return 1;
}
