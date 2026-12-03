# Frequently Asked Questions (FAQ)

### Q: Which media players are supported for real-time interpolation?
MacFrame supports five players on Apple Silicon (macOS 26.0+):
- **IINA** (via patched `libavfilter.12.dylib` + `mf_autohook`)
- **mpv** CLI & `mpv.app` (via `macframe.lua` + `libavfilter.12.mpv.dylib`)
- **VLC 3.0.x** (via native `libmacframe_plugin.dylib` video filter module)
- **Jellyfin Media Player** (via `libavfilter.10.jellyfin.dylib` + `mf_autohook`)
- **Plex Desktop** (via `libavfilter.8.plex.dylib` + `mf_autohook`, keeping Plex Transcoder untouched)

### Q: Do I need `hwdec=auto-copy` or VapourSynth/Python?
**No.** Keep default VideoToolbox hardware decoding (`hwdec=videotoolbox` / `auto`). MacFrame binds `CVPixelBufferRef` (`NV12` and `P010` 10-bit HDR) directly to Metal textures on the GPU with zero CPU copy-back.

### Q: Does MacFrame preserve 10-bit HDR10 / HLG colors and metadata?
**Yes.** Both live playback and offline `Video Export` preserve 10-bit `P010` (`yuv420p10le`), `BT.2020` primaries/matrix, `SMPTE ST 2084 PQ` or `HLG` transfer functions, plus `ST 2086` Mastering Display Color Volume and `MaxCLL / MaxFALL` metadata.

### Q: Why does Batch Video Export say "MP4/MOV Only" unless `ffmpeg` is installed?
Native `.mp4`, `.mov`, and `.m4v` interpolation + lossless audio passthrough run 100% natively on macOS `AVAssetReader` and `AVAssetWriter` with zero external tools. When `ffmpeg` is present on your system (e.g. `brew install ffmpeg`), MacFrame automatically unlocks `.mkv` demuxing and lossless multi-audio / soft-subtitle (`.srt`, `.ass`, `.pgs`) stream remuxing.

### Q: What do the menu bar icons and numbers indicate?
- **Solid `sparkles.tv.fill` icon**: Real-time interpolation is enabled. During active playback, the current interpolated frame rate is shown beside the icon and refreshed once per second at minimal CPU/GPU overhead.
- **Dimmed `tv.slash` icon**: Real-time interpolation is disabled and all players run in native passthrough mode.

### Q: How do I exit MacFrame completely when closing the main window hides the Dock icon?
Closing the main window transitions `MacFrame.app` into silent menu bar mode so your Dock stays clean while global hotkey (`⌥⇧F`) and player IPC stay active. **Right-click** the MacFrame icon in the macOS menu bar and choose **Quit MacFrame**.

### Q: What happens when a player updates?
With **Auto-Reinject on Update** enabled in Settings, MacFrame's background `LaunchAgent` uses the self-contained payload inside `/Applications/MacFrame.app` to selectively re-inject any previously injected client that was overwritten by an app update.
