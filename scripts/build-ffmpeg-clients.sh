#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
DIST_DIR="${ROOT_DIR}/dist"
WORK_DIR="${MACFRAME_CLIENTS_WORK:-/tmp/macframe_ffmpeg_clients}"
mkdir -p "${DIST_DIR}" "${WORK_DIR}"

patch_ffmpeg_tree() {
    local src="$1"
    python3 - "$src" "${ROOT_DIR}/ffmpeg/vf_macframe.c" <<'PY'
import sys, shutil
src, vf = sys.argv[1], sys.argv[2]

def insert_after(path, needle, addition):
    with open(path) as f:
        s = f.read()
    if addition.strip() in s:
        return
    idx = s.find(needle)
    if idx < 0:
        raise RuntimeError(f"needle {needle!r} not found in {path}")
    pos = s.find("\n", idx) + 1
    with open(path, "w") as f:
        f.write(s[:pos] + addition + s[pos:])

insert_after(f"{src}/configure", "scale_vaapi_filter_deps=", "macframe_filter_deps=\"videotoolbox\"\n")
insert_after(f"{src}/libavfilter/Makefile", "CONFIG_SCALE_VAAPI_FILTER", "OBJS-$(CONFIG_MACFRAME_FILTER)               += vf_macframe.o\n")
has_fffilter = "FFFilter ff_vf_scale_vaapi;" in open(f"{src}/libavfilter/allfilters.c").read()
decl = "extern const FFFilter ff_vf_macframe;\n" if has_fffilter else "extern const AVFilter ff_vf_macframe;\n"
insert_after(f"{src}/libavfilter/allfilters.c", "ff_vf_scale_vaapi;", decl)
shutil.copy2(vf, f"{src}/libavfilter/vf_macframe.c")
PY
}

ensure_clone() {
    local tag="$1"
    local dst="$2"
    if [[ ! -d "${dst}/.git" ]]; then
        echo "[clients] Cloning FFmpeg ${tag}..."
        git clone --depth 1 -b "${tag}" https://git.ffmpeg.org/ffmpeg.git "${dst}"
    fi
    git -C "${dst}" checkout -- .
    patch_ffmpeg_tree "${dst}"
}

stage_libs() {
    local src_dir="$1"
    local stage_dir="$2"
    shift 2
    rm -rf "${stage_dir}"
    mkdir -p "${stage_dir}"
    for ver in "$@"; do
        local src_lib="${src_dir}/${ver}"
        local dst_lib="${stage_dir}/${ver}"
        if lipo -archs "${src_lib}" 2>/dev/null | grep -q "x86_64"; then
            lipo "${src_lib}" -thin arm64 -output "${dst_lib}"
        else
            cp -f "${src_lib}" "${dst_lib}"
        fi
        chmod u+w "${dst_lib}"
        install_name_tool -id "@rpath/${ver}" "${dst_lib}" 2>/dev/null || true
        codesign --force --sign - "${dst_lib}" >/dev/null 2>&1 || true
        local stem
        stem="$(echo "${ver}" | sed -E 's/\.[0-9]+(\.[0-9]+)*\.dylib$/.dylib/')"
        if [[ "${stem}" != "${ver}" ]]; then
            ln -sf "${ver}" "${stage_dir}/${stem}"
        fi
    done
}

prestage_build_libs() {
    local stage_dir="$1"
    local bld_dir="$2"
    shift 2
    for item in "$@"; do
        IFS=":" read -r subdir ver unv <<< "${item}"
        mkdir -p "${bld_dir}/${subdir}"
        cp -f "${stage_dir}/${ver}" "${bld_dir}/${subdir}/${ver}"
        ln -sf "${ver}" "${bld_dir}/${subdir}/${unv}"
        touch -t 203801010000 "${bld_dir}/${subdir}/${ver}" "${bld_dir}/${subdir}/${unv}"
    done
}

rewrite_deps() {
    local target="$1"
    local new_id="$2"
    local prefix="$3"
    local bld_dir="$4"
    chmod u+w "${target}"
    install_name_tool -id "${new_id}" "${target}"
    local deps
    deps="$(otool -arch arm64 -L "${target}" | tail -n +2 | awk '{print $1}')"
    for dep in ${deps}; do
        local base
        base="$(basename "${dep}")"
        if [[ "${dep}" == "${bld_dir}"* || "${dep}" == /usr/local/* || "${dep}" == /opt/homebrew/* || "${dep}" == @rpath/lib* ]]; then
            install_name_tool -change "${dep}" "${prefix}/${base}" "${target}"
        fi
    done
}

# 1. Homebrew mpv (FFmpeg 9.0.x -> libavfilter.12.mpv.dylib)
build_mpv() {
    local ff_lib=""
    for cand in /opt/homebrew/opt/ffmpeg/lib /usr/local/opt/ffmpeg/lib; do
        if [[ -f "${cand}/libavutil.61.dylib" && -f "${cand}/libavcodec.63.dylib" ]]; then
            ff_lib="${cand}"
            break
        fi
    done
    if [[ -z "${ff_lib}" ]]; then
        echo "[clients] Skipping mpv (Homebrew FFmpeg 9.0.x not found)."
        return 0
    fi

    local src="${WORK_DIR}/src-n9.0.2"
    if ! git ls-remote --tags https://git.ffmpeg.org/ffmpeg.git refs/tags/n9.0.2 | grep -q n9.0.2; then
        src="${WORK_DIR}/src-n9.0.1"
        ensure_clone "n9.0.1" "${src}"
    else
        ensure_clone "n9.0.2" "${src}"
    fi
    # Match Homebrew's installed libavfilter micro version if >= 101 so mpv runtime version check passes
    local hb_ver="${ff_lib}/../include/libavfilter/version.h"
    if [[ -f "${hb_ver}" ]]; then
        cp -f "${hb_ver}" "${src}/libavfilter/version.h"
    fi

    local bld="${WORK_DIR}/bld-mpv"
    local stg="${bld}/stage"
    rm -rf "${bld}" && mkdir -p "${bld}"
    stage_libs "${ff_lib}" "${stg}" \
        libavutil.61.dylib libavcodec.63.dylib libavformat.63.dylib libswscale.10.dylib libswresample.7.dylib

    (
        cd "${bld}"
        "${src}/configure" \
            --arch=arm64 --target-os=darwin --enable-gpl --enable-shared \
            --disable-static --disable-programs --disable-doc --disable-debug \
            --disable-lzma --disable-xlib --disable-libxcb --disable-sdl2 \
            --enable-videotoolbox --enable-audiotoolbox --enable-filter=macframe --enable-neon \
            --extra-cflags="-arch arm64 -mmacosx-version-min=26.0" \
            --extra-ldflags="-arch arm64 -L${stg} -mmacosx-version-min=26.0 -Wl,-dead_strip_dylibs -Wl,-headerpad_max_install_names -Wl,-rpath,@loader_path"
        prestage_build_libs "${stg}" "${bld}" \
            "libavutil:libavutil.61.dylib:libavutil.dylib" \
            "libswscale:libswscale.10.dylib:libswscale.dylib" \
            "libswresample:libswresample.7.dylib:libswresample.dylib" \
            "libavcodec:libavcodec.63.dylib:libavcodec.dylib" \
            "libavformat:libavformat.63.dylib:libavformat.dylib"
        make -j"$(sysctl -n hw.ncpu)" \
            -o libavutil/libavutil.61.dylib \
            -o libswscale/libswscale.10.dylib \
            -o libswresample/libswresample.7.dylib \
            -o libavcodec/libavcodec.63.dylib \
            -o libavformat/libavformat.63.dylib \
            libavfilter/libavfilter.12.dylib
    )
    cp -f "${bld}/libavfilter/libavfilter.12.dylib" "${DIST_DIR}/libavfilter.12.mpv.dylib"
    rewrite_deps "${DIST_DIR}/libavfilter.12.mpv.dylib" "@loader_path/libavfilter.12.dylib" "@loader_path" "${bld}"
    codesign --force --sign - "${DIST_DIR}/libavfilter.12.mpv.dylib"
    echo "[clients] Built ${DIST_DIR}/libavfilter.12.mpv.dylib"
}

# 2. Jellyfin Media Player (FFmpeg 7.1.1 -> libavfilter.10.jellyfin.dylib)
build_jellyfin() {
    local fw="/Applications/Jellyfin Media Player.app/Contents/Frameworks"
    if [[ ! -f "${fw}/libavutil.59.dylib" || ! -f "${fw}/libavfilter.10.dylib" ]]; then
        echo "[clients] Skipping Jellyfin Media Player (not found in /Applications)."
        return 0
    fi
    local src="${WORK_DIR}/src-n7.1.1"
    ensure_clone "n7.1.1" "${src}"

    local bld="${WORK_DIR}/bld-jellyfin"
    local stg="${bld}/stage"
    rm -rf "${bld}" && mkdir -p "${bld}"
    stage_libs "${fw}" "${stg}" \
        libavutil.59.dylib libavcodec.61.dylib libavformat.61.dylib libswscale.8.dylib libswresample.5.dylib

    (
        cd "${bld}"
        "${src}/configure" \
            --arch=arm64 --target-os=darwin --enable-gpl --disable-postproc --enable-shared \
            --disable-static --disable-programs --disable-doc --disable-debug \
            --disable-lzma --disable-xlib --disable-libxcb --disable-sdl2 \
            --enable-videotoolbox --enable-audiotoolbox --enable-filter=macframe --enable-neon \
            --extra-cflags="-arch arm64 -mmacosx-version-min=26.0" \
            --extra-ldflags="-arch arm64 -L${stg} -mmacosx-version-min=26.0 -Wl,-dead_strip_dylibs -Wl,-headerpad_max_install_names"
        prestage_build_libs "${stg}" "${bld}" \
            "libavutil:libavutil.59.dylib:libavutil.dylib" \
            "libswscale:libswscale.8.dylib:libswscale.dylib" \
            "libswresample:libswresample.5.dylib:libswresample.dylib" \
            "libavcodec:libavcodec.61.dylib:libavcodec.dylib" \
            "libavformat:libavformat.61.dylib:libavformat.dylib"
        make -j"$(sysctl -n hw.ncpu)" \
            -o libavutil/libavutil.59.dylib \
            -o libswscale/libswscale.8.dylib \
            -o libswresample/libswresample.5.dylib \
            -o libavcodec/libavcodec.61.dylib \
            -o libavformat/libavformat.61.dylib \
            libavfilter/libavfilter.10.dylib
    )
    cp -f "${bld}/libavfilter/libavfilter.10.dylib" "${DIST_DIR}/libavfilter.10.jellyfin.dylib"
    rewrite_deps "${DIST_DIR}/libavfilter.10.jellyfin.dylib" "@executable_path/../Frameworks/libavfilter.10.dylib" "@executable_path/../Frameworks" "${bld}"
    codesign --force --sign - "${DIST_DIR}/libavfilter.10.jellyfin.dylib"
    echo "[clients] Built ${DIST_DIR}/libavfilter.10.jellyfin.dylib"
}

# 3. Plex Desktop (FFmpeg 5.1.6 + compat shim -> libavfilter.8.plex.dylib)
build_plex() {
    local fw="/Applications/Plex.app/Contents/Frameworks"
    if [[ ! -f "${fw}/libavutil.57.dylib" || ! -f "${fw}/libavfilter.8.dylib" ]]; then
        echo "[clients] Skipping Plex Desktop (not found in /Applications)."
        return 0
    fi
    local src="${WORK_DIR}/src-n5.1.6"
    ensure_clone "n5.1.6" "${src}"

    local bld="${WORK_DIR}/bld-plex"
    local stg="${bld}/stage"
    rm -rf "${bld}" && mkdir -p "${bld}"
    stage_libs "${fw}" "${stg}" \
        libavutil.57.dylib libavcodec.59.dylib libavformat.59.dylib libswscale.6.dylib libswresample.4.dylib

    cat > "${bld}/plex_compat.c" <<'EOF'
#include <stdio.h>
#include "libavutil/pixfmt.h"
#include "libavutil/rational.h"
FILE *avpriv_fopen_utf8(const char *path, const char *mode) { return fopen(path, mode); }
const void *av_csp_luma_coeffs_from_avcsp(enum AVColorSpace csp) {
    static const struct { AVRational cr, cg, cb; } bt709 = {{2126,10000},{7152,10000},{722,10000}};
    (void)csp;
    return &bt709;
}
const void *av_csp_primaries_desc_from_id(enum AVColorPrimaries prm) {
    (void)prm;
    return NULL;
}
EOF

    (
        cd "${bld}"
        "${src}/configure" \
            --arch=arm64 --target-os=darwin --enable-gpl --disable-postproc --enable-shared \
            --disable-static --disable-programs --disable-doc --disable-debug \
            --disable-lzma --disable-xlib --disable-libxcb --disable-sdl2 \
            --enable-videotoolbox --enable-audiotoolbox --enable-filter=macframe --enable-neon \
            --extra-cflags="-arch arm64 -mmacosx-version-min=26.0" \
            --extra-ldflags="-arch arm64 -L${stg} -mmacosx-version-min=26.0 -Wl,-dead_strip_dylibs -Wl,-headerpad_max_install_names -Wl,-rpath,@loader_path"
        clang -arch arm64 -mmacosx-version-min=26.0 -I"${bld}" -I"${src}" -c "${bld}/plex_compat.c" -o "${bld}/plex_compat.o"
        prestage_build_libs "${stg}" "${bld}" \
            "libavutil:libavutil.57.dylib:libavutil.dylib" \
            "libswscale:libswscale.6.dylib:libswscale.dylib" \
            "libswresample:libswresample.4.dylib:libswresample.dylib" \
            "libavcodec:libavcodec.59.dylib:libavcodec.dylib" \
            "libavformat:libavformat.59.dylib:libavformat.dylib"
        make -j"$(sysctl -n hw.ncpu)" \
            EXTRALIBS="${bld}/plex_compat.o" \
            -o libavutil/libavutil.57.dylib \
            -o libswscale/libswscale.6.dylib \
            -o libswresample/libswresample.4.dylib \
            -o libavcodec/libavcodec.59.dylib \
            -o libavformat/libavformat.59.dylib \
            libavfilter/libavfilter.8.dylib
    )
    cp -f "${bld}/libavfilter/libavfilter.8.dylib" "${DIST_DIR}/libavfilter.8.plex.dylib"
    rewrite_deps "${DIST_DIR}/libavfilter.8.plex.dylib" "@rpath/libavfilter.8.macframe.dylib" "@rpath" "${bld}"
    codesign --force --sign - "${DIST_DIR}/libavfilter.8.plex.dylib"
    echo "[clients] Built ${DIST_DIR}/libavfilter.8.plex.dylib"
}

TARGET="${1:-all}"
case "${TARGET}" in
    mpv)      build_mpv ;;
    jellyfin) build_jellyfin ;;
    plex)     build_plex ;;
    all)
        build_mpv
        build_jellyfin
        build_plex
        ;;
    *)
        echo "Usage: $0 [all|mpv|jellyfin|plex]"
        exit 2
        ;;
esac
