#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
STATE_DIR="${HOME}/Library/Application Support/MacFrame"
BACKUP_ROOT="${STATE_DIR}/backup"
AUTO_CLIENTS_FILE="${STATE_DIR}/auto_clients.conf"
PLIST_PATH="${HOME}/Library/LaunchAgents/io.github.pseudoomer.macframe.autoinject.plist"
WATCHER_SH="${STATE_DIR}/auto-reinject.sh"

mkdir -p "${STATE_DIR}" "${BACKUP_ROOT}"

find_dist_file() {
    local name="$1"
    for cand in \
        "${ROOT_DIR}/dist/${name}" \
        "${ROOT_DIR}/build/${name}" \
        "${ROOT_DIR}/../Frameworks/${name}"; do
        if [[ -f "${cand}" ]]; then
            echo "${cand}"
            return 0
        fi
    done
    return 1
}

resolve_client_path() {
    local client="$1"
    local explicit="${2:-}"
    if [[ -n "${explicit}" ]]; then
        echo "${explicit}"
        return 0
    fi
    local saved_file="${STATE_DIR}/client_path_${client}"
    if [[ -f "${saved_file}" ]]; then
        local saved
        saved="$(cat "${saved_file}" 2>/dev/null || true)"
        if [[ -n "${saved}" && -e "${saved}" ]]; then
            echo "${saved}"
            return 0
        fi
    fi
    case "${client}" in
        iina)
            echo "/Applications/IINA.app"
            ;;
        mpv)
            for c in /Applications/mpv.app /opt/homebrew/bin/mpv /usr/local/bin/mpv; do
                if [[ -e "${c}" ]]; then
                    echo "${c}"
                    return 0
                fi
            done
            echo "/opt/homebrew/bin/mpv"
            ;;
        vlc)
            echo "/Applications/VLC.app"
            ;;
        jellyfin)
            echo "/Applications/Jellyfin Media Player.app"
            ;;
        plex)
            echo "/Applications/Plex.app"
            ;;
        *)
            echo ""
            return 1
            ;;
    esac
}

mpv_avfilter_info() {
    local target="$1"
    local bin="${target}"
    if [[ -d "${target}" && "${target}" == *.app ]]; then
        if [[ -x "${target}/Contents/MacOS/mpv" ]]; then
            bin="${target}/Contents/MacOS/mpv"
        elif [[ -x "${target}/Contents/MacOS/mpv-bundle" ]]; then
            bin="${target}/Contents/MacOS/mpv-bundle"
        fi
    fi
    if [[ ! -x "${bin}" ]]; then
        return 1
    fi
    python3 - "${bin}" "${target}" <<'PY'
import os, subprocess, sys
bin_path, target = sys.argv[1], sys.argv[2]
out = subprocess.check_output(["otool", "-L", bin_path], text=True)
avf = ""
for line in out.splitlines()[1:]:
    dep = line.strip().split()[0]
    if "libavfilter." in dep:
        avf = dep
        break
if not avf and target.endswith(".app"):
    fw = os.path.join(target, "Contents", "Frameworks")
    for f in os.listdir(fw) if os.path.isdir(fw) else []:
        if f.startswith("libavfilter.") and f.endswith(".dylib"):
            avf = os.path.join(fw, f)
            break
if not avf:
    sys.exit(1)
if avf.startswith("@executable_path/"):
    avf = os.path.normpath(os.path.join(os.path.dirname(bin_path), avf[len("@executable_path/"):]))
elif avf.startswith("@rpath/"):
    avf = os.path.normpath(os.path.join(os.path.dirname(bin_path), "..", "Frameworks", avf[len("@rpath/"):]))
real_avf = os.path.realpath(avf)
print(f"{avf}\t{real_avf}\t{os.path.dirname(real_avf)}")
PY
}

is_client_present() {
    local client="$1"
    local path="$2"
    case "${client}" in
        iina)     [[ -d "${path}/Contents/Frameworks" ]] ;;
        mpv)      [[ -e "${path}" ]] && mpv_avfilter_info "${path}" >/dev/null 2>&1 ;;
        vlc)      [[ -d "${path}/Contents/MacOS/plugins" ]] ;;
        jellyfin) [[ -f "${path}/Contents/Frameworks/libavfilter.10.dylib" ]] ;;
        plex)     [[ -f "${path}/Contents/Frameworks/libmpv.2.dylib" ]] ;;
        *)        return 1 ;;
    esac
}

avfilter_has_macframe() {
    local dylib="$1"
    [[ -f "${dylib}" ]] || return 1
    if xcode-select -p >/dev/null 2>&1; then
        nm -arch arm64 "${dylib}" 2>/dev/null | grep -q "_ff_vf_macframe" && return 0
    fi
    LC_ALL=C grep -aFq "_ff_vf_macframe" "${dylib}" 2>/dev/null
}

is_client_injected() {
    local client="$1"
    local path="$2"
    case "${client}" in
        iina)
            [[ -f "${path}/Contents/Frameworks/libmacframe.dylib" ]] || return 1
            local avf
            for avf in "${path}/Contents/Frameworks/libavfilter"*.dylib; do
                if [[ -f "${avf}" ]] && avfilter_has_macframe "${avf}"; then
                    return 0
                fi
            done
            return 1
            ;;
        mpv)
            local info avf_real lib_dir
            info="$(mpv_avfilter_info "${path}" 2>/dev/null || true)"
            [[ -n "${info}" ]] || return 1
            avf_real="$(echo "${info}" | cut -f2)"
            lib_dir="$(echo "${info}" | cut -f3)"
            [[ -f "${lib_dir}/libmacframe.dylib" && -f "${HOME}/.config/mpv/scripts/macframe.lua" ]] && \
                avfilter_has_macframe "${avf_real}"
            ;;
        vlc)
            [[ -f "${path}/Contents/MacOS/plugins/libmacframe_plugin.dylib" && -f "${path}/Contents/MacOS/lib/libmacframe.dylib" ]]
            ;;
        jellyfin)
            [[ -f "${path}/Contents/Frameworks/libmacframe.dylib" ]] && \
                avfilter_has_macframe "${path}/Contents/Frameworks/libavfilter.10.dylib"
            ;;
        plex)
            [[ -f "${path}/Contents/Frameworks/libmacframe.dylib" && -f "${path}/Contents/Frameworks/libavfilter.8.macframe.dylib" ]] && \
                avfilter_has_macframe "${path}/Contents/Frameworks/libavfilter.8.macframe.dylib"
            ;;
        *)
            return 1
            ;;
    esac
}

verify_backup_sha256() {
    local bak_dir="$1"
    [[ -f "${bak_dir}/sha256.txt" ]] || return 0
    local expected recorded target actual
    expected="$(awk 'NR==1 {print $1}' "${bak_dir}/sha256.txt")"
    recorded="$(awk 'NR==1 {sub(/^[^ ]+[ *]+/, ""); print}' "${bak_dir}/sha256.txt")"
    target="${recorded}"
    if [[ ! -f "${target}" && -n "${recorded}" ]]; then
        target="${bak_dir}/$(basename "${recorded}")"
    fi
    if [[ -n "${expected}" && -f "${target}" ]]; then
        actual="$(shasum -a 256 "${target}" | awk '{print $1}')"
        if [[ "${actual}" != "${expected}" ]]; then
            echo "[ERROR] Backup SHA-256 mismatch for ${target}" >&2
            return 1
        fi
    fi
    return 0
}

extract_entitlements() {
    local app_path="$1"
    local out_plist="$2"
    if codesign -d --entitlements :- "${app_path}" > "${out_plist}" 2>/dev/null && [[ -s "${out_plist}" ]]; then
        return 0
    fi
    rm -f "${out_plist}"
    return 1
}

sign_with_preserved_entitlements() {
    local target="$1"
    local ent_plist="$2"
    if [[ -f "${ent_plist}" && -s "${ent_plist}" ]]; then
        codesign --force -s - --entitlements "${ent_plist}" "${target}"
    else
        codesign --force -s - "${target}"
    fi
}

install_iina() {
    local path="$1"
    "${ROOT_DIR}/installer/macframe-install.sh" --skip-app-copy "${path}"
}

uninstall_iina() {
    local path="$1"
    "${ROOT_DIR}/installer/macframe-uninstall.sh" "${path}"
}

install_mpv() {
    local path="$1"
    local libmac
    libmac="$(find_dist_file libmacframe.dylib)" || { echo "[ERROR] Missing libmacframe.dylib"; exit 1; }
    local avf_src
    avf_src="$(find_dist_file libavfilter.12.mpv.dylib || find_dist_file libavfilter.12.dylib)" || {
        echo "[ERROR] Missing libavfilter.12.mpv.dylib"
        exit 1
    }
    local lua_src=""
    for cand in "${ROOT_DIR}/mpv/macframe.lua" "${ROOT_DIR}/Resources/mpv/macframe.lua"; do
        if [[ -f "${cand}" ]]; then
            lua_src="${cand}"
            break
        fi
    done
    [[ -n "${lua_src}" ]] || { echo "[ERROR] Missing mpv/macframe.lua"; exit 1; }

    local info avf_link avf_real lib_dir
    info="$(mpv_avfilter_info "${path}")"
    avf_link="$(echo "${info}" | cut -f1)"
    avf_real="$(echo "${info}" | cut -f2)"
    lib_dir="$(echo "${info}" | cut -f3)"

    if [[ ! -w "${lib_dir}" ]]; then
        echo "[ERROR] No write permission to ${lib_dir}"
        exit 1
    fi

    local bak="${BACKUP_ROOT}/mpv"
    mkdir -p "${bak}"
    if [[ ! -f "${bak}/libavfilter.orig" ]]; then
        if ! avfilter_has_macframe "${avf_real}"; then
            cp -p "${avf_real}" "${bak}/libavfilter.orig"
            shasum -a 256 "${bak}/libavfilter.orig" > "${bak}/sha256.txt"
            echo "${avf_real}" > "${bak}/avf_real_path.txt"
            otool -D "${avf_real}" | tail -n 1 > "${bak}/orig_id.txt"
        else
            echo "[ERROR] Original non-injected libavfilter not found and no backup exists at ${bak}/libavfilter.orig" >&2
            exit 1
        fi
    fi

    cp -f "${libmac}" "${lib_dir}/libmacframe.dylib"
    chmod 755 "${lib_dir}/libmacframe.dylib"
    xattr -c "${lib_dir}/libmacframe.dylib" 2>/dev/null || true
    install_name_tool -id "@loader_path/libmacframe.dylib" "${lib_dir}/libmacframe.dylib" 2>/dev/null || true
    codesign --force -s - "${lib_dir}/libmacframe.dylib"
    ln -sf "libmacframe.dylib" "${lib_dir}/libmacframe.1.dylib"

    local orig_id
    orig_id="$(cat "${bak}/orig_id.txt" 2>/dev/null || echo "${avf_link}")"
    cp -f "${avf_src}" "${avf_real}"
    chmod 755 "${avf_real}"
    xattr -c "${avf_real}" 2>/dev/null || true
    install_name_tool -id "${orig_id}" "${avf_real}" 2>/dev/null || true
    codesign --force -s - "${avf_real}"

    if [[ -d "${path}/Contents/MacOS" ]]; then
        codesign --force -s - "${path}" 2>/dev/null || true
    fi

    local mpv_scripts="${HOME}/.config/mpv/scripts"
    mkdir -p "${mpv_scripts}"
    cp -f "${lua_src}" "${mpv_scripts}/macframe.lua"
    echo "[OK] Injected MacFrame into mpv (${path})"
}

uninstall_mpv() {
    local path="$1"
    local bak="${BACKUP_ROOT}/mpv"
    local avf_real=""
    if [[ -f "${bak}/avf_real_path.txt" ]]; then
        avf_real="$(cat "${bak}/avf_real_path.txt")"
    else
        local info
        info="$(mpv_avfilter_info "${path}" 2>/dev/null || true)"
        avf_real="$(echo "${info}" | cut -f2)"
    fi
    if [[ -n "${avf_real}" && -f "${bak}/libavfilter.orig" ]]; then
        verify_backup_sha256 "${bak}" || exit 1
        local lib_dir
        lib_dir="$(dirname "${avf_real}")"
        cp -pf "${bak}/libavfilter.orig" "${avf_real}"
        codesign --force -s - "${avf_real}" 2>/dev/null || true
        rm -f "${lib_dir}/libmacframe.dylib" "${lib_dir}/libmacframe.1.dylib"
    fi
    rm -f "${HOME}/.config/mpv/scripts/macframe.lua"
    echo "[OK] Restored mpv (${path})"
}

install_vlc() {
    local path="$1"
    local libmac plugin_src
    libmac="$(find_dist_file libmacframe.dylib)" || { echo "[ERROR] Missing libmacframe.dylib"; exit 1; }
    plugin_src="$(find_dist_file libmacframe_plugin.dylib)" || { echo "[ERROR] Missing libmacframe_plugin.dylib"; exit 1; }

    local vlc_ver
    vlc_ver="$(defaults read "${path}/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo "unknown")"
    local bak="${BACKUP_ROOT}/vlc/${vlc_ver}"
    mkdir -p "${bak}"
    if [[ ! -d "${bak}/_CodeSignature.orig" ]]; then
        cp -Rp "${path}/Contents/_CodeSignature" "${bak}/_CodeSignature.orig"
        cp -p "${path}/Contents/MacOS/VLC" "${bak}/VLC.orig"
        extract_entitlements "${path}" "${bak}/entitlements.plist" || true
        if [[ -f "${path}/Contents/MacOS/plugins/plugins.dat" ]]; then
            cp -p "${path}/Contents/MacOS/plugins/plugins.dat" "${bak}/plugins.dat.orig"
        fi
    fi

    local vlc_pref_dir="${HOME}/Library/Preferences/org.videolan.vlc"
    local vlcrc="${vlc_pref_dir}/vlcrc"
    mkdir -p "${vlc_pref_dir}"
    if [[ -f "${vlcrc}" && ! -f "${bak}/vlcrc.orig" ]]; then
        cp -p "${vlcrc}" "${bak}/vlcrc.orig"
    fi

    mkdir -p "${path}/Contents/MacOS/lib" "${path}/Contents/MacOS/plugins"
    cp -f "${libmac}" "${path}/Contents/MacOS/lib/libmacframe.dylib"
    chmod 755 "${path}/Contents/MacOS/lib/libmacframe.dylib"
    xattr -c "${path}/Contents/MacOS/lib/libmacframe.dylib" 2>/dev/null || true
    install_name_tool -id "@rpath/libmacframe.dylib" "${path}/Contents/MacOS/lib/libmacframe.dylib" 2>/dev/null || true
    codesign --force -s - "${path}/Contents/MacOS/lib/libmacframe.dylib"
    ln -sf "libmacframe.dylib" "${path}/Contents/MacOS/lib/libmacframe.1.dylib"

    cp -f "${plugin_src}" "${path}/Contents/MacOS/plugins/libmacframe_plugin.dylib"
    chmod 755 "${path}/Contents/MacOS/plugins/libmacframe_plugin.dylib"
    xattr -c "${path}/Contents/MacOS/plugins/libmacframe_plugin.dylib" 2>/dev/null || true
    codesign --force -s - "${path}/Contents/MacOS/plugins/libmacframe_plugin.dylib"

    rm -f "${path}/Contents/MacOS/plugins/plugins.dat"
    sign_with_preserved_entitlements "${path}" "${bak}/entitlements.plist"
    codesign --verify "${path}"

    python3 - "${vlcrc}" <<'PY'
import os, sys
p = sys.argv[1]
lines = []
if os.path.exists(p):
    with open(p, "r", encoding="utf-8", errors="replace") as f:
        lines = f.read().splitlines()
found = False
out = []
for line in lines:
    if line.startswith("video-filter=") or line.startswith("#video-filter="):
        val = line.split("=", 1)[1].strip() if line.startswith("video-filter=") else ""
        parts = [x.strip() for x in val.split(":") if x.strip()]
        if "macframe" not in parts:
            parts.append("macframe")
        out.append("video-filter=" + ":".join(parts))
        found = True
    else:
        out.append(line)
if not found:
    out.extend(["", "[core]", "video-filter=macframe"])
with open(p, "w", encoding="utf-8") as f:
    f.write("\n".join(out) + "\n")
PY
    echo "[OK] Injected MacFrame into VLC (${path})"
}

uninstall_vlc() {
    local path="$1"
    local vlc_ver
    vlc_ver="$(defaults read "${path}/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo "unknown")"
    local bak="${BACKUP_ROOT}/vlc/${vlc_ver}"

    rm -f "${path}/Contents/MacOS/plugins/libmacframe_plugin.dylib"
    rm -f "${path}/Contents/MacOS/lib/libmacframe.dylib" "${path}/Contents/MacOS/lib/libmacframe.1.dylib"
    if [[ -f "${bak}/plugins.dat.orig" ]]; then
        cp -pf "${bak}/plugins.dat.orig" "${path}/Contents/MacOS/plugins/plugins.dat"
    fi
    if [[ -f "${bak}/VLC.orig" ]]; then
        cp -pf "${bak}/VLC.orig" "${path}/Contents/MacOS/VLC"
        if [[ -d "${bak}/_CodeSignature.orig" ]]; then
            rm -rf "${path}/Contents/_CodeSignature"
            cp -Rp "${bak}/_CodeSignature.orig" "${path}/Contents/_CodeSignature"
        fi
        codesign --verify --deep --strict "${path}"
    else
        sign_with_preserved_entitlements "${path}" "${bak}/entitlements.plist"
        codesign --verify "${path}"
    fi

    local vlcrc="${HOME}/Library/Preferences/org.videolan.vlc/vlcrc"
    if [[ -f "${vlcrc}" ]]; then
        python3 - "${vlcrc}" <<'PY'
import os, sys
p = sys.argv[1]
with open(p, "r", encoding="utf-8", errors="replace") as f:
    lines = f.read().splitlines()
out = []
for line in lines:
    if line.startswith("video-filter="):
        val = line.split("=", 1)[1].strip()
        parts = [x.strip() for x in val.split(":") if x.strip() and x.strip() != "macframe"]
        out.append(("video-filter=" + ":".join(parts)) if parts else "#video-filter=")
    else:
        out.append(line)
with open(p, "w", encoding="utf-8") as f:
    f.write("\n".join(out) + "\n")
PY
    fi
    echo "[OK] Restored VLC (${path})"
}

install_jellyfin() {
    local path="$1"
    local fw="${path}/Contents/Frameworks"
    local libmac avf_src
    libmac="$(find_dist_file libmacframe.dylib)" || { echo "[ERROR] Missing libmacframe.dylib"; exit 1; }
    avf_src="$(find_dist_file libavfilter.10.jellyfin.dylib)" || { echo "[ERROR] Missing libavfilter.10.jellyfin.dylib"; exit 1; }

    local ver
    ver="$(defaults read "${path}/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo "unknown")"
    local bak="${BACKUP_ROOT}/jellyfin/${ver}"
    mkdir -p "${bak}"
    if [[ ! -f "${bak}/libavfilter.10.dylib.orig" ]]; then
        cp -p "${fw}/libavfilter.10.dylib" "${bak}/libavfilter.10.dylib.orig"
        cp -p "${path}/Contents/MacOS/Jellyfin Media Player" "${bak}/Jellyfin Media Player.orig"
        cp -Rp "${path}/Contents/_CodeSignature" "${bak}/_CodeSignature.orig"
        extract_entitlements "${path}" "${bak}/entitlements.plist" || true
        shasum -a 256 "${bak}/libavfilter.10.dylib.orig" > "${bak}/sha256.txt"
    fi

    cp -f "${libmac}" "${fw}/libmacframe.dylib"
    chmod 755 "${fw}/libmacframe.dylib"
    xattr -c "${fw}/libmacframe.dylib" 2>/dev/null || true
    install_name_tool -id "@executable_path/../Frameworks/libmacframe.dylib" "${fw}/libmacframe.dylib" 2>/dev/null || true
    codesign --force -s - "${fw}/libmacframe.dylib"
    ln -sf "libmacframe.dylib" "${fw}/libmacframe.1.dylib"

    cp -f "${avf_src}" "${fw}/libavfilter.10.dylib"
    chmod 755 "${fw}/libavfilter.10.dylib"
    xattr -c "${fw}/libavfilter.10.dylib" 2>/dev/null || true
    codesign --force -s - "${fw}/libavfilter.10.dylib"

    sign_with_preserved_entitlements "${path}" "${bak}/entitlements.plist"
    codesign --verify "${path}"
    echo "[OK] Injected MacFrame into Jellyfin Media Player (${path})"
}

uninstall_jellyfin() {
    local path="$1"
    local fw="${path}/Contents/Frameworks"
    local ver
    ver="$(defaults read "${path}/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo "unknown")"
    local bak="${BACKUP_ROOT}/jellyfin/${ver}"
    if [[ ! -f "${bak}/libavfilter.10.dylib.orig" ]]; then
        echo "[ERROR] Backup not found at ${bak}/libavfilter.10.dylib.orig"
        exit 1
    fi
    verify_backup_sha256 "${bak}" || exit 1
    cp -pf "${bak}/libavfilter.10.dylib.orig" "${fw}/libavfilter.10.dylib"
    if [[ -f "${bak}/Jellyfin Media Player.orig" ]]; then
        cp -pf "${bak}/Jellyfin Media Player.orig" "${path}/Contents/MacOS/Jellyfin Media Player"
    fi
    rm -f "${fw}/libmacframe.dylib" "${fw}/libmacframe.1.dylib"
    if [[ -d "${bak}/_CodeSignature.orig" ]]; then
        rm -rf "${path}/Contents/_CodeSignature"
        cp -Rp "${bak}/_CodeSignature.orig" "${path}/Contents/_CodeSignature"
    fi
    if [[ -f "${bak}/Jellyfin Media Player.orig" ]]; then
        codesign --verify --deep --strict "${path}"
    else
        codesign --force -s - "${fw}/libavfilter.10.dylib" 2>/dev/null || true
        sign_with_preserved_entitlements "${path}" "${bak}/entitlements.plist"
        codesign --verify "${path}"
    fi
    echo "[OK] Restored Jellyfin Media Player (${path})"
}

install_plex() {
    local path="$1"
    local fw="${path}/Contents/Frameworks"
    local libmac avf_src
    libmac="$(find_dist_file libmacframe.dylib)" || { echo "[ERROR] Missing libmacframe.dylib"; exit 1; }
    avf_src="$(find_dist_file libavfilter.8.plex.dylib)" || { echo "[ERROR] Missing libavfilter.8.plex.dylib"; exit 1; }

    local ver
    ver="$(defaults read "${path}/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo "unknown")"
    local bak="${BACKUP_ROOT}/plex/${ver}"
    mkdir -p "${bak}"
    if [[ ! -f "${bak}/libmpv.2.dylib.orig" ]]; then
        cp -p "${fw}/libmpv.2.dylib" "${bak}/libmpv.2.dylib.orig"
        cp -p "${path}/Contents/MacOS/Plex" "${bak}/Plex.orig"
        cp -Rp "${path}/Contents/_CodeSignature" "${bak}/_CodeSignature.orig"
        extract_entitlements "${path}" "${bak}/entitlements.plist" || true
        shasum -a 256 "${bak}/libmpv.2.dylib.orig" > "${bak}/sha256.txt"
    fi

    cp -f "${libmac}" "${fw}/libmacframe.dylib"
    chmod 755 "${fw}/libmacframe.dylib"
    xattr -c "${fw}/libmacframe.dylib" 2>/dev/null || true
    install_name_tool -id "@rpath/libmacframe.dylib" "${fw}/libmacframe.dylib" 2>/dev/null || true
    codesign --force -s - "${fw}/libmacframe.dylib"
    ln -sf "libmacframe.dylib" "${fw}/libmacframe.1.dylib"

    cp -f "${avf_src}" "${fw}/libavfilter.8.macframe.dylib"
    chmod 755 "${fw}/libavfilter.8.macframe.dylib"
    xattr -c "${fw}/libavfilter.8.macframe.dylib" 2>/dev/null || true
    codesign --force -s - "${fw}/libavfilter.8.macframe.dylib"

    cp -pf "${bak}/libmpv.2.dylib.orig" "${fw}/libmpv.2.dylib"
    chmod u+w "${fw}/libmpv.2.dylib"
    install_name_tool -change "@rpath/libavfilter.8.dylib" "@rpath/libavfilter.8.macframe.dylib" "${fw}/libmpv.2.dylib"
    codesign --force -s - "${fw}/libmpv.2.dylib"

    sign_with_preserved_entitlements "${path}" "${bak}/entitlements.plist"
    codesign --verify "${path}"
    echo "[OK] Injected MacFrame into Plex Desktop (${path})"
}

uninstall_plex() {
    local path="$1"
    local fw="${path}/Contents/Frameworks"
    local ver
    ver="$(defaults read "${path}/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo "unknown")"
    local bak="${BACKUP_ROOT}/plex/${ver}"
    if [[ ! -f "${bak}/libmpv.2.dylib.orig" ]]; then
        echo "[ERROR] Backup not found at ${bak}/libmpv.2.dylib.orig"
        exit 1
    fi
    verify_backup_sha256 "${bak}" || exit 1
    cp -pf "${bak}/libmpv.2.dylib.orig" "${fw}/libmpv.2.dylib"
    if [[ -f "${bak}/Plex.orig" ]]; then
        cp -pf "${bak}/Plex.orig" "${path}/Contents/MacOS/Plex"
    fi
    rm -f "${fw}/libavfilter.8.macframe.dylib" "${fw}/libmacframe.dylib" "${fw}/libmacframe.1.dylib"
    if [[ -d "${bak}/_CodeSignature.orig" ]]; then
        rm -rf "${path}/Contents/_CodeSignature"
        cp -Rp "${bak}/_CodeSignature.orig" "${path}/Contents/_CodeSignature"
    fi
    if [[ -f "${bak}/Plex.orig" ]]; then
        codesign --verify --deep --strict "${path}"
    else
        sign_with_preserved_entitlements "${path}" "${bak}/entitlements.plist"
        codesign --verify "${path}"
    fi
    echo "[OK] Restored Plex Desktop (${path})"
}

AUTO_DISABLED_FILE="${STATE_DIR}/auto_disabled"
LEGACY_PLIST_PATH="${HOME}/Library/LaunchAgents/io.github.moyu.macframe.autoinject.plist"

refresh_auto_watcher() {
    if [[ -f "${LEGACY_PLIST_PATH}" ]]; then
        launchctl unload "${LEGACY_PLIST_PATH}" 2>/dev/null || true
        rm -f "${LEGACY_PLIST_PATH}"
    fi
    if [[ -f "${AUTO_DISABLED_FILE}" ]]; then
        launchctl unload "${PLIST_PATH}" 2>/dev/null || true
        rm -f "${PLIST_PATH}" "${WATCHER_SH}"
        return 0
    fi
    local watch_paths=()
    if [[ -f "${AUTO_CLIENTS_FILE}" ]]; then
        while IFS= read -r c; do
            [[ -z "${c}" ]] && continue
            local p
            p="$(resolve_client_path "${c}" 2>/dev/null || true)"
            [[ -n "${p}" ]] || continue
            case "${c}" in
                iina|jellyfin|plex) [[ -d "${p}/Contents/Frameworks" ]] && watch_paths+=("${p}/Contents/Frameworks") ;;
                vlc) [[ -d "${p}/Contents/MacOS/plugins" ]] && watch_paths+=("${p}/Contents/MacOS/plugins") ;;
                mpv)
                    local info ld
                    info="$(mpv_avfilter_info "${p}" 2>/dev/null || true)"
                    ld="$(echo "${info}" | cut -f3)"
                    [[ -n "${ld}" && -d "${ld}" ]] && watch_paths+=("${ld}")
                    ;;
            esac
        done < "${AUTO_CLIENTS_FILE}"
    fi

    if [[ "${#watch_paths[@]}" -eq 0 ]]; then
        launchctl unload "${PLIST_PATH}" 2>/dev/null || true
        rm -f "${PLIST_PATH}" "${WATCHER_SH}"
        return 0
    fi

    local persistent_cli="${ROOT_DIR}/installer/macframe-clients.sh"
    if [[ -x "/Applications/MacFrame.app/Contents/Resources/installer/macframe-clients.sh" ]]; then
        persistent_cli="/Applications/MacFrame.app/Contents/Resources/installer/macframe-clients.sh"
    fi

    cat > "${WATCHER_SH}" <<EOF
#!/usr/bin/env bash
if [[ -x "${persistent_cli}" ]]; then
    "${persistent_cli}" auto-reinject >/dev/null 2>&1 || true
fi
EOF
    chmod +x "${WATCHER_SH}"

    mkdir -p "$(dirname "${PLIST_PATH}")"
    {
        cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>io.github.pseudoomer.macframe.autoinject</string>
    <key>ProgramArguments</key>
    <array>
EOF
        echo "        <string>${WATCHER_SH}</string>"
        cat <<'EOF'
    </array>
    <key>WatchPaths</key>
    <array>
EOF
        for wp in "${watch_paths[@]}"; do
            echo "        <string>${wp}</string>"
        done
        cat <<'EOF'
    </array>
    <key>RunAtLoad</key>
    <true/>
</dict>
</plist>
EOF
    } > "${PLIST_PATH}"

    launchctl unload "${PLIST_PATH}" 2>/dev/null || true
    launchctl load "${PLIST_PATH}" 2>/dev/null || true
}

set_auto_client() {
    local client="$1"
    local on="$2"
    touch "${AUTO_CLIENTS_FILE}"
    python3 - "${AUTO_CLIENTS_FILE}" "${client}" "${on}" <<'PY'
import sys
path, client, on = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
with open(path) as f:
    items = [x.strip() for x in f if x.strip()]
items = [x for x in items if x != client]
if on:
    items.append(client)
with open(path, "w") as f:
    f.write("\n".join(items) + ("\n" if items else ""))
PY
    refresh_auto_watcher
}

cmd="${1:-status}"
shift || true

case "${cmd}" in
    status)
        for c in iina mpv vlc jellyfin plex; do
            p="$(resolve_client_path "${c}" 2>/dev/null || true)"
            present=0
            injected=0
            if [[ -n "${p}" ]] && is_client_present "${c}" "${p}"; then
                present=1
                if is_client_injected "${c}" "${p}"; then
                    injected=1
                fi
            fi
            echo "${c}|${present}|${injected}|${p}"
        done
        ;;
    set-path)
        client="${1:?client required}"
        custom_path="${2:?path required}"
        echo "${custom_path}" > "${STATE_DIR}/client_path_${client}"
        ;;
    install)
        client="${1:?client required}"
        custom_path="${2:-}"
        if [[ -n "${custom_path}" ]]; then
            echo "${custom_path}" > "${STATE_DIR}/client_path_${client}"
        fi
        path="$(resolve_client_path "${client}" "${custom_path}")"
        if ! is_client_present "${client}" "${path}"; then
            echo "[ERROR] ${client} not found at: ${path}"
            exit 1
        fi
        case "${client}" in
            iina)     install_iina "${path}" ;;
            mpv)      install_mpv "${path}" ;;
            vlc)      install_vlc "${path}" ;;
            jellyfin) install_jellyfin "${path}" ;;
            plex)     install_plex "${path}" ;;
            *)        echo "[ERROR] Unknown client: ${client}"; exit 2 ;;
        esac
        set_auto_client "${client}" "1"
        ;;
    uninstall)
        client="${1:?client required}"
        custom_path="${2:-}"
        if [[ "${client}" == "all" ]]; then
            for c in iina mpv vlc jellyfin plex; do
                p="$(resolve_client_path "${c}" 2>/dev/null || true)"
                if [[ -n "${p}" ]] && is_client_present "${c}" "${p}" && is_client_injected "${c}" "${p}"; then
                    set_auto_client "${c}" "0"
                    case "${c}" in
                        iina)     uninstall_iina "${p}" ;;
                        mpv)      uninstall_mpv "${p}" ;;
                        vlc)      uninstall_vlc "${p}" ;;
                        jellyfin) uninstall_jellyfin "${p}" ;;
                        plex)     uninstall_plex "${p}" ;;
                    esac
                fi
            done
            exit 0
        fi
        path="$(resolve_client_path "${client}" "${custom_path}")"
        if ! is_client_present "${client}" "${path}"; then
            echo "[ERROR] ${client} not found at: ${path}"
            exit 1
        fi
        set_auto_client "${client}" "0"
        case "${client}" in
            iina)     uninstall_iina "${path}" ;;
            mpv)      uninstall_mpv "${path}" ;;
            vlc)      uninstall_vlc "${path}" ;;
            jellyfin) uninstall_jellyfin "${path}" ;;
            plex)     uninstall_plex "${path}" ;;
            *)        echo "[ERROR] Unknown client: ${client}"; exit 2 ;;
        esac
        ;;
    set-auto)
        client="${1:?client required}"
        on="${2:?0 or 1 required}"
        set_auto_client "${client}" "${on}"
        ;;
    enable-auto)
        rm -f "${AUTO_DISABLED_FILE}"
        refresh_auto_watcher
        ;;
    disable-auto)
        touch "${AUTO_DISABLED_FILE}"
        refresh_auto_watcher
        ;;
    auto-reinject)
        if [[ -f "${AUTO_DISABLED_FILE}" ]]; then
            exit 0
        fi
        if [[ -f "${AUTO_CLIENTS_FILE}" ]]; then
            while IFS= read -r c; do
                [[ -z "${c}" ]] && continue
                p="$(resolve_client_path "${c}" 2>/dev/null || true)"
                if [[ -n "${p}" ]] && is_client_present "${c}" "${p}" && ! is_client_injected "${c}" "${p}"; then
                    case "${c}" in
                        iina)     install_iina "${p}" || true ;;
                        mpv)      install_mpv "${p}" || true ;;
                        vlc)      install_vlc "${p}" || true ;;
                        jellyfin) install_jellyfin "${p}" || true ;;
                        plex)     install_plex "${p}" || true ;;
                    esac
                fi
            done < "${AUTO_CLIENTS_FILE}"
        fi
        ;;
    *)
        echo "Usage: $0 {status|install|uninstall|set-path|set-auto|auto-reinject} ..."
        exit 2
        ;;
esac
