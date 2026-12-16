--[[
    liquid_glass_ui / services / media_actions.lua

    PotPlayer-grade media control + toolbox API. Every mutating action fires
    toast_cb(icon, title, subtitle, progress) when a callback was supplied.

    local actions = media_actions.new(state, toast_cb)
    actions:toggle_pause() ...

    Lua 5.1 / LuaJIT only.
]]

local mp = require("mp")
local utils = require("mp.utils")

local ok_th, theme = pcall(require, "core.theme")
if not ok_th or type(theme) ~= "table" then
    ok_th, theme = pcall(require, "theme")
    if not ok_th then theme = nil end
end

local M = {}
local A = {}
A.__index = A

local RECENT_MAX = 12
local RECENT_FILE = "lg_recent.json"

local function parse_toggle_bool(v, default)
    if type(v) == "boolean" then
        return v
    end
    if type(v) == "number" then
        if v == 1 then return true end
        if v == 0 then return false end
        return default
    end
    if type(v) == "string" then
        local s = v:lower():match("^%s*(.-)%s*$") or ""
        if s == "true" or s == "yes" or s == "on" or s == "1" then
            return true
        end
        if s == "false" or s == "no" or s == "off" or s == "0" then
            return false
        end
    end
    return default
end

local function norm_screenshot_conflict(v)
    if type(v) ~= "string" then
        return nil
    end
    local s = v:lower():match("^%s*(.-)%s*$") or ""
    if s == "rename" or s == "skip" or s == "overwrite" then
        return s
    end
    return nil
end

local ASPECT_MAP = {
    ["auto"] = "no",
    ["16:9"] = "16:9",
    ["21:9"] = "2.35",
    ["4:3"] = "4:3",
    ["1:1"] = "1:1",
}
local ASPECT_ORDER = { "auto", "16:9", "21:9", "4:3", "1:1" }
local ASPECT_RATIOS = { -1, 16 / 9, 2.35, 4 / 3, 1.0 }

local HWDEC_ORDER = { "auto-safe", "d3d11va", "nvdec", "no" }
local LOOP_ORDER = { "off", "playlist", "file", "shuffle" }
local EQ_PROPS = { "brightness", "contrast", "saturation", "gamma" }

-- ---------------------------------------------------------------- utils

local function n(v, def)
    local x = tonumber(v)
    if x == nil or x ~= x then
        return def
    end
    return x
end

local function clamp(v, lo, hi)
    v = n(v, lo)
    if v < lo then
        return lo
    end
    if v > hi then
        return hi
    end
    return v
end

local function norm_perf_mode(v)
    if type(v) ~= "string" then
        return "auto"
    end
    local s = v:lower():match("^%s*(.-)%s*$") or ""
    if s == "quality" then
        return "high"
    end
    if s == "auto" or s == "high" or s == "balanced" or s == "lite" then
        return s
    end
    return "auto"
end

local function norm_ui_font(v)
    if type(v) ~= "string" then
        return ""
    end
    v = v:gsub("[\r\n]", "")
    v = v:match("^%s*(.-)%s*$") or ""
    if v == "__default__" then
        return ""
    end
    if #v > 128 then
        v = v:sub(1, 128)
        local len = #v
        local i = len
        while i > 0 do
            local b = v:byte(i)
            if b < 128 or b >= 192 then
                break
            end
            i = i - 1
        end
        if i > 0 then
            local b = v:byte(i)
            local need = 1
            if b >= 240 then
                need = 4
            elseif b >= 224 then
                need = 3
            elseif b >= 192 then
                need = 2
            end
            if len - i + 1 < need then
                v = v:sub(1, i - 1)
            end
        end
    end
    return v
end

local function norm_ui_font_size(v)
    local x = tonumber(v) or 14
    if x ~= x then
        x = 14
    end
    return clamp(math.floor(x + 0.5), 10, 28)
end

local function norm_ui_charset(v)
    local x = tonumber(v) or 1
    if x ~= x then
        x = 1
    end
    return clamp(math.floor(x + 0.5), 0, 255)
end

local function norm_custom_modules(tbl)
    if type(tbl) ~= "table" then
        return {}
    end
    local out = {}
    local seen = {}
    local lim = #tbl
    if lim > 32 then
        lim = 32
    end
    for i = 1, lim do
        local item = tbl[i]
        if type(item) == "string" then
            local s = item:match("^%s*(.-)%s*$") or ""
            if #s > 64 then
                s = s:sub(1, 64)
            end
            if s ~= "" and not seen[s] then
                seen[s] = true
                out[#out + 1] = s
            end
        end
    end
    return out
end

local function norm_floating_panels(tbl)
    if type(tbl) ~= "table" then
        return {}
    end
    local out = {}
    local seen = {}
    local lim = #tbl
    if lim > 18 then
        lim = 18
    end
    for i = 1, lim do
        local e = tbl[i]
        if type(e) == "table" and type(e.id) == "string" then
            local id = e.id:match("^%s*(.-)%s*$") or ""
            if id ~= "" and not seen[id] then
                seen[id] = true
                out[#out + 1] = {
                    id = id,
                    rx = clamp(n(e.rx, 0.5), 0.0, 1.0),
                    ry = clamp(n(e.ry, 0.3), 0.0, 1.0),
                    collapsed = (e.collapsed == true),
                }
            end
        end
    end
    return out
end

local function basename(p)
    if type(p) ~= "string" then
        return ""
    end
    return p:match("([^/\\]+)$") or p
end

local function dirname(p)
    if type(p) ~= "string" then
        return nil
    end
    p = p:gsub("[/\\]+$", "")
    local d = p:match("^(.*)[/\\][^/\\]+$")
    if d == nil or d == "" then
        return nil
    end
    return d
end

local function join(a, b)
    if not a or a == "" then
        return b
    end
    a = a:gsub("[/\\]+$", "")
    return a .. "\\" .. b
end

local function mmss(sec)
    sec = math.max(0, math.floor(n(sec, 0)))
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    if h > 0 then
        return string.format("%d:%02d:%02d", h, m, s)
    end
    return string.format("%02d:%02d", m, s)
end

local function signed(sec)
    sec = n(sec, 0)
    if sec >= 0 then
        return string.format("+%.0fs", sec)
    end
    return string.format("%.0fs", sec)
end

local function expand(rel)
    local ok, p = pcall(mp.command_native, { "expand-path", rel })
    if ok and type(p) == "string" and p ~= "" then
        return p
    end
    return nil
end

--- Config directory, robust against --no-config (where "~~/" expands to "" or literal "~~/").
local function config_dir()
    local d = expand("~~/")
    if d and d ~= "" and not d:find("~~", 1, true) then
        return (d:gsub("[/\\]+$", ""))
    end

    local ok, cfg = pcall(mp.find_config_file, ".")
    if ok and type(cfg) == "string" and cfg ~= "" then
        return (cfg:gsub("[/\\]+$", ""):gsub("[/\\]%.$", ""))
    end

    local appdata = os.getenv("APPDATA")
    if appdata and appdata ~= "" then
        return join(appdata, "mpv")
    end

    return os.getenv("TEMP") or os.getenv("TMP") or "."
end

local function ensure_dir(dir)
    if not dir then
        return false
    end
    local win_dir = dir:gsub("/", "\\")
    local info = utils.file_info(win_dir)
    if info and info.is_dir then
        return true
    end
    pcall(function()
        mp.command_native({
            name = "subprocess",
            playback_only = false,
            capture_stdout = true,
            capture_stderr = true,
            args = { "cmd", "/c", "mkdir", win_dir },
        })
    end)
    info = utils.file_info(win_dir)
    return info ~= nil and info.is_dir
end

--- Portable layout first: <mpv root>\mpv.exe (config is <mpv root>\portable_config).
local function resolve_mpv_exe()
    local cands = {}

    local exe_dir = expand("~~exe_dir/mpv.exe")
    if exe_dir and not exe_dir:find("~~", 1, true) then
        cands[#cands + 1] = exe_dir
    end

    local cfg = expand("~~")
    if cfg and cfg ~= "" then
        -- "~~" may resolve with a trailing separator / dot; normalise before dirname.
        local base = cfg:gsub("[/\\]+$", ""):gsub("[/\\]%.$", "")
        local d1 = dirname(base)
        if d1 then
            cands[#cands + 1] = join(d1, "mpv.exe")
            local d2 = dirname(d1)
            if d2 then
                cands[#cands + 1] = join(d2, "mpv.exe")
            end
        end
    end

    cands[#cands + 1] = "mpv.exe"

    for _, cand in ipairs(cands) do
        local info = utils.file_info(cand)
        if info and not info.is_dir then
            return cand
        end
    end

    return "mpv.exe"
end

local function audio_tracks()
    local tl = mp.get_property_native("track-list")
    local out = {}
    if type(tl) ~= "table" then
        return out
    end
    for i = 1, #tl do
        local t = tl[i]
        if type(t) == "table" and t.type == "audio" then
            out[#out + 1] = t
        end
    end
    return out
end

local function sub_tracks()
    local tl = mp.get_property_native("track-list")
    local out = {}
    if type(tl) ~= "table" then
        return out
    end
    for i = 1, #tl do
        local t = tl[i]
        if type(t) == "table" and t.type == "sub" then
            out[#out + 1] = t
        end
    end
    return out
end

local function json_escape(s)
    s = tostring(s or "")
    s = s:gsub("[%z\1-\31\\\"]", function(c)
        if c == '"' then
            return "\\\""
        elseif c == "\\" then
            return "\\\\"
        elseif c == "\n" then
            return "\\n"
        elseif c == "\r" then
            return "\\r"
        elseif c == "\t" then
            return "\\t"
        end
        return string.format("\\u%04x", c:byte())
    end)
    return s
end

local function encode_recent(list)
    local parts = {}
    for i = 1, #list do
        local e = list[i]
        parts[#parts + 1] = string.format(
            '{"path":"%s","title":"%s","pos":%.2f,"dur":%.2f,"ts":%d}',
            json_escape(e.path), json_escape(e.title),
            n(e.pos, 0), n(e.dur, 0), math.floor(n(e.ts, 0))
        )
    end
    return "[" .. table.concat(parts, ",") .. "]"
end

local function is_virtual(path)
    if type(path) ~= "string" or path == "" then
        return true
    end
    local lower = path:lower()
    return lower:sub(1, 5) == "av://"
        or lower:sub(1, 5) == "edl://"
        or lower:sub(1, 8) == "memory://"
end

-- ---------------------------------------------------------------- construction

--- @param state table shared UI state (may be mutated: blur_str, gif_start, ...)
--- @param toast_cb function(icon, title, subtitle, progress) or nil
function M.new(state, toast_cb)
    local self = setmetatable({}, A)
    self.state = state or {}
    if self.state.recent_history == nil then
        self.state.recent_history = true
    end
    if self.state.screenshot_conflict == nil then
        self.state.screenshot_conflict = "rename"
    end
    if self.state.preserve_aspect == nil then
        self.state.preserve_aspect = (self.state.stretch_mode ~= true)
    end
    if self.state.stretch_mode == nil then
        self.state.stretch_mode = not self.state.preserve_aspect
    end
    self.toast = toast_cb
    self._mpv_exe = nil
    return self
end

function A:_notify(icon, title, sub, prog)
    if self.toast then
        pcall(self.toast, icon, title, sub, prog)
    end
end

function A:_mpv()
    if not self._mpv_exe then
        self._mpv_exe = resolve_mpv_exe()
    end
    return self._mpv_exe
end

-- ---------------------------------------------------------------- playback

function A:toggle_pause()
    local eof = mp.get_property_bool("eof-reached") == true
    local dur = n(mp.get_property_number("duration"), 0)
    local pos = n(mp.get_property_number("time-pos"), 0)
    local paused = mp.get_property_native("pause") == true

    if eof or (paused and dur > 0.5 and pos >= (dur - 0.25)) then
        mp.commandv("seek", "0", "absolute", "exact")
        mp.set_property_bool("pause", false)
        self.state.eof_reached = false
        self.state.pause = false
        self:_notify("refresh", "重新播放", "从头开始")
        return true
    end

    mp.commandv("set", "pause", paused and "no" or "yes")
    if type(self.on_user_pause) == "function" then
        pcall(self.on_user_pause, not paused)
    end
    if paused then
        self:_notify("play", "继续播放", nil)
    else
        self:_notify("pause", "暂停", nil)
    end
    return not paused
end

function A:seek(sec)
    if self.state.is_live and not self.state.seekable then
        self:_notify("info", "直播流不支持跳转", nil)
        return false
    end
    sec = n(sec, 0)
    if sec == 0 then
        return false
    end
    mp.commandv("seek", tostring(sec), "relative")
    self:_notify(sec > 0 and "forward" or "rewind", sec > 0 and "快进" or "快退", signed(sec))
    return true
end

function A:seek_abs(sec, silent)
    if self.state.is_live and not self.state.seekable then
        self:_notify("info", "直播流不支持跳转", nil)
        return false
    end
    sec = math.max(0, n(sec, 0))
    mp.commandv("seek", tostring(sec), "absolute")
    if not silent then
        self:_notify("forward", "跳转到", mmss(sec))
    end
    return true
end

function A:frame_step()
    mp.commandv("frame-step")
    self:_notify("frame_next", "逐帧前进", nil)
    return true
end

function A:frame_back_step()
    mp.commandv("frame-back-step")
    self:_notify("frame_prev", "逐帧后退", nil)
    return true
end

-- ---------------------------------------------------------------- volume / audio

function A:_volume_locked()
    local st = self.state
    local status = type(st) == "table" and st.audio_status or nil
    return type(status) == "table" and status.bitperfect_active == true
end

function A:_notify_volume_locked()
        self:_notify("audio", "Bit-Perfect 已固定软件音量", "输出为 unity gain；退出 Bit-Perfect 或切回视频后恢复调节")
end

function A:add_volume(delta)
    if self:_volume_locked() then
        self:_notify_volume_locked()
        return n(mp.get_property_number("volume", n(self.state.volume, 0)), n(self.state.volume, 0))
    end
    delta = n(delta, 0)
    local max = n(mp.get_property_number("volume-max"), 150)
    local cur = n(mp.get_property_number("volume"), 0)
    local v = clamp(cur + delta, 0, max)
    mp.set_property_number("volume", v)
    local ic = (v <= 0) and "vol_mute" or (v < 40 and "vol_low" or (v < 80 and "vol_mid" or "vol_high"))
    self:_notify(ic, string.format("音量 %.0f%%", v), nil, v / math.max(max, 1))
    return v
end

function A:set_volume(val, silent)
    if self:_volume_locked() then
        self:_notify_volume_locked()
        return n(mp.get_property_number("volume", n(self.state.volume, 0)), n(self.state.volume, 0))
    end
    local max = n(mp.get_property_number("volume-max"), 150)
    local v = clamp(val, 0, max)
    mp.set_property_number("volume", v)
    self.state.volume = v
    if not silent then
        local ic = (v <= 0) and "vol_mute" or (v < 40 and "vol_low" or (v < 80 and "vol_mid" or "vol_high"))
        self:_notify(ic, string.format("音量 %.0f%%", v), nil, v / math.max(max, 1))
    end
    return v
end

function A:toggle_mute()
    if self:_volume_locked() then
        self:_notify_volume_locked()
        return mp.get_property_native("mute") == true
    end
    mp.commandv("cycle", "mute")
    local muted = mp.get_property_native("mute") == true
    self:_notify(muted and "vol_mute" or "vol_high", muted and "已静音" or "取消静音", nil)
    return muted
end

--- A stage-backdrop graph is bound to one [aidN] input. Release it before
--- changing the audio track so mpv can select the new track cleanly; the
--- main track-list observer re-attaches the graph to the new selection.
local function clear_stage_graph_for_aid_change()
    local cur = mp.get_property("lavfi-complex") or ""
    if type(cur) == "string" then
        local is_stage = cur:find("showwaves=s=64x36:r=30:mode=cline:colors=black[vo]", 1, true) ~= nil
            and cur:find("[lgbg]", 1, true) ~= nil
        local is_spectrum = cur:find("showspectrum", 1, true) ~= nil
        if is_stage or is_spectrum then
            pcall(mp.set_property, "lavfi-complex", "")
        end
    end
end

--- Rebuild the showspectrum graph on the newly selected audio track after an
--- aid switch cleared the old [aidN]-bound graph. If rebuilding fails, drop
--- the viz flag so the UI does not show spectrum as active with no graph.
local function rebuild_audio_viz_for_aid(self, aid)
    local st = self.state
    if st.audio_viz ~= true or aid == nil then
        return
    end
    local graph = string.format(
        "[aid%d]asplit[ao][lgv];[lgv]showspectrum=s=1280x720:mode=combined:slide=scroll:scale=log:color=intensity,format=rgb24[vo]",
        aid
    )
    local applied = false
    pcall(function()
        applied = mp.set_property("lavfi-complex", graph) and true or false
    end)
    if not applied then
        local fallback = string.format("[aid%d]asplit[ao][lgv];[lgv]showspectrum=s=960x540[vo]", aid)
        pcall(function()
            applied = mp.set_property("lavfi-complex", fallback) and true or false
        end)
    end
    if not applied then
        st.audio_viz = false
        self:_notify("wave", "频谱分析已关闭", "切换音轨后无法重建")
    end
end

function A:cycle_audio()
    local tracks = audio_tracks()
    if #tracks == 0 then
        self:_notify("audio", "没有音频轨道", nil)
        return nil
    end

    local aid = mp.get_property_number("aid")
    local cur = 0
    -- With auto selection or a lavfi-complex graph the mpv `aid` property is
    -- often "no"; track-list.selected is the authoritative current track.
    for i = 1, #tracks do
        if tracks[i].selected == true then
            cur = i
            break
        end
    end
    for i = 1, #tracks do
        if cur == 0 and aid ~= nil and tracks[i].id == aid then
            cur = i
            break
        end
    end

    local nxt = tracks[(cur % #tracks) + 1]
    clear_stage_graph_for_aid_change()
    mp.set_property("aid", tostring(nxt.id))
    rebuild_audio_viz_for_aid(self, nxt.id)
    local label = nxt.title or nxt.lang or ("音轨 " .. tostring(nxt.id))
    self:_notify("audio", "切换音轨", tostring(label))
    return nxt.id
end

function A:set_audio(id)
    if id == nil then
        return false
    end
    local selected_id = nil
    local tracks = audio_tracks()
    for i = 1, #tracks do
        if tracks[i].selected == true then selected_id = tracks[i].id; break end
    end
    if tostring(selected_id or mp.get_property("aid")) ~= tostring(id) then
        clear_stage_graph_for_aid_change()
    end
    mp.set_property("aid", tostring(id))
    rebuild_audio_viz_for_aid(self, id)
    self:_notify("audio", "音轨", tostring(id))
    return true
end

function A:add_audio_delay(delta)
    delta = n(delta, 0)
    mp.commandv("add", "audio-delay", tostring(delta))
    local cur = n(mp.get_property_number("audio-delay"), 0)
    self:_notify("audio", "音频延迟", string.format("%+.2fs", cur))
    return cur
end

function A:reset_audio_delay()
    mp.set_property_number("audio-delay", 0)
    self:_notify("audio", "音频延迟已重置", "0.00s")
    return 0
end

-- ---------------------------------------------------------------- speed

function A:set_speed(spd)
    spd = clamp(spd, 0.125, 8)
    mp.set_property_number("speed", spd)
    self:_notify("speed", string.format("速度 %.2fx", spd), nil, (spd - 0.125) / 7.875)
    return spd
end

function A:step_speed(delta)
    local cur = n(mp.get_property_number("speed"), 1.0)
    return self:set_speed(cur + n(delta, 0))
end

function A:reset_speed()
    mp.set_property_number("speed", 1.0)
    self:_notify("speed", "速度已重置", "1.00x")
    return 1.0
end

-- ---------------------------------------------------------------- subtitles

function A:toggle_sub()
    mp.commandv("cycle", "sub-visibility")
    local vis = mp.get_property_native("sub-visibility") == true
    self:_notify("subtitles", vis and "字幕已显示" or "字幕已隐藏", nil)
    return vis
end

function A:cycle_sub()
    local tracks = sub_tracks()
    if #tracks == 0 then
        self:_notify("subtitles", "没有字幕轨道", nil)
        return nil
    end

    local sid = nil
    for i = 1, #tracks do
        if tracks[i].selected == true then
            sid = tracks[i].id
            break
        end
    end
    local cur = 0
    if sid ~= nil then
        for i = 1, #tracks do
            if tracks[i].id == sid then
                cur = i
                break
            end
        end
    end

    local nxt = tracks[(cur % #tracks) + 1]
    mp.set_property("sid", tostring(nxt.id))
    local label = nxt.title or nxt.lang or ("字幕 " .. tostring(nxt.id))
    self:_notify("subtitles", "切换字幕", tostring(label))
    return nxt.id
end

function A:set_sub(id)
    if id == nil then
        return false
    end
    mp.set_property("sid", tostring(id))
    self:_notify("subtitles", "字幕轨道", tostring(id))
    return true
end

function A:add_sub_scale(delta)
    local cur = n(mp.get_property_number("sub-scale"), 1.0)
    return self:set_sub_scale(cur + n(delta, 0))
end

function A:set_sub_scale(val)
    local v = clamp(val, 0.2, 10)
    mp.set_property_number("sub-scale", v)
    self:_notify("subtitles", string.format("字幕缩放 %.2fx", v), nil, (v - 0.2) / 9.8)
    return v
end

function A:add_sub_delay(delta)
    delta = n(delta, 0)
    mp.commandv("add", "sub-delay", tostring(delta))
    local cur = clamp(n(mp.get_property_number("sub-delay"), 0), -60, 60)
    self:_notify("subtitles", "字幕延迟", string.format("%+.2fs", cur))
    return cur
end

function A:reset_sub_delay()
    mp.set_property_number("sub-delay", 0)
    self:_notify("subtitles", "字幕延迟已重置", "0.00s")
    return 0
end

function A:add_sub_pos(delta)
    local cur = clamp(n(mp.get_property_number("sub-pos"), 100) + n(delta, 0), 0, 150)
    mp.set_property_number("sub-pos", cur)
    self:_notify("subtitles", "字幕位置", string.format("%.0f", cur), cur / 150)
    return cur
end

function A:load_sub_file(path)
    if type(path) ~= "string" or path == "" then
        return false
    end
    local ok = mp.commandv("sub-add", path, "select")
    if ok then
        self:_notify("subtitles", "已载入字幕", basename(path))
        return true
    end
    self:_notify("subtitles", "字幕载入失败", basename(path))
    return false
end

-- ---------------------------------------------------------------- equalizer

function A:set_eq(prop, val, silent)
    local allowed = false
    for _, p in ipairs(EQ_PROPS) do
        if p == prop then
            allowed = true
            break
        end
    end
    if not allowed then
        return false
    end

    local v = clamp(val, -100, 100)
    mp.set_property_number(prop, v)
    self.state[prop] = v
    if type(self.state.eq) == "table" then
        self.state.eq[prop] = v
    end
    if not silent then
        local label = ({ brightness = "亮度", contrast = "对比度", saturation = "饱和度", gamma = "伽马" })[prop]
        self:_notify("video", label or prop, string.format("%+.0f", v), (v + 100) / 200)
    end
    return v
end

function A:reset_eq()
    for _, p in ipairs(EQ_PROPS) do
        mp.set_property_number(p, 0)
        self.state[p] = 0
        if type(self.state.eq) == "table" then
            self.state.eq[p] = 0
        end
    end
    self:_notify("reset", "画面参数已重置", "亮度 / 对比度 / 饱和度 / 伽马")
    return true
end

-- ---------------------------------------------------------------- geometry

function A:set_aspect(mode)
    local key = tostring(mode or "auto"):lower()
    local value = ASPECT_MAP[key]
    if not value then
        return false
    end
    mp.set_property("video-aspect-override", value)
    self.state.aspect = key
    self:_notify("aspect", "画面比例", key)
    return true
end

function A:cycle_aspect()
    local cur = mp.get_property_number("video-aspect-override")
    local idx = 1
    if cur and cur > 0 then
        for i = 2, #ASPECT_ORDER do
            if math.abs(cur - ASPECT_RATIOS[i]) < 0.01 then
                idx = i
                break
            end
        end
    end

    local nxt = ASPECT_ORDER[(idx % #ASPECT_ORDER) + 1]
    mp.set_property("video-aspect-override", ASPECT_MAP[nxt])
    self.state.aspect = nxt
    self:_notify("aspect", "画面比例", nxt)
    return nxt
end

function A:cycle_rotate()
    local cur = n(mp.get_property_number("video-rotate"), 0)
    local list = { 0, 90, 180, 270 }
    local idx = 1
    for i = 1, #list do
        if list[i] == cur then
            idx = i
            break
        end
    end

    local nxt = list[(idx % #list) + 1]
    mp.set_property_number("video-rotate", nxt)
    self:_notify("rotate", "画面旋转", nxt .. "°")
    return nxt
end

local function vf_toggle(self, name)
    local ok = mp.commandv("vf", "toggle", name)
    if not ok then
        -- Older builds: emulate toggle by inspecting the current chain.
        local vf = mp.get_property("vf") or ""
        local present = false
        for part in vf:gmatch("[^,]+") do
            if part:match("^%s*" .. name .. "%s*$") then
                present = true
            end
        end
        if present then
            mp.commandv("vf", "remove", name)
        else
            mp.commandv("vf", "add", name)
        end
        ok = true
    end
    self:_notify("flip_h", name == "hflip" and "水平翻转" or "垂直翻转", nil)
    return ok
end

function A:toggle_hflip()
    return vf_toggle(self, "hflip")
end

function A:toggle_vflip()
    return vf_toggle(self, "vflip")
end

function A:cycle_hwdec()
    local cur = tostring(mp.get_property("hwdec") or "auto-safe")
    local idx = 0
    for i, mode in ipairs(HWDEC_ORDER) do
        if mode == cur then
            idx = i
            break
        end
    end

    local nxt = HWDEC_ORDER[(idx % #HWDEC_ORDER) + 1]
    mp.set_property("hwdec", nxt)
    self:_notify("video", "硬件解码", nxt .. "（重载文件后完全生效）")
    return nxt
end

--- 方格压花强度（原「毛玻璃模糊」滑块）：0 = 纯磨砂玻璃，1.8 = 最深压花格纹
function A:set_glass_blur(v, silent)
    local val = clamp(v, 0.0, 1.8)
    self.state.blur_str = val
    self:save_ui_prefs()
    if not silent then
        self:_notify("sparkles", "方格压花", string.format("%d%%", math.floor(val / 1.8 * 100 + 0.5)), val / 1.8)
    end
    return val
end

function A:set_glass_refract(v, silent)
    local val = clamp(v, 0.0, 1.8)
    self.state.refract_str = val
    self:save_ui_prefs()
    if not silent then
        self:_notify("sparkles", "光学折射强度", string.format("%.2f", val), val / 1.8)
    end
    return val
end

function A:set_glass_opacity(v, silent)
    local val = clamp(v, 0.15, 1.0)
    self.state.glass_opacity = val
    self:save_ui_prefs()
    if not silent then
        self:_notify("sparkles", "玻璃不透明度", string.format("%d%%", math.floor(val * 100 + 0.5)), (val - 0.15) / 0.85)
    end
    return val
end

function A:apply_typography()
    local font = norm_ui_font(self.state.ui_font)
    local sz = norm_ui_font_size(self.state.ui_font_size)
    local cs = norm_ui_charset(self.state.ui_charset)
    self.state.ui_font = font
    self.state.ui_font_size = sz
    self.state.ui_charset = cs
    if type(theme) == "table" and type(theme.apply_typography) == "function" then
        pcall(theme.apply_typography, font, sz, cs)
    end
    local target_font = (font ~= "" and font) or "HarmonyOS Sans SC"
    local target_size = math.floor(26 * (sz / 14.0) + 0.5)
    local cur_font = nil
    local ok_f, vf = pcall(mp.get_property, "osd-font")
    if ok_f then
        cur_font = vf
    end
    if type(cur_font) ~= "string" or cur_font ~= target_font then
        pcall(mp.set_property, "osd-font", target_font)
    end
    local cur_size = nil
    local ok_s, vs = pcall(mp.get_property_number, "osd-font-size")
    if ok_s then
        cur_size = tonumber(vs)
    end
    if cur_size == nil or math.abs(cur_size - target_size) > 0.001 then
        pcall(mp.set_property_number, "osd-font-size", target_size)
    end
end

function A:set_ui_font(font, silent)
    self.state.ui_font = norm_ui_font(font)
    self:apply_typography()
    self:save_ui_prefs()
    if not silent then
        self:_notify("sparkles", "界面字体", self.state.ui_font ~= "" and self.state.ui_font or "默认（内置字体）", nil)
    end
    return self.state.ui_font
end

function A:set_ui_font_size(sz, silent)
    self.state.ui_font_size = norm_ui_font_size(sz)
    self:apply_typography()
    self:save_ui_prefs()
    if not silent then
        self:_notify("sparkles", "界面字号", tostring(self.state.ui_font_size) .. " px", (self.state.ui_font_size - 10) / 18)
    end
    return self.state.ui_font_size
end

function A:set_ui_charset(cs, silent)
    self.state.ui_charset = norm_ui_charset(cs)
    self:apply_typography()
    self:save_ui_prefs()
    if not silent then
        self:_notify("sparkles", "界面字符集", tostring(self.state.ui_charset), nil)
    end
    return self.state.ui_charset
end

function A:set_perf_mode(mode, silent)
    local m = norm_perf_mode(mode)
    self.state.perf_mode = m
    self:save_ui_prefs()
    if type(self.on_perf_mode_change) == "function" then
        pcall(self.on_perf_mode_change, m)
    end
    if not silent then
        local label = "自动（优先极致 120Hz）"
        if m == "high" then
            label = "极致流畅 (120Hz)"
        elseif m == "balanced" then
            label = "均衡节能 (60Hz)"
        elseif m == "lite" then
            label = "省电流畅 (30Hz)"
        end
        self:_notify("speed", "界面性能档位", label, nil)
    end
    return m
end

function A:ui_prefs_path()
    return join(join(config_dir(), "watch_later"), "lg_ui_prefs.json")
end

local function read_prefs_object(path)
    if not path then
        return nil, false
    end
    local f = io.open(path, "rb")
    if not f then
        return nil, false
    end
    local raw = f:read("*a")
    f:close()
    if type(raw) ~= "string" then
        return nil, true
    end
    if raw:sub(1, 3) == "\239\187\191" then
        raw = raw:sub(4)
    end
    local trimmed = raw:match("^%s*(.-)%s*$") or ""
    if trimmed == "" or trimmed:sub(1, 1) ~= "{" then
        return nil, true
    end
    local ok, data = pcall(utils.parse_json, trimmed)
    if ok and type(data) == "table" and #data == 0 then
        return data, true
    end
    return nil, true
end

local function backup_corrupt_file(path)
    if type(path) ~= "string" or path == "" then
        return false
    end
    local dst = path .. ".corrupt.bak"
    os.remove(dst)
    if os.rename(path, dst) then
        return true
    end
    local src_f = io.open(path, "rb")
    if not src_f then
        return false
    end
    local raw = src_f:read("*a")
    src_f:close()
    if type(raw) ~= "string" then
        return false
    end
    local dst_f = io.open(dst, "wb")
    if not dst_f then
        return false
    end
    local wrote = dst_f:write(raw)
    local closed = dst_f:close()
    return wrote ~= nil and wrote ~= false and closed ~= false
end

--- Atomic file write: write `path.tmp`, verify write+close, move any existing
--- `path` aside as `path.bak`, then rename the temp file into place (restoring
--- the backup if the final rename fails).
local function atomic_write_file(path, text)
    if type(path) ~= "string" or path == "" or type(text) ~= "string" then
        return false
    end
    local dir = dirname(path)
    if dir then
        ensure_dir(dir)
    end
    local tmp = path .. ".tmp"
    local f = io.open(tmp, "wb")
    if not f then
        return false
    end
    local wrote = f:write(text)
    local closed = f:close()
    if wrote == nil or wrote == false or closed == false then
        os.remove(tmp)
        return false
    end

    local bak = path .. ".bak"
    local had_existing = false
    local probe = io.open(path, "rb")
    if probe then
        probe:close()
        had_existing = true
        os.remove(bak)
        if not os.rename(path, bak) then
            had_existing = false
        end
    end

    if not os.rename(tmp, path) then
        if had_existing then
            os.rename(bak, path)
        end
        os.remove(tmp)
        return false
    end
    return true
end

function A:load_ui_prefs()
    -- feature defaults also apply when the prefs file is absent or invalid
    self.state.recent_history = true
    self.state.screenshot_conflict = "rename"
    self.state.preserve_aspect = true
    self.state.stretch_mode = false
    local path = self:ui_prefs_path()
    if not path then
        self:apply_typography()
        return
    end
    local data = read_prefs_object(path)
    if type(data) ~= "table" then
        self:apply_typography()
        return
    end
    if tonumber(data.blur_str) then
        self.state.blur_str = clamp(data.blur_str, 0.0, 1.8)
    end
    if tonumber(data.refract_str) then
        self.state.refract_str = clamp(data.refract_str, 0.0, 1.8)
    end
    if tonumber(data.glass_opacity) then
        self.state.glass_opacity = clamp(data.glass_opacity, 0.15, 1.0)
    end
    if tonumber(data.ui_autohide_sec) then
        local sec = clamp(data.ui_autohide_sec, 0.5, 10.0)
        self.state.ui_autohide_sec = sec
        pcall(mp.set_property_number, "cursor-autohide", math.floor(sec * 1000 + 0.5))
    end
    if type(data.playlist_auto_load) == "string" then
        local m = data.playlist_auto_load
        if m == "similar" or m == "folder" or m == "single" then
            self.state.playlist_auto_load = m
        end
    end
    if type(data.perf_mode) == "string" then
        self.state.perf_mode = norm_perf_mode(data.perf_mode)
        if type(self.on_perf_mode_change) == "function" then
            pcall(self.on_perf_mode_change, self.state.perf_mode)
        end
    end
    if type(data.ui_font) == "string" then
        self.state.ui_font = norm_ui_font(data.ui_font)
    end
    if tonumber(data.ui_font_size) then
        self.state.ui_font_size = norm_ui_font_size(data.ui_font_size)
    end
    if tonumber(data.ui_charset) then
        self.state.ui_charset = norm_ui_charset(data.ui_charset)
    end
    if type(data.custom_modules) == "table" then
        self.state.custom_modules = norm_custom_modules(data.custom_modules)
    end
    if type(data.floating_panels) == "table" then
        self.state.floating_panels = norm_floating_panels(data.floating_panels)
    end
    self.state.recent_history = parse_toggle_bool(data.recent_history, true)
    if not self.state.recent_history then
        self.state.recent = {}
    end
    self.state.screenshot_conflict = norm_screenshot_conflict(data.screenshot_conflict) or "rename"
    local preserve = parse_toggle_bool(data.keepaspect, true)
    self.state.preserve_aspect = preserve
    self.state.stretch_mode = not preserve
    self:apply_typography()
end

function A:save_ui_prefs()
    local path = self:ui_prefs_path()
    if not path then return false end
    local dir = dirname(path)
    if dir then ensure_dir(dir) end

    -- Read-modify-write: start from the existing object so unknown top-level
    -- fields and the audio sub-object owned by audio_engine survive every UI
    -- preference save. Missing/invalid state values preserve a valid on-disk
    -- value before falling back to the historical defaults.
    local existing, exists = read_prefs_object(path)
    if exists and type(existing) ~= "table" then
        backup_corrupt_file(path)
        existing = nil
        if mp and mp.msg then
            mp.msg.warn("media_actions: backed up invalid lg_ui_prefs.json to .corrupt.bak")
        end
    end
    local data = existing or {}

    local blur = n(self.state.blur_str, nil)
    if blur == nil then blur = n(data.blur_str, 1.0) end
    data.blur_str = clamp(blur, 0.0, 1.8)

    local refract = n(self.state.refract_str, nil)
    if refract == nil then refract = n(data.refract_str, 1.0) end
    data.refract_str = clamp(refract, 0.0, 1.8)

    local opacity = n(self.state.glass_opacity, nil)
    if opacity == nil then opacity = n(data.glass_opacity, 0.85) end
    data.glass_opacity = clamp(opacity, 0.15, 1.0)

    local autohide = n(self.state.ui_autohide_sec, nil)
    if autohide == nil then autohide = n(data.ui_autohide_sec, 1.8) end
    data.ui_autohide_sec = clamp(autohide, 0.5, 10.0)

    local pal = self.state.playlist_auto_load
    if pal ~= "similar" and pal ~= "folder" and pal ~= "single" then
        pal = data.playlist_auto_load
    end
    if pal ~= "similar" and pal ~= "folder" and pal ~= "single" then
        pal = "similar"
    end
    data.playlist_auto_load = pal

    local pm = self.state.perf_mode
    if type(pm) == "string" then
        local low = pm:lower():match("^%s*(.-)%s*$") or ""
        if low ~= "auto" and low ~= "high" and low ~= "balanced" and low ~= "lite" and low ~= "quality" then
            pm = nil
        end
    else
        pm = nil
    end
    if type(pm) ~= "string" then pm = data.perf_mode end
    if type(pm) ~= "string" then pm = "auto" end
    data.perf_mode = norm_perf_mode(pm)

    local uf = self.state.ui_font
    if type(uf) ~= "string" then uf = data.ui_font end
    if type(uf) ~= "string" then uf = "" end
    data.ui_font = norm_ui_font(uf)

    local ufs = tonumber(self.state.ui_font_size)
    if ufs == nil then ufs = tonumber(data.ui_font_size) end
    if ufs == nil then ufs = 14 end
    data.ui_font_size = norm_ui_font_size(ufs)

    local ucs = tonumber(self.state.ui_charset)
    if ucs == nil then ucs = tonumber(data.ui_charset) end
    if ucs == nil then ucs = 1 end
    data.ui_charset = norm_ui_charset(ucs)

    local cm = self.state.custom_modules
    if type(cm) ~= "table" then cm = data.custom_modules end
    if type(cm) ~= "table" then cm = {} end
    data.custom_modules = norm_custom_modules(cm)

    local fp = self.state.floating_panels
    if type(fp) ~= "table" then fp = data.floating_panels end
    if type(fp) ~= "table" then fp = {} end
    data.floating_panels = norm_floating_panels(fp)

    local recent_history = parse_toggle_bool(self.state.recent_history, nil)
    if recent_history == nil then
        recent_history = parse_toggle_bool(data.recent_history, true)
    end
    data.recent_history = recent_history

    local conflict = norm_screenshot_conflict(self.state.screenshot_conflict)
    if conflict == nil then
        conflict = norm_screenshot_conflict(data.screenshot_conflict)
    end
    data.screenshot_conflict = conflict or "rename"

    local preserve = parse_toggle_bool(self.state.preserve_aspect, nil)
    if preserve == nil then
        if type(self.state.stretch_mode) == "boolean" then
            preserve = not self.state.stretch_mode
        else
            preserve = parse_toggle_bool(data.keepaspect, true)
        end
    end
    data.keepaspect = preserve

    local ok, payload = pcall(utils.format_json, data)
    if not ok or type(payload) ~= "string" then
        if mp and mp.msg then
            mp.msg.error("media_actions: format_json failed for lg_ui_prefs.json")
        end
        return false
    end

    return atomic_write_file(path, payload)
end

function A:open_advanced_settings(tab)
    local cfg = config_dir()
    local exe = join(join(cfg, "tools"), "lg-settings.exe")
    if not utils.file_info(exe) then
        self:_notify("tools", "未找到高级设置工具", "缺少 tools\\lg-settings.exe")
        return false
    end
    local pipe = mp.get_property("input-ipc-server") or self.state.ipc_pipe or ""
    local root = dirname(cfg) or cfg
    local ico = join(join(root, "installer"), "mpv-icon.ico")
    local args = {
        exe,
        "--config-dir", cfg,
        "--tab", tostring(tab or "video"),
    }
    -- The settings window watches the player PID and closes itself when the
    -- player exits (including a crash or the topbar Close button).
    local player_pid = tonumber(mp.get_property_number("pid"))
    if player_pid and player_pid > 0 then
        args[#args + 1] = "--parent-pid"
        args[#args + 1] = tostring(math.floor(player_pid + 0.5))
    end
    if pipe ~= "" then
        args[#args + 1] = "--pipe"
        args[#args + 1] = pipe
    end
    if utils.file_info(ico) then
        args[#args + 1] = "--icon"
        args[#args + 1] = ico
    end
    local ok, handle = pcall(mp.command_native_async, {
        name = "subprocess",
        playback_only = false,
        detach = true,
        args = args,
    }, function() end)
    if not ok or handle == nil then
        self:_notify("tools", "无法打开高级设置窗口", "启动失败")
        return false
    end
    self:_notify("tools", "已打开高级设置窗口", nil, nil, 1.2)
    return true
end

-- ---------------------------------------------------------------- ab loop

function A:toggle_ab_loop()
    if not self.state.has_media then
        return false
    end
    if self.state.is_live and not self.state.seekable then
        self:_notify("ab_loop", "直播流不支持 A-B 循环", nil)
        return false
    end

    local function unset(v)
        return v == nil or v == "no" or v == ""
    end

    local a = mp.get_property("ab-loop-a")
    local b = mp.get_property("ab-loop-b")
    local pos = n(mp.get_property_number("time-pos"), 0)

    if unset(a) then
        mp.set_property_number("ab-loop-a", pos)
        self.state.ab_a = pos
        self:_notify("ab_loop", "A-B 循环", "已设置 A 点 " .. mmss(pos))
    elseif unset(b) then
        local a_num = n(a, 0)
        if pos <= a_num + 0.05 then
            self:_notify("ab_loop", "A-B 循环", "B 点需晚于 A 点")
            return false
        end
        mp.set_property_number("ab-loop-b", pos)
        self.state.ab_b = pos
        mp.commandv("seek", tostring(a_num), "absolute")
        self:_notify("ab_loop", "A-B 循环已启用", mmss(a_num) .. " → " .. mmss(pos))
    else
        mp.set_property("ab-loop-a", "no")
        mp.set_property("ab-loop-b", "no")
        self.state.ab_a = nil
        self.state.ab_b = nil
        self:_notify("ab_loop", "A-B 循环已关闭", nil)
    end

    return true
end

function A:clear_ab_loop()
    mp.set_property("ab-loop-a", "no")
    mp.set_property("ab-loop-b", "no")
    self.state.ab_a = nil
    self.state.ab_b = nil
    self:_notify("ab_loop", "A-B 循环已清除", nil)
    return true
end

-- ---------------------------------------------------------------- screenshot / gif / viz

local shot_seq = 0
local shot_pid = nil

local function next_shot_id()
    shot_seq = shot_seq + 1
    if shot_pid == nil then
        local pid = nil
        if type(utils.getpid) == "function" then
            local ok, v = pcall(utils.getpid)
            if ok then pid = v end
        end
        shot_pid = pid or 0
    end
    return tostring(shot_pid) .. "-" .. tostring(os.time()) .. "-" .. tostring(shot_seq)
end

local function set_string_property_exact(name, value)
    local ok, res = pcall(mp.set_property, name, value)
    if not ok or res == false then
        return false
    end
    return mp.get_property(name) == value
end

local function restore_string_property(name, value)
    for _ = 1, 3 do
        if set_string_property_exact(name, value) then
            return true
        end
    end
    return false
end

local function resolve_screenshot_dir(raw)
    if type(raw) ~= "string" then
        return nil
    end
    local cwd = nil
    if type(utils.getcwd) == "function" then
        local ok, v = pcall(utils.getcwd)
        if ok and type(v) == "string" and v ~= "" then cwd = v end
    end
    if raw == "" then
        return cwd or os.getenv("CD") or "."
    end
    local p = expand(raw)
    if not p or p == "" then p = raw end
    if p:find("~~", 1, true) then
        return nil
    end
    if p:match("^%a:") or p:match("^[/\\]") then
        return p
    end
    if cwd then return join(cwd, p) end
    return p
end

local function new_stage_dir()
    local temp = os.getenv("TEMP") or os.getenv("TMP") or "."
    temp = temp:gsub("[/\\]+$", "")
    if temp == "" then temp = "." end
    for _ = 1, 32 do
        local cand = join(temp, "lg-shot-" .. next_shot_id())
        if not utils.file_info(cand) and ensure_dir(cand) then
            return cand
        end
    end
    return nil
end

local function cleanup_stage(stage)
    if type(stage) ~= "string" or stage == "" then
        return
    end
    local entries = utils.readdir(stage) or {}
    for _, name in ipairs(entries) do
        pcall(os.remove, join(stage, name))
    end
    if utils.file_info(stage) then
        pcall(mp.command_native, {
            name = "subprocess",
            playback_only = false,
            capture_stdout = true,
            capture_stderr = true,
            args = { "cmd", "/c", "rmdir", "/s", "/q", stage },
        })
    end
    if utils.file_info(stage) and mp and mp.msg then
        mp.msg.warn("media_actions: screenshot staging cleanup failed")
    end
end

local function is_under_stage(stage, path)
    local function norm(p)
        return (tostring(p):gsub("\\", "/"):gsub("/+", "/"):gsub("/%.$", "")):lower()
    end
    local prefix = norm(stage) .. "/"
    local p = norm(path)
    return p:sub(1, #prefix) == prefix
end

local function copy_stream(src, dst)
    local fin = io.open(src, "rb")
    if not fin then return false end
    local fout = io.open(dst, "wb")
    if not fout then
        fin:close()
        return false
    end
    local ok = true
    while true do
        local chunk = fin:read(65536)
        if not chunk then break end
        if not fout:write(chunk) then
            ok = false
            break
        end
    end
    fin:close()
    local closed, cerr = fout:close()
    if not ok or not closed then
        pcall(os.remove, dst)
        return false, cerr
    end
    local si = utils.file_info(src)
    local di = utils.file_info(dst)
    if not si or not di or di.is_dir or si.is_dir or di.size ~= si.size then
        pcall(os.remove, dst)
        return false
    end
    return true
end

local function unique_sibling(dir, suffix)
    for _ = 1, 32 do
        local cand = join(dir, ".lg-shot-" .. next_shot_id() .. suffix)
        if not utils.file_info(cand) then
            return cand
        end
    end
    return nil
end

--- Place a staged screenshot at dst. Copying next to dst first keeps the
--- cross-volume TEMP -> screenshot-directory move atomic for readers, and the
--- old file is kept as a same-directory backup until the replacement lands.
local function place_staged_file(staged, dst, replace)
    local existing = utils.file_info(dst)
    if existing then
        if existing.is_dir or not replace then
            return false, existing.is_dir and "target-is-directory" or "exists"
        end
    end
    local dir = dirname(dst)
    if not dir or not ensure_dir(dir) then
        return false, "target-dir"
    end
    local part = unique_sibling(dir, ".part")
    if not part then return false, "temp-name" end
    local okcopy, copyerr = copy_stream(staged, part)
    if not okcopy then
        pcall(os.remove, part)
        return false, copyerr or "copy"
    end
    if existing then
        local backup = unique_sibling(dir, ".bak")
        if not backup then
            pcall(os.remove, part)
            return false, "temp-name"
        end
        local okbackup, backuperr = os.rename(dst, backup)
        if not okbackup or not utils.file_info(backup) then
            pcall(os.remove, part)
            return false, backuperr or "backup"
        end
        local okmove, moveerr = os.rename(part, dst)
        if not okmove then
            pcall(os.rename, backup, dst)
            pcall(os.remove, part)
            return false, moveerr or "replace"
        end
        local okclean = os.remove(backup)
        if not okclean and mp and mp.msg then
            mp.msg.warn("media_actions: screenshot backup cleanup failed")
        end
        return true
    end
    local okmove, moveerr = os.rename(part, dst)
    if not okmove then
        pcall(os.remove, part)
        return false, moveerr or "rename"
    end
    return true
end

local function call_native_screenshot(flag)
    local ok, res = pcall(mp.command_native, { "screenshot", flag })
    if not ok then
        return nil, res
    end
    if type(res) == "table" and type(res.filename) == "string" and res.filename ~= "" then
        return res.filename
    end
    if type(res) == "string" and res ~= "" then
        return res
    end
    return nil, nil
end

local function template_has_number(tmpl)
    if type(tmpl) ~= "string" or tmpl == "" then return false end
    -- Ignore escaped literal percents before looking for `%n` / `%02n`.
    local plain = tmpl:gsub("%%%%", "")
    return plain:match("%%[%-%+%#0-9%.]*n") ~= nil
end

function A:_screenshot_staged(flag, policy)
    local raw_dir = mp.get_property("screenshot-directory")
    if type(raw_dir) ~= "string" then
        self:_notify("camera", "截图失败", "未读取到截图目录")
        return nil
    end
    local real_dir = resolve_screenshot_dir(raw_dir)
    if not real_dir or not ensure_dir(real_dir) then
        self:_notify("camera", "截图失败", "截图目录不可用")
        return nil
    end
    local stage = new_stage_dir()
    if not stage then
        self:_notify("camera", "截图失败", "临时目录不可用")
        return nil
    end
    if not set_string_property_exact("screenshot-directory", stage) then
        restore_string_property("screenshot-directory", raw_dir)
        cleanup_stage(stage)
        self:_notify("camera", "截图失败", "临时截图目录设置失败")
        return nil
    end

    local staged = call_native_screenshot(flag)
    local restored = restore_string_property("screenshot-directory", raw_dir)
    if not staged then
        cleanup_stage(stage)
        if not restored then
            self:_notify("camera", "截图失败", "截图目录设置恢复失败")
        else
            self:_notify("camera", "截图失败", flag)
        end
        return nil
    end
    if not restored then
        cleanup_stage(stage)
        self:_notify("camera", "截图失败", "截图目录设置恢复失败")
        return nil
    end
    if not is_under_stage(stage, staged) or not utils.file_info(staged) then
        cleanup_stage(stage)
        self:_notify("camera", "截图失败", "临时截图文件无效")
        return nil
    end

    local name = basename(staged)
    local target = join(real_dir, name)
    if policy == "skip" then
        if utils.file_info(target) then
            cleanup_stage(stage)
            self:_notify("camera", "截图已跳过：同名文件已存在", nil)
            return false
        end
        local moved, reason = place_staged_file(staged, target, false)
        cleanup_stage(stage)
        if not moved then
            if reason == "exists" then
                self:_notify("camera", "截图已跳过：同名文件已存在", nil)
            else
                self:_notify("camera", "截图失败", "写入截图目录失败")
            end
            return false
        end
        self:_notify("camera", "截图已保存", basename(target))
        return target
    end

    local moved, reason = place_staged_file(staged, target, true)
    cleanup_stage(stage)
    if not moved then
        self:_notify("camera", "截图失败", reason == "target-is-directory" and "同名路径是目录" or "写入截图目录失败")
        return nil
    end
    self:_notify("camera", "截图已保存", basename(target))
    return target
end

function A:screenshot(mode)
    local flag = "video"
    if mode == "window" then
        flag = "window"
    end

    local policy = norm_screenshot_conflict(self.state.screenshot_conflict) or "rename"
    if policy == "skip" or policy == "overwrite" then
        return self:_screenshot_staged(flag, policy)
    end

    -- rename: native mpv already picks the next %n name and never overwrites.
    local path, err = call_native_screenshot(flag)
    if path then
        self:_notify("camera", "截图已保存", basename(path))
        return path
    end

    -- A fixed template makes native mpv fail on an existing target. Retry with
    -- the same template plus a numbered suffix, then restore it on every path.
    local tmpl = mp.get_property("screenshot-template")
    if type(tmpl) == "string" and tmpl ~= "" and not template_has_number(tmpl) then
        local numbered = tmpl .. "_%02n"
        if set_string_property_exact("screenshot-template", numbered) then
            local retry_path, retry_err = call_native_screenshot(flag)
            local restored = restore_string_property("screenshot-template", tmpl)
            if retry_path then
                self:_notify("camera", "截图已保存", basename(retry_path))
                if not restored then
                    self:_notify("camera", "截图模板恢复失败", basename(retry_path))
                end
                return retry_path
            end
            if not restored then
                self:_notify("camera", "截图失败", "截图模板恢复失败")
                return nil
            end
            self:_notify("camera", "截图失败", tostring(retry_err or flag))
            return nil
        end
        restore_string_property("screenshot-template", tmpl)
    end
    self:_notify("camera", "截图失败", tostring(err or flag))
    return nil
end

function A:toggle_gif_record()
    local st = self.state
    local media_path = mp.get_property("path")
    if st.gif_recording == true and st.gif_path ~= media_path then
        st.gif_recording = false
        st.gif_start = nil
        st.gif_path = nil
    end

    if not st.gif_recording then
        local pos = n(mp.get_property_number("time-pos"), nil)
        if pos == nil then
            self:_notify("gif", "无法录制 GIF", "当前没有可用的媒体")
            return false
        end

        st.gif_start = pos
        st.gif_path = media_path
        st.gif_recording = true
        self:_notify("gif", "GIF 录制中", "再次点击结束（最长 15 秒）", 0)
        return true
    end

    st.gif_recording = false
    st.gif_path = nil
    local start = n(st.gif_start, 0)
    st.gif_start = nil

    local now = n(mp.get_property_number("time-pos"), start)
    local dur = now - start
    if dur < 0.3 then
        dur = 1.0
    end
    if dur > 15 then
        dur = 15
    end

    local media = mp.get_property("path")
    if is_virtual(media) then
        self:_notify("gif", "无法导出 GIF", "当前是虚拟流")
        return false
    end

    local shot_dir = expand("~~/screenshots") or "."
    ensure_dir(shot_dir)

    local stamp = os.date("%Y%m%d_%H%M%S")
    local out = join(shot_dir, "clip_" .. stamp .. ".gif")

    local args = {
        self:_mpv(),
        "--no-config",
        "--no-audio",
        "--no-sub",
        "--no-osc",
        "--no-terminal",
        "--msg-level=all=no",
        "--start=" .. tostring(start),
        "--end=" .. tostring(start + dur),
        "--of=gif",
        "--ovc=gif",
        "--vf=fps=15,scale=640:-2:flags=lanczos",
        "--o=" .. out,
        media,
    }

    local ok, handle = pcall(mp.command_native_async, {
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = args,
    }, function(success)
        local size = utils.file_info(out)
        if success and size and not size.is_dir and size.size > 0 then
            self:_notify("gif", "GIF 已导出", basename(out))
        else
            self:_notify("gif", "GIF 导出失败", basename(out))
        end
    end)
    if not ok or handle == nil then
        self:_notify("gif", "GIF 导出失败", basename(out))
        return false
    end

    self:_notify("gif", "正在导出 GIF", string.format("%.1fs", dur))
    return true
end

local AUDIO_STAGE_GRAPH = "[aid%d]asplit[ao][lgbg];[lgbg]showwaves=s=64x36:r=30:mode=cline:colors=black[vo]"

local function selected_audio_aid(state, tracks)
    for i = 1, #tracks do
        if tracks[i].selected then return tracks[i].id end
    end
    local aid = mp.get_property_number("aid")
    if aid ~= nil then return aid end
    return tracks[1] and tracks[1].id or nil
end

--- Audio-only playback has no real video track. Keep a tiny audio-driven
--- video graph alive so the GPU OUTPUT shader can draw the aurora stage and
--- the glass has real frames to refract. The [ao] branch is a plain asplit
--- passthrough; no DSP is introduced. When spectrum visualisation is turned
--- off we restore this stage graph instead of clearing to a black window.
local function restore_audio_stage_graph(state)
    if state.audio_viz == true or state.idle == true or state.has_media ~= true
        or state.is_audio_only ~= true then
        pcall(mp.set_property, "lavfi-complex", "")
        return false
    end
    local tracks = audio_tracks()
    local aid = selected_audio_aid(state, tracks)
    if aid == nil then
        pcall(mp.set_property, "lavfi-complex", "")
        return false
    end
    local graph = string.format(AUDIO_STAGE_GRAPH, aid)
    if mp.set_property("lavfi-complex", graph) then
        return true
    end
    pcall(mp.set_property, "lavfi-complex", "")
    return false
end

function A:toggle_audio_viz()
    local st = self.state
    local cur = mp.get_property("lavfi-complex") or ""

    if st.audio_viz == true then
        st.audio_viz = false
        restore_audio_stage_graph(st)
        self:_notify("wave", "频谱分析已关闭", nil)
        return false
    end

    local tracks = audio_tracks()
    if #tracks == 0 then
        self:_notify("wave", "无法启用频谱分析", "当前文件没有音频轨")
        return false
    end

    local aid = selected_audio_aid(st, tracks)
    if aid == nil then
        aid = tracks[1].id
    end
    if mp.get_property("aid") == "no" then
        mp.set_property("aid", tostring(aid))
    end

    local graph = string.format(
        "[aid%d]asplit[ao][lgv];[lgv]showspectrum=s=1280x720:mode=combined:slide=scroll:scale=log:color=intensity,format=rgb24[vo]",
        aid
    )

    if not mp.set_property("lavfi-complex", graph) then
        local fallback = string.format("[aid%d]asplit[ao][lgv];[lgv]showspectrum=s=960x540[vo]", aid)
        if not mp.set_property("lavfi-complex", fallback) then
            self:_notify("wave", "无法启用频谱分析", "此构建不支持 lavfi-complex")
            return false
        end
    end

    st.audio_viz = true
    self:_notify("wave", "频谱分析已开启（showspectrum）", "再次触发即可关闭并恢复舞台帧图")
    return true
end

-- ---------------------------------------------------------------- playlist

function A:load_files(paths, append)
    if type(paths) == "string" then
        paths = { paths }
    end
    if type(paths) ~= "table" then
        return false
    end

    local list = {}
    for _, p in ipairs(paths) do
        if type(p) == "string" and p ~= "" then
            list[#list + 1] = p
        end
    end
    if #list == 0 then
        return false
    end

    if self.state.idle == true or self.state.has_media ~= true then
        append = false
    end

    if append then
        for _, p in ipairs(list) do
            mp.commandv("loadfile", p, "append")
        end
    else
        -- Drops the idle virtual aurora stream before the hard replace.
        pcall(mp.commandv, "playlist-clear")
        mp.commandv("loadfile", list[1], "replace")
        for i = 2, #list do
            mp.commandv("loadfile", list[i], "append")
        end
    end

    self.state.playing_virtual = false
    self:_notify("folder", append and "已追加播放" or "开始播放", basename(list[1]))
    return true
end

function A:playlist_prev()
    mp.commandv("playlist-prev")
    self:_notify("prev", "上一个", nil)
    return true
end

function A:playlist_next()
    mp.commandv("playlist-next")
    self:_notify("next", "下一个", nil)
    return true
end

function A:playlist_play(real_index)
    local idx = n(real_index, nil)
    if idx == nil or idx < 0 then
        return false
    end

    local ok = mp.commandv("playlist-play-index", tostring(idx))
    if not ok then
        mp.set_property_number("playlist-pos", idx)
    end
    self:_notify("play", "播放列表", "第 " .. tostring(idx + 1) .. " 项")
    return true
end

function A:playlist_remove(real_index)
    local idx = n(real_index, nil)
    if idx == nil or idx < 0 then
        return false
    end
    mp.commandv("playlist-remove", tostring(idx))
    self:_notify("trash", "已移出播放列表", "第 " .. tostring(idx + 1) .. " 项")
    return true
end

function A:playlist_clear()
    mp.commandv("playlist-clear")
    self:_notify("trash", "播放列表已清空", nil)
    return true
end

function A:cycle_loop_mode()
    local cur = self.state.loop_mode or "off"
    local idx = 1
    for i = 1, #LOOP_ORDER do
        if LOOP_ORDER[i] == cur then
            idx = i
            break
        end
    end

    local nxt = LOOP_ORDER[(idx % #LOOP_ORDER) + 1]
    self.state.loop_mode = nxt

    if nxt == "playlist" then
        mp.set_property("loop-playlist", "inf")
        mp.set_property("loop-file", "no")
        mp.set_property("shuffle", "no")
    elseif nxt == "file" then
        mp.set_property("loop-playlist", "no")
        mp.set_property("loop-file", "inf")
        mp.set_property("shuffle", "no")
    elseif nxt == "shuffle" then
        mp.set_property("loop-playlist", "no")
        mp.set_property("loop-file", "no")
        mp.set_property("shuffle", "yes")
    else
        mp.set_property("loop-playlist", "no")
        mp.set_property("loop-file", "no")
        mp.set_property("shuffle", "no")
    end

    local label = ({
        off = "不循环",
        playlist = "列表循环",
        file = "单曲循环",
        shuffle = "随机播放",
    })[nxt]

    local loop_icon = ({
        off = "loop_off",
        playlist = "loop_all",
        file = "loop_one",
        shuffle = "shuffle",
    })[nxt] or "loop_all"

    self:_notify(loop_icon, "循环模式", label or nxt)
    return nxt
end

-- ---------------------------------------------------------------- window

function A:toggle_fullscreen()
    mp.commandv("cycle", "fullscreen")
    local fs = mp.get_property_native("fullscreen") == true
    self:_notify(fs and "fullscreen" or "fullscreen_exit", fs and "全屏模式" or "窗口模式", nil)
    return fs
end

function A:toggle_ontop()
    mp.commandv("cycle", "ontop")
    local on = mp.get_property_native("ontop") == true
    self:_notify(on and "pin_filled" or "pin", on and "窗口置顶" or "取消置顶", nil)
    return on
end

function A:toggle_maximize()
    mp.commandv("cycle", "window-maximized")
    local mx = mp.get_property_native("window-maximized") == true
    self:_notify(mx and "maximize" or "restore", mx and "最大化" or "还原窗口", nil)
    return mx
end

function A:minimize()
    mp.set_property("window-minimized", "yes")
    return true
end

function A:toggle_mini_mode()
    local st = self.state

    if st.mini_mode then
        local prev = st._mini_prev or {}
        mp.set_property("window-minimized", "no")
        if prev.width and prev.height then
            mp.set_property("geometry", tostring(prev.width) .. "x" .. tostring(prev.height))
        elseif prev.geometry then
            mp.set_property("geometry", prev.geometry)
        end
        if prev.ontop ~= nil then
            mp.set_property("ontop", prev.ontop and "yes" or "no")
        end
        if prev.fullscreen ~= nil then
            mp.set_property("fullscreen", prev.fullscreen and "yes" or "no")
        end
        st.mini_mode = false
        st._mini_prev = nil
        self:_notify("mini", "已退出迷你模式", nil)
        return false
    end

    st._mini_prev = {
        geometry = mp.get_property("geometry"),
        width = mp.get_property_number("window-width"),
        height = mp.get_property_number("window-height"),
        ontop = mp.get_property_native("ontop"),
        fullscreen = mp.get_property_native("fullscreen"),
    }

    mp.set_property("fullscreen", "no")
    mp.set_property("geometry", "480x270")
    mp.set_property("ontop", "yes")
    mp.set_property("window-minimized", "no")

    st.mini_mode = true
    self:_notify("mini", "迷你模式", "480 × 270 悬浮窗口")
    return true
end

function A:quit()
    if self.state.gif_recording then
        self.state.gif_recording = false
        self.state.gif_start = nil
        self.state.gif_path = nil
    end
    if type(self.on_before_quit) == "function" then
        pcall(self.on_before_quit)
    end
    if type(self.before_quit) == "function" then
        pcall(self.before_quit)
    end
    pcall(function()
        mp.set_property("lavfi-complex", "")
    end)
    mp.commandv("quit", "0")
    return true
end

-- ---------------------------------------------------------------- recent history

function A:recent_path()
    local cfg = tostring(config_dir() or "")
    local base = cfg:gsub("[/\\]+$", ""):gsub("[/\\]%.$", "")
    -- Portable layout: <root>\portable_config -> history lives beside mpv.exe.
    -- Other layouts (e.g. %APPDATA%\mpv) keep the cache inside their config dir.
    if base ~= "" and basename(base):lower() == "portable_config" then
        local parent = dirname(base)
        if parent and parent ~= "" then
            return join(parent, RECENT_FILE)
        end
        if base:lower() == "portable_config" then
            return RECENT_FILE
        end
    end
    if base == "" then base = "." end
    return join(base, RECENT_FILE)
end

function A:legacy_recent_path()
    return join(join(config_dir(), "watch_later"), RECENT_FILE)
end

local function decode_recent(raw)
    if type(raw) ~= "string" then return nil end
    if raw:sub(1, 3) == "\239\187\191" then
        raw = raw:sub(4)
    end
    local ok, parsed = pcall(utils.parse_json, raw)
    if not ok or type(parsed) ~= "table" then
        return nil
    end
    local list = {}
    for i = 1, #parsed do
        local e = parsed[i]
        if type(e) == "table" and type(e.path) == "string" and e.path ~= "" then
            local is_stream = e.path:match("^%a[%w+.-]*://") ~= nil
            local title = is_stream and tostring(e.title or basename(e.path)) or basename(e.path)
            list[#list + 1] = {
                path = e.path,
                title = title,
                pos = n(e.pos, 0),
                dur = n(e.dur, 0),
                ts = math.floor(n(e.ts, 0)),
            }
        end
    end
    return list
end

local function read_recent_file(path)
    local f = io.open(path, "rb")
    if not f then
        return nil, false
    end
    local raw = f:read("*a")
    f:close()
    return decode_recent(raw), true
end

local function write_recent_file(path, list)
    return atomic_write_file(path, encode_recent(list))
end

function A:load_recent()
    if self.state.recent_history == false then
        self.state.recent = {}
        return {}
    end

    local path = self:recent_path()
    local list = {}
    local root_list, root_exists = read_recent_file(path)
    if root_exists then
        if type(root_list) ~= "table" then
            backup_corrupt_file(path)
            root_list = nil
        end
        list = root_list or {}
    else
        local legacy = self:legacy_recent_path()
        if legacy ~= path then
            local old_list, old_exists = read_recent_file(legacy)
            if old_exists and type(old_list) == "table" then
                list = old_list
                -- One-time seed of the root cache; the legacy file is kept.
                write_recent_file(path, list)
            end
        end
    end

    self.state.recent = list
    return list
end

--- `opts.clear` (or a boolean second arg) is the explicit user clear path;
--- it is the only write allowed while recent-history recording is disabled.
function A:save_recent(list, opts)
    local explicit_clear = opts == true or (type(opts) == "table" and opts.clear == true)
    if self.state.recent_history == false then
        if not explicit_clear then
            return false
        end
        list = {}
    elseif explicit_clear then
        list = {}
    elseif type(list) ~= "table" then
        list = self.state.recent or {}
    end

    while #list > RECENT_MAX do
        table.remove(list)
    end
    self.state.recent = list

    local path = self:recent_path()
    if not path then
        return false
    end

    return write_recent_file(path, list)
end

function A:record_current_recent()
    if self.state.recent_history == false then
        return false
    end
    local path = mp.get_property("path")
    if is_virtual(path) then
        return false
    end

    local live = (self.state.is_live == true)
    local web_url = self.state.web_url
    local use_web = false
    if type(web_url) == "string" and web_url ~= "" and type(path) == "string" then
        local lower = path:lower()
        if lower:find("googlevideo.com", 1, true)
            or lower:find("bilivideo.com", 1, true) then
            use_web = true
        end
    end

    local record_path = use_web and web_url or path
    local pos = n(mp.get_property_number("time-pos"), 0)
    if use_web and live then
        pos = 0
    end

    local list = self:load_recent()

    local is_stream = use_web or (type(record_path) == "string" and record_path:match("^%a[%w+.-]*://") ~= nil)
    local title = is_stream and tostring(mp.get_property("media-title") or basename(record_path)) or basename(record_path)
    local entry = {
        path = record_path,
        title = title,
        pos = pos,
        dur = n(mp.get_property_number("duration"), 0),
        ts = os.time(),
    }

    local deduped = { entry }
    for i = 1, #list do
        if list[i].path ~= entry.path then
            deduped[#deduped + 1] = list[i]
        end
    end

    while #deduped > RECENT_MAX do
        table.remove(deduped)
    end

    return self:save_recent(deduped)
end

function A:clear_recent()
    self.state.recent = {}
    return self:save_recent({}, { clear = true })
end

return M
