-- ==============================================================================
-- LiquidGlass-MPV Main Orchestrator (main.lua)
-- Native mpv Lua UI Engine + libplacebo GPU Liquid Glass Shader Pipeline
-- Lua 5.1 / LuaJIT compatible
-- ==============================================================================

local mp = require("mp")
local utils = require("mp.utils")
local msg = require("mp.msg")

local script_dir = mp.get_script_directory()
if script_dir then
    package.path = script_dir .. "/?.lua;" .. script_dir .. "/?/init.lua;" .. package.path
end

-- Extra drop-in module root: portable_config/assets (standalone art modules such
-- as `nwn_eye_ass`). `~~` is an mpv alias that Lua's loader cannot resolve, so
-- it has to be expanded into a real filesystem path first.
do
    local ok, dir = pcall(mp.command_native, { "expand-path", "~~/assets/" })
    if ok and type(dir) == "string" and dir ~= "" then
        if dir:sub(-1) ~= "/" and dir:sub(-1) ~= "\\" then dir = dir .. "/" end
        package.path = dir .. "?.lua;" .. package.path
    end
end

local theme        = require("core.theme")
local spring       = require("core.spring")
local ass_draw     = require("core.ass_draw")
local icons        = require("core.icons")
local hit_test     = require("core.hit_test")

local shader_bridge    = require("services.shader_bridge")
local thumbnails       = require("services.thumbnails")
local dialogs          = require("services.dialogs")
local media_actions    = require("services.media_actions")
local mpv_menu         = require("services.mpv_menu")
local playlist_manager = require("services.playlist_manager")
local ui_sfx           = require("services.ui_sfx")
local audio_engine     = require("services.audio_engine")

-- 自定义快捷键（可选模块；缺失时不注册自定义绑定，但预设键位照常工作）
local keybindings_mod = nil
do
    local ok_kb, mod = pcall(require, "services.keybindings")
    if ok_kb and type(mod) == "table" then
        keybindings_mod = mod
    end
end
local keybind = nil

-- 网页直连适配（bilibili / YouTube）：纯逻辑模块，缺了也不影响本地播放
local ok_wa, web_adapters = pcall(require, "services.web_adapters")
if not ok_wa then web_adapters = nil end
local ok_yd, ytdlp = pcall(require, "services.ytdlp")
if not ok_yd then ytdlp = nil end
local ok_dm, danmaku = pcall(require, "services.danmaku")
if not ok_dm then danmaku = nil end
local ok_ba, bili_auth = pcall(require, "services.bili_auth")
if not ok_ba then bili_auth = nil end
local ok_bl, bili_live = pcall(require, "services.bili_live")
if not ok_bl then bili_live = nil end
local ok_pgc, bili_pgc = pcall(require, "services.bili_pgc")
if not ok_pgc then bili_pgc = nil end
local ok_vod, bili_vod = pcall(require, "services.bili_vod")
if not ok_vod then bili_vod = nil end
local ok_ws, web_subtitles = pcall(require, "services.web_subtitles")
if not ok_ws then web_subtitles = nil end
local ok_wb, web_buffer = pcall(require, "services.web_buffer")
if not ok_wb then web_buffer = nil end
if bili_auth and ytdlp and type(ytdlp.set_cookie_provider) == "function" then
    -- yt-dlp 需要 Netscape cookie 文件；由登录态模块按需生成（明文只在 %TEMP%）
    pcall(ytdlp.set_cookie_provider, function() return bili_auth.cookie_file() end)
end
if bili_live and type(bili_live.set_cookie_header_provider) == "function" then
    -- 直播 API 需要的 Cookie 头统一由登录态模块提供（未登录返回 nil）
    pcall(bili_live.set_cookie_header_provider, function()
        return bili_auth and bili_auth.cookie_header and bili_auth.cookie_header() or nil
    end)
end
if bili_pgc and type(bili_pgc.set_cookie_provider) == "function" then
    -- 番剧 / 影视 PGC API 的 Cookie 头统一由登录态模块提供（解锁大会员与杜比视界/4K）
    pcall(bili_pgc.set_cookie_provider, function()
        return bili_auth and bili_auth.cookie_header and bili_auth.cookie_header() or nil
    end)
end
if bili_vod and type(bili_vod.set_cookie_provider) == "function" then
    -- 普通点播 API 的 Cookie 头统一由登录态模块提供（解锁 1080P60/4K 等）
    pcall(bili_vod.set_cookie_provider, function()
        return bili_auth and bili_auth.cookie_header and bili_auth.cookie_header() or nil
    end)
end

-- Views are loaded lazily on first frame / startup so all modules stay modular
local views = {}
-- 启动加载 / 分帧初始化统一挂载表（避免 Lua 5.1 主 chunk 顶层 local 超过 200 上限）
local boot = {}
-- 启动加载层必须尽早可用（首个有效帧就立绘），因此顶层轻量加载；
-- on_load hook 仍在本文件顶层同步注册，绝不漏拦截命令行传入的本地文件或 URL。
views.loading = (function()
    local ok_loading, mod = pcall(require, "views.loading")
    if ok_loading and type(mod) == "table" then
        return mod
    end
    return nil
end)()
local function load_views()
    views.welcome      = require("views.welcome")
    views.topbar       = require("views.topbar")
    views.dock         = require("views.dock")
    views.drawer       = require("views.drawer")
    views.toast        = require("views.toast")
    views.context_menu = require("views.context_menu")
    views.tooltip      = require("views.tooltip")
    local ok_fp, floating_panels = pcall(require, "views.floating_panels")
    if ok_fp and type(floating_panels) == "table" then
        views.floating_panels = floating_panels
    end
    local ok_sc, shortcut_manager = pcall(require, "views.shortcut_manager")
    if ok_sc and type(shortcut_manager) == "table" then
        views.shortcut_manager = shortcut_manager
    end
    -- 在线播放专属模态面板（弹幕设置滑块 / 清晰度、章节、CC、账号列表）
    local ok_wp, web_panel = pcall(require, "views.web_panel")
    if ok_wp and type(web_panel) == "table" then
        views.web_panel = web_panel
    end
    if not views.loading then
        local ok_l, mod = pcall(require, "views.loading")
        if ok_l and type(mod) == "table" then
            views.loading = mod
        end
    end
end

boot.drawer_modules_cache = nil
local function get_drawer_modules()
    if boot.drawer_modules_cache then
        return boot.drawer_modules_cache
    end
    local ok, mod = pcall(require, "views.drawer_modules")
    if ok and type(mod) == "table" then
        boot.drawer_modules_cache = mod
        return mod
    end
    return nil
end

-- Tiny 64x36 black virtual source so GPU OUTPUT shader renders full-window
-- native-resolution fluid aurora with ~0% CPU cost when idle.
boot.IDLE_AURORA_URI = "av://lavfi:color=c=black:s=64x36:r=60"

boot.TAB_INDEX = {
    playlist = 0,
    tracks   = 1,
    video    = 2,
    audio    = 3,
    tools    = 4,
    custom   = 5,
}

-- ------------------------------------------------------------------------------
-- Global Shared State
-- ------------------------------------------------------------------------------

local anim = spring.bank()
anim:add("ui_alpha",      1.0, 260, 28)
anim:add("dock_y",        1.0, 300, 27)
anim:add("top_y",         1.0, 300, 27)
anim:add("drawer_slide",  0.0, 290, 29)
anim:add("drawer_tab_x",  0.0, 380, 30)
anim:add("vol_expand",    0.0, 320, 28)
anim:add("seek_expand",   0.0, 360, 28)
anim:add("thumb_alpha",   0.0, 340, 30)
anim:add("toast_alpha",   0.0, 340, 28)
anim:add("menu_alpha",    0.0, 420, 32)
anim:add("welcome_alpha", 1.0, 220, 25)
-- Hidden "Eye" emblem easter egg on the idle hero (bottom-left corner)
anim:add("eye_a",        0.0, 320, 30)
-- Same emblem, second access point parked in the drawer's bottom-right corner
anim:add("eye_d_a",      0.0, 320, 30)
-- 6-axis liquid hover pill
anim:add("hv_x", 0, 460, 34)
anim:add("hv_y", 0, 460, 34)
anim:add("hv_w", 0, 460, 34)
anim:add("hv_h", 0, 460, 34)
anim:add("hv_r", 0, 460, 34)
anim:add("hv_a", 0, 420, 32)
-- Convex glass hero play/pause lens springs
anim:add("pb_hov",   0.0, 460, 32)
anim:add("pb_press", 0.0, 560, 34)
-- Liquid Glass floating tooltip springs
anim:add("tt_x", 0, 420, 32)
anim:add("tt_y", 0, 420, 32)
anim:add("tt_w", 120, 420, 32)
anim:add("tt_a", 0, 360, 30)
-- Apple Liquid Glass startup loading layer springs
anim:add("loading_alpha", 1.0, 220, 28)
anim:add("loading_progress", 0.14, 110, 22)

local state = {
    -- Window & layout
    w = 1280, h = 720,
    ml = 0, mr = 0, mt = 0, mb = 0,
    vid_x = 0.0, vid_y = 0.0, vid_w = 1.0, vid_h = 1.0,
    dpi = 1.0,
    scale = 1.0,
    gpu_glass_active = true,
    -- 网页直连适配状态
    web_ended = false,
    web_pending = false,     -- 网页链接解析中（yt-dlp 期间 mpv 是 idle，禁止载入待机极光）
    web_site = nil,          -- "bilibili" | "youtube" | nil
    web_url = nil,           -- 规范化后的干净链接
    web_meta = nil,          -- yt-dlp -J 结果
    web_qualities = nil,     -- { {height,label,needs_login}, ... }
    web_chapters = nil,      -- { {time,title}, ... }
    web_quality = nil,       -- 当前选中的清晰度（nil = 最佳）
    is_live = false,         -- 当前网页媒体是否为直播（bilibili live / YouTube live）
    seekable = true,         -- mpv seekable 属性镜像（直播 HLS 通常不可跳转）
    web_cc_tracks = nil,     -- 网站 CC 字幕轨列表（bilibili / YouTube）
    web_cc_active = false,
    web_cc_label = nil,
    web_cc_cues = nil,
    web_cc_srt = nil,
    web_cc_need_login = false,
    web_buffering = false,   -- web_buffer 状态快照（供 dock 的 slots[5] 缓冲胶囊使用）
    web_buffer_cur = 0,
    web_buffer_target = 0,
    web_buffer_pct = 0,
    web_buffer_speed = 0,
    web_buffering_speed_bps = 0,   -- dock.lua read_buffer_snap 优先读取的名字
    cache_ranges = nil,
    bili_pages = nil,        -- B 站分 P 列表 { {page, cid, part, duration}, ... }
    bili_page = 1,           -- 当前正在播放的分 P 序号（1-based）
    bili_pages_vid = nil,    -- 当前缓存分 P 所属 BV/av ID
    bili_pages_loading = false,
    bili_is_bangumi = false, -- 当前是否为 B 站番剧 / 影视（ss/ep/md）
    danmaku_on = false,
    danmaku_opts = nil,
    danmaku_loading = false,
    bili_logged_in = false,  -- 启动时与登录成功后由 refresh_bili_login() 刷新
    bili_vip = false,        -- 当前账号是否为已校验的大会员
    bili_auth_state = "none", -- "none"|"pending"|"ok"|"invalid"|"net_error"
    bili_has_cookie = false, -- 磁盘是否存在已保存 Cookie
    pending_web_quality = nil, -- 登录前点击的大会员清晰度，登录校验成功后自动兑现
    bili_uname = nil,        -- 已登录 B 站用户名
    bili_vip_label = nil,    -- 大会员标识（若有）
    fullscreen = false,
    maximized = false,
    ontop = false,
    mini_mode = false,
    idle = true,
    has_media = false,
    eof_reached = false,
    is_audio_only = false,
    audio_viz = false,

    -- Pointer
    mx = -1000, my = -1000,
    mouse_in_window = false,
    mouse_down = false,
    drag_target = nil,
    active_drag_region = nil,
    active_drag_moved = false,
    last_activity = mp.get_time(),
    ui_visible = true,

    -- Media playback
    pause = true,
    time_pos = 0,
    duration = 0,
    cache_end = 0,
    volume = 85,
    mute = false,
    speed = 1.0,
    filename = "",
    media_title = "",
    path = "",
    chapters = {},
    playlist = {},
    playlist_pos = -1,
    playlist_count = 0,
    loop_mode = "off",
    ab_a = nil,
    ab_b = nil,
    gif_recording = false,
    gif_start = nil,

    -- Tracks & specs
    video_codec = "",
    video_w = 0, video_h = 0,
    fps = 0,
    estimated_fps = 0,
    hwdec_current = "",
    hdr_label = "",
    audio_codec = "",
    audio_tracks = {},
    sub_tracks = {},
    sid = nil,
    sub_active = false,
    sub_visible = true,
    sub_scale = 1.0,
    sub_delay = 0.0,
    sub_pos = 100,
    audio_delay = 0.0,

    -- 音频引擎遥测/状态快照（engine 原地更新；UI 只读这里与 state.audio）
    audio_status = {
        source = {
            codec = "", codec_name = "", samplerate = 0, bitdepth = 0,
            bits_known = false, channels = 0, layout = "", format = "",
            bitrate = 0, is_dsd = false, spec_text = "", badge_spec = "AUDIO",
        },
        output = {
            ao = "", device = "", device_desc = "", samplerate = 0,
            format = "", bits = 0, channel_count = 0, layout = "",
            exclusive = false, exclusive_known = false, desc = "",
        },
        devices = {},
        presets = {},
        preset = "Flat", preset_index = 1, preset_dirty = false,
        quick_presets = { "Flat", "Classic V", "Clear", "Soft Bass", "Air" },
        imported_count = 0,
        eq_enabled = false, eq_band = 1, eq_freq_hz = 55,
        resample_label = "自动（默认）", rate_label = "不指定", format_label = "跟随源格式",
        rg_label = "关闭", channel_label = "自动（安全）",
        crossfeed_label = "关", limiter_label = "关",
        dsp_text = "无 DSP 处理",
        path = { source_text = "", dsp_text = "无 DSP 处理", output_text = "" },
        bitperfect_requested = false, bitperfect_active = false,
        bitperfect_verified = false, bitperfect_degraded = false,
        exclusive_requested = false, exclusive_active = false,
        pending = false, trial_reason = "", downgrade_reason = "",
        updated_at = 0,
    },

    -- Video equalizer & geometry
    brightness = 0, contrast = 0, saturation = 0, gamma = 0,
    aspect = "auto",
    preserve_aspect = true,
    stretch_mode = false,
    rotate = 0,
    hflip = false, vflip = false,
    blur_str = 1.0,
    refract_str = 1.0,
    glass_opacity = 0.85,
    ui_autohide_sec = 1.8,
    ipc_pipe = "",
    audio_level = 0.0,

    -- Easter-egg UI sound theme (armed by the hidden emblem buttons only)
    sfx_enabled = false,
    sfx_ever = false,      -- latch: the drawer corner emblem stays once unlocked
    sfx_quitting = false,
    sfx_volume = 0.80,

    -- Right drawer ▸ 工具 ▸ 实时渲染与媒体信息 (sampled list + its own scroll)
    info_rows = {},
    info_scroll = 0,

    -- UI preferences & performance tier state
    perf_mode = "auto",
    perf_tier = "high",
    perf_lite = false,
    ui_font = "",
    ui_font_size = 14,
    ui_charset = 1,
    custom_modules = {},
    floating_panels = {},
    mod_drag = nil,
    float_win_drag = nil,
    pl_expanded = {},
    shortcut_manager_open = false,
    web_panel = nil,          -- 在线播放模态面板（弹幕设置 / 清晰度 / 章节 / CC / 账号）
    web_panel_ui = nil,       -- web_panel 视图自己的滚动等瞬态 UI 状态（不持久化）

    -- UI substates & PotPlayer playlist state
    drawer_open = false,
    drawer_tab = "playlist",
    last_drawer_tab = "playlist",
    drawer_scroll = 0,
    drawer_max_scroll = 0,
    volume_expanded = false,
    menu_open = false,
    menu_x = 0, menu_y = 0,
    menu_mode = "mpv",
    menu_tree = nil,
    menu_path = {},
    menu_scroll = {},
    menu_items = {},
    playlist_auto_load = "similar",
    pl_albums = {},
    pl_active_album = "default",
    pl_selected = {},
    pl_primary_sel = nil,
    pl_search_query = "",
    pl_search_active = false,
    pl_drag = nil,
    pl_autoload_busy = false,
    toast = { active = false, icon = "", title = "", subtitle = "", progress = nil, expire_at = 0 },
    tooltip = { id = nil, text = "", ax = 0, ay = 0, aw = 0, ah = 0, hover_since = 0, positioned = false },
    hover_seek = { active = false, x = 0, time = 0, chapter = "" },
    recent_history = true,
    recent = {},
    screenshot_conflict = "rename",

    -- Shader outputs
    slots = {},
    hover_pill = { x = 0, y = 0, w = 0, h = 0, r = 0, a = 0 },
    play_btn = nil,

    -- Startup loading overlay / staged boot
    startup_loading = true,
    startup_loading_fading = false,
    startup_loading_alpha = 1.0,
    startup_progress = 0.14,
    startup_label = "正在初始化图形与界面…",
    startup_started = mp.get_time(),
    startup_boot_stage = 0,
    startup_media_ready = false,

    anim = anim,
}

local hit = hit_test.new()
-- 3-tier independent ASS overlays strictly above mpv's builtin subtitle layer:
--   ov_base (z=1): welcome / topbar / dock
--   ov_pop  (z=2): drawer / toast
--   ov_menu (z=3): cascading context menu / tooltip
local ov_base = mp.create_osd_overlay("ass-events")
ov_base.z = 1
local ov_pop = mp.create_osd_overlay("ass-events")
ov_pop.z = 2
local ov_menu = mp.create_osd_overlay("ass-events")
ov_menu.z = 3
local dirty = true
local last_tick = mp.get_time()
local start_time = last_tick
local idle_loading = false
local blank_down = nil -- tracks press on empty canvas for click-pause vs drag-window
boot.last_click_pause_time = 0
boot.last_hovered_id = nil
local last_hover_sfx_id = nil -- last clickable region the pointer entered (hover chirp)
local last_drawer_open = false -- drawer open/close sound edge detector
local last_base_data = nil
local last_pop_data = nil
local last_menu_data = nil
boot.last_time_draw_sec = -1
boot.last_time_draw_at = 0
boot.last_cache_drawn = -1
boot.last_fps_drawn = -1
boot.last_aurora_at = 0
boot.last_web_pulse_at = 0
boot.was_sleeping = false
boot.last_info_sample = 0
local anim_timer = nil
local high_rate_active = false
boot.startup_media_seen = false    -- on_load 已识别到非极光媒体（本地/网页）
boot.loading_shader_cleared = false -- 独占加载期只推一次空槽，之后 0 次 glsl-shader-opts 写入
boot.last_startup_render_at = -1.0

-- ------------------------------------------------------------------------------
-- UI Performance Tier Engine
--
-- CRITICAL: performance tiers only adjust UI animation cadence, glass shader
-- parameter push cadence and danmaku lite mode. They NEVER modify mpv's
-- playback pipeline or demuxer cache properties, so switching tiers can never
-- stall or rebuffer video playback.
-- ------------------------------------------------------------------------------
local PERF_TIERS = {
    high     = { hz = 120, shader_dt = 0.0,    aurora_dt = 0.032, danmaku_lite = false },
    balanced = { hz = 60,  shader_dt = 1 / 60, aurora_dt = 0.042, danmaku_lite = false },
    lite     = { hz = 30,  shader_dt = 1 / 30, aurora_dt = 0.066, danmaku_lite = true  },
}
boot.ENV_PERF = ((mp.get_opt("perf") or os.getenv("LG_PERF") or "")):lower()
local perf_tier = "high"
local perf_cooldown_until = mp.get_time() + 8.0
local perf_last_drops = nil
local perf_last_dec_drops = nil
local perf_bad_rounds = 0
local perf_good_rounds = 0
local render_ms_ewma = 0.0

local function apply_perf_tier(tier, reason)
    tier = tostring(tier or ""):lower()
    if tier == "quality" then tier = "high" end
    if not PERF_TIERS[tier] then tier = "high" end
    local prev = perf_tier
    local changed = (prev ~= tier)
    perf_tier = tier
    state.perf_tier = tier
    state.perf_lite = (tier == "lite")
    local cfg = PERF_TIERS[tier]
    if shader_bridge and type(shader_bridge.set_min_interval) == "function" then
        pcall(shader_bridge.set_min_interval, cfg.shader_dt)
    end
    if danmaku and type(danmaku.set_perf_lite) == "function" then
        pcall(danmaku.set_perf_lite, cfg.danmaku_lite)
    end
    if anim_timer and high_rate_active then
        anim_timer.timeout = 1 / cfg.hz
        anim_timer:kill()
        anim_timer:resume()
    end
    if changed then
        msg.info(string.format("[perf] UI tier %s -> %s (%s)",
            tostring(prev), tostring(tier), tostring(reason or "")))
    end
end

local function sync_perf_mode(mode, reason)
    local m = tostring(mode or "auto"):lower()
    if m == "quality" then m = "high" end
    perf_bad_rounds = 0
    perf_good_rounds = 0
    perf_last_drops = nil
    perf_last_dec_drops = nil
    render_ms_ewma = 0.0
    if m == "high" or m == "balanced" or m == "lite" then
        apply_perf_tier(m, reason or ("manual " .. m))
    else
        perf_cooldown_until = mp.get_time() + 8.0
        apply_perf_tier("high", reason or "auto default high")
    end
end

local function bump_perf_cooldown(reason)
    perf_cooldown_until = math.max(perf_cooldown_until, mp.get_time() + 8.0)
    perf_last_drops = nil
    perf_last_dec_drops = nil
    perf_bad_rounds = 0
end

local function wake_anim_loop()
    if anim_timer and not high_rate_active then
        high_rate_active = true
        anim_timer.timeout = 1 / (PERF_TIERS[perf_tier] and PERF_TIERS[perf_tier].hz or 120)
        anim_timer:kill()
        anim_timer:resume()
    end
end

local function sleep_anim_loop()
    if anim_timer and high_rate_active then
        high_rate_active = false
        anim_timer.timeout = 0.05
        anim_timer:kill()
        anim_timer:resume()
    end
end

local function request_redraw()
    dirty = true
    wake_anim_loop()
end

local function touch_activity()
    if boot.ensure_boot_ready_sync then
        pcall(boot.ensure_boot_ready_sync)
    end
    state.last_activity = mp.get_time()
    state.ui_visible = true
    dirty = true
    wake_anim_loop()
end

-- ------------------------------------------------------------------------------
-- Window title: the idle aurora has no meaningful filename ("lavfi:color=c=..."),
-- so the title is pinned to a clean "MPV" while the hero page is up and restored
-- to mpv's normal media-title template as soon as real media loads.
-- ------------------------------------------------------------------------------

boot.TITLE_DEFAULT = mp.get_property("options/title") or "${?media-title:${media-title}}"
boot.title_applied = nil

local function apply_window_title(idle_page)
    local want = idle_page and "MPV" or boot.TITLE_DEFAULT
    if boot.title_applied == want then return end
    boot.title_applied = want
    -- `title` alone only stores the value; `options/title` is what actually
    -- repaints the OS window (measured: set_property("title") does not update it)
    local ok, err = pcall(mp.set_property, "options/title", want)
    msg.verbose(string.format("[title] idle=%s ok=%s err=%s -> %s",
        tostring(idle_page), tostring(ok), tostring(err), tostring(want)))
end

-- ------------------------------------------------------------------------------
-- Toast HUD & Drawer Helpers
-- ------------------------------------------------------------------------------

local function show_toast(icon, title, subtitle, progress, duration_sec)
    state.toast.active = true
    state.toast.icon = icon or "sparkles"
    state.toast.title = tostring(title or "")
    state.toast.subtitle = subtitle and tostring(subtitle) or ""
    state.toast.progress = progress
    state.toast.expire_at = mp.get_time() + (duration_sec or 1.65)
    anim:set("toast_alpha", 1.0)
    dirty = true
    wake_anim_loop()
end

-- Hidden emblem button: arm / disarm the UI sound theme. Deliberately gives no
-- on-screen feedback (no toast) — the jingle and the change in sound are the
-- only indication, which keeps the easter egg a discovery.
local function toggle_sfx_theme()
    state.sfx_enabled = not state.sfx_enabled
    if state.sfx_enabled then state.sfx_ever = true end
    ui_sfx.play_force("toggle")     -- sdr_bardsong, plays on BOTH directions
    dirty = true
    wake_anim_loop()
    return state.sfx_enabled
end

-- Drawer 「音效大小」slider: process-scoped gain for the easter egg only
-- (MCI per-alias volume — never touches the system mixer or mpv's own audio).
local function set_sfx_volume(v)
    local nv = tonumber(v)
    if not nv or nv ~= nv then nv = state.sfx_volume end
    if nv < 0 then nv = 0 elseif nv > 1 then nv = 1 end
    state.sfx_volume = nv
    ui_sfx.set_volume(nv)
    dirty = true
    return nv
end

ui_sfx.set_volume(state.sfx_volume)

-- ------------------------------------------------------------------------------
-- Media info sampler — feeds the right drawer's 实时渲染与媒体信息 card.
-- Sampled on a 0.3 s cadence *only while that card is on screen*, so an idle
-- player pays nothing. The card keeps its fixed 6-row footprint and scrolls
-- internally (state.info_scroll), see views/drawer.lua tab_tools().
-- ------------------------------------------------------------------------------

local function info_add(rows, label, value)
    if value == nil then return end
    local s = tostring(value)
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" or s == "—" then return end
    rows[#rows + 1] = { label = label, value = s }
end

local function info_kbps(bps)
    local n = tonumber(bps)
    if not n or n <= 0 then return nil end
    if n >= 1e6 then return string.format("%.2f Mbps", n / 1e6) end
    return string.format("%.0f kbps", n / 1e3)
end

local function info_num(prop)
    local v = mp.get_property_number(prop)
    v = tonumber(v)
    if not v or v ~= v then return nil end
    return v
end

local function info_i(v)
    v = tonumber(v) or 0
    if v < 0 then return math.floor(v - 0.5) end
    return math.floor(v + 0.5)
end

local function collect_media_info()
    local rows = {}
    local vp = mp.get_property_native("video-params") or {}
    local ap = mp.get_property_native("audio-params") or {}
    local od = mp.get_property_native("osd-dimensions") or {}

    -- ---- 视频 ---------------------------------------------------------------
    local codec = mp.get_property("video-codec")
    if codec and codec ~= "" then
        local prof = vp.profile
        if type(prof) == "string" and prof ~= "" then codec = codec .. " (" .. prof .. ")" end
        info_add(rows, "视频 · 编码", codec)
    end
    local w, h = tonumber(vp.w), tonumber(vp.h)
    local dw, dh = tonumber(vp.dw), tonumber(vp.dh)
    if w and h then
        local v = string.format("%dx%d", w, h)
        if dw and dh and (dw ~= w or dh ~= h) then
            v = v .. string.format("  →  %dx%d", dw, dh)
        end
        info_add(rows, "视频 · 分辨率", v)
    end
    if vp.aspect then info_add(rows, "视频 · 显示比例", string.format("%.4f", tonumber(vp.aspect) or 0)) end
    if vp.par then info_add(rows, "视频 · 像素比例", string.format("%.4f", tonumber(vp.par) or 0)) end
    local cfps, efps = info_num("container-fps"), info_num("estimated-vf-fps")
    if cfps and cfps > 0.01 then
        local v = string.format("%.3f fps", cfps)
        if efps and efps > 0.01 then v = v .. string.format("  实测 %.2f", efps) end
        info_add(rows, "视频 · 帧率", v)
    end
    if vp["bits-per-component"] then
        info_add(rows, "视频 · 位深", tostring(info_i(tonumber(vp["bits-per-component"]) or 0)) .. " bit")
    end
    if vp.pixelformat then info_add(rows, "视频 · 像素格式", vp.pixelformat) end
    if vp.primaries then info_add(rows, "视频 · 原色", vp.primaries) end
    if vp.gamma then info_add(rows, "视频 · 传输特性", vp.gamma) end
    if vp.colormatrix then info_add(rows, "视频 · 色彩矩阵", vp.colormatrix) end
    if vp.colorlevels then info_add(rows, "视频 · 量化范围", vp.colorlevels) end
    if vp["chroma-location"] then info_add(rows, "视频 · 色度位置", vp["chroma-location"]) end
    local peak = tonumber(vp["sig-peak"])
    if peak and peak > 0 then info_add(rows, "视频 · 信号峰值", string.format("%.0f nits", peak)) end
    local rot = info_num("video-rotate")
    if rot and rot ~= 0 then info_add(rows, "视频 · 旋转", string.format("%d°", info_i(rot))) end
    local hw = mp.get_property("hwdec-current")
    info_add(rows, "视频 · 硬件解码", (hw and hw ~= "" and hw ~= "no") and hw or "软件解码")
    local interop = mp.get_property("hwdec-interop")
    if interop and interop ~= "" then info_add(rows, "视频 · 硬解互通", interop) end
    info_add(rows, "视频 · 渲染后端", table.concat({
        tostring(mp.get_property("current-vo") or "?"),
        tostring(mp.get_property("gpu-api") or "?"),
        tostring(mp.get_property("gpu-context") or "?"),
    }, " · "))
    local scale = mp.get_property("scale")
    if scale and scale ~= "" then info_add(rows, "视频 · 缩放算法", scale) end
    local dscale = mp.get_property("dscale")
    if dscale and dscale ~= "" then info_add(rows, "视频 · 降采样", dscale) end
    local vbr = info_kbps(mp.get_property_number("video-bitrate"))
    if vbr then info_add(rows, "视频 · 视频码率", vbr) end
    local drops = info_num("frame-drop-count") or 0
    local ddrops = info_num("decoder-frame-drop-count") or 0
    info_add(rows, "视频 · 丢帧", string.format("%d 渲染 / %d 解码",
        info_i(drops), info_i(ddrops)))

    -- ---- 音频 ---------------------------------------------------------------
    -- 选中音轨 + 语言/标题；声道与采样率同时给出"源 → 输出"；再加 AO 链路与实际输出格式。
    -- 没有音轨时只留一行"无音轨"，避免一堆无意义的延迟/音量行。
    local acur, anum = nil, 0
    for _, t in ipairs(mp.get_property_native("track-list") or {}) do
        if t.type == "audio" then
            anum = anum + 1
            if t.selected then acur = t end
        end
    end
    if anum == 0 then
        info_add(rows, "音频 · 音轨", "无音轨")
    else
        local parts = { acur and ("#" .. tostring(acur.id)) or "未选中" }
        if acur then
            if acur.lang and acur.lang ~= "" then parts[#parts + 1] = acur.lang end
            if acur.title and acur.title ~= "" then parts[#parts + 1] = acur.title end
        end
        if anum > 1 then parts[#parts + 1] = string.format("共 %d 条", anum) end
        info_add(rows, "音频 · 音轨", table.concat(parts, " · "))

        local acodec = mp.get_property("audio-codec")
        if acodec and acodec ~= "" then
            local aname = mp.get_property("audio-codec-name")
            if aname and aname ~= "" and not acodec:lower():find(aname:lower(), 1, true) then
                acodec = acodec .. " (" .. aname .. ")"
            end
            info_add(rows, "音频 · 编码", acodec)
        end
        -- 声道布局：1/2/3/6/8 给常见名字，其余按数量描述
        local LAYOUT = { [1] = "单声道", [2] = "立体声", [3] = "2.1", [6] = "5.1", [8] = "7.1" }
        local out_ap = mp.get_property_native("audio-out-params") or {}
        local src_ch = tonumber(ap["channel-count"])
        local out_ch = tonumber(out_ap["channel-count"])
        if src_ch and src_ch > 0 then
            local n = info_i(src_ch)
            local v = string.format("%s（%d 声道）", LAYOUT[n] or "多声道", n)
            if out_ch and out_ch > 0 and info_i(out_ch) ~= n then
                v = v .. string.format("   →  %s", LAYOUT[info_i(out_ch)] or (info_i(out_ch) .. " 声道"))
            end
            info_add(rows, "音频 · 声道", v)
        end
        local sr = tonumber(ap.samplerate)
        local osr = tonumber(out_ap.samplerate)
        if sr and sr > 0 then
            local v = string.format("%.1f kHz", sr / 1000)
            if osr and osr > 0 and info_i(osr) ~= info_i(sr) then
                v = v .. string.format("   →  %.1f kHz", osr / 1000)
            end
            info_add(rows, "音频 · 采样率", v)
        end
        if ap.format then info_add(rows, "音频 · 采样格式", ap.format) end
        -- audio-bitrate 常为空，退回 track-list 里 demuxer 给的码率
        local abr = info_kbps(mp.get_property_number("audio-bitrate"))
        if not abr and acur then abr = info_kbps(tonumber(acur.bitrate)) end
        if abr then info_add(rows, "音频 · 音频码率", abr) end
        -- 输出链路：AO 后端 + AO 实际接收的采样格式
        local ao = mp.get_property("current-ao")
        local chain = {}
        if ao and ao ~= "" then chain[#chain + 1] = ao end
        if out_ap.format then chain[#chain + 1] = tostring(out_ap.format) end
        if #chain > 0 then info_add(rows, "音频 · 输出链路", table.concat(chain, " · ")) end
        local adev = mp.get_property("audio-device")
        if adev and adev ~= "" then info_add(rows, "音频 · 输出设备", adev) end
        info_add(rows, "音频 · 音频延迟", string.format("%+.2f s", info_num("audio-delay") or 0))
        local vol = info_num("volume") or 0
        local mute = mp.get_property_native("mute") == true
        info_add(rows, "音频 · 音量", string.format("%.0f%%%s", vol, mute and "（静音）" or ""))
    end

    -- ---- 容器 · 轨道 --------------------------------------------------------
    local fformat = mp.get_property("file-format")
    if fformat and fformat ~= "" then info_add(rows, "容器 · 格式", fformat) end
    local dur = info_num("duration")
    if dur and dur > 0 then info_add(rows, "容器 · 时长", ass_draw.fmt_time(dur)) end
    local chapters = mp.get_property_native("chapter-list") or {}
    if #chapters > 0 then info_add(rows, "容器 · 章节数", tostring(#chapters)) end
    local tl = mp.get_property_native("track-list") or {}
    if #tl > 0 then
        local na, ns, nv = 0, 0, 0
        for i = 1, #tl do
            if tl[i].type == "audio" then na = na + 1
            elseif tl[i].type == "sub" then ns = ns + 1
            elseif tl[i].type == "video" then nv = nv + 1 end
        end
        info_add(rows, "容器 · 轨道数", string.format("视频 %d · 音轨 %d · 字幕 %d", nv, na, ns))
    end
    local fsize = info_num("file-size")
    if fsize and fsize > 0 then info_add(rows, "容器 · 文件大小", utils.format_bytes_humanized(fsize)) end
    local tp = info_num("time-pos")
    local cache_end = info_num("demuxer-cache-time")
    if tp then info_add(rows, "容器 · 播放位置", ass_draw.fmt_time(tp)) end
    if tp and cache_end then
        info_add(rows, "容器 · 播放缓存", string.format("%.1f s", math.max(0, cache_end - tp)))
    end
    local cspeed = info_kbps(info_num("cache-speed"))
    if cspeed then info_add(rows, "容器 · 缓存速度", cspeed) end
    info_add(rows, "容器 · 播放速度", string.format("%.2fx", info_num("speed") or 1))

    -- ---- 渲染 · 输出 --------------------------------------------------------
    if od.w and od.h then info_add(rows, "渲染 · 输出尺寸", string.format("%dx%d", od.w, od.h)) end
    local dfps = info_num("estimated-display-fps") or info_num("display-fps")
    if dfps and dfps > 0.01 then info_add(rows, "渲染 · 显示刷新率", string.format("%.2f Hz", dfps)) end
    info_add(rows, "渲染 · VO 延迟", string.format("%.1f ms", (info_num("vo-delay") or 0) * 1000))
    local vsync = mp.get_property("video-sync")
    if vsync and vsync ~= "" then info_add(rows, "渲染 · 帧同步", vsync) end

    state.info_rows = rows
    return rows
end


local actions_raw = media_actions.new(state, show_toast)
actions_raw.on_perf_mode_change = function(mode)
    sync_perf_mode(mode, "user select")
    dirty = true
    wake_anim_loop()
end
-- Easter-egg sound theme. Every consumer (views, menu, key bindings, playlist
-- manager) gets the proxies, so one click sounds the same no matter how it was
-- triggered; `ui_sfx` itself stays silent unless state.sfx_enabled is true.
local actions = ui_sfx.wrap_actions(actions_raw, state)
-- 用户手动暂停/继续时通知自适应缓冲 FSM（用户暂停神圣不可自动恢复）
actions.on_user_pause = function(new_paused)
    if web_buffer and web_buffer.on_user_pause_toggle then
        web_buffer.on_user_pause_toggle(new_paused)
    end
end
local sfx_dialogs = ui_sfx.wrap_dialogs(dialogs, state)

-- 高品质音频引擎：状态机、设备握手与 DSP 的唯一写入者。UI 只读 status/cfg，
-- 通过 ctx.audio 的方法修改；初始化失败时保留音频页可浏览、控件安全 no-op。
local audio = nil
do
    local ok_new, mod = false, nil
    if type(audio_engine) == "table" and type(audio_engine.new) == "function" then
        ok_new, mod = pcall(audio_engine.new, state, {
            notify = show_toast,
            dialogs = sfx_dialogs,
            request_redraw = request_redraw,
        })
    else
        mod = "services/audio_engine.lua 未提供 new()"
    end
    if ok_new and type(mod) == "table" then
        audio = mod
    else
        msg.error("[audio] failed to initialize engine: " .. tostring(mod))
    end
end

local function audio_sync_context()
    if audio and type(audio.sync_context) == "function" then
        local ok, err = pcall(audio.sync_context, audio)
        if not ok then
            msg.error("[audio] sync_context failed: " .. tostring(err))
        end
    end
end

local function refresh_audio_devices(silent)
    if audio and type(audio.refresh_devices) == "function" then
        local ok, err = pcall(audio.refresh_devices, audio, silent == true)
        if not ok then
            msg.error("[audio] refresh_devices failed: " .. tostring(err))
        end
    end
end

local function audio_shutdown()
    if audio and type(audio.shutdown) == "function" then
        local ok, err = pcall(audio.shutdown, audio)
        if not ok then
            msg.error("[audio] shutdown failed: " .. tostring(err))
        end
    end
end
actions_raw.before_quit = audio_shutdown

local pm = playlist_manager.new(state, actions, sfx_dialogs, show_toast)

local set_pl_search_active -- forward declaration
local sync_playlist_keys   -- forward declaration

local function custom_tab_available()
    return (type(state.custom_modules) == "table" and #state.custom_modules > 0)
        or (type(state.mod_drag) == "table" and state.mod_drag.active == true)
end

local function toggle_drawer(tab)
    touch_activity()
    if state.shortcut_manager_open then
        state.shortcut_manager_open = false
        if keybind and type(keybind.end_capture) == "function" then
            pcall(keybind.end_capture, keybind)
        end
    end
    if state.web_panel then
        state.web_panel = nil
        state.web_panel_ui = nil
        local wdr = state.active_drag_region
        if type(wdr) == "table" and type(wdr.id) == "string" and wdr.id:sub(1, 13) == "lg_web_panel_" then
            state.active_drag_region = nil
            state.drag_target = nil
        end
    end
    local was_open = state.drawer_open == true
    local prev_tab = state.drawer_tab
    if tab == "" then tab = nil end
    if tab == "custom" and not custom_tab_available() then
        tab = "playlist"
    end
    if tab == nil then
        if state.drawer_open then
            state.last_drawer_tab = state.drawer_tab or state.last_drawer_tab or "playlist"
            state.drawer_open = false
        else
            local target = state.last_drawer_tab or state.drawer_tab or "playlist"
            if boot.TAB_INDEX[target] == nil then target = "playlist" end
            if target == "custom" and not custom_tab_available() then target = "playlist" end
            if state.drawer_tab ~= target then
                set_pl_search_active(false)
            end
            state.drawer_tab = target
            state.last_drawer_tab = target
            state.drawer_scroll = 0
            anim:set("drawer_tab_x", boot.TAB_INDEX[target])
            state.drawer_open = true
        end
    elseif state.drawer_open and state.drawer_tab == tab then
        state.last_drawer_tab = state.drawer_tab
        state.drawer_open = false
    else
        if boot.TAB_INDEX[tab] ~= nil then
            if state.drawer_tab ~= tab then
                set_pl_search_active(false)
            end
            state.drawer_tab = tab
            state.last_drawer_tab = tab
            state.drawer_scroll = 0
            anim:set("drawer_tab_x", boot.TAB_INDEX[tab])
        end
        state.drawer_open = true
    end
    if not state.drawer_open then
        set_pl_search_active(false)
    end
    if state.drawer_open and state.drawer_tab == "audio"
        and (not was_open or prev_tab ~= "audio") then
        refresh_audio_devices(true)
    end
    sync_playlist_keys()
    state.menu_open = false
    state.menu_tree = nil
    state.menu_path = {}
    state.menu_scroll = {}
    dirty = true
    wake_anim_loop()
end

-- ------------------------------------------------------------------------------
-- 网页直连适配：bilibili / YouTube
--   链路：URL → web_adapters 规范化 → yt-dlp -J 取元数据 → 清晰度/章节/弹幕 UI
--   短链（b23.tv）用 curl -sIL 展开；YouTube 的 youtu.be 直接按 id 解析，不需要联网。
-- ------------------------------------------------------------------------------

boot.WEB_CAP = { danmaku = false, chapters = false, quality = false, login = false }

--- 在线播放专属模态面板入口：关闭右键菜单/快捷键管理器等互斥层，挂上 state.web_panel。
--- 不再写入 state.menu_open / menu_tree（那是右键 context_menu 的渲染路径）。
local function present_web_panel(panel)
    if type(panel) ~= "table" then return end
    state.menu_open = false
    state.menu_tree = nil
    state.menu_path = {}
    state.menu_scroll = {}
    if state.shortcut_manager_open then
        state.shortcut_manager_open = false
        if keybind and type(keybind.end_capture) == "function" then
            pcall(keybind.end_capture, keybind)
        end
    end
    if state.tooltip then state.tooltip.id = nil end
    state.web_panel = panel
    state.web_panel_ui = nil
    touch_activity()
    dirty = true
    wake_anim_loop()
    request_redraw()
end

--- 自定义菜单（清晰度 / 章节 / CC 字幕 / 账号）：改走专属玻璃模态面板 views/web_panel.lua
local function open_web_menu(nodes, title)
    if type(nodes) ~= "table" or #nodes == 0 then
        show_toast("info", title or "菜单", "没有可选项")
        return
    end
    present_web_panel({ kind = "menu", title = title or "", nodes = nodes })
end

-- 本机网络只能经上游代理访问外网，而 mpv 的 ffmpeg 走代理会被回 400（curl 相同请求 206）。
-- 因此起一个本地中转（tools/lg-http-relay.exe）：ffmpeg -> 本地 CONNECT 隧道 -> 上游代理。
--
-- 生命周期由本文件独占管理，杜绝两类事故：
--   1) detach 启动的孤儿进程一直占着 10801，下次启动永远抢不到端口；
--   2) 并发启动两个中继互相抢端口，谁先绑上不确定。
-- 因此：只保留一个 handle、一次只允许一次启动尝试、其余调用者排队等同一个结果，
-- 进程一退出就释放 handle/端口，shutdown 时主动 abort。
boot.RELAY_PORT = 10801
boot.RELAY_PORT_MAX = 10810
local relay_handle = nil       -- mp.command_native_async 返回的句柄（nil = 没有存活进程）
local relay_port = nil         -- 已确认可用的端口
local relay_starting = false   -- 是否正在启动（含端口递增重试阶段）
local relay_waiters = {}       -- 启动期间排队的回调

local function relay_exe()
    local ok, cfg = pcall(mp.find_config_file, ".")
    if ok and type(cfg) == "string" and cfg ~= "" then
        local base = cfg:gsub("[/\\]+$", ""):gsub("[/\\]%.$", ""):gsub("/", "\\")
        return base .. "\\tools\\lg-http-relay.exe"
    end
    return nil
end

state._web_rt = state._web_rt or {
    hook_cont = nil,
    cancel = nil,
    ytdl_fallback = false,
    short_seq = 0,
}

state._web_rt.parse_proxy = function(raw)
    if type(raw) ~= "string" then
        return nil
    end
    local s = raw:gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then
        return nil
    end
    local lower = s:lower()
    if lower == "direct" or lower == "no" or lower == "none" or lower == "auto" then
        return nil
    end
    local scheme = lower:match("^(%a[%w+.-]*)://")
    s = s:gsub("^%a[%w+.-]*://", "")
    s = s:match("^([^/?#]+)") or ""
    s = s:gsub("^.*@", "")
    if s == "" then
        return nil
    end
    if s:sub(1, 1) == "[" then
        local host, port = s:match("^%[([^%]]+)%]:?(%d*)$")
        if not host or host == "" then
            return nil
        end
        if port == nil or port == "" then
            port = (scheme == "https") and "443" or "80"
        end
        local pnum = tonumber(port)
        if not pnum or pnum < 1 or pnum > 65535 then
            return nil
        end
        return "[" .. host .. "]:" .. tostring(pnum)
    end
    local host, port = s:match("^([^:]+):?(%d*)$")
    if not host or host == "" then
        return nil
    end
    if port == nil or port == "" then
        port = (scheme == "https") and "443" or "80"
    end
    local pnum = tonumber(port)
    if not pnum or pnum < 1 or pnum > 65535 then
        return nil
    end
    host = host:lower()
    if (host == "127.0.0.1" or host == "localhost")
        and pnum >= boot.RELAY_PORT and pnum <= boot.RELAY_PORT_MAX then
        return nil          -- 自家的本地中转端口，不能当作上游代理
    end
    return host .. ":" .. tostring(pnum)
end

local function upstream_proxy()
    local names = { "HTTPS_PROXY", "HTTP_PROXY", "https_proxy", "http_proxy" }
    for i = 1, #names do
        local v = os.getenv(names[i])
        if type(v) == "string" and v ~= "" then
            local parsed = state._web_rt.parse_proxy(v)
            if parsed then
                return parsed
            end
        end
    end
    local ok, prop = pcall(mp.get_property, "http-proxy")
    if ok then
        return state._web_rt.parse_proxy(prop)
    end
    return nil
end

--- 唤醒排队中的调用者（无论成功或失败都清空队列，绝不留悬挂回调）
local function relay_flush_waiters(port)
    local q = relay_waiters
    relay_waiters = {}
    for i = 1, #q do
        pcall(q[i], port)
    end
end

--- 异步确保本地中转可用：cb(port|nil)。
--- 没有上游代理、或找不到 relay exe 时立刻 cb(nil)，调用方走直连。
local function ensure_relay(cb)
    if type(cb) ~= "function" then
        cb = function() end
    end

    local up = upstream_proxy()
    if not up then
        cb(nil)
        return
    end
    if relay_handle ~= nil and relay_port ~= nil then
        cb(relay_port)
        return
    end
    if relay_starting then
        -- 同一次启动的多方等待：全部挂进队列，结果一起唤醒
        relay_waiters[#relay_waiters + 1] = cb
        return
    end
    local exe = relay_exe()
    if not exe then
        cb(nil)
        return
    end

    relay_starting = true
    -- 每次 try_port 都领一个序号：旧尝试的超时闭包不能宣布自己成功
    -- （端口被占重试时，第一次的 0.22 s 定时器会晚于第二次启动触发）
    local relay_seq = 0

    local function fail(reason)
        relay_starting = false
        relay_handle = nil
        relay_port = nil
        msg.warn("[web] 本地中转不可用（" .. tostring(reason) .. "），改直连")
        relay_flush_waiters(nil)
        cb(nil)
    end

    -- 端口被占（relay 退出码 2）时递增重试，最多到 boot.RELAY_PORT_MAX
    local function try_port(port)
        if port > boot.RELAY_PORT_MAX then
            fail("端口全被占用")
            return
        end
        relay_seq = relay_seq + 1
        local my_seq = relay_seq
        -- pcall(mp.command_native_async, ...) 返回 2 个值：call_ok, handle（table 或 nil）
        local sub_args = { exe, "--upstream", up, "--listen", "127.0.0.1:" .. tostring(port) }
        local pid = mp.get_property_number("pid")
        if type(pid) == "number" and pid > 0 then
            sub_args[#sub_args + 1] = "--parent-pid"
            sub_args[#sub_args + 1] = tostring(pid)
        end
        local call_ok, handle = pcall(mp.command_native_async, {
            name = "subprocess", playback_only = false,
            capture_stdout = false, capture_stderr = false,
            args = sub_args,
        }, function(_, res)
            if my_seq ~= relay_seq then
                return          -- 本次尝试已被后续重试取代
            end
            -- 进程退出：句柄/端口一律作废，下次交互可以重新拉起
            local code = (type(res) == "table") and tonumber(res.status or res.exit_code) or nil
            local was_starting = relay_starting
            relay_handle = nil
            relay_port = nil
            if was_starting then
                -- 还在启动窗口里就退出：退出码 2 = 端口占用，换下一个端口
                if code == 2 then
                    try_port(port + 1)
                else
                    relay_starting = false
                    relay_flush_waiters(nil)
                    if cb then cb(nil) end
                end
                return
            end
            msg.warn(string.format("[web] 本地中转已退出（code=%s）", tostring(code)))
        end)
        if not call_ok or handle == nil then
            fail("启动失败")
            return
        end
        relay_handle = handle
        -- 0.22 s 内没退出 = 端口已绑上（relay 绑不上会立刻 exit 2）
        mp.add_timeout(0.22, function()
            if my_seq ~= relay_seq then
                return          -- 本次尝试已被后续重试取代
            end
            if relay_handle == nil or not relay_starting then
                return          -- 已经退出/已失败，退出回调里处理过了
            end
            relay_port = port
            relay_starting = false
            msg.warn(string.format("[web] 本地中转已启动 127.0.0.1:%d (上游 %s)", port, up))
            relay_flush_waiters(port)
            cb(port)
        end)
    end

    try_port(boot.RELAY_PORT)
end

local function web_refresh_caps()
    if not web_adapters then
        return
    end
    boot.WEB_CAP = web_adapters.capabilities(state.web_site, state.is_live == true)
    state.web_caps = boot.WEB_CAP
end

-- ------------------------------------------------------------------------------
-- 网页直连会话状态：一次"打开链接"就是一次会话
--   web_token        每次接管链接自增；异步回调里用它判断自己是否已被新链接取代
--   web_resolved_url 我们自己解析出来的直链（＝真正交给 mpv 的 stream-open-filename），
--                    用来避免 on_load 钩子对自己解析结果二次接管
--   web_keep_quality 换清晰度时重新载入同一链接，别把用户选的清晰度清掉
-- ------------------------------------------------------------------------------
local web_token = 0
local web_resolved_url = nil
local web_keep_quality = false
local web_keep_bili_pages = false
local web_reopen_danmaku = false
local danmaku_apply_timer = nil   -- 弹幕设置防抖定时器（0.12s）
local bili_login                  -- forward declaration
local ctx                         -- forward declaration

-- 网页直连请求统一使用的 Chrome 131 UA（与 bili_live / web_subtitles / danmaku 保持一致）
boot.WEB_CHROME_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

--- bili_auth 的登录态只在内存里有意义，统一从这里读写
local function refresh_bili_login()
    local auth_state = "none"
    local has_cookie = false
    local logged = false
    local vip = false
    local acct = nil
    if bili_auth then
        if type(bili_auth.auth_state) == "function" then
            local ok_as, as_val = pcall(bili_auth.auth_state)
            if ok_as and type(as_val) == "string" and as_val ~= "" then
                auth_state = as_val
            end
        elseif type(bili_auth.has_stored_cookie) == "function" then
            auth_state = bili_auth.has_stored_cookie() and "pending" or "none"
        end
        if type(bili_auth.has_stored_cookie) == "function" then
            local ok_hc, hc = pcall(bili_auth.has_stored_cookie)
            has_cookie = (ok_hc and hc == true)
        end
        if type(bili_auth.logged_in) == "function" then
            local ok_li, li = pcall(bili_auth.logged_in)
            logged = (ok_li and li == true)
        end
        if type(bili_auth.is_vip) == "function" then
            local ok_iv, iv = pcall(bili_auth.is_vip)
            vip = (ok_iv and iv == true)
        end
        if type(bili_auth.account_info) == "function" then
            local ok_acct, a = pcall(bili_auth.account_info)
            if ok_acct and type(a) == "table" then
                acct = a
            end
        end
    end
    state.bili_auth_state = auth_state
    state.bili_has_cookie = has_cookie
    state.bili_logged_in = logged
    state.bili_vip = (auth_state == "ok") and vip or false
    if auth_state == "ok" and type(acct) == "table" then
        state.bili_uname = acct.uname
        state.bili_vip_label = acct.vip_label
        if vip or acct.vip == true then
            state.bili_vip = true
        end
    elseif auth_state == "invalid" or auth_state == "none" then
        state.bili_uname = nil
        state.bili_vip_label = nil
        state.bili_vip = false
    end
    return state.bili_logged_in
end

--- 中止尚未完成的网页 on_load 钩子与解析器，防止退出/切歌后仍占用或挂起加载。
state._web_rt.cancel_pending = function()
    local rt = state._web_rt
    web_token = web_token + 1
    rt.ytdl_fallback = false
    local cancel = rt.cancel
    rt.cancel = nil
    if type(cancel) == "function" then
        pcall(cancel)
    end
    state.web_pending = false
    local cont = rt.hook_cont
    rt.hook_cont = nil
    if type(cont) == "function" then
        pcall(cont)
    end
end

actions.on_before_quit = state._web_rt.cancel_pending
state._web_rt.prev_before_quit = actions_raw.before_quit
actions_raw.before_quit = function()
    state._web_rt.cancel_pending()
    if type(state._web_rt.prev_before_quit) == "function" then
        pcall(state._web_rt.prev_before_quit)
    end
end

--- 统一复位网页直连状态：切回本地文件 / 待机极光 / 解析失败都走这里，
--- 保证底栏的网页按钮不会残留，弹幕轨道与临时 ass 文件一并清掉。
local function reset_web_state(keep_quality)
    web_token = web_token + 1
    state._web_rt.ytdl_fallback = false
    if state._web_rt.hook_cont == nil and type(state._web_rt.cancel) == "function" then
        local cancel = state._web_rt.cancel
        state._web_rt.cancel = nil
        pcall(cancel)
    end
    state.web_site = nil
    state.web_url = nil
    state.web_meta = nil
    state.web_qualities = nil
    state.web_chapters = nil
    state.danmaku_on = false
    state.danmaku_loading = false
    state.web_ended = false
    state.web_pending = false
    state.is_live = false
    state.seekable = true
    state.web_cc_tracks = nil
    state.web_cc_active = false
    state.web_cc_label = nil
    state.web_cc_cues = nil
    state.web_cc_srt = nil
    state.web_cc_need_login = false
    state.web_buffering = false
    state.web_buffer_cur = 0
    state.web_buffer_target = 0
    state.web_buffer_pct = 0
    state.web_buffer_speed = 0
    state.web_buffering_speed_bps = 0
    state.cache_ranges = nil
    state.bili_pages = nil
    state.bili_page = 1
    state.bili_pages_vid = nil
    state.bili_pages_loading = false
    state.bili_is_bangumi = false
    web_resolved_url = nil
    if danmaku_apply_timer then
        pcall(function() danmaku_apply_timer:kill() end)
        danmaku_apply_timer = nil
    end
    if not keep_quality then
        state.web_quality = nil
    end
    state.pending_web_quality = nil
    if web_buffer and web_buffer.detach then
        pcall(web_buffer.detach)
    end
    if web_subtitles and web_subtitles.cleanup then
        pcall(web_subtitles.cleanup)
    end
    if danmaku and danmaku.cleanup then
        pcall(danmaku.cleanup)
    end
    web_refresh_caps()
    msg.verbose(string.format("[web] 复位网页状态（keep_quality=%s）", tostring(keep_quality)))
end

--- 就地重载当前网页链接：不清空播放列表，保留用户已排队的条目。
state._web_rt.reload_current = function(url)
    if type(url) ~= "string" or url == "" then
        return
    end
    mp.commandv("loadfile", url, "replace")
end

--- 展开 b23.tv 这类短链（curl 跟随 302，输出最终 URL）
local function resolve_short(url, cb)
    state._web_rt.short_seq = state._web_rt.short_seq + 1
    local done = false
    local cancelled = false
    local handle = nil
    local function finish(final)
        if done or cancelled then
            return
        end
        done = true
        if type(cb) == "function" then
            cb(final)
        end
    end
    local args = { "curl", "-sIL", "-o", "NUL",
                   "-w", "%{url_effective}", "--max-time", "10" }
    local sh = (web_adapters and web_adapters.short_host and web_adapters.short_host(url)) or nil
    local host = tostring(url):match("^%a[%w+.-]*://([^/]+)") or ""
    host = host:lower():gsub("^www%.", "")
    -- b23.tv / bili2233.cn 直连（不吃系统代理）；youtu.be 不需要联网展开
    if (sh and sh ~= "youtu.be") or host == "b23.tv" or host == "bili2233.cn" then
        args[#args + 1] = "--noproxy"
        args[#args + 1] = "*"
    end
    args[#args + 1] = url
    local call_ok, h = pcall(mp.command_native_async, {
        name = "subprocess", playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = args,
    }, function(success, res)
        if cancelled then
            return
        end
        local status = (type(res) == "table") and tonumber(res.status or res.exit_code) or nil
        local out = (success and type(res) == "table") and tostring(res.stdout or "") or ""
        out = out:gsub("%s+$", "")
        if success and (status == nil or status == 0) and out ~= "" and out:match("^https?://") then
            finish(out)
        else
            finish(nil)
        end
    end)
    if not call_ok or h == nil then
        finish(nil)
        return function() end
    end
    handle = h
    return function()
        cancelled = true
        local cur = handle
        handle = nil
        if cur ~= nil then
            pcall(mp.abort_async_command, cur)
        end
    end
end

--- 探测元数据（yt-dlp -J），成功后就绪清晰度/章节
local function web_probe(url, cb)
    local tok = web_token
    if not ytdlp or not ytdlp.available() then
        show_toast("info", "网页直连", "缺少 yt-dlp.exe（放到 portable_config/tools/）")
        if cb then cb(false) end
        return
    end
    ytdlp.probe(url, function(meta, err)
        if tok ~= web_token then
            if cb then cb(false) end
            return
        end
        if not meta then
            msg.warn("[web] 探测失败: " .. tostring(err))
            show_toast("info", "网页直连", "解析失败：" .. tostring(err))
            if cb then cb(false) end
            return
        end
        state.web_meta = meta
        state.web_qualities = ytdlp.qualities(meta)
        local ch = ytdlp.chapters(meta)
        state.web_chapters = (#ch > 0) and ch or nil
        show_toast("sparkles", "已解析", string.format("%s · %d 个清晰度%s",
            tostring(meta.title or ""), #(state.web_qualities or {}),
            state.web_chapters and (string.format(" · %d 章节", #state.web_chapters)) or ""))
        if cb then cb(true) end
    end)
end

--- 异步拉取并缓存当前 B 站视频的分P 列表（x/web-interface/view，--noproxy 直连）
local function fetch_bili_pages(url, tok, cb)
    url = tostring(url or "")
    local bv = url:match("/video/([Bb][Vv][%w]+)")
    local av = url:match("/video/[aA][vV](%d+)") or url:match("[?&]aid=(%d+)")
    local vid_key = bv and ("BV" .. bv:sub(3)) or (av and ("av" .. av) or nil)
    if not vid_key then
        state.bili_pages_loading = false
        if cb then cb(nil) end
        return
    end
    if state.bili_pages_vid == vid_key and type(state.bili_pages) == "table" and #state.bili_pages > 0 then
        state.bili_pages_loading = false
        if cb then cb(state.bili_pages) end
        return
    end
    local view_url = bv
        and ("https://api.bilibili.com/x/web-interface/view?bvid=" .. vid_key)
        or ("https://api.bilibili.com/x/web-interface/view?aid=" .. tostring(av))
    state.bili_pages_loading = true
    local cookie_header = bili_auth and bili_auth.cookie_header and bili_auth.cookie_header() or nil
    local args = {
        "curl", "-s", "--compressed", "--max-time", "10",
        "--noproxy", "*",
        "-A", boot.WEB_CHROME_UA,
        "-H", "Referer: https://www.bilibili.com/",
    }
    if type(cookie_header) == "string" and cookie_header ~= "" then
        args[#args + 1] = "-H"
        args[#args + 1] = "Cookie: " .. cookie_header
    end
    args[#args + 1] = view_url
    local call_ok, handle = pcall(mp.command_native_async, {
        name = "subprocess", playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = args,
    }, function(ok, res)
        if tok ~= web_token then
            return
        end
        state.bili_pages_loading = false
        local body = (ok and type(res) == "table") and tostring(res.stdout or "") or ""
        local data = utils.parse_json(body or "")
        local d = type(data) == "table" and data.data or nil
        if type(d) == "table" and web_adapters and type(web_adapters.parse_bili_pages) == "function" then
            local pages = web_adapters.parse_bili_pages(d)
            if #pages > 0 then
                state.bili_pages = pages
                state.bili_pages_vid = vid_key
                -- 若右键菜单正打开且仍停留在顶层，立即刷新分P 节点显示
                if state.menu_open and state.menu_mode == "mpv" then
                    state.menu_tree = mpv_menu.build_tree(state, actions, ctx)
                end
                dirty = true
                if cb then cb(pages) end
                return
            end
        end
        dirty = true
        if cb then cb(nil) end
    end)
    if not call_ok or handle == nil then
        state.bili_pages_loading = false
        if cb then cb(nil) end
    end
end

--- 切换 B 站分P / 番剧选集：保留清晰度、列表缓存与弹幕开关，从 00:00 载入目标集
local function web_select_page(page_num)
    if state.web_site ~= "bilibili" or state.is_live == true or not state.web_url then
        return
    end
    local pno = math.max(1, math.floor(tonumber(page_num) or 1))
    local next_url = state.web_url
    local part_name = nil
    if state.bili_is_bangumi then
        local target_ep = nil
        for _, pg in ipairs(state.bili_pages or {}) do
            if pg.page == pno and pg.ep_id and pg.ep_id ~= "" then
                target_ep = pg
                break
            end
        end
        if not target_ep then
            show_toast("info", "选集", "未找到对应分集")
            return
        end
        next_url = "https://www.bilibili.com/bangumi/play/ep" .. tostring(target_ep.ep_id)
        part_name = (target_ep.part ~= "" and target_ep.part) or target_ep.title
    else
        next_url = (web_adapters and type(web_adapters.bili_page_url) == "function")
            and web_adapters.bili_page_url(state.web_url, pno)
            or ((web_adapters and type(web_adapters.with_page) == "function")
                and web_adapters.with_page(state.web_url, pno) or state.web_url)
        for _, pg in ipairs(state.bili_pages or {}) do
            if pg.page == pno and pg.part ~= "" then
                part_name = pg.part
                break
            end
        end
    end
    web_keep_quality = true
    web_keep_bili_pages = true
    web_reopen_danmaku = (state.danmaku_on == true)
    state._web_rt.reload_current(next_url)
    local hdr = state.bili_is_bangumi and string.format("切换至第 %d 集", pno) or string.format("切换至 P%d", pno)
    show_toast("playlist", hdr, part_name or "")
end

--- 打开网页链接（对话框/协议入口都走这里）
--- 真正的站点识别、短链展开、直链解析全部交给 on_load（priority 5）钩子；
--- 这里只补 scheme 后载入，让所有入口走同一条链路。
local function web_open(url, cb)
    local u = (web_adapters and web_adapters.ensure_scheme and web_adapters.ensure_scheme(url)) or url
    if type(u) ~= "string" or u == "" then
        if cb then cb(false) end
        return
    end
    actions:load_files({ u }, false)
    if cb then cb(true) end
end

local function quality_match(sel, q)
    if sel == nil or type(q) ~= "table" then return false end
    if type(sel) == "table" then
        if sel.qn ~= nil and q.qn ~= nil then
            return sel.qn == q.qn
        end
        if sel.format_id ~= nil and sel.format_id ~= "" and q.format_id ~= nil and q.format_id ~= "" then
            return tostring(sel.format_id) == tostring(q.format_id)
        end
        return sel.height == q.height and sel.dr == q.dr
    end
    return (q.qn and sel == q.qn) or (sel == q.height and (q.dr == nil or q.dr == "SDR"))
end

--- 清晰度：记住目标规格（含杜比视界/HDR/8K format_id 或 qn）后重新载入当前链接。
--- 绝不在这里写全局 ytdl-format（会污染后续所有播放）。
local function web_set_quality(spec)
    if not state.web_url then
        return
    end
    state.web_quality = spec
    web_keep_quality = true
    state._web_rt.reload_current(state.web_url)
    local label = "最佳"
    if type(spec) == "table" then
        label = tostring(spec.label or (spec.height and (tostring(spec.height) .. "p")) or label)
    elseif spec ~= nil then
        label = tostring(spec) .. "p"
        for _, q in ipairs(state.web_qualities or {}) do
            if quality_match(spec, q) then
                label = tostring(q.label or label)
                break
            end
        end
    end
    show_toast("sparkles", "正在切换清晰度", label .. "…")
end

--- 从 res.qualities 中按 qn 查找清晰度条目
state._web_rt.bili_find_quality = function(qualities, qn)
    if qn == nil or type(qualities) ~= "table" then
        return nil
    end
    for _, q in ipairs(qualities) do
        if type(q) == "table"
            and (q.qn == qn or tostring(q.qn) == tostring(qn)) then
            return q
        end
    end
    return nil
end

--- 请求档位对应的显示名（找不到时回落到 qn=<值>）
state._web_rt.bili_quality_label_for = function(res, qn)
    local q = state._web_rt.bili_find_quality(res and res.qualities, qn)
    if type(q) == "table" and type(q.label) == "string" and q.label ~= "" then
        return q.label
    end
    return "qn=" .. tostring(qn)
end

--- 解析成功后把真实播放画质回写 state.web_quality，保证菜单勾选永远等于实际画质
state._web_rt.bili_sync_actual_quality = function(res)
    if state.web_quality == nil or type(res) ~= "table" or res.qn == nil then
        return
    end
    local actual = state._web_rt.bili_find_quality(res.qualities, res.qn)
    if not actual then
        actual = {
            qn = res.qn,
            height = res.height,
            dr = res.dr,
            label = res.quality_label,
        }
    end
    state.web_quality = actual
end

--- 清晰度降级明确告知：依据登录态/会员态给出准确原因并弹 toast + warn
state._web_rt.bili_notify_downgrade = function(res)
    if type(res) ~= "table" or res.downgraded ~= true then
        return
    end
    local req_entry = state._web_rt.bili_find_quality(res.qualities, res.requested_qn)
    local req_lbl = state._web_rt.bili_quality_label_for(res, res.requested_qn)
    local verified = (state.bili_auth_state == "ok" and state.bili_logged_in == true)
    local needs_vip = type(req_entry) == "table" and req_entry.needs_vip == true
    local needs_login = type(req_entry) == "table" and req_entry.needs_login == true
    local req_qn_num = tonumber(type(req_entry) == "table" and req_entry.qn or res.requested_qn) or 0
    local reason = "服务端未返回该档位"
    if not verified then
        if needs_vip or needs_login or req_qn_num >= 80 then
            reason = "登录态未生效"
        end
    elseif state.bili_vip ~= true and (needs_vip or req_qn_num >= 112) then
        reason = "当前账号非大会员"
    end
    show_toast("info", "清晰度已回落",
        "未能获取 " .. req_lbl .. "（" .. reason .. "），已切至 "
            .. tostring(res.quality_label or res.qn),
        nil, 3.6)
    msg.warn(string.format(
        "[bili] 清晰度回落 req=%s(%s) actual=%s reason=%s auth_state=%s logged_in=%s vip=%s",
        tostring(res.requested_qn), tostring(req_lbl), tostring(res.qn), reason,
        tostring(state.bili_auth_state), tostring(state.bili_logged_in), tostring(state.bili_vip)))
end

local function web_quality_menu()
    local qs = state.web_qualities or {}
    if #qs == 0 then
        -- 直播/番剧清晰度只来自直连 API，yt-dlp probe 不适用
        if (state.is_live or state.bili_is_bangumi) and state.web_site == "bilibili" then
            show_toast("info", "清晰度", "尚未获取到可选清晰度")
            return
        end
        -- 还没探测到：先探测再弹菜单
        if state.web_url then
            web_probe(state.web_url, function(ok)
                if ok then web_quality_menu() end
            end)
        else
            show_toast("info", "清晰度", "尚未解析到可选清晰度")
        end
        return
    end
    local nodes = {}
    for _, q in ipairs(qs) do
        local spec = (q.qn ~= nil or (q.format_id ~= nil and q.format_id ~= ""))
            and {
                format_id = q.format_id,
                height = q.height,
                qn = q.qn,
                dr = q.dr,
                label = q.label,
            }
            or (q.qn or q.height)
        local suffix = ""
        if q.needs_vip then
            suffix = "（需大会员）"
        elseif q.needs_login then
            suffix = "（需登录）"
        end
        local is_checked = false
        if state.web_quality ~= nil then
            is_checked = quality_match(state.web_quality, q)
        elseif state.web_site == "bilibili" then
            -- 默认选中列表里第一条可用流
            local first_avail = nil
            for _, cand in ipairs(qs) do
                if cand.available ~= false then
                    first_avail = cand
                    break
                end
            end
            is_checked = (first_avail ~= nil and q == first_avail) or (first_avail == nil and q == qs[1])
        else
            is_checked = (q == qs[1])
        end
        nodes[#nodes + 1] = {
            type = "item",
            label = tostring(q.label or "") .. suffix,
            icon = "sparkles",
            checked = is_checked,
            action = function()
                if state.web_site == "bilibili" and q.available == false then
                    if not state.bili_logged_in then
                        state.pending_web_quality = spec
                        local q_label = tostring(q.label or "")
                        if state.bili_auth_state == "invalid" then
                            show_toast("pin", "清晰度受限",
                                "B 站登录态已失效，请重新登录后解锁 " .. q_label, nil, 2.8)
                        else
                            show_toast("pin", "清晰度受限",
                                string.format("需要登录 B 站%s账号解锁",
                                    q.needs_vip and "大会员" or ""), nil, 2.8)
                        end
                        bili_login()
                    elseif q.needs_vip and state.bili_auth_state == "ok" and not state.bili_vip then
                        show_toast("info", "清晰度受限",
                            "当前账号未开通 B 站大会员，无法切换 " .. tostring(q.label or ""),
                            nil, 2.8)
                    else
                        web_set_quality(spec)
                    end
                else
                    web_set_quality(spec)
                end
            end,
        }
    end
    nodes[#nodes + 1] = { type = "sep" }
    nodes[#nodes + 1] = {
        type = "item", label = "最佳（自动最高）", icon = "check",
        checked = (state.web_quality == nil),
        action = function() web_set_quality(nil) end,
    }
    open_web_menu(nodes, "清晰度")
end

local function web_chapters_menu()
    local ch = state.web_chapters
    if not ch then
        local list = mp.get_property_native("chapter-list") or {}
        if #list > 0 then
            ch = {}
            for _, c in ipairs(list) do
                ch[#ch + 1] = { time = c.time, title = c.title }
            end
        end
    end
    if not ch then
        show_toast("info", "章节", "该视频没有章节信息")
        return
    end
    local nodes = {}
    for i, c in ipairs(ch) do
        nodes[#nodes + 1] = {
            type = "item",
            label = string.format("%02d  %s", i, tostring(c.title or "")),
            icon = "chapters",
            action = function()
                local t = tonumber(c and c.time)
                if not t then
                    return
                end
                pcall(mp.commandv, "seek", tostring(t), "absolute")
            end,
        }
    end
    open_web_menu(nodes, "章节")
end

local function danmaku_site_ok()
    return state.web_site == "bilibili" and state.is_live ~= true
end

--- 弹幕：拉 XML → 转 ASS → 挂成字幕轨（原生 libass 渲染）
local function danmaku_enable(cb)
    if not danmaku then
        if cb then cb(false) end
        return
    end
    if not danmaku_site_ok() then
        show_toast("info", "弹幕", "仅哔哩哔哩点播视频支持弹幕")
        if cb then cb(false) end
        return
    end
    if state.danmaku_loading then
        if cb then cb(false) end
        return
    end
    local tok = web_token

    local function fetch_and_apply(cid)
        if tok ~= web_token then
            if cb then cb(false) end
            return
        end
        danmaku.fetch(cid, function(xml, err)
            if tok ~= web_token then
                if cb then cb(false) end
                return
            end
            if not xml then
                state.danmaku_loading = false
                show_toast("info", "弹幕", "拉取失败：" .. tostring(err))
                if cb then cb(false) end
                return
            end
            -- fetch 现返回已解析 items 表；parse_xml 对 table 原样透传，兼容 XML 字符串
            local items = danmaku.parse_xml(xml)
            -- 必须是全新副本：之前直接引用 danmaku.DEFAULT，改一个字就会污染模块默认值
            state.danmaku_opts = state.danmaku_opts or (danmaku.defaults and danmaku.defaults() or {})
            state.danmaku_opts.enabled = true
            -- VSync OSD 弹幕与独立 CC 字幕各自独立渲染，互不抢占 sid
            if danmaku.set_cid then danmaku.set_cid(cid) end
            danmaku.apply(items, state.danmaku_opts, function(ok)
                if tok ~= web_token then
                    if cb then cb(false) end
                    return
                end
                state.danmaku_loading = false
                state.danmaku_on = (ok == true)
                if state.danmaku_on then
                    show_toast("sparkles", "弹幕", string.format("%d 条已加载", #items))
                else
                    show_toast("info", "弹幕", "弹幕加载失败")
                end
                if cb then cb(state.danmaku_on) end
            end)
        end, {
            aid = state.web_meta and state.web_meta.aid,
            duration = mp.get_property_number("duration")
                or (state.web_meta and state.web_meta.duration),
            cookie = bili_auth and bili_auth.cookie_header and bili_auth.cookie_header() or nil,
        })
    end

    local url = tostring(state.web_url or "")
    local page_num = tonumber(url:match("[?&]p=(%d+)")) or 1
    local bv = url:match("/video/([Bb][Vv][%w]+)")
    local av = url:match("/video/[aA][vV](%d+)") or url:match("[?&]aid=(%d+)")
    local cid = nil
    if type(state.bili_pages) == "table" then
        for _, pg in ipairs(state.bili_pages) do
            if pg.page == page_num and pg.cid then
                cid = pg.cid
                break
            end
        end
    end
    if not cid and page_num <= 1 then
        cid = state.web_meta and (state.web_meta.cid or (state.web_meta.extra and state.web_meta.extra.cid))
    end

    if cid then
        state.danmaku_loading = true
        fetch_and_apply(cid)
        return
    end
    if not bv and not av then
        if cid then
            state.danmaku_loading = true
            fetch_and_apply(cid)
            return
        end
        show_toast("info", "弹幕", "拿不到 cid（非哔哩哔哩视频？）")
        if cb then cb(false) end
        return
    end

    -- bilibili: BV / av + 分P → cid（公开接口，--noproxy 直连）
    local view_url
    if bv then
        bv = "BV" .. bv:sub(3)
        view_url = "https://api.bilibili.com/x/web-interface/view?bvid=" .. bv
    else
        view_url = "https://api.bilibili.com/x/web-interface/view?aid=" .. tostring(av)
    end
    state.danmaku_loading = true
    local call_ok, handle = pcall(mp.command_native_async, {
        name = "subprocess", playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = { "curl", "-s", "--compressed", "--max-time", "10",
                 "--noproxy", "*",
                 "-A", boot.WEB_CHROME_UA,
                 "-H", "Referer: https://www.bilibili.com/",
                 view_url },
    }, function(ok, res)
        if tok ~= web_token then
            if cb then cb(false) end
            return
        end
        local body = (ok and type(res) == "table") and tostring(res.stdout or "") or ""
        local data = utils.parse_json(body or "")
        local d = data and data.data
        local c = d and d.cid
        if c and page_num > 1 and type(d.pages) == "table" then
            local pg = d.pages[page_num]
            if type(pg) == "table" and pg.cid then
                c = pg.cid
            end
        end
        if c then
            state.web_meta = state.web_meta or {}
            state.web_meta.cid = c
            fetch_and_apply(c)
        else
            state.danmaku_loading = false
            show_toast("info", "弹幕", "拿不到 cid（非哔哩哔哩视频？）")
            if cb then cb(false) end
        end
    end)
    if not call_ok or handle == nil then
        state.danmaku_loading = false
        if cb then cb(false) end
    end
end

local function danmaku_toggle()
    if not danmaku_site_ok() then
        show_toast("info", "弹幕", "仅哔哩哔哩点播视频支持弹幕")
        return
    end
    if state.danmaku_loading then
        return
    end
    if state.danmaku_on then
        if danmaku then danmaku.disable() end
        state.danmaku_on = false
        show_toast("info", "弹幕", "已关闭")
    else
        danmaku_enable()
    end
end

local function danmaku_settings_menu()
    local o = state.danmaku_opts
    if not o then
        -- 同上：拿副本，不要引用 danmaku.DEFAULT
        if danmaku then o = danmaku.defaults and danmaku.defaults() or nil end
        state.danmaku_opts = o
    end
    if not o then
        return
    end
    local function cancel_pending_apply()
        if danmaku_apply_timer then
            pcall(function() danmaku_apply_timer:kill() end)
            danmaku_apply_timer = nil
        end
    end
    local function default_for(key, fallback)
        local d = danmaku and danmaku.defaults and danmaku.defaults() or nil
        local v = d and tonumber(d[key]) or nil
        if v == nil then v = fallback end
        return v
    end
    local function quantize(v, lo, hi, step)
        v = tonumber(v)
        if not v or v ~= v then v = lo end
        if step and step > 0 then
            -- +1e-9: 抵消 0.95/0.1 = 9.499999999999998 这类二进制浮点误差
            v = math.floor(v / step + 0.5 + 1e-9) * step
            v = tonumber(string.format("%.6f", v)) or v
        end
        if v < lo then v = lo elseif v > hi then v = hi end
        return v
    end
    --- 每个滑块闭包始终读写 state.danmaku_opts：reset 会换上一份新副本，不能缓存旧表。
    local function slider_def(key, label, desc, lo, hi, step, fmt)
        local sl = { id = key, label = label, desc = desc, min = lo, max = hi, step = step }
        sl.get = function()
            local cur = state.danmaku_opts
            local v = type(cur) == "table" and tonumber(cur[key]) or nil
            if v == nil then v = default_for(key, lo) end
            return v
        end
        sl.set = function(v)
            local cur = state.danmaku_opts
            if type(cur) ~= "table" then
                cur = (danmaku and danmaku.defaults and danmaku.defaults()) or {}
                state.danmaku_opts = cur
            end
            local nv = quantize(v, lo, hi, step)
            cur[key] = nv
            -- 连拖防抖：0.12s 内的多次调整合并成一次 libass 重建；不逐次弹 toast。
            cancel_pending_apply()
            if state.danmaku_on and danmaku then
                danmaku_apply_timer = mp.add_timeout(0.12, function()
                    danmaku_apply_timer = nil
                    local latest = state.danmaku_opts
                    if state.danmaku_on and danmaku and type(latest) == "table" then
                        danmaku.apply(nil, latest)
                    end
                end)
            end
            dirty = true
        end
        sl.format = fmt
        return sl
    end
    local sliders = {
        slider_def("font_scale", "字号大小", "调整弹幕文字大小，默认 1.00×，可调范围 0.5×–2.5×。",
            0.5, 2.5, 0.1, function(v) return string.format("%.2f×", tonumber(v) or 1.0) end),
        slider_def("opacity", "不透明度", "调整弹幕整体不透明度，默认 85%，可调范围 20%–100%。",
            0.2, 1.0, 0.05, function(v) return string.format("%d%%", math.floor((tonumber(v) or 0.85) * 100 + 0.5)) end),
        slider_def("speed", "滚动速度", "桌面端标准滚动基准（12秒跨屏），数值越大越快",
            0.5, 2.0, 0.1, function(v) return string.format("%.1fx", tonumber(v) or 1.0) end),
        slider_def("density", "同屏密度", "桌面端多轨密度（默认 1.6 高密度，可向左调低减少同屏条数）",
            0.3, 1.6, 0.1, function(v) return string.format("%.1f", tonumber(v) or 1.6) end),
    }
    local function reset_settings()
        cancel_pending_apply()
        -- 恢复默认要换成新副本：不能直接引用 danmaku.DEFAULT，否则后续修改会污染模块默认值
        state.danmaku_opts = (danmaku and danmaku.defaults and danmaku.defaults()) or {}
        o = state.danmaku_opts
        if state.danmaku_on and danmaku then danmaku.apply(nil, state.danmaku_opts) end
        show_toast("reset", "弹幕设置", "已恢复默认")
        dirty = true
        wake_anim_loop()
    end
    present_web_panel({
        kind = "danmaku",
        title = "弹幕设置",
        icon = "danmaku_settings",
        sliders = sliders,
        reset = reset_settings,
    })
end

--- CC 字幕（网站字幕）：关闭
local function web_cc_disable()
    state.web_cc_active = false
    state.web_cc_label = nil
    state.web_cc_cues = nil
    state.web_cc_srt = nil
    if web_subtitles and web_subtitles.unmount then
        pcall(web_subtitles.unmount)
    end
    dirty = true
end

--- CC 字幕（网站字幕）：加载所选字幕轨
local function web_cc_select(track)
    if type(track) ~= "table" then
        return
    end
    if not web_subtitles or type(web_subtitles.load_track) ~= "function" then
        show_toast("info", "CC 字幕", "字幕模块未加载")
        return
    end
    local tok = web_token
    show_toast("subtitles", "CC 字幕", "正在加载 CC 字幕…")
    local proxy_url = nil
    if state.web_site == "youtube" then
        local up = upstream_proxy()
        proxy_url = up and ("http://" .. up) or nil
        if not proxy_url and relay_port then
            proxy_url = "http://127.0.0.1:" .. tostring(relay_port)
        end
    end
    local ytdlp_proxy = proxy_url
    web_subtitles.load_track(track, { url = state.web_url, proxy_url = ytdlp_proxy }, function(res, err)
        if tok ~= web_token then
            return
        end
        if not res or not res.srt_path then
            show_toast("info", "CC 字幕", "字幕加载失败：" .. tostring(err or "unknown"))
            return
        end
        state.web_cc_active = true
        state.web_cc_label = track.label
        state.web_cc_cues = res.cues
        state.web_cc_srt = res.srt_path
        if type(web_subtitles.mount_standalone) == "function" then
            pcall(web_subtitles.mount_standalone, res.srt_path, track.label)
        end
        show_toast("sparkles", "CC 字幕",
            string.format("CC 字幕已加载: %s（%d 条）", tostring(track.label or ""), #(res.cues or {})))
        dirty = true
    end)
end

--- CC 字幕（网站字幕）：菜单
local function web_cc_menu()
    if not state.web_caps or state.web_caps.cc ~= true then
        show_toast("info", "CC 字幕", "当前媒体不支持网站 CC 字幕")
        return
    end
    local function show_menu(tracks, need_login)
        tracks = type(tracks) == "table" and tracks or {}
        local nodes = {}
        nodes[#nodes + 1] = {
            type = "item", label = "关闭 CC 字幕", icon = "reset",
            checked = (state.web_cc_active ~= true),
            action = function() web_cc_disable() end,
        }
        if need_login == true then
            nodes[#nodes + 1] = {
                type = "item", label = "登录哔哩哔哩解锁 CC 字幕", icon = "account",
                action = function() bili_login() end,
            }
        end
        for _, t in ipairs(tracks) do
            if type(t) == "table" then
                local label = tostring(t.label or t.lang or "字幕") .. ((t.auto == true) and "（自动）" or "")
                nodes[#nodes + 1] = {
                    type = "item", label = label, icon = "subtitles",
                    checked = (state.web_cc_active == true and state.web_cc_label == t.label),
                    action = function()
                        if t.needs_login then
                            bili_login()
                        else
                            web_cc_select(t)
                        end
                    end,
                }
            end
        end
        open_web_menu(nodes, "CC 字幕")
    end

    if state.web_site == "youtube" then
        local tracks = state.web_cc_tracks
        if type(tracks) ~= "table" and state.web_meta and web_subtitles
            and type(web_subtitles.discover_youtube) == "function" then
            local ok, res = pcall(web_subtitles.discover_youtube, state.web_meta)
            if ok and type(res) == "table" then
                tracks = res.tracks
                state.web_cc_tracks = tracks
            end
        end
        tracks = tracks or {}
        if #tracks == 0 then
            show_toast("info", "CC 字幕", "该视频无可用 CC 字幕")
            return
        end
        show_menu(tracks, false)
        return
    end

    if state.web_site == "bilibili" then
        if type(state.web_cc_tracks) == "table" then
            show_menu(state.web_cc_tracks, state.web_cc_need_login)
            return
        end
        if not web_subtitles or type(web_subtitles.discover_bilibili) ~= "function" then
            show_toast("info", "CC 字幕", "字幕模块未加载")
            return
        end
        local url = tostring(state.web_url or "")
        local id = nil
        if state.web_meta then
            if type(state.web_meta.bvid) == "string" and state.web_meta.bvid ~= "" then
                id = state.web_meta.bvid
            elseif state.web_meta.aid then
                id = "av" .. tostring(state.web_meta.aid)
            end
        end
        if not id then
            id = url:match("/video/([Bb][Vv][%w]+)") or url:match("/video/([Aa][Vv]%d+)")
        end
        if id and id:match("^[Aa][Vv]") then
            id = "av" .. id:sub(3)
        end
        if not id then
            local digits = url:match("/video/(%d+)")
            if digits then id = "av" .. digits end
        end
        if not id then
            show_toast("info", "CC 字幕", "无法识别哔哩哔哩视频 ID")
            return
        end
        local page_num = tonumber(url:match("[?&]p=(%d+)")) or 1
        local cid = state.web_meta and state.web_meta.cid or nil
        local cookie_header = bili_auth and bili_auth.cookie_header and bili_auth.cookie_header() or nil
        local tok = web_token
        show_toast("subtitles", "CC 字幕", "正在获取字幕列表…")
        web_subtitles.discover_bilibili(id, cid, page_num, cookie_header, function(res, err)
            if tok ~= web_token then
                return
            end
            if not res then
                show_toast("info", "CC 字幕", "字幕列表获取失败：" .. tostring(err or "unknown"))
                return
            end
            state.web_cc_tracks = res.tracks or {}
            state.web_cc_need_login = (res.need_login == true)
            if res.cid then
                state.web_meta = state.web_meta or {}
                state.web_meta.cid = res.cid
            end
            show_menu(state.web_cc_tracks, state.web_cc_need_login)
        end)
        return
    end

    show_toast("info", "CC 字幕", "当前媒体不支持网站 CC 字幕")
end

local function invalidate_bili_caches()
    if bili_vod and type(bili_vod.invalidate_cache) == "function" then
        pcall(bili_vod.invalidate_cache)
    end
    if bili_pgc and type(bili_pgc.invalidate_cache) == "function" then
        pcall(bili_pgc.invalidate_cache)
    end
end

--- 退出哔哩哔哩登录态并清理缓存
local function bili_logout()
    if not bili_auth then
        return
    end
    if type(bili_auth.logout) == "function" then
        bili_auth.logout()
    elseif type(bili_auth.clear) == "function" then
        bili_auth.clear()
    end
    invalidate_bili_caches()
    state.web_cc_tracks = nil
    state.web_cc_need_login = false
    state.pending_web_quality = nil
    refresh_bili_login()
    dirty = true
    show_toast("info", "哔哩哔哩", "已退出登录")
end

--- 登录（扫码弹窗 + 手动粘贴 Cookie 兜底 + DPAPI 落盘）
bili_login = function()
    if not bili_auth then
        return
    end
    if type(bili_auth.is_logging_in) == "function" and bili_auth.is_logging_in() then
        show_toast("info", "登录哔哩哔哩", "登录窗口已打开，请在弹窗内完成扫码或粘贴")
        return
    end
    show_toast("pin", "登录哔哩哔哩", "正在打开扫码登录窗口…")
    bili_auth.login(function(ok, info)
        if ok then
            invalidate_bili_caches()
            state.web_cc_tracks = nil
            state.web_cc_need_login = false
            bili_auth.verify(function(logged, uname, acct, verr)
                refresh_bili_login()
                if logged then
                    local vip_txt = (type(acct) == "table" and acct.vip_label)
                        and (" · " .. tostring(acct.vip_label)) or ""
                    msg.info(string.format("[bili] 登录成功 mode=%s uname=%s vip=%s",
                        tostring(info and info.mode or "?"),
                        tostring(uname or ""),
                        tostring(type(acct) == "table" and acct.vip == true)))
                    local playing_bili_web = state.web_url and state.web_site == "bilibili"
                        and state.is_live ~= true
                    if playing_bili_web and state.pending_web_quality ~= nil then
                        -- 兑现登录前点击的大会员清晰度，登录成功后自动切到目标画质
                        state.web_quality = state.pending_web_quality
                        state.pending_web_quality = nil
                        web_keep_quality = true
                        web_keep_bili_pages = true
                        web_reopen_danmaku = (state.danmaku_on == true)
                        state._web_rt.reload_current(state.web_url)
                        show_toast("check", "登录成功",
                            (uname and uname ~= "") and ("账号：" .. uname .. vip_txt) or "已保存登录态")
                    else
                        state.pending_web_quality = nil
                        show_toast("check", "登录成功",
                            (uname and uname ~= "") and ("账号：" .. uname .. vip_txt) or "已保存登录态")
                        if state.web_url and state.web_site == "bilibili" then
                            -- 立即用新登录态重载当前视频/番剧/直播，解锁更高清晰度与完整版
                            if state.is_live == true then
                                web_keep_quality = false
                                state._web_rt.reload_current(state.web_url)
                            else
                                web_keep_bili_pages = true
                                web_keep_quality = false
                                web_reopen_danmaku = (state.danmaku_on == true)
                                state._web_rt.reload_current(state.web_url)
                            end
                        end
                    end
                else
                    state.pending_web_quality = nil
                    refresh_bili_login()
                    local reason_txt = tostring(verr or "未登录或已过期")
                    msg.warn("[bili] 登录后校验未通过 reason=" .. reason_txt)
                    local detail = (verr == "curl-failed" or verr == "parse-failed")
                        and ("Cookie 已保存，但请求 B 站接口失败（" .. reason_txt .. "），请检查网络")
                        or ("Cookie 已保存，但 B 站登录态校验未通过（" .. reason_txt .. "），请确认未过期")
                    show_toast("info", "Cookie 校验未通过", detail)
                end
                dirty = true
            end)
        else
            local r = tostring(info and info.reason or "")
            if r == "already-open" then
                show_toast("info", "登录哔哩哔哩", "登录窗口已打开，请在弹窗内完成扫码或粘贴")
            elseif r ~= "cancelled" then
                msg.warn("[bili] 登录未完成 reason=" .. r)
                show_toast("info", "登录未完成", r)
            else
                state.pending_web_quality = nil
            end
        end
    end)
end

--- 底栏账号图标入口：未登录直接弹窗，已登录显示账号管理菜单
local function bili_account_menu()
    if not bili_auth then
        return
    end
    refresh_bili_login()
    if state.bili_auth_state == "invalid" then
        show_toast("pin", "登录已失效",
            "B 站登录态已失效，请重新扫码或粘贴 Cookie 登录", nil, 2.8)
        bili_login()
        return
    end
    if not state.bili_logged_in then
        bili_login()
        return
    end
    local uname = state.bili_uname
    local vip_tag = state.bili_vip_label
    local title_txt = (uname and uname ~= "")
        and ("账号：" .. uname .. (vip_tag and (" · " .. vip_tag) or ""))
        or "已登录哔哩哔哩（点击下方刷新状态）"
    local nodes = {
        { type = "item", label = title_txt, icon = "account", disabled = true },
        { type = "sep" },
        {
            type = "item", label = "刷新登录状态", icon = "reset",
            action = function()
                show_toast("info", "哔哩哔哩", "正在校验登录状态…")
                bili_auth.verify(function(logged, u, acct, verr)
                    refresh_bili_login()
                    if logged then
                        local vt = (type(acct) == "table" and acct.vip_label) and (" · " .. tostring(acct.vip_label)) or ""
                        show_toast("check", "登录有效", (u and u ~= "") and (u .. vt) or "登录态正常")
                    else
                        if state.bili_auth_state == "invalid" then
                            invalidate_bili_caches()
                            refresh_bili_login()
                            show_toast("info", "登录已失效", "请重新扫码或粘贴 Cookie 登录")
                        else
                            show_toast("info", "登录校验失败",
                                "网络异常或接口暂不可用，请稍后重试")
                        end
                    end
                    dirty = true
                end)
            end,
        },
        {
            type = "item", label = "切换账号 / 重新登录", icon = "account",
            action = function() bili_login() end,
        },
        { type = "sep" },
        {
            type = "item", label = "退出登录", icon = "stop", danger = true,
            action = function() bili_logout() end,
        },
    }
    open_web_menu(nodes, "哔哩哔哩账号")
    if not uname or uname == "" then
        bili_auth.verify(function(logged, u, acct, verr)
            refresh_bili_login()
            if not logged and state.bili_auth_state == "invalid" then
                invalidate_bili_caches()
                refresh_bili_login()
            end
            dirty = true
        end)
    end
end

local function open_menu(x, y)
    state.web_panel = nil
    state.web_panel_ui = nil
    touch_activity()
    state.menu_x = x or state.mx
    state.menu_y = y or state.my
    state.menu_mode = "mpv"
    state.menu_path = {}
    state.menu_scroll = {}
    state.menu_tree = mpv_menu.build_tree(state, actions, ctx)
    state.menu_open = true
    anim:snap("menu_alpha", 0.0)
    anim:set("menu_alpha", 1.0)
    dirty = true
end

local function open_custom_menu(tree, x, y)
    if type(tree) ~= "table" or #tree == 0 then return end
    state.web_panel = nil
    state.web_panel_ui = nil
    touch_activity()
    state.menu_x = x or state.mx
    state.menu_y = y or state.my
    state.menu_mode = "custom"
    state.menu_path = {}
    state.menu_scroll = {}
    state.menu_tree = tree
    state.menu_open = true
    anim:snap("menu_alpha", 0.0)
    anim:set("menu_alpha", 1.0)
    dirty = true
end

local function utf8_pop(s)
    if type(s) ~= "string" or #s == 0 then return "" end
    local i = #s
    while i > 1 and s:byte(i) >= 0x80 and s:byte(i) <= 0xBF do
        i = i - 1
    end
    return s:sub(1, i - 1)
end

boot.search_keys_bound = false
set_pl_search_active = function(active)
    local want = (active == true)
    if state.pl_search_active == want and boot.search_keys_bound == want then
        return
    end
    state.pl_search_active = want
    if want then
        if not boot.search_keys_bound then
            boot.search_keys_bound = true
            mp.add_forced_key_binding("ANY_UNICODE", "lg-pl-search-char", function(_, text)
                if type(text) == "string" and text ~= "" and text:byte(1) >= 32 then
                    state.pl_search_query = (state.pl_search_query or "") .. text
                    state.drawer_scroll = 0
                    dirty = true
                    wake_anim_loop()
                end
            end, { repeatable = true })
            mp.add_forced_key_binding("BS", "lg-pl-search-bs", function()
                state.pl_search_query = utf8_pop(state.pl_search_query or "")
                state.drawer_scroll = 0
                dirty = true
                wake_anim_loop()
            end, { repeatable = true })
            mp.add_forced_key_binding("ENTER", "lg-pl-search-enter", function()
                set_pl_search_active(false)
            end)
            mp.add_forced_key_binding("ESC", "lg-pl-search-esc", function()
                if (state.pl_search_query or "") ~= "" then
                    state.pl_search_query = ""
                    state.drawer_scroll = 0
                else
                    set_pl_search_active(false)
                end
                dirty = true
                wake_anim_loop()
            end)
            mp.add_forced_key_binding("Ctrl+v", "lg-pl-search-paste", function()
                local clip = mp.get_property("clipboard/text") or ""
                clip = clip:gsub("[\r\n]", " ")
                if clip ~= "" then
                    state.pl_search_query = (state.pl_search_query or "") .. clip
                    state.drawer_scroll = 0
                    dirty = true
                    wake_anim_loop()
                end
            end)
        end
    else
        if boot.search_keys_bound then
            boot.search_keys_bound = false
            pcall(mp.remove_key_binding, "lg-pl-search-char")
            pcall(mp.remove_key_binding, "lg-pl-search-bs")
            pcall(mp.remove_key_binding, "lg-pl-search-enter")
            pcall(mp.remove_key_binding, "lg-pl-search-esc")
            pcall(mp.remove_key_binding, "lg-pl-search-paste")
        end
    end
    dirty = true
    wake_anim_loop()
end

boot.pl_keys_bound = false
sync_playlist_keys = function()
    local want = (state.drawer_open == true and state.drawer_tab == "playlist")
    if want == boot.pl_keys_bound then return end
    boot.pl_keys_bound = want
    if want then
        mp.add_forced_key_binding("DEL", "lg-pl-del", function()
            if pm then pm:remove_selected() end
        end)
        mp.add_forced_key_binding("Ctrl+f", "lg-pl-find", function()
            set_pl_search_active(not state.pl_search_active)
        end)
        mp.add_forced_key_binding("Ctrl+a", "lg-pl-selall", function()
            if state.pl_search_active then return end
            if pm then pm:select_all() end
            dirty = true
        end)
    else
        pcall(mp.remove_key_binding, "lg-pl-del")
        pcall(mp.remove_key_binding, "lg-pl-find")
        pcall(mp.remove_key_binding, "lg-pl-selall")
    end
end

local function close_shortcut_manager()
    if not state.shortcut_manager_open then
        return false
    end
    state.shortcut_manager_open = false
    if keybind and type(keybind.end_capture) == "function" then
        pcall(keybind.end_capture, keybind)
    end
    dirty = true
    wake_anim_loop()
    return true
end

--- 关闭在线播放模态面板（清晰度 / 章节 / CC / 账号 / 弹幕设置）：清状态、结束面板内拖动、请求重绘。
local function close_web_panel()
    if state.web_panel == nil then
        state.web_panel_ui = nil
        return false
    end
    state.web_panel = nil
    state.web_panel_ui = nil
    local wdr = state.active_drag_region
    if type(wdr) == "table" and type(wdr.id) == "string" and wdr.id:sub(1, 13) == "lg_web_panel_" then
        state.active_drag_region = nil
        state.drag_target = nil
    end
    dirty = true
    wake_anim_loop()
    request_redraw()
    return true
end

local function open_shortcut_manager()
    state.web_panel = nil
    state.web_panel_ui = nil
    local wdr = state.active_drag_region
    if type(wdr) == "table" and type(wdr.id) == "string" and wdr.id:sub(1, 13) == "lg_web_panel_" then
        state.active_drag_region = nil
        state.drag_target = nil
    end
    if state.pl_search_active then
        set_pl_search_active(false)
    end
    state.menu_open = false
    state.menu_tree = nil
    state.menu_path = {}
    state.menu_scroll = {}
    state.drawer_open = false
    if state.tooltip then
        state.tooltip.id = nil
    end
    sync_playlist_keys()
    if keybind and type(keybind.end_capture) == "function" then
        pcall(keybind.end_capture, keybind)
    end
    state.shortcut_manager_open = true
    touch_activity()
    dirty = true
    wake_anim_loop()
    return true
end

ctx = {
    icons                = icons,
    theme                = theme,
    thumbnails           = thumbnails,
    dialogs              = sfx_dialogs,
    audio                = audio,
    audio_shutdown       = audio_shutdown,
    pm                   = pm,
    mpv_menu             = mpv_menu,
    toggle_drawer        = toggle_drawer,
    open_menu            = open_menu,
    open_custom_menu     = open_custom_menu,
    set_pl_search_active = set_pl_search_active,
    sync_playlist_keys   = sync_playlist_keys,
    show_toast           = show_toast,
    -- 网页直连适配
    web_open             = web_open,
    web_quality_menu     = web_quality_menu,
    web_chapters_menu    = web_chapters_menu,
    web_cc_menu          = web_cc_menu,
    web_select_page      = web_select_page,
    danmaku_toggle       = danmaku_toggle,
    danmaku_settings     = danmaku_settings_menu,
    bili_login           = bili_login,
    bili_logout          = bili_logout,
    bili_account_menu    = bili_account_menu,
    web_caps             = function() return boot.WEB_CAP end,
    sfx_toggle           = toggle_sfx_theme,
    set_sfx_volume       = set_sfx_volume,
    request_redraw       = request_redraw,
    open_shortcut_manager  = open_shortcut_manager,
    close_shortcut_manager = close_shortcut_manager,
    close_web_panel      = close_web_panel,
}

if keybindings_mod and type(keybindings_mod.new) == "function" then
    local ok_kb, inst = pcall(keybindings_mod.new, state)
    if ok_kb and inst then
        keybind = inst
        ctx.keybindings = keybind
    else
        msg.warn("[keys] init failed: " .. tostring(inst))
    end
end

thumbnails.init(function()
    dirty = true
end)

-- ------------------------------------------------------------------------------
-- Idle Fluid Aurora Backdrop Management
-- ------------------------------------------------------------------------------

local function is_aurora_path(p)
    return type(p) == "string" and p:find("^av://lavfi:color=c=black:s=64x36") ~= nil
end

-- Audio-only stage frames: pure audio has no video track, so an OSD-only
-- window cannot invoke the OUTPUT aurora shader and the Liquid Glass panels
-- would sit on flat black. Drive the stage with a tiny audio-synchronous
-- showwaves graph whose pixels are hidden by u_idle=1; the [ao] half stays a
-- plain asplit passthrough. Audio visualisation swaps this for showspectrum.
boot.AUDIO_STAGE_VIZ = "showwaves=s=64x36:r=30:mode=cline:colors=black[vo]"
local function audio_stage_graph_for(aid)
    return string.format("[aid%s]asplit[ao][lgbg];[lgbg]%s", tostring(aid), boot.AUDIO_STAGE_VIZ)
end

local function is_audio_stage_graph(cur)
    return type(cur) == "string"
        and cur:find(boot.AUDIO_STAGE_VIZ, 1, true) ~= nil
        and cur:find("[lgbg]", 1, true) ~= nil
end

local function selected_stage_aid()
    local tracks = state.audio_tracks or {}
    for i = 1, #tracks do
        if tracks[i].selected then return tracks[i].id end
    end
    local aid = mp.get_property("aid")
    if aid and aid ~= "" and aid ~= "no" and aid ~= "auto" then return aid end
    return tracks[1] and tracks[1].id or nil
end

local function sync_audio_stage_bg()
    local cur = mp.get_property("lavfi-complex") or ""
    local ours = is_audio_stage_graph(cur)
    local want = state.has_media == true and state.idle ~= true
        and state.is_audio_only == true and state.audio_viz ~= true
        and state.web_pending ~= true
    if not want then
        if ours then pcall(mp.set_property, "lavfi-complex", "") end
        return
    end
    -- Respect any foreign graph (visualizer or user supplied) once present.
    if cur ~= "" and not ours then return end
    local aid = selected_stage_aid()
    if aid == nil then return end
    local graph = audio_stage_graph_for(aid)
    if cur ~= graph then
        if pcall(mp.set_property, "lavfi-complex", graph) then dirty = true end
    end
end

local function clear_audio_stage_bg()
    local cur = mp.get_property("lavfi-complex") or ""
    if is_audio_stage_graph(cur) then
        pcall(mp.set_property, "lavfi-complex", "")
    end
end

local function enter_idle_aurora()
    if state.web_pending then
        return          -- 网页链接正在解析，别抢画面
    end
    if idle_loading then return end
    boot.startup_media_seen = false
    local cur = mp.get_property("path")
    apply_window_title(true)
    if is_aurora_path(cur) then
        state.idle = true
        state.has_media = false
        sync_audio_stage_bg()
        mp.set_property_bool("keepaspect", false)
        anim:set("welcome_alpha", 1.0)
        audio_sync_context()
        dirty = true
        return
    end
    idle_loading = true
    state.idle = true
    state.has_media = false
    state.is_audio_only = false
    state.audio_viz = false
    clear_audio_stage_bg()
    if state.drawer_open then
        state.last_drawer_tab = state.drawer_tab or state.last_drawer_tab or "playlist"
        state.drawer_open = false
        set_pl_search_active(false)
        sync_playlist_keys()
    end
    state.menu_open = false
    thumbnails.hide()
    mp.set_property_bool("keepaspect", false)
    mp.set_property_bool("loop-file", true)
    pcall(mp.set_property, "file-local-options/save-position-on-quit", "no")
    mp.commandv("loadfile", boot.IDLE_AURORA_URI, "replace")
    anim:set("welcome_alpha", 1.0)
    audio_sync_context()
    dirty = true
end

ctx.enter_idle_aurora = enter_idle_aurora

-- ------------------------------------------------------------------------------
-- Startup Loading Screen: readiness, scene detection & cross-layer fade
-- ------------------------------------------------------------------------------

--- 是否存在外部媒体目标（本地文件 / 网页流 / 播放列表条目）；极光虚拟源不算
boot.startup_has_external_media = function()
    if boot.startup_media_seen then
        return true
    end
    local p = mp.get_property("path")
    if type(p) == "string" and p ~= "" then
        return not is_aurora_path(p)
    end
    local pl = mp.get_property_native("playlist") or {}
    for i = 1, #pl do
        local fn = type(pl[i]) == "table" and pl[i].filename or nil
        if type(fn) == "string" and fn ~= "" and not is_aurora_path(fn) then
            return true
        end
    end
    return false
end

--- 媒体 / 极光首帧就绪信号（vo-configured / video-params / audio-out-params / file-loaded）
boot.mark_startup_media_ready = function(reason)
    if not state.startup_loading or state.startup_loading_fading then
        return
    end
    if state.startup_media_ready then
        return
    end
    local p = mp.get_property("path")
    local has_target = (type(p) == "string" and p ~= "")
        or (mp.get_property_bool("idle-active") == false)
    if not has_target then
        return
    end
    state.startup_media_ready = true
    dirty = true
    msg.verbose("[boot] startup media ready (" .. tostring(reason) .. ")")
end

--- 开始跨层丝滑淡出（幂等）：进度补满 1.0，加载层透明度弹簧回落 0
boot.begin_startup_fade = function()
    if not state.startup_loading or state.startup_loading_fading then
        return
    end
    state.startup_loading_fading = true
    anim:set("loading_progress", 1.0)
    anim:set("loading_alpha", 0.0)
    dirty = true
    wake_anim_loop()
end

--- 启动完成判定（就绪即淡出；空载等待 0.24s 防 1 帧闪烁；带安全超时兜底）
boot.check_startup_ready = function(now)
    if not state.startup_loading or state.startup_loading_fading then
        return
    end
    local elapsed = (tonumber(now) or mp.get_time()) - (state.startup_started or 0)
    if elapsed < 0 then
        elapsed = 0
    end
    if state.web_pending then
        if state.startup_label ~= "正在解析网络视频…" then
            state.startup_label = "正在解析网络视频…"
        end
        return
    end
    local idle_now = mp.get_property_bool("idle-active")
    local has_media = boot.startup_has_external_media()
        and ((idle_now == false) or boot.startup_media_seen)
    if state.startup_boot_stage >= 3 and state.startup_media_ready then
        if has_media then
            -- 直接播本地文件 / 网络视频：就绪立刻淡出，不等 0.24s
            boot.begin_startup_fade()
            return
        elseif elapsed >= 0.24 then
            boot.begin_startup_fade()
            return
        end
    end
    -- 安全超时兜底：绝不卡死在加载页
    local limit = has_media and 3.5 or 2.2
    if elapsed >= limit then
        if boot.ensure_boot_stage then
            boot.ensure_boot_stage(3)
        end
        boot.begin_startup_fade()
    end
end

local function strip_aurora_from_playlist()
    local pl = mp.get_property_native("playlist") or {}
    local has_real = false
    for i = 1, #pl do
        if not is_aurora_path(pl[i].filename) then
            has_real = true
            break
        end
    end
    if not has_real then return end
    for i = #pl, 1, -1 do
        if is_aurora_path(pl[i].filename) then
            mp.commandv("playlist-remove", i - 1)
        end
    end
end

-- ------------------------------------------------------------------------------
-- Property Observers -> State Sync
-- ------------------------------------------------------------------------------

local function sync_tracks()
    local list = mp.get_property_native("track-list") or {}
    local aud, sub = {}, {}
    local has_video = false
    local has_audio = false
    local vcodec, acodec = "", ""
    for _, t in ipairs(list) do
        if t.type == "video" then
            if not t.albumart then
                has_video = true
            end
            if t.selected then
                vcodec = t.codec or ""
            end
        elseif t.type == "audio" then
            has_audio = true
            if t.selected then
                acodec = t.codec or ""
            end
            aud[#aud + 1] = {
                id = t.id,
                title = t.title or "",
                lang = t.lang or "",
                codec = t.codec or "",
                selected = t.selected == true,
            }
        elseif t.type == "sub" then
            sub[#sub + 1] = {
                id = t.id,
                title = t.title or "",
                lang = t.lang or "",
                codec = t.codec or "",
                selected = t.selected == true,
                external = t.external == true,
            }
        end
    end
    state.audio_tracks = aud
    state.sub_tracks = sub
    state.video_codec = vcodec
    state.audio_codec = acodec
    state.is_audio_only = state.has_media and (not has_video) and has_audio
    local welcome_target = ((state.idle and not state.has_media)
        or (state.has_media and state.is_audio_only and not state.audio_viz)) and 1.0 or 0.0
    anim:set("welcome_alpha", welcome_target)
    audio_sync_context()
    sync_audio_stage_bg()
    dirty = true
end

local function sync_playlist()
    local raw = mp.get_property_native("playlist") or {}
    local filtered = {}
    local cur_pos = -1
    for i, item in ipairs(raw) do
        if not is_aurora_path(item.filename) then
            local title = item.title
            if not title or title == "" then
                title = (item.filename or ""):match("([^\\/]+)$") or item.filename or ""
            end
            filtered[#filtered + 1] = {
                index = i - 1, -- 0-based mpv playlist index
                filename = item.filename or "",
                title = title,
                current = item.current == true,
            }
            if item.current then
                cur_pos = #filtered
            end
        end
    end
    state.playlist = filtered
    state.playlist_count = #filtered
    state.playlist_pos = cur_pos
    if pm and state.has_media and not state.pl_autoload_busy and not state.pl_album_switching then
        pm:sync_from_mpv()
    end
    dirty = true
end

local function sync_hdr()
    local vp = mp.get_property_native("video-params")
    if type(vp) == "table" then
        state.video_w = vp.w or 0
        state.video_h = vp.h or 0
        local trc = tostring(vp.gamma or vp.transfer or ""):lower()
        local prim = tostring(vp.primaries or ""):lower()
        local cm = tostring(vp.colormatrix or ""):lower()
        if cm:find("dolby", 1, true) or vp["dovi-profile"] ~= nil then
            state.hdr_label = "Dolby Vision"
        elseif trc:find("pq") or trc:find("smpte2084") then
            state.hdr_label = "HDR10"
        elseif trc:find("hlg") then
            state.hdr_label = "HLG"
        elseif prim:find("bt.2020") then
            state.hdr_label = "HDR"
        else
            state.hdr_label = ""
        end
    else
        state.video_w = 0
        state.video_h = 0
        state.hdr_label = ""
    end
    dirty = true
end

local function refresh_dpi_scale()
    local d = mp.get_property_number("display-hidpi-scale")
    if d and d > 0 then
        state.dpi = d
    end
    state.scale = theme.calc_scale(state.w, state.h, state.dpi)
    dirty = true
    wake_anim_loop()
end

mp.observe_property("display-hidpi-scale", "number", function(_, v)
    if v and v > 0 then
        state.dpi = v
        state.scale = theme.calc_scale(state.w, state.h, state.dpi)
        dirty = true
        wake_anim_loop()
    end
end)

mp.observe_property("vo-configured", "bool", function(_, v)
    if v == true then
        boot.mark_startup_media_ready("vo-configured")
    end
end)

mp.observe_property("audio-out-params", "native", function(_, v)
    if type(v) == "table" and next(v) ~= nil then
        boot.mark_startup_media_ready("audio-out-params")
    end
end)

local function sync_video_rect()
    if state.idle or not state.has_media or (state.is_audio_only and not state.audio_viz) or state.stretch_mode then
        state.vid_x, state.vid_y, state.vid_w, state.vid_h = 0.0, 0.0, 1.0, 1.0
        return
    end
    local sw = tonumber(state.w) or 0
    local sh = tonumber(state.h) or 0
    if sw <= 0 or sh <= 0 then
        state.vid_x, state.vid_y, state.vid_w, state.vid_h = 0.0, 0.0, 1.0, 1.0
        return
    end
    local vop = mp.get_property_native("video-out-params")
    if type(vop) ~= "table" then
        vop = mp.get_property_native("video-params")
    end
    local vasp = vop and tonumber(vop.aspect) or 0
    if vasp <= 0 and vop and tonumber(vop.dw) and tonumber(vop.dh) and vop.dh > 0 then
        vasp = vop.dw / vop.dh
    end
    if vasp <= 0 and vop and tonumber(vop.w) and tonumber(vop.h) and vop.h > 0 then
        vasp = vop.w / vop.h
    end
    if vasp <= 0 then
        state.vid_x, state.vid_y, state.vid_w, state.vid_h = 0.0, 0.0, 1.0, 1.0
        return
    end
    local rot = math.floor((vop and tonumber(vop.rotate) or 0) + 0.5) % 180
    if rot == 90 or rot == -90 then
        vasp = 1.0 / vasp
    end
    local wasp = sw / sh
    local bw, bh
    if vasp < wasp then
        bw = vasp / wasp
        bh = 1.0
    else
        bw = 1.0
        bh = wasp / vasp
    end
    local ps = tonumber(mp.get_property("panscan")) or 0
    if ps > 0.001 then
        if ps > 1.0 then ps = 1.0 end
        local cover = 1.0 / math.max(math.min(bw, bh), 1e-4)
        local sc = 1.0 + (cover - 1.0) * ps
        bw = bw * sc
        bh = bh * sc
    end
    state.vid_x = (1.0 - bw) * 0.5
    state.vid_y = (1.0 - bh) * 0.5
    state.vid_w = bw
    state.vid_h = bh
end

ctx.sync_video_rect = sync_video_rect

local function update_sub_active()
    local vis = (state.sub_visible ~= false)
    local s = state.sid
    local has_sub = (s ~= nil and s ~= "" and s ~= "no" and s ~= false)
    state.sub_active = vis and has_sub
end

mp.observe_property("osd-dimensions", "native", function(_, v)
    if type(v) == "table" and v.w and v.w > 0 and v.h and v.h > 0 then
        state.w = v.w
        state.h = v.h
        state.ml = v.ml or 0
        state.mr = v.mr or 0
        state.mt = v.mt or 0
        state.mb = v.mb or 0
        sync_video_rect()
        refresh_dpi_scale()
        bump_perf_cooldown("dimensions")
    end
end)

mp.observe_property("path", "string", function(_, v)
    idle_loading = false
    if not v or v == "" then
        return
    end
    -- 切回本地文件 / 待机极光时彻底复位网页状态：底栏的网页按钮随之消失，
    -- 弹幕轨道与临时文件也一并清掉（否则上一支视频的按钮会赖在本地文件上）。
    local is_web_link = (web_adapters and web_adapters.site_of(v)) and true or false
    local ytdl_fallback_path = state._web_rt.ytdl_fallback
        and (v:sub(1, 7) == "http://" or v:sub(1, 8) == "https://" or v:sub(1, 6) == "edl://")
    if ytdl_fallback_path then
        -- 哔哩哔哩 ytdl_hook 回退：保留网页会话状态，只跟踪 ytdl 改写后的实际流地址
        web_resolved_url = v
    elseif is_aurora_path(v) or (v ~= web_resolved_url and not is_web_link) then
        if state.web_site or state.web_pending or state.web_url or state.web_caps then
            reset_web_state(false)
        end
    end
    if is_aurora_path(v) then
        state.idle = true
        state.has_media = false
        state.path = ""
        state.filename = ""
        state.media_title = ""
        state.duration = 0
        state.time_pos = 0
        state.ab_a = nil
        state.ab_b = nil
        mp.set_property_bool("keepaspect", false)
        apply_window_title(true)
        anim:set("welcome_alpha", 1.0)
        sync_audio_stage_bg()
        audio_sync_context()
        dirty = true
    else
        state.idle = false
        state.has_media = true
        state.path = v
        state.gif_recording = false
        state.gif_start = nil
        -- Drop a previous audio-stage graph before the new track list loads;
        -- sync_tracks() re-attaches it only when the new file is audio-only.
        clear_audio_stage_bg()
        apply_window_title(false)
        -- Keep OUTPUT shader spanning the full window/fullscreen canvas (including
        -- black bars); liquid_glass.glsl Pass 0 re-boxes video to exact aspect ratio
        -- so Liquid Glass UI is never truncated at letterbox/pillarbox edges.
        mp.set_property_bool("keepaspect", false)
        sync_video_rect()
        if state.loop_mode ~= "file" then
            mp.set_property("loop-file", "no")
        end
        anim:set("welcome_alpha", 0.0)
        strip_aurora_from_playlist()
        thumbnails.clear()
        touch_activity()
        dirty = true
    end
end)

mp.observe_property("idle-active", "bool", function(_, v)
    if v == true then
        mp.add_timeout(0.06, function()
            if not mp.get_property_bool("idle-active") then
                return
            end
            if state.web_pending then
                -- 网页链接还在解析中（resolve_youtube 总超时可达 90 s）：
                -- 期间绝不载入待机极光——它会杀掉正在跑的 yt-dlp 子进程。
                -- 宽限 100 s 且带令牌，只有"仍是同一次解析"才允许回收。
                local tok = web_token
                mp.add_timeout(100.0, function()
                    if tok ~= web_token then return end
                    if state.web_pending and mp.get_property_bool("idle-active") then
                        state.web_pending = false
                        state.danmaku_loading = false
                        -- 令牌前移：迟到的解析回调不能再劫持待机极光
                        web_token = web_token + 1
                        msg.warn("[web] 解析失败或超时，恢复待机画面")
                        if state.web_site == "youtube" then
                            show_toast("info", "YouTube 拒绝解析", "IP 被限流，请过几分钟再试")
                        end
                        enter_idle_aurora()
                    end
                end)
                return
            end
            if state.startup_loading and (state.startup_boot_stage or 0) < 3 then
                return          -- 分帧启动尚未到 Slice 3，交由 boot.slice3 统一拉起极光
            end
            enter_idle_aurora()
        end)
    end
end)

-- end-file：只保留一个处理器（旧版注册了两个，行为容易互相覆盖）
--   · 记录最近播放 / 隐藏缩略图 照旧
--   · 网页源报错时，仅在不在解析中（web_pending == false）才提示，避免重复弹层
mp.register_event("end-file", function(ev)
    local p = tostring(mp.get_property("path") or "")
    local reason = ev and ev.reason or nil
    local error_toast_shown = false
    if state.web_pending and state._web_rt.hook_cont == nil
        and (reason == "error" or reason == "stop" or reason == "quit") then
        state.web_pending = false
        if reason == "error" then
            show_toast("info", "网页源中断", "解析或取流失败，详见 cache/lg_last_run.log")
            error_toast_shown = true
        end
    end
    if state.web_site and reason ~= nil then
        msg.warn(string.format("[web] end-file reason=%s path=%s",
            tostring(reason), p:sub(1, 90)))
        if reason == "eof" then
            -- 网页视频正常播完：停在最后一帧（keep-open），不要跳回欢迎页
            state.web_ended = true
        elseif reason == "error" and not state.web_pending and not error_toast_shown then
            show_toast("info", "网页源中断", "解析或取流失败，详见 cache/lg_last_run.log")
        end
    end
    if state.has_media then
        if state.recent_history ~= false then
            actions:record_current_recent()
        end
        if pm then pm:sync_from_mpv() end
    end
    thumbnails.hide()
    state.gif_recording = false
    state.gif_start = nil
end)

-- ------------------------------------------------------------------------------
-- 网页链接统一接管：on_load（priority 5）
--
-- 旧实现用 start-file / file-loaded 两处分散拦截，并在 YouTube 上走"整文件下载到
-- 缓存再播本地"的旁路，同时改写全局 http-proxy / http-header-fields / ytdl-format，
-- 结果：下载占地、切换串联、全局属性污染。现在统一到 on_load：
--   拖拽 / 命令行 / 文件关联 / 播放列表 / 对话框 进来的链接都经过这里，
--   命中站点就 defer → 自己解析出直链 → 用 file-local-options 只影响本次播放。
-- ------------------------------------------------------------------------------
--- 网页源播放缓冲参数（只写 file-local，不污染后续本地文件）
local function apply_web_cache_opts(is_live)
    pcall(mp.set_property, "file-local-options/cache", "yes")
    pcall(mp.set_property, "file-local-options/cache-pause", "yes")
    pcall(mp.set_property, "file-local-options/cache-pause-initial", "yes")
    pcall(mp.set_property, "file-local-options/cache-pause-wait", "2.5")
    pcall(mp.set_property, "file-local-options/demuxer-readahead-secs", is_live and "12" or "45")
    pcall(mp.set_property, "file-local-options/stream-lavf-o",
        "reconnect=1,reconnect_streamed=1,reconnect_delay_max=5")
end

mp.add_hook("on_load", 5, function(hook)
    local raw = mp.get_property("stream-open-filename")
    if not raw or raw == "" or raw == web_resolved_url then
        return
    end
    if is_aurora_path(raw) then
        return
    end
    -- 任何非极光媒体开始加载：立即同步补齐启动切片（CLI 文件 / 网页链接都适用），
    -- 避免后续事件访问尚未初始化的视图或服务；空载极光此刻不会被误拉起。
    boot.startup_media_seen = true
    if state.startup_loading and not state.startup_loading_fading then
        state.startup_label = "正在加载媒体…"
    end
    if boot.ensure_boot_ready_sync then
        pcall(boot.ensure_boot_ready_sync)
    end
    if not web_adapters then
        return
    end

    -- 补全 scheme：粘贴 "youtube.com/watch?v=..." 这种裸域名也能识别
    local candidate = (web_adapters.ensure_scheme and web_adapters.ensure_scheme(raw)) or raw
    local info = web_adapters.parse(candidate)
    if not info then
        local function is_remote_http_url(u)
            if type(u) ~= "string" then
                return false
            end
            local lower = u:lower()
            if lower:sub(1, 7) ~= "http://" and lower:sub(1, 8) ~= "https://" then
                return false
            end
            local host = lower:match("^https?://([^/]+)") or ""
            host = host:gsub("^.*@", "")
            if host:sub(1, 1) == "[" then
                host = host:match("^%[([^%]]+)%]") or host
            else
                host = host:gsub(":%d+$", "")
            end
            if host == "" then
                return false
            end
            if host == "localhost" or host == "::1" or host == "local" then
                return false
            end
            if host:match("^127%.") or host == "127.0.0.1" then
                return false
            end
            if host:match("^192%.168%.") or host:match("^10%.") then
                return false
            end
            local m172 = tonumber(host:match("^172%.(%d+)%."))
            if m172 and m172 >= 16 and m172 <= 31 then
                return false
            end
            if host:match("%.local$") then
                return false
            end
            return true
        end
        -- 非已知站点：远端 http(s) 链接且配置了上游代理时，经本地中转放行，
        -- 让 ytdl_hook / ffmpeg 能正常取流，同时不干扰 ytdl_hook 自身。
        if is_remote_http_url(raw) and upstream_proxy() then
            state._web_rt.cancel_pending()
            local tok = web_token
            hook:defer()
            local relay_done = false
            local function cont_once()
                if relay_done then
                    return
                end
                relay_done = true
                if state._web_rt.hook_cont == cont_once then
                    state._web_rt.hook_cont = nil
                end
                pcall(hook.cont, hook)
            end
            state._web_rt.hook_cont = cont_once
            ensure_relay(function(port)
                if tok ~= web_token then
                    cont_once()
                    return
                end
                if port then
                    pcall(mp.set_property, "file-local-options/http-proxy",
                        "http://127.0.0.1:" .. tostring(port))
                    apply_web_cache_opts(false)
                end
                cont_once()
            end)
            return
        end
        -- 本地文件或其它流：作废挂起的网页解析，原样放行
        if not is_aurora_path(raw) and raw ~= web_resolved_url then
            state._web_rt.cancel_pending()
        end
        return
    end

    state._web_rt.cancel_pending()
    local tok = web_token
    state.web_pending = true
    state.web_ended = false
    if state.startup_loading and not state.startup_loading_fading then
        state.startup_label = "正在解析网络视频…"
    end
    hook:defer()

    local cont_done = false
    local my_cancel = nil
    local function cont_once()
        if cont_done then
            return
        end
        cont_done = true
        if state._web_rt.hook_cont == cont_once then
            state._web_rt.hook_cont = nil
        end
        if my_cancel ~= nil and state._web_rt.cancel == my_cancel then
            state._web_rt.cancel = nil
        end
        pcall(hook.cont, hook)
    end
    state._web_rt.hook_cont = cont_once

    local function store_cancel(cancel)
        if type(cancel) ~= "function" then
            return
        end
        if cont_done then
            pcall(cancel)
            return
        end
        state._web_rt.cancel = cancel
        my_cancel = cancel
    end

    local function finish_hook(final_url)
        if tok ~= web_token then
            cont_once()     -- 已被更新的链接取代，让本次加载自己收场
            return
        end
        local norm = (web_adapters.normalize and web_adapters.normalize(final_url)) or final_url
        local parsed = web_adapters.parse(norm)
        if not parsed or not parsed.site then
            state.web_pending = false
            cont_once()
            return
        end

        local keep_q = web_keep_quality
        web_keep_quality = false
        local keep_pages = web_keep_bili_pages
        web_keep_bili_pages = false
        if not keep_pages then
            web_reopen_danmaku = false
        end

        -- 新会话开始前：清掉上一个网页会话的字幕 / 弹幕 / 缓冲挂件
        if web_buffer then pcall(web_buffer.detach) end
        if web_subtitles then pcall(web_subtitles.cleanup) end
        if danmaku then pcall(danmaku.cleanup) end
        if danmaku_apply_timer then
            pcall(function() danmaku_apply_timer:kill() end)
            danmaku_apply_timer = nil
        end
        state.web_cc_tracks = nil
        state.web_cc_active = false
        state.web_cc_label = nil
        state.web_cc_cues = nil
        state.web_cc_srt = nil
        state.web_cc_need_login = false
        state.web_buffering = false
        state.web_buffer_cur = 0
        state.web_buffer_target = 0
        state.web_buffer_pct = 0
        state.web_buffer_speed = 0
        state.web_buffering_speed_bps = 0
        state.cache_ranges = nil
        state.is_live = (parsed.kind == "live")
        state.seekable = true
        state.danmaku_loading = false

        state.web_site = parsed.site
        state.web_url = norm
        state.web_meta = nil
        state.web_qualities = nil
        state.web_chapters = nil
        state.danmaku_on = false
        if not keep_q then
            state.web_quality = nil
            state.pending_web_quality = nil
        end
        if parsed.site == "bilibili" and parsed.kind == "video" then
            state.bili_is_bangumi = false
            state.bili_page = math.max(1, math.floor(tonumber(parsed.p) or 1))
            if not keep_pages or state.bili_pages_vid ~= parsed.id then
                state.bili_pages = nil
                state.bili_pages_vid = nil
            end
            state.bili_pages_loading = false
        elseif parsed.site == "bilibili" and parsed.kind == "bangumi" then
            state.bili_is_bangumi = true
            state.bili_pages_loading = not (keep_pages and type(state.bili_pages) == "table" and #state.bili_pages > 0)
        else
            state.bili_pages = nil
            state.bili_page = 1
            state.bili_pages_vid = nil
            state.bili_pages_loading = false
            state.bili_is_bangumi = false
        end
        web_refresh_caps()
        show_toast("link", "网页直连", web_adapters.site_label(parsed.site) .. " · 正在解析…")

        if parsed.site == "bilibili" then
            if parsed.kind == "live" then
                -- 哔哩哔哩直播：bili_live 直连解析（get_info → getRoomPlayInfo → HLS/FLV）
                if not bili_live or type(bili_live.resolve) ~= "function" or not parsed.id then
                    state.web_pending = false
                    show_toast("info", "哔哩哔哩直播", "无法识别直播间房间号", nil, 3.0)
                    cont_once()
                    return
                end
                state.is_live = true
                web_refresh_caps()
                local cancel = bili_live.resolve(parsed.id, state.web_quality, function(res, err)
                    if tok ~= web_token then
                        cont_once()
                        return
                    end
                    if not res or not res.stream_url then
                        state.web_pending = false
                        if tostring(err or "") == "not-live" then
                            show_toast("info", "哔哩哔哩直播", "主播当前未开播", nil, 3.0)
                        else
                            show_toast("info", "哔哩哔哩直播",
                                "直播解析失败：" .. tostring(err or "unknown"):sub(1, 60), nil, 3.0)
                        end
                        cont_once()
                        return
                    end
                    state.web_qualities = res.qualities
                    state.is_live = true
                    web_refresh_caps()
                    web_resolved_url = res.stream_url

                    -- 只影响本次播放：绝不写全局属性
                    pcall(mp.set_property, "file-local-options/resume-playback", "no")
                    pcall(mp.set_property, "file-local-options/http-proxy", "direct")
                    pcall(mp.set_property_native, "file-local-options/http-header-fields", {
                        "User-Agent: " .. boot.WEB_CHROME_UA,
                        "Referer: " .. tostring(res.referer or "https://live.bilibili.com/"),
                        "Origin: https://live.bilibili.com",
                    })
                    pcall(mp.set_property, "file-local-options/force-media-title",
                        "[直播] " .. tostring(res.title or ("房间 " .. tostring(res.room_id))))
                    apply_web_cache_opts(true)

                    mp.set_property("stream-open-filename", res.stream_url)
                    msg.warn(string.format("[web] 哔哩哔哩直播就绪: %s（房间 %s, 清晰度 %s）",
                        tostring(res.title or ""):sub(1, 60), tostring(res.room_id),
                        tostring(res.qn or "?")))
                    cont_once()
                end)
                store_cancel(cancel)
                return
            end

            local function resolve_bili_bangumi(bg_parsed)
                if not bili_pgc or type(bili_pgc.resolve) ~= "function" then
                    state.web_pending = false
                    show_toast("info", "哔哩哔哩影视", "番剧/影视解析模块未加载", nil, 3.0)
                    cont_once()
                    return
                end
                local req_qn = nil
                if type(state.web_quality) == "table" then
                    req_qn = tonumber(state.web_quality.qn)
                elseif state.web_quality ~= nil then
                    req_qn = tonumber(state.web_quality)
                end
                state.bili_is_bangumi = true
                local cancel = bili_pgc.resolve(bg_parsed, req_qn, function(res, err)
                    if tok ~= web_token then
                        cont_once()
                        return
                    end
                    state.bili_pages_loading = false
                    if not res or not res.video_url then
                        state.web_pending = false
                        if tostring(err or "") == "drm-protected" or (res and res.is_drm) then
                            show_toast("info", "版权限制", "该影视启用了 DRM 硬件加密，无法直接播放", nil, 3.5)
                        else
                            show_toast("info", "哔哩哔哩影视",
                                "解析失败：" .. tostring(err or "unknown"):sub(1, 60), nil, 3.2)
                        end
                        cont_once()
                        return
                    end

                    state.bili_is_bangumi = true
                    state.bili_pages = res.episodes
                    state.bili_page = tonumber(res.current_index) or 1
                    state.bili_pages_vid = "ss" .. tostring(res.season_id or "")
                    state.web_qualities = res.qualities
                    state._web_rt.bili_sync_actual_quality(res)
                    state.web_url = "https://www.bilibili.com/bangumi/play/ep" .. tostring(res.ep_id)
                    state.web_meta = {
                        cid = res.cid,
                        aid = res.aid,
                        bvid = res.bvid,
                        ep_id = res.ep_id,
                        season_id = res.season_id,
                        title = res.title,
                        duration = res.duration,
                    }
                    state.is_live = false
                    web_refresh_caps()
                    web_resolved_url = res.video_url

                    -- 仅写入 file-local-options，绝不污染全局属性
                    pcall(mp.set_property, "file-local-options/resume-playback", "no")
                    pcall(mp.set_property, "file-local-options/http-proxy", "direct")
                    pcall(mp.set_property_native, "file-local-options/http-header-fields", {
                        "User-Agent: " .. boot.WEB_CHROME_UA,
                        "Referer: " .. tostring(res.referer or "https://www.bilibili.com/bangumi/play/"),
                        "Origin: https://www.bilibili.com",
                    })
                    local full_title = tostring(res.season_title or "")
                    if type(res.title) == "string" and res.title ~= "" and res.title ~= full_title then
                        full_title = (full_title ~= "" and (full_title .. " · " .. res.title)) or res.title
                    end
                    if res.is_preview then
                        full_title = "[试看] " .. (full_title ~= "" and full_title or ("ep" .. tostring(res.ep_id)))
                    end
                    if full_title ~= "" then
                        pcall(mp.set_property, "file-local-options/force-media-title", full_title)
                    end
                    if type(res.audio_url) == "string" and res.audio_url ~= "" then
                        pcall(mp.set_property_native, "file-local-options/audio-files", { res.audio_url })
                    end
                    apply_web_cache_opts(false)

                    local specs = {}
                    if res.quality_label then specs[#specs + 1] = tostring(res.quality_label) end
                    if res.has_dolby_audio then specs[#specs + 1] = "杜比全景声" end
                    if res.has_hires_audio then specs[#specs + 1] = "Hi-Res" end
                    if res.is_preview then
                        show_toast("info", "试看片段",
                            "未登录或非大会员 · 登录 B 站大会员可看完整版与杜比视界/4K", nil, 3.2)
                    elseif #specs > 0 then
                        show_toast("sparkles", "哔哩哔哩影视", table.concat(specs, " · "))
                    end
                    state._web_rt.bili_notify_downgrade(res)

                    mp.set_property("stream-open-filename", res.video_url)
                    msg.warn(string.format("[web] 哔哩哔哩影视就绪: %s (ep=%s, qn=%s, preview=%s, fmt=%s)",
                        tostring(full_title):sub(1, 60), tostring(res.ep_id),
                        tostring(res.qn), tostring(res.is_preview), tostring(res.format_type)))
                    cont_once()
                end)
                store_cancel(cancel)
            end

            if parsed.kind == "bangumi" then
                -- 哔哩哔哩番剧 / 影视（ss / ep / md）：直连 pgc season + playurl 接口
                resolve_bili_bangumi(parsed)
                return
            end

            local function fallback_bili_ytdl(reason)
                if reason then
                    msg.warn("[web] bili_vod 直连失败，回退 ytdl_hook: " .. tostring(reason))
                end
                state._web_rt.ytdl_fallback = true
                pcall(mp.set_property, "file-local-options/resume-playback", "no")
                pcall(mp.set_property, "file-local-options/http-proxy", "direct")
                pcall(mp.set_property_native, "file-local-options/http-header-fields", {
                    "User-Agent: " .. boot.WEB_CHROME_UA,
                    "Referer: https://www.bilibili.com/",
                    "Origin: https://www.bilibili.com",
                })
                if ytdlp and state.web_quality then
                    pcall(mp.set_property, "file-local-options/ytdl-format",
                        ytdlp.format_for(state.web_quality))
                end
                local raw_opts = { "proxy=" }
                local cookie_ok = false
                if bili_auth then
                    local cf = bili_auth.cookie_file()
                    if cf then
                        cookie_ok = true
                        raw_opts[#raw_opts + 1] = "cookies=" .. cf
                    end
                end
                pcall(mp.set_property, "file-local-options/ytdl-raw-options", table.concat(raw_opts, ","))
                apply_web_cache_opts(false)
                fetch_bili_pages(norm, tok)
                mp.set_property("stream-open-filename", norm)
                msg.verbose(string.format("[web] bilibili ytdl_hook 回退 %s（清晰度=%s, cookie=%s）",
                    tostring(norm):sub(1, 80), tostring(state.web_quality or "best"), tostring(cookie_ok)))
                cont_once()
            end

            if parsed.kind == "video" and bili_vod and type(bili_vod.resolve) == "function" then
                local req_qn = nil
                if type(state.web_quality) == "table" then
                    req_qn = tonumber(state.web_quality.qn)
                elseif state.web_quality ~= nil then
                    req_qn = tonumber(state.web_quality)
                end
                local cancel = bili_vod.resolve(parsed, req_qn, function(res, err)
                    if tok ~= web_token then
                        cont_once()
                        return
                    end
                    if res and type(res.redirect_url) == "string" and res.redirect_url ~= "" then
                        local bg_parsed = web_adapters and web_adapters.parse(res.redirect_url)
                        if bg_parsed and bg_parsed.kind == "bangumi" then
                            resolve_bili_bangumi(bg_parsed)
                            return
                        end
                    end
                    if not res or not res.video_url then
                        fallback_bili_ytdl(err or "unknown")
                        return
                    end

                    state.bili_is_bangumi = false
                    if type(res.pages) == "table" and #res.pages > 0 then
                        state.bili_pages = res.pages
                    end
                    state.bili_page = tonumber(res.current_page) or 1
                    state.bili_pages_vid = res.bvid or (res.aid and ("av" .. tostring(res.aid))) or parsed.id
                    state.bili_pages_loading = false
                    state.web_qualities = res.qualities
                    state._web_rt.bili_sync_actual_quality(res)
                    state.web_meta = {
                        cid = res.cid,
                        aid = res.aid,
                        bvid = res.bvid,
                        title = res.title,
                        duration = res.duration,
                    }
                    state.is_live = false
                    web_refresh_caps()
                    web_resolved_url = res.video_url

                    pcall(mp.set_property, "file-local-options/resume-playback", "no")
                    pcall(mp.set_property, "file-local-options/http-proxy", "direct")
                    pcall(mp.set_property_native, "file-local-options/http-header-fields", {
                        "User-Agent: " .. boot.WEB_CHROME_UA,
                        "Referer: " .. tostring(res.referer or "https://www.bilibili.com/"),
                        "Origin: https://www.bilibili.com",
                    })
                    local full_title = tostring(res.title or "")
                    if type(res.pages) == "table" and #res.pages > 1 and type(res.part) == "string" and res.part ~= "" then
                        full_title = (full_title ~= "" and (full_title .. " · P" .. tostring(state.bili_page) .. " " .. res.part))
                            or ("P" .. tostring(state.bili_page) .. " " .. res.part)
                    end
                    if res.is_preview then
                        full_title = "[试看] "
                            .. (full_title ~= "" and full_title or tostring(res.bvid or res.title or "B 站视频"))
                    end
                    if full_title ~= "" then
                        pcall(mp.set_property, "file-local-options/force-media-title", full_title)
                    end
                    if type(res.audio_url) == "string" and res.audio_url ~= "" then
                        pcall(mp.set_property_native, "file-local-options/audio-files", { res.audio_url })
                    end
                    apply_web_cache_opts(false)

                    local specs = {}
                    if res.quality_label then specs[#specs + 1] = tostring(res.quality_label) end
                    if res.has_dolby_audio then specs[#specs + 1] = "杜比全景声" end
                    if res.has_hires_audio then specs[#specs + 1] = "Hi-Res" end
                    if res.is_preview then
                        show_toast("info", "试看片段",
                            "未登录或非大会员 · 登录 B 站大会员可看完整版与杜比视界/4K", nil, 3.2)
                    elseif #specs > 0 then
                        show_toast("sparkles", "哔哩哔哩", table.concat(specs, " · "))
                    end
                    state._web_rt.bili_notify_downgrade(res)

                    mp.set_property("stream-open-filename", res.video_url)
                    msg.warn(string.format("[web] 哔哩哔哩直连就绪: %s (qn=%s, fmt=%s)",
                        tostring(full_title):sub(1, 60), tostring(res.qn), tostring(res.format_type)))
                    cont_once()
                end)
                store_cancel(cancel)
                return
            end

            -- 其它未知子路径：走带 proxy= 的 ytdl_hook 回退
            fallback_bili_ytdl(nil)
            return
        end

        if parsed.site == "youtube" then
            if not ytdlp or type(ytdlp.resolve_youtube) ~= "function" then
                state.web_pending = false
                show_toast("info", "缺少 yt-dlp", "无法解析 YouTube")
                cont_once()
                return
            end

            -- 15 分钟元数据缓存命中：跳过 yt-dlp 子进程，只等本地中转
            local cached = nil
            if type(ytdlp.resolve_youtube_cached) == "function" then
                cached = ytdlp.resolve_youtube_cached(norm, state.web_quality)
            end

            local relay_done = false
            local resolve_done = false
            local relay_url = nil
            local result, result_err = nil, nil

            -- 上游代理存在时 ytdlp 直接走上游，不必等 220ms 的 relay 握手
            local up = upstream_proxy()
            local ytdlp_proxy = up and ("http://" .. up) or nil

            local function maybe_finish()
                if not (relay_done and resolve_done) then return end
                if tok ~= web_token then
                    cont_once()
                    return
                end
                local res, err = result, result_err
                if not res or not res.video_url then
                    state.web_pending = false
                    msg.warn("[web] YouTube 解析失败: " .. tostring(err))
                    show_toast("info", "YouTube 解析失败",
                        tostring(err or "请稍后重试"):sub(1, 60), nil, 3.0)
                    cont_once()
                    return
                end

                state.web_meta = res.meta
                state.web_qualities = res.qualities
                state.web_chapters = (res.chapters and #res.chapters > 0) and res.chapters or nil
                state.web_cc_tracks = res.subtitles
                state.is_live = (res.is_live == true or parsed.kind == "live")
                web_refresh_caps()
                web_resolved_url = res.video_url

                -- 只影响本次播放：绝不写全局属性（旧版写全局，污染后续所有文件）
                pcall(mp.set_property, "file-local-options/resume-playback", "no")
                pcall(mp.set_property, "file-local-options/http-proxy", relay_url or "direct")
                if res.user_agent and res.user_agent ~= "" then
                    pcall(mp.set_property, "file-local-options/user-agent", res.user_agent)
                end
                local title = tostring(res.title or "")
                if state.is_live and title ~= "" then
                    local prefix = "[直播] "
                    if title:sub(1, #prefix) ~= prefix then
                        title = prefix .. title
                    end
                end
                if title ~= "" then
                    pcall(mp.set_property, "file-local-options/force-media-title", title)
                end
                -- 直播 HLS 是单流（audio_url == nil），绝不塞空的 audio-files
                if res.audio_url and res.audio_url ~= "" and not state.is_live then
                    pcall(mp.set_property_native, "file-local-options/audio-files", { res.audio_url })
                end
                apply_web_cache_opts(state.is_live)

                mp.set_property("stream-open-filename", res.video_url)
                msg.warn(string.format("[web] YouTube 直连就绪: %s (%d 清晰度, %d 章节, %s%s)",
                    tostring(res.title or norm):sub(1, 60),
                    #(res.qualities or {}), #(res.chapters or {}),
                    res.audio_url and "音视频双轨" or "单轨",
                    cached and ", 缓存命中" or ""))
                cont_once()
            end

            -- relay 与 resolve_youtube 在 t=0 并行启动
            ensure_relay(function(port)
                if tok ~= web_token then
                    cont_once()
                    return
                end
                relay_url = port and ("http://127.0.0.1:" .. tostring(port)) or nil
                if not ytdlp_proxy then
                    ytdlp_proxy = relay_url
                end
                relay_done = true
                maybe_finish()
            end)

            if cached then
                result, result_err = cached, nil
                resolve_done = true
                maybe_finish()
            else
                local cancel = ytdlp.resolve_youtube(norm, state.web_quality, ytdlp_proxy, function(res, err)
                    if tok ~= web_token then
                        cont_once()
                        return
                    end
                    result, result_err = res, err
                    resolve_done = true
                    maybe_finish()
                end, { is_live = (parsed.kind == "live") })
                store_cancel(cancel)
            end
            return
        end

        -- 其它站点：不接管，交回 mpv
        state.web_pending = false
        cont_once()
    end

    if info.short and info.short_host then
        show_toast("link", "短链展开中", info.short_host)
        local cancel = resolve_short(candidate, function(final) finish_hook(final or candidate) end)
        store_cancel(cancel)
    else
        finish_hook(candidate)
    end
end)

mp.register_event("file-loaded", function()
    local p = mp.get_property("path")
    local is_aurora = is_aurora_path(p)
    if not is_aurora then
        boot.startup_media_seen = true
        if state.startup_loading and not state.startup_loading_fading then
            state.startup_label = "正在加载媒体…"
        end
    end
    if boot.ensure_boot_ready_sync then
        pcall(boot.ensure_boot_ready_sync)
    end
    boot.mark_startup_media_ready("file-loaded")

    bump_perf_cooldown("file-loaded")
    refresh_dpi_scale()
    if is_aurora then
        mp.set_property_bool("pause", false)
        return
    end
    state.web_pending = false       -- 真正的媒体已载入
    state._web_rt.ytdl_fallback = false
    -- 哔哩哔哩点播：清掉 yt-dlp 塞进来的不可渲染 XML 弹幕轨（弹幕由本项目 OSD VSync 引擎渲染）
    if state.web_site == "bilibili" and state.is_live ~= true
        and danmaku and type(danmaku.remove_ytdlp_xml_tracks) == "function" then
        pcall(danmaku.remove_ytdlp_xml_tracks)
    end
    if web_reopen_danmaku then
        web_reopen_danmaku = false
        if danmaku_site_ok() then
            danmaku_enable()
        end
    end
    -- 自适应缓冲：挂接 web_buffer 状态机（只观察属性，绝不在这里 seek/pause 循环）
    if state.web_site and web_buffer and type(web_buffer.attach) == "function" then
        pcall(web_buffer.attach, {
            is_live = state.is_live == true,
            on_change = function(snap)
                if type(snap) ~= "table" then return end
                state.web_buffering = (snap.buffering == true)
                state.web_buffer_cur = tonumber(snap.cur) or 0
                state.web_buffer_target = tonumber(snap.target) or 0
                state.web_buffer_pct = tonumber(snap.pct) or 0
                state.web_buffer_speed = tonumber(snap.speed_bps) or 0
                state.web_buffering_speed_bps = state.web_buffer_speed
                state.cache_ranges = snap.cache_ranges
                dirty = true
                if snap.buffering then
                    wake_anim_loop()
                end
            end,
        })
    end
    -- YouTube 的章节只存在于 yt-dlp 元数据里：喂给 mpv 后进度条刻度与 hover 预览
    -- 就能显示。这里绝不做任何 seek/pause 循环——那会和 mpv 抢状态。
    if state.web_chapters and #state.web_chapters > 0
        and #(mp.get_property_native("chapter-list") or {}) == 0 then
        state.chapters = state.web_chapters
        local native = {}
        for i = 1, #state.web_chapters do
            native[i] = {
                title = tostring(state.web_chapters[i].title or ("章节 " .. i)),
                time = tonumber(state.web_chapters[i].time) or 0,
            }
        end
        pcall(mp.set_property_native, "chapter-list", native)
    end
    sync_tracks()
    sync_playlist()
    sync_hdr()
    sync_video_rect()
    audio_sync_context()
    state.pause = mp.get_property_bool("pause", false)
    state.eof_reached = mp.get_property_bool("eof-reached", false)
    if state.recent_history ~= false then
        actions:record_current_recent()
    end
    if pm then
        pm:on_file_loaded(p)
        pm:sync_from_mpv()
    end
    dirty = true
    wake_anim_loop()
end)

mp.register_event("seek", function()
    bump_perf_cooldown("seek")
end)

mp.register_event("shutdown", function()
    if state.has_media then
        if state.recent_history ~= false then
            actions:record_current_recent()
        end
        if pm then pm:sync_from_mpv() end
    end
    thumbnails.clear()
    audio_shutdown()
    if keybind and type(keybind.shutdown) == "function" then
        pcall(keybind.shutdown, keybind)
    end
    -- 收尾：中转子进程 / 明文 cookie 临时文件 / 弹幕 ass 残留，一样都不留
    state._web_rt.cancel_pending()
    if relay_handle ~= nil then
        pcall(mp.abort_async_command, relay_handle)
        relay_handle = nil
        relay_port = nil
    end
    if bili_auth and bili_auth.cleanup_temp then pcall(bili_auth.cleanup_temp) end
    if web_buffer then pcall(web_buffer.detach) end
    if web_subtitles then pcall(web_subtitles.cleanup) end
    if danmaku and danmaku.cleanup then pcall(danmaku.cleanup) end
end)

mp.observe_property("eof-reached", "bool", function(_, v)
    if state.has_media then
        state.eof_reached = v == true
        if state.eof_reached then
            touch_activity()
        end
        dirty = true
    end
end)

mp.observe_property("seekable", "bool", function(_, v)
    state.seekable = (v ~= false)
    dirty = true
end)

mp.observe_property("pause", "bool", function(_, v)
    state.pause = (v == true)
    if state.has_media then
        if state.pause then
            touch_activity()
        else
            bump_perf_cooldown("unpause")
        end
        dirty = true
        wake_anim_loop()
    end
end)

mp.observe_property("time-pos", "number", function(_, v)
    if state.has_media then
        local nv = v or 0
        state.time_pos = nv
        if state.ui_visible or state.drawer_open then
            local sec = math.floor(nv)
            local now = mp.get_time()
            local dur = state.duration or 0
            local px_moved = (dur > 0) and (math.abs(nv - (boot.last_time_draw_sec or 0)) / dur * (state.w * 0.65)) or 0
            if sec ~= math.floor(boot.last_time_draw_sec) or (px_moved >= 1.5 and (now - boot.last_time_draw_at) >= 0.12) then
                boot.last_time_draw_sec = nv
                boot.last_time_draw_at = now
                dirty = true
            end
        end
    end
end)

mp.observe_property("duration", "number", function(_, v)
    if state.has_media then
        state.duration = v or 0
        dirty = true
    end
end)

mp.observe_property("demuxer-cache-time", "number", function(_, v)
    if state.has_media then
        local nv = v or 0
        state.cache_end = nv
        if (state.ui_visible or state.drawer_open) and math.abs(nv - boot.last_cache_drawn) >= 1.0 then
            boot.last_cache_drawn = nv
            dirty = true
        end
    end
end)

mp.observe_property("volume", "number", function(_, v)
    state.volume = v or 85
    dirty = true
end)
mp.observe_property("mute", "bool", function(_, v)
    state.mute = v == true
    dirty = true
end)
mp.observe_property("speed", "number", function(_, v)
    state.speed = v or 1.0
    dirty = true
end)
mp.observe_property("filename", "string", function(_, v)
    if state.has_media then
        state.filename = v or ""
        dirty = true
    end
end)
mp.observe_property("media-title", "string", function(_, v)
    if state.has_media then
        state.media_title = v or ""
        dirty = true
    end
end)
mp.observe_property("chapter-list", "native", function(_, v)
    state.chapters = type(v) == "table" and v or {}
    dirty = true
end)
mp.observe_property("playlist", "native", sync_playlist)
mp.observe_property("track-list", "native", sync_tracks)
mp.observe_property("video-params", "native", function(_, v)
    if type(v) == "table" and next(v) ~= nil then
        boot.mark_startup_media_ready("video-params")
    end
    sync_hdr()
    sync_video_rect()
    dirty = true
end)
mp.observe_property("video-out-params", "native", function()
    sync_video_rect()
    dirty = true
end)
mp.observe_property("video-aspect-override", "string", function()
    sync_video_rect()
    dirty = true
end)
mp.observe_property("video-rotate", "number", function()
    sync_video_rect()
    dirty = true
end)
mp.observe_property("panscan", "number", function()
    sync_video_rect()
    dirty = true
end)
mp.observe_property("container-fps", "number", function(_, v)
    state.fps = v or 0
    dirty = true
end)
mp.observe_property("estimated-vf-fps", "number", function(_, v)
    local nv = v or 0
    state.estimated_fps = nv
    if state.drawer_open and state.drawer_tab == "tools" and math.abs(nv - boot.last_fps_drawn) >= 0.25 then
        boot.last_fps_drawn = nv
        dirty = true
    end
end)
mp.observe_property("hwdec-current", "string", function(_, v)
    state.hwdec_current = v or ""
    dirty = true
end)
mp.observe_property("fullscreen", "bool", function(_, v)
    state.fullscreen = v == true
    dirty = true
end)
mp.observe_property("window-maximized", "bool", function(_, v)
    state.maximized = v == true
    dirty = true
end)
mp.observe_property("ontop", "bool", function(_, v)
    state.ontop = v == true
    dirty = true
end)
mp.observe_property("sid", "string", function(_, v)
    state.sid = v
    update_sub_active()
    dirty = true
end)
mp.observe_property("sub-visibility", "bool", function(_, v)
    state.sub_visible = (v ~= false)
    update_sub_active()
    dirty = true
end)
mp.observe_property("sub-scale", "number", function(_, v)
    state.sub_scale = v or 1.0
    dirty = true
end)
mp.observe_property("sub-delay", "number", function(_, v)
    state.sub_delay = v or 0.0
    dirty = true
end)
mp.observe_property("sub-pos", "number", function(_, v)
    state.sub_pos = v or 100
    dirty = true
end)
mp.observe_property("audio-delay", "number", function(_, v)
    state.audio_delay = v or 0.0
    dirty = true
end)
mp.observe_property("brightness", "number", function(_, v) state.brightness = v or 0; dirty = true end)
mp.observe_property("contrast", "number", function(_, v) state.contrast = v or 0; dirty = true end)
mp.observe_property("saturation", "number", function(_, v) state.saturation = v or 0; dirty = true end)
mp.observe_property("gamma", "number", function(_, v) state.gamma = v or 0; dirty = true end)
mp.observe_property("video-rotate", "number", function(_, v) state.rotate = v or 0; dirty = true end)
mp.observe_property("ab-loop-a", "number", function(_, v) state.ab_a = v; dirty = true end)
mp.observe_property("ab-loop-b", "number", function(_, v) state.ab_b = v; dirty = true end)

-- ------------------------------------------------------------------------------
-- Win32 Native Window Drag & Out-of-Bounds Slider Helper (LuaJIT FFI)
-- Enables 100% conflict-free coexistence of:
--   1) Native Win11 border resizing (border=yes + title-bar=no)
--   2) Butter-smooth 120/240Hz free slider dragging (window-dragging=no)
--   3) Smooth 120Hz window dragging on topbar / welcome / video blank canvas
-- ------------------------------------------------------------------------------

local win_ffi = nil
do
    local ok_ffi, ffi = pcall(require, "ffi")
    if ok_ffi and ffi and jit and jit.os == "Windows" then
        local ok_def = pcall(function()
            ffi.cdef[[
                typedef struct { long left, top, right, bottom; } lg_RECT;
                typedef struct { long x, y; } lg_POINT;
                typedef int (__stdcall *lg_ENUMWNDPROC)(void* hwnd, intptr_t lParam);
                unsigned long GetCurrentProcessId(void);
                unsigned long GetWindowThreadProcessId(void* hWnd, unsigned long* lpdwProcessId);
                int EnumWindows(lg_ENUMWNDPROC lpEnumFunc, intptr_t lParam);
                int IsWindowVisible(void* hWnd);
                int GetClassNameA(void* hWnd, char* lpClassName, int nMaxCount);
                int GetWindowRect(void* hWnd, lg_RECT* lpRect);
                int GetCursorPos(lg_POINT* lpPoint);
                int ScreenToClient(void* hWnd, lg_POINT* lpPoint);
                short GetAsyncKeyState(int vKey);
                int SetWindowPos(void* hWnd, void* hWndInsertAfter, int X, int Y, int cx, int cy, unsigned int uFlags);
            ]]
        end)
        if ok_def then
            local ok_u, user32 = pcall(ffi.load, "user32")
            local ok_k, kernel32 = pcall(ffi.load, "kernel32")
            if ok_u and ok_k then
                local cached_hwnd = nil
                local my_pid = kernel32.GetCurrentProcessId()
                local cls_buf = ffi.new("char[32]")
                local pid_buf = ffi.new("unsigned long[1]")
                local pt_buf  = ffi.new("lg_POINT")
                local rc_buf  = ffi.new("lg_RECT")

                local function find_hwnd()
                    if cached_hwnd ~= nil and user32.IsWindowVisible(cached_hwnd) ~= 0 then
                        return cached_hwnd
                    end
                    local found = nil
                    local cb = ffi.cast("lg_ENUMWNDPROC", function(h, _)
                        if user32.IsWindowVisible(h) ~= 0 then
                            user32.GetWindowThreadProcessId(h, pid_buf)
                            if pid_buf[0] == my_pid then
                                local n = user32.GetClassNameA(h, cls_buf, 31)
                                if n > 0 and ffi.string(cls_buf, n) == "mpv" then
                                    found = h
                                    return 0
                                end
                            end
                        end
                        return 1
                    end)
                    user32.EnumWindows(cb, 0)
                    cb:free()
                    cached_hwnd = found
                    return found
                end

                win_ffi = {
                    find_hwnd = find_hwnd,
                    cursor_pos = function()
                        if user32.GetCursorPos(pt_buf) ~= 0 then
                            return tonumber(pt_buf.x), tonumber(pt_buf.y)
                        end
                        return nil, nil
                    end,
                    client_cursor = function()
                        local h = find_hwnd()
                        if h ~= nil and user32.GetCursorPos(pt_buf) ~= 0 then
                            user32.ScreenToClient(h, pt_buf)
                            return tonumber(pt_buf.x), tonumber(pt_buf.y)
                        end
                        return nil, nil
                    end,
                    window_rect = function()
                        local h = find_hwnd()
                        if h ~= nil and user32.GetWindowRect(h, rc_buf) ~= 0 then
                            return tonumber(rc_buf.left), tonumber(rc_buf.top),
                                   tonumber(rc_buf.right - rc_buf.left), tonumber(rc_buf.bottom - rc_buf.top)
                        end
                        return nil
                    end,
                    move_window = function(x, y)
                        local h = find_hwnd()
                        if h ~= nil then
                            -- SWP_NOSIZE (0x0001) | SWP_NOZORDER (0x0004) | SWP_NOACTIVATE (0x0010) | SWP_ASYNCWINDOWPOS (0x4000)
                            -- Async flag prevents Lua thread from stalling synchronously on the 60fps VO/D3D11 thread!
                            user32.SetWindowPos(h, nil, math.floor(x + 0.5), math.floor(y + 0.5), 0, 0, 0x4015)
                            return true
                        end
                        return false
                    end,
                    lbutton_down = function()
                        return bit.band(user32.GetAsyncKeyState(0x01), 0x8000) ~= 0
                    end,
                }
            end
        end
    end
end

local win_drag = nil -- { sx0, sy0, wx0, wy0, pending_restore, ratio_x, ratio_y, last_nx, last_ny, paused_aurora }
boot.drag_phys_lbtn = false

local function end_smooth_window_drag()
    local d = win_drag
    win_drag = nil
    if d and d.paused_aurora and state.idle and not state.has_media then
        pcall(mp.set_property_bool, "pause", false)
    end
end

local function begin_smooth_window_drag(immediate)
    if state.fullscreen then return false end
    if not win_ffi then
        mp.command("begin-vo-dragging")
        return true
    end
    local sx, sy = win_ffi.cursor_pos()
    local wx, wy, ww, wh = win_ffi.window_rect()
    if not sx or not wx then return false end

    local pause_idle = (immediate == true) and state.idle and (not state.has_media)
    if pause_idle then
        -- Pause 60fps virtual aurora playback during drag so D3D11/VO thread never contends with DWM move
        pcall(mp.set_property_bool, "pause", true)
    end

    if state.maximized then
        -- Unmaximize gracefully on first move and re-anchor top area under cursor
        local rx = (ww > 0) and math.max(0.15, math.min(0.85, (sx - wx) / ww)) or 0.5
        local ry = math.max(12, math.min(48, sy - wy))
        win_drag = {
            sx0 = sx, sy0 = sy, wx0 = wx, wy0 = wy,
            pending_restore = true, ratio_x = rx, off_y = ry,
            started = immediate == true,
            last_nx = wx, last_ny = wy,
            paused_aurora = pause_idle,
        }
    else
        win_drag = {
            sx0 = sx, sy0 = sy, wx0 = wx, wy0 = wy,
            pending_restore = false, started = immediate == true,
            last_nx = wx, last_ny = wy,
            paused_aurora = pause_idle,
        }
    end
    wake_anim_loop()
    return true
end

-- 启动加载遮罩层也能拖动窗口：暴露现有平滑 Win32 拖窗启动逻辑
ctx.begin_drag = function(mx, my)
    if state.fullscreen then
        return false
    end
    local started = begin_smooth_window_drag(false)
    if not started then
        pcall(mp.command, "begin-vo-dragging")
        return true
    end
    return started
end

local function step_smooth_window_drag()
    if not win_drag or not win_ffi then return false end
    if not win_ffi.lbutton_down() then
        end_smooth_window_drag()
        state.mouse_down = false
        return false
    end
    local sx, sy = win_ffi.cursor_pos()
    if not sx then return false end

    if not win_drag.started then
        local dx = sx - win_drag.sx0
        local dy = sy - win_drag.sy0
        if (dx * dx + dy * dy) <= 9 then
            return true
        end
        win_drag.started = true
        if state.idle and not state.has_media and not win_drag.paused_aurora then
            win_drag.paused_aurora = true
            pcall(mp.set_property_bool, "pause", true)
        end
    end

    if win_drag.pending_restore then
        win_drag.pending_restore = false
        mp.set_property_bool("window-maximized", false)
        local wx, wy, ww, _ = win_ffi.window_rect()
        if wx and ww then
            local nx = math.floor(sx - ww * (win_drag.ratio_x or 0.5))
            local ny = math.floor(sy - (win_drag.off_y or 24))
            win_ffi.move_window(nx, ny)
            win_drag.sx0, win_drag.sy0 = sx, sy
            win_drag.wx0, win_drag.wy0 = nx, ny
            win_drag.last_nx, win_drag.last_ny = nx, ny
        end
        return true
    end

    local nx = win_drag.wx0 + (sx - win_drag.sx0)
    local ny = win_drag.wy0 + (sy - win_drag.sy0)
    if nx ~= win_drag.last_nx or ny ~= win_drag.last_ny then
        win_drag.last_nx, win_drag.last_ny = nx, ny
        win_ffi.move_window(nx, ny)
    end
    return true
end

local function handle_pointer_move(nx, ny, hover)
    if nx == nil or ny == nil then return end
    if hover ~= nil then
        state.mouse_in_window = hover
    else
        state.mouse_in_window = true
    end
    if win_drag then
        step_smooth_window_drag()
        return
    end
    if nx ~= state.mx or ny ~= state.my then
        state.mx = nx
        state.my = ny
        if state.mouse_in_window then
            touch_activity()
        end

        -- Handle ongoing drag on any UI slider/seekbar/volume control immediately
        if state.mouse_down and state.active_drag_region and state.active_drag_region.on_drag then
            state.active_drag_moved = true
            state.active_drag_region.on_drag(nx, ny)
        elseif blank_down and state.mouse_down then
            local dx = nx - blank_down.x
            local dy = ny - blank_down.y
            local thresh = state.has_media and 25 or 9
            if (dx * dx + dy * dy) > thresh then
                blank_down = nil
                begin_smooth_window_drag(true)
            end
        end
        dirty = true
    end
end

-- Synchronous MOUSE_MOVE binding guarantees butter-smooth 120/240Hz free slider dragging
mp.add_forced_key_binding("MOUSE_MOVE", "lg-mouse-move", function()
    local mx, my = mp.get_mouse_pos()
    handle_pointer_move(mx, my, true)
end)

mp.observe_property("mouse-pos", "native", function(_, pos)
    if type(pos) ~= "table" then return end
    local nx, ny = pos.x or -1000, pos.y or -1000
    local hover = pos.hover == true
    if hover ~= state.mouse_in_window then
        state.mouse_in_window = hover
        dirty = true
    end
    handle_pointer_move(nx, ny, hover)
end)

-- ------------------------------------------------------------------------------
-- Mouse & Keyboard Event Dispatch
-- ------------------------------------------------------------------------------

local function cleanup_drag_state(r, mx, my)
    if state.mod_drag == nil and state.float_win_drag == nil then
        return
    end
    if not r or type(r.on_up) ~= "function" then
        local dm = get_drawer_modules()
        if dm and type(dm.finish_drag) == "function" then
            pcall(dm.finish_drag, state, actions, mx, my)
        end
    end
    state.mod_drag = nil
    state.float_win_drag = nil
    dirty = true
end

local function on_mbtn_left(tbl)
    local ev = tbl and tbl.event or "press"
    local mx, my = state.mx, state.my

    if ev == "down" then
        touch_activity()
        state.mouse_down = true
        boot.drag_phys_lbtn = (win_ffi ~= nil) and win_ffi.lbutton_down() or false
        win_drag = nil
        local r = hit:find(mx, my)

        -- Clicking outside an open context menu dismisses it cleanly
        if state.menu_open and (not r or r.z < 90) then
            state.menu_open = false
            state.menu_tree = nil
            state.menu_path = {}
            state.menu_scroll = {}
            blank_down = nil
            state.active_drag_region = nil
            dirty = true
            return
        end

        if state.pl_search_active and (not r or r.id ~= "drawer_pl_search_box") then
            set_pl_search_active(false)
        end

        if r then
            if r.data and r.data.window_drag then
                -- Start smooth FFI window drag after 4px move (preserves double-click maximize!)
                begin_smooth_window_drag(false)
                return
            end
            state.active_drag_region = r
            state.active_drag_moved = false
            if r.on_drag then
                state.drag_target = r.id or "slider"
            end
            if r.on_down then
                r.on_down(mx, my)
            end
            dirty = true
        else
            -- Empty canvas press: wait to see if user drags (move window) or clicks (toggle pause)
            blank_down = { x = mx, y = my, t = mp.get_time() }
        end

    elseif ev == "up" then
        local was_win_drag = (win_drag ~= nil and win_drag.started)
        end_smooth_window_drag()
        local r = state.active_drag_region
        local moved = state.active_drag_moved
        state.mouse_down = false
        state.active_drag_region = nil
        state.active_drag_moved = false
        state.drag_target = nil

        if was_win_drag then
            blank_down = nil
            cleanup_drag_state(r, mx, my)
            dirty = true
            return
        end

        if r then
            if r.on_up then
                r.on_up(mx, my)
            end
            local cur = hit:find(mx, my)
            if (not moved) and cur and cur.id == r.id and r.on_click then
                -- Generic UI click bus (dock_* / drawer_* buttons). Played before
                -- dispatch so a control with its own jingle always wins the cut.
                local cs = ui_sfx.click_sound(cur.id)
                if cs then ui_sfx.play(state, cs) end
                r.on_click(mx, my)
            end
            dirty = true
        elseif blank_down then
            local dx = mx - blank_down.x
            local dy = my - blank_down.y
            blank_down = nil
            if (dx * dx + dy * dy) <= 25 then
                -- An open drawer always closes on a click elsewhere, even on the
                -- idle hero page (where there is no media to pause).
                if state.drawer_open then
                    state.last_drawer_tab = state.drawer_tab or state.last_drawer_tab or "playlist"
                    state.drawer_open = false
                    set_pl_search_active(false)
                    sync_playlist_keys()
                elseif state.has_media then
                    actions:toggle_pause()
                    boot.last_click_pause_time = mp.get_time()
                end
                dirty = true
            end
        end
        cleanup_drag_state(r, mx, my)
    end
end

local function on_mbtn_dbl()
    touch_activity()
    local r = hit:find(state.mx, state.my)
    if r and r.on_dbl then
        r.on_dbl(state.mx, state.my)
        dirty = true
        return
    end
    if r and r.z >= 10 then
        return
    end
    if state.has_media then
        -- Undo accidental single-click pause that preceded the double-click
        if (mp.get_time() - boot.last_click_pause_time) < 0.38 then
            mp.commandv("cycle", "pause")
        end
        actions:toggle_fullscreen()
    elseif state.idle then
        actions:toggle_maximize()
    end
    dirty = true
end

-- Permanent stable MBTN_LEFT capture (zero-conflict with window-dragging=no + FFI smooth drag)
mp.add_forced_key_binding("MBTN_LEFT", "lg-mbtn-left", on_mbtn_left, { complex = true })
mp.add_forced_key_binding("MBTN_LEFT_DBL", "lg-mbtn-dbl", on_mbtn_dbl)

-- Script messages wired from input.conf
mp.register_script_message("lg-context-menu", function()
    if boot.ensure_boot_ready_sync then pcall(boot.ensure_boot_ready_sync) end
    if state.web_panel then
        -- 模态面板打开时右键只负责收起面板，不叠加右键 context_menu
        close_web_panel()
        dirty = true
        return
    end
    if state.menu_open then
        state.menu_open = false
        state.menu_tree = nil
        state.menu_path = {}
        state.menu_scroll = {}
    else
        local r = hit:find(state.mx, state.my)
        if r and type(r.on_rclick) == "function" then
            r.on_rclick(state.mx, state.my)
        else
            open_menu(state.mx, state.my)
        end
    end
    dirty = true
end)

local function has_wheel_handler(r)
    return type(r.on_wheel) == "function"
end

mp.register_script_message("lg-wheel-up", function()
    touch_activity()
    local r = hit:find_matching(state.mx, state.my, has_wheel_handler)
    if r then
        r.on_wheel(1)
    elseif state.has_media then
        actions:add_volume(5)
    end
    dirty = true
end)

mp.register_script_message("lg-wheel-down", function()
    touch_activity()
    local r = hit:find_matching(state.mx, state.my, has_wheel_handler)
    if r then
        r.on_wheel(-1)
    elseif state.has_media then
        actions:add_volume(-5)
    end
    dirty = true
end)

mp.register_script_message("lg-toggle-pause", function() if state.has_media then actions:toggle_pause() end end)
mp.register_script_message("lg-seek", function(s) if state.has_media then actions:seek(tonumber(s) or 0) end end)
mp.register_script_message("lg-frame-step", function() if state.has_media then actions:frame_step() end end)
mp.register_script_message("lg-frame-back-step", function() if state.has_media then actions:frame_back_step() end end)
mp.register_script_message("lg-playlist-prev", function() actions:playlist_prev() end)
mp.register_script_message("lg-playlist-next", function() actions:playlist_next() end)
mp.register_script_message("lg-volume", function(d) actions:add_volume(tonumber(d) or 0) end)
mp.register_script_message("lg-toggle-mute", function() actions:toggle_mute() end)
mp.register_script_message("lg-cycle-audio", function() actions:cycle_audio() end)
mp.register_script_message("lg-toggle-audio-viz", function() actions:toggle_audio_viz() end)
mp.register_script_message("lg-speed-step", function(d) actions:step_speed(tonumber(d) or 0) end)
mp.register_script_message("lg-speed-reset", function() actions:reset_speed() end)
mp.register_script_message("lg-toggle-sub", function() actions:toggle_sub() end)
mp.register_script_message("lg-cycle-sub", function() actions:cycle_sub() end)
mp.register_script_message("lg-sub-scale", function(d) actions:add_sub_scale(tonumber(d) or 0) end)
mp.register_script_message("lg-sub-delay", function(d) actions:add_sub_delay(tonumber(d) or 0) end)
mp.register_script_message("lg-toggle-fullscreen", function() actions:toggle_fullscreen() end)
mp.register_script_message("lg-toggle-ontop", function() actions:toggle_ontop() end)
mp.register_script_message("lg-toggle-mini", function() actions:toggle_mini_mode() end)
mp.register_script_message("lg-cycle-rotate", function() actions:cycle_rotate() end)
mp.register_script_message("lg-cycle-aspect", function() actions:cycle_aspect() end)
mp.register_script_message("lg-ab-loop", function()
    if not state.has_media then return end
    actions:toggle_ab_loop()
end)
mp.register_script_message("lg-screenshot", function() actions:screenshot("video") end)
mp.register_script_message("lg-screenshot-window", function() actions:screenshot("window") end)
mp.register_script_message("lg-toggle-gif-record", function() actions:toggle_gif_record() end)

mp.register_script_message("lg-toggle-drawer", function(tab)
    if tab == "controls" then tab = "tracks" end
    if tab == "" then tab = nil end
    toggle_drawer(tab)
end)

mp.register_script_message("lg-escape", function()
    if boot.ensure_boot_ready_sync then pcall(boot.ensure_boot_ready_sync) end
    if state.shortcut_manager_open then
        state.shortcut_manager_open = false
        if keybind and type(keybind.end_capture) == "function" then
            pcall(keybind.end_capture, keybind)
        end
    elseif state.web_panel then
        close_web_panel()
    elseif state.pl_search_active then
        set_pl_search_active(false)
    elseif state.menu_open then
        state.menu_open = false
        state.menu_tree = nil
        state.menu_path = {}
        state.menu_scroll = {}
    elseif state.drawer_open then
        state.last_drawer_tab = state.drawer_tab or state.last_drawer_tab or "playlist"
        state.drawer_open = false
        sync_playlist_keys()
    elseif state.fullscreen then
        actions:toggle_fullscreen()
    end
    dirty = true
end)

mp.register_script_message("lg-open-files", function()
    sfx_dialogs.open_files(function(paths)
        if paths and #paths > 0 then actions:load_files(paths, false) end
    end)
end)

mp.register_script_message("lg-open-folder", function()
    sfx_dialogs.open_folder(function(paths)
        if paths and #paths > 0 then actions:load_files(paths, false) end
    end)
end)

mp.register_script_message("lg-open-url", function()
    sfx_dialogs.open_url(function(u)
        if u and u ~= "" then web_open(u) end
    end)
end)

-- 原生弹幕开关（input.conf 的 D 键转发到这里；必须与 ctx.danmaku_toggle 同一入口）
mp.register_script_message("lg-danmaku-toggle", function() danmaku_toggle() end)
-- 网站 CC 字幕菜单（input.conf 的 Shift+C）
mp.register_script_message("lg-web-cc-menu", function() web_cc_menu() end)

mp.register_script_message("lg-open-advanced", function(tab)
    actions:open_advanced_settings(tab or "video")
end)

mp.register_script_message("lg-shortcuts", function()
    open_shortcut_manager()
end)

mp.register_script_message("lg-quit", function()
    actions:quit()
end)

-- 高品质音频脚本入口：`lg-audio <key> <value...>` 统一转发给引擎。
-- 多参数值以空格重组，既支持 unquoted 的 "Classic V" 也保留带引号的完整路径。
mp.register_script_message("lg-audio", function(key, ...)
    if not audio or type(audio.handle_command) ~= "function" then return end
    local argc = select("#", ...)
    local value = nil
    if argc == 1 then
        value = ...
    elseif argc > 1 then
        local parts = {}
        for i = 1, argc do
            parts[#parts + 1] = tostring(select(i, ...))
        end
        local key_low = string.lower(tostring(key or ""))
        if key_low == "eqgain" or key_low == "set_eq_band" then
            value = table.concat(parts, ",")
        else
            value = table.concat(parts, " ")
        end
    end
    local ok, err = pcall(audio.handle_command, audio, tostring(key or ""), value)
    if not ok then
        msg.error("[audio] handle_command failed: " .. tostring(err))
    end
    request_redraw()
end)

local function parse_ui_pref_bool(v)
    if type(v) == "boolean" then return v end
    if type(v) == "number" then
        if v == 1 then return true end
        if v == 0 then return false end
        return nil
    end
    if type(v) == "string" then
        local s = v:lower():match("^%s*(.-)%s*$") or ""
        if s == "true" or s == "yes" or s == "on" or s == "1" then return true end
        if s == "false" or s == "no" or s == "off" or s == "0" then return false end
    end
    return nil
end

mp.register_script_message("lg-sync-ui-pref", function(key, val)
    local nv = tonumber(val)
    if key == "recent_history" then
        local enabled = parse_ui_pref_bool(val)
        if enabled ~= nil then
            state.recent_history = enabled
            if enabled then
                actions:load_recent()
            else
                state.recent = {}
            end
            actions:save_ui_prefs()
        end
    elseif key == "keepaspect" then
        local preserve = parse_ui_pref_bool(val)
        if preserve ~= nil then
            state.preserve_aspect = preserve
            state.stretch_mode = not preserve
            sync_video_rect()
            actions:save_ui_prefs()
        end
    elseif key == "screenshot_conflict" then
        local m = type(val) == "string" and val:lower():match("^%s*(.-)%s*$") or ""
        if m == "rename" or m == "skip" or m == "overwrite" then
            state.screenshot_conflict = m
            actions:save_ui_prefs()
        end
    elseif key == "blur_str" and nv then
        state.blur_str = math.max(0.0, math.min(1.8, nv))
    elseif key == "refract_str" and nv then
        state.refract_str = math.max(0.0, math.min(1.8, nv))
    elseif key == "glass_opacity" and nv then
        state.glass_opacity = math.max(0.15, math.min(1.0, nv))
    elseif key == "ui_autohide_sec" and nv then
        state.ui_autohide_sec = math.max(0.5, math.min(10.0, nv))
        pcall(mp.set_property_number, "cursor-autohide", math.floor(state.ui_autohide_sec * 1000 + 0.5))
    elseif key == "ui_font" then
        local f = (val == "__default__" or val == nil) and "" or tostring(val)
        state.ui_font = f
        if actions and type(actions.apply_typography) == "function" then
            actions:apply_typography()
        end
    elseif key == "ui_font_size" and nv then
        state.ui_font_size = math.max(10, math.min(28, math.floor(nv + 0.5)))
        if actions and type(actions.apply_typography) == "function" then
            actions:apply_typography()
        end
    elseif key == "ui_charset" and nv then
        state.ui_charset = math.max(0, math.min(255, math.floor(nv + 0.5)))
        if actions and type(actions.apply_typography) == "function" then
            actions:apply_typography()
        end
    elseif key == "perf_mode" then
        local m = tostring(val or "auto"):lower()
        if m == "quality" then m = "high" end
        if m == "auto" or m == "high" or m == "balanced" or m == "lite" then
            state.perf_mode = m
            sync_perf_mode(m, "ipc sync")
        end
    elseif key == "custom" then
        local dm = get_drawer_modules()
        if dm and type(dm.move_to_custom) == "function" then
            dm.move_to_custom(state, actions, tostring(val or "video_eq"))
        end
    elseif key == "float" then
        local dm = get_drawer_modules()
        if dm and type(dm.detach_to_float) == "function" then
            dm.detach_to_float(state, actions, tostring(val or "video_eq"),
                math.floor(state.w * 0.35), math.floor(state.h * 0.25))
        end
    elseif key == "pl_expand" then
        local idx = tonumber(val) or 1
        state.pl_expanded = state.pl_expanded or {}
        state.pl_expanded[idx] = not state.pl_expanded[idx]
    elseif key == "reload_prefs" then
        actions:load_ui_prefs()
        sync_perf_mode(state.perf_mode, "reload prefs")
        sync_video_rect()
        if state.recent_history then
            actions:load_recent()
        else
            state.recent = {}
        end
    end
    dirty = true
    wake_anim_loop()
end)

-- External test hook for automated multi-scene visual verification
mp.register_script_message("lg-debug-set", function(key, val)
    if key == "webopen" then
        -- 测试钩子：走真实的网页直连流程（规范化 → 载入 → 探测 → 按钮）
        web_open(tostring(val or ""))
        return
    elseif key == "web" then
        -- 测试钩子：模拟"当前媒体是网页直连"，用于验证底部按钮布局
        state.web_site = (val ~= "off") and tostring(val) or nil
        state.web_url = state.web_site and ("https://www." .. (state.web_site == "youtube" and "youtube.com/watch?v=dQw4w9WgXcQ" or "bilibili.com/video/BV1GJ411x7h7/")) or nil
        web_refresh_caps()
        request_redraw()
    elseif key == "drawer" then
        state.drawer_open = (val ~= "off" and val ~= "false" and val ~= "0")
        if boot.TAB_INDEX[val] ~= nil then
            state.drawer_tab = val
            state.last_drawer_tab = val
            anim:snap("drawer_tab_x", boot.TAB_INDEX[val])
        end
        anim:snap("drawer_slide", state.drawer_open and 1.0 or 0.0)
        if state.drawer_open and state.drawer_tab == "audio" and val == "audio" then
            refresh_audio_devices(true)
        end
        sync_playlist_keys()
    elseif key == "menu" then
        if val == "on" then
            open_menu(math.floor(state.w * 0.42), math.floor(state.h * 0.22))
            anim:snap("menu_alpha", 1.0)
        else
            state.menu_open = false
            state.menu_tree = nil
            state.menu_path = {}
            anim:snap("menu_alpha", 0.0)
        end
    elseif key == "submenu" then
        local idx = tonumber(val) or 1
        if not state.menu_open then
            open_menu(math.floor(state.w * 0.25), math.floor(state.h * 0.14))
            anim:snap("menu_alpha", 1.0)
        end
        state.menu_path = { [1] = idx }
        state.menu_scroll = { [0] = 0, [1] = 0, [2] = 0 }
    elseif key == "search" then
        state.pl_search_query = tostring(val or "")
        state.drawer_scroll = 0
    elseif key == "toast" then
        show_toast("vol_high", val or "音量 85%", "RTX 4070 液态玻璃", 0.85, 5.0)
        anim:snap("toast_alpha", 1.0)
    elseif key == "ui" then
        state.ui_visible = (val ~= "off")
        anim:snap("ui_alpha", state.ui_visible and 1.0 or 0.0)
        anim:snap("dock_y", state.ui_visible and 1.0 or 0.0)
        anim:snap("top_y", state.ui_visible and 1.0 or 0.0)
    elseif key == "mouse" then
        local x, y = tostring(val):match("^([%-%d%.]+),([%-%d%.]+)$")
        if x and y then
            state.mx = tonumber(x)
            state.my = tonumber(y)
            state.mouse_in_window = true
            touch_activity()
        end
    elseif key == "sfx" then
        -- automated verification hook: force the easter-egg sound theme on/off
        -- (mirrors the emblem click, including the toggle jingle)
        local want = (val == "on" or val == "1" or val == "true")
        if state.sfx_enabled ~= want then toggle_sfx_theme() end
    elseif key == "info" then
        -- dumps the sampled media-info rows so the drawer card content can be
        -- verified without scrolling/screenshotting it
        collect_media_info()
        local rs = state.info_rows or {}
        for i = 1, #rs do
            msg.warn(string.format("[info] %-22s %s", tostring(rs[i].label), tostring(rs[i].value)))
        end
        msg.warn(string.format("[info] total=%d", #rs))
    elseif key == "hitdump" then
        -- dumps the live hit registry so click-driven tests need no geometry math
        local regs = (type(hit.regions) == "table") and hit.regions or {}
        for i = 1, #regs do
            local r = regs[i]
            msg.warn(string.format("[hit] %-24s x=%.1f y=%.1f w=%.1f h=%.1f z=%s pill=%s btn=%s",
                tostring(r.id), tonumber(r.x) or -1, tonumber(r.y) or -1,
                tonumber(r.w) or -1, tonumber(r.h) or -1, tostring(r.z),
                tostring(type(r.pill) == "table" and "tbl" or r.pill),
                tostring(ui_sfx.is_button_region(r))))
        end
        msg.warn(string.format("[hit] total=%d sfx=%s", #regs, tostring(state.sfx_enabled)))
    elseif key == "tooltip" then
        if val and val ~= "off" then
            state.tooltip.id = "debug_tt"
            state.tooltip.text = val
            state.tooltip.ax = state.mx - 18
            state.tooltip.ay = state.my - 18
            state.tooltip.aw = 36
            state.tooltip.ah = 36
            state.tooltip.hover_since = mp.get_time() - 1.0
            state.tooltip.positioned = false
            anim:snap("tt_a", 1.0)
        else
            state.tooltip.id = nil
            state.tooltip.text = ""
            anim:snap("tt_a", 0.0)
        end
    elseif key == "perf" then
        actions:set_perf_mode(val, true)
    elseif key == "uifont" then
        actions:set_ui_font((val == "default" or val == "__default__") and "" or val, true)
    elseif key == "uifontsize" then
        actions:set_ui_font_size(tonumber(val) or 14, true)
    elseif key == "uicharset" then
        actions:set_ui_charset(tonumber(val) or 1, true)
    elseif key == "custom" then
        local dm = get_drawer_modules()
        if dm and type(dm.move_to_custom) == "function" then
            dm.move_to_custom(state, actions, tostring(val or "video_eq"))
        end
    elseif key == "float" then
        local dm = get_drawer_modules()
        if dm and type(dm.detach_to_float) == "function" then
            dm.detach_to_float(state, actions, tostring(val or "video_eq"),
                math.floor(state.w * 0.35), math.floor(state.h * 0.25))
        end
    elseif key == "dockback" then
        local dm = get_drawer_modules()
        if dm and type(dm.dock_back) == "function" then
            dm.dock_back(state, actions, tostring(val or "video_eq"))
        end
    elseif key == "pl_expand" then
        local idx = tonumber(val) or 1
        state.pl_expanded = state.pl_expanded or {}
        local it = (type(state.playlist) == "table") and state.playlist[idx] or nil
        local fn_str = (type(it) == "table" and type(it.filename) == "string") and it.filename or ""
        local exp_key = (fn_str ~= "" and fn_str) or ("idx:" .. tostring(idx))
        if state.pl_expanded[exp_key] then
            state.pl_expanded[exp_key] = nil
        else
            state.pl_expanded[exp_key] = true
        end
    end
    dirty = true
end)

-- ------------------------------------------------------------------------------
-- Main 60fps Frame Loop (Auto-sleeps when UI is idle & settled)
-- ------------------------------------------------------------------------------

local function update_animation_targets(now)
    -- Auto-hide UI after 1.8s (configurable) of mouse stillness during active video playback
    local hovered = state.mouse_in_window and hit:find(state.mx, state.my) or nil
    local keep_ui = state.idle
        or state.is_audio_only
        or state.pause
        or state.drawer_open
        or state.menu_open
        or state.mouse_down
        or (state.active_drag_region ~= nil)
        or (state.mod_drag ~= nil)
        or (state.float_win_drag ~= nil)
        or state.shortcut_manager_open
        or state.web_panel

    local hide_sec = tonumber(state.ui_autohide_sec) or 1.8
    if hide_sec < 0.5 then hide_sec = 0.5 end
    local idle_elapsed = now - (state.last_activity or now)

    if keep_ui then
        state.ui_visible = true
        if state.mouse_down or state.active_drag_region ~= nil
            or state.mod_drag ~= nil or state.float_win_drag ~= nil then
            state.last_activity = now
        end
    elseif (not state.mouse_in_window and idle_elapsed >= math.min(0.6, hide_sec))
        or (idle_elapsed >= hide_sec) then
        if state.ui_visible then
            state.ui_visible = false
            dirty = true
            wake_anim_loop()
        end
    end

    if not state.ui_visible then
        hovered = nil
    end

    local show_chrome = state.ui_visible and 1.0 or 0.0
    anim:set("ui_alpha", show_chrome)
    anim:set("dock_y", show_chrome)
    anim:set("top_y", show_chrome)
    anim:set("drawer_slide", state.drawer_open and 1.0 or 0.0)
    anim:set("drawer_tab_x", boot.TAB_INDEX[state.drawer_tab] or 0)
    anim:set("menu_alpha", state.menu_open and 1.0 or 0.0)
    local welcome_target = ((state.idle and not state.has_media)
        or (state.has_media and state.is_audio_only and not state.audio_viz)) and 1.0 or 0.0
    anim:set("welcome_alpha", welcome_target)

    -- Drawer lifecycle sounds (easter egg): the door opens/closes with the panel,
    -- whichever path moved it (topbar 进阶工具, dock, F5-F8, Esc, blank click).
    local drawer_now = state.drawer_open and true or false
    if drawer_now ~= last_drawer_open then
        last_drawer_open = drawer_now
        ui_sfx.play(state, drawer_now and "drawerop" or "drawercl")
    end

    -- Hover chirp: fires once per *new* button, never while dragging, and never
    -- when the pointer merely drops onto a background catcher (dock_bg/drawer_bg).
    local hover_id = nil
    if hovered and ui_sfx.is_button_region(hovered) then
        hover_id = hovered.id
    end
    if hover_id ~= last_hover_sfx_id then
        msg.verbose(string.format("[sfx] hover edge %s -> %s",
            tostring(last_hover_sfx_id), tostring(hover_id)))
        last_hover_sfx_id = hover_id
        if hover_id and state.sfx_enabled and not state.mouse_down and state.drag_target == nil then
            ui_sfx.play(state, "hover")
        end
    end

    -- Hidden bottom-left "Eye" emblem: flat & nearly invisible at rest, lifts to
    -- a clear sapphire glow while hovered. Idle hero only, so it never leaks into
    -- normal video playback.
    local on_eye = hovered ~= nil and hovered.id == "lg_welcome_eye"
        and state.idle and not state.has_media
    anim:set("eye_a", on_eye and 1.0 or 0.0)

    -- Drawer corner emblem: same reveal, stays latched once the theme was armed
    local on_eye_d = hovered ~= nil and hovered.id == "lg_drawer_eye"
        and state.sfx_ever == true
    anim:set("eye_d_a", on_eye_d and 1.0 or 0.0)

    -- Toast expiration
    if state.toast.active and now >= (state.toast.expire_at or 0) then
        state.toast.active = false
        anim:set("toast_alpha", 0.0)
    end

    -- Volume & seekbar expansion springs (canonical dock_* IDs)
    local over_vol = (hovered and hovered.id and (hovered.id == "dock_volume" or hovered.id == "dock_vol_slider"))
        or state.drag_target == "volume"
    anim:set("vol_expand", over_vol and 1.0 or 0.0)

    local over_seek = (hovered and hovered.id == "dock_seek") or state.drag_target == "seek"
    anim:set("seek_expand", over_seek and 1.0 or 0.0)
    anim:set("thumb_alpha", (over_seek and state.has_media and state.duration > 0) and 1.0 or 0.0)
    if not over_seek then
        state.hover_seek.active = false
    end

    -- Smooth Liquid Glass Tooltip linger & slide-tracking
    local tt = state.tooltip
    local show_tt = false
    if hovered and hovered.tooltip and hovered.tooltip ~= ""
        and state.mouse_in_window and not state.menu_open and not state.mouse_down and state.drag_target == nil then
        if tt.id ~= hovered.id then
            local already_visible = anim:get("tt_a") > 0.25
            tt.id = hovered.id
            tt.text = hovered.tooltip
            tt.ax, tt.ay, tt.aw, tt.ah = hovered.x, hovered.y, hovered.w, hovered.h
            -- Instant handoff when sliding between neighboring buttons; 0.24s linger on initial hover
            tt.hover_since = already_visible and (now - 0.30) or now
            if not already_visible then
                tt.positioned = false
            end
        else
            tt.text = hovered.tooltip
            tt.ax, tt.ay, tt.aw, tt.ah = hovered.x, hovered.y, hovered.w, hovered.h
        end
        if (now - (tt.hover_since or now)) >= 0.24 then
            show_tt = true
        end
    elseif tt.id ~= "debug_tt" then
        tt.id = nil
    else
        show_tt = (tt.text ~= nil and tt.text ~= "")
    end
    anim:set("tt_a", show_tt and 1.0 or 0.0)

    -- Smooth 6-axis liquid hover pill tracking across controls
    if hovered and hovered.pill and state.mouse_in_window then
        local p = hovered.pill
        if anim:get("hv_a") < 0.04 then
            anim:snap("hv_x", p.x)
            anim:snap("hv_y", p.y)
            anim:snap("hv_w", p.w)
            anim:snap("hv_h", p.h)
            anim:snap("hv_r", p.r or math.min(p.w, p.h) * 0.5)
        else
            anim:set("hv_x", p.x)
            anim:set("hv_y", p.y)
            anim:set("hv_w", p.w)
            anim:set("hv_h", p.h)
            anim:set("hv_r", p.r or math.min(p.w, p.h) * 0.5)
        end
        anim:set("hv_a", 1.0)
        boot.last_hovered_id = hovered.id
    else
        anim:set("hv_a", 0.0)
        boot.last_hovered_id = nil
    end

    -- Hero convex glass play/pause button springs
    local on_pb = (hovered ~= nil and hovered.id == "dock_play" and state.mouse_in_window)
    anim:set("pb_hov", on_pb and 1.0 or 0.0)
    local press_pb = (state.mouse_down == true
        and state.active_drag_region ~= nil
        and state.active_drag_region.id == "dock_play")
    anim:set("pb_press", press_pb and 1.0 or 0.0)

    -- 网页流活动（缓冲胶囊 / 解析中 / 直播徽标脉冲）保持高帧率动画循环
    if state.web_buffering == true or state.web_pending == true
        or (state.is_live == true and state.ui_visible == true) then
        wake_anim_loop()
    end
end

local function render_frame(now)
    hit:clear()
    state.slots = {}
    state.play_btn = nil

    local ass_base = ass_draw.new()
    local ass_pop  = ass_draw.new()
    local ass_menu = ass_draw.new()

    local startup_exclusive = state.startup_loading and not state.startup_loading_fading
    local startup_fading = state.startup_loading and state.startup_loading_fading

    if startup_exclusive then
        -- 分支 A：启动加载独占期 —— 仅渲染加载层到 base，pop/menu 保持空串，
        -- 且跳过逐帧 shader_bridge.push（仅首次推一次空槽），实现加载期 0 次渲染器缓存重建。
        state.slots = {}
        state.play_btn = nil
        state.hover_pill.x = 0
        state.hover_pill.y = 0
        state.hover_pill.w = 0
        state.hover_pill.h = 0
        state.hover_pill.r = 0
        state.hover_pill.a = 0
        if views.loading and type(views.loading.render) == "function" then
            views.loading.render(ass_base, hit, state, actions, ctx)
        end
        if not boot.loading_shader_cleared then
            boot.loading_shader_cleared = true
            pcall(shader_bridge.push, state, 0, false)
        end
    else
        if startup_fading then
            -- 分支 B：淡出期 —— 先铺底层真实 UI（欢迎页/顶栏/底栏）让液态玻璃在下方提前就位，
            -- 再把加载层画到 z=3 的 ass_menu，随 loading_alpha 1→0 丝滑消融露出完整界面。
            if views.welcome then views.welcome.render(ass_base, hit, state, actions, ctx) end
            if views.topbar  then views.topbar.render(ass_base, hit, state, actions, ctx) end
            if views.dock    then views.dock.render(ass_base, hit, state, actions, ctx) end
            if views.drawer  then views.drawer.render(ass_pop, hit, state, actions, ctx) end
            if views.toast   then views.toast.render(ass_pop, hit, state, actions, ctx) end
            if views.floating_panels and views.floating_panels.render then
                views.floating_panels.render(ass_pop, hit, state, actions, ctx)
            end
        elseif state.shortcut_manager_open and views.shortcut_manager and views.shortcut_manager.render then
            -- Modal shortcut manager owns the overlay exclusively: hide the other
            -- UI layers so the glass card sits on the dimmed video/aurora without
            -- background widgets showing through the list.
            views.shortcut_manager.render(ass_menu, hit, state, actions, ctx)
        elseif state.web_panel and views.web_panel and views.web_panel.render then
            -- 在线播放模态面板（弹幕设置滑块 / 清晰度 / 章节 / CC / 账号）独占 overlay，
            -- 不再借用右键 context_menu 渲染，因此左键打开时不会出现右键菜单样式。
            views.web_panel.render(ass_menu, hit, state, actions, ctx)
        elseif not state.shortcut_manager_open and not state.web_panel then
            -- Layer 1 (Base, z=1): Welcome/Stage -> Topbar -> Dock
            if views.welcome then views.welcome.render(ass_base, hit, state, actions, ctx) end
            if views.topbar  then views.topbar.render(ass_base, hit, state, actions, ctx) end
            if views.dock    then views.dock.render(ass_base, hit, state, actions, ctx) end

            -- Layer 2 (Popovers, z=2): Drawer -> Toast
            if views.drawer  then views.drawer.render(ass_pop, hit, state, actions, ctx) end
            if views.toast   then views.toast.render(ass_pop, hit, state, actions, ctx) end
            if views.floating_panels and views.floating_panels.render then
                views.floating_panels.render(ass_pop, hit, state, actions, ctx)
            end

            -- Layer 3 (Topmost Menus & Tooltips, z=3): ContextMenu -> Tooltip
            if views.context_menu then views.context_menu.render(ass_menu, hit, state, actions, ctx) end
            if views.tooltip      then views.tooltip.render(ass_menu, hit, state, actions, ctx) end
            if views.floating_panels and views.floating_panels.render_drag_overlay then
                views.floating_panels.render_drag_overlay(ass_menu, hit, state, actions, ctx)
            end
        end

        -- Sync hover pill values into state for GPU shader
        state.hover_pill.x = anim:get("hv_x")
        state.hover_pill.y = anim:get("hv_y")
        state.hover_pill.w = anim:get("hv_w")
        state.hover_pill.h = anim:get("hv_h")
        state.hover_pill.r = anim:get("hv_r")
        state.hover_pill.a = anim:get("hv_a")

        -- Non-blocking async push of GPU shader parameters
        shader_bridge.push(state, now - start_time, false)

        if startup_fading and views.loading and type(views.loading.render) == "function" then
            views.loading.render(ass_menu, nil, state, actions, ctx)
        end
    end

    -- Update each independent ASS overlay ONLY when its content actually changed
    local base_data = ass_base:build()
    if base_data ~= last_base_data or ov_base.res_x ~= state.w or ov_base.res_y ~= state.h then
        last_base_data = base_data
        ov_base.res_x = state.w
        ov_base.res_y = state.h
        ov_base.data = base_data
        ov_base:update()
    end

    local pop_data = ass_pop:build()
    if pop_data ~= last_pop_data or ov_pop.res_x ~= state.w or ov_pop.res_y ~= state.h then
        last_pop_data = pop_data
        ov_pop.res_x = state.w
        ov_pop.res_y = state.h
        ov_pop.data = pop_data
        ov_pop:update()
    end

    local menu_data = ass_menu:build()
    if menu_data ~= last_menu_data or ov_menu.res_x ~= state.w or ov_menu.res_y ~= state.h then
        last_menu_data = menu_data
        ov_menu.res_x = state.w
        ov_menu.res_y = state.h
        ov_menu.data = menu_data
        ov_menu:update()
    end
end

local function on_tick()
    local now = mp.get_time()
    local dt = now - last_tick
    last_tick = now

    -- Right drawer ▸ 工具 ▸ 实时渲染与媒体信息: resample on a slow cadence, and
    -- only while that card is actually on screen (an idle player pays nothing).
    if state.drawer_open and state.drawer_tab == "tools"
        and (now - boot.last_info_sample) >= 0.30 then
        boot.last_info_sample = now
        collect_media_info()
        dirty = true
    end

    -- Drive 120Hz smooth window dragging & out-of-window slider dragging via Win32 FFI
    if win_drag then
        step_smooth_window_drag()
        -- While actively moving the window, skip heavy aurora / shader-opt pushes so DWM drag is zero-stutter!
        if win_drag and win_drag.started then
            wake_anim_loop()
            return
        end
    elseif state.mouse_down and state.active_drag_region and state.active_drag_region.on_drag and win_ffi and boot.drag_phys_lbtn then
        if not win_ffi.lbutton_down() then
            local r = state.active_drag_region
            state.mouse_down = false
            state.active_drag_region = nil
            state.active_drag_moved = false
            state.drag_target = nil
            if r and r.on_up then r.on_up(state.mx, state.my) end
            cleanup_drag_state(r, state.mx, state.my)
            dirty = true
        else
            local cx, cy = win_ffi.client_cursor()
            if cx and cy and (cx ~= state.mx or cy ~= state.my) then
                state.mx, state.my = cx, cy
                state.active_drag_moved = true
                state.active_drag_region.on_drag(cx, cy)
                dirty = true
            end
        end
    end

    update_animation_targets(now)
    local moving = anim:step_all(dt)

    -- 启动加载层：每帧同步弹簧值，判定就绪/安全超时，处理淡出收尾
    if state.startup_loading then
        state.startup_progress = anim:get("loading_progress")
        state.startup_loading_alpha = anim:get("loading_alpha")
        state.now = now
        boot.check_startup_ready(now)
        if state.startup_loading_fading and state.startup_loading_alpha <= 0.015 then
            state.startup_loading = false
            state.startup_loading_fading = false
            state.startup_loading_alpha = 0
            state.startup_progress = 1.0
            -- 清空顶层 ov_menu（淡出期加载层所在层），无缝交接给稳态 UI
            last_menu_data = ""
            ov_menu.data = ""
            ov_menu:update()
            dirty = true
        end
    end

    -- Continuous aurora animation at smooth 30fps only when idle / audio stage
    local aurora_live = state.idle or (state.is_audio_only and not state.audio_viz)
    local tier_cfg = PERF_TIERS[perf_tier] or PERF_TIERS.high
    local aurora_due = aurora_live and ((now - boot.last_aurora_at) >= tier_cfg.aurora_dt)

    -- 网页流活动期（缓冲胶囊 / 解析中 / 播放中的直播 LIVE 脉冲）保持 ~30fps 重绘
    local web_pulse = (state.web_buffering == true)
        or (state.web_pending == true)
        or (state.is_live == true and state.ui_visible == true)
    local web_pulse_due = web_pulse and ((now - boot.last_web_pulse_at) >= 0.032)

    -- Zero-overhead sleep when playback UI has completely faded out and no overlay is active
    local all_hidden = (not aurora_live)
        and (not web_pulse)
        and (not state.startup_loading)
        and (not state.shortcut_manager_open)
        and (not state.web_panel)
        and (not moving)
        and (state.mod_drag == nil)
        and (state.float_win_drag == nil)
        and (anim:get("ui_alpha") < 0.002)
        and (anim:get("drawer_slide") < 0.002)
        and (anim:get("toast_alpha") < 0.002)
        and (anim:get("menu_alpha") < 0.002)
        and (anim:get("tt_a") < 0.002)

    if all_hidden then
        if not boot.was_sleeping then
            boot.was_sleeping = true
            dirty = false
            hit:clear()
            state.slots = {}
            state.play_btn = nil
            state.hover_pill.a = 0
            shader_bridge.push(state, 0, false)
            if last_base_data ~= "" then
                last_base_data = ""
                ov_base.data = ""
                ov_base:update()
            end
            if last_pop_data ~= "" then
                last_pop_data = ""
                ov_pop.data = ""
                ov_pop:update()
            end
            if last_menu_data ~= "" then
                last_menu_data = ""
                ov_menu.data = ""
                ov_menu:update()
            end
        end
        sleep_anim_loop()
        return
    end
    boot.was_sleeping = false

    local startup_exclusive = state.startup_loading and not state.startup_loading_fading
    if state.startup_loading then
        wake_anim_loop()
    end

    -- Dynamic ProMotion-style frequency scaling: 120Hz while animating/dragging, low-rate idle otherwise
    if moving or state.mouse_down or win_drag ~= nil
        or state.mod_drag ~= nil or state.float_win_drag ~= nil or web_pulse
        or state.startup_loading
        or (state.tooltip.id ~= nil and anim:get("tt_a") < 0.99) then
        wake_anim_loop()
    elseif not aurora_live and not dirty then
        sleep_anim_loop()
    end

    if state.mod_drag ~= nil or state.float_win_drag ~= nil then
        wake_anim_loop()
    end

    -- 启动加载期渲染门控：独占加载期按 ~30fps 节流；淡出期按动画帧高帧率渲染
    local startup_due = false
    if state.startup_loading then
        if state.startup_loading_fading then
            startup_due = true
        elseif (now - boot.last_startup_render_at) >= 0.032 then
            boot.last_startup_render_at = now
            startup_due = true
        end
    end
    local should_render
    if startup_exclusive then
        should_render = startup_due
    else
        should_render = moving or dirty or aurora_due or web_pulse_due or startup_due
    end

    if should_render then
        if aurora_due then boot.last_aurora_at = now end
        if web_pulse_due then boot.last_web_pulse_at = now end
        dirty = false
        local t0 = mp.get_time()
        local ok, err = pcall(render_frame, now)
        local dt_ms = (mp.get_time() - t0) * 1000
        render_ms_ewma = render_ms_ewma * 0.8 + dt_ms * 0.2
        if not ok then
            msg.error("render_frame error: " .. tostring(err))
        end
    end
end

-- ------------------------------------------------------------------------------
-- Startup Bootstrap
-- ------------------------------------------------------------------------------

-- 分帧非阻塞启动：轻量 loading 层顶层已加载，on_load hook 顶层已同步注册；
-- 其余视图/配置/工具/音频/鉴权/极光拆成 3 个幂等切片，由 0.01s / 0.02s / 0.02s 依次推进。
boot.busy = false
boot.want_stage = 0
boot.s1_started, boot.s1_done = false, false
boot.s2_started, boot.s2_done = false, false
boot.s3_started, boot.s3_done = false, false

boot.apply_label = function(stage_label)
    if state.web_pending then
        state.startup_label = "正在解析网络视频…"
    elseif (mp.get_property_bool("idle-active") == false) and boot.startup_has_external_media() then
        state.startup_label = "正在加载媒体…"
    else
        state.startup_label = stage_label
    end
end

boot.slice1 = function()
    -- Slice 1: 核心视图与配置
    boot.apply_label("正在载入核心界面与配置…")
    anim:set("loading_progress", 0.46)
    local ok_v, err_v = pcall(load_views)
    if not ok_v then
        msg.error("Failed to load LiquidGlass views: " .. tostring(err_v))
    end
    if not views.loading then
        local ok_l, mod = pcall(require, "views.loading")
        if ok_l and type(mod) == "table" then
            views.loading = mod
        end
    end
    pcall(function() refresh_dpi_scale() end)
    local ok_pref, err_pref = pcall(function() actions:load_ui_prefs() end)
    if not ok_pref then
        msg.warn("[boot] load_ui_prefs failed: " .. tostring(err_pref))
    end
    state.stretch_mode = not state.preserve_aspect
    pcall(function() sync_video_rect() end)
    if state.recent_history then
        local ok_recent, err_recent = pcall(function() actions:load_recent() end)
        if not ok_recent then
            msg.warn("[boot] load_recent failed: " .. tostring(err_recent))
        end
    else
        state.recent = {}
    end
    local ok_pm, err_pm = pcall(function() pm:load_albums() end)
    if not ok_pm then
        msg.warn("[boot] load_albums failed: " .. tostring(err_pm))
    end
    pcall(update_sub_active)
    if boot.ENV_PERF == "quality" or boot.ENV_PERF == "high" then
        state.perf_mode = "high"
    elseif boot.ENV_PERF == "balanced" then
        state.perf_mode = "balanced"
    elseif boot.ENV_PERF == "lite" then
        state.perf_mode = "lite"
    elseif boot.ENV_PERF == "auto" then
        state.perf_mode = "auto"
    end
    pcall(function() sync_perf_mode(state.perf_mode, "startup") end)
    state.startup_boot_stage = math.max(state.startup_boot_stage or 0, 1)
    dirty = true
    wake_anim_loop()
end

boot.slice2 = function()
    -- Slice 2: 快捷键与工具组件
    boot.apply_label("正在初始化快捷键与工具组件…")
    anim:set("loading_progress", 0.78)
    -- PyInstaller 版 yt-dlp 启动时要解压到 %TEMP%：目录不存在/被清理工具删掉时
    -- 会直接报 "Could not create temporary directory" 导致网页源无法解析（实测）。
    if ytdlp and type(ytdlp.ensure_temp_dir) == "function" then
        local ok_tmp, tmp_path = pcall(ytdlp.ensure_temp_dir)
        if not ok_tmp or tmp_path == nil then
            msg.warn("[web] TEMP 目录不可写，网页源解析可能失败")
        elseif tmp_path ~= true then
            msg.warn("[web] 已补建 TEMP 目录: " .. tostring(tmp_path))
        end
    end
    local ok_th, err_th = pcall(thumbnails.init, function()
        dirty = true
    end)
    if not ok_th then
        msg.warn("[boot] thumbnails.init failed: " .. tostring(err_th))
    end
    if keybind and type(keybind.start) == "function" then
        local ok_kb_start, err_kb_start = pcall(keybind.start, keybind)
        if not ok_kb_start then
            msg.warn("[keys] start failed: " .. tostring(err_kb_start))
        end
    end
    -- Expose per-process Named Pipe JSON IPC for live two-way Advanced Settings window
    local cur_ipc = mp.get_property("input-ipc-server")
    if not cur_ipc or cur_ipc == "" then
        local pid = mp.get_property_number("pid") or math.floor(mp.get_time() * 1000)
        local pipe = "\\\\.\\pipe\\lg_mpv_" .. tostring(pid)
        if pcall(mp.set_property, "input-ipc-server", pipe) then
            state.ipc_pipe = pipe
        end
    else
        state.ipc_pipe = cur_ipc
    end
    state.startup_boot_stage = math.max(state.startup_boot_stage or 0, 2)
    dirty = true
    wake_anim_loop()
end

boot.slice3 = function()
    -- Slice 3: 音频 / 鉴权 / 极光
    boot.apply_label("正在唤醒液态玻璃画布…")
    anim:set("loading_progress", 0.94)
    if audio and type(audio.start) == "function" then
        local ok_start, err_start = pcall(audio.start, audio)
        if not ok_start then
            msg.error("[audio] start failed: " .. tostring(err_start))
        end
    end
    refresh_bili_login()
    if bili_auth and type(bili_auth.verify) == "function" then
        bili_auth.verify(function(logged, uname, acct, verr)
            refresh_bili_login()
            if not logged and (verr == "code=-101" or verr == "not-logged-in") then
                invalidate_bili_caches()
                msg.warn("[bili] 启动校验登录态已失效 (" .. tostring(verr) .. ")，已切换为未登录状态")
            end
            dirty = true
        end)
    end
    -- 空载才拉起待机极光：无媒体路径、非 web_pending、播放列表为空且未见过外部媒体
    local p = mp.get_property("path")
    local has_path = type(p) == "string" and p ~= ""
    local pl = mp.get_property_native("playlist") or {}
    if (not has_path) and (not state.web_pending) and (#pl == 0)
        and (not boot.startup_media_seen) and mp.get_property_bool("idle-active") then
        enter_idle_aurora()
    end
    state.startup_boot_stage = math.max(state.startup_boot_stage or 0, 3)
    dirty = true
    wake_anim_loop()
end

boot.ensure_boot_stage = function(target)
    target = tonumber(target) or 3
    target = math.floor(target)
    if target < 0 then target = 0 end
    if target > 3 then target = 3 end
    if target > boot.want_stage then
        boot.want_stage = target
    end
    if boot.busy then
        return
    end
    boot.busy = true
    if boot.want_stage >= 1 and not boot.s1_done then
        if not boot.s1_started then
            boot.s1_started = true
            local ok, err = pcall(boot.slice1)
            if not ok then
                msg.error("[boot] slice1 failed: " .. tostring(err))
            end
        end
        boot.s1_done = true
    end
    if boot.want_stage >= 2 and boot.s1_done and not boot.s2_done then
        if not boot.s2_started then
            boot.s2_started = true
            local ok, err = pcall(boot.slice2)
            if not ok then
                msg.error("[boot] slice2 failed: " .. tostring(err))
            end
        end
        boot.s2_done = true
    end
    if boot.want_stage >= 3 and boot.s2_done and not boot.s3_done then
        if not boot.s3_started then
            boot.s3_started = true
            local ok, err = pcall(boot.slice3)
            if not ok then
                msg.error("[boot] slice3 failed: " .. tostring(err))
            end
        end
        boot.s3_done = true
    end
    boot.busy = false
end

boot.ensure_boot_ready_sync = function()
    if boot.ensure_boot_stage then
        boot.ensure_boot_stage(3)
    end
end

-- 启动前最小同步：刷新缩放、识别命令行直接传入的媒体/网页，避免空载极光误抢占
refresh_dpi_scale()
boot.detect_preboot_media = function()
    local prep = mp.get_property("path")
    if type(prep) == "string" and prep ~= "" and not is_aurora_path(prep) then
        boot.startup_media_seen = true
        state.startup_label = "正在加载媒体…"
        return
    end
    local pl0 = mp.get_property_native("playlist") or {}
    for i = 1, #pl0 do
        local fn = type(pl0[i]) == "table" and pl0[i].filename or nil
        if type(fn) == "string" and fn ~= "" and not is_aurora_path(fn) then
            boot.startup_media_seen = true
            state.startup_label = "正在加载媒体…"
            return
        end
    end
end
boot.detect_preboot_media()

high_rate_active = true
boot.start_hz = (PERF_TIERS[perf_tier] and PERF_TIERS[perf_tier].hz) or 120
anim_timer = mp.add_periodic_timer(1 / boot.start_hz, on_tick)

-- 分帧启动：0.01s → 0.02s → 0.02s 依次推进，保证 loading 画面首个有效帧即立绘
mp.add_timeout(0.01, function()
    boot.ensure_boot_stage(1)
    mp.add_timeout(0.02, function()
        boot.ensure_boot_stage(2)
        mp.add_timeout(0.02, function()
            boot.ensure_boot_stage(3)
        end)
    end)
end)

-- UI 性能看门狗：3.0s 一轮，仅在 auto 模式下生效。
-- 只统计连续 4 轮（12s）的严重 UI/VO 丢帧或渲染耗时异常才逐级降档，
-- 持续平滑 10 轮（30s）后再逐级回升；绝不改动任何视频同步或解复用缓存属性。
mp.add_periodic_timer(3.0, function()
    if state.perf_mode ~= "auto" then
        return
    end
    local now = mp.get_time()
    if now < perf_cooldown_until or state.idle or not state.has_media
        or state.pause or win_drag ~= nil or boot.was_sleeping then
        perf_last_drops = nil
        perf_last_dec_drops = nil
        perf_bad_rounds = 0
        return
    end
    local drops = mp.get_property_number("frame-drop-count") or 0
    local dec_drops = mp.get_property_number("decoder-frame-drop-count") or 0
    if perf_last_drops == nil then
        perf_last_drops = drops
        perf_last_dec_drops = dec_drops
        return
    end
    local dd_vo = math.max(0, drops - perf_last_drops)
    local dd_dec = math.max(0, dec_drops - (perf_last_dec_drops or dec_drops))
    local ui_vo_drops = math.max(0, dd_vo - dd_dec)
    perf_last_drops = drops
    perf_last_dec_drops = dec_drops

    if ui_vo_drops >= 15 or render_ms_ewma >= 24.0 then
        perf_bad_rounds = perf_bad_rounds + 1
        perf_good_rounds = 0
        if perf_bad_rounds >= 4 then
            local next_tier = nil
            if perf_tier == "high" then
                next_tier = "balanced"
            elseif perf_tier == "balanced" then
                next_tier = "lite"
            end
            perf_bad_rounds = 0
            perf_good_rounds = 0
            perf_last_drops = nil
            perf_last_dec_drops = nil
            perf_cooldown_until = now + 8.0
            if next_tier then
                apply_perf_tier(next_tier, string.format(
                    "auto down: ui/vo drops=%d render=%.1fms", ui_vo_drops, render_ms_ewma))
            end
        end
    elseif ui_vo_drops <= 1 and render_ms_ewma < 8.0 then
        perf_bad_rounds = 0
        if perf_tier ~= "high" then
            perf_good_rounds = perf_good_rounds + 1
            if perf_good_rounds >= 10 then
                local up_tier = (perf_tier == "lite") and "balanced" or "high"
                perf_good_rounds = 0
                perf_last_drops = nil
                perf_last_dec_drops = nil
                perf_cooldown_until = now + 8.0
                apply_perf_tier(up_tier, string.format(
                    "auto up: ui/vo drops=%d render=%.1fms", ui_vo_drops, render_ms_ewma))
            end
        end
    else
        perf_bad_rounds = 0
        perf_good_rounds = 0
    end
end)

-- Ensure Windows DPI scale is re-synced once window handle settles after launch
mp.add_timeout(0.15, refresh_dpi_scale)
mp.add_timeout(0.40, refresh_dpi_scale)
