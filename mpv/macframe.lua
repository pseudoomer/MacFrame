-- SPDX-License-Identifier: LicenseRef-MITNC-1.0
-- MacFrame mpv live synchronization script
-- Automatically attaches/detaches @macframe:lavfi=[macframe=...] and syncs
-- MacFrame.app settings in real time without modifying user's native settings
-- when disabled.

local utils = require("mp.utils")

local home = os.getenv("HOME") or ""
local config_path = home .. "/Library/Application Support/MacFrame/live_config.json"

local last_seq = -1
local applied_fps = 0
local filter_applied = false
local has_snapshot = false
local orig_hwdec = ""

local function read_json_config()
    local f = io.open(config_path, "r")
    if not f then
        return nil
    end
    local content = f:read("*a")
    f:close()
    if not content or content == "" then
        return nil
    end
    local data = utils.parse_json(content)
    if type(data) ~= "table" then
        return nil
    end
    return data
end

local function has_macframe_in_vf()
    local vf = mp.get_property("vf", "")
    return string.find(vf, "macframe", 1, true) ~= nil
end

local function compute_target_fps(cfg)
    local in_fps = mp.get_property_number("container-fps", 24.0) or 24.0
    if in_fps <= 1.0 then in_fps = 24.0 end
    local disp_fps = mp.get_property_number("display-fps", 120.0) or 120.0
    if disp_fps < 48.0 then disp_fps = 120.0 end
    local cap = tonumber(cfg.max_fps_cap) or 120.0
    if cap < 24.0 then cap = 120.0 end

    local mode = cfg.fps_mode or "display"
    local target = cap
    if mode == "fixed" then
        target = cap
    elseif mode == "double" then
        target = math.min(in_fps * 2.0, cap)
    else
        target = math.min(disp_fps, cap)
    end
    if target < 30.0 then target = 60.0 end
    return target
end

local function sync_macframe()
    local vo = mp.get_property("vo", "")
    if vo == "null" then
        return
    end
    local w = mp.get_property_number("video-params/w", 0) or 0
    if w <= 0 then
        filter_applied = false
        return
    end

    local cfg = read_json_config()
    if not cfg then
        cfg = {
            seq = 0,
            enabled = true,
            fps_mode = "display",
            max_fps_cap = 120.0,
            preset = "film",
            backend = "mflow",
            quality = 1.0,
            guard = 0.60,
            smoothness = 0.90,
            scene = 1,
            dedup = 0,
            static_lock = 1,
            letterbox = 1,
            governor = 1,
            debug_osd = 0,
            ab_mode = 0,
            ab_split = 0.5
        }
    end

    local present = has_macframe_in_vf()

    if cfg.enabled == false then
        if present or filter_applied then
            mp.commandv("vf", "remove", "@macframe")
            if has_snapshot and orig_hwdec ~= "" then
                mp.set_property("hwdec", orig_hwdec)
                has_snapshot = false
            end
            filter_applied = false
            applied_fps = 0
        end
        last_seq = tonumber(cfg.seq) or 0
        return
    end

    if not has_snapshot then
        orig_hwdec = mp.get_property("hwdec", "")
        has_snapshot = true
    end

    local cur_hwdec = mp.get_property("hwdec", "")
    if cur_hwdec == "no" or cur_hwdec == "auto-copy" then
        mp.set_property("hwdec", "videotoolbox")
    end

    local target_fps = compute_target_fps(cfg)
    if (not present) or math.abs(target_fps - applied_fps) > 0.5 then
        if present then
            mp.commandv("vf", "remove", "@macframe")
        end
        local spec = string.format(
            "@macframe:lavfi=[macframe=fps=%.2f:preset=%s:backend=%s:quality=%.2f:guard=%.2f:smoothness=%.2f:scene=%d:dedup=%d:static_lock=%d:letterbox=%d:governor=%d:osd=%d:ab_mode=%d:ab_split=%.2f]",
            target_fps,
            tostring(cfg.preset or "film"),
            tostring(cfg.backend or "mflow"),
            tonumber(cfg.quality) or 1.0,
            tonumber(cfg.guard) or 0.60,
            tonumber(cfg.smoothness) or 0.90,
            tonumber(cfg.scene) or 1,
            tonumber(cfg.dedup) or 0,
            tonumber(cfg.static_lock) or 1,
            tonumber(cfg.letterbox) or 1,
            tonumber(cfg.governor) or 1,
            tonumber(cfg.debug_osd) or 0,
            tonumber(cfg.ab_mode) or 0,
            tonumber(cfg.ab_split) or 0.5
        )
        mp.commandv("vf", "add", spec)
        filter_applied = true
        applied_fps = target_fps
    end
    last_seq = tonumber(cfg.seq) or 0
end

mp.register_event("file-loaded", sync_macframe)
mp.add_periodic_timer(0.25, sync_macframe)
