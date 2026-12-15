--[[
    liquid_glass_ui / services / keybindings.lua

    自定义快捷键服务：动作目录、当前生效键、冲突检测、运行时强制绑定、
    捕获、持久化与默认恢复。Lua 5.1 / LuaJIT，兼容 mpv 0.42。

    local kb = require("services.keybindings").new(state)
    kb:start()
    kb:set_override("cycle_audio", "Ctrl+k")
    kb:begin_capture("mute")
    kb:shutdown()
]]

local mp = require("mp")
local utils = require("mp.utils")

local unpack_fn = unpack or table.unpack

local M = {}
local KB = {}
KB.__index = KB

local STORE_FILE = "lg_shortcuts.json"
local STORE_VERSION = 1
local BIND_PREFIX = "lg_sc_bind_"
local OFF_PREFIX = "lg_sc_off_"
local CAP_PREFIX = "lg_sc_cap_"

local CATEGORIES = {
    { id = "playback",  title = "播放控制",       icon = "play" },
    { id = "sound",     title = "声音与速度",     icon = "vol_mid" },
    { id = "subtitles", title = "字幕与轨道",     icon = "subtitles" },
    { id = "window",    title = "窗口控制",       icon = "video" },
    { id = "panels",    title = "面板导航",       icon = "tools" },
    { id = "capture",   title = "截图与文件",     icon = "camera" },
    { id = "tools",     title = "工具与其他",     icon = "settings" },
}

local function copy_category(c)
    return { id = c.id, title = c.title, icon = c.icon }
end

-- 每个动作的 args 都是字符串数组；视图只拿副本，不需要也不应改动内部表。
local ACTIONS = {
    -- 播放控制
    {
        id = "play_pause", cat = "playback", label = "播放 / 暂停",
        desc = "暂停或继续当前播放；播放结束后按一次从头重播。",
        msg = "lg-toggle-pause", args = {}, def_keys = { "SPACE", "p" },
    },
    {
        id = "seek_back", cat = "playback", label = "快退 5 秒",
        desc = "向后跳 5 秒，长按可连续快退。",
        msg = "lg-seek", args = { "-5" }, def_keys = { "LEFT" },
    },
    {
        id = "seek_forward", cat = "playback", label = "快进 5 秒",
        desc = "向前跳 5 秒，长按可连续快进；直播流等不可跳转的媒体保持原位置。",
        msg = "lg-seek", args = { "5" }, def_keys = { "RIGHT" },
    },
    {
        id = "prev_item", cat = "playback", label = "上一项",
        desc = "按播放列表顺序切换到上一项；列表已到开头时按播放列表的循环规则处理。",
        msg = "lg-playlist-prev", args = {}, def_keys = { "PGUP", "<" },
    },
    {
        id = "next_item", cat = "playback", label = "下一项",
        desc = "按播放列表顺序切换到下一项；列表已到末尾时按播放列表的循环规则处理。",
        msg = "lg-playlist-next", args = {}, def_keys = { "PGDWN", ">" },
    },
    {
        id = "frame_back", cat = "playback", label = "上一帧",
        desc = "逐帧后退，适合精细定位画面。",
        msg = "lg-frame-back-step", args = {}, def_keys = { "," },
    },
    {
        id = "frame_forward", cat = "playback", label = "下一帧",
        desc = "逐帧前进，适合精细定位画面；不改变播放速度设置。",
        msg = "lg-frame-step", args = {}, def_keys = { "." },
    },

    -- 声音与速度
    {
        id = "volume_up", cat = "sound", label = "音量 +5%",
        desc = "提高播放音量，最高到音量上限（150%）。",
        msg = "lg-volume", args = { "5" }, def_keys = { "UP" },
    },
    {
        id = "volume_down", cat = "sound", label = "音量 -5%",
        desc = "降低播放音量 5%，最低到 0%；不改变静音状态。",
        msg = "lg-volume", args = { "-5" }, def_keys = { "DOWN" },
    },
    {
        id = "mute", cat = "sound", label = "静音切换",
        desc = "切换静音状态，不改变播放进度或当前音量数值。",
        msg = "lg-toggle-mute", args = {}, def_keys = { "m" },
    },
    {
        id = "speed_up", cat = "sound", label = "加速 0.1×",
        desc = "将播放速度提高 0.1 倍（最高 8×）。",
        msg = "lg-speed-step", args = { "0.1" }, def_keys = { "c" },
    },
    {
        id = "speed_down", cat = "sound", label = "减速 0.1×",
        desc = "将播放速度降低 0.1 倍（最低 0.125×）；只改变播放速度，不改变音高或音轨。",
        msg = "lg-speed-step", args = { "-0.1" }, def_keys = { "x" },
    },
    {
        id = "speed_reset", cat = "sound", label = "恢复 1.0×",
        desc = "将播放速度恢复为 1.0×，不改变播放进度或音量。",
        msg = "lg-speed-reset", args = {}, def_keys = { "z", "BS" },
    },

    -- 字幕与轨道
    {
        id = "toggle_sub", cat = "subtitles", label = "字幕开 / 关",
        desc = "显示或隐藏当前字幕；只改可见性，不改动特效字幕结构。",
        msg = "lg-toggle-sub", args = {}, def_keys = { "v" },
    },
    {
        id = "cycle_sub", cat = "subtitles", label = "切换下一条字幕",
        desc = "在可用字幕轨之间循环切换；没有字幕轨时不改变当前字幕状态。",
        msg = "lg-cycle-sub", args = {}, def_keys = { "j" },
    },
    {
        id = "sub_scale_up", cat = "subtitles", label = "放大字幕",
        desc = "将字幕显示比例放大 0.1 倍（最高 10×）；只调整大小，不切换字幕轨。",
        msg = "lg-sub-scale", args = { "0.1" }, def_keys = { "Shift+G" },
    },
    {
        id = "sub_scale_down", cat = "subtitles", label = "缩小字幕",
        desc = "将字幕显示比例缩小 0.1 倍（最低 0.2×）；只调整大小，不切换字幕轨。",
        msg = "lg-sub-scale", args = { "-0.1" }, def_keys = { "Shift+F" },
    },
    {
        id = "cycle_audio", cat = "subtitles", label = "切换音轨",
        desc = "在可用音轨之间循环切换；默认未绑定，可按需自定义按键。",
        msg = "lg-cycle-audio", args = {}, def_keys = {},
    },
    {
        id = "danmaku", cat = "subtitles", label = "弹幕开 / 关",
        desc = "在哔哩哔哩等站点开关原生弹幕。",
        msg = "lg-danmaku-toggle", args = {}, def_keys = { "d" },
    },

    -- 窗口控制
    {
        id = "fullscreen", cat = "window", label = "全屏切换",
        desc = "在窗口模式与全屏模式之间切换；不改变播放进度或窗口置顶状态。",
        msg = "lg-toggle-fullscreen", args = {}, def_keys = { "f", "ENTER" },
    },
    {
        id = "escape", cat = "window", label = "关闭弹层 / 退出全屏",
        desc = "先关闭快捷键设置、搜索、菜单或侧栏等弹层；没有弹层时才退出全屏。",
        msg = "lg-escape", args = {}, def_keys = { "ESC" },
    },
    {
        id = "ontop", cat = "window", label = "窗口置顶",
        desc = "切换窗口是否始终显示在其他窗口之上；不切换全屏模式。",
        msg = "lg-toggle-ontop", args = {}, def_keys = { "t" },
    },
    {
        id = "mini", cat = "window", label = "迷你悬浮窗",
        desc = "切换到 480×270 置顶小窗，再按一次恢复。",
        msg = "lg-toggle-mini", args = {}, def_keys = { "Alt+m" },
    },
    {
        id = "drawer_toggle", cat = "window", label = "打开 / 收起侧栏",
        desc = "无参切换侧栏，并记住上次打开的页签。",
        msg = "lg-toggle-drawer", args = {}, def_keys = { "TAB" },
    },

    -- 面板导航
    {
        id = "drawer_playlist", cat = "panels", label = "播放列表页",
        desc = "打开侧栏的播放列表页，用于查看和切换待播项目；不直接开始播放。",
        msg = "lg-toggle-drawer", args = { "playlist" }, def_keys = { "F6" },
    },
    {
        id = "drawer_tracks", cat = "panels", label = "轨道页（音轨 / 字幕）",
        desc = "打开侧栏的轨道页，集中选择音轨与字幕轨；不改变播放进度。",
        msg = "lg-toggle-drawer", args = { "tracks" }, def_keys = { "F7" },
    },
    {
        id = "drawer_video", cat = "panels", label = "画面页",
        desc = "打开侧栏的画面页，调整当前视频的画面相关选项；不修改视频文件。",
        msg = "lg-toggle-drawer", args = { "video" }, def_keys = { "F5" },
    },
    {
        id = "drawer_tools", cat = "panels", label = "工具页",
        desc = "打开侧栏的工具页，使用截图、循环等辅助工具；不改变当前播放项。",
        msg = "lg-toggle-drawer", args = { "tools" }, def_keys = { "F8", "i" },
    },
    {
        id = "drawer_audio", cat = "panels", label = "音频页",
        desc = "打开侧栏的音频页，调整音频输出或均衡器等选项；不切换当前音轨。",
        msg = "lg-toggle-drawer", args = { "audio" }, def_keys = { "F9" },
    },

    -- 截图与文件
    {
        id = "screenshot", cat = "capture", label = "截取视频画面",
        desc = "保存纯净视频画面，不含播放器界面；默认 S 与新增的 F12 都可触发。",
        msg = "lg-screenshot", args = {}, def_keys = { "s", "F12" },
    },
    {
        id = "screenshot_window", cat = "capture", label = "截取完整窗口（含界面）",
        desc = "保存包含液态玻璃界面、弹幕与菜单的整窗截图。",
        msg = "lg-screenshot-window", args = {}, def_keys = { "Shift+S" },
    },
    {
        id = "gif_record", cat = "capture", label = "录制 / 结束 GIF",
        desc = "开始录制短片 GIF，再按一次导出，最长 15 秒。",
        msg = "lg-toggle-gif-record", args = {}, def_keys = { "Ctrl+g" },
    },
    {
        id = "open_files", cat = "capture", label = "打开文件…",
        desc = "打开本地文件选择框，用选中的媒体替换当前播放；取消或未选择时不改变当前播放。",
        msg = "lg-open-files", args = {}, def_keys = { "Ctrl+o" },
    },
    {
        id = "open_folder", cat = "capture", label = "打开文件夹…",
        desc = "打开文件夹选择框，用所选目录中的媒体替换当前播放；取消或未选择时不改变当前播放。",
        msg = "lg-open-folder", args = {}, def_keys = { "Ctrl+Shift+O" },
    },
    {
        id = "open_url", cat = "capture", label = "打开网络流…",
        desc = "打开网络地址输入框，用输入的流地址开始播放；取消或地址为空时不改变当前播放。",
        msg = "lg-open-url", args = {}, def_keys = { "Ctrl+u" },
    },
    {
        id = "advanced", cat = "capture", label = "高级设置…",
        desc = "打开独立高级设置窗口（HDR、音频、字幕、界面与截图规则）。",
        msg = "lg-open-advanced", args = { "video" }, def_keys = { "Ctrl+," },
    },
    {
        id = "quit", cat = "capture", label = "退出播放器",
        desc = "关闭播放器主窗口及其高级设置窗口。",
        msg = "lg-quit", args = {}, def_keys = { "Ctrl+q" },
    },

    -- 工具与其他
    {
        id = "ab_loop", cat = "tools", label = "A-B 循环",
        desc = "第一次设 A 点，第二次设 B 点，第三次清除。",
        msg = "lg-ab-loop", args = {}, def_keys = { "l" },
    },
    {
        id = "audio_viz", cat = "tools", label = "音频频谱分析",
        desc = "显示或隐藏当前音频的实时频谱分析视图；不改变音频输出设备或播放进度。",
        msg = "lg-toggle-audio-viz", args = {}, def_keys = { "Ctrl+a" },
    },
    {
        id = "rotate", cat = "tools", label = "旋转画面 90°",
        desc = "将画面按 0°、90°、180°、270° 顺序循环旋转；只改变显示方向，不修改视频文件。",
        msg = "lg-cycle-rotate", args = {}, def_keys = { "Ctrl+r" },
    },
    {
        id = "aspect", cat = "tools", label = "切换画面比例",
        desc = "在可用显示比例预设之间循环切换；只改变画面显示方式，不修改视频文件。",
        msg = "lg-cycle-aspect", args = {}, def_keys = { "Alt+a" },
    },
    {
        id = "web_cc", cat = "tools", label = "网站字幕（CC）菜单",
        desc = "显示当前网页视频的可选字幕轨道。",
        msg = "lg-web-cc-menu", args = {}, def_keys = { "Shift+C" },
    },
}

local ACTIONS_BY_ID = {}
for i = 1, #ACTIONS do
    ACTIONS_BY_ID[ACTIONS[i].id] = ACTIONS[i]
end

local function copy_action(a)
    local args, def_keys = {}, {}
    for i = 1, #a.args do args[i] = a.args[i] end
    for i = 1, #a.def_keys do def_keys[i] = a.def_keys[i] end
    return {
        id = a.id,
        cat = a.cat,
        label = a.label,
        desc = a.desc,
        msg = a.msg,
        args = args,
        def_keys = def_keys,
    }
end

M.CATEGORIES = {}
for i = 1, #CATEGORIES do
    M.CATEGORIES[i] = copy_category(CATEGORIES[i])
end

-- ---------------------------------------------------------------- key utilities

local function trim(s)
    return (s:match("^%s*(.-)%s*$")) or ""
end

local function norm_key(s)
    if type(s) ~= "string" then
        return ""
    end
    return trim(s):lower()
end

local function norm_action_flag(s)
    if type(s) ~= "string" then
        return ""
    end
    return trim(s):lower()
end

-- 允许的命名键（大小写不敏感）。普通可打印单字符也可作为基础键。
local NAMED_KEYS = {}
local function add_named(...)
    local list = { ... }
    for i = 1, #list do
        NAMED_KEYS[list[i]:lower()] = list[i]:upper()
    end
end

add_named(
    "SPACE", "TAB", "ENTER", "KP_ENTER", "ESC", "BS", "DEL", "INS",
    "HOME", "END", "PGUP", "PGDWN", "UP", "DOWN", "LEFT", "RIGHT"
)
for i = 1, 24 do
    add_named("F" .. tostring(i))
end
add_named(
    "MBTN_LEFT", "MBTN_MID", "MBTN_RIGHT", "MBTN_BACK", "MBTN_FORWARD",
    "MBTN_LEFT_DBL", "WHEEL_UP", "WHEEL_DOWN", "WHEEL_LEFT", "WHEEL_RIGHT"
)

-- 返回清理掉首尾空白后的原始写法；非法格式返回 nil。
local function validate_key(raw)
    if type(raw) ~= "string" then
        return nil
    end
    if raw:find("[\r\n%z]") then
        return nil
    end
    local s = trim(raw)
    if s == "" or #s > 64 or s:find("%s") then
        return nil
    end

    local parts = {}
    local pos = 1
    while true do
        local plus = s:find("+", pos, true)
        if not plus then
            parts[#parts + 1] = s:sub(pos)
            break
        end
        parts[#parts + 1] = s:sub(pos, plus - 1)
        pos = plus + 1
    end

    if #parts < 1 or #parts > 4 then
        return nil
    end

    local mods = {}
    for i = 1, #parts - 1 do
        local m = parts[i]:lower()
        if m ~= "ctrl" and m ~= "alt" and m ~= "shift" then
            return nil
        end
        if mods[m] then
            return nil
        end
        mods[m] = true
    end

    local base = parts[#parts]
    if base == "" or base == "+" then
        return nil
    end
    if #base == 1 then
        local b = base:byte(1)
        if b < 33 or b > 126 then
            return nil
        end
    elseif not NAMED_KEYS[base:lower()] then
        return nil
    end
    return s
end

local function is_absolute_path(path)
    if type(path) ~= "string" or path == "" then
        return false
    end
    return path:match("^%a:[/\\]") ~= nil
        or path:match("^[/\\]") ~= nil
        or path:match("^%a[%w+.-]*://") ~= nil
end

local function join_path(a, b)
    if type(utils.join_path) == "function" then
        local ok, result = pcall(utils.join_path, a, b)
        if ok and type(result) == "string" then
            return result
        end
    end
    return (a:gsub("[/\\]+$", "")) .. "\\" .. b
end

-- ~~/ 在正常的 mpv 启动里直接展开成绝对路径；--no-config 时可能只返回相对名。
-- config-dir 属性在两种情况下都可靠，因此把相对结果再拼回配置目录。
local function source_config_dir()
    local info = debug.getinfo(1, "S") or {}
    local src = tostring(info.source or ""):gsub("^@", "")
    return src:match("^(.*)[/\\]scripts[/\\]liquid_glass_ui[/\\]services[/\\]keybindings%.lua$")
end

local function config_file_path(name)
    local ok, expanded = pcall(mp.command_native, { "expand-path", "~~/" .. name })
    if ok and type(expanded) == "string" and is_absolute_path(expanded) then
        return expanded
    end

    local cd = nil
    local ok_cd, prop = pcall(mp.get_property, "config-dir")
    if ok_cd and type(prop) == "string" and prop ~= "" then
        cd = prop
    end
    if type(cd) == "string" and is_absolute_path(cd) then
        return join_path(cd, name)
    end
    if type(cd) == "string" and cd ~= "" then
        local ok_wd, wd = pcall(mp.get_property, "working-directory")
        if ok_wd and type(wd) == "string" and is_absolute_path(wd) then
            return join_path(join_path(wd, cd), name)
        end
    end

    local src_dir = source_config_dir()
    if src_dir and is_absolute_path(src_dir) then
        return join_path(src_dir, name)
    end
    if ok and type(expanded) == "string" and expanded ~= "" then
        return expanded
    end
    return join_path(cd or ".", name)
end

local function json_quote(s)
    s = s:gsub("\\", "\\\\")
    s = s:gsub('"', '\\"')
    s = s:gsub("\n", "\\n")
    s = s:gsub("\r", "\\r")
    s = s:gsub("\t", "\\t")
    return '"' .. s .. '"'
end

local function parent_dir(path)
    return path:match("^(.*)[/\\][^/\\]+$")
end

local function is_default_key(action, key)
    local nk = norm_key(key)
    for i = 1, #action.def_keys do
        if norm_key(action.def_keys[i]) == nk then
            return true
        end
    end
    return false
end

-- ---------------------------------------------------------------- capture catalog

local CAPTURE_KEYS = {}
do
    local seen = {}
    local function add(key)
        local nk = norm_key(key)
        if nk ~= "" and not seen[nk] then
            seen[nk] = true
            CAPTURE_KEYS[#CAPTURE_KEYS + 1] = key
        end
    end

    local alphabet = "abcdefghijklmnopqrstuvwxyz"
    for i = 1, #alphabet do
        local l = alphabet:sub(i, i)
        local u = l:upper()
        add(l)
        add("Ctrl+" .. l)
        add("Alt+" .. l)
        add("Shift+" .. u)
        add("Ctrl+Shift+" .. u)
        add("Alt+Shift+" .. u)
        add("Ctrl+Alt+" .. l)
    end

    for d = 0, 9 do
        local ds = tostring(d)
        add(ds)
        add("Ctrl+" .. ds)
        add("Alt+" .. ds)
    end

    local punctuation = {
        ",", ".", "[", "]", "<", ">", "-", "=", "/", ";", "'", "`", "\\",
    }
    for i = 1, #punctuation do
        add(punctuation[i])
    end

    local named = {
        "SPACE", "TAB", "ENTER", "BS", "DEL", "INS", "HOME", "END",
        "PGUP", "PGDWN", "UP", "DOWN", "LEFT", "RIGHT",
    }
    for i = 1, #named do add(named[i]) end

    local nav = {
        "LEFT", "RIGHT", "UP", "DOWN", "HOME", "END", "PGUP", "PGDWN",
    }
    for i = 1, #nav do
        add("Ctrl+" .. nav[i])
        add("Alt+" .. nav[i])
    end
    for _, k in ipairs({ "LEFT", "RIGHT", "UP", "DOWN" }) do
        add("Shift+" .. k)
    end
    for _, k in ipairs({ "LEFT", "RIGHT" }) do
        add("Ctrl+Shift+" .. k)
    end

    for i = 1, 12 do
        local fk = "F" .. tostring(i)
        add(fk)
        add("Ctrl+" .. fk)
        add("Alt+" .. fk)
        add("Shift+" .. fk)
    end
end

-- ---------------------------------------------------------------- constructor

function M.new(state, opts)
    local self = setmetatable({}, KB)
    self.state = state
    self.opts = type(opts) == "table" and opts or {}
    self._notify_cb = type(self.opts.notify) == "function" and self.opts.notify or nil

    self.overrides = {}
    self.reserved = {}
    self._message = ""
    self._capture_id = nil
    self._binding_names = {}
    self._capture_names = {}
    self._alive = true
    self._path_cache = {}
    return self
end

-- ---------------------------------------------------------------- catalog API

function KB:categories()
    local out = {}
    for i = 1, #CATEGORIES do
        out[i] = copy_category(CATEGORIES[i])
    end
    return out
end

function KB:actions(cat_id)
    local out = {}
    for i = 1, #ACTIONS do
        local a = ACTIONS[i]
        if cat_id == nil or a.cat == cat_id then
            out[#out + 1] = copy_action(a)
        end
    end
    return out
end

function KB:effective_keys(id)
    local action = ACTIONS_BY_ID[id]
    if not action then
        return {}
    end
    if self.overrides[id] ~= nil then
        return { self.overrides[id] }
    end
    local out = {}
    for i = 1, #action.def_keys do
        out[i] = action.def_keys[i]
    end
    return out
end

function KB:is_overridden(id)
    return type(id) == "string" and self.overrides[id] ~= nil
end

function KB:capturing_id()
    return self._capture_id
end

function KB:message()
    return self._message or ""
end

function KB:_set_msg(s)
    self._message = tostring(s or "")
    if self._notify_cb then
        pcall(self._notify_cb, self._message)
    end
end

function KB:set_message(s)
    self:_set_msg(s)
end

function KB:shortcuts_path()
    if not self._path_cache.shortcuts then
        self._path_cache.shortcuts = config_file_path(STORE_FILE)
    end
    return self._path_cache.shortcuts
end

function KB:_input_conf_path()
    if not self._path_cache.input then
        self._path_cache.input = config_file_path("input.conf")
    end
    return self._path_cache.input
end

function KB:reason_label(key)
    local cleaned = validate_key(key)
    if not cleaned then
        return nil
    end
    local nk = norm_key(cleaned)
    for i = 1, #ACTIONS do
        local a = ACTIONS[i]
        if type(self.overrides[a.id]) ~= "string" and is_default_key(a, cleaned) then
            return a.label
        end
        if self.overrides[a.id] and norm_key(self.overrides[a.id]) == nk then
            return a.label
        end
    end
    if self.reserved[nk] then
        return "input.conf 静态绑定"
    end
    return nil
end

-- ---------------------------------------------------------------- conflict / files

function KB:_conflict_for(action, key, overrides, reserved)
    local nk = norm_key(key)
    if nk == "" then
        return nil
    end

    for i = 1, #ACTIONS do
        local other = ACTIONS[i]
        if other.id ~= action.id and type(overrides[other.id]) ~= "string"
            and is_default_key(other, key) then
            return other.label
        end
    end

    for i = 1, #ACTIONS do
        local other = ACTIONS[i]
        if other.id ~= action.id then
            local other_key = overrides[other.id]
            if type(other_key) == "string" and norm_key(other_key) == nk then
                return other.label
            end
        end
    end

    if reserved[nk] then
        return "input.conf 静态绑定"
    end
    return nil
end

function KB:_load_reserved()
    local reserved = {}
    local f = io.open(self:_input_conf_path(), "rb")
    if not f then
        return reserved
    end
    local ok_read, data = pcall(f.read, f, "*a")
    pcall(f.close, f)
    if not ok_read or type(data) ~= "string" then
        return reserved
    end
    if data:sub(1, 3) == "\239\187\191" then
        data = data:sub(4)
    end

    for line in (data .. "\n"):gmatch("(.-)\n") do
        line = line:gsub("\r$", "")
        local s = trim(line)
        if s ~= "" and s:sub(1, 1) ~= "#" then
            local token = s:match("^(%S+)")
            if token and token ~= "" then
                reserved[norm_key(token)] = true
            end
        end
    end
    return reserved
end

function KB:_load_overrides()
    local path = self:shortcuts_path()
    local info = {
        missing = false,
        read_failed = false,
        malformed = false,
        ignored = 0,
    }
    local f, open_err = io.open(path, "rb")
    if not f then
        local exists = false
        if type(utils.file_info) == "function" then
            local ok_info, fi = pcall(utils.file_info, path)
            exists = ok_info and type(fi) == "table"
        end
        if exists then
            info.read_failed = true
            info.open_error = open_err
        else
            info.missing = true
        end
        return {}, info
    end

    local ok_read, data = pcall(f.read, f, "*a")
    pcall(f.close, f)
    if not ok_read or type(data) ~= "string" then
        info.read_failed = true
        return {}, info
    end
    if data:sub(1, 3) == "\239\187\191" then
        data = data:sub(4)
    end
    if trim(data) == "" then
        info.malformed = true
        return {}, info
    end

    local ok_parse, decoded, parse_err = pcall(utils.parse_json, data)
    if not ok_parse or type(decoded) ~= "table" then
        info.malformed = true
        info.parse_error = parse_err
        return {}, info
    end
    if tonumber(decoded.version) ~= STORE_VERSION or type(decoded.bindings) ~= "table" then
        info.malformed = true
        return {}, info
    end

    local accepted = {}
    for raw_id in pairs(decoded.bindings) do
        if type(raw_id) ~= "string" or not ACTIONS_BY_ID[raw_id] then
            info.ignored = info.ignored + 1
        end
    end

    for i = 1, #ACTIONS do
        local action = ACTIONS[i]
        local raw_key = decoded.bindings[action.id]
        if raw_key ~= nil then
            local key = validate_key(raw_key)
            if not key then
                info.ignored = info.ignored + 1
            elseif not is_default_key(action, key) then
                local occupant = self:_conflict_for(action, key, accepted, self.reserved)
                if occupant then
                    info.ignored = info.ignored + 1
                else
                    accepted[action.id] = key
                end
            end
        end
    end
    return accepted, info
end

function KB:_serialize(overrides)
    local entries = {}
    for i = 1, #ACTIONS do
        local id = ACTIONS[i].id
        local key = overrides[id]
        if type(key) == "string" then
            entries[#entries + 1] = json_quote(id) .. ":" .. json_quote(key)
        end
    end
    return '{"version":' .. tostring(STORE_VERSION)
        .. ',"bindings":{' .. table.concat(entries, ",") .. '}}\n'
end

function KB:_save(overrides)
    local path = self:shortcuts_path()
    local dir = parent_dir(path)
    if dir and type(utils.mkdirp) == "function" then
        pcall(utils.mkdirp, dir)
    end

    local content = self:_serialize(overrides)
    local tmp = path .. ".tmp"
    local f, open_err = io.open(tmp, "wb")
    if not f then
        return false, open_err or "open failed"
    end
    local ok_write, write_err = f:write(content)
    f:close()
    if not ok_write then
        os.remove(tmp)
        return false, write_err or "write failed"
    end

    local renamed, rename_err = os.rename(tmp, path)
    if renamed then
        return true
    end

    -- Windows 的 CRT rename 通常不覆盖已存在文件：先原样挪开旧文件，
    -- 再换上临时文件；替换失败就把旧文件挪回去。
    local backup = path .. ".tmp.bak"
    os.remove(backup)
    local moved_old = os.rename(path, backup)
    if moved_old then
        local renamed2, rename_err2 = os.rename(tmp, path)
        if renamed2 then
            os.remove(backup)
            return true
        end
        os.rename(backup, path)
        os.remove(tmp)
        return false, rename_err2 or rename_err or "rename failed"
    end

    local f2, direct_err = io.open(path, "wb")
    if not f2 then
        os.remove(tmp)
        return false, direct_err or rename_err or "open failed"
    end
    local ok2, write_err2 = f2:write(content)
    f2:close()
    os.remove(tmp)
    if not ok2 then
        return false, write_err2 or "write failed"
    end
    return true
end

-- ---------------------------------------------------------------- forced bindings

function KB:_unbind_applied()
    local names = self._binding_names
    self._binding_names = {}
    for i = 1, #names do
        pcall(mp.remove_key_binding, names[i])
    end
end

function KB:_unbind_capture()
    local names = self._capture_names
    self._capture_names = {}
    for i = 1, #names do
        pcall(mp.remove_key_binding, names[i])
    end
end

function KB:_add_applied(key, name, cb)
    local ok = pcall(mp.add_forced_key_binding, key, name, cb)
    if ok then
        self._binding_names[#self._binding_names + 1] = name
    end
end

function KB:_add_capture(key, name, cb)
    local ok = pcall(mp.add_forced_key_binding, key, name, cb)
    if ok then
        self._capture_names[#self._capture_names + 1] = name
    end
end

function KB:_dispatch(action_id)
    if not self._alive then
        return
    end
    local action = ACTIONS_BY_ID[action_id]
    if not action then
        return
    end
    pcall(mp.commandv, "script-message", action.msg, unpack_fn(action.args))
end

-- 捕获期间只保留捕获绑定；已应用的 override 暂时卸下，end_capture 时再恢复。
function KB:apply()
    self:_unbind_applied()
    if not self._alive or self._capture_id ~= nil then
        return
    end
    local noop = function() end
    for i = 1, #ACTIONS do
        local action = ACTIONS[i]
        local aid = action.id
        local key = self.overrides[aid]
        if type(key) == "string" then
            for j = 1, #action.def_keys do
                self:_add_applied(
                    action.def_keys[j],
                    OFF_PREFIX .. aid .. "_" .. tostring(j),
                    noop
                )
            end
            self:_add_applied(
                key,
                BIND_PREFIX .. aid,
                function() self:_dispatch(aid) end
            )
        end
    end
end

-- ---------------------------------------------------------------- persistence API

function KB:set_override(id, key)
    local action = ACTIONS_BY_ID[id]
    if not action then
        self:_set_msg("未找到对应的快捷键动作")
        return false, "unknown_action", nil
    end

    local cleaned = validate_key(key)
    if not cleaned then
        self:_set_msg("按键格式无效，请换一个按键")
        return false, "invalid_key", nil
    end

    -- 输入本动作的任一默认键等价于恢复默认（移除 override）。
    if is_default_key(action, cleaned) then
        local ok, err, detail = self:reset_action(id)
        if not ok then
            return false, err or "save_failed", detail
        end
        self:_set_msg("已恢复「" .. action.label .. "」的默认快捷键")
        return true, nil, nil
    end

    local occupant = self:_conflict_for(action, cleaned, self.overrides, self.reserved)
    if occupant then
        self:_set_msg("该按键已被「" .. occupant .. "」占用，请换一个按键")
        return false, "conflict", occupant
    end

    local next_overrides = {}
    for oid, okey in pairs(self.overrides) do
        next_overrides[oid] = okey
    end
    next_overrides[id] = cleaned

    local saved, save_err = self:_save(next_overrides)
    if not saved then
        self:_set_msg("快捷键保存失败：" .. tostring(save_err or "未知错误"))
        return false, "save_failed", save_err
    end

    self.overrides = next_overrides
    self:apply()
    self:_set_msg("已为「" .. action.label .. "」设置快捷键：" .. cleaned)
    return true, nil, nil
end

function KB:reset_action(id)
    local action = ACTIONS_BY_ID[id]
    if not action then
        self:_set_msg("未找到对应的快捷键动作")
        return false, "unknown_action"
    end

    if self.overrides[id] == nil then
        self:apply()
        self:_set_msg("「" .. action.label .. "」已使用默认快捷键")
        return true
    end

    local next_overrides = {}
    for oid, okey in pairs(self.overrides) do
        if oid ~= id then
            next_overrides[oid] = okey
        end
    end

    local saved, save_err = self:_save(next_overrides)
    if not saved then
        self:_set_msg("快捷键保存失败：" .. tostring(save_err or "未知错误"))
        return false, "save_failed"
    end

    self.overrides = next_overrides
    self:apply()
    self:_set_msg("已恢复「" .. action.label .. "」的默认快捷键")
    return true
end

function KB:reset_all()
    local saved, save_err = self:_save({})
    if not saved then
        self:_set_msg("快捷键保存失败：" .. tostring(save_err or "未知错误"))
        return false, "save_failed"
    end
    self.overrides = {}
    self:apply()
    self:_set_msg("已恢复全部默认快捷键")
    return true
end

function KB:start()
    self._alive = true
    self._capture_id = nil
    self:_unbind_capture()
    self:_unbind_applied()

    self.reserved = self:_load_reserved()
    local loaded, info = self:_load_overrides()
    self.overrides = loaded
    self:apply()

    if info.malformed or info.read_failed then
        self:_set_msg("读取自定义快捷键失败，已使用默认快捷键")
    elseif info.ignored > 0 then
        self:_set_msg("快捷键配置已加载，已忽略部分无效或冲突项")
    elseif info.missing then
        self:_set_msg("已使用默认快捷键")
    else
        self:_set_msg("快捷键配置已加载")
    end
    return true
end

function KB:shutdown()
    self._capture_id = nil
    self:_unbind_capture()
    self._alive = false
    self:_unbind_applied()
end

-- ---------------------------------------------------------------- capture

function KB:_cancel_capture()
    if self._capture_id == nil then
        return
    end
    self:end_capture()
    self:_set_msg("已取消快捷键设置")
end

function KB:_capture_key(key)
    local id = self._capture_id
    if id == nil then
        return
    end
    local action = ACTIONS_BY_ID[id]
    if not action then
        self:end_capture()
        return
    end

    local ok, err, detail = self:set_override(id, key)
    if ok then
        if self.overrides[id] ~= nil then
            self:_set_msg("已为「" .. action.label .. "」设置快捷键：" .. tostring(self.overrides[id]))
        else
            self:_set_msg("已恢复「" .. action.label .. "」的默认快捷键")
        end
        self:end_capture()
    elseif err == "conflict" then
        self:_set_msg("该按键已被「" .. tostring(detail or "其他功能") .. "」占用，请换一个按键")
    elseif err == "save_failed" then
        self:_set_msg("快捷键保存失败：" .. tostring(detail or "未知错误"))
    else
        self:_set_msg("该按键不可用，请换一个按键")
    end
end

function KB:_register_capture_bindings()
    self:_add_capture("ESC", CAP_PREFIX .. "esc", function() self:_cancel_capture() end)

    local seen = { esc = true }
    local n = 0
    for i = 1, #CAPTURE_KEYS do
        local key = CAPTURE_KEYS[i]
        local nk = norm_key(key)
        if nk ~= "" and not seen[nk] then
            seen[nk] = true
            n = n + 1
            local captured_key = key
            self:_add_capture(
                key,
                CAP_PREFIX .. tostring(n),
                function() self:_capture_key(captured_key) end
            )
        end
    end
end

function KB:begin_capture(id)
    local action = ACTIONS_BY_ID[id]
    if not action then
        self:_set_msg("未找到对应的快捷键动作")
        return false, "unknown_action"
    end

    if self._capture_id ~= nil then
        self:end_capture()
    end
    self._capture_id = id
    self:_unbind_applied()
    self:_unbind_capture()
    self:_register_capture_bindings()
    self:_set_msg("请为「" .. action.label .. "」按下新的快捷键，按 ESC 取消")
    return true, nil
end

function KB:end_capture()
    local had_capture = self._capture_id ~= nil or #self._capture_names > 0
    self._capture_id = nil
    self:_unbind_capture()
    self:apply()
    return had_capture
end

return M
