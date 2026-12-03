# Installation & Uninstallation Guide

## Requirements
- **macOS 26.0+** on Apple Silicon (**M1 / M2 / M3 / M4+**)
- Supported players (any combination):
  - **IINA 1.5.x** (FFmpeg `libavfilter.12.dylib` + `mf_autohook` GOT hook)
  - **mpv** (Homebrew CLI `/opt/homebrew/bin/mpv` or `mpv.app`, via `macframe.lua` + `libavfilter.12.mpv.dylib`)
  - **VLC 3.0.x** (native `libmacframe_plugin.dylib` video filter module)
  - **Jellyfin Media Player** (`libavfilter.10.jellyfin.dylib` + `mf_autohook`)
  - **Plex Desktop** (`libavfilter.8.plex.dylib` + `mf_autohook`)
- Prebuilt releases require **no Python, no VapourSynth, and no Xcode Command Line Tools**. Optional `ffmpeg` (`brew install ffmpeg`) unlocks `.mkv` soft-subtitle & multi-audio remuxing in Batch Video Export.

## Installing via `MacFrame.app` (Recommended)

### Option A: DMG Installer
1. Download **`MacFrame-v*-macos.dmg`** from GitHub Releases and drag **`MacFrame.app`** into **`Applications`**.
2. Launch **`MacFrame.app`**. It bundles all client dylibs, Lua/VLC plugins, `mfbench` CLI helper, and installers inside `Contents/Resources/` and `Contents/Helpers/`.
   - *First-launch Gatekeeper note*: Run `xattr -dr com.apple.quarantine /Applications/MacFrame.app` once in Terminal or click **Open Anyway** in **System Settings → Privacy & Security**.
3. Open **Settings → Player Integrations** inside `MacFrame.app` to inject/restore any of the 5 supported players, set custom bundle/binary paths, or toggle automatic re-injection on player updates.

### Option B: CLI / ZIP Installer
```bash
# Legacy IINA shortcut
./installer/macframe-install.sh /Applications/IINA.app

# Unified multi-client CLI
./installer/macframe-clients.sh status
./installer/macframe-clients.sh install iina
./installer/macframe-clients.sh install mpv
./installer/macframe-clients.sh install vlc
./installer/macframe-clients.sh install jellyfin
./installer/macframe-clients.sh install plex
```
All backups (binaries, dylibs, `_CodeSignature`, entitlements, and SHA-256 manifests) are stored under `~/Library/Application Support/MacFrame/backup/` so every client can be restored byte-for-byte.

## Building from Source

```bash
./scripts/build-ffmpeg-iina.sh /Applications/IINA.app
./scripts/build-ffmpeg-clients.sh all
./scripts/build-engine.sh
./scripts/build-dmg.sh # optional: package dist/MacFrame-v*-macos.dmg
```

To regenerate the flat solid-color app icon (`app/Resources/AppIcon.icns` and `docs/images/icon-1024.png`):
```bash
swift tools/make-icon/make_icon.swift /tmp/MacFrame.iconset docs/images/icon-1024.png
iconutil -c icns /tmp/MacFrame.iconset -o app/Resources/AppIcon.icns
rm -rf /tmp/MacFrame.iconset
```

## Uninstalling
- In `MacFrame.app`, click **Restore** next to any injected client.
- Or via CLI:
  ```bash
  ./installer/macframe-clients.sh uninstall all
  # or double-click Uninstall MacFrame.command
  ```
