# MacFrame Tuning, Filter Options & Export CLI

## FFmpeg / mpv Filter Syntax

Inside mpv or IINA (`Additional mpv options` or automatic via `mf_autohook` / `macframe.lua`):
```text
--vf=lavfi=[macframe=fps=120:preset=film:backend=mflow:quality=1.0:guard=0.65:smoothness=0.95:scene=1:dedup=1:static_lock=1:letterbox=1:governor=1:ab_mode=0:ab_split=0.5]
```

## Filter Parameters

| Option | Type | Default | Description |
|---|---|---|---|
| `fps` | double | `120.0` | Target output frame rate (`15.0` .. `240.0`). |
| `preset` | string | `film` | `film` (balanced cinema), `anime` (2s/3s dedup + crisp line guard), `sports` (wide search radius for fast action). |
| `backend` | string | `mflow` | `mflow` (Metal optical flow), `vtfrc` (Apple VideoToolbox ML), `auto`, or `blend`. |
| `quality` | float | `1.0` | Maximum quality ceiling (`0.0` .. `1.0`), mapped to tiers `Q0..Q4`. |
| `guard` | float | `0.65` | Artifact guard strength (`0.0` = raw optical flow, `1.0` = maximum halo/warp protection). |
| `smoothness` | float | `0.95` | Phase uniformity (`1.0` = linear phase, `<1.0` = subtle filmic cadence retention). |
| `scene` | bool | `1` | Scene-cut detection (prevents cross-cut interpolation ghosting). |
| `dedup` | bool | `1` | Collapse 2s/3s duplicate frames in animation for uniform 120Hz motion. |
| `static_lock` | bool | `1` | Lock stationary logos, HUDs, scoreboards, and subtitles to zero motion. |
| `letterbox` | bool | `1` | Detect top/bottom black bars and prevent vector bleeding across bar borders. |
| `governor` | bool | `1` | Dynamically step down quality tier (`Q4 -> Q3 -> Q2 -> Q1`) if GPU frame time approaches budget. |
| `ab_mode` | int | `0` | Split-screen A/B comparison (`0`=Off, `1`=Left Orig / Right Interp, `2`=Right Orig / Left Interp, `3`=Top Orig / Bottom Interp, `4`=Bottom Orig / Top Interp). |
| `ab_split` | float | `0.5` | Split divider position (`0.1` .. `0.9`). |
| `osd` | bool | `0` | Render a top-left confidence indicator bar directly into output frames. |

## Offline Batch Export CLI (`mfbench export`)

`mfbench` is also embedded inside `MacFrame.app/Contents/Helpers/mfbench`:
```bash
mfbench export <input> --output <out> \
  [--fps 2x|60|120|144] \
  [--codec hevc|h264|prores] \
  [--preset film|anime|sports] \
  [--backend mflow|vtfrc|blend] \
  [--bitrate <Mbps>] \
  [--guard 0..1] [--smoothness 0..1] \
  [--scene 0|1] [--dedup 0|1] [--static-lock 0|1] [--letterbox 0|1] \
  [--progress-json]
```
- Always runs with **Q4 quality locked** (`governor=0`, `quality=1.0`).
- Automatically detects 10-bit `HDR10 (PQ)` / `HLG` / `BT.2020` inputs and preserves `P010` + `ST 2086` + `MaxCLL/MaxFALL` in HEVC Main10 output.
- Native `.mp4`/`.mov`/`.m4v` exports pass audio through losslessly with zero external dependencies; `.mkv` inputs/outputs use `ffmpeg` when installed to preserve all audio streams and soft subtitles losslessly.
