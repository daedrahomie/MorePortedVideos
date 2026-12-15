--[[
    liquid_glass_ui / services / mpv_menu.lua

    Official upstream MPV right-click menu provider.

    Source of truth: mpv v0.42's built-in `select.lua`, which parses the official
    `etc/menu.conf` (or the compiled-in `default-menu` string) and publishes the
    live tree through the `menu-data` property. Each raw node looks like:

        { title = "Pla&y", cmd = "cycle pause", state = { "hidden" }, shortcut = "SPACE" }
        { title = "Ope&n", type = "submenu", submenu = { ... }, state = {} }
        { type = "separator" }

    This module normalises that tree into LiquidGlass menu nodes:

        { type = "sep" }
        { type = "submenu", label, icon, shortcut, disabled, children, raw_title, cmd }
        { type = "item", label, icon, shortcut, checked, disabled, danger,
          cmd, raw_title, action }

    Public API
    ----------
        M.build_tree(state, actions, ctx) -> array of normalised nodes
        M.exec(item, state, actions, ctx) -> boolean

    Runtime: mpv Lua (Lua 5.1 / LuaJIT). No `//`, no bitwise operators, no goto.
]]

local mp = require("mp")

local M = {}

local type, tostring, tonumber, pairs, ipairs =
    type, tostring, tonumber, pairs, ipairs
local fmt = string.format
local concat = table.concat
local floor = math.floor

-- ---------------------------------------------------------------------------
-- Icon whitelist (core/icons.lua is the only legal source of glyph names)
-- ---------------------------------------------------------------------------

local function load_icons()
    local ok, mod = pcall(require, "core.icons")
    if ok and type(mod) == "table" then
        return mod
    end
    ok, mod = pcall(require, "icons")
    if ok and type(mod) == "table" then
        return mod
    end
    return nil
end

local icons_mod = load_icons()

local ICON_OK = {}

do
    local names = nil
    if icons_mod and type(icons_mod.names) == "function" then
        local ok, list = pcall(icons_mod.names)
        if ok and type(list) == "table" then
            names = list
        end
    end

    if names and #names > 0 then
        for i = 1, #names do
            ICON_OK[names[i]] = true
        end
    else
        -- Hard fallback mirror of core/icons.lua DEFS keys.
        local known = {
            "ab_loop", "aspect", "audio", "camera", "cc", "check", "chevron_down",
            "chevron_right", "close", "file", "flip_h", "folder", "forward",
            "frame_next", "frame_prev", "fullscreen", "fullscreen_exit", "gif",
            "info", "link", "loop_all", "loop_off", "loop_one", "maximize",
            "mini", "minimize", "music", "next", "pause", "pin", "pin_filled",
            "play", "playlist", "plus", "minus", "prev", "refresh", "reset",
            "restore", "rewind", "rotate", "settings", "shuffle", "sparkles",
            "speed", "subtitles", "tools", "tracks", "trash", "video",
            "vol_high", "vol_low", "vol_mid", "vol_mute", "wave",
        }
        for i = 1, #known do
            ICON_OK[known[i]] = true
        end
    end
end

local function icon_ok(name)
    return type(name) == "string" and ICON_OK[name] == true
end

-- ---------------------------------------------------------------------------
-- Upstream etc/menu.conf -> Simplified Chinese (exact lookup, no heuristics)
-- ---------------------------------------------------------------------------

local T = {
    ["Play"] = "播放",
    ["Pause"] = "暂停",
    ["Stop"] = "停止",
    ["Open"] = "打开",
    ["Clipboard"] = "打开剪贴板链接",
    ["History"] = "播放历史",
    ["Watch later"] = "稍后观看列表",
    ["Playlist"] = "播放列表",
    ["Tracks"] = "轨道切换",
    ["Playback"] = "播放控制",
    ["Display duration"] = "图片显示时长",
    ["1 second"] = "1 秒",
    ["2 seconds"] = "2 秒",
    ["5 seconds"] = "5 秒",
    ["10 seconds"] = "10 秒",
    ["Infinite"] = "无限",
    ["Speed"] = "播放倍速",
    ["Set/clear A-B loop points"] = "设置/清除 A-B 循环点",
    ["Loop file"] = "单曲循环",
    ["Loop playlist"] = "列表循环",
    ["Seek 10 seconds forward"] = "快进 10 秒",
    ["Seek 10 seconds backward"] = "快退 10 秒",
    ["Seek 10 minutes forward"] = "快进 10 分钟",
    ["Seek 10 minutes backward"] = "快退 10 分钟",
    ["Reload"] = "重新加载当前文件",
    ["Next file"] = "下一个文件",
    ["Previous file"] = "上一个文件",
    ["Next sub-playlist"] = "下一个子列表",
    ["Previous sub-playlist"] = "上一个子列表",
    ["Shuffle"] = "随机打乱列表",
    ["Unshuffle"] = "恢复列表顺序",
    ["Chapters"] = "章节",
    ["Editions/Titles"] = "版本/标题",
    ["Video"] = "视频",
    ["Track"] = "选择轨道",
    ["Fill"] = "填充画面",
    ["Stretch"] = "拉伸铺满",
    ["Unscaled"] = "原始像素 (1:1)",
    ["Zoom"] = "画面缩放",
    ["Aspect ratio"] = "画面比例",
    ["Default"] = "默认比例",
    ["Center"] = "重置画面位置",
    ["Rotate clockwise"] = "顺时针旋转 90°",
    ["Rotate counterclockwise"] = "逆时针旋转 90°",
    ["Deband"] = "去色带 (Deband)",
    ["Deinterlace"] = "反交错 (Deinterlace)",
    ["Screenshot"] = "截图 (含字幕)",
    ["Screenshot without subtitles"] = "纯净截图 (无字幕)",
    ["Audio"] = "音频",
    ["Devices"] = "音频输出设备",
    ["Channels"] = "声道",
    ["Auto"] = "自动",
    ["Stereo"] = "立体声",
    ["Mono"] = "单声道",
    ["Increase volume"] = "音量增加",
    ["Decrease volume"] = "音量减少",
    ["Mute"] = "静音",
    ["Increase delay"] = "延迟 +0.1s",
    ["Decrease delay"] = "延迟 -0.1s",
    ["Subtitle"] = "字幕",
    ["Visible"] = "显示字幕",
    ["Scale up"] = "放大字幕",
    ["Scale down"] = "缩小字幕",
    ["Lines"] = "字幕台词跳转",
    ["Secondary subtitle"] = "次字幕",
    ["Window"] = "窗口",
    ["Fullscreen"] = "全屏切换",
    ["Border"] = "窗口边框",
    ["Title bar"] = "系统标题栏",
    ["Always on top"] = "窗口置顶",
    ["Window scale"] = "窗口缩放",
    ["Screenshot window"] = "窗口截图 (含 UI)",
    ["View"] = "视图",
    ["Playback statistics"] = "播放统计信息",
    ["File information"] = "文件媒体信息",
    ["Key bindings"] = "快捷键列表",
    ["Time OSD"] = "时间进度 OSD",
    ["Cycle OSC visibility"] = "切换原生 OSC",
    ["OSC layout"] = "原生 OSC 布局",
    ["Bottom bar"] = "底栏",
    ["Top bar"] = "顶栏",
    ["Floating"] = "悬浮栏",
    ["Box"] = "方框",
    ["Slimbox"] = "紧凑框",
    ["Slim bottom bar"] = "紧凑底栏",
    ["Slim top bar"] = "紧凑顶栏",
    ["Profiles"] = "配置预设 (Profiles)",
    ["Tools"] = "工具",
    ["Copy path"] = "复制文件路径",
    ["Copy subtitle"] = "复制当前字幕",
    ["Copy title"] = "复制媒体标题",
    ["Hardware decoding"] = "硬件解码",
    ["Properties"] = "属性浏览器",
    ["Console"] = "控制台",
    ["Edit config file"] = "编辑 mpv.conf",
    ["Edit key bindings"] = "编辑 input.conf",
    ["Online documentation"] = "在线文档",
    ["Support"] = "社区支持",
    ["Quit"] = "退出",
    ["Quit and save position"] = "退出并保存进度",
}

M.TRANSLATIONS = T

-- ---------------------------------------------------------------------------
-- Small helpers
-- ---------------------------------------------------------------------------

--- Strip upstream `&` mnemonics: "&&" -> "&", "&P" -> "P".
local function demnemonic(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:gsub("&(.)", "%1"))
end

--- Re-escape a dynamic title so demnemonic() gives it back verbatim.
local function escape_amp(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:gsub("&", "&&"))
end

local function translate(title)
    if type(title) ~= "string" or title == "" then
        return ""
    end
    local hit = T[title]
    if hit ~= nil then
        return hit
    end
    return title
end

local function has_state(node, name)
    local st = node.state
    if type(st) ~= "table" then
        return false
    end
    for i = 1, #st do
        if st[i] == name then
            return true
        end
    end
    return false
end

local function safe_native(prop)
    if type(mp.get_property_native) ~= "function" then
        return nil
    end
    local ok, value = pcall(mp.get_property_native, prop)
    if ok then
        return value
    end
    return nil
end

local function safe_prop(prop)
    if type(mp.get_property) ~= "function" then
        return nil
    end
    local ok, value = pcall(mp.get_property, prop)
    if ok then
        return value
    end
    return nil
end

local function safe_bool(prop)
    local v = safe_native(prop)
    if type(v) == "boolean" then
        return v
    end
    return safe_prop(prop) == true
end

local AURORA_URI = "av://lavfi:color=c=black:s=64x36"

local function is_aurora(path)
    if type(path) ~= "string" or path == "" then
        return false
    end
    local lower = path:lower()
    local probe = AURORA_URI:lower()
    if lower:sub(1, #probe) == probe then
        return true
    end
    return lower:find(probe, 1, true) ~= nil
end

local function playlist_entry(index1)
    if type(index1) ~= "number" or index1 < 1 then
        return nil
    end
    local pl = safe_native("playlist")
    if type(pl) ~= "table" then
        return nil
    end
    local e = pl[index1]
    if type(e) == "table" then
        return e
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- Shortcut prettifier: "SPACE,p" -> "Space", "f,MBTN_LEFT_DBL" -> "F"
-- ---------------------------------------------------------------------------

local KEY_NAMES = {
    SPACE = "Space",
    ENTER = "Enter",
    ESC = "Esc",
    TAB = "Tab",
    BACKSPACE = "Backspace",
    BS = "Backspace",
    DEL = "Del",
    DELETE = "Del",
    INS = "Ins",
    INSERT = "Ins",
    HOME = "Home",
    END = "End",
    PGUP = "PgUp",
    PGDWN = "PgDn",
    PGDN = "PgDn",
    UP = "↑",
    DOWN = "↓",
    LEFT = "←",
    RIGHT = "→",
    WHEEL_UP = "滚轮上",
    WHEEL_DOWN = "滚轮下",
    WHEEL_LEFT = "滚轮左",
    WHEEL_RIGHT = "滚轮右",
    MBTN_LEFT = "左键",
    MBTN_MID = "中键",
    MBTN_RIGHT = "右键",
    MBTN_LEFT_DBL = "双击",
    MBTN_MID_DBL = "中键双击",
    MBTN_RIGHT_DBL = "右键双击",
    MBTN_BACK = "侧键",
    MBTN_FORWARD = "侧键",
}

local function is_pointer_key(k)
    return k:find("^MBTN_") ~= nil or k:find("^WHEEL_") ~= nil
        or k:find("^MOUSE_MOVE") ~= nil
end

local function key_score(key, order)
    if is_pointer_key(key) then
        return 1 - order
    end
    if KEY_NAMES[key] then
        return 40 - order
    end
    if key:find("^F%d+$") then
        return 36 - order
    end
    if #key == 1 then
        return 30 - order
    end
    if key:find("^KP_") then
        return 20 - order
    end
    return 10 - order
end

local function pretty_key(key)
    local mapped = KEY_NAMES[key]
    if mapped then
        return mapped
    end
    if #key == 1 then
        return key:upper()
    end
    if key:find("^F%d+$") then
        return key
    end
    local kp = key:match("^KP_(.+)$")
    if kp then
        return "Num" .. pretty_key(kp)
    end

    -- "Ctrl+q", "Shift+WHEEL_UP", ...
    local parts = {}
    for seg in key:gmatch("[^+]+") do
        parts[#parts + 1] = seg
    end
    if #parts > 1 then
        local out = {}
        for i = 1, #parts do
            local seg = parts[i]
            if i == #parts then
                out[i] = pretty_key(seg)
            else
                out[i] = seg:sub(1, 1):upper() .. seg:sub(2):lower()
            end
        end
        return concat(out, "+")
    end

    local clean = key:gsub("_", " ")
    -- "g-p" / "g-h" are mpv key chords: render as "G P"
    clean = clean:gsub("%-", " ")
    clean = clean:lower():gsub("(%a)([%w']*)", function(a, b)
        return a:upper() .. b:lower()
    end)
    return clean
end

--- Shorten a raw `shortcut` field from menu-data.
local function shorten(raw)
    if type(raw) ~= "string" then
        return ""
    end
    local s = raw:gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then
        return ""
    end

    if s:find("WHEEL_UP", 1, true) then
        return "滚轮上"
    end
    if s:find("WHEEL_DOWN", 1, true) then
        return "滚轮下"
    end

    local cands = {}
    local order = 0
    for part in s:gmatch("[^,]+") do
        order = order + 1
        local key = part:gsub("^%s+", ""):gsub("%s+$", "")
        if key ~= "" and key ~= "*" and not key:match("^%d+$") then
            cands[#cands + 1] = { key = key, score = key_score(key, order) }
        end
    end

    if #cands == 0 then
        return ""
    end

    table.sort(cands, function(a, b)
        return a.score > b.score
    end)

    local out = pretty_key(cands[1].key)
    if #out > 14 then
        local cut = 13
        -- never split a UTF-8 sequence
        while cut > 1 and out:byte(cut + 1) ~= nil and out:byte(cut + 1) >= 128
            and out:byte(cut + 1) < 192 do
            cut = cut - 1
        end
        out = out:sub(1, cut) .. "…"
    end
    return out
end

-- ---------------------------------------------------------------------------
-- Icon resolution: translated label first, then a command pattern
-- ---------------------------------------------------------------------------

local LABEL_ICON = {
    -- playback
    ["播放"] = "play",
    ["暂停"] = "pause",
    ["停止"] = "maximize",
    -- open / playlist
    ["打开"] = "folder",
    ["打开文件..."] = "file",
    ["打开文件夹..."] = "folder",
    ["打开网络流..."] = "link",
    ["打开剪贴板链接"] = "link",
    ["播放历史"] = "refresh",
    ["稍后观看列表"] = "pin",
    ["播放列表"] = "playlist",
    ["轨道切换"] = "tracks",
    -- playback control
    ["播放控制"] = "play",
    ["图片显示时长"] = "camera",
    ["1 秒"] = "check",
    ["2 秒"] = "check",
    ["5 秒"] = "check",
    ["10 秒"] = "check",
    ["无限"] = "check",
    ["播放倍速"] = "speed",
    ["25%"] = "check",
    ["50%"] = "check",
    ["75%"] = "check",
    ["100%"] = "check",
    ["125%"] = "check",
    ["150%"] = "check",
    ["175%"] = "check",
    ["200%"] = "check",
    ["300%"] = "check",
    ["400%"] = "check",
    ["800%"] = "check",
    ["设置/清除 A-B 循环点"] = "ab_loop",
    ["单曲循环"] = "loop_one",
    ["列表循环"] = "loop_all",
    ["快进 10 秒"] = "forward",
    ["快退 10 秒"] = "rewind",
    ["快进 10 分钟"] = "forward",
    ["快退 10 分钟"] = "rewind",
    ["重新加载当前文件"] = "refresh",
    ["下一个文件"] = "next",
    ["上一个文件"] = "prev",
    ["下一个子列表"] = "chevron_right",
    ["上一个子列表"] = "chevron_right",
    ["随机打乱列表"] = "shuffle",
    ["恢复列表顺序"] = "reset",
    ["章节"] = "playlist",
    ["版本/标题"] = "file",
    -- video
    ["视频"] = "video",
    ["选择轨道"] = "tracks",
    ["填充画面"] = "aspect",
    ["拉伸铺满"] = "fullscreen",
    ["原始像素 (1:1)"] = "video",
    ["画面缩放"] = "plus",
    ["画面比例"] = "aspect",
    ["默认比例"] = "reset",
    ["重置画面位置"] = "reset",
    ["顺时针旋转 90°"] = "rotate",
    ["逆时针旋转 90°"] = "rotate",
    ["去色带 (Deband)"] = "sparkles",
    ["反交错 (Deinterlace)"] = "video",
    ["截图 (含字幕)"] = "camera",
    ["纯净截图 (无字幕)"] = "camera",
    -- audio
    ["音频"] = "audio",
    ["音频输出设备"] = "audio",
    ["声道"] = "audio",
    ["自动"] = "check",
    ["立体声"] = "check",
    ["单声道"] = "check",
    ["音量增加"] = "vol_high",
    ["音量减少"] = "vol_low",
    ["静音"] = "vol_mute",
    ["延迟 +0.1s"] = "plus",
    ["延迟 -0.1s"] = "minus",
    -- subtitles
    ["字幕"] = "subtitles",
    ["显示字幕"] = "check",
    ["放大字幕"] = "plus",
    ["缩小字幕"] = "minus",
    ["字幕台词跳转"] = "subtitles",
    ["次字幕"] = "subtitles",
    -- window
    ["窗口"] = "mini",
    ["全屏切换"] = "fullscreen",
    ["窗口边框"] = "maximize",
    ["系统标题栏"] = "minimize",
    ["窗口置顶"] = "pin",
    ["窗口缩放"] = "fullscreen",
    ["窗口截图 (含 UI)"] = "camera",
    -- view
    ["视图"] = "sparkles",
    ["播放统计信息"] = "info",
    ["文件媒体信息"] = "file",
    ["快捷键列表"] = "settings",
    ["时间进度 OSD"] = "info",
    ["切换原生 OSC"] = "sparkles",
    ["原生 OSC 布局"] = "settings",
    ["底栏"] = "check",
    ["顶栏"] = "check",
    ["悬浮栏"] = "check",
    ["方框"] = "check",
    ["紧凑框"] = "check",
    ["紧凑底栏"] = "check",
    ["紧凑顶栏"] = "check",
    -- tools / profiles
    ["配置预设 (Profiles)"] = "sparkles",
    ["工具"] = "tools",
    ["复制文件路径"] = "file",
    ["复制当前字幕"] = "subtitles",
    ["复制媒体标题"] = "file",
    ["硬件解码"] = "video",
    ["属性浏览器"] = "info",
    ["控制台"] = "tools",
    ["编辑 mpv.conf"] = "settings",
    ["编辑 input.conf"] = "settings",
    ["在线文档"] = "link",
    ["社区支持"] = "link",
    ["退出"] = "close",
    ["退出并保存进度"] = "close",
}

-- Ordered command patterns for dynamic entries (track / playlist / device / ...)
local CMD_ICON = {
    { "^playlist%-play%-index%s", "playlist" },
    { "^playlist%-next", "next" },
    { "^playlist%-prev", "prev" },
    { "^playlist%-shuffle", "shuffle" },
    { "^playlist%-unshuffle", "reset" },
    { "^set%s+video%s", "video" },
    { "^set%s+audio%-device%s", "audio" },
    { "^set%s+audio%s", "audio" },
    { "^set%s+secondary%-sid%s", "subtitles" },
    { "^set%s+sub%s", "subtitles" },
    { "^set%s+chapter%s", "playlist" },
    { "^set%s+edition%s", "file" },
    { "^apply%-profile%s", "sparkles" },
    { "^set%s+image%-display%-duration%s", "camera" },
    { "^set%s+speed%s", "speed" },
    { "^set%s+video%-zoom%s", "plus" },
    { "^set%s+video%-aspect%-override%s", "aspect" },
    { "^set%s+audio%-channels%s", "audio" },
    { "^set%s+window%-scale%s", "fullscreen" },
    { "^change%-list%s+script%-opts", "settings" },
}

local function icon_for(label, cmd)
    local direct = LABEL_ICON[label]
    if direct and icon_ok(direct) then
        return direct
    end
    if type(cmd) == "string" and cmd ~= "" then
        for i = 1, #CMD_ICON do
            local rule = CMD_ICON[i]
            if cmd:find(rule[1]) then
                if icon_ok(rule[2]) then
                    return rule[2]
                end
            end
        end
    end
    if icon_ok("info") then
        return "info"
    end
    return "check"
end

-- ---------------------------------------------------------------------------
-- Dynamic title detection (these must stay verbatim, never translated)
-- ---------------------------------------------------------------------------

local DYNAMIC_CMD = {
    "^playlist%-play%-index%s",
    "^set%s+video%s",
    "^set%s+audio%-device%s",
    "^set%s+audio%s",
    "^set%s+sub%s",
    "^set%s+secondary%-sid%s",
    "^set%s+chapter%s",
    "^set%s+edition%s",
    "^apply%-profile%s",
}

local function is_dynamic_cmd(cmd)
    if type(cmd) ~= "string" or cmd == "" then
        return false
    end
    for i = 1, #DYNAMIC_CMD do
        if cmd:find(DYNAMIC_CMD[i]) then
            return true
        end
    end
    return false
end

-- ---------------------------------------------------------------------------
-- Dialog bridges (ctx.dialogs is dot-style in services/dialogs.lua)
-- ---------------------------------------------------------------------------

local function call_action(actions, method, ...)
    if type(actions) ~= "table" then
        return nil
    end
    local fn = actions[method]
    if type(fn) ~= "function" then
        return nil
    end
    local ok, res = pcall(fn, actions, ...)
    if ok then
        return res
    end
    return nil
end

local function invoke_dialog(ctx, names, cb)
    local d = type(ctx) == "table" and ctx.dialogs or nil
    if type(d) ~= "table" then
        return false
    end
    for i = 1, #names do
        local fn = d[names[i]]
        if type(fn) == "function" then
            if pcall(fn, cb) then
                return true
            end
            if pcall(fn, d, cb) then
                return true
            end
        end
    end
    return false
end

local function toast(ctx, icon, title, subtitle)
    if type(ctx) ~= "table" or type(ctx.show_toast) ~= "function" then
        return
    end
    pcall(ctx.show_toast, icon, title, subtitle)
end

local function load_dialog_result(actions, payload)
    local list = nil
    if type(payload) == "string" then
        if payload ~= "" then
            list = { payload }
        end
    elseif type(payload) == "table" and #payload > 0 then
        list = payload
    end
    if not list then
        return false
    end
    return call_action(actions, "load_files", list, false) ~= nil
end

local function pick_files(actions, ctx)
    local ok = invoke_dialog(ctx, { "open_files", "pick_files" }, function(paths)
        load_dialog_result(actions, paths)
    end)
    if not ok then
        toast(ctx, "file", "未找到文件选择器", "缺少 dialogs.open_files")
    end
    return ok
end

local function pick_folder(actions, ctx)
    local ok = invoke_dialog(ctx, { "open_folder", "pick_folder" }, function(paths)
        load_dialog_result(actions, paths)
    end)
    if not ok then
        toast(ctx, "folder", "未找到文件夹选择器", "缺少 dialogs.open_folder")
    end
    return ok
end

local function pick_url(actions, ctx)
    local ok = invoke_dialog(ctx, { "open_url", "pick_url" }, function(url)
        if type(url) == "string" and url ~= "" then
            call_action(actions, "load_files", { url }, false)
        end
    end)
    if not ok then
        toast(ctx, "link", "未找到链接输入框", "缺少 dialogs.open_url")
    end
    return ok
end

-- ---------------------------------------------------------------------------
-- Normalisation environment
-- ---------------------------------------------------------------------------

local function new_env(state, actions, ctx)
    return {
        state = (type(state) == "table") and state or {},
        actions = actions,
        ctx = ctx,
        derive_checked = false, -- true only for the static fallback tree
    }
end

local function sep_node()
    return { type = "sep" }
end

--- Drop leading / trailing / duplicated separators.
local function clean_seps(list)
    local out = {}
    local pending = false
    for i = 1, #list do
        local it = list[i]
        if type(it) == "table" and it.type == "sep" then
            if #out > 0 then
                pending = true
            end
        else
            if pending then
                out[#out + 1] = sep_node()
                pending = false
            end
            out[#out + 1] = it
        end
    end
    return out
end

-- Derive a radio-style `checked` from live mpv state for option commands.
local function derive_checked(cmd)
    local prop, value = cmd:match("^set%s+(%S+)%s+(.+)$")
    if not prop then
        return false
    end
    value = value:gsub("^%s+", ""):gsub("%s+$", "")
    local cur = safe_prop(prop)
    if cur == nil then
        return false
    end
    local cur_s = tostring(cur)
    if cur_s == value then
        return true
    end
    local a, b = tonumber(cur_s), tonumber(value)
    if a ~= nil and b ~= nil and a == b then
        return true
    end
    if (value == "inf" and cur_s == "inf") or (value == "yes" and cur == true) then
        return true
    end
    return false
end

local function lg_open_nodes(env)
    local actions, ctx = env.actions, env.ctx
    return {
        {
            type = "item", label = "打开文件...", icon = "file",
            shortcut = "Ctrl+O", checked = false, disabled = false,
            danger = false, cmd = nil, raw_title = "Open file...",
            action = function() pick_files(actions, ctx) end,
        },
        {
            type = "item", label = "打开文件夹...", icon = "folder",
            shortcut = "Ctrl+Shift+O", checked = false, disabled = false,
            danger = false, cmd = nil, raw_title = "Open folder...",
            action = function() pick_folder(actions, ctx) end,
        },
        {
            type = "item", label = "打开网络流...", icon = "link",
            shortcut = "Ctrl+U", checked = false, disabled = false,
            danger = false, cmd = nil, raw_title = "Open network stream...",
            action = function() pick_url(actions, ctx) end,
        },
        sep_node(),
    }
end

local normalize_list -- forward declaration

--- @return table|nil normalised node
local function normalize_node(node, env, depth)
    if type(node) ~= "table" then
        return nil
    end

    if depth > 12 then
        return nil
    end

    if node.type == "separator" then
        return sep_node()
    end

    if has_state(node, "hidden") then
        return nil
    end

    local state = env.state
    local idle = (state.idle == true)

    local raw_title = demnemonic(node.title)
    local cmd = (type(node.cmd) == "string" and node.cmd ~= "") and node.cmd or nil

    -- Dynamic titles (tracks, devices, playlist files, chapters, editions,
    -- profiles) stay verbatim even if they collide with a static key.
    local dynamic = is_dynamic_cmd(cmd)
    local label = dynamic and raw_title or translate(raw_title)

    local is_sub = (type(node.submenu) == "table") or node.type == "submenu"

    -- ---- submenu ---------------------------------------------------------
    if is_sub then
        local children = normalize_list(node.submenu, env, depth + 1)

        if raw_title == "Open" then
            -- Native LiquidGlass pickers first, then official Clipboard /
            -- History / Watch later.
            local merged = lg_open_nodes(env)
            for i = 1, #children do
                merged[#merged + 1] = children[i]
            end
            children = clean_seps(merged)
        end

        return {
            type = "submenu",
            label = (label ~= "" and label) or "菜单",
            icon = icon_for((label ~= "" and label) or "", cmd),
            shortcut = shorten(node.shortcut),
            disabled = has_state(node, "disabled"),
            children = children,
            raw_title = raw_title,
            cmd = cmd,
        }
    end

    -- ---- item ------------------------------------------------------------
    -- Virtual idle aurora stream must never appear inside $playlist.
    if is_aurora(raw_title) or is_aurora(label) then
        return nil
    end
    if cmd then
        local pidx = cmd:match("^playlist%-play%-index%s+(%d+)$")
        if pidx then
            local entry = playlist_entry(tonumber(pidx) + 1)
            if entry then
                local src = entry.filename or entry.path or entry.title or ""
                if is_aurora(src) then
                    return nil
                end
                -- Always display clean filename for local playlist items (never flip to embedded container title)
                if type(src) == "string" and src ~= "" and not src:match("^%a[%w+.-]*://") then
                    local fname = src:match("([^/\\]+)$")
                    if fname and fname ~= "" then
                        label = fname
                    end
                end
            end
        end
    end

    local disabled = has_state(node, "disabled")
    local checked = has_state(node, "checked")

    -- Idle aurora mode: consistent Play/Pause/Stop/Copy overrides.
    if idle then
        if raw_title == "Play" then
            disabled = true
        elseif raw_title == "Pause" then
            return nil
        elseif raw_title == "Stop" then
            disabled = true
        elseif raw_title == "Copy path" or raw_title == "Copy title" then
            disabled = true
        end
    end

    -- Stretch is LiquidGlass-managed: keepaspect stays "no", the shader keeps
    -- painting the full canvas and ctx.sync_video_rect() owns the video rect.
    local stretch = (cmd ~= nil) and (cmd:find("cycle keepaspect", 1, true) ~= nil)
    if stretch then
        checked = (state.stretch_mode == true)
        disabled = false
    end

    if not checked and env.derive_checked and cmd ~= nil then
        checked = derive_checked(cmd)
    end

    local danger = (raw_title == "Quit" or raw_title == "Quit and save position")

    return {
        type = "item",
        label = (label ~= "" and label) or raw_title,
        icon = icon_for((label ~= "" and label) or raw_title, cmd),
        shortcut = shorten(node.shortcut),
        checked = checked and true or false,
        disabled = disabled and true or false,
        danger = danger,
        cmd = cmd,
        raw_title = raw_title,
        action = nil,
    }
end

normalize_list = function(list, env, depth)
    local out = {}
    if type(list) ~= "table" then
        return out
    end
    depth = depth or 0
    for i = 1, #list do
        local n = normalize_node(list[i], env, depth)
        if n then
            out[#out + 1] = n
        end
    end
    return clean_seps(out)
end

-- ---------------------------------------------------------------------------
-- Static fallback tree, mirroring official etc/menu.conf (mpv master)
-- ---------------------------------------------------------------------------

local function raw_node(title, cmd, state)
    return { title = title, cmd = cmd, state = state }
end

local function raw_sub(title, children, state)
    return { title = title, type = "submenu", submenu = children, state = state }
end

local function raw_sep()
    return { type = "separator" }
end

local BUILTIN_PROFILES = {
    box = true,
    ["builtin-pseudo-gui"] = true,
    ["default"] = true,
    encoding = true,
    fast = true,
    ["gpu-hq"] = true,
    ["high-quality"] = true,
    libmpv = true,
    ["low-latency"] = true,
    ["osd-box"] = true,
    ["pseudo-gui"] = true,
    ["sub-box"] = true,
    ["sw-fast"] = true,
}

local function fb_playlist()
    local items = {}
    local pl = safe_native("playlist")
    if type(pl) ~= "table" then
        return items
    end
    for i = 1, #pl do
        local e = pl[i]
        if type(e) == "table" then
            local src = e.filename or e.path or ""
            if not is_aurora(src) then
                local is_url = type(src) == "string" and src:match("^%a[%w+.-]*://") ~= nil
                local fname = type(src) == "string" and src:match("([^/\\]+)$") or nil
                local title = is_url and (e.title or src) or (fname or e.title or src)
                local nd = raw_node(escape_amp(tostring(title)),
                    "playlist-play-index " .. (i - 1), nil)
                if e.current then
                    nd.state = { "checked" }
                end
                items[#items + 1] = nd
            end
        end
    end
    return items
end

local TRACK_LAYOUT = { [1] = "单声道", [2] = "立体声", [3] = "2.1", [6] = "5.1", [8] = "7.1" }

-- 轨道条目文案：语言 + 标题（两者都要，之前只有 `title or lang`）+ 类型相关的补充
-- （音频给声道布局、视频给分辨率、字幕给强制/外挂）+ 编码，最后按需加类型前缀。
-- 语言为 `und`（未标注）时不显示，避免每条都出现 "und"。
local function fb_track_label(track, with_type)
    local parts = {}
    local lang, title = track.lang, track.title
    if type(lang) == "string" and lang ~= "" and lang ~= "und" then
        parts[#parts + 1] = lang
    end
    if type(title) == "string" and title ~= "" then
        parts[#parts + 1] = title
    end
    if #parts == 0 then
        parts[#parts + 1] = "ID " .. tostring(track.id)
    end
    if track.type == "audio" then
        local ch = tonumber(track.channels) or tonumber(track["demux-channel-count"])
        if ch and ch > 0 then
            parts[#parts + 1] = TRACK_LAYOUT[ch] or (tostring(ch) .. " 声道")
        end
    elseif track.type == "video" then
        local w, h = tonumber(track["demux-w"]), tonumber(track["demux-h"])
        if w and h and w > 0 and h > 0 then
            parts[#parts + 1] = fmt("%dx%d", w, h)
        end
    end
    if track.codec then
        parts[#parts + 1] = tostring(track.codec)
    end
    if track.forced then parts[#parts + 1] = "强制" end
    if track.external then parts[#parts + 1] = "外挂" end
    if track.default and not track.selected then parts[#parts + 1] = "默认" end

    local name = concat(parts, " · ")
    if with_type then
        local prefix = "轨道: "
        if track.type == "video" then
            prefix = "视频: "
        elseif track.type == "audio" then
            prefix = "音频: "
        elseif track.type == "sub" then
            prefix = "字幕: "
        end
        name = prefix .. name
    end
    return name
end

-- 测试钩子：让 `lg-debug-set` / 单测脚本可以直接验证条目文案（纯函数，无副作用）
M.debug_track_label = fb_track_label

local TRACK_ORDER = { video = 1, audio = 2, sub = 3 }

local function fb_tracks(only_type, property)
    local items = {}
    local list = safe_native("track-list")
    if type(list) ~= "table" then
        return items
    end

    local sorted = {}
    for i = 1, #list do
        sorted[i] = list[i]
    end
    table.sort(sorted, function(a, b)
        local pa = TRACK_ORDER[a.type] or 9
        local pb = TRACK_ORDER[b.type] or 9
        if pa ~= pb then
            return pa < pb
        end
        return (tonumber(a.id) or 0) < (tonumber(b.id) or 0)
    end)

    local last_type = nil
    for _, track in ipairs(sorted) do
        if type(track) == "table" and (only_type == nil or track.type == only_type) then
            if only_type == nil and last_type and last_type ~= track.type then
                items[#items + 1] = raw_sep()
            end
            last_type = track.type
            local nd = raw_node(escape_amp(fb_track_label(track, only_type == nil)),
                "set " .. (property or track.type) .. " " .. tostring(track.id), nil)
            if track.selected then
                nd.state = { "checked" }
            end
            items[#items + 1] = nd
        end
    end
    return items
end

local function fb_chapters()
    local items = {}
    local list = safe_native("chapter-list")
    if type(list) ~= "table" then
        return items
    end
    local current = tonumber(safe_native("chapter")) or -1
    for i = 1, #list do
        local ch = list[i]
        if type(ch) == "table" then
            local nd = raw_node(escape_amp(tostring(ch.title or ("Chapter " .. i))),
                "set chapter " .. (i - 1), nil)
            if i == current + 1 then
                nd.state = { "checked" }
            end
            items[#items + 1] = nd
        end
    end
    return items
end

local function fb_editions()
    local items = {}
    local list = safe_native("edition-list")
    if type(list) ~= "table" then
        return items
    end
    local current = tonumber(safe_native("current-edition")) or -1
    for i = 1, #list do
        local ed = list[i]
        if type(ed) == "table" then
            local name = ed.title or ("Edition " .. tostring((tonumber(ed.id) or (i - 1)) + 1))
            local nd = raw_node(escape_amp(tostring(name)), "set edition " .. (i - 1), nil)
            if i == current + 1 then
                nd.state = { "checked" }
            end
            items[#items + 1] = nd
        end
    end
    return items
end

local function fb_audio_devices()
    local items = {}
    local list = safe_native("audio-device-list")
    if type(list) ~= "table" then
        return items
    end
    local current = safe_prop("audio-device")
    for i = 1, #list do
        local dev = list[i]
        if type(dev) == "table" then
            local name = tostring(dev.name or ("device " .. i))
            local label = name
            if dev.description then
                label = name .. " (" .. tostring(dev.description) .. ")"
            end
            local qname = '"' .. name:gsub('[\\"]', '\\%0') .. '"'
            local nd = raw_node(escape_amp(label), "set audio-device " .. qname, nil)
            if current ~= nil and name == current then
                nd.state = { "checked" }
            end
            items[#items + 1] = nd
        end
    end
    return items
end

local function fb_profiles()
    local items = {
        raw_node("fast", "apply-profile fast"),
        raw_node("high-quality", "apply-profile high-quality"),
        raw_node("osd-box", "apply-profile osd-box"),
        raw_node("sub-box", "apply-profile sub-box"),
        raw_node("box", "apply-profile box"),
    }

    local user = {}
    local list = safe_native("profile-list")
    if type(list) == "table" then
        for i = 1, #list do
            local prof = list[i]
            if type(prof) == "table" and type(prof.name) == "string"
                and not BUILTIN_PROFILES[prof.name] then
                user[#user + 1] = prof.name
            end
        end
    end
    table.sort(user)

    if user[1] then
        items[#items + 1] = raw_sep()
    end
    for i = 1, #user do
        local qprof = '"' .. user[i]:gsub('[\\"]', '\\%0') .. '"'
        items[#items + 1] = raw_node(escape_amp(user[i]),
            "apply-profile " .. qprof)
    end
    return items
end

local function fb_dynamic(title, children)
    local state = nil
    if #children == 0 then
        state = { "disabled" }
    end
    return raw_sub(title, children, state)
end

--- Raw fallback tree: official etc/menu.conf, dynamic submenus expanded live.
local function fallback_raw(env)
    local state = env.state
    local idle = (state.idle == true)
    local paused = safe_bool("pause")

    local play_state = nil
    if not paused and not idle then
        play_state = { "hidden" }
    elseif idle then
        play_state = { "disabled" }
    end

    local pause_state = nil
    if idle or paused then
        pause_state = { "hidden" }
    end

    local stop_state = idle and { "disabled" } or nil

    local images_sub = {
        raw_node("1 second", "set image-display-duration 1"),
        raw_node("2 seconds", "set image-display-duration 2"),
        raw_node("5 seconds", "set image-display-duration 5"),
        raw_node("10 seconds", "set image-display-duration 10"),
        raw_node("Infinite", "set image-display-duration inf"),
    }

    local speed_sub = {}
    local speeds = { "0.25", "0.50", "0.75", "1", "1.25", "1.50", "1.75", "2", "4", "8" }
    local speed_labels = { "25%", "50%", "75%", "100%", "125%", "150%", "175%", "200%", "400%", "800%" }
    for i = 1, #speeds do
        speed_sub[#speed_sub + 1] = raw_node(escape_amp(speed_labels[i]), "set speed " .. speeds[i])
    end

    local zoom_sub = {
        raw_node("&50%", "set video-zoom -1"),
        raw_node("&100%", "set video-zoom  0"),
        raw_node("&200%", "set video-zoom  1"),
    }

    local aspect_sub = {
        raw_node("&16:9", "set video-aspect-override 16:9"),
        raw_node("&4:3", "set video-aspect-override 4:3"),
        raw_node("&2.35:1", "set video-aspect-override 2.35:1"),
        raw_node("&Default", "set video-aspect-override no"),
    }

    local channels_sub = {
        raw_node("&Auto", "set audio-channels auto-safe"),
        raw_node("&Stereo", "set audio-channels stereo"),
        raw_node("&Mono", "set audio-channels mono"),
    }

    local window_scale_sub = {
        raw_node("50%", "set window-scale 0.5"),
        raw_node("100%", "set window-scale 1"),
        raw_node("200%", "set window-scale 2"),
        raw_node("300%", "set window-scale 3"),
    }

    local osc_sub = {
        raw_node("&Bottom bar", "no-osd change-list script-opts append osc-layout=bottombar"),
        raw_node("&Top bar", "no-osd change-list script-opts append osc-layout=topbar"),
        raw_node("&Floating", "no-osd change-list script-opts append osc-layout=floating"),
        raw_node("B&ox", "no-osd change-list script-opts append osc-layout=box"),
        raw_node("&Slimbox", "no-osd change-list script-opts append osc-layout=slimbox"),
        raw_node("S&lim bottom bar", "no-osd change-list script-opts append osc-layout=slimbottombar"),
        raw_node("Sl&im top bar", "no-osd change-list script-opts append osc-layout=slimtopbar"),
    }

    local playback_sub = {
        raw_sub("&Display duration", images_sub),
        raw_sub("Sp&eed", speed_sub),
        raw_sep(),
        raw_node("Set/clear &A-B loop points", "ab-loop"),
        raw_node("&Loop file", "cycle-values loop-file inf no"),
        raw_node("L&oop playlist", "cycle-values loop-playlist inf no"),
        raw_sep(),
        raw_node("Seek &10 seconds forward", "seek  10"),
        raw_node("Seek 1&0 seconds backward", "seek -10"),
        raw_node("Seek 10 &minutes forward", "seek  600"),
        raw_node("Seek 10 m&inutes backward", "seek -600"),
        raw_sep(),
        raw_node("&Reload",
            'set file-local-options/start ${=time-pos}; playlist-play-index current yes; show-text "Reloading current file..."'),
        raw_node("&Next file", "playlist-next"),
        raw_node("&Previous file", "playlist-prev"),
        raw_sep(),
        raw_node("N&ext sub-playlist", "playlist-next-playlist"),
        raw_node("P&revious sub-playlist", "playlist-prev-playlist"),
        raw_sep(),
        raw_node("&Shuffle", "playlist-shuffle"),
        raw_node("&Unshuffle", "playlist-unshuffle"),
    }

    local video_sub = {
        fb_dynamic("&Track", fb_tracks("video", "video")),
        raw_sep(),
        raw_node("&Fill",
            "no-osd cycle-values panscan 0 1; no-osd set video-unscaled no; no-osd set video-zoom 0"),
        raw_node("&Stretch", "no-osd cycle keepaspect"),
        raw_node("&Unscaled",
            "no-osd cycle-values video-unscaled yes no; no-osd set video-zoom 0; no-osd set panscan 0"),
        raw_sub("&Zoom", zoom_sub),
        raw_sub("&Aspect ratio", aspect_sub),
        raw_node("&Center",
            "no-osd set video-pan-x 0; no-osd set video-pan-y 0; no-osd set video-align-x 0; no-osd set video-align-y 0"),
        raw_sep(),
        raw_node("Rotate &clockwise", "cycle-values video-rotate 90 180 270 0"),
        raw_node("Rotate c&ounterclockwise", "cycle-values video-rotate 270 180 90 0"),
        raw_sep(),
        raw_node("&Deband", "cycle deband"),
        raw_node("D&einterlace", "cycle deinterlace"),
        raw_sep(),
        raw_node("&Screenshot", "screenshot"),
        raw_node("Screenshot &without subtitles", "screenshot video"),
    }

    local audio_sub = {
        fb_dynamic("&Track", fb_tracks("audio", "audio")),
        fb_dynamic("&Devices", fb_audio_devices()),
        raw_sub("&Channels", channels_sub),
        raw_sep(),
        raw_node("Increase &volume", "add volume  2"),
        raw_node("Decrease v&olume", "add volume -2"),
        raw_node("&Mute", "cycle mute"),
        raw_sep(),
        raw_node("Increase d&elay", "add audio-delay  0.1"),
        raw_node("Decrease de&lay", "add audio-delay -0.1"),
    }

    local secondary_sub_sub = {
        fb_dynamic("&Track", fb_tracks("sub", "secondary-sid")),
        raw_node("&Visible", "cycle secondary-sub-visibility"),
        raw_sep(),
        raw_node("Increase &delay", "add secondary-sub-delay  0.1"),
        raw_node("Decrease d&elay", "add secondary-sub-delay -0.1"),
        raw_sep(),
        raw_node("&Lines", "script-binding select/select-secondary-subtitle-line"),
    }

    local subtitle_sub = {
        fb_dynamic("&Track", fb_tracks("sub", "sub")),
        raw_node("&Visible", "script-message lg-toggle-sub"),
        raw_sep(),
        raw_node("Increase &delay", "add sub-delay  0.1"),
        raw_node("Decrease d&elay", "add sub-delay -0.1"),
        raw_sep(),
        raw_node("Scale &up", "add sub-scale  0.1"),
        raw_node("Scale d&own", "add sub-scale -0.1"),
        raw_sep(),
        raw_node("&Lines", "script-binding select/select-subtitle-line"),
        raw_sub("&Secondary subtitle", secondary_sub_sub),
    }

    local window_sub = {
        raw_node("&Fullscreen", "cycle fullscreen"),
        raw_node("&Border", "cycle border"),
        raw_node("&Title bar", "cycle title-bar"),
        raw_node("&Always on top", "cycle ontop"),
        raw_sub("&Window scale", window_scale_sub),
        raw_sep(),
        raw_node("&Screenshot window", "screenshot window"),
    }

    local view_sub = {
        raw_node("&Playback statistics", "script-binding stats/display-page-1-toggle"),
        raw_node("&File information", "script-binding stats/display-page-5-toggle"),
        raw_node("&Key bindings", "script-binding stats/display-page-4-toggle"),
        raw_node("&Time OSD", "no-osd cycle-values osd-level 3 1"),
        raw_node("&Cycle OSC visibility", "script-binding osc/visibility"),
        raw_sub("&OSC layout", osc_sub),
    }

    local tools_sub = {
        raw_node("Copy &path", "set clipboard/text ${path}"),
        raw_node("Copy &subtitle", "set clipboard/text ${sub-text}"),
        raw_node("Copy &title", "set clipboard/text ${media-title}"),
        raw_sep(),
        raw_node("&Hardware decoding", "cycle-values hwdec no auto"),
        raw_node("&Key bindings", "script-binding select/select-binding"),
        raw_node("P&roperties", "script-binding select/show-properties"),
        raw_node("&Console", "script-binding commands/open"),
        raw_sep(),
        raw_node("&Edit config file", "script-binding select/edit-config-file"),
        raw_node("Edit key &bindings", "script-binding select/edit-input-conf"),
        raw_sep(),
        raw_node("&Online documentation", "script-binding select/open-docs"),
        raw_node("S&upport", "script-binding select/open-chat"),
    }

    local root = {
        raw_node("Pla&y", "cycle pause", play_state),
        raw_node("Pa&use", "cycle pause", pause_state),
        raw_node("&Stop", "stop", stop_state),
        raw_sep(),
        raw_sub("Ope&n", {
            raw_node("&Clipboard",
                "update-clipboard text; loadfile ${clipboard/text}; show-text '+ ${clipboard/text}'"),
            raw_node("&History", "script-binding select/select-watch-history"),
            raw_node("&Watch later", "script-binding select/select-watch-later"),
        }),
        fb_dynamic("&Playlist", fb_playlist()),
        raw_sep(),
        fb_dynamic("&Tracks", fb_tracks(nil, nil)),
        raw_sub("P&layback", playback_sub),
        raw_sep(),
        fb_dynamic("&Chapters", fb_chapters()),
        fb_dynamic("&Editions/Titles", fb_editions()),
        raw_sep(),
        raw_sub("&Video", video_sub),
        raw_sub("&Audio", audio_sub),
        raw_sub("&Subtitle", subtitle_sub),
        raw_sep(),
        raw_sub("&Window", window_sub),
        raw_sub("V&iew", view_sub),
        raw_sep(),
        fb_dynamic("P&rofiles", fb_profiles()),
        raw_sub("T&ools", tools_sub),
        raw_sep(),
        raw_node("&Quit", "quit"),
        raw_node("Quit an&d save position", "quit-watch-later"),
    }

    return root
end

-- ---------------------------------------------------------------------------
-- Public API
-- ---------------------------------------------------------------------------

local function live_menu_data()
    local data = safe_native("menu-data")
    if type(data) == "table" and #data > 0 then
        return data
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- LiquidGlass injection: "回到主选单" directly above the Quit entries
-- ---------------------------------------------------------------------------

local function is_quit_node(it)
    if type(it) ~= "table" or it.type == "submenu" then return false end
    local rt = it.raw_title
    if rt == "Quit" or rt == "Quit and save position" then return true end
    local cmd = it.cmd
    return cmd == "quit" or cmd == "quit-watch-later"
end

--- 分P 时长格式化："" / "MM:SS" / "H:MM:SS"
local function fmt_page_dur(sec)
    sec = tonumber(sec)
    if not sec or sec <= 0 then
        return ""
    end
    sec = floor(sec)
    local h = floor(sec / 3600)
    local m = floor((sec % 3600) / 60)
    local s = sec % 60
    if h >= 1 then
        return fmt("%d:%02d:%02d", h, m, s)
    end
    return fmt("%02d:%02d", m, s)
end

--- 把右建菜单里的 "Editions/Titles"（版本/标题）原地换成 B 站"分P"/"选集"子菜单。
--- 仅在 B 站非直播视频下生效；其它站点/直播保持原树不动。
--- bili_is_bangumi == true 时按番剧/影视"选集"文案渲染，普通视频保持"分P"。
local function replace_bili_pages_node(tree, env)
    if type(tree) ~= "table" or type(env) ~= "table" then
        return tree
    end
    local st = env.state
    if type(st) ~= "table" then
        return tree
    end
    if st.web_site ~= "bilibili" or st.is_live == true then
        return tree
    end

    local at = nil
    for i = 1, #tree do
        local node = tree[i]
        if type(node) == "table" and node.raw_title == "Editions/Titles" then
            at = i
            break
        end
    end
    if not at then
        return tree
    end

    local is_bg = (st.bili_is_bangumi == true)
    local noun = is_bg and "选集" or "分P"
    local pages = st.bili_pages
    local cur_p = tonumber(st.bili_page) or 1
    local loading = (st.bili_pages_loading == true)

    local node = {
        type = "submenu",
        label = noun,
        icon = "playlist",
        shortcut = "",
        disabled = true,
        children = {},
        raw_title = "Editions/Titles",
        cmd = nil,
    }

    if type(pages) == "table" and #pages > 1 then
        node.label = fmt("%s (%d/%d)", noun, cur_p, #pages)
        node.disabled = false
        local children = {}
        for i = 1, #pages do
            local pg = pages[i]
            if type(pg) == "table" then
                local pno = pg.page
                local part = tostring(pg.part or "")
                local is_cur = (pno == cur_p)
                local label
                if is_bg then
                    label = fmt("%s  %s", tostring(pno),
                        (part ~= "" and part or ("第 " .. tostring(pno) .. " 集")))
                else
                    label = fmt("P%s  %s", tostring(pno),
                        (part ~= "" and part or ("第 " .. tostring(pno) .. " P")))
                end
                children[#children + 1] = {
                    type = "item",
                    label = label,
                    icon = is_cur and "play" or "playlist",
                    shortcut = fmt_page_dur(pg.duration),
                    checked = is_cur,
                    disabled = false,
                    danger = false,
                    cmd = nil,
                    raw_title = "bili_page_" .. tostring(pno),
                    action = function()
                        if type(env.ctx) == "table" and type(env.ctx.web_select_page) == "function" then
                            pcall(env.ctx.web_select_page, pg.page)
                        end
                    end,
                }
            end
        end
        node.children = children
    elseif loading then
        node.label = fmt("%s (加载中…)", noun)
        node.disabled = true
        node.children = {}
    elseif type(pages) == "table" and #pages == 1 then
        node.label = is_bg and "选集 (共1集)" or "分P (共1P)"
        node.disabled = true
        node.children = {}
    else
        node.label = noun
        node.disabled = true
        node.children = {}
    end

    tree[at] = node
    return tree
end

--- Stops playback and drops back to the idle aurora hero page.
--- Injected into both trees (live menu-data and the static fallback), so the
--- entry sits in the same place no matter which source is active.
local function inject_home_node(tree, env)
    if type(tree) ~= "table" then return tree end
    for i = 1, #tree do
        local it = tree[i]
        if type(it) == "table" and it.id == "lg_home" then return tree end
    end
    local at = #tree + 1
    for i = 1, #tree do
        if is_quit_node(tree[i]) then at = i; break end
    end
    local st = env.state
    local node = {
        id = "lg_home",
        type = "item",
        label = "回到主选单",
        icon = "home",
        disabled = (type(st) == "table" and st.idle == true) or false,
        raw_title = "回到主选单",
        action = function()
            pcall(mp.command, "stop")
            local ctx = env.ctx
            if type(ctx) == "table" and type(ctx.enter_idle_aurora) == "function" then
                pcall(ctx.enter_idle_aurora)
            end
        end,
    }
    table.insert(tree, at, node)
    return tree
end

--- Opens the advanced settings window on its "ui" (用户界面) category.
--- Injected into both the live menu-data tree and the static fallback, directly
--- after the home entry and before the first Quit entry.
local function inject_advanced_settings_node(tree, env)
    if type(tree) ~= "table" then return tree end
    for i = 1, #tree do
        local it = tree[i]
        if type(it) == "table" and it.id == "lg_advanced_settings" then return tree end
    end
    local at = #tree + 1
    for i = 1, #tree do
        if is_quit_node(tree[i]) then at = i; break end
    end
    local node = {
        id = "lg_advanced_settings",
        type = "item",
        label = "高级设置",
        icon = "settings",
        shortcut = "",
        checked = false,
        disabled = false,
        danger = false,
        cmd = nil,
        raw_title = "高级设置",
        action = function()
            local actions = env.actions
            if type(actions) == "table" and type(actions.open_advanced_settings) == "function" then
                local ok = pcall(actions.open_advanced_settings, actions, "ui")
                if ok then return end
            end
            pcall(mp.commandv, "script-message", "lg-open-advanced", "ui")
        end,
    }
    table.insert(tree, at, node)
    return tree
end

local function make_shortcut_action(env)
    return function()
        local ctx = env.ctx
        if type(ctx) == "table" and type(ctx.open_shortcut_manager) == "function" then
            local ok = pcall(ctx.open_shortcut_manager)
            if ok then return end
        end
        pcall(mp.commandv, "script-message", "lg-shortcuts")
    end
end

local function make_shortcut_node(env)
    return {
        id = "lg_shortcut_settings",
        type = "item",
        label = "快捷键设置",
        icon = "settings",
        shortcut = "",
        checked = false,
        disabled = false,
        danger = false,
        cmd = nil,
        raw_title = "快捷键设置",
        action = make_shortcut_action(env),
    }
end

local function is_tools_menu_node(it)
    if type(it) ~= "table" then return false end
    local raw = type(it.raw_title) == "string" and it.raw_title:lower() or ""
    local label = type(it.label) == "string" and it.label or ""
    return raw == "tools" or label == "工具"
end

local function is_legacy_shortcut_node(it)
    if type(it) ~= "table" then return false end
    local raw = type(it.raw_title) == "string" and it.raw_title:lower() or ""
    local label = type(it.label) == "string" and it.label or ""
    return raw == "edit key bindings" or raw == "key bindings"
        or label == "编辑 input.conf" or label == "快捷键列表"
        or it.id == "lg_shortcut_settings_inline"
        or it.id == "lg_shortcut_settings"
end

--- Remove duplicate/leading separators left after replacing legacy entries.
local function tidy_submenu(items)
    local out = {}
    for i = 1, #items do
        local it = items[i]
        local sep = type(it) == "table" and it.type == "sep"
        if sep then
            local prev = out[#out]
            if prev and prev.type ~= "sep" then out[#out + 1] = it end
        else
            out[#out + 1] = it
        end
    end
    while #out > 0 and type(out[#out]) == "table" and out[#out].type == "sep" do
        out[#out] = nil
    end
    return out
end

--- Remove upstream "Key bindings" / "Edit key bindings" (快捷键列表 /
--- 编辑 input.conf) entries from Tools subtrees; they are replaced by the
--- single root-level entry directly below Tools.
local function strip_legacy_shortcuts_in_tools(tree, depth)
    if type(tree) ~= "table" or (depth or 0) > 12 then return end
    for i = 1, #tree do
        local it = tree[i]
        if type(it) == "table" then
            if is_tools_menu_node(it) and type(it.children) == "table" then
                local kids = {}
                for j = 1, #it.children do
                    local kid = it.children[j]
                    if not (type(kid) == "table" and is_legacy_shortcut_node(kid)) then
                        kids[#kids + 1] = kid
                        if type(kid) == "table" and type(kid.children) == "table" then
                            strip_legacy_shortcuts_in_tools(kid.children, (depth or 0) + 1)
                        end
                    end
                end
                it.children = tidy_submenu(kids)
            elseif type(it.children) == "table" then
                strip_legacy_shortcuts_in_tools(it.children, (depth or 0) + 1)
            end
        end
    end
end

--- Put ONE "快捷键设置" entry at root level immediately BELOW the Tools
--- button (not inside its submenu). Tools legacy entries are stripped so
--- nothing duplicates inside Tools.
local function arrange_shortcut_menu(tree, env)
    if type(tree) ~= "table" then return tree end
    strip_legacy_shortcuts_in_tools(tree, 0)
    -- Defensive: drop any stale shortcut entries from earlier normalization.
    for i = #tree, 1, -1 do
        local it = tree[i]
        if type(it) == "table" and (it.id == "lg_shortcut_settings"
            or it.id == "lg_shortcut_settings_inline") then
            table.remove(tree, i)
        end
    end
    local at = nil
    for i = 1, #tree do
        if is_tools_menu_node(tree[i]) then
            at = i + 1
            break
        end
    end
    if not at then
        at = #tree + 1
        for i = 1, #tree do
            if is_quit_node(tree[i]) then at = i; break end
        end
    end
    table.insert(tree, at, make_shortcut_node(env))
    return tree
end

--- Build the normalised LiquidGlass menu tree.
--- @param state table shared UI state (reads: idle, stretch_mode)
--- @param actions table media_actions instance
--- @param ctx table UI context (dialogs, show_toast, ...)
--- @return table array of normalised nodes
function M.build_tree(state, actions, ctx)
    local env = new_env(state, actions, ctx)

    local tree = nil
    local data = live_menu_data()

    if data then
        env.derive_checked = false
        tree = normalize_list(data, env, 0)
        if #tree == 0 then
            tree = nil
        end
    end

    if not tree then
        env.derive_checked = true
        tree = normalize_list(fallback_raw(env), env, 0)
    end

    tree = tree or {}
    replace_bili_pages_node(tree, env)
    inject_home_node(tree, env)
    inject_advanced_settings_node(tree, env)
    arrange_shortcut_menu(tree, env)
    return tree
end

--- Execute a normalised menu node.
--- @return boolean true when something ran
function M.exec(item, state, actions, ctx)
    if type(item) ~= "table" or item.disabled == true then
        return false
    end
    if item.type == "sep" or item.type == "submenu" then
        return false
    end
    if type(state) ~= "table" then
        state = {}
    end

    if type(item.action) == "function" then
        pcall(item.action)
        return true
    end

    local cmd = item.cmd
    if type(cmd) ~= "string" or cmd == "" then
        return false
    end

    -- Stretch: LiquidGlass owns the geometry. keepaspect must stay "no" so the
    -- GPU glass shader keeps painting the full canvas.
    if cmd:find("cycle keepaspect", 1, true) then
        state.stretch_mode = not state.stretch_mode
        state.preserve_aspect = not state.stretch_mode
        pcall(mp.set_property_bool, "keepaspect", false)
        if type(actions) == "table" and type(actions.save_ui_prefs) == "function" then
            local ok, err = pcall(actions.save_ui_prefs, actions)
            if not ok and mp and mp.msg then
                mp.msg.warn("mpv_menu: save_ui_prefs failed: " .. tostring(err))
            end
        end
        if type(ctx) == "table" then
            if type(ctx.sync_video_rect) == "function" then
                pcall(ctx.sync_video_rect)
            end
            if type(ctx.show_toast) == "function" then
                pcall(ctx.show_toast, "aspect", "画面拉伸",
                    state.stretch_mode and "已开启" or "已关闭")
            end
        end
        return true
    end

    if cmd == "cycle pause" then
        if type(actions) == "table" and type(actions.toggle_pause) == "function" then
            pcall(actions.toggle_pause, actions)
        else
            pcall(mp.command, cmd)
        end
        return true
    end

    if cmd == "stop" then
        pcall(mp.command, "stop")
        if type(ctx) == "table" and type(ctx.enter_idle_aurora) == "function" then
            pcall(ctx.enter_idle_aurora)
        end
        return true
    end

    local vol_delta = cmd:match("^add%s+volume%s+([+-]?[%d%.]+)$")
    if vol_delta and type(actions) == "table" and type(actions.add_volume) == "function" then
        pcall(actions.add_volume, actions, tonumber(vol_delta))
        return true
    end

    if cmd:match("^cycle%s+mute$") and type(actions) == "table" and type(actions.toggle_mute) == "function" then
        pcall(actions.toggle_mute, actions)
        return true
    end

    if cmd == "quit" or cmd == "quit-watch-later" then
        if type(ctx) == "table" and type(ctx.audio_shutdown) == "function" then
            pcall(ctx.audio_shutdown)
        end
        pcall(mp.set_property, "lavfi-complex", "")
        pcall(mp.command, cmd)
        return true
    end

    pcall(mp.command, cmd)
    return true
end

--- Exposed for debugging / unit checks.
M.icons_available = function()
    local out = {}
    for name in pairs(ICON_OK) do
        out[#out + 1] = name
    end
    table.sort(out)
    return out
end

M.shorten_shortcut = shorten
M.translate_title = translate

return M
