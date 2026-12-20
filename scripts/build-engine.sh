#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="${ROOT_DIR}/build"
DIST_DIR="${ROOT_DIR}/dist"

cmake -S "${ROOT_DIR}" -B "${BUILD_DIR}" -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build "${BUILD_DIR}" -j

# Build standalone macOS control application: MacFrame.app
# Assemble and sign in /tmp first to avoid iCloud Desktop FinderInfo extended attributes during codesign
STAGE_DIR="/tmp/macframe_app_stage"
STAGE_BUNDLE="${STAGE_DIR}/MacFrame.app"
APP_BUNDLE="${BUILD_DIR}/MacFrame.app"
rm -rf "${STAGE_DIR}" "${APP_BUNDLE}"
mkdir -p "${STAGE_BUNDLE}/Contents/MacOS"
mkdir -p "${STAGE_BUNDLE}/Contents/Frameworks"
mkdir -p "${STAGE_BUNDLE}/Contents/Helpers"
mkdir -p "${STAGE_BUNDLE}/Contents/Resources"

cp "${ROOT_DIR}/app/Info.plist" "${STAGE_BUNDLE}/Contents/Info.plist"
if [[ ! -f "${ROOT_DIR}/app/Resources/AppIcon.icns" ]]; then
    ICONSET_TMP="/tmp/MacFrame_$$.iconset"
    rm -rf "${ICONSET_TMP}"
    swift "${ROOT_DIR}/tools/make-icon/make_icon.swift" "${ICONSET_TMP}" "${ROOT_DIR}/docs/images/icon-1024.png"
    iconutil -c icns "${ICONSET_TMP}" -o "${ROOT_DIR}/app/Resources/AppIcon.icns"
    rm -rf "${ICONSET_TMP}"
fi
cp "${ROOT_DIR}/app/Resources/AppIcon.icns" "${STAGE_BUNDLE}/Contents/Resources/AppIcon.icns"
cp "${BUILD_DIR}/libmacframe.1.0.0.dylib" "${STAGE_BUNDLE}/Contents/Frameworks/libmacframe.1.0.0.dylib"
ln -sf "libmacframe.1.0.0.dylib" "${STAGE_BUNDLE}/Contents/Frameworks/libmacframe.1.dylib"
ln -sf "libmacframe.1.dylib" "${STAGE_BUNDLE}/Contents/Frameworks/libmacframe.dylib"

cp -f "${BUILD_DIR}/mfbench" "${STAGE_BUNDLE}/Contents/Helpers/mfbench"
chmod +x "${STAGE_BUNDLE}/Contents/Helpers/mfbench"
install_name_tool -add_rpath "@executable_path/../Frameworks" "${STAGE_BUNDLE}/Contents/Helpers/mfbench" 2>/dev/null || true

# Prepare prebuilt portable dylibs for dist/ and self-contained app payload
mkdir -p "${DIST_DIR}"
cp -f "${BUILD_DIR}/libmacframe.1.0.0.dylib" "${DIST_DIR}/libmacframe.dylib"
chmod u+w "${DIST_DIR}/libmacframe.dylib"
install_name_tool -id "@rpath/libmacframe.dylib" "${DIST_DIR}/libmacframe.dylib"
codesign --force --sign - "${DIST_DIR}/libmacframe.dylib"
cp -f "${DIST_DIR}/libmacframe.dylib" "${DIST_DIR}/libmacframe.1.dylib"
if [[ -f "${BUILD_DIR}/libmacframe_plugin.dylib" ]]; then
    cp -f "${BUILD_DIR}/libmacframe_plugin.dylib" "${DIST_DIR}/libmacframe_plugin.dylib"
    chmod u+w "${DIST_DIR}/libmacframe_plugin.dylib"
    install_name_tool -id "@rpath/libmacframe_plugin.dylib" "${DIST_DIR}/libmacframe_plugin.dylib"
    codesign --force --sign - "${DIST_DIR}/libmacframe_plugin.dylib"
fi

# Embed installer, ABI verifier, IINA plugin, and prebuilt dylibs inside MacFrame.app
# so /Applications/MacFrame.app can inject, auto-reinject, and restore IINA completely standalone
PAYLOAD_DIR="${STAGE_BUNDLE}/Contents/Resources"
cp -f "${ROOT_DIR}/LICENSE" "${ROOT_DIR}/docs/licenses/GPL-3.0.txt" "${PAYLOAD_DIR}/"
mkdir -p "${PAYLOAD_DIR}/installer" "${PAYLOAD_DIR}/scripts" "${PAYLOAD_DIR}/iina-plugin" "${PAYLOAD_DIR}/mpv" "${PAYLOAD_DIR}/dist"
cp -f "${ROOT_DIR}/installer/macframe-install.sh" "${PAYLOAD_DIR}/installer/macframe-install.sh"
cp -f "${ROOT_DIR}/installer/macframe-uninstall.sh" "${PAYLOAD_DIR}/installer/macframe-uninstall.sh"
cp -f "${ROOT_DIR}/installer/macframe-clients.sh" "${PAYLOAD_DIR}/installer/macframe-clients.sh"
chmod +x "${PAYLOAD_DIR}/installer/macframe-install.sh" "${PAYLOAD_DIR}/installer/macframe-uninstall.sh" "${PAYLOAD_DIR}/installer/macframe-clients.sh"
cp -f "${ROOT_DIR}/scripts/verify-abi.sh" "${PAYLOAD_DIR}/scripts/verify-abi.sh"
chmod +x "${PAYLOAD_DIR}/scripts/verify-abi.sh"
rm -rf "${PAYLOAD_DIR}/iina-plugin/MacFrame.iinaplugin"
cp -R "${ROOT_DIR}/iina-plugin/MacFrame.iinaplugin" "${PAYLOAD_DIR}/iina-plugin/MacFrame.iinaplugin"
if [[ -f "${ROOT_DIR}/mpv/macframe.lua" ]]; then
    cp -f "${ROOT_DIR}/mpv/macframe.lua" "${PAYLOAD_DIR}/mpv/macframe.lua"
fi
cp -f "${DIST_DIR}/libmacframe.dylib" "${PAYLOAD_DIR}/dist/libmacframe.dylib"
for d in libmacframe_plugin.dylib libavfilter.12.dylib libavfilter.12.mpv.dylib libavfilter.10.jellyfin.dylib libavfilter.8.plex.dylib; do
    if [[ -f "${DIST_DIR}/${d}" ]]; then
        cp -f "${DIST_DIR}/${d}" "${PAYLOAD_DIR}/dist/${d}"
    fi
done

swiftc -O -parse-as-library -target arm64-apple-macosx26.0 "${ROOT_DIR}/app/MacFrameApp.swift" \
    -import-objc-header "${ROOT_DIR}/engine/include/macframe/mf_ipc.h" \
    -I "${ROOT_DIR}/engine/include" \
    -L "${BUILD_DIR}" -lmacframe \
    -framework Carbon -framework ServiceManagement \
    -Xlinker -rpath -Xlinker "@executable_path/../Frameworks" \
    -o "${STAGE_BUNDLE}/Contents/MacOS/MacFrame"

xattr -cr "${STAGE_BUNDLE}"
codesign --force --sign - "${STAGE_BUNDLE}/Contents/Frameworks/libmacframe.1.0.0.dylib"
codesign --force --sign - "${STAGE_BUNDLE}/Contents/Helpers/mfbench"
for dylib in "${STAGE_BUNDLE}/Contents/Resources/dist"/*.dylib; do
    if [[ -f "${dylib}" ]]; then
        codesign --force --sign - "${dylib}"
    fi
done
codesign --force --sign - "${STAGE_BUNDLE}"

cp -R "${STAGE_BUNDLE}" "${APP_BUNDLE}"
rm -rf "${DIST_DIR}/MacFrame.app"
cp -R "${STAGE_BUNDLE}" "${DIST_DIR}/MacFrame.app"
rm -rf "${STAGE_DIR}"
echo "[MacFrame] Built engine + standalone self-contained MacFrame.app -> ${APP_BUNDLE}"
