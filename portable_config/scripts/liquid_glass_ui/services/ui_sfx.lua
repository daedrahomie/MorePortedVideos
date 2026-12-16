--[[
  services/ui_sfx.lua
  LiquidGlass-MPV — easter-egg UI sound theme ("眼之徽记" 音效彩蛋).

  Playback goes through Win32 **MCI** (`mciSendStringW`) with one pre-opened
  `waveaudio` alias per sound. That buys real polyphony: a new hit no longer cuts
  the sound already in flight, only the same sound restarts (stop → play from 0).

  Volume is implemented by **PCM re-scaling**, not by `setaudio volume` — the
  waveaudio MCI device rejects that attribute on current Windows builds
  (MCIERR_INVALID_DEVICE_NAME / 261, measured on this machine). The engine keeps
  one pre-scaled copy per (sound, volume bucket) under %TEMP%\lg_mpv_sfx\ and
  re-binds the alias when the bucket changes, so the gain is scoped to this
  process only: it never touches the system mixer, mpv's audio or other apps.
  Gain granularity is 5% (21 buckets) and applies to sounds triggered after the
  change — a sound already in flight finishes at the level it started with.

  `PlaySoundW` remains as a per-file fallback if an alias fails to open.

  Everything here is a no-op unless `state.sfx_enabled == true` — the flag is
  flipped only by the two hidden emblem buttons (welcome page / drawer corner).

  Public API
  ----------
    M.init()                        resolve sound dir + winmm once (idempotent)
    M.ready()                       true when playback is actually possible
    M.dir()                         resolved sfx directory (diagnostics)
    M.names()                       sorted logical names that resolved on disk
    M.duration(logical)             seconds parsed from the WAV header (0 = n/a)
    M.set_volume(v)  M.volume()     easter-egg gain, 0..1 (process scoped)
    M.play(state, logical)          gated one-shot; returns duration or 0
    M.play_force(logical)           ungated one-shot; returns duration or 0
    M.status(logical)               "playing" / "stopped" / "" (diagnostics)
    M.diagnostics()                 snapshot table for tests / self-check
    M.close_all()                   release MCI aliases + temp copies
    M.wrap_dialogs(dialogs, state)  crate/chest/stone open→close choreography
    M.wrap_actions(actions, state)  per-action sounds + deferred quit
    M.click_sound(region_id)        generic click sound for a hit region id

  Runtime: mpv Lua (Lua 5.1 / LuaJIT). No `//`, no bitwise operators, no goto.
]]

local mp = require("mp")
local utils = require("mp.utils")
local msg = require("mp.msg")

local M = {}

-- ---------------------------------------------------------------------------
-- Logical name -> WAV file. The files are copies of NWN1 resrefs sitting in
-- portable_config/sfx/ (see sfx/README.txt for provenance).
-- ---------------------------------------------------------------------------

local FILE = {
    toggle    = "sdr_bardsong.wav",      -- emblem on/off (bard song, 4.26 s)
    hover     = "gui_radial_slect.wav",  -- pointer enters any clickable control
    ontop     = "gui_radial_open.wav",   -- window always-on-top
    mini      = "gui_prompt.wav",        -- mini floating window
    button    = "gui_button.wav",        -- generic dock / drawer click
    quit      = "gui_trapdisarm.wav",    -- quit jingle (player exits when it ends)
    advanced  = "gui_picklockopen.wav",  -- advanced settings window
    drawerop  = "as_sw_drawerop1.wav",   -- right drawer slides open
    drawercl  = "as_sw_drawercl1.wav",   -- right drawer closes
    files_op  = "as_sw_crateop1.wav",    -- 打开文件…
    files_cl  = "as_sw_cratecl1.wav",
    folder_op = "as_sw_chestop1.wav",    -- 打开文件夹…
    folder_cl = "as_sw_chestcl1.wav",
    url_op    = "as_sw_stonelk1.wav",    -- 打开网络流…
    url_cl    = "as_sw_stonecl1.wav",
}

-- ---------------------------------------------------------------------------
-- WAV header — exact duration, so the quit jingle can finish before exit
-- ---------------------------------------------------------------------------

local function u16(s, i) return string.byte(s, i) + string.byte(s, i + 1) * 256 end
local function u32(s, i)
    return string.byte(s, i) + string.byte(s, i + 1) * 256
        + string.byte(s, i + 2) * 65536 + string.byte(s, i + 3) * 16777216
end

--- Walks RIFF chunks and returns data_bytes / byte_rate.
local function wav_info(path)
    local f = io.open(path, "rb")
    if not f then return 0 end
    local head = f:read(12)
    if type(head) ~= "string" or #head < 12 or head:sub(1, 4) ~= "RIFF"
        or head:sub(9, 12) ~= "WAVE" then
        f:close()
        return 0
    end
    local byte_rate, data_bytes = nil, nil
    for _ = 1, 24 do
        local ch = f:read(8)
        if type(ch) ~= "string" or #ch < 8 then break end
        local id = ch:sub(1, 4)
        local size = u32(ch, 5)
        if id == "fmt " then
            local body = f:read(size)
            if type(body) ~= "string" or #body < 12 then break end
            byte_rate = u32(body, 9)
            if byte_rate == 0 then
                if #body < 16 then break end
                local sr = u32(body, 5)
                local chn = u16(body, 3)
                local bits = u16(body, 15)
                byte_rate = math.floor(sr * chn * bits / 8)
            end
            if size % 2 == 1 then f:read(1) end
        elseif id == "data" then
            data_bytes = size
            break
        else
            f:seek("cur", size + (size % 2))
        end
    end
    f:close()
    if not data_bytes or not byte_rate or byte_rate <= 0 then return 0 end
    return data_bytes / byte_rate
end

-- ---------------------------------------------------------------------------
-- winmm: MCI (primary) + PlaySound (per-file fallback)
-- ---------------------------------------------------------------------------

local ffi, winmm, k32 = nil, nil, nil
do
    local ok_ffi, ffi_mod = pcall(require, "ffi")
    if ok_ffi and ffi_mod then
        pcall(ffi_mod.cdef, [[
            int PlaySoundW(const wchar_t *pszSound, void *hmod, unsigned int fdwSound);
            unsigned int mciSendStringW(const wchar_t *lpszCommand, wchar_t *lpszReturnString,
                                        unsigned int cchReturn, void *hwndCallback);
            int MultiByteToWideChar(unsigned int CodePage, unsigned int dwFlags,
                                    const char *lpMultiByteStr, int cbMultiByte,
                                    wchar_t *lpWideCharStr, int cchWideChar);
        ]])
        local ok1, m1 = pcall(ffi_mod.load, "winmm")
        local ok2, m2 = pcall(ffi_mod.load, "kernel32")
        if ok1 and ok2 and m1 and m2 then
            ffi, winmm, k32 = ffi_mod, m1, m2
        end
    end
end

--- UTF-8 Lua string -> NUL-terminated wchar_t buffer (CP_UTF8 = 65001).
local function to_wchars(path)
    if not ffi or not k32 then return nil end
    local n = k32.MultiByteToWideChar(65001, 0, path, #path, nil, 0)
    if n <= 0 then return nil end
    local buf = ffi.new("wchar_t[?]", n + 1)
    if k32.MultiByteToWideChar(65001, 0, path, #path, buf, n) <= 0 then return nil end
    buf[n] = 0
    return buf
end

--- wchar_t buffer -> Lua string (ASCII-safe: MCI answers are plain ASCII).
local function from_wchars(buf, maxn)
    local out, n = {}, 0
    for i = 0, maxn - 1 do
        local c = buf[i]
        if c == 0 then break end
        n = n + 1
        out[n] = string.char(c % 256)
    end
    return table.concat(out)
end

local PLAY_FLAGS = 0x00020003 -- SND_FILENAME | SND_ASYNC | SND_NODEFAULT
local RET_LEN = 128

--- mciSendStringW wrapper: returns (rc, return_string).
local function mci(cmd)
    if not winmm then return -1, "" end
    local wcmd = to_wchars(cmd)
    if not wcmd then return -1, "" end
    local ret = ffi.new("wchar_t[?]", RET_LEN)
    local rc = winmm.mciSendStringW(wcmd, ret, RET_LEN - 1, nil)
    local out = ""
    if rc == 0 then out = from_wchars(ret, RET_LEN) end
    return rc, out
end

-- ---------------------------------------------------------------------------
-- Volume buckets: pre-scaled PCM copies under %TEMP%\lg_mpv_sfx\
-- ---------------------------------------------------------------------------

local VOL_STEPS = 20            -- 20 buckets => 5% granularity (0%, 5%, … 100%)

local function is_file(p)
    local ok, info = pcall(utils.file_info, p)
    return ok and info ~= nil
end

--- Base directory that holds the generated volume copies, with a trailing "\".
--- The process temp dir is preferred; the portable cache dir is the fallback so
--- a locked-down %TEMP% cannot silently pin the easter egg at 100%. No directory
--- is created (subprocess spawning is unavailable in some environments) — the
--- copies live directly in an existing writable directory.
local TMP_BASE = nil
local tmp_checked = false
local GENERATED = {}

local function tmp_base()
    if tmp_checked then return TMP_BASE end
    tmp_checked = true
    local cand = {}
    local t = os.getenv("TEMP") or os.getenv("TMP")
    if type(t) == "string" and t ~= "" then cand[#cand + 1] = t end
    local ok, cache = pcall(mp.command_native, { "expand-path", "~~/cache/" })
    if ok and type(cache) == "string" and cache ~= "" then cand[#cand + 1] = cache end
    for i = 1, #cand do
        local base = (cand[i]:gsub("/", "\\"):gsub("\\+$", "")) .. "\\"
        local probe = base .. "lgvol_probe.tmp"
        local f = io.open(probe, "wb")
        if f then
            f:write("x")
            f:close()
            pcall(os.remove, probe)
            TMP_BASE = base
            return TMP_BASE
        end
    end
    msg.warn("[sfx] no writable temp dir — volume stays at 100%")
    return nil
end

--- Scale a 16-bit PCM WAV by `gain` (0..1) into `dst`. Returns true on success.
local function write_scaled(src_path, dst_path, gain)
    local f = io.open(src_path, "rb")
    if not f then return false end
    local data = f:read("*a")
    f:close()
    if type(data) ~= "string" or #data < 12 then return false end
    if data:sub(1, 4) ~= "RIFF" or data:sub(9, 12) ~= "WAVE" then
        return false
    end

    local pos = 13
    local data_off, data_size = nil, nil
    local fmt_ok = false
    while pos + 7 <= #data do
        local id = data:sub(pos, pos + 3)
        local size = u32(data, pos + 4)
        local body = pos + 8
        if body + size - 1 > #data then return false end
        if id == "fmt " then
            if size < 16 then return false end
            local audio_format = u16(data, body)
            local bits = u16(data, body + 14)
            if audio_format ~= 1 or bits ~= 16 then return false end
            fmt_ok = true
        elseif id == "data" then
            data_off = body                -- first sample byte (1-based)
            data_size = size
            break
        end
        pos = body + size + (size % 2)
    end
    if not fmt_ok or not data_off then return false end

    local samples = math.floor(data_size / 2)
    if samples <= 0 then return false end

    local body
    if gain >= 0.999 then
        body = data
    else
        if not ffi then return false end
        local src = ffi.new("int16_t[?]", samples)
        ffi.copy(src, data:sub(data_off, data_off + samples * 2 - 1), samples * 2)
        local g = gain
        for i = 0, samples - 1 do
            local v = src[i] * g
            if v > 32767 then v = 32767 elseif v < -32768 then v = -32768 end
            src[i] = v
        end
        body = data:sub(1, data_off - 1) .. ffi.string(src, samples * 2)
            .. data:sub(data_off + samples * 2)
    end

    local w = io.open(dst_path, "wb")
    if not w then return false end
    local ok_w, write_res = pcall(function() return w:write(body) end)
    local ok_c, close_res = pcall(function() return w:close() end)
    if not ok_w or not write_res or not ok_c or not close_res then
        pcall(os.remove, dst_path)
        return false
    end
    return true
end

local function bucket_of(v)
    if v < 0 then v = 0 elseif v > 1 then v = 1 end
    local b = math.floor(v * VOL_STEPS + 0.5)
    if b < 0 then b = 0 elseif b > VOL_STEPS then b = VOL_STEPS end
    return b
end

-- ---------------------------------------------------------------------------
-- Sound table resolution
-- ---------------------------------------------------------------------------

local SOUNDS = {}   -- logical -> { path, dur, alias, mci, buf, bucket, cur }
local DIR = nil
local inited = false
local volume = 0.80 -- 0..1

local function resolve_dir()
    local cand = {}
    local ok, expanded = pcall(mp.command_native, { "expand-path", "~~/sfx/" })
    if ok and type(expanded) == "string" and expanded ~= "" then
        cand[#cand + 1] = expanded
    end
    local cfg = mp.find_config_file(".")
    if type(cfg) == "string" and cfg ~= "" then
        cand[#cand + 1] = cfg .. "/sfx/"
    end
    for i = 1, #cand do
        local d = cand[i]
        if d:sub(-1) ~= "/" and d:sub(-1) ~= "\\" then d = d .. "/" end
        if is_file(d .. "gui_button.wav") then return d end
    end
    return nil
end

--- Bind one alias to the copy matching `bucket` (opening it if needed).
local function bind(ent, bucket)
    if ent.mci and ent.bucket == bucket then return true end
    if ent.mci then
        mci("close " .. ent.alias)
        ent.mci = false
    end
    local path = ent.path
    if bucket < VOL_STEPS then
        local base = tmp_base()
        if base then
            local p = base .. string.format("lgvol%02d_%s.wav", bucket, ent.name)
            if not is_file(p) then
                if not write_scaled(ent.path, p, bucket / VOL_STEPS) then p = ent.path end
            end
            if p ~= ent.path and is_file(p) then
                path = p
                if not GENERATED[p] then GENERATED[p] = true end
            end
        end
    end
    local rc = mci('open "' .. path:gsub("/", "\\") .. '" type waveaudio alias ' .. ent.alias)
    if rc == 0 then
        ent.mci = true
        ent.bucket = bucket
        ent.cur = path
        return true
    end
    -- MCI refused this file: degrade to the single-voice fallback
    ent.buf = ent.buf or to_wchars(ent.path)
    return false
end

function M.init()
    if inited then return M.ready() end
    inited = true
    DIR = resolve_dir()
    if not DIR then
        msg.verbose("[sfx] sound directory not found (~~/sfx/)")
        return false
    end
    local opened = 0
    for logical, fname in pairs(FILE) do
        local path = DIR .. fname
        if is_file(path) then
            local ent = {
                name = logical,
                path = path,
                dur = wav_info(path),
                alias = "lg_sfx_" .. logical,
                mci = false,
                bucket = -1,
            }
            SOUNDS[logical] = ent
            -- warm the alias against the untouched original: no temp copies are
            -- written until the first actual playback at a reduced volume
            if winmm and bind(ent, VOL_STEPS) then opened = opened + 1 end
        else
            msg.warn("[sfx] missing sound file: " .. path)
        end
    end
    msg.verbose(string.format("[sfx] ready=%s dir=%s mci=%d volume=%d/%d",
        tostring(winmm ~= nil and opened > 0), tostring(DIR), opened,
        bucket_of(volume), VOL_STEPS))
    return winmm ~= nil and opened > 0
end

function M.ready()
    return winmm ~= nil and DIR ~= nil
end

function M.dir() return DIR end

function M.names()
    local out = {}
    for k in pairs(SOUNDS) do out[#out + 1] = k end
    table.sort(out)
    return out
end

function M.duration(logical)
    M.init()
    local ent = SOUNDS[logical]
    return ent and ent.dur or 0
end

-- ---------------------------------------------------------------------------
-- Volume — process scoped (pre-scaled PCM copies), 5% granularity
-- ---------------------------------------------------------------------------

function M.set_volume(v)
    v = tonumber(v)
    if not v or v ~= v then v = volume end
    if v < 0 then v = 0 elseif v > 1 then v = 1 end
    volume = v
    -- existing aliases keep playing at their current level; the next trigger
    -- re-binds to the new bucket inside play_force()
    return volume
end

function M.volume() return volume end

-- ---------------------------------------------------------------------------
-- Playback
-- ---------------------------------------------------------------------------

function M.play_force(logical)
    M.init()
    local ent = SOUNDS[logical]
    if not ent then return 0 end
    local started = false
    if winmm and bind(ent, bucket_of(volume)) then
        -- only THIS sound restarts; every other alias keeps running
        local rc = mci("play " .. ent.alias .. " from 0")
        started = (rc == 0)
    end
    if not started and winmm then
        if not ent.buf then ent.buf = to_wchars(ent.path) end
        if ent.buf then
            local ok, res = pcall(winmm.PlaySoundW, ent.buf, nil, PLAY_FLAGS)
            started = ok and res ~= 0
        end
    end
    msg.verbose(string.format("[sfx] %s%.3fs %s (bucket %d, %s)",
        started and "play " or "FAIL ", ent.dur, logical, bucket_of(volume),
        tostring(ent.cur and ent.cur:match("([^\\/]+)$") or "?")))
    if not started then return 0 end
    return ent.dur
end

--- Gated one-shot: silent unless the easter egg is armed.
function M.play(state, logical)
    if type(state) ~= "table" or state.sfx_enabled ~= true then return 0 end
    return M.play_force(logical)
end

--- MCI device mode for a sound ("playing" / "stopped" / "" when unavailable).
function M.status(logical)
    M.init()
    local ent = SOUNDS[logical]
    if not ent or not ent.mci then return "" end
    local rc, out = mci("status " .. ent.alias .. " mode")
    if rc ~= 0 then return "" end
    return out
end

--- Snapshot for the docs' 30-second self-check and for automated tests.
function M.diagnostics()
    M.init()
    local d = {
        dir = DIR, volume = volume, bucket = bucket_of(volume),
        mci_aliases = 0, fallback = 0, playing = {},
    }
    for k, ent in pairs(SOUNDS) do
        if ent.mci then d.mci_aliases = d.mci_aliases + 1
        elseif ent.buf then d.fallback = d.fallback + 1 end
        if M.status(k) == "playing" then d.playing[#d.playing + 1] = k end
    end
    table.sort(d.playing)
    return d
end

--- Release every MCI alias and drop the generated volume copies.
function M.close_all()
    for _, ent in pairs(SOUNDS) do
        if ent.mci then pcall(mci, "close " .. ent.alias) end
        ent.mci = false
        ent.bucket = -1
    end
    for path in pairs(GENERATED) do
        pcall(os.remove, path)
    end
    GENERATED = {}
end

pcall(mp.register_event, "shutdown", function() M.close_all() end)

-- ---------------------------------------------------------------------------
-- Generic click bus — decides whether a hit region sounds like a UI button
-- ---------------------------------------------------------------------------

-- Regions that must not play the generic click: the drawer card itself is a
-- background catcher, both emblems own their own jingle, and the four "advanced
-- settings" buttons answer with gui_picklockopen via wrap_actions().
local CLICK_SKIP = {
    drawer_bg        = true,
    lg_welcome_eye   = true,
    lg_drawer_eye    = true,
    drawer_audio_adv = true,
    drawer_sub_adv   = true,
    drawer_video_adv = true,
    drawer_tools_adv = true,
}

function M.click_sound(region_id)
    if type(region_id) ~= "string" or region_id == "" then return nil end
    if CLICK_SKIP[region_id] then return nil end
    if region_id:sub(1, 5) == "dock_" then return "button" end
    if region_id:sub(1, 7) == "drawer_" then return "button" end
    if region_id:sub(1, 12) == "lg_shortcut_" then
        -- Modal shortcut manager: every interactive chip/row/button uses the
        -- same click sound as regular menus. Its full-screen click catcher
        -- and scroll background are not buttons.
        if region_id == "lg_shortcut_blocker" or region_id == "lg_shortcut_list_bg" then
            return nil
        end
        return "button"
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- "Is this hit region a button?" — decides the hover chirp
--
-- A button must own a real `on_click`. That single test already excludes every
-- slider (they only register `on_down`/`on_drag`) and the window drag strips
-- (`on_dbl`), while keeping pill-less row controls such as playlist rows and the
-- search box. Two families still have to be filtered by id because they carry a
-- click handler for swallowing/among panel duties:
--   * `*_bg` — `dock_bg` registers an empty `on_click` to eat clicks that would
--     otherwise fall through to the video, and `drawer_bg` is the panel catcher.
--     Without this filter, sliding off a button onto the panel replays the chirp.
--   * the context-menu blockers, which exist to dismiss the menu on outside click.
-- ---------------------------------------------------------------------------

local function is_noise_region(id)
    if id:sub(-3) == "_bg" then return true end
    if id:sub(1, 16) == "lg_menu_blocker" then return true end
    if id == "lg_shortcut_blocker" then return true end
    if id == "lg_startup_blocker" then return true end
    return false
end

function M.is_button_region(region)
    if type(region) ~= "table" then return false end
    local id = region.id
    if type(id) ~= "string" or id == "" then return false end
    if is_noise_region(id) then return false end
    -- plain controls: a real click handler
    if type(region.on_click) == "function" then return true end
    -- draggable list rows: no on_click, but they own the whole down/drag/up/dbl
    -- gesture. Sliders never register on_dbl and window drag strips never
    -- register on_drag, so this pair isolates rows exactly.
    if type(region.on_dbl) == "function" and type(region.on_drag) == "function" then
        return true
    end
    return false
end

-- ---------------------------------------------------------------------------
-- Dialog choreography: crate / chest / stone lever open, then close on success
-- ---------------------------------------------------------------------------

local DIALOG_SOUND = {
    open_files  = { "files_op",  "files_cl" },
    open_folder = { "folder_op", "folder_cl" },
    open_url    = { "url_op",    "url_cl" },
}

--- Returns a shallow proxy of `dialogs` whose three pickers play their two-stage
--- sound. Signature-compatible with both `fn(cb)` and `fn(dialogs, cb)` callers.
--- The closing sound fires on **every** return, including a cancelled dialog: the
--- crate/chest/stone lid slams shut either way, so a cancel still feels answered.
function M.wrap_dialogs(dialogs, state)
    if type(dialogs) ~= "table" then return dialogs end
    local proxy = {}
    for k, v in pairs(dialogs) do proxy[k] = v end
    for mode, snd in pairs(DIALOG_SOUND) do
        local orig = dialogs[mode]
        if type(orig) == "function" then
            proxy[mode] = function(a, b)
                local cb = (type(a) == "function" and a)
                    or (type(b) == "function" and b)
                    or nil
                if type(state) ~= "table" or state.sfx_enabled ~= true then
                    return orig(cb)
                end
                -- Call orig first: a refused single-flight start returns false
                -- without invoking the wrapper, so neither sound should play.
                local started = orig(function(res, ...)
                    M.play_force(snd[2])
                    if cb then cb(res, ...) end
                end)
                if started == false then return false end
                M.play_force(snd[1])
                return started
            end
        end
    end
    return proxy
end

-- ---------------------------------------------------------------------------
-- Action wrapper: per-method jingle + "let the jingle finish before quitting"
-- ---------------------------------------------------------------------------

local ACTION_SOUND = {
    toggle_ontop           = "ontop",
    toggle_mini_mode       = "mini",
    open_advanced_settings = "advanced",
}

function M.wrap_actions(actions, state)
    if type(actions) ~= "table" then return actions end
    local cached = {}
    local proxy = {}
    setmetatable(proxy, {
        __index = function(_, key)
            local v = actions[key]
            if type(v) ~= "function" then return v end
            if cached[key] then return cached[key] end

            local wrapped
            if key == "quit" then
                wrapped = function(self, ...)
                    if type(state) ~= "table" or state.sfx_enabled ~= true then
                        return v(self, ...)
                    end
                    if state.sfx_quitting then return true end
                    local dur = M.play_force("quit")
                    if dur <= 0 then return v(self, ...) end
                    state.sfx_quitting = true
                    local n, args = select("#", ...), { ... }
                    -- leave a hair of tail so the last sample is never clipped
                    mp.add_timeout(dur + 0.10, function()
                        v(self, unpack(args, 1, n))
                    end)
                    return true
                end
            else
                local snd = ACTION_SOUND[key]
                if not snd then return v end
                wrapped = function(self, ...)
                    M.play(state, snd)
                    return v(self, ...)
                end
            end
            cached[key] = wrapped
            return wrapped
        end,
    })
    return proxy
end

return M
