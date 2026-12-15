--[[
    liquid_glass_ui / services / playlist_manager.lua

    PotPlayer-faithful Playlist Engine: multi-album tabs with JSON persistence,
    auto-load of sibling files on playback start, PotPlayer selection model,
    drag reorder / move up-down, in-place sorting that never restarts playback,
    dedupe + missing-file cleanup, search filter, M3U/M3U8/PLS/DPL import and
    export, Explorer reveal, and the PotPlayer right-click menu tree.

    Usage:
        local playlist_manager = require("services.playlist_manager")
        local pm = playlist_manager.new(state, actions, dialogs, toast_cb)
        pm:load_albums()
        mp.register_event("file-loaded", function() pm:on_file_loaded(mp.get_property("path")) end)

    Dependencies (injected, never required directly so the module stays testable):
        state    shared UI state table (main.lua)
        actions  services/media_actions.lua instance
        dialogs  services/dialogs.lua module (dot-style functions)

    Index conventions
    -----------------
    * Public indices (selection, move_item, filter_list.orig_pos) are 0-based
      positions inside the *filtered* playlist view (`state.playlist`), i.e. the
      list the drawer renders. mpv's internal idle "aurora" placeholder entry is
      filtered out exactly like main.lua does.
    * Every mpv command (playlist-move / playlist-remove / playlist-play-index)
      receives 0-based *raw* mpv playlist indices, resolved live from
      `mp.get_property_native("playlist")` so no stale cache is ever used.

    Lua 5.1 / LuaJIT only. No `//`, no bitwise operators, no `goto`.
]]

local mp = require("mp")
local utils = require("mp.utils")

local M = {}
local PM = {}
PM.__index = PM

-- ---------------------------------------------------------------- constants

local ALBUMS_SUBDIR = "watch_later"
local ALBUMS_FILE = "lg_playlists.json"
local EXPORT_SUBDIR = "playlists"

local DEFAULT_ALBUM_ID = "default"
local DEFAULT_ALBUM_NAME = "默认专辑"
local ALBUMS_VERSION = 1

local AUTO_LOAD_ORDER = { "similar", "folder", "single" }
local AUTO_LOAD_LABEL = {
    similar = "相似文件",
    folder = "同文件夹全部",
    single = "仅当前文件",
}
local AUTO_LOAD_HINT = {
    similar = "自动载入同目录同名剧集",
    folder = "自动载入同目录全部媒体",
    single = "只播放当前文件",
}

local SORT_LABEL = {
    name_asc = "按名称升序",
    name_desc = "按名称降序",
    mtime_desc = "按修改时间 (新→旧)",
    mtime_asc = "按修改时间 (旧→新)",
    size_desc = "按文件大小 (大→小)",
    size_asc = "按文件大小 (小→大)",
    ext_asc = "按扩展名",
    shuffle = "随机打乱",
    reverse = "反转列表",
}

local PLAYLIST_EXT = { m3u = true, m3u8 = true, pls = true, dpl = true }

local AUDIO_EXT = {
    mp3 = true, flac = true, wav = true, aac = true, ogg = true, m4a = true,
    opus = true, wma = true, ape = true, dts = true, mka = true, alac = true,
    aiff = true, aif = true, wv = true, tta = true, amr = true, ac3 = true,
    dtshd = true, midi = true, mid = true, ra = true, tak = true,
    cue = true, dsf = true, dff = true, m4b = true, oga = true, eac3 = true,
    mpc = true, adts = true,
}

local VIDEO_EXT = {
    mp4 = true, mkv = true, avi = true, mov = true, webm = true, flv = true,
    ts = true, m2ts = true, mts = true, wmv = true, rmvb = true, rm = true,
    m4v = true, mpg = true, mpeg = true, vob = true, ogv = true, ogm = true,
    ["3gp"] = true, ["3g2"] = true, divx = true, asf = true, m2v = true,
    f4v = true, mxf = true, y4m = true, dv = true, wtv = true, hevc = true,
}

local URL_SCHEMES = {
    "av://", "edl://", "memory://", "http://", "https://", "rtmp://",
    "rtmps://", "rtsp://", "rtsps://", "ftp://", "smb://", "mms://",
    "udp://", "rtp://", "dvd://", "bd://", "bluray://", "lavfi://",
}

local AURORA_PREFIX = "av://lavfi:color=c=black:s=64x36"

-- ---------------------------------------------------------------- primitives

local floor, max, min = math.floor, math.max, math.min
local fmt = string.format

local function n(v, def)
    local x = tonumber(v)
    if x == nil or x ~= x then
        return def
    end
    return x
end

local function trim(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:match("^%s*(.-)%s*$")) or ""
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
    local q = p:gsub("[/\\]+$", "")
    local d = q:match("^(.*)[/\\][^/\\]+$")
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

local function ext_of(p)
    if type(p) ~= "string" then
        return ""
    end
    local e = p:match("%.([^%.\\/]+)$")
    if not e then
        return ""
    end
    return e:lower()
end

--- Referenced source-audio basenames from sibling .cue sheets (lower-case keys).
local function cue_reference_map(dir)
    local refs = {}
    if type(dir) ~= "string" or dir == "" then
        return refs
    end
    local entries = utils.readdir(dir, "files")
    if type(entries) ~= "table" then
        return refs
    end
    for i = 1, #entries do
        local name = entries[i]
        if type(name) == "string" and ext_of(name) == "cue" then
            local f = io.open(join(dir, name), "rb")
            if f then
                local data = f:read("*a") or ""
                f:close()
                if data:sub(1, 3) == "\239\187\191" then
                    data = data:sub(4)
                end
                for line in (data .. "\n"):gmatch("([^\r\n]*)[\r\n]") do
                    local ref = line:match('^%s*[Ff][Ii][Ll][Ee]%s+"([^"]+)"')
                    if not ref then
                        ref = line:match("^%s*[Ff][Ii][Ll][Ee]%s+([^%s]+)")
                    end
                    if ref and ref ~= "" then
                        refs[basename(ref):lower()] = true
                    end
                end
            end
        end
    end
    return refs
end

--- A non-CUE audio path that a sibling CUE already represents.
local function cue_referenced_by_siblings(path)
    local e = ext_of(path)
    if type(path) ~= "string" or e == "cue" or not AUDIO_EXT[e] then
        return false
    end
    local dir = dirname(path)
    if not dir then
        return false
    end
    return cue_reference_map(dir)[basename(path):lower()] == true
end

local function strip_ext(name)
    local s = tostring(name or "")
    local stripped = s:gsub("%.([^%.\\/]+)$", "")
    return stripped
end

local function expand(rel)
    local ok, p = pcall(mp.command_native, { "expand-path", rel })
    if ok and type(p) == "string" and p ~= "" then
        return p
    end
    return nil
end

--- Config root, robust against --no-config (where "~~/" expands to "" or stays literal).
local function config_dir()
    local d = expand("~~/")
    if d and d ~= "" and not d:find("~~", 1, true) then
        d = d:gsub("[/\\]+$", ""):gsub("[/\\]%.$", "")
        if d ~= "" then
            return d
        end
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
    if not dir or dir == "" then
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

local function is_stream(path)
    if type(path) ~= "string" or path == "" then
        return true
    end
    local lower = path:lower()
    for i = 1, #URL_SCHEMES do
        local prefix = URL_SCHEMES[i]
        if lower:sub(1, #prefix) == prefix then
            return true
        end
    end
    return false
end

local function display_name(path, title)
    local p = tostring(path or "")
    if is_stream(p) then
        local t = trim(tostring(title or ""))
        if t ~= "" then
            return t
        end
    end
    local b = basename(p)
    if b ~= "" then
        return b
    end
    local t = trim(tostring(title or ""))
    return (t ~= "" and t) or p
end

local function is_aurora(path)
    return type(path) == "string" and path:find(AURORA_PREFIX, 1, true) ~= nil
end

local function norm_path(p)
    if type(p) ~= "string" then
        return ""
    end
    local s = p:gsub("/", "\\")
    s = s:gsub("\\+", "\\")
    return s:lower()
end

local function same_path(a, b)
    if type(a) ~= "string" or type(b) ~= "string" then
        return false
    end
    return norm_path(a) == norm_path(b)
end

--- Defensive de-dup for scanned lists: keep CUE, hide its referenced audio,
--- and always retain the currently playing item. Videos are untouched.
local function strip_cue_referenced_audio(files, dir, current_path)
    local refs = cue_reference_map(dir)
    local out = {}
    if type(files) ~= "table" then
        return out
    end
    for i = 1, #files do
        local f = files[i]
        if type(f) == "string" and f ~= "" then
            local is_current = type(current_path) == "string" and same_path(f, current_path)
            local e = ext_of(f)
            local is_referenced = e ~= "cue" and AUDIO_EXT[e] and refs[basename(f):lower()] == true
            if is_current or not is_referenced then
                out[#out + 1] = f
            end
        end
    end
    return out
end

--- JSON string escaping (UTF-8 passthrough, control chars / quote / backslash escaped).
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
        return fmt("\\u%04x", c:byte())
    end)
    return s
end

M.json_escape = json_escape

-- ---------------------------------------------------------------- natural sort

--- Natural, case-insensitive comparison: "E02" sorts before "E10".
--- @return number -1 | 0 | 1
local function natural_compare(a, b)
    a = tostring(a or "")
    b = tostring(b or "")
    if a == b then
        return 0
    end

    local i, j = 1, 1
    local la, lb = #a, #b

    while i <= la and j <= lb do
        local ca, cb = a:sub(i, i), b:sub(j, j)
        if ca:match("%d") and cb:match("%d") then
            local na = a:match("^%d+", i)
            local nb = b:match("^%d+", j)
            local va, vb = tonumber(na), tonumber(nb)
            if va ~= vb then
                return (va < vb) and -1 or 1
            end
            if #na ~= #nb then
                return (#na < #nb) and -1 or 1
            end
            i = i + #na
            j = j + #nb
        else
            local xa, xb = ca:lower(), cb:lower()
            if xa ~= xb then
                return (xa < xb) and -1 or 1
            end
            i = i + 1
            j = j + 1
        end
    end

    local ra, rb = la - i, lb - j
    if ra == rb then
        return 0
    end
    return (ra < rb) and -1 or 1
end

M.natural_compare = natural_compare

-- ---------------------------------------------------------------- stems

--- Strip bracket tags, episode markers and trailing numbering -> comparable stem.
local function normalized_stem(name)
    local s = strip_ext(basename(name)):lower()

    -- bracket tags: [..] (..) 【..】 （..） 「..」
    s = s:gsub("%[.-%]", " ")
    s = s:gsub("%(.-%)", " ")
    s = s:gsub("【.-】", " ")
    s = s:gsub("（.-）", " ")
    s = s:gsub("「.-」", " ")

    -- episode / season markers
    s = s:gsub("s%d+e%d+", " ")
    s = s:gsub("s%d+d%d+", " ")
    s = s:gsub("ep?%d+", " ")
    s = s:gsub("%d+[集话話期回]", " ")
    s = s:gsub("第%d+", " ")

    -- trailing numbers / separators (repeat: "foo - 01 - 02")
    for _ = 1, 3 do
        local t = s:gsub("[%s_%-%.%~]+%d*$", "")
        if t == s then
            break
        end
        s = t
    end

    s = s:gsub("[%s_%-%.]+", " ")
    return trim(s)
end

--- True when the bare file name is a pure episode number ("01.mp4", " 12 ").
local function is_numeric_stem(name)
    local base = strip_ext(basename(name))
    return base:match("^%s*%d+%s*$") ~= nil
end

--- Stem with every trailing number run removed ("show 1080p 2" -> "show 1080p").
local function series_core(stem)
    local s = stem
    for _ = 1, 4 do
        local t = s:gsub("[%s_%-%.%~]+%d*$", "")
        if t == s then
            break
        end
        s = t
    end
    if s == "" then
        return stem
    end
    return s
end

--- Two stems belong to the same series/set?
local function same_series(a, b)
    if a == "" or b == "" then
        return false
    end
    if a == b then
        return #a >= 2
    end

    local ca, cb = series_core(a), series_core(b)
    if ca ~= "" and ca == cb then
        return #ca >= 2
    end

    local shorter, longer = ca, cb
    if #shorter > #longer then
        shorter, longer = longer, shorter
    end
    if #shorter >= 2 and longer:sub(1, #shorter) == shorter then
        return true
    end

    return false
end

M.normalized_stem = normalized_stem
M.same_series = same_series

-- ---------------------------------------------------------------- dialogs bridge

local function call_scan(dlg, dir)
    if type(dlg) ~= "table" or type(dir) ~= "string" or dir == "" then
        return nil
    end
    local fn = dlg.scan_media
    if type(fn) ~= "function" then
        return nil
    end
    local ok, res = pcall(fn, dir)
    if ok and type(res) == "table" then
        return res
    end
    ok, res = pcall(fn, dlg, dir)
    if ok and type(res) == "table" then
        return res
    end
    return nil
end

local function invoke_dialog(dlg, names, cb)
    if type(dlg) ~= "table" then
        return false
    end
    for i = 1, #names do
        local fn = dlg[names[i]]
        if type(fn) == "function" then
            local ok = pcall(fn, cb)
            if ok then
                return true
            end
            ok = pcall(fn, dlg, cb)
            if ok then
                return true
            end
        end
    end
    return false
end

-- ---------------------------------------------------------------- construction

--- @param state table       shared UI state (main.lua `state`)
--- @param actions table     services/media_actions.lua instance
--- @param dialogs table     services/dialogs.lua module
--- @param toast_cb function toast_cb(icon, title, subtitle, progress) or nil
function M.new(state, actions, dialogs, toast_cb)
    local self = setmetatable({}, PM)
    self.state = (type(state) == "table") and state or {}
    self.actions = (type(actions) == "table") and actions or nil
    self.dialogs = (type(dialogs) == "table") and dialogs or nil
    self.toast = toast_cb
    self._suppress_until = 0
    self._shuffle_seq = 0
    self.album_switch_timer = nil
    self.album_switch_token = 0

    local st = self.state

    if type(st.pl_albums) ~= "table" then
        st.pl_albums = {
            { id = DEFAULT_ALBUM_ID, name = DEFAULT_ALBUM_NAME, items = {}, active_idx = 0 },
        }
    end
    if type(st.pl_active_album) ~= "string" or st.pl_active_album == "" then
        st.pl_active_album = DEFAULT_ALBUM_ID
    end
    if type(st.pl_selected) ~= "table" then
        st.pl_selected = {}
    end
    if st.pl_primary_sel ~= nil then
        st.pl_primary_sel = n(st.pl_primary_sel, nil)
    end
    if type(st.playlist_auto_load) ~= "string" then
        st.playlist_auto_load = "similar"
    end
    if type(st.playlist) ~= "table" then
        st.playlist = {}
    end
    if type(st.playlist_count) ~= "number" then
        st.playlist_count = #st.playlist
    end

    return self
end

function PM:_notify(icon, title, sub, prog)
    if self.toast then
        pcall(self.toast, icon, title, sub, prog)
    end
end

function PM:_call(method, ...)
    local a = self.actions
    if type(a) ~= "table" then
        return nil
    end
    local fn = a[method]
    if type(fn) ~= "function" then
        return nil
    end
    local ok, res = pcall(fn, a, ...)
    if ok then
        return res
    end
    return nil
end

--- Start a short suppression window: on_file_loaded / sync paths stand down.
function PM:_set_suppress(sec)
    local until_t = mp.get_time() + (n(sec, 0.4))
    if until_t > self._suppress_until then
        self._suppress_until = until_t
    end
    self.state.pl_autoload_busy = true
    pcall(function()
        mp.add_timeout(n(sec, 0.4) + 0.05, function()
            if mp.get_time() >= self._suppress_until then
                self.state.pl_autoload_busy = false
            end
        end)
    end)
end

function PM:_suppressed()
    if self.state.pl_autoload_busy then
        return true
    end
    return mp.get_time() < self._suppress_until
end

-- ---------------------------------------------------------------- raw playlist

function PM:_raw_playlist()
    local raw = mp.get_property_native("playlist")
    if type(raw) ~= "table" then
        return {}
    end
    return raw
end

--- Raw (0-based) mpv indices of the visible entries, in display order.
function PM:_filtered_raw_now()
    local raw = self:_raw_playlist()
    local out = {}
    for i = 1, #raw do
        local item = raw[i]
        if type(item) == "table" and not is_aurora(item.filename) then
            out[#out + 1] = i - 1
        end
    end
    return out
end

function PM:count()
    return #self:_filtered_raw_now()
end

--- 0-based filtered position -> 0-based raw mpv index (nil when out of range).
function PM:_pos_to_raw_now(pos0)
    local pos = n(pos0, nil)
    if pos == nil then
        return nil
    end
    local list = self:_filtered_raw_now()
    return list[pos + 1]
end

--- 0-based raw mpv index -> 0-based filtered position (nil when hidden).
function PM:_raw_to_pos_now(raw0)
    local raw = n(raw0, nil)
    if raw == nil then
        return nil
    end
    local list = self:_filtered_raw_now()
    for i = 1, #list do
        if list[i] == raw then
            return i - 1
        end
    end
    return nil
end

--- Move raw index `from_raw` so that it ends up directly before `anchor_raw`.
local function move_before(from_raw, anchor_raw)
    if from_raw == nil or anchor_raw == nil or from_raw == anchor_raw then
        return false
    end
    return mp.commandv("playlist-move", tostring(from_raw), tostring(anchor_raw)) and true or false
end

--- Apply a desired order in place, without restarting playback.
---
--- `order_paths` is a permutation of the currently queued paths in the wanted
--- order. mpv playlist indices are *positions*, not identities: every
--- playlist-move reshuffles them, so the position of the wanted entry is
--- re-resolved from the live queue at each step instead of being cached.
--- Entries already placed at slots < k are never touched again, so slot k is
--- final once written — that makes the loop a plain selection pass.
function PM:_apply_raw_order(order_paths)
    if type(order_paths) ~= "table" then
        return false
    end

    local n = #order_paths
    if n < 2 then
        return false
    end

    local moved = 0

    for k = 1, n do
        local want = order_paths[k]
        local list = self:_filtered_raw_now()
        if #list < k then
            break
        end
        local raw = self:_raw_playlist()

        local from_pos = nil
        for i = k, #list do
            local entry = raw[list[i] + 1]
            if type(entry) == "table" and same_path(entry.filename, want) then
                from_pos = i
                break
            end
        end

        if from_pos ~= nil and from_pos ~= k then
            if move_before(list[from_pos], list[k]) then
                moved = moved + 1
            end
        end
    end

    return moved > 0
end

-- ---------------------------------------------------------------- albums

function PM:albums_path()
    return join(join(config_dir(), ALBUMS_SUBDIR), ALBUMS_FILE)
end

function PM:export_dir()
    return join(join(config_dir(), ALBUMS_SUBDIR), EXPORT_SUBDIR)
end

local function normalize_album(entry, idx)
    if type(entry) ~= "table" then
        return nil
    end

    local id = entry.id
    if type(id) ~= "string" or id == "" then
        id = "album_" .. tostring(idx)
    end

    local name = entry.name
    if type(name) ~= "string" or trim(name) == "" then
        name = "专辑 " .. tostring(idx)
    end

    local items = {}
    if type(entry.items) == "table" then
        for i = 1, #entry.items do
            local it = entry.items[i]
            local path = nil
            if type(it) == "string" then
                path = it
            elseif type(it) == "table" then
                path = it.path
            end
            if type(path) == "string" and path ~= "" then
                items[#items + 1] = {
                    path = path,
                    title = display_name(path, type(it) == "table" and it.title or nil),
                    dur = n((type(it) == "table" and it.dur) or 0, 0),
                }
            end
        end
    end

    local active_idx = floor(n(entry.active_idx, 0))
    if active_idx < 0 then
        active_idx = 0
    end
    if #items > 0 and active_idx > #items - 1 then
        active_idx = #items - 1
    end
    if #items == 0 then
        active_idx = 0
    end

    return { id = id, name = name, items = items, active_idx = active_idx }
end

local function encode_albums(albums, active_id, auto_load)
    local parts = {}
    for i = 1, #albums do
        local a = albums[i]
        local item_parts = {}
        local items = (type(a.items) == "table") and a.items or {}
        for k = 1, #items do
            local it = items[k]
            item_parts[#item_parts + 1] = fmt(
                '{"path":"%s","title":"%s","dur":%.2f}',
                json_escape(it.path), json_escape(it.title), n(it.dur, 0)
            )
        end
        parts[#parts + 1] = fmt(
            '{"id":"%s","name":"%s","active_idx":%d,"items":[%s]}',
            json_escape(a.id), json_escape(a.name),
            floor(n(a.active_idx, 0)), table.concat(item_parts, ",")
        )
    end

    return fmt(
        '{"version":%d,"active":"%s","auto_load":"%s","albums":[%s]}',
        ALBUMS_VERSION, json_escape(active_id or ""),
        json_escape(auto_load or "similar"), table.concat(parts, ",")
    )
end

M.encode_albums = encode_albums

--- Load `~~/watch_later/lg_playlists.json` into state (keeps a sane default album).
function PM:load_albums()
    local st = self.state
    local path = self:albums_path()
    local albums = {}
    local active = nil
    local auto_load = nil

    if path then
        local f = io.open(path, "rb")
        if f then
            local raw = f:read("*a")
            f:close()
            if type(raw) == "string" and raw ~= "" then
                if raw:sub(1, 3) == "\239\187\191" then
                    raw = raw:sub(4)
                end
                local ok, parsed = pcall(utils.parse_json, raw)
                if ok and type(parsed) == "table" then
                    local list = parsed
                    if type(parsed.albums) == "table" then
                        list = parsed.albums
                        if type(parsed.active) == "string" then
                            active = parsed.active
                        end
                        if type(parsed.auto_load) == "string" then
                            auto_load = parsed.auto_load
                        end
                    end
                    for i = 1, #list do
                        local alb = normalize_album(list[i], i)
                        if alb then
                            albums[#albums + 1] = alb
                        end
                    end
                end
            end
        end
    end

    if #albums == 0 then
        albums[1] = {
            id = DEFAULT_ALBUM_ID,
            name = DEFAULT_ALBUM_NAME,
            items = {},
            active_idx = 0,
        }
    end

    -- unique ids + active fallback
    local seen = {}
    local kept = {}
    for i = 1, #albums do
        local a = albums[i]
        if not seen[a.id] then
            seen[a.id] = true
            kept[#kept + 1] = a
        end
    end
    if #kept == 0 then
        kept[1] = { id = DEFAULT_ALBUM_ID, name = DEFAULT_ALBUM_NAME, items = {}, active_idx = 0 }
        seen[DEFAULT_ALBUM_ID] = true
    end

    if not active or not seen[active] then
        active = kept[1].id
    end

    st.pl_albums = kept
    st.pl_active_album = active

    if auto_load then
        local mode = tostring(auto_load):lower()
        for i = 1, #AUTO_LOAD_ORDER do
            if AUTO_LOAD_ORDER[i] == mode then
                st.playlist_auto_load = mode
                break
            end
        end
    end

    return kept
end

--- Persist albums (and the active id / auto-load policy) to disk.
function PM:save_albums()
    local st = self.state
    local albums = (type(st.pl_albums) == "table") and st.pl_albums or {}
    local path = self:albums_path()
    if not path then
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
    local wrote = f:write(encode_albums(albums, st.pl_active_album or "", st.playlist_auto_load or "similar"))
    local closed = f:close()
    if wrote == nil or wrote == false or closed == false then
        os.remove(tmp)
        return false
    end
    os.remove(path)
    if not os.rename(tmp, path) then
        os.remove(tmp)
        return false
    end
    return true
end

function PM:find_album(id)
    local albums = self.state.pl_albums
    if type(albums) ~= "table" or type(id) ~= "string" then
        return nil
    end
    for i = 1, #albums do
        if albums[i].id == id then
            return albums[i], i
        end
    end
    return nil
end

function PM:active_album()
    local st = self.state
    local alb = self:find_album(st.pl_active_album)
    if alb then
        return alb
    end
    local albums = st.pl_albums
    if type(albums) == "table" and #albums > 0 then
        st.pl_active_album = albums[1].id
        return albums[1]
    end
    return nil
end

local function album_name_taken(albums, name)
    for i = 1, #albums do
        if albums[i].name == name then
            return true
        end
    end
    return false
end

local function make_album_id(self)
    local base = "pl_" .. tostring(os.time())
    local id = base
    local k = 1
    while self:find_album(id) do
        k = k + 1
        id = base .. "_" .. tostring(k)
    end
    return id
end

function PM:new_album(name)
    local st = self.state
    local albums = st.pl_albums
    if type(albums) ~= "table" then
        albums = {}
        st.pl_albums = albums
    end

    local label = trim(name)
    if label == "" then
        local k = #albums + 1
        label = "专辑 " .. tostring(k)
        while album_name_taken(albums, label) do
            k = k + 1
            label = "专辑 " .. tostring(k)
        end
    end

    local id = make_album_id(self)

    albums[#albums + 1] = { id = id, name = label, items = {}, active_idx = 0 }

    -- Persist the (still active) previous album, then jump to the fresh one.
    self:sync_from_mpv()
    self:_load_album_items(albums[#albums], false)
    st.pl_active_album = id
    self:save_albums()

    self:_notify("plus", "已新建专辑", label)
    return id
end

function PM:rename_album(id, name)
    local alb = self:find_album(id)
    local label = trim(name)
    if not alb or label == "" then
        return false
    end
    alb.name = label
    self:save_albums()
    self:_notify("check", "专辑已重命名", label)
    return true
end

--- Empty the queue for real.
--- `playlist-clear` keeps the currently playing entry, so the leftovers are
--- removed explicitly (count read up front: commands only run after we yield).
function PM:_drain_queue()
    local count = n(mp.get_property_number("playlist-count"), 0)
    pcall(mp.commandv, "playlist-clear")
    for _ = 1, max(count, 1) do
        mp.commandv("playlist-remove", "0")
    end
    return true
end

--- Replace the mpv playlist with an album's saved items (never triggers auto-load).
function PM:_load_album_items(album, restore_pos)
    local items = (album and type(album.items) == "table") and album.items or {}
    self:_set_suppress(0.6)
    self:clear_selection()

    self:_drain_queue()

    if #items == 0 then
        self.state.pl_autoload_busy = false
        return 0
    end

    mp.commandv("loadfile", items[1].path, "replace")
    for i = 2, #items do
        mp.commandv("loadfile", items[i].path, "append")
    end

    local want = restore_pos and floor(n(album.active_idx, 0)) or 0
    if want > 0 and want <= #items - 1 then
        pcall(function()
            mp.set_property_number("playlist-pos", want)
        end)
    end

    return #items
end

function PM:switch_album(id)
    local st = self.state
    local target = self:find_album(id)
    if not target then
        self:_notify("info", "专辑不存在", tostring(id))
        return false
    end
    if st.pl_active_album == id then
        self:_notify("playlist", "已在当前专辑", target.name)
        return false
    end

    -- Remember what is playing right now in the album we are leaving.
    self:sync_from_mpv()

    st.pl_active_album = id
    self.state.pl_album_switching = true
    local loaded = self:_load_album_items(target, true)
    self:save_albums()

    if self.album_switch_timer then
        local old = self.album_switch_timer
        self.album_switch_timer = nil
        pcall(function()
            if type(old) == "table" and type(old.kill) == "function" then
                old:kill()
            elseif type(mp.cancel_timer) == "function" then
                mp.cancel_timer(old)
            end
        end)
    end
    local tok = (self.album_switch_token or 0) + 1
    self.album_switch_token = tok
    pcall(function()
        self.album_switch_timer = mp.add_timeout(0.65, function()
            if tok ~= self.album_switch_token then
                return
            end
            self.album_switch_timer = nil
            self.state.pl_album_switching = false
            self.state.pl_autoload_busy = false
        end)
    end)

    if loaded == 0 then
        self:_notify("playlist", "专辑: " .. target.name, "专辑为空，已清空播放列表")
    else
        self:_notify("playlist", "专辑: " .. target.name, tostring(loaded) .. " 个条目")
    end
    return true
end

function PM:delete_album(id)
    local st = self.state
    local albums = st.pl_albums
    if type(albums) ~= "table" or #albums <= 1 then
        self:_notify("info", "至少保留一个专辑", nil)
        return false
    end

    local alb, idx = self:find_album(id)
    if not alb then
        return false
    end

    local was_active = (st.pl_active_album == id)
    table.remove(albums, idx)

    if was_active then
        st.pl_active_album = albums[1].id
        self:_load_album_items(albums[1], false)
    end

    self:save_albums()
    self:_notify("trash", "已删除专辑", alb.name)
    return true
end

--- Push the live playlist into the active album (used on switch / quit / manual save).
function PM:sync_from_mpv()
    local st = self.state
    local album = self:active_album()
    if not album then
        return false
    end

    local list = st.playlist
    if type(list) ~= "table" then
        list = {}
    end

    local items = {}
    local cur = nil
    for i = 1, #list do
        local it = list[i]
        local path = nil
        if type(it) == "table" then
            path = it.filename or it.path
        elseif type(it) == "string" then
            path = it
        end
        if type(path) == "string" and path ~= "" then
            local is_current = (type(it) == "table" and it.current == true)
            local dur = n((type(it) == "table") and it.dur, nil) or 0
            if is_current then
                cur = #items
                dur = n(mp.get_property_number("duration"), dur)
            end
            items[#items + 1] = {
                path = path,
                title = display_name(path, type(it) == "table" and it.title or nil),
                dur = n(dur, 0),
            }
        end
    end

    album.items = items

    local pos = n(st.playlist_pos, nil)
    if pos and pos > 0 then
        pos = pos - 1
    elseif cur then
        pos = cur
    else
        pos = 0
    end
    if pos == nil or pos < 0 then
        pos = 0
    end
    if #items > 0 and pos > #items - 1 then
        pos = #items - 1
    end
    album.active_idx = floor(pos)

    return self:save_albums()
end

-- ---------------------------------------------------------------- auto-load

function PM:set_auto_load_mode(mode)
    local m = tostring(mode or ""):lower()
    local ok = false
    for i = 1, #AUTO_LOAD_ORDER do
        if AUTO_LOAD_ORDER[i] == m then
            ok = true
            break
        end
    end
    if not ok then
        return false
    end

    self.state.playlist_auto_load = m
    self:_call("save_ui_prefs")
    self:save_albums()

    local prog = 0.0
    if m == "folder" then
        prog = 0.5
    elseif m == "single" then
        prog = 1.0
    end

    self:_notify("folder", "自动载入策略", AUTO_LOAD_LABEL[m] or m, prog)
    return m
end

function PM:cycle_auto_load_mode()
    local cur = tostring(self.state.playlist_auto_load or "similar"):lower()
    local idx = 1
    for i = 1, #AUTO_LOAD_ORDER do
        if AUTO_LOAD_ORDER[i] == cur then
            idx = i
            break
        end
    end

    local nxt = AUTO_LOAD_ORDER[(idx % #AUTO_LOAD_ORDER) + 1]
    return self:set_auto_load_mode(nxt)
end

function PM:auto_load_label()
    local m = tostring(self.state.playlist_auto_load or "similar"):lower()
    return AUTO_LOAD_LABEL[m] or m
end

--- "audio" | "video" | "other"
function PM:_classify(path)
    local e = ext_of(path)
    if AUDIO_EXT[e] then
        return "audio"
    end
    if VIDEO_EXT[e] then
        return "video"
    end
    return "other"
end

--- Group scanned siblings the way PotPlayer's "similar files" does.
function PM:_similar_files(path, scanned)
    local ref_kind = self:_classify(path)
    local ref_stem = normalized_stem(path)
    local ref_numeric = is_numeric_stem(path)

    local out = {}
    for i = 1, #scanned do
        local f = scanned[i]
        if type(f) == "string" and f ~= "" then
            if same_path(f, path) then
                out[#out + 1] = f
            elseif ref_kind ~= "other" and self:_classify(f) == ref_kind then
                local stem = normalized_stem(f)
                local keep = false

                if ref_numeric and is_numeric_stem(f) then
                    -- "01.mp4", "02.mp4" ...: the whole set belongs together.
                    keep = true
                elseif stem == ref_stem and #stem >= 2 then
                    keep = true
                elseif same_series(stem, ref_stem) then
                    keep = true
                end

                if keep then
                    out[#out + 1] = f
                end
            end
        end
    end

    -- The playing file must always be present exactly once.
    local has_self = false
    for i = 1, #out do
        if same_path(out[i], path) then
            has_self = true
            break
        end
    end
    if not has_self then
        out[#out + 1] = path
    end

    return out
end

--- Insert siblings around the playing item at index 0 without restarting playback.
function PM:_insert_siblings(path, files)
    if type(files) ~= "table" or #files < 2 then
        return 0
    end

    local pos = nil
    for i = 1, #files do
        if same_path(files[i], path) then
            pos = i
            break
        end
    end
    if not pos then
        files[#files + 1] = path
        pos = #files
    end
    if #files <= 1 then
        return 0
    end

    self:_set_suppress(0.6)

    local added = 0

    -- Everything after the playing item: straight append keeps the order.
    for i = pos + 1, #files do
        if mp.commandv("loadfile", files[i], "append") then
            added = added + 1
        end
    end

    -- Everything before it: append, then move the fresh tail entry up in front
    -- of slot (i - 1) so the final order is exactly files[1..pos-1].
    for i = 1, pos - 1 do
        if mp.commandv("loadfile", files[i], "append") then
            added = added + 1
            local total = n(mp.get_property_number("playlist-count"), 0)
            local cur_count = total - 1
            if cur_count > 0 and (i - 1) >= 0 then
                mp.commandv("playlist-move", tostring(cur_count), tostring(i - 1))
            end
        end
    end

    return added
end

--- PotPlayer auto-load entry point. Call from the `file-loaded` event.
--- @param path string   the file that just started playing
--- @param suppress boolean|nil  caller-side hard off switch
function PM:on_file_loaded(path, suppress)
    if suppress then
        return false
    end
    if self:_suppressed() then
        return false
    end

    local mode = tostring(self.state.playlist_auto_load or "similar"):lower()
    if mode == "single" then
        return false
    end

    if type(path) ~= "string" or path == "" then
        return false
    end
    if is_stream(path) then
        return false
    end
    if n(self.state.playlist_count, 0) > 1 then
        return false
    end

    local dir = dirname(path)
    if not dir then
        return false
    end

    -- Direct playback of an image file owned by a sibling CUE: do not scan
    -- the folder, otherwise the CUE's whole-album expansion duplicates the
    -- very track that is already queued. Selecting the CUE itself still works.
    if cue_referenced_by_siblings(path) then
        return false
    end

    local scanned = call_scan(self.dialogs, dir)
    scanned = strip_cue_referenced_audio(scanned, dir, path)
    if type(scanned) ~= "table" or #scanned < 2 then
        return false
    end

    local files
    if mode == "folder" then
        files = {}
        for i = 1, #scanned do
            if type(scanned[i]) == "string" and scanned[i] ~= "" then
                files[#files + 1] = scanned[i]
            end
        end
        local has_self = false
        for i = 1, #files do
            if same_path(files[i], path) then
                has_self = true
                break
            end
        end
        if not has_self then
            files[#files + 1] = path
        end
    else
        files = self:_similar_files(path, scanned)
    end

    local added = self:_insert_siblings(path, files)
    if added > 0 then
        self:_notify("folder", "自动载入 " .. tostring(added) .. " 个文件",
            (mode == "folder") and "同文件夹全部" or "相似文件")
        return true
    end
    return false
end

-- ---------------------------------------------------------------- selection

function PM:_sel_map()
    local sel = self.state.pl_selected
    if type(sel) ~= "table" then
        sel = {}
        self.state.pl_selected = sel
    end
    return sel
end

function PM:is_selected(idx0)
    local idx = n(idx0, nil)
    if idx == nil then
        return false
    end
    local sel = self:_sel_map()
    return sel[idx] == true or sel[tostring(idx)] == true
end

function PM:select_only(idx0)
    local idx = n(idx0, nil)
    if idx == nil or idx < 0 then
        return false
    end
    self.state.pl_selected = { [idx] = true }
    self.state.pl_primary_sel = idx
    return true
end

function PM:toggle_select(idx0)
    local idx = n(idx0, nil)
    if idx == nil or idx < 0 then
        return false
    end
    local sel = self:_sel_map()
    if sel[idx] == true or sel[tostring(idx)] == true then
        sel[idx] = nil
        sel[tostring(idx)] = nil
        if self.state.pl_primary_sel == idx then
            local left = self:selected_indices()
            self.state.pl_primary_sel = left[1]
        end
        return false
    end

    sel[idx] = true
    self.state.pl_primary_sel = idx
    return true
end

--- Shift+click range selection from the primary anchor to `idx0`.
function PM:select_range(idx0)
    local idx = n(idx0, nil)
    if idx == nil or idx < 0 then
        return false
    end

    local list = self.state.playlist
    local count = (type(list) == "table") and #list or 0
    if count > 0 and idx > count - 1 then
        idx = count - 1
    end

    local from = n(self.state.pl_primary_sel, nil)
    if from == nil then
        from = idx
    end
    if count > 0 and from > count - 1 then
        from = count - 1
    end
    if from < 0 then
        from = 0
    end

    local lo, hi = from, idx
    if lo > hi then
        lo, hi = hi, lo
    end

    local sel = self:_sel_map()
    for i = lo, hi do
        sel[i] = true
    end
    self.state.pl_primary_sel = from
    return true
end

function PM:select_all()
    local list = self.state.playlist
    local count = (type(list) == "table") and #list or 0
    local sel = {}
    for i = 0, count - 1 do
        sel[i] = true
    end
    self.state.pl_selected = sel
    self.state.pl_primary_sel = (count > 0) and 0 or nil
    return count
end

function PM:clear_selection()
    self.state.pl_selected = {}
    self.state.pl_primary_sel = nil
    return true
end

--- Sorted ascending array of selected 0-based indices.
function PM:selected_indices()
    local sel = self.state.pl_selected
    local out = {}
    if type(sel) ~= "table" then
        return out
    end

    local seen = {}
    for k, v in pairs(sel) do
        if v then
            local idx = tonumber(k)
            if idx ~= nil and idx >= 0 and not seen[idx] then
                seen[idx] = true
                out[#out + 1] = idx
            end
        end
    end

    table.sort(out)
    return out
end

-- ---------------------------------------------------------------- reorder

function PM:_shift_selection(from_pos, to_pos)
    local sel = self.state.pl_selected
    if type(sel) ~= "table" then
        self.state.pl_selected = {}
        return
    end

    local out = {}
    for k, v in pairs(sel) do
        local ki = tonumber(k)
        if v and ki ~= nil then
            if ki == from_pos then
                out[to_pos] = true
            elseif from_pos < to_pos and ki > from_pos and ki <= to_pos then
                out[ki - 1] = true
            elseif to_pos < from_pos and ki >= to_pos and ki < from_pos then
                out[ki + 1] = true
            else
                out[ki] = true
            end
        end
    end

    self.state.pl_selected = out
    if self.state.pl_primary_sel == from_pos then
        self.state.pl_primary_sel = to_pos
    end
end

--- Remember: "playlist-move index1 index2" puts index1 *before* index2.
function PM:move_item(from_idx, to_idx)
    local from = n(from_idx, nil)
    local to = n(to_idx, nil)
    if from == nil or to == nil then
        return false
    end

    local count = self:count()
    if count <= 1 then
        return false
    end

    if from < 0 then from = 0 end
    if to < 0 then to = 0 end
    if from > count - 1 then from = count - 1 end
    if to > count - 1 then to = count - 1 end
    if from == to then
        return false
    end

    local from_raw = self:_pos_to_raw_now(from)
    local to_raw = self:_pos_to_raw_now(to)
    if from_raw == nil or to_raw == nil then
        return false
    end

    local index2 = to_raw
    if to_raw > from_raw then
        index2 = to_raw + 1
    end

    local ok = mp.commandv("playlist-move", tostring(from_raw), tostring(index2))
    if not ok then
        return false
    end

    self:_shift_selection(from, to)
    return true
end

--- Move the whole selection one slot up (-1) or down (+1).
function PM:move_selected(delta)
    local d = n(delta, 0)
    if d ~= -1 and d ~= 1 then
        return false
    end

    local sels = self:selected_indices()
    if #sels == 0 then
        return false
    end

    local count = self:count()
    if count <= 1 then
        return false
    end

    local sel_set = {}
    for i = 1, #sels do
        sel_set[sels[i]] = true
    end

    local moved = 0

    if d < 0 then
        for i = 1, #sels do
            local s = sels[i]
            local target = s - 1
            if target >= 0 and not sel_set[target] then
                local from_raw = self:_pos_to_raw_now(s)
                local to_raw = self:_pos_to_raw_now(target)
                if from_raw ~= nil and to_raw ~= nil then
                    if mp.commandv("playlist-move", tostring(from_raw), tostring(to_raw)) then
                        sel_set[s] = nil
                        sel_set[target] = true
                        moved = moved + 1
                    end
                end
            end
        end
    else
        for i = #sels, 1, -1 do
            local s = sels[i]
            local target = s + 1
            if target <= count - 1 and not sel_set[target] then
                local from_raw = self:_pos_to_raw_now(s)
                local to_raw = self:_pos_to_raw_now(target)
                if from_raw ~= nil and to_raw ~= nil then
                    -- "move before target+1" lands the item *after* its neighbour.
                    if mp.commandv("playlist-move", tostring(from_raw), tostring(to_raw + 1)) then
                        sel_set[s] = nil
                        sel_set[target] = true
                        moved = moved + 1
                    end
                end
            end
        end
    end

    if moved == 0 then
        return false
    end

    local new_sel = {}
    for k in pairs(sel_set) do
        new_sel[k] = true
    end
    self.state.pl_selected = new_sel
    if self.state.pl_primary_sel ~= nil then
        local p = n(self.state.pl_primary_sel, 0) + d
        if p >= 0 and p <= count - 1 then
            self.state.pl_primary_sel = p
        end
    end

    self:_notify(d < 0 and "chevron_right" or "chevron_down",
        (d < 0) and "已上移" or "已下移", tostring(moved) .. " 项")
    return true
end

-- ---------------------------------------------------------------- sort

local function file_stat(path)
    if type(path) ~= "string" or path == "" or is_stream(path) then
        return nil
    end
    local ok, st = pcall(utils.file_info, path)
    if ok and type(st) == "table" and not st.is_dir then
        return st
    end
    return nil
end

function PM:sort(mode)
    local m = tostring(mode or ""):lower()
    if m == "" then
        return false
    end

    local raw = self:_raw_playlist()
    local items = {}
    for i = 1, #raw do
        local entry = raw[i]
        if type(entry) == "table" and not is_aurora(entry.filename) then
            local p = entry.filename or ""
            items[#items + 1] = {
                raw = i - 1,
                path = p,
                title = display_name(p, entry.title),
                ext = ext_of(p),
            }
        end
    end

    if #items < 2 then
        self:_notify("info", "列表过短", "至少需要 2 个条目")
        return false
    end

    local stat_cache = {}
    local function stat_of(it)
        local cached = stat_cache[it.raw]
        if cached ~= nil then
            return cached == false and nil or cached
        end
        local st = file_stat(it.path)
        stat_cache[it.raw] = st or false
        return st
    end

    local function name_of(it)
        local b = basename(it.path)
        if b == "" then
            return it.title
        end
        return b
    end

    local function num_of(it, field)
        local st = stat_of(it)
        if not st then
            return 0
        end
        return n(st[field], 0)
    end

    local order = {}
    for i = 1, #items do
        order[i] = i
    end

    local comparators = {
        name_asc = function(a, b)
            local c = natural_compare(name_of(items[a]), name_of(items[b]))
            if c ~= 0 then return c < 0 end
            return a < b
        end,
        ext_asc = function(a, b)
            local ea, eb = items[a].ext, items[b].ext
            if ea ~= eb then return ea < eb end
            local c = natural_compare(name_of(items[a]), name_of(items[b]))
            if c ~= 0 then return c < 0 end
            return a < b
        end,
        mtime_asc = function(a, b)
            local va, vb = num_of(items[a], "mtime"), num_of(items[b], "mtime")
            if va ~= vb then return va < vb end
            local c = natural_compare(name_of(items[a]), name_of(items[b]))
            if c ~= 0 then return c < 0 end
            return a < b
        end,
        mtime_desc = function(a, b)
            local va, vb = num_of(items[a], "mtime"), num_of(items[b], "mtime")
            if va ~= vb then return va > vb end
            local c = natural_compare(name_of(items[a]), name_of(items[b]))
            if c ~= 0 then return c < 0 end
            return a < b
        end,
        size_asc = function(a, b)
            local va, vb = num_of(items[a], "size"), num_of(items[b], "size")
            if va ~= vb then return va < vb end
            local c = natural_compare(name_of(items[a]), name_of(items[b]))
            if c ~= 0 then return c < 0 end
            return a < b
        end,
        size_desc = function(a, b)
            local va, vb = num_of(items[a], "size"), num_of(items[b], "size")
            if va ~= vb then return va > vb end
            local c = natural_compare(name_of(items[a]), name_of(items[b]))
            if c ~= 0 then return c < 0 end
            return a < b
        end,
    }

    if m == "name_desc" then
        table.sort(order, comparators.name_asc)
        local rev = {}
        for i = #order, 1, -1 do
            rev[#rev + 1] = order[i]
        end
        order = rev
    elseif m == "reverse" then
        local rev = {}
        for i = #order, 1, -1 do
            rev[#rev + 1] = order[i]
        end
        order = rev
    elseif m == "shuffle" then
        self._shuffle_seq = self._shuffle_seq + 1
        math.randomseed(os.time() + self._shuffle_seq * 7919)
        for i = #order, 2, -1 do
            local j = math.random(i)
            order[i], order[j] = order[j], order[i]
        end
    elseif comparators[m] then
        table.sort(order, comparators[m])
    else
        self:_notify("info", "未知排序方式", m)
        return false
    end

    local target = {}
    for i = 1, #order do
        target[i] = items[order[i]].path
    end

    local ok = self:_apply_raw_order(target)
    if ok then
        self:clear_selection()
        self.state.pl_sort_mode = m
    end
    self:_notify("refresh", "已排序", SORT_LABEL[m] or m)
    return ok
end

-- ---------------------------------------------------------------- cleanup

function PM:deduplicate()
    local raw = self:_raw_playlist()
    if #raw < 2 then
        self:_notify("info", "列表过短", nil)
        return 0
    end

    local cur_raw = nil
    local seen = {}
    for i = 1, #raw do
        if type(raw[i]) == "table" and raw[i].current == true then
            cur_raw = i - 1
            break
        end
    end

    -- Never drop the item that is playing right now.
    if cur_raw ~= nil then
        local cur_path = raw[cur_raw + 1].filename or ""
        seen[norm_path(cur_path)] = true
    end

    local removed = 0
    for i = #raw, 1, -1 do
        local idx = i - 1
        local entry = raw[i]
        local p = (type(entry) == "table") and (entry.filename or "") or ""
        if p ~= "" and idx ~= cur_raw then
            local key = norm_path(p)
            if seen[key] then
                if mp.commandv("playlist-remove", tostring(idx)) then
                    removed = removed + 1
                end
            else
                seen[key] = true
            end
        end
    end

    if removed > 0 then
        self:clear_selection()
        self:_notify("reset", "已去除重复项", tostring(removed) .. " 个")
    else
        self:_notify("check", "没有重复项", nil)
    end
    return removed
end

function PM:remove_missing()
    local raw = self:_raw_playlist()
    if #raw == 0 then
        self:_notify("info", "播放列表为空", nil)
        return 0
    end

    local removed = 0
    for i = #raw, 1, -1 do
        local idx = i - 1
        local entry = raw[i]
        local p = (type(entry) == "table") and (entry.filename or "") or ""
        if p ~= "" and not is_stream(p) then
            local st = file_stat(p)
            if st == nil then
                if mp.commandv("playlist-remove", tostring(idx)) then
                    removed = removed + 1
                end
            end
        end
    end

    if removed > 0 then
        self:clear_selection()
        self:_notify("trash", "已移除无效文件", tostring(removed) .. " 个")
    else
        self:_notify("check", "所有文件均有效", nil)
    end
    return removed
end

function PM:remove_selected()
    local sels = self:selected_indices()
    if #sels == 0 then
        self:_notify("info", "没有选中项", nil)
        return 0
    end

    local raws = {}
    for i = 1, #sels do
        local r = self:_pos_to_raw_now(sels[i])
        if r ~= nil then
            raws[#raws + 1] = r
        end
    end
    table.sort(raws, function(a, b)
        return a > b
    end)

    local removed = 0
    for i = 1, #raws do
        if mp.commandv("playlist-remove", tostring(raws[i])) then
            removed = removed + 1
        end
    end

    self:clear_selection()
    self:_notify("trash", "已移除选中项", tostring(removed) .. " 个")
    return removed
end

function PM:clear_playlist()
    self:_set_suppress(0.35)
    self:_drain_queue()
    self:clear_selection()

    local album = self:active_album()
    if album then
        album.items = {}
        album.active_idx = 0
        self:save_albums()
    end

    self:_notify("trash", "播放列表已清空", nil)
    return true
end

-- ---------------------------------------------------------------- search filter

local function filter_list_impl(playlist, query)
    local out = {}
    if type(playlist) ~= "table" then
        return out
    end

    local q = trim(tostring(query or "")):lower()

    for i = 1, #playlist do
        local it = playlist[i]
        local title, fn = "", ""
        if type(it) == "table" then
            fn = tostring(it.filename or it.path or "")
            title = display_name(fn, it.title)
        elseif type(it) == "string" then
            fn = it
            title = display_name(fn, nil)
        end
        local hay = (title .. " " .. fn):lower()
        if q == "" or hay:find(q, 1, true) ~= nil then
            out[#out + 1] = { item = it, orig_pos = i }
        end
    end

    return out
end

M.filter_list = filter_list_impl

function PM:filter_list(playlist, query)
    local list = playlist
    if type(list) ~= "table" then
        list = self.state.playlist
    end
    return filter_list_impl(list, query)
end

-- ---------------------------------------------------------------- file I/O

local function sanitize_filename(name)
    local s = trim(tostring(name or ""))
    if s == "" then
        s = "playlist"
    end
    s = s:gsub("[\\/:%*%?\"<>%|]", "_")
    s = s:gsub("[%s_]+$", "")
    s = s:gsub("^%s+", "")
    if s == "" then
        s = "playlist"
    end
    if #s > 60 then
        local cut = 60
        while cut > 0 and s:byte(cut + 1) >= 0x80 and s:byte(cut + 1) <= 0xBF do
            cut = cut - 1
        end
        s = s:sub(1, cut)
    end
    return s
end

M.sanitize_filename = sanitize_filename

function PM:export_m3u(album_id)
    local target_id = album_id or self.state.pl_active_album
    -- Keep the persisted album in step with what is actually queued right now
    -- only when exporting the live active album.
    if target_id == self.state.pl_active_album
        and not self.state.pl_album_switching
        and type(self.state.playlist) == "table" and #self.state.playlist > 0 then
        self:sync_from_mpv()
    end

    local album = self:find_album(target_id) or self:active_album()
    local items = (album and type(album.items) == "table") and album.items or {}

    if #items == 0 and target_id == self.state.pl_active_album then
        -- Nothing persisted yet: fall back to the live playlist.
        items = {}
        local raw = self:_raw_playlist()
        for i = 1, #raw do
            local entry = raw[i]
            if type(entry) == "table" and not is_aurora(entry.filename) then
                local p = entry.filename or ""
                if p ~= "" then
                    items[#items + 1] = {
                        path = p,
                        title = display_name(p, entry.title),
                        dur = (entry.current and n(mp.get_property_number("duration"), 0)) or 0,
                    }
                end
            end
        end
    end

    if #items == 0 then
        self:_notify("info", "没有可导出的条目", nil)
        return nil
    end

    local dir = self:export_dir()
    ensure_dir(dir)

    local stamp = os.date("%Y%m%d_%H%M%S")
    local label = album and album.name or "playlist"
    local out = join(dir, sanitize_filename(label) .. "_" .. stamp .. ".m3u8")

    local f = io.open(out, "wb")
    if not f then
        self:_notify("info", "导出失败", out)
        return nil
    end

    f:write("#EXTM3U\n")
    for i = 1, #items do
        local it = items[i]
        local dur = floor(n(it.dur, 0))
        local title = display_name(it.path, it.title)
        title = title:gsub("[\r\n]", " ")
        f:write(fmt("#EXTINF:%d,%s\n%s\n", dur, title, tostring(it.path)))
    end
    f:close()

    self:_notify("file", "已导出播放列表", basename(out), nil, 1.0)
    return out
end

local function resolve_relative(p, base_dir)
    if type(p) ~= "string" or p == "" then
        return nil
    end
    if is_stream(p) then
        return p
    end
    -- Absolute: "C:\...", "\\server\share", "/posix"
    if p:match("^%a:[/\\]") or p:sub(1, 2) == "\\\\" or p:sub(1, 1) == "/" then
        return p
    end
    if not base_dir or base_dir == "" then
        return p
    end
    return join(base_dir, p)
end

local function parse_playlist_text(text, kind, base_dir)
    local out = {}
    if type(text) ~= "string" then
        return out
    end
    if text:sub(1, 3) == "\239\187\191" then
        text = text:sub(4)
    end

    local pending_dur = 0
    local pending_title = nil

    local function push(raw_path)
        local resolved = resolve_relative(raw_path, base_dir)
        if resolved then
            out[#out + 1] = {
                path = resolved,
                title = pending_title or basename(resolved),
                dur = pending_dur,
            }
        end
        pending_dur = 0
        pending_title = nil
    end

    for line in (text .. "\n"):gmatch("([^\r\n]*)[\r\n]") do
        local s = trim(line)
        if s ~= "" then
            if kind == "pls" then
                local p = s:match("^[Ff][Ii][Ll][Ee]%d+%s*=%s*(.+)$")
                if p then
                    push(trim(p))
                end
            elseif kind == "dpl" then
                -- PotPlayer DPL rows: "<n>*file*<path>" (older builds: "<n>*<path>").
                -- Skip metadata rows like "<n>*title*...", "<n>*played*...", "<n>*duration2*...".
                local p = s:match("^%d+%*[Ff][Ii][Ll][Ee]%*(.+)$")
                if not p and not s:match("^%d+%*[^%*]+%*") then
                    p = s:match("^%d+%*(.+)$")
                end
                if p then
                    push(trim(p))
                end
            else
                if s:sub(1, 1) ~= "#" then
                    push(s)
                else
                    local dur_s = s:match("^#EXTINF:([%d%.%-]+)%s*,")
                    if dur_s then
                        pending_dur = n(dur_s, 0)
                        local t = s:match("^#EXTINF:[%d%.%-]+%s*,(.*)$")
                        if t and trim(t) ~= "" then
                            pending_title = trim(t)
                        end
                    end
                end
            end
        end
    end

    return out
end

--- Parse an M3U/M3U8/PLS/DPL file into `{ { path, title, dur }, ... }`.
function PM:parse_playlist_file(filepath)
    if type(filepath) ~= "string" or filepath == "" then
        return {}
    end

    local f = io.open(filepath, "rb")
    if not f then
        return {}
    end
    local text = f:read("*a")
    f:close()

    local kind = ext_of(filepath)
    if kind ~= "pls" and kind ~= "dpl" then
        kind = "m3u"
    end

    return parse_playlist_text(text, kind, dirname(filepath))
end

M.parse_playlist_text = parse_playlist_text

--- Import a playlist file into the player queue.
function PM:import_playlist_file(filepath)
    if type(filepath) ~= "string" or filepath == "" then
        return {}
    end

    local entries = self:parse_playlist_file(filepath)
    local paths = {}
    for i = 1, #entries do
        if type(entries[i].path) == "string" and entries[i].path ~= "" then
            paths[#paths + 1] = entries[i].path
        end
    end

    if #paths == 0 then
        self:_notify("info", "导入失败", "未解析到任何条目: " .. basename(filepath))
        return paths
    end

    self:_call("load_files", paths, self.state.has_media)
    self:_notify("playlist", "已导入播放列表", tostring(#paths) .. " 个条目")
    return paths
end

--- Async Explorer reveal: explorer.exe /select,<path>
function PM:reveal_in_explorer(path)
    if type(path) ~= "string" or path == "" then
        return false
    end
    if is_stream(path) then
        self:_notify("info", "网络流没有本地路径", nil)
        return false
    end

    local win = path:gsub("/", "\\")
    local ok, handle = pcall(mp.command_native_async, {
        name = "subprocess",
        playback_only = false,
        detach = true,
        args = { "explorer.exe", "/select," .. win },
    }, function() end)

    if not ok or handle == nil then
        self:_notify("info", "无法打开资源管理器", basename(path))
        return false
    end

    self:_notify("folder", "已在资源管理器中定位", basename(path))
    return true
end

-- ---------------------------------------------------------------- context menu

local function item(label, icon, shortcut, action, extra)
    local node = {
        type = "item",
        label = label,
        icon = icon,
        shortcut = shortcut,
        action = action,
    }
    if type(extra) == "table" then
        for k, v in pairs(extra) do
            node[k] = v
        end
    end
    return node
end

local function sep()
    return { type = "sep" }
end

local function submenu(label, icon, children, extra)
    local node = {
        type = "submenu",
        label = label,
        icon = icon,
        children = children,
    }
    if type(extra) == "table" then
        for k, v in pairs(extra) do
            node[k] = v
        end
    end
    return node
end

local function raw_index_of(clicked)
    if type(clicked) == "number" then
        return floor(clicked)
    end
    if type(clicked) == "table" then
        local idx = n(clicked.index, nil)
        if idx ~= nil then
            return floor(idx)
        end
    end
    return nil
end

--- Build the PotPlayer context menu tree for views/context_menu.lua.
--- @param clicked_item table|number|nil  state.playlist entry, raw index, or nil
--- @param album_tab_id string|nil
--- @param mode string|nil  "item" | "bg" | "add" | "remove" | "sort" | "album"
--- @return table list of menu nodes
function PM:build_context_menu(clicked_item, album_tab_id, mode)
    local st = self.state
    local m = tostring(mode or "")
    if m == "" then
        m = clicked_item and "item" or "bg"
    end
    if m == "bg" then
        m = clicked_item and "item" or "bg"
    end

    local nodes = {}
    local function push(node)
        nodes[#nodes + 1] = node
    end

    local raw_idx = raw_index_of(clicked_item)
    local clicked_path = nil
    if type(clicked_item) == "table" and type(clicked_item.filename) == "string" then
        clicked_path = clicked_item.filename
    elseif type(clicked_item) == "string" then
        clicked_path = clicked_item
    end

    local function pos_of_raw()
        if raw_idx == nil then
            return nil
        end
        local p = self:_raw_to_pos_now(raw_idx)
        if p == nil then
            -- Fall back to the rendered list position.
            local list = st.playlist
            if type(list) == "table" then
                for i = 1, #list do
                    if type(list[i]) == "table" and n(list[i].index, nil) == raw_idx then
                        return i - 1
                    end
                end
            end
        end
        return p
    end

    -- ---- sort helpers -----------------------------------------------------
    local function sort_nodes()
        local out = {}
        local order = {
            "name_asc", "name_desc", "mtime_desc", "mtime_asc",
            "size_desc", "size_asc", "ext_asc", "shuffle", "reverse",
        }
        for i = 1, #order do
            local key = order[i]
            out[#out + 1] = item(SORT_LABEL[key], (key == "shuffle") and "shuffle" or "refresh", nil,
                function()
                    self:sort(key)
                end, { checked = (st.pl_sort_mode == key) or nil })
        end
        return out
    end

    local function auto_load_nodes()
        local out = {}
        for i = 1, #AUTO_LOAD_ORDER do
            local key = AUTO_LOAD_ORDER[i]
            out[#out + 1] = item(AUTO_LOAD_LABEL[key], (key == "folder") and "folder" or "file", nil,
                function()
                    self:set_auto_load_mode(key)
                end, {
                    checked = (tostring(st.playlist_auto_load or "similar"):lower() == key) or nil,
                    hint = AUTO_LOAD_HINT[key],
                })
        end
        return out
    end

    local function organize_nodes()
        return {
            submenu("自动加载策略", "folder", auto_load_nodes()),
            sep(),
            item("移除无效文件", "trash", nil, function()
                self:remove_missing()
            end),
            item("去除重复项", "reset", nil, function()
                self:deduplicate()
            end),
            item("清空播放列表", "close", nil, function()
                self:clear_playlist()
            end, { danger = true }),
        }
    end

    local function playlist_file_nodes()
        return {
            item("导入 M3U/PLS/DPL...", "playlist", nil, function()
                self:pick_import_playlist()
            end),
            item("导出当前专辑为 M3U8", "file", nil, function()
                self:export_m3u()
            end),
        }
    end

    -- ---- mode: item / bg --------------------------------------------------
    if m == "item" then
        if clicked_item then
            push(item("播放", "play", "Enter", function()
                local target = raw_idx
                if target == nil then
                    target = pos_of_raw()
                end
                if target ~= nil then
                    self:_call("playlist_play", target)
                end
            end))

            push(item("上移一项", "chevron_right", "Ctrl+Up", function()
                local p = pos_of_raw()
                if p ~= nil then
                    self:move_item(p, p - 1)
                end
            end))

            push(item("下移一项", "chevron_down", "Ctrl+Down", function()
                local p = pos_of_raw()
                if p ~= nil then
                    self:move_item(p, p + 1)
                end
            end))

            push(sep())

            push(item("打开文件所在位置", "folder", nil, function()
                if clicked_path then
                    self:reveal_in_explorer(clicked_path)
                end
            end))

            push(item("从列表移除", "minus", "Del", function()
                if raw_idx ~= nil then
                    self:_call("playlist_remove", raw_idx)
                end
            end))

            push(item("移除选中项", "trash", "Shift+Del", function()
                self:remove_selected()
            end))

            push(sep())
        end

        push(submenu("排序方式", "refresh", sort_nodes()))
        push(submenu("整理列表", "reset", organize_nodes()))
        push(submenu("播放列表文件", "playlist", playlist_file_nodes()))
        return nodes
    end

    if m == "add" then
        push(item("添加文件...", "file", "Ctrl+O", function()
            invoke_dialog(self.dialogs, { "open_files", "pick_files" }, function(list)
                local paths = {}
                if type(list) == "string" then
                    paths[1] = list
                elseif type(list) == "table" then
                    for i = 1, #list do
                        if type(list[i]) == "string" and list[i] ~= "" then
                            paths[#paths + 1] = list[i]
                        end
                    end
                end
                if #paths > 0 then
                    self:_call("load_files", paths, self.state.has_media == true)
                end
            end)
        end))

        push(item("添加文件夹...", "folder", "Ctrl+Shift+O", function()
            invoke_dialog(self.dialogs, { "open_folder", "pick_folder" }, function(list)
                local paths = {}
                if type(list) == "table" then
                    for i = 1, #list do
                        if type(list[i]) == "string" and list[i] ~= "" then
                            paths[#paths + 1] = list[i]
                        end
                    end
                end
                if #paths > 0 then
                    self:_call("load_files", paths, self.state.has_media == true)
                end
            end)
        end))

        push(item("添加网络流 URL...", "link", "Ctrl+U", function()
            invoke_dialog(self.dialogs, { "open_url", "pick_url" }, function(u)
                if type(u) == "string" and u ~= "" then
                    self:_call("load_files", { u }, self.state.has_media == true)
                end
            end)
        end))

        push(item("导入播放列表 (M3U/PLS/DPL)...", "playlist", nil, function()
            self:pick_import_playlist()
        end))

        return nodes
    end

    if m == "remove" then
        push(item("移除选中项", "trash", "Shift+Del", function()
            self:remove_selected()
        end))
        push(item("移除无效文件", "trash", nil, function()
            self:remove_missing()
        end))
        push(item("去除重复项", "reset", nil, function()
            self:deduplicate()
        end))
        push(item("清空播放列表", "close", nil, function()
            self:clear_playlist()
        end, { danger = true }))
        return nodes
    end

    if m == "sort" then
        local list = sort_nodes()
        for i = 1, #list do
            nodes[#nodes + 1] = list[i]
        end
        return nodes
    end

    if m == "album" then
        local albums = st.pl_albums
        local count = (type(albums) == "table") and #albums or 0
        local tid = album_tab_id or st.pl_active_album

        push(item("新建专辑", "plus", nil, function()
            self:new_album(nil)
        end))

        push(item("导出此专辑为 M3U8", "file", nil, function()
            self:export_m3u(tid)
        end))

        push(item("删除此专辑", "trash", nil, function()
            if tid then
                self:delete_album(tid)
            end
        end, {
            danger = true,
            disabled = (count <= 1),
        }))

        return nodes
    end

    -- Unknown mode: behave like the background menu.
    push(submenu("排序方式", "refresh", sort_nodes()))
    push(submenu("整理列表", "reset", organize_nodes()))
    push(submenu("播放列表文件", "playlist", playlist_file_nodes()))
    return nodes
end

--- Pick + import an M3U/M3U8/PLS/DPL file through the native dialog bridge.
function PM:pick_import_playlist()
    local handled = invoke_dialog(self.dialogs, { "open_playlist", "open_files", "pick_files" }, function(list)
        local paths = {}
        if type(list) == "string" then
            paths[1] = list
        elseif type(list) == "table" then
            for i = 1, #list do
                if type(list[i]) == "string" and list[i] ~= "" then
                    paths[#paths + 1] = list[i]
                end
            end
        end

        local imported = 0
        local media = {}
        for i = 1, #paths do
            local e = ext_of(paths[i])
            if PLAYLIST_EXT[e] then
                local got = self:import_playlist_file(paths[i])
                imported = imported + #got
            else
                media[#media + 1] = paths[i]
            end
        end

        if imported == 0 and #media == 0 then
            self:_notify("info", "未导入任何条目", nil)
        elseif imported == 0 then
            self:_call("load_files", media, self.state.has_media)
        end
    end)

    if not handled then
        self:_notify("tools", "缺少文件选择器", "tools\\lg-dialog.exe 不可用")
    end
    return handled
end

return M
