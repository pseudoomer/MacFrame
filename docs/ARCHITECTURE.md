# MacFrame Architecture

## Overview

MacFrame is organized into five decoupled layers linked via zero-latency `mmap` shared memory (`~/Library/Application Support/MacFrame/ipc_state.bin`, ABI v2):

1. **`MacFrame.app` (`app/MacFrameApp.swift`)**:
   - Standalone macOS 26.0+ SwiftUI + AppKit control center (`Live Interpolation`, `Video Export`, `Settings`) with silent menu bar mode (`NSStatusItem` popover + distinct `sparkles.tv.fill` / dimmed `tv.slash` status icons with 1s real-time playback FPS + right-click Quit `NSMenu` + automatic Dock icon hiding on window close), `SMAppService` Launch at Login, Carbon global hotkey (`⌥⇧F` + custom recorder), 8 languages, and adaptive Light/Dark monochrome design paired with a flat solid-color dual-frame app icon (`tools/make-icon/make_icon.swift` → `app/Resources/AppIcon.icns`).
   - Embeds all client libraries/plugins in `Contents/Resources/` and the offline `mfbench` binary in `Contents/Helpers/mfbench`, and includes a fixed `@2x` Retina UI snapshot dumper (`--dump-snapshots`) for visual QA.

2. **`libmacframe.dylib` (`engine/`)**:
   - Objective-C++20 + Metal Shading Language (MSL) interpolation engine with a versioned C ABI (`MF_ABI_VERSION == 2` in `engine/include/macframe/macframe.h`).
   - Supports `NV12` (8-bit SDR), `P010` (10-bit HDR10 PQ / HLG with `BT.2020`, `ST 2086`, and `MaxCLL/MaxFALL` attachment propagation), and `BGRA` surfaces zero-copy on Metal (`R16Float` pyramid + SIMD/FP16 optical flow + 4-way GPU A/B split renderer).
   - `mf_autohook.mm` installs Mach-O GOT hooks (`mpv_create`, `mpv_initialize`, `mpv_wait_event`, `mpv_command`, `mpv_destroy`, `mpv_terminate_destroy`, with `VM_PROT_WRITE` handling for Qt apps) to attach/detach `@macframe:lavfi=[macframe=...]` dynamically without user configuration.

3. **Client Filter Adapters (`ffmpeg/`, `vlc/`, `mpv/`)**:
   - **`vf_macframe.c`**: Hardware-aware FFmpeg `libavfilter` filter (`FF_FILTER_FLAG_HWFRAME_AWARE`) compatible across FFmpeg 5.1 (`libavfilter.8.plex.dylib`), FFmpeg 7.1 (`libavfilter.10.jellyfin.dylib`), and FFmpeg 9.0 (`libavfilter.12.dylib` for IINA & `libavfilter.12.mpv.dylib` for mpv).
   - **`macframe_vlc_plugin.c`**: Native VLC 3.0 `video filter` plugin operating directly on `CVPixelBufferRef` (`VLC_CODEC_CVPX_NV12` / `VLC_CODEC_CVPX_P010` / `VLC_CODEC_CVPX_BGRA`) with zero CPU readback.
   - **`mpv/macframe.lua`**: Lightweight Lua runtime hook for standalone `mpv`, polling `live_config.json` and hot-reloading `@macframe` filter chains.

4. **Offline Export Engine (`tools/mfbench/main.mm`)**:
   - `mfbench export` streams decoded `CVPixelBuffer` frames from `AVAssetReader` through `libmacframe` (`governor = 0`, `Q4` locked) to `AVAssetWriter` (`HEVC` Main10 AutoLevel / `H.264` / `ProRes 422`) with interleaved async `audioQueue` lossless audio passthrough for `.mp4`/`.mov`/`.m4v`, and optional `ffmpeg` remuxing for `.mkv` multi-audio & soft subtitles.

5. **`MacFrame.iinaplugin` (`iina-plugin/`)**:
   - Optional IINA companion plugin adding an in-player OSD (`Cmd+Shift+O`) and menu shortcut.
