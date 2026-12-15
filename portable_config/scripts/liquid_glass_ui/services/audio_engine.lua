--[[
    liquid_glass_ui / services / audio_engine.lua

    Audio core for LiquidGlass-MPV:
      * validated, read-modify-merge persistent preferences
      * device enumeration + WASAPI exclusive handshake / bounded shared fallback
      * Hi-Fi bit-perfect snapshot, bypass and restore
      * SoXR / rate / output format / ReplayGain mapping
      * ordered @lg_eq -> @lg_crossfeed -> @lg_limiter filter chain
      * telemetry, EQ presets/.feq import, script command test entry

    Lua 5.1 / LuaJIT compatible. No goto, //, or bitwise operators.
]]

local mp = require("mp")
local utils = require("mp.utils")

local ok_presets, presets = pcall(require, "services.audio_presets")
if not ok_presets or type(presets) ~= "table" then
    presets = require("audio_presets")
end

local M = {}
local E = {}
E.__index = E

local VERSION = 1
M.VERSION = VERSION
M.FREQ_HZ = presets.FREQ_HZ

local FREQ_HZ = presets.FREQ_HZ
local RATE_LIST = { 44100, 48000, 88200, 96000, 192000 }
local RATE_ALLOWED = { [0] = true, [44100] = true, [48000] = true, [88200] = true, [96000] = true, [192000] = true }
local RATE_LABEL = {
    [0] = "不指定", [44100] = "44.1k", [48000] = "48k", [88200] = "88.2k", [96000] = "96k", [192000] = "192k",
}
local RATE_ORDER = { 44100, 48000, 88200, 96000, 192000 }

local CHANNEL_LABEL = { auto = "自动（安全）", stereo = "立体声", native = "不限制布局" }
local CHANNEL_PROP = { auto = "auto-safe", stereo = "stereo", native = "auto" }
local RESAMPLE_LABEL = {
    native = "自动（默认）",
    soxr_hq = "SoXR HQ",
    soxr_vhq_lp = "SoXR VHQ·LP",
    soxr_vhq_mp = "SoXR VHQ·MP",
}
local RESAMPLE_PROP = {
    native = "",
    soxr_hq = "resampler=soxr,precision=20,cheby=0,phase_shift=10,cutoff=0.95",
    soxr_vhq_lp = "resampler=soxr,precision=28,cheby=0,phase_shift=10,cutoff=0.97",
    soxr_vhq_mp = "resampler=soxr,precision=28,cheby=0,phase_shift=0,cutoff=0.97",
}
local FORMAT_LABEL = { auto = "跟随源格式", ["24bit"] = "24-bit", float32 = "32-bit float" }
local RG_LABEL = { ["no"] = "关闭", track = "音轨", album = "专辑" }
local RG_ALLOWED = { ["no"] = true, track = true, album = true }
local SPDIF_LIST = "ac3,eac3,dts,dts-hd,truehd"
local QUICK_PRESETS = { "Flat", "Classic V", "Clear", "Soft Bass", "Air" }

local FILTER_LABELS = { "lg_eq", "lg_crossfeed", "lg_limiter" }
local TRIAL_TIMEOUT = 2.5
local TRIAL_SETTLE = 0.35
local EQ_DEBOUNCE = 0.07

-- mpv audio-params.format uses these concrete AO formats. Planar source
-- formats map to the same precision non-planar format.
local SOURCE_FORMAT_MAP = {
    u8 = "u8", u8p = "u8",
    s16 = "s16", s16p = "s16",
    s32 = "s32", s32p = "s32",
    s64 = "s64", s64p = "s64",
    float = "float", floatp = "float",
    double = "double", doublep = "double",
}
local FORMAT_BITS = {
    u8 = 8, u8p = 8,
    s16 = 16, s16p = 16,
    s32 = 32, s32p = 32,
    s64 = 64, s64p = 64,
    float = 32, floatp = 32,
    double = 64, doublep = 64,
}

-- ---------------------------------------------------------------- utilities

local function num(v, def)
    local n = tonumber(v)
    if n == nil or n ~= n or n == math.huge or n == -math.huge then
        return def
    end
    return n
end

local function clamp(v, lo, hi)
    v = num(v, lo)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function round(v, decimals)
    local p = 10 ^ (decimals or 0)
    return math.floor(v * p + 0.5 + 1e-9) / p
end

local function snap_half(v)
    return round(clamp(v, -20, 20) * 2, 0) / 2
end

local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function strip_bom(s)
    if type(s) == "string" and s:sub(1, 3) == "\239\187\191" then
        return s:sub(4)
    end
    return s
end

local function deep_copy(v)
    if type(v) ~= "table" then
        return v
    end
    local out = {}
    for k, val in pairs(v) do
        out[k] = deep_copy(val)
    end
    return out
end

local function copy_array(a)
    local out = {}
    if type(a) == "table" then
        for i = 1, #a do
            out[i] = a[i]
        end
    end
    return out
end

local function parse_bool(v)
    if type(v) == "boolean" then return v end
    if type(v) == "number" then
        if v == 1 then return true end
        if v == 0 then return false end
        return nil
    end
    if type(v) == "string" then
        local s = string.lower(trim(v))
        if s == "on" or s == "yes" or s == "true" or s == "1" then return true end
        if s == "off" or s == "no" or s == "false" or s == "0" then return false end
    end
    return nil
end

local function bool_value(v, default)
    local b = parse_bool(v)
    if b == nil then return default end
    return b
end

local function basename(path)
    if type(path) ~= "string" then return "" end
    local p = path:gsub("[/\\]+$", "")
    return p:match("([^/\\]+)$") or p
end

local function join(a, b)
    if not a or a == "" then return b end
    a = a:gsub("[/\\]+$", "")
    return a .. "\\" .. b
end

local function ensure_dir(dir)
    if not dir or dir == "" then return false end
    local win_dir = dir:gsub("/", "\\")
    local info = utils.file_info(win_dir)
    if info and info.is_dir then return true end
    pcall(function()
        mp.command_native({
            name = "subprocess",
            playback_only = false,
            capture_stdout = true,
            capture_stderr = true,
            args = { "cmd", "/c", "mkdir", "\"" .. win_dir .. "\"" },
        })
    end)
    info = utils.file_info(win_dir)
    return info ~= nil and info.is_dir == true
end

local function locate_config_dir()
    local ok, d = pcall(mp.command_native, { "expand-path", "~~/" })
    if ok and type(d) == "string" and d ~= "" and not d:find("~~", 1, true) then
        return (d:gsub("[/\\]+$", ""))
    end
    local ok2, cfg = pcall(mp.find_config_file, ".")
    if ok2 and type(cfg) == "string" and cfg ~= "" then
        return (cfg:gsub("[/\\]+$", ""))
    end
    local appdata = os.getenv("APPDATA")
    if appdata and appdata ~= "" then
        return join(appdata, "mpv")
    end
    return os.getenv("TEMP") or os.getenv("TMP") or "."
end

local function num_text(v, decimals)
    v = num(v, 0)
    local n = round(v, decimals or 3)
    if math.abs(n - math.floor(n + 0.5)) < 1e-9 then
        return string.format("%d", math.floor(n + 0.5))
    end
    local s = string.format("%." .. tostring(decimals or 3) .. "f", n)
    s = s:gsub("0+$", ""):gsub("%.$", "")
    if s == "-0" then s = "0" end
    return s
end

local function same_gains(a, b)
    for i = 1, #FREQ_HZ do
        if math.abs((tonumber(a and a[i]) or 0) - (tonumber(b and b[i]) or 0)) > 0.001 then
            return false
        end
    end
    return true
end

-- ---------------------------------------------------------------- config

local function default_cfg()
    return {
        version = VERSION,
        device = "auto",
        exclusive = false,
        bitperfect = false,
        spdif = false,
        gapless = true,
        channel_mode = "auto",
        resample_mode = "native",
        target_rate = 0,
        output_format = "auto",
        replaygain = "no",
        replaygain_preamp = 0,
        replaygain_fallback = 0,
        replaygain_clip = true,
        eq_enabled = false,
        eq_preset = "Flat",
        eq_bands = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        eq_band = 1,
        crossfeed_enabled = false,
        crossfeed_strength = 0.4,
        limiter_enabled = false,
        limiter_ceiling_db = -0.5,
        imported_presets = {},
        degraded = false, -- transient runtime downgrade flag, omitted when saved
    }
end

M.defaults = default_cfg

local function sanitize_gains(raw, strict, snap)
    if type(raw) ~= "table" then return nil end
    local out = {}
    for i = 1, #FREQ_HZ do
        local v = num(raw[i], nil)
        if v == nil then
            if strict then return nil end
            v = 0
        end
        if v < -20 or v > 20 then
            if strict then return nil end
            v = clamp(v, -20, 20)
        end
        out[i] = snap and snap_half(v) or v
    end
    return out
end

local function preset_lookup_all(cfg, name)
    if type(name) ~= "string" or name == "" then return nil end
    local b = presets.find(name)
    if b then return b, true end
    local low = string.lower(name)
    for i = 1, #(cfg.imported_presets or {}) do
        local p = cfg.imported_presets[i]
        if type(p) == "table" and type(p.name) == "string" and string.lower(p.name) == low then
            return { name = p.name, gains = copy_array(p.gains), builtin = false }, false
        end
    end
    return nil
end

local function normalize_cfg(raw)
    local d = default_cfg()
    if type(raw) ~= "table" then return d end
    local out = d

    out.device = trim(raw.device)
    if out.device == "" then out.device = "auto" end
    out.exclusive = bool_value(raw.exclusive, d.exclusive)
    out.bitperfect = bool_value(raw.bitperfect, d.bitperfect)
    out.spdif = bool_value(raw.spdif, d.spdif)
    out.gapless = bool_value(raw.gapless, d.gapless)

    local cm = trim(raw.channel_mode)
    if CHANNEL_PROP[cm] then out.channel_mode = cm end
    local rm = trim(raw.resample_mode)
    if RESAMPLE_PROP[rm] then out.resample_mode = rm end
    local rate = num(raw.target_rate, nil)
    if rate ~= nil and RATE_ALLOWED[math.floor(rate + 0.5)] and math.abs(rate - math.floor(rate + 0.5)) < 1e-6 then
        out.target_rate = math.floor(rate + 0.5)
    end
    local of = trim(raw.output_format)
    if FORMAT_LABEL[of] then out.output_format = of end

    local rg = string.lower(trim(raw.replaygain))
    if rg == "off" or rg == "false" then rg = "no" end
    if RG_ALLOWED[rg] then out.replaygain = rg end
    out.replaygain_preamp = round(clamp(num(raw.replaygain_preamp, d.replaygain_preamp), -15, 15), 2)
    out.replaygain_fallback = round(clamp(num(raw.replaygain_fallback, d.replaygain_fallback), -15, 15), 2)
    out.replaygain_clip = bool_value(raw.replaygain_clip, d.replaygain_clip)

    out.eq_enabled = bool_value(raw.eq_enabled, d.eq_enabled)
    out.eq_bands = sanitize_gains(raw.eq_bands, false, true) or copy_array(d.eq_bands)
    local band = num(raw.eq_band, d.eq_band)
    out.eq_band = math.max(1, math.min(#FREQ_HZ, math.floor(band + 0.5)))

    -- Imported presets are validated before resolving the selected preset.
    local imported = {}
    local used = {}
    for i = 1, #presets.BUILTINS do used[string.lower(presets.BUILTINS[i].name)] = true end
    if type(raw.imported_presets) == "table" then
        for i = 1, #raw.imported_presets do
            local p = raw.imported_presets[i]
            if type(p) == "table" then
                local nm = trim(p.name)
                local g = sanitize_gains(p.gains, true, true)
                if nm ~= "" and g and not used[string.lower(nm)] then
                    used[string.lower(nm)] = true
                    imported[#imported + 1] = { name = nm, gains = g }
                end
            end
        end
    end
    out.imported_presets = imported

    local requested = trim(raw.eq_preset)
    local found = preset_lookup_all(out, requested)
    if found then
        out.eq_preset = found.name
    else
        -- Preserve an existing custom working curve when the selected name is
        -- missing; show it as an edited Flat curve rather than zeroing it.
        out.eq_preset = "Flat"
    end

    out.crossfeed_enabled = bool_value(raw.crossfeed_enabled, d.crossfeed_enabled)
    out.crossfeed_strength = round(clamp(num(raw.crossfeed_strength, d.crossfeed_strength), 0.05, 0.80), 3)
    out.limiter_enabled = bool_value(raw.limiter_enabled, d.limiter_enabled)
    out.limiter_ceiling_db = round(clamp(num(raw.limiter_ceiling_db, d.limiter_ceiling_db), -6, 0), 2)

    if out.bitperfect then
        out.exclusive = true
    end
    out.degraded = false
    out.version = VERSION
    return out
end

local function serialize_cfg(cfg)
    return {
        version = VERSION,
        device = tostring(cfg.device or "auto"),
        exclusive = cfg.exclusive == true,
        bitperfect = cfg.bitperfect == true,
        spdif = cfg.spdif == true,
        gapless = cfg.gapless ~= false,
        channel_mode = cfg.channel_mode or "auto",
        resample_mode = cfg.resample_mode or "native",
        target_rate = tonumber(cfg.target_rate) or 0,
        output_format = cfg.output_format or "auto",
        replaygain = cfg.replaygain or "no",
        replaygain_preamp = tonumber(cfg.replaygain_preamp) or 0,
        replaygain_fallback = tonumber(cfg.replaygain_fallback) or 0,
        replaygain_clip = cfg.replaygain_clip ~= false,
        eq_enabled = cfg.eq_enabled == true,
        eq_preset = tostring(cfg.eq_preset or "Flat"),
        eq_bands = copy_array(cfg.eq_bands),
        eq_band = tonumber(cfg.eq_band) or 1,
        crossfeed_enabled = cfg.crossfeed_enabled == true,
        crossfeed_strength = tonumber(cfg.crossfeed_strength) or 0.4,
        limiter_enabled = cfg.limiter_enabled == true,
        limiter_ceiling_db = tonumber(cfg.limiter_ceiling_db) or -0.5,
        imported_presets = deep_copy(cfg.imported_presets or {}),
    }
end

-- ---------------------------------------------------------------- status

local function default_status()
    return {
        source = {
            codec = "", codec_name = "", samplerate = 0, bitdepth = 0, bits_known = false,
            channels = 0, layout = "", format = "", bitrate = 0, is_dsd = false,
            spec_text = "", badge_spec = "AUDIO",
        },
        output = {
            ao = "", device = "", device_desc = "", samplerate = 0, format = "", bits = 0,
            channel_count = 0, layout = "", exclusive = false, exclusive_known = false, desc = "",
        },
        devices = {
            { name = "auto", description = "自动选择（系统默认端点）", label = "自动选择（系统默认端点）", active = true },
        },
        presets = {},
        preset = "Flat", preset_index = 1, preset_dirty = false,
        quick_presets = { "Flat", "Classic V", "Clear", "Soft Bass", "Air" },
        imported_count = 0,
        eq_enabled = false, eq_band = 1, eq_freq_hz = 55,
        resample_label = "自动（默认）", rate_label = "不指定", format_label = "跟随源格式",
        rg_label = "关闭", channel_label = "自动（安全）", crossfeed_label = "关", limiter_label = "关",
        dsp_text = "无 DSP 处理",
        path = { source_text = "等待音频解码", dsp_text = "无 DSP 处理", output_text = "输出端点未打开" },
        bitperfect_requested = false, bitperfect_active = false, bitperfect_verified = false,
        bitperfect_degraded = false,
        exclusive_requested = false, exclusive_active = false,
        pending = false, trial_reason = "", downgrade_reason = "", updated_at = 0,
    }
end

M.default_status = default_status

local function ensure_status(state, cfg)
    local init = default_status()
    if type(state.audio_status) ~= "table" then
        state.audio_status = init
        return state.audio_status
    end
    local st = state.audio_status
    for k, v in pairs(init) do
        if st[k] == nil then
            st[k] = v
        end
    end
    -- Source/output/path are always refreshed in place below; keep them tables.
    for _, k in ipairs({ "source", "output", "path" }) do
        if type(st[k]) ~= "table" then st[k] = init[k] end
    end
    if type(st.devices) ~= "table" then st.devices = init.devices end
    if type(st.presets) ~= "table" then st.presets = init.presets end
    if type(st.quick_presets) ~= "table" then st.quick_presets = init.quick_presets end
    return st
end

-- ---------------------------------------------------------------- construction

local function set_result(ok, a, b)
    if not ok then
        return false, tostring(a)
    end
    if a == nil or a == false then
        return false, tostring(b or "operation failed")
    end
    return true, nil
end

function M.new(state, opts)
    local self = setmetatable({}, E)
    self.state = state or {}
    self.opts = opts or {}
    if type(self.state.audio) ~= "table" then
        self.state.audio = default_cfg()
    end
    self.cfg = self.state.audio
    self:_replace_cfg(normalize_cfg(self.cfg))
    self.status = ensure_status(self.state, self.cfg)
    self.prefs_path = self.opts.prefs_path

    self._started = false
    self._log_registered = false
    self._observers_registered = false
    self._trial = nil
    self._trial_gen = 0
    self._tick_timer = nil
    self._eq_timer = nil
    self._eq_token = 0
    self._filter_sig = nil
    self._snapshot = nil
    self._context = "normal"
    self._bp_verified = false
    self.exclusive_before = nil
    self._ao_log = nil
    self._downgrade_reason = ""
    self._last_source_format = nil
    self._last_format_written = nil
    self._dialog_seq = 0
    self._dialog_busy = false
    self._need_ao_reload = false
    self._settle_until = 0
    return self
end

function E:_replace_cfg(src)
    if type(self.state.audio) ~= "table" or self.state.audio ~= self.cfg then
        self.cfg = {}
        self.state.audio = self.cfg
    end
    for k in pairs(self.cfg) do self.cfg[k] = nil end
    for k, v in pairs(src or {}) do
        self.cfg[k] = deep_copy(v)
    end
    self.cfg.version = VERSION
end

function E:_log(fmt, ...)
    local text
    if select("#", ...) > 0 then
        local ok, s = pcall(string.format, fmt, ...)
        text = ok and s or tostring(fmt)
    else
        text = tostring(fmt)
    end
    pcall(mp.msg.warn, "[audio] " .. text)
end

function E:_notify(icon, title, subtitle, progress, sec)
    if type(self.opts.notify) == "function" then
        pcall(self.opts.notify, icon or "audio", title or "", subtitle, progress, sec)
    end
end

function E:_redraw()
    if type(self.opts.request_redraw) == "function" then
        pcall(self.opts.request_redraw)
    end
end

function E:_prefs_file()
    if not self.prefs_path or self.prefs_path == "" then
        self.prefs_path = join(join(locate_config_dir(), "watch_later"), "lg_ui_prefs.json")
    end
    return self.prefs_path
end

local function read_json_object(path)
    local f = io.open(path, "rb")
    if not f then
        return nil, "not found", false
    end
    local raw = f:read("*a")
    f:close()
    if type(raw) ~= "string" then return nil end
    if raw == "" then
        return {}, nil, true
    end
    raw = strip_bom(raw)
    local first = raw:match("^%s*(.)")
    if first ~= "{" then
        return nil, "top-level JSON is not an object", true
    end
    local ok, data = pcall(utils.parse_json, raw)
    if not ok or type(data) ~= "table" then
        return nil, "invalid JSON", true
    end
    return data, nil, true
end

function E:load_prefs()
    local path = self:_prefs_file()
    local data, err, exists = read_json_object(path)
    if not exists then
        self:_replace_cfg(default_cfg())
        self:_reset_runtime_after_load()
        self:sync_telemetry()
        return false
    end
    if type(data) ~= "table" then
        self:_log("prefs invalid (%s), using defaults", tostring(err))
        self:_replace_cfg(default_cfg())
        self:_reset_runtime_after_load()
        self:sync_telemetry()
        return false
    end
    local audio = type(data.audio) == "table" and data.audio or {}
    self:_replace_cfg(normalize_cfg(audio))
    self:_reset_runtime_after_load()
    self:sync_telemetry()
    return true
end

function E:_reset_runtime_after_load()
    if self._tick_timer then
        pcall(function() self._tick_timer:kill() end)
    end
    self._eq_token = (self._eq_token or 0) + 1
    if self._eq_timer then
        pcall(function() self._eq_timer:kill() end)
    end
    self._eq_timer = nil
    self._trial = nil
    self._tick_timer = nil
    self._snapshot = nil
    self._context = "normal"
    self._bp_verified = false
    self.exclusive_before = nil
    self._ao_log = nil
    self._downgrade_reason = ""
    self._filter_sig = nil
    self._last_source_format = nil
    self._last_format_written = nil
    self._settle_until = 0
    self.cfg.degraded = false
end

function E:save_prefs()
    local path = self:_prefs_file()
    local data, err, exists = read_json_object(path)
    if exists and type(data) ~= "table" then
        self:_log("prefs save skipped: existing JSON is invalid (%s)", tostring(err))
        return false
    end
    if type(data) ~= "table" then data = {} end

    -- Re-read at save time, replace only the audio member, and keep every
    -- other top-level UI / unknown field untouched.
    data.audio = serialize_cfg(self.cfg)
    local ok_enc, text = pcall(utils.format_json, data)
    if not ok_enc or type(text) ~= "string" then
        self:_log("prefs encode failed: %s", tostring(text))
        return false
    end
    local dir = path:match("^(.*)[/\\][^/\\]+$")
    if dir and not ensure_dir(dir) then
        self:_log("prefs save failed: cannot create directory")
        return false
    end
    local f, open_err = io.open(path, "wb")
    if not f then
        self:_log("prefs save failed: %s", tostring(open_err))
        return false
    end
    local ok_w, werr = f:write(text, "\n")
    f:close()
    if not ok_w then
        self:_log("prefs write failed: %s", tostring(werr))
        return false
    end
    return true
end

-- ---------------------------------------------------------------- property helpers

local function set_ok(ok, a, b)
    if not ok then return false, tostring(a) end
    if a == nil or a == false then return false, tostring(b or "mpv property update failed") end
    return true, nil
end

function E:_prop(name)
    local ok, v = pcall(mp.get_property, name)
    if ok then return v end
    return nil
end

function E:_prop_native(name)
    local ok, v = pcall(mp.get_property_native, name)
    if ok then return v end
    return nil
end

function E:_setp(name, value, kind)
    local fn = mp.set_property
    if kind == "bool" then fn = mp.set_property_bool
    elseif kind == "number" then fn = mp.set_property_number end
    if type(fn) ~= "function" then return false, "mpv property setter unavailable" end
    local ok, a, b = pcall(fn, name, value)
    return set_ok(ok, a, b)
end

function E:_cmd(...)
    local ok, a, b = pcall(mp.commandv, ...)
    return set_ok(ok, a, b)
end

-- ---------------------------------------------------------------- telemetry helpers

local function source_format_normalize(raw)
    if type(raw) ~= "string" then return nil end
    local s = string.lower(trim(raw))
    if s == "" then return nil end
    return SOURCE_FORMAT_MAP[s]
end

local function khz_number_text(rate)
    rate = num(rate, 0)
    if rate <= 0 then return "" end
    local k = rate / 1000
    if math.abs(k - math.floor(k + 0.5)) < 0.0005 then
        return string.format("%d", math.floor(k + 0.5))
    end
    local s = string.format("%.1f", k)
    s = s:gsub("%.0$", "")
    return s
end

local function khz_spec_text(rate)
    rate = num(rate, 0)
    if rate <= 0 then return "" end
    local k = rate / 1000
    if math.abs(k - math.floor(k + 0.5)) < 0.0005 then
        return string.format("%d kHz", math.floor(k + 0.5))
    end
    local s = string.format("%.1f", k):gsub("%.0$", "")
    return s .. " kHz"
end

local function derive_source_bits(codec_name, codec_desc, decoder_desc, fmt, is_dsd)
    if is_dsd then return 0, false end
    local raw_name = string.lower(tostring(codec_name or ""))
    local combined = string.lower(tostring(codec_name or "") .. " " .. tostring(codec_desc or "") .. " " .. tostring(decoder_desc or ""))
    -- PCM descriptions expose the original bit depth directly, e.g.
    -- "PCM signed 24-bit little-endian" / pcm_s24le.
    local desc_bits = combined:match("(%d+)%-bit")
    if desc_bits then
        local b = tonumber(desc_bits)
        if b and b > 0 and b <= 64 then return b, true end
    end
    local pcm_bits = raw_name:match("pcm_[usfa]?(%d+)")
    if not pcm_bits then pcm_bits = combined:match("pcm_[usfa]?(%d+)") end
    if pcm_bits then
        local b = tonumber(pcm_bits)
        if b and b > 0 and b <= 64 then return b, true end
    end
    local f = string.lower(tostring(fmt or ""))
    -- Decoded s16/u8 is unambiguous for integer decoder output. A decoded
    -- s32 FLAC/ALAC could be 24- or 32-bit source, so it is not guessed here.
    if f == "u8" or f == "u8p" then return 8, true end
    if f == "s16" or f == "s16p" then return 16, true end
    return 0, false
end

local function codec_display(codec_name, codec_desc, is_dsd)
    if is_dsd then return "DSD" end
    local combined = string.lower(tostring(codec_name or "") .. " " .. tostring(codec_desc or ""))
    if combined:find("pcm", 1, true) or combined:find("lpcm", 1, true) then return "PCM" end
    if combined:find("flac", 1, true) then return "FLAC" end
    if combined:find("alac", 1, true) then return "ALAC" end
    if combined:find("wavpack", 1, true) then return "WAVPACK" end
    if combined:find("truehd", 1, true) then return "TRUEHD" end
    if combined:find("eac3", 1, true) or combined:find("e-ac-3", 1, true) then return "EAC3" end
    if combined:find("ac3", 1, true) or combined:find("ac-3", 1, true) then return "AC3" end
    if combined:find("dts", 1, true) then return "DTS" end
    if combined:find("mp3", 1, true) or combined:find("mpeg audio", 1, true) then return "MP3" end
    if combined:find("opus", 1, true) then return "OPUS" end
    if combined:find("vorbis", 1, true) then return "VORBIS" end
    if combined:find("aac", 1, true) then return "AAC" end
    if combined:find("ape", 1, true) then return "APE" end
    if combined:find("wma", 1, true) then return "WMA" end
    if combined:find("pcm", 1, true) then return "PCM" end
    local src = tostring(codec_name or "")
    if src == "" then src = tostring(codec_desc or "") end
    src = src:gsub("^%s+", ""):gsub("%s+$", "")
    if src == "" then return "" end
    src = src:gsub("[^%w_]+", ""):upper()
    return src
end

local function parse_accepted(text)
    if type(text) ~= "string" then return nil end
    local s = trim(text)
    local src_desc, src_rate, right_desc, bits_a, bits_b, out_rate, mode = s:match(
        "^Accepted as (.+) @ (%d+)hz %-> (.+) %((%d+)/(%d+) bits%) @ (%d+)hz %(([%w_]+)%)$"
    )
    if not mode then return nil end
    mode = string.lower(mode)
    if mode ~= "exclusive" and mode ~= "shared" then return nil end
    right_desc = trim(right_desc)
    local right_layout, right_format = right_desc:match("^(.*)%s+([^%s]+)$")
    if not right_format then
        right_layout = ""
        right_format = right_desc
    end
    local left_layout, left_format = trim(src_desc):match("^(.*)%s+([^%s]+)$")
    if not left_format then
        left_layout = ""
        left_format = trim(src_desc)
    end
    local bi, bo = tonumber(bits_a) or 0, tonumber(bits_b) or 0
    local actual_bits = bo > 0 and bo or bi
    return {
        source = "_ao",
        mode = mode,
        rate = tonumber(out_rate) or 0,
        format = string.lower(right_format or ""),
        bits = actual_bits,
        bits_in = bi,
        bits_out = bo,
        layout = trim(right_layout or ""),
        source_rate = tonumber(src_rate) or 0,
        source_format = string.lower(left_format or ""),
        source_layout = trim(left_layout or ""),
        raw = s,
    }
end

M.parse_accepted = parse_accepted

function E:_find_preset(name)
    local entry, builtin = preset_lookup_all(self.cfg, name)
    if not entry then return nil end
    entry.builtin = builtin
    return entry
end

function E:_all_presets()
    local out = {}
    for _, p in ipairs(presets.list()) do
        out[#out + 1] = { name = p.name, gains = p.gains, builtin = true }
    end
    for _, p in ipairs(self.cfg.imported_presets or {}) do
        out[#out + 1] = { name = p.name, gains = copy_array(p.gains), builtin = false }
    end
    return out
end

function E:_preset_dirty()
    local p = self:_find_preset(self.cfg.eq_preset)
    if not p then return true end
    return not same_gains(self.cfg.eq_bands, p.gains)
end

function E:_wants_bitperfect_active()
    local st = self.state
    return self.cfg.bitperfect == true
        and self.cfg.exclusive == true
        and self.cfg.degraded ~= true
        and st.has_media == true
        and st.is_audio_only == true
        and st.idle ~= true
end

function E:_audio_only_context()
    local st = self.state
    return st.has_media == true and st.is_audio_only == true and st.idle ~= true
end

function E:_has_active_media()
    return self.state.has_media == true and self.state.idle ~= true
end

function E:_compute_dsp_text(active)
    if active then return "Bit-Perfect · DSP 全旁路" end
    local cfg = self.cfg
    local parts = {}
    if cfg.replaygain ~= "no" then
        parts[#parts + 1] = "ReplayGain " .. (RG_LABEL[cfg.replaygain] or cfg.replaygain)
    end
    if cfg.eq_enabled then
        local p = "EQ " .. tostring(cfg.eq_preset or "Flat")
        if self:_preset_dirty() then p = p .. "（已编辑）" end
        parts[#parts + 1] = p
    end
    if cfg.crossfeed_enabled then
        parts[#parts + 1] = string.format("Crossfeed %d%%", math.floor(cfg.crossfeed_strength * 100 + 0.5))
    end
    if cfg.limiter_enabled then
        parts[#parts + 1] = string.format("Limiter %.1f dB", cfg.limiter_ceiling_db)
    end
    if cfg.resample_mode ~= "native" then
        parts[#parts + 1] = RESAMPLE_LABEL[cfg.resample_mode] or cfg.resample_mode
    end
    if cfg.target_rate ~= 0 then
        parts[#parts + 1] = "目标 " .. (RATE_LABEL[cfg.target_rate] or tostring(cfg.target_rate))
    end
    if #parts == 0 then return "无 DSP 处理" end
    return table.concat(parts, " · ")
end

function E:_device_description(name)
    for _, d in ipairs(self.status.devices or {}) do
        if d.name == name then return d.description or d.label or "" end
    end
    return ""
end

function E:sync_telemetry()
    self.status = ensure_status(self.state, self.cfg)
    local st = self.status
    local cfg = self.cfg

    -- ---- source (decoded stream) -------------------------------------------
    local ap = self:_prop_native("audio-params")
    if type(ap) ~= "table" then ap = {} end
    local selected = nil
    local track_list = self:_prop_native("track-list")
    if type(track_list) == "table" then
        for i = 1, #track_list do
            local t = track_list[i]
            if type(t) == "table" and t.type == "audio" and t.selected then
                selected = t
                break
            end
        end
    end
    local raw_name = tostring(self:_prop("audio-codec-name") or (selected and selected.codec) or "")
    local raw_desc = tostring(self:_prop("audio-codec") or (selected and (selected["codec-desc"] or selected["decoder-desc"])) or "")
    local src = st.source
    local ap_rate = num(ap.samplerate, 0)
    local ap_ch = num(ap["channel-count"], 0)
    local ap_fmt = type(ap.format) == "string" and ap.format or ""
    local demux_rate = num(selected and selected["demux-samplerate"], 0)
    local has_source = ap_rate > 0 or ap_ch > 0 or ap_fmt ~= "" or demux_rate > 0

    if not has_source then
        src.codec = ""
        src.codec_name = ""
        src.samplerate = 0
        src.bitdepth = 0
        src.bits_known = false
        src.channels = 0
        src.layout = ""
        src.format = ""
        src.bitrate = 0
        src.is_dsd = false
        src.spec_text = ""
        src.badge_spec = "AUDIO"
        self._last_source_format = nil
    else
        local rate = ap_rate > 0 and ap_rate or demux_rate
        local channels = ap_ch > 0 and ap_ch or num(selected and (selected["demux-channel-count"] or selected["audio-channels"]), 0)
        local layout = ap.channels or ap["channel-layout"] or (selected and selected["demux-channels"]) or ""
        local format = ap_fmt ~= "" and ap_fmt or tostring((selected and selected["format-name"]) or "")
        local bitrate = num(self:_prop_native("audio-bitrate"), 0)
        if bitrate <= 0 then bitrate = num(selected and selected["demux-bitrate"], 0) end
        local decoder_desc = tostring((selected and selected["decoder-desc"]) or "")
        local combined_low = string.lower(raw_name .. " " .. raw_desc .. " " .. decoder_desc .. " " .. format)
        local is_dsd = combined_low:find("dsd", 1, true) ~= nil
        local bits, bits_known = derive_source_bits(raw_name, raw_desc, decoder_desc, format, is_dsd)
        local display = codec_display(raw_name, raw_desc, is_dsd)
        if display == "" then display = "AUDIO" end

        src.codec = raw_name ~= "" and raw_name or raw_desc
        src.codec_name = raw_desc ~= "" and raw_desc or raw_name
        src.samplerate = rate
        src.bitdepth = bits
        src.bits_known = bits_known
        src.channels = channels
        src.layout = tostring(layout or "")
        src.format = format
        src.bitrate = bitrate
        src.is_dsd = is_dsd

        local spec_parts = { display }
        if bits_known then spec_parts[#spec_parts + 1] = tostring(bits) .. " bit" end
        if rate > 0 then spec_parts[#spec_parts + 1] = khz_spec_text(rate) end
        if channels > 0 then
            local ch = tostring(channels) .. "ch"
            if layout and layout ~= "" then ch = ch .. " " .. tostring(layout) end
            spec_parts[#spec_parts + 1] = ch
        end
        src.spec_text = table.concat(spec_parts, " · ")

        if is_dsd then
            src.badge_spec = "DSD"
        elseif display == "" or display == "AUDIO" then
            src.badge_spec = "AUDIO"
        elseif bits_known and rate > 0 then
            src.badge_spec = display .. " " .. tostring(bits) .. "/" .. khz_number_text(rate)
        elseif bits_known then
            src.badge_spec = display .. " " .. tostring(bits) .. "bit"
        elseif rate > 0 then
            src.badge_spec = display .. " " .. khz_number_text(rate)
        else
            src.badge_spec = display
        end
        self._last_source_format = format ~= "" and format or nil
    end

    -- ---- output / AO -------------------------------------------------------
    local op = self:_prop_native("audio-out-params")
    if type(op) ~= "table" then op = {} end
    local ao = tostring(self:_prop("current-ao") or "")
    local out_rate = num(op.samplerate, 0)
    local out_fmt = type(op.format) == "string" and op.format or ""
    local out_ch = num(op["channel-count"], 0)
    local out_layout = tostring(op.channels or op["channel-layout"] or "")
    local log = self._ao_log
    local log_matches = log ~= nil
        and (out_rate <= 0 or log.rate == out_rate)
        and (out_fmt == "" or string.lower(out_fmt) == string.lower(log.format or ""))
    local bits = 0
    if log_matches and num(log.bits, 0) > 0 then
        bits = tonumber(log.bits) or 0
    else
        bits = FORMAT_BITS[string.lower(out_fmt)] or 0
    end
    local out_exclusive = false
    local exclusive_known = false
    if log and log.mode then
        out_exclusive = log.mode == "exclusive"
        exclusive_known = true
    end
    if out_rate <= 0 and log and num(log.rate, 0) > 0 then out_rate = tonumber(log.rate) end
    if out_fmt == "" and log and log.format then out_fmt = log.format end
    if out_layout == "" and log and log.layout then out_layout = log.layout end

    local actual_device = tostring(self:_prop("audio-device") or cfg.device or "auto")
    local out = st.output
    out.ao = ao
    out.device = actual_device
    out.device_desc = self:_device_description(actual_device)
    out.samplerate = out_rate
    out.format = out_fmt
    out.bits = bits
    out.channel_count = out_ch
    out.layout = out_layout
    out.exclusive = out_exclusive
    out.exclusive_known = exclusive_known

    local mode_tag = nil
    if exclusive_known then
        mode_tag = out_exclusive and "WASAPI EXC" or "WASAPI 共享"
    elseif ao ~= "" then
        mode_tag = ao
    end
    local desc_parts = {}
    if mode_tag and mode_tag ~= "" then desc_parts[#desc_parts + 1] = mode_tag end
    if out_rate > 0 then desc_parts[#desc_parts + 1] = tostring(out_rate) .. " Hz" end
    if out_fmt ~= "" then desc_parts[#desc_parts + 1] = out_fmt end
    if bits > 0 then desc_parts[#desc_parts + 1] = tostring(bits) .. " bit" end
    if out_layout ~= "" then desc_parts[#desc_parts + 1] = out_layout end
    if #desc_parts == 0 then
        out.desc = "输出端点未打开"
    else
        out.desc = table.concat(desc_parts, " · ")
    end

    -- ---- presets / summaries ----------------------------------------------
    local all_presets = self:_all_presets()
    local presets_out = {}
    local selected_idx = 1
    local wanted_low = string.lower(tostring(cfg.eq_preset or ""))
    for i = 1, #all_presets do
        local p = all_presets[i]
        presets_out[i] = { name = p.name, builtin = p.builtin == true }
        if string.lower(p.name) == wanted_low then selected_idx = i end
    end
    st.presets = presets_out
    st.imported_count = #(cfg.imported_presets or {})
    st.preset = cfg.eq_preset or "Flat"
    st.preset_index = selected_idx
    st.preset_dirty = self:_preset_dirty()
    st.quick_presets = copy_array(QUICK_PRESETS)
    st.eq_enabled = cfg.eq_enabled == true
    st.eq_band = cfg.eq_band
    st.eq_freq_hz = FREQ_HZ[cfg.eq_band] or FREQ_HZ[1]
    st.resample_label = RESAMPLE_LABEL[cfg.resample_mode] or cfg.resample_mode
    st.rate_label = RATE_LABEL[cfg.target_rate] or tostring(cfg.target_rate)
    st.format_label = FORMAT_LABEL[cfg.output_format] or cfg.output_format
    st.rg_label = RG_LABEL[cfg.replaygain] or cfg.replaygain
    st.channel_label = CHANNEL_LABEL[cfg.channel_mode] or cfg.channel_mode
    if cfg.crossfeed_enabled then
        st.crossfeed_label = string.format("开 · %d%%", math.floor(cfg.crossfeed_strength * 100 + 0.5))
    else
        st.crossfeed_label = "关"
    end
    if cfg.limiter_enabled then
        st.limiter_label = string.format("开 · %.1f dB", cfg.limiter_ceiling_db)
    else
        st.limiter_label = "关"
    end

    local active = self:_wants_bitperfect_active()
    st.bitperfect_requested = cfg.bitperfect == true
    st.bitperfect_active = active
    st.bitperfect_degraded = cfg.bitperfect == true and cfg.degraded == true
    st.exclusive_requested = cfg.exclusive == true
    st.exclusive_active = exclusive_known and out_exclusive == true
    st.pending = self._trial ~= nil
    st.trial_reason = self._trial and tostring(self._trial.reason or self._trial.purpose or "") or ""

    -- "Verified" is deliberately stricter than "the driver accepted us".
    -- Some WASAPI endpoints silently negotiate a fixed rate (for example
    -- 48 kHz only) or replace the requested sample format. Such a handshake is
    -- still useful exclusive output, but it is NOT source-rate Bit-Perfect.
    local source_norm = source_format_normalize(src.format or "")
    local output_norm = source_format_normalize(out_fmt or "")
    local src_rate = num(src.samplerate, 0)
    local src_ch = num(src.channels, 0)
    local rate_match = src_rate <= 0 or out_rate <= 0 or out_rate == src_rate
    local channel_match = src_ch <= 0 or out_ch <= 0 or out_ch == src_ch
    local format_match = (not source_norm or source_norm == "")
        or (not output_norm or output_norm == "")
        or source_norm == output_norm
    local negotiation_ok = exclusive_known and out_exclusive == true
        and rate_match and channel_match and format_match
    st.bitperfect_verified = active
        and self._bp_verified == true
        and negotiation_ok
    local mismatch_reason = ""
    if active and exclusive_known and out_exclusive and not negotiation_ok then
        local reasons = {}
        if not rate_match then
            reasons[#reasons + 1] = "输出 " .. khz_spec_text(out_rate) .. " ≠ 源 " .. khz_spec_text(src_rate)
        end
        if not channel_match then
            reasons[#reasons + 1] = "声道 " .. tostring(out_ch) .. " ≠ 源 " .. tostring(src_ch)
        end
        if not format_match then
            reasons[#reasons + 1] = "PCM 格式 " .. tostring(output_norm) .. " ≠ 源 " .. tostring(source_norm)
        end
        mismatch_reason = table.concat(reasons, "；")
    end
    if cfg.degraded then
        st.downgrade_reason = self._downgrade_reason ~= "" and self._downgrade_reason or "WASAPI 独占初始化失败"
    else
        st.downgrade_reason = mismatch_reason
    end

    st.dsp_text = self:_compute_dsp_text(active)
    if not active and cfg.target_rate ~= 0 and out_exclusive and out_rate > 0
        and out_rate ~= cfg.target_rate then
        st.dsp_text = st.dsp_text .. " · 设备输出 " .. khz_spec_text(out_rate)
    end
    st.path.source_text = src.spec_text ~= "" and src.spec_text or "等待音频解码"
    st.path.dsp_text = st.dsp_text
    if active then
        if st.bitperfect_verified then
            st.path.output_text = "Bit-Perfect · " .. out.desc
        elseif self._trial then
            st.path.output_text = "WASAPI · 端点初始化中…"
        elseif st.downgrade_reason ~= "" then
            st.path.output_text = out.desc .. " · Bit-Perfect 未满足：" .. st.downgrade_reason
        else
            st.path.output_text = "WASAPI · 独占输出待确认"
        end
    elseif cfg.bitperfect and cfg.degraded then
        if out.desc ~= "" and out.desc ~= "等待输出" then
            st.path.output_text = out.desc .. " · Bit-Perfect 不可用"
        else
            st.path.output_text = "Bit-Perfect 不可用 · WASAPI 共享输出"
        end
    else
        st.path.output_text = out.desc
    end
    st.updated_at = os.time()

    -- Legacy ghost fields consumed by the existing welcome/info cards.
    self.state.audio_samplerate = src.samplerate
    self.state.audio_bitdepth = src.bits_known and src.bitdepth or 0
    self.state.audio_channels = src.channels
    local cd = codec_display(src.codec, src.codec_name, src.is_dsd)
    self.state.codec = cd ~= "" and cd or src.codec

    self:_redraw()
    return st
end

-- ---------------------------------------------------------------- DSP filters

function E:_filter_plan()
    local active = self:_wants_bitperfect_active()
    local plan = { sig = "", labels = {}, filters = {} }
    if active then return plan end
    local cfg = self.cfg
    local sig_parts = {}

    if cfg.eq_enabled then
        local entries, gain_tokens = {}, {}
        for i = 1, #FREQ_HZ do
            local g = num(cfg.eq_bands[i], 0)
            local gt = num_text(g, 2)
            gain_tokens[i] = gt
            entries[i] = "entry(" .. tostring(FREQ_HZ[i]) .. "," .. gt .. ")"
        end
        local graph = "firequalizer=gain_entry='" .. table.concat(entries, ";") .. "'"
        plan.filters[#plan.filters + 1] = { label = "lg_eq", arg = "@lg_eq:lavfi=[" .. graph .. "]" }
        plan.labels[#plan.labels + 1] = "@lg_eq"
        sig_parts[#sig_parts + 1] = "eq[" .. table.concat(gain_tokens, ",") .. "]"
    end

    if cfg.crossfeed_enabled then
        local strength = num_text(cfg.crossfeed_strength, 3)
        local graph = "crossfeed=strength=" .. strength .. ":range=0.5:slope=0.5:level_in=1:level_out=1"
        plan.filters[#plan.filters + 1] = { label = "lg_crossfeed", arg = "@lg_crossfeed:lavfi=[" .. graph .. "]" }
        plan.labels[#plan.labels + 1] = "@lg_crossfeed"
        sig_parts[#sig_parts + 1] = "cf[" .. strength .. "]"
    end

    if cfg.limiter_enabled then
        local ceil = clamp(num(cfg.limiter_ceiling_db, -0.5), -6, 0)
        local limit = 10 ^ (ceil / 20)
        local limit_text = string.format("%.8f", limit):gsub("0+$", ""):gsub("%.$", "")
        if limit_text == "-0" then limit_text = "0" end
        local graph = "alimiter=limit=" .. limit_text
            .. ":attack=5:release=50:level=0:latency=1"
        plan.filters[#plan.filters + 1] = { label = "lg_limiter", arg = "@lg_limiter:lavfi=[" .. graph .. "]" }
        plan.labels[#plan.labels + 1] = "@lg_limiter"
        sig_parts[#sig_parts + 1] = "lim[" .. num_text(ceil, 2) .. ",limit=" .. limit_text .. "]"
    end

    plan.sig = #sig_parts > 0 and table.concat(sig_parts, ";") or ""
    return plan
end

function E:_cancel_eq_debounce()
    self._eq_token = (self._eq_token or 0) + 1
    if self._eq_timer then
        pcall(function()
            self._eq_timer:kill()
        end)
        self._eq_timer = nil
    end
end

function E:_rebuild_filters()
    self:_cancel_eq_debounce()
    local plan = self:_filter_plan()
    local af = self:_prop_native("af")
    if type(af) ~= "table" then af = {} end
    local present = {}
    for i = 1, #af do
        local f = af[i]
        if type(f) == "table" and type(f.label) == "string" then
            local label = f.label:gsub("^@", "")
            if label == "lg_eq" or label == "lg_crossfeed" or label == "lg_limiter" then
                present[label] = true
            end
        end
    end

    local first_err = nil
    for i = 1, #FILTER_LABELS do
        local label = FILTER_LABELS[i]
        if present[label] then
            local ok, err = self:_cmd("af", "remove", "@" .. label)
            if not ok and not first_err then first_err = err end
        end
    end
    if first_err then
        self._filter_sig = nil
        self:_log("filters apply failed stage=remove error=%s", tostring(first_err))
        return false, first_err
    end

    for i = 1, #plan.filters do
        local f = plan.filters[i]
        local ok, err = self:_cmd("af", "add", f.arg)
        if not ok and not first_err then first_err = err end
    end
    if first_err then
        self._filter_sig = nil
        self:_log("filters apply failed stage=add error=%s", tostring(first_err))
        return false, first_err
    end
    self._filter_sig = plan.sig
    self:_log("filters sig=%s labels=%s",
        plan.sig ~= "" and plan.sig or "none",
        #plan.labels > 0 and table.concat(plan.labels, ",") or "none")
    return true, nil
end

function E:_apply_filters_immediate()
    local plan = self:_filter_plan()
    if self._filter_sig ~= nil and self._filter_sig == plan.sig then
        self:_cancel_eq_debounce()
        return true, nil
    end
    return self:_rebuild_filters()
end

function E:_schedule_eq_debounce()
    self:_cancel_eq_debounce()
    if self:_wants_bitperfect_active() or self.cfg.eq_enabled ~= true then
        return
    end
    local plan = self:_filter_plan()
    if self._filter_sig ~= nil and self._filter_sig == plan.sig then
        return
    end
    local token = self._eq_token
    local timer = mp.add_timeout(EQ_DEBOUNCE, function()
        if token ~= self._eq_token then return end
        self._eq_timer = nil
        local ok, err = self:_rebuild_filters()
        if not ok then
            self:_log("eq debounce failed error=%s", tostring(err))
            self:_notify("audio", "DSP 滤镜加载失败", tostring(err), nil, 2.0)
        end
        self:sync_telemetry()
    end)
    self._eq_timer = timer
end

-- ---------------------------------------------------------------- devices / output mapping

function E:refresh_devices(silent)
    local raw = self:_prop_native("audio-device-list")
    if type(raw) ~= "table" then raw = {} end
    local active_name = tostring(self:_prop("audio-device") or self.cfg.device or "auto")
    local list, seen = {}, {}
    for i = 1, #raw do
        local item = raw[i]
        if type(item) == "table" then
            local name = trim(tostring(item.name or ""))
            if name ~= "" and not seen[name] then
                seen[name] = true
                local desc = trim(tostring(item.description or ""))
                if desc == "" then desc = name end
                local label = desc
                if name == "auto" then label = "自动选择（系统默认端点）" end
                list[#list + 1] = {
                    name = name,
                    description = desc,
                    label = label,
                    active = name == active_name,
                }
            end
        end
    end
    if not seen.auto then
        table.insert(list, 1, {
            name = "auto",
            description = "自动选择（系统默认端点）",
            label = "自动选择（系统默认端点）",
            active = active_name == "auto" or active_name == "",
        })
    end
    local any_active = false
    for i = 1, #list do
        if list[i].active then any_active = true; break end
    end
    if not any_active and #list > 0 then
        for i = 1, #list do
            if list[i].name == "auto" then list[i].active = true; break end
        end
        if not list[1].active then list[1].active = true end
    end
    self.status = ensure_status(self.state, self.cfg)
    self.status.devices = list
    self:sync_telemetry()
    if not silent then
        self:_notify("audio", "音频输出端点已刷新", string.format("共 %d 个可选端点", #list), nil, 1.2)
    end
    return list
end

function E:_current_source_format()
    local ap = self:_prop_native("audio-params")
    local raw = ""
    if type(ap) == "table" and type(ap.format) == "string" then raw = ap.format end
    if raw == "" and self._last_source_format then raw = self._last_source_format end
    if raw == "" and self.status and self.status.source then raw = self.status.source.format or "" end
    return source_format_normalize(raw)
end

function E:_desired_output_format(active)
    if active == nil then active = self:_wants_bitperfect_active() end
    if not active then
        if self.cfg.output_format == "24bit" then return "s32" end
        if self.cfg.output_format == "float32" then return "float" end
    end
    -- Explicit 24-bit/float modes and the bit-perfect path pin their requested
    -- format here. Ordinary shared auto is handled by mpv's native selection
    -- in the callers and never reaches this branch with a concrete format.
    return self:_current_source_format()
end

function E:_apply_format_from_source()
    -- In shared auto mode mpv already follows the decoded source format. Do not
    -- force a concrete audio-format while the AO is starting: changing that
    -- option at this point tears down the new AO, leaving a resumed file stuck
    -- on its first frame with pause=false (Space/play cannot revive it).
    if not self:_wants_bitperfect_active() and self.cfg.output_format == "auto" then
        return true, nil
    end
    local fmt = self:_desired_output_format()
    if not fmt then return true, nil end
    local current = tostring(self:_prop("audio-format") or "")
    if current ~= fmt then
        local ok, err = self:_setp("audio-format", fmt, "string")
        if not ok then
            self:_log("audio-format update failed fmt=%s error=%s", fmt, tostring(err))
            return false, err
        end
    end
    self._last_format_written = fmt
    return true, nil
end

function E:_property_matches(name, value, kind)
    if kind == "bool" then
        return self:_prop_native(name) == value
    elseif kind == "number" then
        local cur = num(self:_prop_native(name), nil)
        return cur ~= nil and math.abs(cur - tonumber(value)) < 1e-7
    end
    local cur = self:_prop(name)
    if cur == nil then return false end
    return tostring(cur) == tostring(value)
end

function E:_apply_audio()
    local cfg = self.cfg
    local active = self:_wants_bitperfect_active()
    local props = {}
    local function add(name, value, kind)
        if value ~= nil then props[#props + 1] = { name = name, value = value, kind = kind or "string" } end
    end

    add("audio-fallback-to-null", false, "bool")
    add("audio-device", cfg.device, "string")
    add("gapless-audio", cfg.gapless and "yes" or "no", "string")
    add("audio-spdif", cfg.spdif and SPDIF_LIST or "", "string")

    local out_fmt = self:_desired_output_format(active)
    -- Let mpv keep its native format selection in ordinary shared auto mode.
    -- Explicit formats and the bit-perfect path still pin the source/requested
    -- format below.
    if not active and cfg.output_format == "auto" then out_fmt = nil end
    if active then
        add("audio-exclusive", true, "bool")
        add("audio-channels", "auto-safe", "string")
        add("audio-swresample-o", "", "string")
        add("audio-samplerate", 0, "number")
        if out_fmt then add("audio-format", out_fmt, "string") end
        add("replaygain", "no", "string")
        add("volume", 100, "number")
        add("mute", false, "bool")
        add("audio-pitch-correction", false, "bool")
        add("video-sync", "audio", "string")
    else
        add("audio-exclusive", cfg.exclusive == true, "bool")
        add("audio-channels", CHANNEL_PROP[cfg.channel_mode] or "auto-safe", "string")
        add("audio-swresample-o", RESAMPLE_PROP[cfg.resample_mode] or "", "string")
        add("audio-samplerate", cfg.target_rate or 0, "number")
        if out_fmt then add("audio-format", out_fmt, "string") end
        add("replaygain", cfg.replaygain, "string")
        add("replaygain-preamp", cfg.replaygain_preamp, "number")
        add("replaygain-fallback", cfg.replaygain_fallback, "number")
        add("replaygain-clip", cfg.replaygain_clip == true, "bool")
    end

    local first_err = nil
    for i = 1, #props do
        local p = props[i]
        -- Only write properties whose desired value differs from mpv's
        -- current readback. This avoids restarting the AO/filter graph on
        -- every unrelated slider step (and avoids rapid spdif/SR churn).
        if not self:_property_matches(p.name, p.value, p.kind) then
            local ok, err = self:_setp(p.name, p.value, p.kind)
            if not ok and not first_err then
                first_err = p.name .. ": " .. tostring(err)
            end
        end
    end
    if out_fmt then self._last_format_written = out_fmt end

    local okf, errf = self:_apply_filters_immediate()
    if not okf and not first_err then first_err = "af: " .. tostring(errf) end

    if first_err then
        self:_log("apply failed error=%s", tostring(first_err))
        return false, first_err
    end
    return true, nil
end

-- ---------------------------------------------------------------- snapshot

function E:_capture_snapshot()
    local snap = { captured_at = mp.get_time() }
    local vs = self:_prop("video-sync")
    if vs ~= nil then snap.has_video_sync = true; snap.video_sync = tostring(vs) end
    local pitch = self:_prop_native("audio-pitch-correction")
    if type(pitch) == "boolean" then snap.has_pitch = true; snap.pitch = pitch end
    local vol = self:_prop_native("volume")
    if num(vol, nil) ~= nil then snap.has_volume = true; snap.volume = tonumber(vol) end
    local mute = self:_prop_native("mute")
    if type(mute) == "boolean" then snap.has_mute = true; snap.mute = mute end
    self._snapshot = snap
    self:_log("bitperfect enter snapshot video_sync=%s pitch=%s volume=%s mute=%s",
        tostring(snap.video_sync), tostring(snap.pitch), tostring(snap.volume), tostring(snap.mute))
    return snap
end

function E:_restore_snapshot()
    local snap = self._snapshot
    self._snapshot = nil
    self._context = "normal"
    self._bp_verified = false
    if type(snap) ~= "table" then return true, nil end
    local first_err = nil
    local function restore(name, value, kind)
        local ok, err = self:_setp(name, value, kind)
        if not ok and not first_err then first_err = name .. ": " .. tostring(err) end
    end
    if snap.has_video_sync then restore("video-sync", snap.video_sync, "string") end
    if snap.has_pitch then restore("audio-pitch-correction", snap.pitch, "bool") end
    if snap.has_volume then restore("volume", snap.volume, "number") end
    if snap.has_mute then restore("mute", snap.mute, "bool") end
    self:_log("bitperfect exit restore video_sync=%s pitch=%s volume=%s mute=%s",
        tostring(snap.video_sync), tostring(snap.pitch), tostring(snap.volume), tostring(snap.mute))
    if first_err then
        self:_log("bitperfect restore warning error=%s", tostring(first_err))
        return false, first_err
    end
    return true, nil
end

function E:_reload_ao()
    local ok, err = self:_cmd("ao-reload")
    if not ok then
        self:_log("ao reload failed error=%s", tostring(err))
    end
    return ok, err
end

local function is_real_media_path(p)
    if type(p) ~= "string" or p == "" then return false end
    local low = string.lower(p)
    if low:sub(1, 5) == "av://" or low:sub(1, 5) == "edl://"
        or low:sub(1, 8) == "memory://" then
        return false
    end
    return true
end

function E:_remember_resume(t)
    if type(t) ~= "table" or t.resume_path then return end
    local p = self:_prop("path")
    if is_real_media_path(p) then
        t.resume_path = tostring(p)
        t.resume_pos = math.max(0, num(self:_prop_native("time-pos"), 0))
    elseif type(self.state) == "table" and is_real_media_path(self.state.path) then
        t.resume_path = tostring(self.state.path)
        t.resume_pos = math.max(0, num(self.state.time_pos, 0))
    end
end

--- A device/AO initialization failure can make mpv end the current file
--- before our fallback trial finishes. Once the fallback target is applied,
--- reopen the media that was playing when the trial began (never override a
--- different file the user intentionally loaded in the meantime).
function E:_resume_media(t)
    if type(t) ~= "table" or t.ao_error_seen ~= true or t.resume_attempted == true then
        return false
    end
    if not is_real_media_path(t.resume_path) then return false end
    local cur = self:_prop("path") or ""
    local ao = self:_prop("current-ao") or ""
    local idle = self:_prop_native("idle-active") == true
    if cur ~= t.resume_path and is_real_media_path(cur) then
        -- The user (or playlist logic) moved to another real file; leave it be.
        return false
    end
    if cur == t.resume_path and not idle and ao ~= "" and self.state.idle ~= true then
        return false
    end
    t.resume_attempted = true
    local pos = math.max(0, num(t.resume_pos, 0))
    local ok, res, err = pcall(mp.command_native, {
        "loadfile", tostring(t.resume_path), "replace", "-1",
        string.format("start=%.3f", pos),
    })
    if not ok or err ~= nil then
        pcall(mp.commandv, "loadfile", tostring(t.resume_path), "replace")
    end
    self:_log("trial resume media path=%s pos=%.2f", tostring(t.resume_path), pos)
    return true
end

-- ---------------------------------------------------------------- handshake state machine

function E:_ensure_trial_timer()
    if self._tick_timer or not self._trial then return end
    local t = self._trial
    local needs_timer = self:_has_active_media()
        or t.shared_retry == true
        or (tonumber(t.fallback_stage) or 0) > 0
    if not needs_timer then return end
    local ok, timer = pcall(mp.add_timeout, 0.25, function()
        self._tick_timer = nil
        self:_check_trial()
        if self._trial then self:_ensure_trial_timer() end
    end)
    if ok then
        self._tick_timer = timer
    end
end

function E:_start_trial(purpose, prev_device, prev_exclusive, want_exclusive)
    local now = mp.get_time()
    self._trial_gen = (self._trial_gen or 0) + 1
    local t = {
        gen = self._trial_gen,
        purpose = purpose or "exclusive",
        started = now,
        deadline = now + TRIAL_TIMEOUT,
        device = self.cfg.device or "auto",
        want_exclusive = want_exclusive == true,
        prev_device = prev_device or self.cfg.device or "auto",
        prev_exclusive = prev_exclusive == true,
        shared_retry = false,
        fallback_stage = 0,
        reason = purpose or "exclusive",
    }
    self._trial = t
    self:_remember_resume(t)
    self._ao_log = nil
    self._bp_verified = false
    -- A trial must be followed by an explicit ao-reload after the complete
    -- property/filter configuration has landed. This is required when a
    -- retry changes no audio-* property, and when entering bypass removes the
    -- last lavfi filter in the same turn as audio-exclusive changes.
    self._need_ao_reload = true
    self:_log("trial start gen=%d purpose=%s want_exclusive=%s device=%s prev_device=%s prev_exclusive=%s",
        t.gen, t.purpose, tostring(t.want_exclusive), tostring(t.device), tostring(t.prev_device), tostring(t.prev_exclusive))
    self:_ensure_trial_timer()
    return t
end

function E:_trial_is_current(t, at)
    if not t or t ~= self._trial then return false end
    if t.gen ~= self._trial_gen then return false end
    if at and t.started and at < t.started then return false end
    return true
end

function E:_trial_success(t, mode)
    if t ~= self._trial then return end
    local stage = tonumber(t.fallback_stage) or 0
    local purpose = t.purpose or ""
    self._trial = nil

    if stage >= 2 then
        if mode == "exclusive" then
            self.cfg.exclusive = true
            self._settle_until = mp.get_time() + 0.35
            self:_log("trial success purpose=%s mode=exclusive device=%s restored=1",
                tostring(purpose), tostring(self.cfg.device))
            if self.cfg.bitperfect == true then
                self.cfg.degraded = false
                self._downgrade_reason = ""
                if self:_wants_bitperfect_active() then
                    self._bp_verified = true
                end
                self:sync_context()
            end
            self:save_prefs()
            self:sync_telemetry()
            return
        end
        -- Shared accept on a restored-exclusive attempt is handled by
        -- _complete_fallback before reaching here; defensive fallback:
        self.cfg.exclusive = false
        self:_log("trial fallback complete mode=shared stage=%s device=%s",
            tostring(stage), tostring(self.cfg.device))
        self:sync_context()
        self:save_prefs()
        self:sync_telemetry()
        return
    end

    local was_degraded = self.cfg.bitperfect == true and self.cfg.degraded == true
    self:_log("trial success purpose=%s mode=%s device=%s",
        tostring(purpose), tostring(mode), tostring(self.cfg.device))

    if purpose == "device" and mode == "shared" and was_degraded then
        -- A successful device switch clears degraded and retries the user's
        -- bit-perfect intent on the new device.
        self.cfg.degraded = false
        self.cfg.exclusive = true
        self._downgrade_reason = ""
        self:_log("trial retry bitperfect=true after device success device=%s", tostring(self.cfg.device))
        self:_start_trial("bitperfect", t.prev_device, t.prev_exclusive, true)
        self:sync_context()
        self:save_prefs()
        self:sync_telemetry()
        return
    end

    if was_degraded or self.cfg.degraded == true then
        if purpose ~= "device" or mode == "exclusive" then
            self.cfg.degraded = false
            self._downgrade_reason = ""
        end
    end
    if mode == "exclusive" and self:_wants_bitperfect_active() then
        self._bp_verified = true
    end
    if mode == "exclusive" and self.cfg.exclusive == true then
        self._settle_until = mp.get_time() + 0.35
    end
    self:save_prefs()
    self:sync_telemetry()
end

function E:_complete_fallback(code)
    local t = self._trial
    if not t then return end
    local stage = tonumber(t.fallback_stage) or 0
    self._trial = nil
    if code == "shared" then self.cfg.exclusive = false end
    self:_log("trial fallback complete mode=%s stage=%s device=%s",
        tostring(code or "shared"), tostring(stage), tostring(self.cfg.device))
    -- Apply the shared state / DSP chain with the fallback trial already
    -- cleared, so the follow-up accepted log cannot start another fallback.
    self:sync_context()
    self:save_prefs()
    self:sync_telemetry()
end

function E:_begin_fallback(reason, trial)
    local now = mp.get_time()
    if not trial then
        self._trial_gen = (self._trial_gen or 0) + 1
        trial = {
            gen = self._trial_gen,
            purpose = self.cfg.bitperfect and "bitperfect" or "exclusive",
            started = now,
            deadline = now + TRIAL_TIMEOUT,
            device = self.cfg.device or "auto",
            want_exclusive = self.cfg.exclusive == true,
            prev_device = self.cfg.device or "auto",
            prev_exclusive = false, -- same device was not confirmed exclusive
            shared_retry = false,
            fallback_stage = 0,
            reason = reason,
        }
        self._trial = trial
        self:_remember_resume(trial)
        trial.ao_error_seen = true
    end
    trial.resume_attempted = false
    self._downgrade_reason = tostring(reason or "WASAPI 独占初始化失败")
    self.cfg.exclusive = false
    if self.cfg.bitperfect then
        self.cfg.degraded = true
    else
        self.cfg.degraded = false
    end
    self._bp_verified = false
    self:_restore_snapshot()
    self._context = "normal"

    trial.fallback_stage = 1
    trial.shared_retry = true
    trial.want_exclusive = false
    trial.resume_attempted = false
    trial.reason = reason
    trial.started = now
    trial.deadline = now + TRIAL_TIMEOUT
    trial.device = self.cfg.device or "auto"
    self._trial_gen = (self._trial_gen or 0) + 1
    trial.gen = self._trial_gen
    self._ao_log = nil
    trial.candidate_mode, trial.conflict_mode, trial.settle_at = nil, nil, nil

    self:sync_context()
    self:_reload_ao()
    self:_resume_media(trial)
    self:_log("trial fallback stage=1 purpose=%s reason=%s target=%s mode=shared retry_device=%s",
        tostring(trial.purpose), tostring(reason), tostring(self.cfg.device), tostring(trial.device))
    if self.cfg.bitperfect then
        self:_log("trial degraded bitperfect=true reason=%s", tostring(reason))
    end
    local title = trial.purpose == "device" and "音频端点切换失败" or "WASAPI 独占初始化失败"
    self:_notify("audio", title, tostring(reason) .. " · 已回退 WASAPI 共享输出", nil, 2.5)
    self:save_prefs()
    self:sync_telemetry()
    self:_ensure_trial_timer()
end

function E:_fallback_to_auto(reason, next_stage)
    local t = self._trial
    if not t then return end
    local now = mp.get_time()
    self.cfg.device = "auto"
    self.cfg.exclusive = false
    t.device = "auto"
    t.fallback_stage = next_stage
    t.shared_retry = true
    t.want_exclusive = false
    t.resume_attempted = false
    t.purpose = "fallback_restore"
    t.reason = reason
    t.started = now
    t.deadline = now + TRIAL_TIMEOUT
    self._trial_gen = (self._trial_gen or 0) + 1
    t.gen = self._trial_gen
    self._ao_log = nil
    t.candidate_mode, t.conflict_mode, t.settle_at = nil, nil, nil
    self._bp_verified = false
    self:sync_context()
    self:_reload_ao()
    self:_resume_media(t)
    self:_log("trial fallback stage=%d auto_shared reason=%s", next_stage, tostring(reason))
    self:_notify("audio", "切换自动输出端点", "上一端点共享模式初始化失败 · 尝试自动选择", nil, 2.2)
    self:save_prefs()
    self:sync_telemetry()
    self:_ensure_trial_timer()
end

function E:_fallback_exhausted(reason)
    local t = self._trial
    local stage = t and t.fallback_stage or 0
    self._trial = nil
    self.cfg.exclusive = false
    if self.cfg.bitperfect then self.cfg.degraded = true end
    self._bp_verified = false
    self:_restore_snapshot()
    self:sync_context()
    self:_log("trial fallback exhausted stage=%s reason=%s device=%s", tostring(stage), tostring(reason), tostring(self.cfg.device))
    self:_notify("audio", "音频输出不可用", "WASAPI 共享模式初始化失败，请检查输出端点", nil, 2.8)
    self:save_prefs()
    self:sync_telemetry()
end

function E:_fallback_failure(reason, code)
    local t = self._trial
    if not t then
        self:_begin_fallback(reason, nil)
        return
    end
    local now = mp.get_time()
    local stage = tonumber(t.fallback_stage) or 0
    if stage == 1 then
        local prev = trim(tostring(t.prev_device or ""))
        if prev ~= "" and prev ~= (self.cfg.device or "") then
            local restore_exclusive = t.prev_exclusive == true
            self.cfg.device = prev
            self.cfg.exclusive = restore_exclusive
            t.device = prev
            t.fallback_stage = 2
            t.want_exclusive = restore_exclusive
            t.shared_retry = not restore_exclusive
            t.purpose = "fallback_restore"
            t.reason = reason
            t.started = now
            t.deadline = now + TRIAL_TIMEOUT
            t.resume_attempted = false
            self._trial_gen = (self._trial_gen or 0) + 1
            t.gen = self._trial_gen
            self._ao_log = nil
            t.candidate_mode, t.conflict_mode, t.settle_at = nil, nil, nil
            self._bp_verified = false
            self:sync_context()
            self:_reload_ao()
            self:_resume_media(t)
            self:_log("trial fallback stage=2 restore_device=%s restore_exclusive=%s reason=%s",
                prev, tostring(restore_exclusive), tostring(reason))
            self:_notify("audio", "已恢复上一输出端点",
                prev .. (restore_exclusive and " · 恢复 WASAPI 独占" or " · WASAPI 共享模式"), nil, 2.2)
            self:save_prefs()
            self:sync_telemetry()
            self:_ensure_trial_timer()
            return
        end
        if (self.cfg.device or "auto") ~= "auto" then
            self:_fallback_to_auto(reason, 2)
            return
        end
        self:_fallback_exhausted(reason)
        return
    end

    if stage == 2 then
        if (self.cfg.device or "auto") ~= "auto" then
            self:_fallback_to_auto(reason, 3)
            return
        end
        self:_fallback_exhausted(reason)
        return
    end
    self:_fallback_exhausted(reason)
end

-- A single ao/wasapi "Accepted as ..." line is only a probe candidate: while
-- another client owns an endpoint mpv can print several "Accepted" records
-- and still fail with "Bad device retry failed" before any AO actually starts.
-- Require the candidate to survive a short quiet window AND the live
-- current-ao/audio-out-params readback to match before settling a trial.
function E:_ao_candidate_live(t, mode)
    local ao = self:_prop("current-ao")
    if type(ao) ~= "string" or ao == "" then return false end
    local op = self:_prop_native("audio-out-params")
    if type(op) ~= "table" then return false end
    local out_rate = num(op.samplerate, 0)
    local out_fmt = source_format_normalize(op.format or "")
    if out_rate <= 0 then return false end
    local rec = self._ao_log
    if type(rec) ~= "table" or rec.mode ~= mode then return false end
    if num(rec.rate, 0) > 0 and out_rate ~= num(rec.rate, 0) then return false end
    local rec_fmt = source_format_normalize(rec.format or "")
    if out_fmt and out_fmt ~= "" and rec_fmt and rec_fmt ~= "" and out_fmt ~= rec_fmt then return false end
    return true
end

function E:_check_trial()
    local t = self._trial
    if not t then return end
    local now = mp.get_time()
    local fallback = t.shared_retry == true or (tonumber(t.fallback_stage) or 0) > 0
    -- While idle/no media mpv has no AO handshake to wait for; keep the trial
    -- pending and judge it on the first real ACCEPT instead of false timeout.
    if not fallback and not self:_has_active_media() then return end

    local settle_at = tonumber(t.settle_at) or 0
    if settle_at > 0 and now >= settle_at then
        local mode = t.candidate_mode
        if mode then
            if self:_ao_candidate_live(t, mode) then
                if t.shared_retry then
                    if mode == "shared" then self:_complete_fallback("shared")
                    else self:_trial_success(t, "exclusive") end
                elseif (tonumber(t.fallback_stage) or 0) >= 2 and mode == "shared" then
                    self:_complete_fallback("shared")
                else
                    self:_trial_success(t, mode)
                end
                return
            end
            if now < (tonumber(t.deadline) or 0) then
                t.settle_at = now + 0.15
                self:_log("trial candidate not live yet gen=%d mode=%s", tostring(t.gen), tostring(mode))
                return
            end
        elseif t.conflict_mode then
            self:_begin_fallback("端点未接受 WASAPI 独占模式", t)
            return
        end
    elseif settle_at > 0 then
        return
    end

    if now >= (tonumber(t.deadline) or 0) then
        local reason = t.candidate_mode and "WASAPI 端点未完成初始化"
            or "WASAPI 独占初始化超时（2.5 s）"
        if fallback then
            self:_fallback_failure(reason, "timeout")
        else
            self:_begin_fallback(reason, t)
        end
    end
end

function E:_ao_failure_reason(text)
    if type(text) == "string" and text:find("Failed to find device", 1, true) == 1 then
        return "找不到音频输出端点或端点已断开"
    end
    if type(text) == "string" and text:find("Failed to initialize audio driver", 1, true) == 1 then
        return "WASAPI 音频驱动初始化失败"
    end
    return "WASAPI 独占初始化失败"
end

function E:_handle_ao_accepted(mode, parsed, raw_text)
    local now = mp.get_time()
    parsed = parsed or parse_accepted(raw_text)
    if not parsed then return end
    mode = parsed.mode or mode
    local t = self._trial
    -- Defensive stale-event guard: ao-reload bursts during a device fallback
    -- can queue a shared ACCEPT from an earlier reload just after a newer
    -- exclusive ACCEPT has already settled the trial. Never let such a log
    -- start a second fallback or overwrite verified hardware telemetry.
    if not t and mode == "shared" and self.cfg.exclusive == true
        and now < (self._settle_until or 0) then
        self:_log("trial ignore stale ao accepted mode=shared settle_window=1")
        return
    end
    local rec = deep_copy(parsed)
    rec.mode = mode
    rec.at = now
    rec.raw = raw_text or parsed.raw or ""
    self._ao_log = rec
    self:_log("ao accepted mode=%s rate=%s format=%s bits=%s layout=%s",
        tostring(rec.mode), tostring(rec.rate), tostring(rec.format), tostring(rec.bits), tostring(rec.layout))

    if not t or not self:_trial_is_current(t, now) then
        -- Stale/unsolicited logs only describe actual hardware; they must
        -- never settle a different trial generation.
        if not t and self.cfg.exclusive == true and mode == "shared" then
            self:_begin_fallback("端点未接受 WASAPI 独占模式", nil)
        elseif self:_wants_bitperfect_active() and mode == "exclusive" then
            self._bp_verified = true
            self._settle_until = now + 0.35
        end
        self:sync_telemetry()
        return
    end

    local desired
    if t.shared_retry then
        desired = "shared"
    elseif t.want_exclusive then
        desired = "exclusive"
    else
        desired = "shared"
    end

    if mode == desired then
        -- Repeated ACCEPT records normally belong to the same reinitialization
        -- burst. Restart the quiet window on each record; only _check_trial()
        -- promotes a candidate after the live AO readback agrees.
        t.candidate_mode = mode
        t.conflict_mode = nil
        t.candidate_at = now
        t.settle_at = now + TRIAL_SETTLE
        self:_log("trial candidate gen=%d mode=%s expected=%s", tostring(t.gen), tostring(mode), tostring(desired))
        self:_ensure_trial_timer()
    elseif t.want_exclusive and not t.shared_retry and mode == "shared" then
        t.candidate_mode = nil
        t.conflict_mode = "shared"
        t.candidate_at = now
        t.settle_at = now + TRIAL_SETTLE
        self:_log("trial candidate conflict gen=%d accepted=shared expected=exclusive", tostring(t.gen))
        self:_ensure_trial_timer()
    else
        -- An old exclusive log cannot satisfy a new shared-mode trial.
        self:_log("trial ignore accepted mode=%s expected=%s gen=%d", tostring(mode), tostring(desired), tostring(t.gen))
    end
    self:sync_telemetry()
end

function E:_handle_ao_failure(text)
    local reason = self:_ao_failure_reason(text)
    self:_log("ao failure prefix=ao/wasapi reason=%s text=%s", tostring(reason), tostring(text))
    local t = self._trial
    if t and self:_trial_is_current(t, mp.get_time()) then
        t.ao_error_seen = true
        self:_remember_resume(t)
        t.resume_pos = math.max(0, num(self:_prop_native("time-pos"), num(t.resume_pos, 0)))
        t.resume_attempted = false
        if t.shared_retry == true or (tonumber(t.fallback_stage) or 0) > 0 then
            self:_fallback_failure(reason, "failure")
        else
            self:_begin_fallback(reason, t)
        end
    elseif not t and self.cfg.exclusive == true then
        self:_begin_fallback(reason, nil)
    else
        self:_log("ao failure ordinary shared output; no exclusive trial active")
    end
    self:sync_telemetry()
end

function E:_on_log_message(e)
    if type(e) ~= "table" then return end
    local prefix = e.prefix
    local text = e.text
    if type(text) ~= "string" then return end
    local is_wasapi = type(prefix) == "string" and string.lower(prefix):find("wasapi", 1, true) ~= nil
    if not is_wasapi then
        local c = text:sub(1, 1)
        if c ~= "A" and c ~= "F" then return end
        if text:sub(1, 11) ~= "Accepted as"
            and text:sub(1, 21) ~= "Failed to find device"
            and text:sub(1, 33) ~= "Failed to initialize audio driver" then
            return
        end
    end
    local first = text:sub(1, 1)
    if first == "A" then
        local parsed = parse_accepted(text)
        if parsed then self:_handle_ao_accepted(parsed.mode, parsed, text) end
    elseif first == "F" then
        if text:find("^Failed to find device") or text:find("^Failed to initialize audio driver") then
            self:_handle_ao_failure(text)
        end
    end
end

-- ---------------------------------------------------------------- context / transactions

function E:sync_context()
    local want_bp = self:_wants_bitperfect_active()
    if want_bp then
        if self._context ~= "bitperfect_active" or self._snapshot == nil then
            if self._snapshot == nil then self:_capture_snapshot() end
            self._context = "bitperfect_active"
            self._bp_verified = false
            local t = self._trial
            local reusable = t ~= nil
                and t.want_exclusive == true
                and t.shared_retry ~= true
                and (tonumber(t.fallback_stage) or 0) == 0
            if reusable then
                local now = mp.get_time()
                t.started = now
                t.deadline = now + TRIAL_TIMEOUT
                t.reason = "bitperfect"
                self._trial_gen = (self._trial_gen or 0) + 1
                t.gen = self._trial_gen
                self._ao_log = nil
                self._need_ao_reload = true
                self:_log("trial rearm gen=%d purpose=%s reason=bitperfect", t.gen, tostring(t.purpose))
                self:_ensure_trial_timer()
            else
                self:_start_trial("bitperfect", self.cfg.device, self.cfg.exclusive, true)
            end
        else
            -- Staying in the active bypass state: never overwrite the
            -- snapshot. Only recover a missing trial if it was never verified.
            if not self._trial and not self._bp_verified then
                self:_start_trial("bitperfect", self.cfg.device, self.cfg.exclusive, true)
            end
        end
    else
        if self._snapshot ~= nil or self._context ~= "normal" then
            self:_restore_snapshot()
        end
        self._context = "normal"
    end

    local ok, err = self:_apply_audio()
    if ok and self._need_ao_reload and self._trial then
        self._need_ao_reload = false
        self:_reload_ao()
    elseif not ok then
        self._need_ao_reload = false
    end
    self:sync_telemetry()
    self:_redraw()
    return ok, err
end

function E:_commit(mutator, opts)
    opts = opts or {}
    local old = {
        cfg = deep_copy(self.cfg),
        trial = deep_copy(self._trial),
        ao_log = deep_copy(self._ao_log),
        bp_verified = self._bp_verified,
        trial_gen = self._trial_gen,
        downgrade = self._downgrade_reason,
        exclusive_before = self.exclusive_before,
        last_format = self._last_format_written,
        need_ao_reload = self._need_ao_reload,
    }
    local ok_m, merr = pcall(mutator)
    local ok, err = false, merr
    if ok_m then
        ok, err = self:sync_context()
    end
    if not ok_m or not ok then
        err = not ok_m and merr or err
        self:_replace_cfg(old.cfg)
        self._trial = old.trial
        self._trial_gen = old.trial_gen
        self._ao_log = old.ao_log
        self._bp_verified = old.bp_verified
        self._downgrade_reason = old.downgrade
        self.exclusive_before = old.exclusive_before
        self._last_format_written = old.last_format
        self._need_ao_reload = old.need_ao_reload
        local ok2, err2 = self:sync_context()
        if not ok2 then
            self:_log("rollback reapply warning error=%s", tostring(err2))
        end
        if old.trial and not self._tick_timer then self:_ensure_trial_timer() end
        self:_log("setting rolled back error=%s", tostring(err))
        self:save_prefs()
        self:_notify("audio", opts.fail_title or "音频设置失败", tostring(err), nil, 2.0)
        self:sync_telemetry()
        self:_redraw()
        return false, tostring(err)
    end
    if opts.save ~= false then self:save_prefs() end
    if opts.notify then
        self:_notify("audio", opts.notify[1], opts.notify[2], nil, opts.notify[3] or 1.2)
    end
    self:_redraw()
    return true, nil
end

-- ---------------------------------------------------------------- public setters

function E:set_device(name)
    if type(name) ~= "string" then
        self:_notify("audio", "设备切换失败", "设备名称无效")
        return false, "invalid device name"
    end
    name = trim(name)
    if name == "" then
        self:_notify("audio", "设备切换失败", "设备名称无效")
        return false, "invalid device name"
    end
    local list = self:refresh_devices(true)
    local known = name == "auto"
    for i = 1, #list do
        if list[i].name == name then known = true; break end
    end
    if not known then
        self:_notify("audio", "音频端点切换失败", "未知音频输出端点：" .. name)
        return false, "unknown audio device"
    end
    local function apply()
        local prev_device = self.cfg.device
        local prev_exclusive = self.cfg.exclusive == true
        self.cfg.device = name
        self:_start_trial("device", prev_device, prev_exclusive, self.cfg.exclusive == true)
    end
    return self:_commit(apply, {
        notify = { "已切换音频输出端点", name, 1.2 },
        fail_title = "音频端点切换失败",
    })
end

function E:set_exclusive(on)
    local b = parse_bool(on)
    if b == nil then return false, "exclusive expects on/off" end
    local function apply()
        local prev_device = self.cfg.device
        local prev_exclusive = self.cfg.exclusive == true
        if b then
            if self.cfg.bitperfect then
                self.cfg.degraded = false
                self._downgrade_reason = ""
            end
            self.cfg.exclusive = true
            self:_start_trial(self.cfg.bitperfect and "bitperfect" or "exclusive",
                prev_device, prev_exclusive, true)
        else
            self.cfg.exclusive = false
            self.cfg.bitperfect = false
            self.cfg.degraded = false
            self._downgrade_reason = ""
            self.exclusive_before = nil
            self._trial = nil
            self._ao_log = nil
            self._bp_verified = false
        end
    end
    return self:_commit(apply, {
        notify = { "WASAPI 独占", b and "已启用（audio-exclusive=yes）" or "已关闭（共享模式）" },
    })
end

function E:set_bitperfect(on)
    local b = parse_bool(on)
    if b == nil then return false, "bitperfect expects on/off" end
    local function apply()
        local prev_device = self.cfg.device
        local prev_exclusive = self.cfg.exclusive == true
        if b then
            local was_bp = self.cfg.bitperfect == true
            if not was_bp then
                self.exclusive_before = prev_exclusive == true
            end
            self.cfg.bitperfect = true
            self.cfg.exclusive = true
            self.cfg.degraded = false
            self._downgrade_reason = ""
            self:_start_trial("bitperfect", prev_device, prev_exclusive, true)
        else
            self.cfg.bitperfect = false
            self.cfg.degraded = false
            self._downgrade_reason = ""
            if self.exclusive_before == false then
                self.cfg.exclusive = false
            end
            self.exclusive_before = nil
            self._trial = nil
            self._ao_log = nil
            self._bp_verified = false
        end
    end
    return self:_commit(apply, {
        notify = { "Bit-Perfect", b and "已启用（纯音频播放时生效）" or "已关闭" },
    })
end

function E:set_gapless(on)
    local b = parse_bool(on)
    if b == nil then return false, "gapless expects on/off" end
    return self:_commit(function() self.cfg.gapless = b end, {
        notify = { "无缝播放", b and "已开启" or "已关闭" },
    })
end

function E:set_spdif(on)
    local b = parse_bool(on)
    if b == nil then return false, "spdif expects on/off" end
    return self:_commit(function() self.cfg.spdif = b end, {
        notify = { "S/PDIF 比特流透传", b and "已开启（AC3/EAC3/DTS/DTS-HD/TrueHD）" or "已关闭" },
    })
end

function E:set_channel_mode(mode)
    if type(mode) ~= "string" then return false, "invalid channel mode" end
    mode = string.lower(trim(mode))
    if not CHANNEL_PROP[mode] then return false, "invalid channel mode" end
    return self:_commit(function() self.cfg.channel_mode = mode end, {
        notify = { "声道模式", CHANNEL_LABEL[mode] },
    })
end

function E:set_resample_mode(mode)
    if type(mode) ~= "string" then return false, "invalid resample mode" end
    mode = string.lower(trim(mode))
    if not RESAMPLE_PROP[mode] then return false, "invalid resample mode" end
    return self:_commit(function() self.cfg.resample_mode = mode end, {
        notify = { "重采样", RESAMPLE_LABEL[mode] },
    })
end

function E:set_target_rate(rate)
    local r = num(rate, nil)
    if r == nil then return false, "invalid target rate" end
    local ri = math.floor(r + 0.5)
    if math.abs(r - ri) > 1e-6 or not RATE_ALLOWED[ri] then
        return false, "invalid target rate"
    end
    return self:_commit(function() self.cfg.target_rate = ri end, {
        notify = { "目标采样率", RATE_LABEL[ri] },
    })
end

function E:set_output_format(mode)
    if type(mode) ~= "string" then return false, "invalid output format" end
    mode = string.lower(trim(mode))
    if mode == "native" then mode = "auto" end
    if not FORMAT_LABEL[mode] then return false, "invalid output format" end
    return self:_commit(function() self.cfg.output_format = mode end, {
        notify = { "输出格式", FORMAT_LABEL[mode] },
    })
end

function E:set_replaygain(mode)
    if type(mode) ~= "string" then return false, "invalid replaygain mode" end
    mode = string.lower(trim(mode))
    if mode == "off" or mode == "false" then mode = "no" end
    if not RG_ALLOWED[mode] then return false, "invalid replaygain mode" end
    return self:_commit(function() self.cfg.replaygain = mode end, {
        notify = { "ReplayGain", RG_LABEL[mode] },
    })
end

function E:set_replaygain_preamp(db)
    local v = num(db, nil)
    if v == nil then return false, "invalid preamp" end
    v = round(clamp(v, -15, 15), 2)
    return self:_commit(function() self.cfg.replaygain_preamp = v end, {})
end

function E:set_replaygain_fallback(db)
    local v = num(db, nil)
    if v == nil then return false, "invalid fallback gain" end
    v = round(clamp(v, -15, 15), 2)
    return self:_commit(function() self.cfg.replaygain_fallback = v end, {})
end

function E:set_replaygain_clip(on)
    local b = parse_bool(on)
    if b == nil then return false, "replaygain_clip expects on/off" end
    return self:_commit(function() self.cfg.replaygain_clip = b end, {})
end

function E:set_eq_enabled(on)
    local b = parse_bool(on)
    if b == nil then return false, "eq_enabled expects on/off" end
    return self:_commit(function() self.cfg.eq_enabled = b end, {
        notify = { "均衡器", b and "已开启" or "已关闭" },
    })
end

function E:set_eq_preset(name)
    if type(name) ~= "string" then return false, "invalid preset name" end
    local entry = self:_find_preset(trim(name))
    if not entry then
        self:_notify("audio", "均衡预设不可用", "未找到预设：" .. tostring(name))
        return false, "unknown preset"
    end
    local function apply()
        self.cfg.eq_preset = entry.name
        self.cfg.eq_bands = copy_array(entry.gains)
    end
    return self:_commit(apply, {
        notify = { "均衡预设", entry.name },
    })
end

function E:select_eq_band(idx)
    local i = num(idx, nil)
    if i == nil then return false, "invalid band index" end
    i = math.floor(i + 0.5)
    if i < 1 or i > #FREQ_HZ then return false, "band index out of range" end
    if self.cfg.eq_band ~= i then
        self.cfg.eq_band = i
        self:save_prefs()
        self:sync_telemetry()
        self:_redraw()
    end
    return true, nil
end

function E:set_eq_band(idx, db)
    local i = num(idx, nil)
    local v = num(db, nil)
    if i == nil or v == nil then return false, "invalid eq gain" end
    i = math.floor(i + 0.5)
    if i < 1 or i > #FREQ_HZ then return false, "band index out of range" end
    v = snap_half(clamp(v, -20, 20))
    self.cfg.eq_band = i
    self.cfg.eq_bands[i] = v
    self:save_prefs()
    self:sync_telemetry()
    self:_schedule_eq_debounce()
    self:_redraw()
    return true, nil
end

function E:reset_eq()
    return self:_commit(function()
        local flat = {}
        for i = 1, #FREQ_HZ do flat[i] = 0 end
        self.cfg.eq_bands = flat
        self.cfg.eq_preset = "Flat"
    end, {
        notify = { "均衡器", "已复位为 Flat · 0 dB" },
    })
end

function E:import_feq_file(path)
    if type(path) ~= "string" or path == "" then
        self:_notify("audio", "导入失败", "未选择 .feq 文件")
        return false, "no .feq path"
    end
    local f, open_err = io.open(path, "rb")
    if not f then
        local msg = "读取 .feq 失败：" .. tostring(open_err or path)
        self:_notify("audio", "导入失败", msg)
        return false, msg
    end
    local raw = f:read(1024 * 1024 + 1)
    f:close()
    if type(raw) ~= "string" then raw = "" end
    if #raw > 1024 * 1024 then
        self:_notify("audio", "导入失败", ".feq 文件过大")
        return false, ".feq file too large"
    end
    local gains, perr = presets.parse_feq(raw)
    if not gains then
        local msg = "解析 .feq 失败：" .. tostring(perr)
        self:_notify("audio", "导入失败", msg)
        return false, msg
    end
    local name = basename(path)
    name = name:gsub("%.[fF][eE][qQ]$", "")
    name = trim(name)
    if name == "" then name = "Imported" end

    local used = {}
    for _, p in ipairs(self:_all_presets()) do used[string.lower(p.name)] = true end
    local base, candidate = name, name
    local suffix = 2
    while used[string.lower(candidate)] do
        candidate = string.format("%s (%d)", base, suffix)
        suffix = suffix + 1
    end
    local imported_name = candidate
    local function apply()
        local arr = self.cfg.imported_presets or {}
        arr[#arr + 1] = { name = imported_name, gains = copy_array(gains) }
        self.cfg.imported_presets = arr
        self.cfg.eq_preset = imported_name
        self.cfg.eq_bands = copy_array(gains)
    end
    local ok, err = self:_commit(apply, {
        notify = { "已导入均衡预设", imported_name, 1.6 },
        fail_title = "导入失败",
    })
    if not ok then return false, err end
    return true, imported_name
end

function E:open_feq_dialog()
    local dialogs = self.opts.dialogs
    if type(dialogs) ~= "table" or type(dialogs.open_eq_preset) ~= "function" then
        self:_log("open_feq_dialog unavailable: dialogs.open_eq_preset missing")
        self:_notify("audio", "导入失败", "当前环境没有 .feq 文件选择器")
        return false
    end
    local seq = (self._dialog_seq or 0) + 1
    self._dialog_seq = seq
    local function on_result(res)
        local path = nil
        if type(res) == "string" then
            path = res
        elseif type(res) == "table" then
            local keys = { "path", "file", "filename", "result" }
            for i = 1, #keys do
                if type(res[keys[i]]) == "string" and res[keys[i]] ~= "" then
                    path = res[keys[i]]
                    break
                end
            end
            if not path and type(res.paths) == "table" and type(res.paths[1]) == "string" then path = res.paths[1] end
            if not path and type(res.files) == "table" and type(res.files[1]) == "string" then path = res.files[1] end
            if not path and type(res[1]) == "string" then path = res[1] end
        end
        if seq ~= self._dialog_seq then return end
        if type(path) ~= "string" or path == "" then return end
        self:import_feq_file(path)
    end
    local ok, res = pcall(dialogs.open_eq_preset, on_result)
    if not ok then
        self:_log("open_feq_dialog failed error=%s", tostring(res))
        self:_notify("audio", "导入失败", "文件选择器调用失败")
        return false
    end
    return true
end

function E:set_crossfeed(on)
    local b = parse_bool(on)
    if b == nil then return false, "crossfeed expects on/off" end
    return self:_commit(function() self.cfg.crossfeed_enabled = b end, {
        notify = { "Crossfeed 交叉馈送", b and "已开启" or "已关闭" },
    })
end

function E:set_crossfeed_strength(v)
    local x = num(v, nil)
    if x == nil then return false, "invalid crossfeed strength" end
    x = round(clamp(x, 0.05, 0.80), 3)
    return self:_commit(function() self.cfg.crossfeed_strength = x end, {})
end

function E:set_limiter(on)
    local b = parse_bool(on)
    if b == nil then return false, "limiter expects on/off" end
    return self:_commit(function() self.cfg.limiter_enabled = b end, {
        notify = { "前视限幅器（alimiter）", b and "已开启" or "已关闭" },
    })
end

function E:set_limiter_ceiling(db)
    local v = num(db, nil)
    if v == nil then return false, "invalid limiter ceiling" end
    v = round(clamp(v, -6, 0), 2)
    return self:_commit(function() self.cfg.limiter_ceiling_db = v end, {})
end

function E:retry()
    if self.cfg.bitperfect then
        return self:set_bitperfect(true)
    end
    if self.cfg.exclusive or self.cfg.degraded then
        return self:set_exclusive(true)
    end
    self:_notify("audio", "WASAPI 独占", "当前没有待重试的独占请求")
    return false, "no exclusive request to retry"
end

-- ---------------------------------------------------------------- command / dump / runtime

function E:get_dump()
    self:sync_telemetry()
    local mpv = {}
    local props = {
        "audio-device", "audio-device-list", "audio-exclusive", "gapless-audio",
        "audio-spdif", "audio-channels", "audio-swresample-o", "audio-samplerate",
        "audio-format", "replaygain", "replaygain-preamp", "replaygain-fallback",
        "replaygain-clip", "video-sync", "volume", "mute",
        "audio-pitch-correction", "current-ao", "audio-params",
        "audio-out-params", "af", "lavfi-complex", "audio-fallback-to-null",
    }
    for i = 1, #props do
        local p = props[i]
        local ok, v = pcall(mp.get_property_native, p)
        if ok then mpv[p] = deep_copy(v) end
    end
    return {
        cfg = deep_copy(self.cfg),
        status = deep_copy(self.status),
        mpv = mpv,
        prefs_path = self:_prefs_file(),
        runtime = {
            context = self._context,
            trial = deep_copy(self._trial),
            snapshot = deep_copy(self._snapshot),
            filter_sig = self._filter_sig,
            ao_log = deep_copy(self._ao_log),
            bp_verified = self._bp_verified,
            exclusive_before = self.exclusive_before,
            degraded = self.cfg.degraded,
            downgrade_reason = self._downgrade_reason,
            trial_gen = self._trial_gen,
        },
    }
end

local function parse_eqgain_value(value, fallback_band)
    if type(value) == "table" then
        local band = num(value.band or value.idx or value.index, fallback_band)
        local db = num(value.db or value.gain or value.value, nil)
        return band, db
    end
    if type(value) == "string" then
        local a, b = value:match("^%s*([+-]?[%d%.]+)%s*[,;:/%s]%s*([+-]?[%d%.]+)%s*$")
        if a and b then return tonumber(a), tonumber(b) end
        local named_band = value:match("band%s*=%s*([+-]?[%d%.]+)")
        local named_db = value:match("db%s*=%s*([+-]?[%d%.]+)") or value:match("gain%s*=%s*([+-]?[%d%.]+)")
        if named_db then return tonumber(named_band or fallback_band), tonumber(named_db) end
        return fallback_band, tonumber(value)
    end
    return fallback_band, tonumber(value)
end

function E:handle_command(key, value)
    local k = string.lower(trim(tostring(key or "")))
    self:_log("cmd key=%s value=%s", k, tostring(value))
    if k == "" then return false, "empty command" end

    local function bool_arg(current)
        local b = parse_bool(value)
        if b == nil and value == nil then b = not current end
        if b == nil then return nil, "expected on/off/yes/no/true/false/1/0" end
        return b, nil
    end

    if k == "device" then
        return self:set_device(value)
    elseif k == "exclusive" then
        local b, err = bool_arg(self.cfg.exclusive == true)
        if b == nil then return false, err end
        return self:set_exclusive(b)
    elseif k == "bitperfect" then
        local b, err = bool_arg(self.cfg.bitperfect == true)
        if b == nil then return false, err end
        return self:set_bitperfect(b)
    elseif k == "gapless" then
        local b, err = bool_arg(self.cfg.gapless == true)
        if b == nil then return false, err end
        return self:set_gapless(b)
    elseif k == "spdif" then
        local b, err = bool_arg(self.cfg.spdif == true)
        if b == nil then return false, err end
        return self:set_spdif(b)
    elseif k == "channel" or k == "channel_mode" then
        return self:set_channel_mode(value)
    elseif k == "resample" or k == "resample_mode" then
        return self:set_resample_mode(value)
    elseif k == "rate" or k == "target_rate" then
        return self:set_target_rate(value)
    elseif k == "format" or k == "output_format" then
        return self:set_output_format(value)
    elseif k == "replaygain" then
        return self:set_replaygain(value)
    elseif k == "preamp" or k == "replaygain_preamp" then
        return self:set_replaygain_preamp(value)
    elseif k == "fallback" or k == "replaygain_fallback" then
        return self:set_replaygain_fallback(value)
    elseif k == "rgclip" or k == "replaygain_clip" then
        local b, err = bool_arg(self.cfg.replaygain_clip == true)
        if b == nil then return false, err end
        return self:set_replaygain_clip(b)
    elseif k == "eq" or k == "eq_enabled" then
        local b, err = bool_arg(self.cfg.eq_enabled == true)
        if b == nil then return false, err end
        return self:set_eq_enabled(b)
    elseif k == "preset" or k == "eq_preset" then
        return self:set_eq_preset(value)
    elseif k == "band" or k == "eq_band" then
        return self:select_eq_band(value)
    elseif k == "eqgain" or k == "set_eq_band" then
        local band, db = parse_eqgain_value(value, self.cfg.eq_band)
        return self:set_eq_band(band, db)
    elseif k == "reset" or k == "eq_reset" then
        return self:reset_eq()
    elseif k == "import" or k == "import_feq" then
        if type(value) ~= "string" then return false, "expected .feq path" end
        return self:import_feq_file(value)
    elseif k == "crossfeed" then
        local b, err = bool_arg(self.cfg.crossfeed_enabled == true)
        if b == nil then return false, err end
        return self:set_crossfeed(b)
    elseif k == "crossfeed_strength" then
        return self:set_crossfeed_strength(value)
    elseif k == "limiter" then
        local b, err = bool_arg(self.cfg.limiter_enabled == true)
        if b == nil then return false, err end
        return self:set_limiter(b)
    elseif k == "limiter_ceiling" then
        return self:set_limiter_ceiling(value)
    elseif k == "refresh" then
        return self:refresh_devices(false)
    elseif k == "retry" then
        return self:retry()
    elseif k == "dump" or k == "get_dump" then
        local d = self:get_dump()
        local ok, json = pcall(utils.format_json, d)
        if ok and type(json) == "string" then
            json = json:gsub("[\r\n]+", " ")
            pcall(mp.msg.warn, "[audio] dump " .. json)
        else
            pcall(mp.msg.warn, "[audio] dump {}")
        end
        return d
    end
    return false, "unknown command"
end

-- ---------------------------------------------------------------- listeners / start

function E:_on_audio_params(v)
    self:sync_telemetry()
    self:_apply_format_from_source()
end

function E:_on_property_change(_name, _value)
    self:sync_telemetry()
end

function E:_register_log_listener()
    if self._log_registered then return end
    self._log_registered = true
    -- On mpv v0.42 the ao/wasapi "Accepted as ..." records are emitted at
    -- verbose level (the previous info-level assumption misses them). The
    -- event handler exits on the first prefix/text check for all unrelated
    -- verbose traffic and never re-emits non-audio messages.
    local ok = pcall(mp.enable_messages, "v")
    if not ok then pcall(mp.enable_messages, "info") end
    local okr, err = pcall(mp.register_event, "log-message", function(e)
        self:_on_log_message(e)
    end)
    if not okr then self:_log("log listener registration failed: %s", tostring(err)) end
end

function E:_register_observers()
    if self._observers_registered then return end
    self._observers_registered = true
    local function observe(name, kind, handler)
        local ok, err = pcall(mp.observe_property, name, kind, function(_, v)
            handler(v)
        end)
        if not ok then
            self:_log("observe_property failed prop=%s error=%s", name, tostring(err))
        end
    end
    observe("audio-params", "native", function(v) self:_on_audio_params(v) end)
    observe("audio-out-params", "native", function() self:_on_property_change() end)
    observe("audio-device", "native", function() self:_on_property_change() end)
    observe("audio-device-list", "native", function() self:refresh_devices(true) end)
    observe("current-ao", "native", function() self:_on_property_change() end)
    observe("af", "native", function() self:_on_property_change() end)
    observe("lavfi-complex", "native", function() self:_on_property_change() end)
    observe("replaygain", "native", function() self:_on_property_change() end)
    observe("audio-samplerate", "native", function() self:_on_property_change() end)
    observe("audio-exclusive", "native", function() self:_on_property_change() end)
    observe("audio-format", "native", function() self:_on_property_change() end)
end

function E:shutdown()
    if self._tick_timer then
        pcall(function() self._tick_timer:kill() end)
        self._tick_timer = nil
    end
    if self._eq_timer then
        pcall(function() self._eq_timer:kill() end)
        self._eq_timer = nil
    end
    self._eq_token = (self._eq_token or 0) + 1
    self._trial = nil
    if self._snapshot ~= nil then
        self:_restore_snapshot()
    end
    return true
end

function E:start()
    if self._started then return true end
    self._started = true
    self:load_prefs()
    self:_register_log_listener()
    self:_register_observers()
    self:refresh_devices(true)
    local ok, err = self:sync_context()
    self:_log("start version=%d device=%s devices=%d ok=%s%s",
        VERSION, tostring(self.cfg.device), #(self.status.devices or {}), tostring(ok),
        err and (" error=" .. tostring(err)) or "")
    return true
end

return M
