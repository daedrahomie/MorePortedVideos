--[[
  views/drawer_modules.lua
  LiquidGlass-MPV — modular draggable drawer sections.

  Extracts every drawer section into a draggable feature unit with
  Photoshop-style drag-to-custom / drag-to-floating behaviour, adds the
  「界面性能」 (tools_perf) module, and upgrades pl_list with click-to-expand
  full filename wrapping.

  Runtime: Lua 5.1 / LuaJIT — no `//`, no bitwise ops, no goto.
]]

local M = {}

local floor, min, max, abs = math.floor, math.min, math.max, math.abs
local fmt, concat = string.format, table.concat

-- ---------------------------------------------------------------------------
-- Dependencies (tolerant of both "core.x" and bare "x" module styles)
-- ---------------------------------------------------------------------------

local function try_require(...)
    local names = { ... }
    for i = 1, #names do
        local ok, mod = pcall(require, names[i])
        if ok and type(mod) == "table" then
            return mod
        end
    end
    return nil
end

local theme = try_require("core.theme", "theme")
if type(theme) ~= "table" then
    theme = {
        font_title     = "HYQiHeiX1-65W",
        font_editorial = "HYQiHeiX1-55W",
        font_ui        = "HarmonyOS Sans SC",
        font_medium    = "HarmonyOS Sans SC Medium",
        font_display   = "HarmonyOS Sans SC Medium",
        font_mono      = "Cascadia Mono",
        text_primary = "FFFFFF",
        text_secondary = "E5D8D0",
        text_muted   = "B8A396",
        accent       = "FFA84A",
        accent_soft  = "FFCA7A",
        danger       = "6B6BFF",
        success      = "8AE66E",
        warning      = "5CC4FF",
        divider      = "FFFFFF",
        metrics = {
            top_h = 42, top_margin_t = 16,
            drawer_w = 368, drawer_r = 26, drawer_margin = 16,
        },
    }
end
if type(theme.metrics) ~= "table" then
    theme.metrics = { top_h = 42, top_margin_t = 16, drawer_w = 368,
                      drawer_r = 26, drawer_margin = 16 }
end

local ass_draw = try_require("core.ass_draw", "ass_draw")

local clip_of = (ass_draw and ass_draw.clip) or function(x1, y1, x2, y2)
    return { x1 = x1, y1 = y1, x2 = x2, y2 = y2 }
end

local text_w = (ass_draw and ass_draw.estimate_text_width) or function(s, fs)
    s = tostring(s or "")
    fs = tonumber(fs) or 12
    return #s * fs * 0.55
end

local fmt_time = (ass_draw and ass_draw.fmt_time) or function(sec)
    local t = tonumber(sec)
    if not t or t ~= t or t < 0 then return "00:00" end
    t = floor(t)
    return fmt("%02d:%02d", floor((t % 3600) / 60), t % 60)
end

-- ---------------------------------------------------------------------------
-- Small helpers
-- ---------------------------------------------------------------------------

local function numv(v, d)
    v = tonumber(v)
    if not v or v ~= v then return d end
    return v
end

--- Clip a card rectangle to its host viewport. Keeping the intersection is
--- essential for nested scroll areas: replacing the host clip lets card text
--- paint below the parent drawer/footer when the card is partially scrolled out.
local function intersect_clip(clip, x1, y1, x2, y2)
    if type(clip) ~= "table" then return clip_of(x1, y1, x2, y2) end
    local cx1 = tonumber(clip.x1 or clip[1] or clip.x)
    local cy1 = tonumber(clip.y1 or clip[2] or clip.y)
    local cx2 = tonumber(clip.x2 or clip[3])
    local cy2 = tonumber(clip.y2 or clip[4])
    if not (cx1 and cy1 and cx2 and cy2) then
        return clip_of(x1, y1, x2, y2)
    end
    local ix1, iy1 = max(x1, cx1), max(y1, cy1)
    local ix2, iy2 = min(x2, cx2), min(y2, cy2)
    if ix2 <= ix1 or iy2 <= iy1 then return nil end
    return clip_of(ix1, iy1, ix2, iy2)
end

local function clamp(v, lo, hi)
    v = numv(v, lo)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function round_i(v)
    v = numv(v, 0)
    if v < 0 then return floor(v - 0.5) end
    return floor(v + 0.5)
end

local function strv(v, d)
    if type(v) == "number" then return tostring(v) end
    if type(v) ~= "string" or v == "" then return d end
    return v
end

local function basename(p)
    if type(p) ~= "string" or p == "" then return nil end
    return p:match("([^/\\]+)$") or p
end

--- "+12" / "0" / "-8"
local function signed_int(v)
    local n = round_i(numv(v, 0))
    if n == 0 then return "0" end
    return fmt("%+d", n)
end

--- "0.0s" without ever printing "-0.0s".
local function one_dp(v)
    local n = numv(v, 0)
    if abs(n) < 0.05 then n = 0 end
    return fmt("%.1fs", n)
end

local function two_dp(v)
    local n = numv(v, 0)
    if abs(n) < 0.005 then n = 0 end
    return fmt("%.2f", n)
end

--- Accept either on_click(mx, my) or on_click({x=, y=}) from the input layer.
local function to_xy(a, b)
    if type(a) == "table" then
        return tonumber(a.x or a.mx or a.px), tonumber(a.y or a.my or a.py)
    end
    return tonumber(a), tonumber(b)
end

--- Safe method invocation on the actions object (never lets a media error
--- escape into the render pass).
local function do_action(actions, name, ...)
    if type(actions) ~= "table" then return end
    local fn = actions[name]
    if type(fn) ~= "function" then return end
    pcall(fn, actions, ...)
end

--- services/dialogs.lua exposes dot functions: open_files(cb) — no self.
local function do_dialog(ctx, name, cb)
    local d = ctx and ctx.dialogs
    if type(d) ~= "table" then return end
    local fn = d[name]
    if type(fn) ~= "function" then return end
    pcall(fn, cb)
end

local function anim_get(anim, name, fallback)
    if type(anim) ~= "table" then return fallback end
    local ok, sp = pcall(function() return anim:spring(name) end)
    if ok and type(sp) == "table" then
        return numv(sp.val, fallback)
    end
    if type(anim.get) == "function" then
        local ok2, v = pcall(anim.get, anim, name)
        if ok2 and type(v) == "number" and v == v then return v end
    end
    return fallback
end

local function anim_set(anim, name, target)
    if type(anim) ~= "table" then return end
    pcall(function() anim:set(name, target) end)
end

local function now_time()
    if mp and type(mp.get_time) == "function" then
        local ok, t = pcall(mp.get_time)
        if ok and type(t) == "number" and t == t then return t end
    end
    return os.clock()
end

local function pt_in(rect, px, py)
    if type(rect) ~= "table" then return false end
    local rx = tonumber(rect.x)
    local ry = tonumber(rect.y)
    local rw = tonumber(rect.w)
    local rh = tonumber(rect.h)
    if not (rx and ry and rw and rh) then return false end
    return px >= rx and px <= rx + rw and py >= ry and py <= ry + rh
end

-- ---------------------------------------------------------------------------
-- Exported scalar helpers
-- ---------------------------------------------------------------------------

M.clip_of = clip_of
M.text_w = text_w
M.fmt_time = fmt_time
M.numv = numv
M.clamp = clamp
M.round_i = round_i
M.strv = strv
M.basename = basename
M.signed_int = signed_int
M.one_dp = one_dp
M.two_dp = two_dp
M.to_xy = to_xy
M.do_action = do_action
M.do_dialog = do_dialog
M.anim_get = anim_get
M.anim_set = anim_set
M.now_time = now_time
M.pt_in = pt_in

-- ---------------------------------------------------------------------------
-- Design tokens
-- ---------------------------------------------------------------------------

local EQ_ROWS = {
    { key = "brightness", label = "亮度",   tip = "拖动调节画面亮度" },
    { key = "contrast",   label = "对比度", tip = "拖动调节画面对比度" },
    { key = "saturation", label = "饱和度", tip = "拖动调节色彩饱和度" },
    { key = "gamma",      label = "伽马",   tip = "拖动调节伽马值" },
}

local ASPECT_ROWS = {
    { mode = "auto", label = "自动" },
    { mode = "16:9", label = "16:9" },
    { mode = "21:9", label = "21:9" },
    { mode = "4:3",  label = "4:3" },
    { mode = "1:1",  label = "1:1" },
}

local SPEED_ROWS = {
    { v = 0.5,  label = "0.5x" },
    { v = 0.75, label = "0.75x" },
    { v = 1.0,  label = "1.0x" },
    { v = 1.25, label = "1.25x" },
    { v = 1.5,  label = "1.5x" },
    { v = 2.0,  label = "2.0x" },
    { v = 3.0,  label = "3.0x" },
}

local PERF_ROWS = {
    { mode = "auto",     label = "自动",
      tip = "自动模式：绝大多数设备保持极致 120Hz，仅持续严重丢帧时自动退让并可恢复" },
    { mode = "high",     label = "极致",
      tip = "极致流畅：UI 动画 120Hz，不限频" },
    { mode = "balanced", label = "均衡",
      tip = "均衡节能：UI 动画 60Hz，着色器同步 60Hz" },
    { mode = "lite",     label = "节能",
      tip = "省电流畅：UI 动画 30Hz，仅调节 UI（绝不改动视频帧同步与缓存）" },
}

local AUTO_LOAD_BADGE = {
    similar = "相似",
    folder  = "全部",
    single  = "单文件",
}

local AUDIO_EQ_FREQS = {
    55, 77, 110, 156, 220, 311, 440, 622, 880,
    1200, 1800, 2500, 3500, 5000, 7000, 10000, 14000, 20000,
}

local AUDIO_QUICK_PRESETS = { "Flat", "Classic V", "Clear", "Soft Bass", "Air" }

local AUDIO_CHANNEL_CHOICES = {
    { mode = "auto",   label = "自动（安全）", tip = "audio-channels=auto-safe：仅使用可安全映射的声道布局" },
    { mode = "stereo", label = "立体声缩混",   tip = "audio-channels=stereo：缩混为 2.0" },
    { mode = "native", label = "不限制布局",   tip = "audio-channels=auto：不强制布局，由输出端点选择支持的声道布局" },
}

local AUDIO_RESAMPLE_CHOICES = {
    { mode = "native",      label = "自动（默认）", tip = "使用 mpv 默认重采样（libswresample），不强制 SoXR" },
    { mode = "soxr_hq",     label = "SoXR HQ",     tip = "SoXR 高精度：precision=20 · phase=10 · cutoff=0.95" },
    { mode = "soxr_vhq_lp", label = "SoXR VHQ·LP", tip = "SoXR 极高精度线性相位：precision=28 · phase=10 · cutoff=0.97" },
    { mode = "soxr_vhq_mp", label = "SoXR VHQ·MP", tip = "SoXR 极高精度最小相位：precision=28 · phase=0 · cutoff=0.97" },
}

local AUDIO_RATE_CHOICES = {
    { value = 0,      label = "不指定" },
    { value = 44100,  label = "44.1k" },
    { value = 48000,  label = "48k" },
    { value = 88200,  label = "88.2k" },
    { value = 96000,  label = "96k" },
    { value = 192000, label = "192k" },
}

local AUDIO_FORMAT_CHOICES = {
    { mode = "auto",    label = "跟随源格式",  tip = "按解码器源 PCM 格式设置 audio-format（不保留旧覆盖）" },
    { mode = "24bit",   label = "24-bit",      tip = "24-bit 写入 s32 容器" },
    { mode = "float32", label = "32-bit float", tip = "32-bit float 输出" },
}

local AUDIO_RG_CHOICES = {
    { mode = "no",    label = "关闭" },
    { mode = "track", label = "音轨" },
    { mode = "album", label = "专辑" },
}

-- ---------------------------------------------------------------------------
-- Module catalogue (ordered, 18 feature units)
-- ---------------------------------------------------------------------------

M.MODULES = {
    { id = "pl_list",       tab = "playlist", title = "播放列表",             icon = "playlist",   default_w = 340 },
    { id = "tracks_audio",  tab = "tracks",   title = "音轨",                 icon = "audio",      default_w = 330 },
    { id = "tracks_sub",    tab = "tracks",   title = "字幕",                 icon = "subtitles",  default_w = 330 },
    { id = "video_eq",      tab = "video",    title = "画质均衡器",           icon = "video",      default_w = 330 },
    { id = "video_aspect",  tab = "video",    title = "画面比例",             icon = "aspect",     default_w = 330 },
    { id = "video_geom",    tab = "video",    title = "几何变换与硬解",       icon = "rotate",     default_w = 330 },
    { id = "video_glass",   tab = "video",    title = "Liquid Glass 光学材质", icon = "sparkles", default_w = 330 },
    { id = "tools_speed",   tab = "tools",    title = "播放倍速",             icon = "speed",      default_w = 330 },
    { id = "tools_perf",    tab = "tools",    title = "界面性能",             icon = "sparkles",   default_w = 330 },
    { id = "tools_sfx",     tab = "tools",    title = "彩蛋音效",             icon = "wave",       default_w = 330, conditional = "sfx" },
    { id = "tools_media",   tab = "tools",    title = "进阶影音工具",         icon = "tools",      default_w = 330 },
    { id = "tools_info",    tab = "tools",    title = "实时渲染与媒体信息",   icon = "info",       default_w = 340 },
    { id = "audio_chain",   tab = "audio",    title = "音频信号链",           icon = "audio",      default_w = 340 },
    { id = "audio_output",  tab = "audio",    title = "WASAPI 输出端点",      icon = "audio",      default_w = 340 },
    { id = "audio_resample", tab = "audio",   title = "SoXR 重采样与输出格式", icon = "wave",      default_w = 340 },
    { id = "audio_rg",      tab = "audio",    title = "ReplayGain",           icon = "vol_mid",    default_w = 340 },
    { id = "audio_dsp",     tab = "audio",    title = "DSP 与电平保护",       icon = "headphones", default_w = 340 },
    { id = "audio_eq",      tab = "audio",    title = "18 段均衡器",          icon = "equalizer",  default_w = 340 },
}

M.BY_ID = {}
M.BY_TAB = {}
for i = 1, #M.MODULES do
    local mod = M.MODULES[i]
    M.BY_ID[mod.id] = mod
    if type(M.BY_TAB[mod.tab]) ~= "table" then
        M.BY_TAB[mod.tab] = {}
    end
    local list = M.BY_TAB[mod.tab]
    list[#list + 1] = mod
    list[mod.id] = mod
end

local TAB_ORDER = { "playlist", "tracks", "video", "audio", "tools" }
local TAB_INDEX = {}
for i = 1, #TAB_ORDER do
    TAB_INDEX[TAB_ORDER[i]] = i - 1
end
M.TAB_ORDER = TAB_ORDER
M.CUSTOM_TAB_INDEX = 5

-- ---------------------------------------------------------------------------
-- Playlist helper (shared with the drawer footer via M.open_pl_menu)
-- ---------------------------------------------------------------------------

local function recent_duration_map(state)
    local map = {}
    local rec = state and state.recent
    if type(rec) ~= "table" then return map end
    for i = 1, #rec do
        local r = rec[i]
        if type(r) == "table" and type(r.path) == "string" and tonumber(r.dur) and r.dur > 0 then
            map[r.path:lower()] = r.dur
        end
    end
    return map
end

local function open_pl_menu(ctx, pm, clicked_item, album_id, mode, ax, ay)
    if not pm or type(pm.build_context_menu) ~= "function" then return end
    local tree = pm:build_context_menu(clicked_item, album_id, mode)
    if ctx and type(ctx.open_custom_menu) == "function" then
        ctx.open_custom_menu(tree, ax, ay)
    end
end
M.open_pl_menu = open_pl_menu

-- ---------------------------------------------------------------------------
-- Widget layer — every helper takes the shared layout table `L`
-- ---------------------------------------------------------------------------

local function W_text(L, x, y, str, size, color, alpha, align, maxw, font_override)
    if L.measure_only then return end
    if str == nil or not L.ass then return end
    L.ass:text(x, y, str, {
        size = size,
        font = font_override or theme.font_ui,
        color = color or theme.text_primary,
        alpha = clamp(numv(alpha, 1), 0, 1),
        align = align or 7,
        max_w = maxw,
        shadow = 0.5,
        clip = L.clip,
    })
end

local function W_rr(L, x, y, w, h, r, color, alpha, bw, bcolor, balpha)
    if L.measure_only then return end
    if w <= 0 or h <= 0 or not L.ass then return end
    L.ass:round_rect(x, y, w, h, r, color or "FFFFFF", alpha or 0,
                     bw or 0, bcolor or color or "FFFFFF", balpha or alpha or 0,
                     L.clip)
end

local function W_icon(L, cx, cy, size, name, color, alpha)
    if L.measure_only then return end
    if not name or size <= 0 or not L.ass then return end
    L.ass:icon(cx, cy, size, name, color or theme.text_primary,
               clamp(numv(alpha, 1), 0, 1), nil, L.clip)
end

--- Add a hit region clipped vertically to the active scroll viewport (when L.clip_hits is true)
--- so partially scrolled items never intercept clicks or hover tooltips over the tab bar / footer.
--- ID = (L.id_prefix or "") .. id, z = (opts.z or 41) + ((L.z_base or 40) - 40).
local function W_hit(L, id, x, y, w, h, opts)
    if L.measure_only then return nil end
    if not L.hit or id == nil then return nil end
    local y1, y2 = y, y + h
    if L.clip and L.clip_hits then
        local cy1 = numv(L.clip.y1, y1)
        local cy2 = numv(L.clip.y2, y2)
        if y1 < cy1 then y1 = cy1 end
        if y2 > cy2 then y2 = cy2 end
        if (y2 - y1) <= 1 then return nil end
    end
    local o = {}
    if type(opts) == "table" then
        for k, v in pairs(opts) do o[k] = v end
    end
    local z = (type(opts) == "table" and opts.z) or 41
    o.z = z + ((L.z_base or 40) - 40)
    local full_id = (L.id_prefix or "") .. tostring(id)
    return L.hit:add(full_id, x, y1, w, y2 - y1, o)
end

--- Rows are only emitted when their band intersects the visible body.
--- In measure-only mode this always returns false (nothing draws/hits) while
--- callers keep advancing L.y accurately.
local function W_vis(L, y, h)
    if L.measure_only then return false end
    local pad = floor(40 * (L.s or 1))
    return (y + h) >= (L.body_y - pad) and y <= (L.body_y + L.body_h + pad)
end

--- Scaled list rhythm gap.
local function gap_or(L, base)
    return floor((base or 6) * (L.s or 1))
end

--- Glass action pill with an optional icon and/or label.
--- o = { icon=, text=, active=, accent=, size=, icon_size=, z=, r=, clip_icon=,
---       on_click=, on_down=, on_drag=, on_up=, on_wheel=, tooltip=, pill= }
local function W_btn(L, x, y, w, h, id, o)
    if L.measure_only then return end
    o = o or {}
    local s = L.s or 1
    local active = o.active and true or false
    local ac = o.accent or theme.accent
    local rad = numv(o.r, min(h * 0.5, 13 * s))
    local fill_a = active and 0.34 or numv(o.fill_alpha, 0.10)
    local bd_a = active and 0.65 or numv(o.border_alpha, 0.18)

    W_rr(L, x, y, w, h, rad,
         active and ac or "FFFFFF", fill_a * L.fade,
         1, active and ac or "FFFFFF", bd_a * L.fade)

    local col = active and theme.text_primary or (o.color or theme.text_primary)
    local txt_a = (active and 1.0 or 0.94) * L.fade
    local fs = numv(o.size, floor(11.5 * s))
    local isz = numv(o.icon_size, floor(h * 0.56))
    local label = o.text
    local has_text = (label ~= nil and label ~= "")
    local cy = y + h * 0.5

    if o.icon and not has_text then
        W_icon(L, x + w * 0.5, cy, isz, o.icon, col, txt_a)
    elseif has_text and not o.icon then
        -- Pure text button: HarmonyOS Sans SC Medium (or true Bold when active)
        if L.ass then
            L.ass:text(x + w * 0.5, cy, label, {
                size = fs,
                font = active and theme.font_ui or (theme.font_medium or theme.font_ui),
                color = col,
                alpha = txt_a,
                align = 5,
                bold = active,
                shadow = 0.5,
                max_w = w - floor(8 * s),
                clip = L.clip,
            })
        end
    elseif o.icon and has_text then
        local tw = text_w(label, fs)
        local gap = floor(5 * s)
        local total = isz + gap + tw
        local cx = x + (w - total) * 0.5
        W_icon(L, cx + isz * 0.5, cy, isz, o.icon, col, txt_a)
        if L.ass then
            L.ass:text(cx + isz + gap + tw * 0.5, cy, label, {
                size = fs,
                font = active and theme.font_ui or (theme.font_medium or theme.font_ui),
                color = col,
                alpha = txt_a,
                align = 5,
                bold = active,
                shadow = 0.5,
                max_w = max(floor(16 * s), w - isz - gap - floor(8 * s)),
                clip = L.clip,
            })
        end
    end

    if id and (o.on_click or o.on_down or o.on_drag or o.on_up or o.on_wheel or o.on_dbl or o.on_rclick) then
        W_hit(L, id, x, y, w, h, {
            z = o.z or 41,
            pill = (o.pill ~= false) and true or false,
            cursor = o.cursor or "hand",
            tooltip = o.tooltip,
            on_click = o.on_click,
            on_down = o.on_down,
            on_drag = o.on_drag,
            on_up = o.on_up,
            on_wheel = o.on_wheel,
            on_dbl = o.on_dbl,
            on_rclick = o.on_rclick,
        })
    end
end

--- Tall glass tile: icon on top, label, optional sub-label (几何 / 硬解 row).
local function W_tile(L, x, y, w, h, id, o)
    if L.measure_only then return end
    o = o or {}
    local s = L.s or 1
    local active = o.active and true or false
    local ac = o.accent or theme.accent

    W_rr(L, x, y, w, h, floor(13 * s),
         active and ac or "FFFFFF", (active and 0.34 or 0.09) * L.fade,
         1, active and ac or "FFFFFF", (active and 0.62 or 0.16) * L.fade)

    local has_sub = (o.sub ~= nil and o.sub ~= "")
    local iy = has_sub and (y + h * 0.28) or (y + h * 0.36)
    local ly = has_sub and (y + h * 0.57) or (y + h * 0.70)
    W_icon(L, x + w * 0.5, iy, floor(16 * s), o.icon,
           theme.text_primary, (active and 1.0 or 0.94) * L.fade)
    W_text(L, x + w * 0.5, ly, o.label, floor(10.8 * s),
           theme.text_primary, (active and 1.0 or 0.92) * L.fade,
           5, w - floor(6 * s))
    if has_sub then
        W_text(L, x + w * 0.5, y + h * 0.80, o.sub, floor(9.5 * s),
               active and theme.text_primary or theme.text_secondary, (active and 0.96 or 0.85) * L.fade,
               5, w - floor(4 * s))
    end

    if id and o.on_click then
        W_hit(L, id, x, y, w, h, {
            z = o.z or 41, pill = false, cursor = "hand",
            tooltip = o.tooltip, on_click = o.on_click,
        })
    end
end

--- Section title row: icon + label + optional right side widget drawn by caller.
local function W_section(L, icon, title, count)
    local s = L.s or 1
    local x, y = L.x, L.y
    local bar_h = floor(24 * s)
    W_icon(L, x + floor(8 * s), y + bar_h * 0.5, floor(14 * s), icon,
           theme.accent, 0.92 * L.fade)

    local fs = floor(13 * s)
    W_text(L, x + floor(21 * s), y + bar_h * 0.5, title, fs,
           theme.text_primary, 0.96 * L.fade, 4, nil, theme.font_title or "HYQiHeiX1-65W")

    if count ~= nil then
        local tw = text_w(title, fs)
        W_text(L, x + floor(21 * s) + tw + floor(6 * s), y + bar_h * 0.5,
               "(" .. tostring(count) .. ")", floor(10.5 * s),
               theme.text_muted, 0.70 * L.fade, 4)
    end
    return y + bar_h
end

--- Apple-style liquid slider with a draggable knob.
--- o = { label, value_text, value, min, max, center, integer, step,
---       on_change, id, row_h, track_h }
local function W_slider(L, x, y, w, id, o)
    o = o or {}
    local s = L.s or 1
    local fade = L.fade
    local row_h = numv(o.row_h, floor(44 * s))
    if L.measure_only then return y + row_h end

    W_text(L, x, y + floor(2 * s), o.label, floor(12 * s),
           theme.text_primary, 0.92 * fade, 7)
    W_text(L, x + w, y + floor(2 * s), o.value_text, floor(12 * s),
           theme.text_primary, 0.96 * fade, 9)

    local bh = numv(o.track_h, max(4, floor(5 * s)))
    local by = y + floor(24 * s)
    local radius = bh * 0.5
    local lo = numv(o.min, 0)
    local hi = numv(o.max, 1)
    if hi <= lo then hi = lo + 1 end

    -- track
    W_rr(L, x, by, w, bh, radius, "FFFFFF", 0.13 * fade, 1, "FFFFFF", 0.10 * fade)

    local v = clamp(numv(o.value, lo), lo, hi)
    local kx = x + w * ((v - lo) / (hi - lo))

    -- centre tick + centre-origin fill
    local ox = x
    if o.center ~= nil then
        local cp = clamp((numv(o.center, lo) - lo) / (hi - lo), 0, 1)
        ox = x + w * cp
        local tw = max(1, floor(1 * s))
        W_rr(L, ox - tw * 0.5, by - floor(2 * s), tw, bh + floor(4 * s),
             tw * 0.5, "FFFFFF", 0.24 * fade)
    end

    local fx1, fx2 = min(ox, kx), max(ox, kx)
    if (fx2 - fx1) > 0.8 then
        W_rr(L, fx1, by, fx2 - fx1, bh, radius, theme.accent, 0.85 * fade)
    end

    local kr = numv(o.knob_r, max(5, floor(7 * s)))
    local kcy = by + bh * 0.5
    if L.ass then
        L.ass:circle(kx, kcy, kr + floor(2.5 * s), theme.accent, 0.20 * fade,
                     0, nil, 0, L.clip)
        L.ass:circle(kx, kcy, kr, "FFFFFF", 0.96 * fade,
                     max(1, floor(1.4 * s)), theme.accent, 0.55 * fade, L.clip)
    end

    if o.on_change then
        local function apply(a, b)
            local px = to_xy(a, b)
            if not px then return end
            local rel = clamp((px - x) / w, 0, 1)
            local nv = lo + rel * (hi - lo)
            local st = numv(o.step, 0)
            if st > 0 then
                nv = floor(nv / st + 0.5) * st
            end
            if o.integer then
                nv = round_i(nv)
            end
            nv = clamp(nv, lo, hi)
            o.on_change(nv)
        end

        local hy = by - floor(10 * s)
        local hh = bh + floor(20 * s)
        W_hit(L, id, x - floor(6 * s), hy, w + floor(12 * s), hh, {
            z = o.z or 43, pill = false, cursor = "hand",
            tooltip = o.tooltip,
            on_down = function(a, b) apply(a, b) end,
            on_drag = function(a, b) apply(a, b) end,
        })
    end

    return y + row_h
end

--- Label + [-] [value] [+] row, shared by every stepper in the drawer.
--- o = { minus_icon, plus_icon, minus_text, plus_text, mw, vw, pw, gap, bh,
---       on_minus, on_value, on_plus, value_active, z }
local function W_stepper(L, x, y, w, h, idp, label, val_text, o)
    o = o or {}
    local s = L.s or 1
    local mw = numv(o.mw, floor(36 * s))
    local vw = numv(o.vw, floor(78 * s))
    local pw = numv(o.pw, mw)
    local gap = numv(o.gap, floor(6 * s))
    local bh = numv(o.bh, floor(26 * s))
    local total = mw + gap + vw + gap + pw
    local bx = x + w - total
    local by = y + (h - bh) * 0.5
    local z = o.z or 41
    if L.measure_only then return by + bh end

    if label then
        W_text(L, x, y + h * 0.5, label, floor(11.8 * s),
               theme.text_secondary, 0.84 * L.fade, 4, w - total - floor(8 * s))
    end

    local m_icon = o.minus_icon
    local p_icon = o.plus_icon
    if not m_icon and (not o.minus_text or o.minus_text == "") then m_icon = "minus" end
    if not p_icon and (not o.plus_text or o.plus_text == "") then p_icon = "plus" end

    W_btn(L, bx, by, mw, bh, idp .. "_minus", {
        icon = m_icon, text = o.minus_text,
        size = floor(10.5 * s), icon_size = floor(12 * s),
        tooltip = o.minus_tooltip,
        on_click = o.on_minus, z = z,
    })
    W_btn(L, bx + mw + gap, by, vw, bh, idp .. "_value", {
        text = val_text, size = floor(11 * s), active = o.value_active,
        tooltip = o.value_tooltip, on_click = o.on_value, z = z,
    })
    W_btn(L, bx + mw + gap + vw + gap, by, pw, bh, idp .. "_plus", {
        icon = p_icon, text = o.plus_text,
        size = floor(10.5 * s), icon_size = floor(12 * s),
        tooltip = o.plus_tooltip,
        on_click = o.on_plus, z = z,
    })

    return by + bh
end

M.W_text = W_text
M.W_rr = W_rr
M.W_icon = W_icon
M.W_hit = W_hit
M.W_vis = W_vis
M.W_btn = W_btn
M.W_tile = W_tile
M.W_section = W_section
M.W_slider = W_slider
M.W_stepper = W_stepper
M.gap_or = gap_or

-- ---------------------------------------------------------------------------
-- Layout state helpers
-- ---------------------------------------------------------------------------

local function save_layout_prefs(actions)
    if type(actions) ~= "table" then return end
    local fn = actions.save_ui_prefs
    if type(fn) == "function" then
        pcall(fn, actions)
    end
end

local function custom_tab_index(state)
    if type(state) == "table" then
        local idx = tonumber(state.drawer_custom_tab_index)
        if idx then return idx end
        if type(state.drawer_tab_index) == "table" then
            idx = tonumber(state.drawer_tab_index.custom)
            if idx then return idx end
        end
    end
    return M.CUSTOM_TAB_INDEX
end

local function set_drawer_tab_x(state, idx)
    if type(state) ~= "table" then return end
    local anim = state.anim
    if type(anim) ~= "table" then return end
    local done = false
    if type(anim.snap) == "function" then
        local ok = pcall(anim.snap, anim, "drawer_tab_x", idx)
        done = ok and true or false
    end
    if not done and type(anim.set) == "function" then
        pcall(anim.set, anim, "drawer_tab_x", idx)
    end
end

local function find_custom_index(state, mod_id)
    if type(state) ~= "table" or type(state.custom_modules) ~= "table" then return nil end
    local cm = state.custom_modules
    for i = 1, #cm do
        local it = cm[i]
        local id = (type(it) == "table") and it.id or it
        if id == mod_id then return i end
    end
    return nil
end

local function remove_custom_entry(state, mod_id)
    if type(state) ~= "table" or type(state.custom_modules) ~= "table" then return end
    local out = {}
    local cm = state.custom_modules
    for i = 1, #cm do
        local it = cm[i]
        local id = (type(it) == "table") and it.id or it
        if id ~= mod_id then out[#out + 1] = it end
    end
    state.custom_modules = out
end

local function remove_float_entry(state, mod_id)
    if type(state) ~= "table" or type(state.floating_panels) ~= "table" then return nil end
    local fp = state.floating_panels
    local out = {}
    local removed = nil
    for i = 1, #fp do
        local p = fp[i]
        if type(p) == "table" and p.id == mod_id then
            removed = p
        else
            out[#out + 1] = p
        end
    end
    state.floating_panels = out
    return removed
end

local function has_custom_tab(state)
    if type(state) ~= "table" then return false end
    if type(state.mod_drag) == "table" and state.mod_drag.active == true then
        return true
    end
    if type(state.custom_modules) == "table" and #state.custom_modules > 0 then
        return true
    end
    return false
end

local function get_location(state, mod_id)
    if type(state) ~= "table" then return "tab" end
    local cm = state.custom_modules
    if type(cm) == "table" then
        for i = 1, #cm do
            local it = cm[i]
            local id = (type(it) == "table") and it.id or it
            if id == mod_id then return "custom" end
        end
    end
    local fp = state.floating_panels
    if type(fp) == "table" then
        for i = 1, #fp do
            local p = fp[i]
            if type(p) == "table" and p.id == mod_id then return "float" end
        end
    end
    return "tab"
end

local function move_to_custom(state, actions, mod_id, insert_idx)
    if type(state) ~= "table" then return end
    if type(state.floating_panels) == "table" then
        remove_float_entry(state, mod_id)
    end
    if type(state.custom_modules) ~= "table" then
        state.custom_modules = {}
    end
    remove_custom_entry(state, mod_id)
    local cm = state.custom_modules
    local idx = tonumber(insert_idx)
    if idx then
        idx = floor(idx)
        if idx < 0 then idx = 0 end
        if idx > #cm then idx = #cm end
    else
        idx = #cm
    end
    table.insert(cm, idx + 1, mod_id)

    save_layout_prefs(actions)
    state.drawer_open = true
    state.drawer_tab = "custom"
    state.last_drawer_tab = "custom"
    if state.anim then
        set_drawer_tab_x(state, custom_tab_index(state))
    end
end

local function detach_to_float(state, actions, mod_id, mx, my)
    if type(state) ~= "table" then return end
    if type(state.custom_modules) == "table" then
        remove_custom_entry(state, mod_id)
    end
    if type(state.floating_panels) ~= "table" then
        state.floating_panels = {}
    end
    remove_float_entry(state, mod_id)

    local mod = M.BY_ID[mod_id]
    local default_w = mod and numv(mod.default_w, 336) or 336
    local sw = numv(state.w, 1280)
    local sh = numv(state.h, 720)
    local s = numv(state.scale, 1)
    if s <= 0 then s = 1 end
    local fw = min(default_w * s, sw * 0.42)
    local fh = floor(220 * s)
    local px = numv(mx, sw * 0.5)
    local py = numv(my, sh * 0.25)
    local rx = clamp((px - fw * 0.5) / max(1, sw - fw), 0, 1)
    local ry = clamp((py - floor(16 * s)) / max(1, sh - fh), 0, 1)

    local fp = state.floating_panels
    fp[#fp + 1] = {
        id = mod_id,
        rx = rx,
        ry = ry,
        collapsed = false,
        scroll = 0,
    }
    save_layout_prefs(actions)
end

local function dock_back(state, actions, mod_id)
    if type(state) ~= "table" then return end
    if type(state.custom_modules) == "table" then
        remove_custom_entry(state, mod_id)
    end
    if type(state.floating_panels) == "table" then
        remove_float_entry(state, mod_id)
    end
    save_layout_prefs(actions)

    local still_custom = type(state.custom_modules) == "table" and #state.custom_modules > 0
    if state.drawer_tab == "custom" and not still_custom then
        local mod = M.BY_ID[mod_id]
        local target = (mod and mod.tab and mod.tab ~= "custom") and mod.tab or "playlist"
        state.drawer_tab = target
        state.last_drawer_tab = target
        local idx = TAB_INDEX[target]
        if idx and state.anim then
            set_drawer_tab_x(state, idx)
        end
    end
end

local function bring_float_to_front(state, mod_id)
    if type(state) ~= "table" or type(state.floating_panels) ~= "table" then return end
    local fp = state.floating_panels
    local idx = nil
    for i = 1, #fp do
        local p = fp[i]
        if type(p) == "table" and p.id == mod_id then
            idx = i
            break
        end
    end
    if not idx or idx >= #fp then return end
    local entry = table.remove(fp, idx)
    fp[#fp + 1] = entry
end

local function custom_insert_index(state, mod_id, mx, my)
    local body = state.drawer_body_rect
    if not pt_in(body, mx, my) then return nil end
    local boxes = state.custom_mod_boxes
    if type(boxes) ~= "table" then return nil end
    local list = {}
    for i = 1, #boxes do
        local b = boxes[i]
        if type(b) == "table" then list[#list + 1] = b end
    end
    if #list == 0 then
        for k, v in pairs(boxes) do
            if type(v) == "table" and tonumber(v.y) then
                if v.id == nil and type(k) == "string" then
                    list[#list + 1] = { id = k, x = v.x, y = v.y, w = v.w, h = v.h }
                else
                    list[#list + 1] = v
                end
            end
        end
        table.sort(list, function(a, b)
            return numv(a.y, 0) < numv(b.y, 0)
        end)
    end
    if #list == 0 then return nil end
    local count = 0
    local s = numv(state.scale, 1)
    for i = 1, #list do
        local b = list[i]
        if type(b) == "table" and b.id ~= mod_id then
            local by = numv(b.y, 0)
            local bh = numv(b.h, 0)
            if bh <= 0 then bh = floor(26 * s) end
            if my >= by + bh * 0.5 then
                count = count + 1
            end
        end
    end
    return count
end

local function compute_drag_target(state, mx, my)
    local result = { kind = "float", insert_idx = nil }
    if type(state) ~= "table" then return result end
    local d = state.mod_drag
    if type(d) ~= "table" then return result end

    mx = numv(mx, numv(d.cur_x, 0))
    my = numv(my, numv(d.cur_y, 0))
    local mod_id = d.mod_id
    local mod = M.BY_ID[mod_id]
    local source = d.source or "tab"

    result.mod_id = mod_id
    result.mod = mod
    result.source = source

    local rect_drawer = state.drawer_rect
    local rect_custom_tab = state.drawer_custom_tab_rect
    local rect_edge = state.custom_edge_drop_rect
    local rect_home = state.drawer_home_tab_rect
    local drawer_open = state.drawer_open == true
    local cur_tab = state.drawer_tab
    local in_drawer = pt_in(rect_drawer, mx, my)

    -- 1. "custom": custom tab banner, right-edge dock strip, or open custom tab
    local is_custom = pt_in(rect_custom_tab, mx, my)
        or pt_in(rect_edge, mx, my)
        or (drawer_open and cur_tab == "custom" and in_drawer)
    if is_custom then
        result.kind = "custom"
        result.insert_idx = custom_insert_index(state, mod_id, mx, my)
        return result
    end

    -- 2. "home_tab": dropped onto old home tab rect (from custom or float)
    if source == "custom" or source == "float" then
        local mod_tab = mod and mod.tab
        local over_home = (in_drawer and mod_tab ~= nil and cur_tab == mod_tab)
            or pt_in(rect_home, mx, my)
        if over_home then
            result.kind = "home_tab"
            return result
        end
    end

    -- 3. outside drawer -> float
    if not in_drawer then
        result.kind = "float"
        return result
    end

    -- 4. inside drawer on non-custom, non-home tab
    if source == "custom" then
        -- keep in custom at its current slot
        result.kind = "custom"
        local idx = find_custom_index(state, mod_id)
        if idx then result.insert_idx = idx - 1 end
        return result
    elseif source == "tab" then
        if mod and mod.tab == cur_tab then
            -- tiny slip inside the same tab: cancel drag (no-op)
            result.kind = "cancel"
            return result
        end
    end

    result.kind = "float"
    return result
end

local function finish_drag(state, actions, ctx, mx, my)
    if type(state) ~= "table" then return end
    local d = state.mod_drag
    if type(d) ~= "table" or not d.active then
        state.mod_drag = nil
        return
    end
    local target = compute_drag_target(state, mx, my)
    state.mod_drag = nil

    local mod_id = d.mod_id
    if not mod_id then return end
    local kind = target and target.kind or "float"
    if kind == "custom" then
        move_to_custom(state, actions, mod_id, target.insert_idx)
    elseif kind == "home_tab" then
        dock_back(state, actions, mod_id)
        local mod = M.BY_ID[mod_id]
        if mod and mod.tab and state.drawer_tab ~= mod.tab then
            state.drawer_tab = mod.tab
            state.last_drawer_tab = mod.tab
            local idx = TAB_INDEX[mod.tab]
            if idx and state.anim then
                set_drawer_tab_x(state, idx)
            end
        end
    elseif kind == "float" then
        detach_to_float(state, actions, mod_id, mx, my)
    end
end

M.save_layout_prefs = save_layout_prefs
M.has_custom_tab = has_custom_tab
M.get_location = get_location
M.move_to_custom = move_to_custom
M.detach_to_float = detach_to_float
M.dock_back = dock_back
M.bring_float_to_front = bring_float_to_front
M.compute_drag_target = compute_drag_target
M.finish_drag = finish_drag

-- ---------------------------------------------------------------------------
-- Draggable module header
-- ---------------------------------------------------------------------------

local function W_mod_header(L, mod, opts)
    opts = opts or {}
    local s = L.s or 1
    local x, y, w = L.x, L.y, L.w
    local header_h = floor(numv(opts.header_h, 26) * s)
    if header_h < floor(18 * s) then header_h = floor(18 * s) end
    local cy = y + header_h * 0.5

    -- Reserve right-side action button width before laying down the drag hit.
    local ret_w = opts.in_custom and floor(42 * s) or 0
    local ret_gap = ret_w > 0 and floor(6 * s) or 0
    local right_edge = x + w - ret_w - ret_gap
    local reserved = 0
    if type(opts.right_fn) == "function" then
        local r = opts.right_fn(L, x, y, right_edge, header_h)
        reserved = numv(r, numv(opts.right_reserved_w, 0))
    elseif opts.right_reserved_w then
        reserved = numv(opts.right_reserved_w, 0)
    end
    local max_text_right = right_edge - reserved

    -- subtle 2 short pill bars as drag grip
    if not L.measure_only then
        local bar_w = max(1, floor(2 * s))
        local bar_h = floor(7 * s)
        W_rr(L, x + floor(3 * s), cy - bar_h * 0.5, bar_w, bar_h, bar_w * 0.5,
             "FFFFFF", 0.32 * L.fade, 0, nil, 0)
        W_rr(L, x + floor(6.5 * s), cy - bar_h * 0.5, bar_w, bar_h, bar_w * 0.5,
             "FFFFFF", 0.32 * L.fade, 0, nil, 0)
    end

    W_icon(L, x + floor(16 * s), cy, floor(14 * s), opts.icon or mod.icon,
           opts.icon_color or theme.accent, 0.92 * L.fade)

    local title_x = x + floor(29 * s)
    local title_fs = floor(numv(opts.title_size, 12.8) * s)
    local title = opts.title or mod.title or ""
    local title_max = max(floor(20 * s), max_text_right - title_x - floor(4 * s))
    W_text(L, title_x, cy, title, title_fs, theme.text_primary, 0.96 * L.fade, 4,
           title_max, theme.font_title or "HYQiHeiX1-65W")

    if opts.count_text ~= nil then
        local cnt_txt = tostring(opts.count_text)
        if cnt_txt ~= "" then
            if cnt_txt:sub(1, 1) ~= "(" then cnt_txt = "(" .. cnt_txt .. ")" end
            local tw = text_w(title, title_fs)
            local cx = title_x + min(tw, title_max) + floor(6 * s)
            if cx < max_text_right - floor(8 * s) then
                W_text(L, cx, cy, cnt_txt, floor(10.5 * s), theme.text_muted,
                       0.70 * L.fade, 4, max(floor(10 * s), max_text_right - cx))
            end
        end
    end

    if opts.in_custom then
        local rx_btn = x + w - ret_w
        local bh = floor(numv(opts.ret_h, 22) * s)
        local by = y + (header_h - bh) * 0.5
        W_btn(L, rx_btn, by, ret_w, bh, "drawer_mod_hdr_ret_" .. tostring(mod.id), {
            text = "归位",
            size = floor(10.2 * s),
            r = floor(10 * s),
            z = 45,
            tooltip = "放回原所属页签",
            on_click = function()
                dock_back(L.state or {}, L.actions, mod.id)
            end,
        })
    end

    local drag_w = w - reserved - ret_w - ret_gap - floor(6 * s)
    if drag_w < floor(24 * s) then drag_w = floor(24 * s) end
    W_hit(L, "mod_drag_" .. tostring(mod.id), x, y, drag_w, header_h, {
        z = 43,
        pill = true,
        cursor = "hand",
        tooltip = "拖动以移动到「自定义」或悬浮显示",
        on_down = function(mx, my)
            local st = L.state or {}
            local px = numv(mx, 0)
            local py = numv(my, 0)
            st.mod_drag = {
                mod_id = mod.id,
                title = mod.title,
                icon = mod.icon,
                source = opts.in_custom and "custom" or "tab",
                source_tab = mod.tab,
                start_x = px,
                start_y = py,
                cur_x = px,
                cur_y = py,
                active = false,
                hover_custom_since = nil,
            }
        end,
        on_drag = function(mx, my)
            local st = L.state or {}
            local d = st.mod_drag
            if type(d) ~= "table" or d.mod_id ~= mod.id then return end
            local px = numv(mx, numv(d.cur_x, 0))
            local py = numv(my, numv(d.cur_y, 0))
            d.cur_x = px
            d.cur_y = py
            if not d.active
                and (abs(px - numv(d.start_x, 0)) + abs(py - numv(d.start_y, 0)) > floor(6 * s)) then
                d.active = true
            end
            if d.active and st.drawer_open then
                if pt_in(st.drawer_custom_tab_rect, px, py) then
                    local t = now_time()
                    if not d.hover_custom_since then d.hover_custom_since = t end
                    if (t - d.hover_custom_since) >= 0.25 and st.drawer_tab ~= "custom" then
                        st.drawer_tab = "custom"
                        st.last_drawer_tab = "custom"
                        if st.anim then set_drawer_tab_x(st, custom_tab_index(st)) end
                    end
                else
                    d.hover_custom_since = nil
                end
            end
        end,
        on_up = function(mx, my)
            finish_drag(L.state or {}, L.actions, L.ctx, mx, my)
        end,
    })

    return y + header_h
end

M.W_mod_header = W_mod_header

-- Forward declaration table for module renderers (filled at the bottom).
local MOD_RENDER = {}

-- ---------------------------------------------------------------------------
-- Module 1 — 播放列表 (PotPlayer-faithful multi-album, search, auto-load, drag-sort)
-- ---------------------------------------------------------------------------

local function mod_pl_list(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, actions, ctx = L.state or {}, L.actions, L.ctx
    local pm = ctx and ctx.pm
    local gap = floor(5 * s)
    local row_h = floor(44 * s)
    local list = type(state.playlist) == "table" and state.playlist or {}
    local dur_map = recent_duration_map(state)

    if not opts.skip_header then
        local hy = L.y
        L.y = W_mod_header(L, mod, {
            in_custom = opts.in_custom,
            header_h = 28,
            count_text = #list,
            right_fn = function() return 0 end,
        }) + floor(4 * s)
    end

    -- ---- 1. Album Tabs Strip ----------------------------------------------
    local albums = (type(state.pl_albums) == "table" and #state.pl_albums > 0)
        and state.pl_albums
        or { { id = "default", name = "默认专辑", items = {} } }
    local active_alb = state.pl_active_album or albums[1].id

    local alb_h = floor(26 * s)
    local add_alb_w = floor(26 * s)
    local alb_gap = floor(5 * s)
    local alb_avail = w - add_alb_w - alb_gap
    local max_tabs = min(#albums, 4)
    local tab_w = floor((alb_avail - alb_gap * max(0, max_tabs - 1)) / max(1, max_tabs))
    tab_w = min(tab_w, floor(110 * s))

    if W_vis(L, L.y, alb_h) then
        local ax = x
        for i = 1, max_tabs do
            local alb = albums[i]
            local is_act = (alb.id == active_alb)
            local tx = ax + (i - 1) * (tab_w + alb_gap)
            local aid = alb.id
            W_btn(L, tx, L.y, tab_w, alb_h, "drawer_pl_album_" .. i, {
                text = alb.name, size = floor(10.5 * s), r = floor(9 * s),
                active = is_act,
                tooltip = "切换专辑：" .. tostring(alb.name) .. "（右键管理）",
                on_click = function()
                    if pm then pm:switch_album(aid) end
                end,
                on_rclick = function(mx, my)
                    open_pl_menu(ctx, pm, nil, aid, "album", mx, my)
                end,
            })
        end
        W_btn(L, x + w - add_alb_w, L.y, add_alb_w, alb_h, "drawer_pl_album_new", {
            icon = "plus", size = floor(10 * s), icon_size = floor(11 * s), r = floor(9 * s),
            tooltip = "新建播放列表专辑",
            on_click = function()
                if pm then pm:new_album(nil) end
            end,
        })
    end
    L.y = L.y + alb_h + floor(6 * s)

    -- ---- 2. Search Bar + PotPlayer Auto-Load Chip -------------------------
    local sb_h = floor(28 * s)
    local auto_w = floor(54 * s)
    local sb_w = w - auto_w - floor(6 * s)
    local query = tostring(state.pl_search_query or "")
    local search_on = (state.pl_search_active == true)
    local mode = tostring(state.playlist_auto_load or "similar"):lower()

    if W_vis(L, L.y, sb_h) then
        local sy = L.y
        W_rr(L, x, sy, sb_w, sb_h, floor(10 * s),
             search_on and theme.accent or "FFFFFF",
             (search_on and 0.14 or 0.07) * L.fade,
             1, search_on and theme.accent or "FFFFFF",
             (search_on and 0.65 or 0.16) * L.fade)

        local disp_q = query
        local q_col = theme.text_primary
        local q_alpha = 0.94
        if disp_q == "" and not search_on then
            disp_q = "搜索列表... (Ctrl+F)"
            q_col = theme.text_muted
            q_alpha = 0.72
        elseif search_on then
            disp_q = disp_q .. "|"
        end
        W_icon(L, x + floor(12 * s), sy + sb_h * 0.5, floor(12 * s), "sparkles",
               search_on and theme.accent or theme.text_muted, 0.80 * L.fade)
        local clr_reserve = (query ~= "") and floor(24 * s) or floor(8 * s)
        W_text(L, x + floor(24 * s), sy + sb_h * 0.5, disp_q, floor(11 * s),
               q_col, q_alpha * L.fade, 4, sb_w - floor(24 * s) - clr_reserve)

        if query ~= "" then
            W_icon(L, x + sb_w - floor(12 * s), sy + sb_h * 0.5, floor(10 * s),
                   "close", theme.text_muted, 0.85 * L.fade)
            W_hit(L, "drawer_pl_search_clear", x + sb_w - floor(24 * s), sy, floor(24 * s), sb_h, {
                z = 46, pill = true, cursor = "hand", tooltip = "清除搜索关键字",
                on_click = function()
                    state.pl_search_query = ""
                    state.drawer_scroll = 0
                end,
            })
        end

        W_hit(L, "drawer_pl_search_box", x, sy, sb_w - (query ~= "" and floor(24 * s) or 0), sb_h, {
            z = 42, pill = false, cursor = "hand",
            tooltip = "点击输入关键字过滤列表（Enter 确认 / Esc 退出）|Ctrl+F",
            on_click = function()
                if ctx and type(ctx.set_pl_search_active) == "function" then
                    ctx.set_pl_search_active(not search_on)
                else
                    state.pl_search_active = not search_on
                end
            end,
        })

        W_btn(L, x + sb_w + floor(6 * s), sy, auto_w, sb_h, "drawer_pl_autoload", {
            text = AUTO_LOAD_BADGE[mode] or "相似",
            size = floor(10.2 * s), r = floor(10 * s),
            active = (mode ~= "single"),
            tooltip = "自动加载同文件夹策略：" .. (AUTO_LOAD_BADGE[mode] or mode) .. "（点击切换）",
            on_click = function()
                if pm then pm:cycle_auto_load_mode() end
            end,
        })
    end
    L.y = L.y + sb_h + floor(4 * s)

    -- ---- 3. Filtered rows & PotPlayer count caption -----------------------
    local filtered
    if pm and type(pm.filter_list) == "function" then
        filtered = pm:filter_list(list, query)
    else
        filtered = {}
        for i = 1, #list do filtered[i] = { item = list[i], orig_pos = i } end
    end

    local cur_pos_1 = tonumber(state.playlist_pos) or -1
    local meta_h = floor(18 * s)
    if W_vis(L, L.y, meta_h) then
        local cap
        if query ~= "" then
            cap = fmt("匹配 %d / 共 %d 项", #filtered, #list)
        elseif #list > 0 and cur_pos_1 >= 1 then
            cap = fmt("第 %d / 共 %d 项 · 双击播放 / 拖动排序", cur_pos_1, #list)
        else
            cap = fmt("共 %d 项 · 双击播放 / 右键菜单", #list)
        end
        W_text(L, x + floor(2 * s), L.y + meta_h * 0.5, cap, floor(10 * s),
               theme.text_muted, 0.72 * L.fade, 4, w - floor(4 * s))
    end
    L.y = L.y + meta_h + floor(4 * s)

    if #list == 0 then
        local cy = L.y + floor(6 * s)
        local card_h = floor(92 * s)
        W_rr(L, x, cy, w, card_h, floor(16 * s),
             "FFFFFF", 0.05 * L.fade, 1, "FFFFFF", 0.12 * L.fade)
        W_icon(L, x + w * 0.5, cy + floor(28 * s), floor(22 * s),
               "music", theme.text_muted, 0.80 * L.fade)
        W_text(L, x + w * 0.5, cy + floor(58 * s),
               "播放列表为空，拖入文件或点击下方 + 添加", floor(11 * s),
               theme.text_muted, 0.85 * L.fade, 5, w - floor(24 * s))
        L.y = cy + card_h + floor(8 * s)
        return
    end

    if #filtered == 0 then
        local cy = L.y + floor(6 * s)
        local card_h = floor(72 * s)
        W_rr(L, x, cy, w, card_h, floor(14 * s),
             "FFFFFF", 0.05 * L.fade, 1, "FFFFFF", 0.12 * L.fade)
        W_text(L, x + w * 0.5, cy + card_h * 0.5,
               "没有匹配 \"" .. query .. "\" 的项目", floor(11 * s),
               theme.text_muted, 0.85 * L.fade, 5, w - floor(20 * s))
        L.y = cy + card_h + floor(8 * s)
        return
    end

    local drag = state.pl_drag
    local row_boxes = {}
    local can_drag = (query == "" and #filtered > 1 and pm ~= nil)
    local font_scale = (theme and tonumber(theme.ui_font_scale)) or 1.0
    if type(state.pl_expanded) ~= "table" then state.pl_expanded = {} end
    local pl_expanded = state.pl_expanded

    for fi = 1, #filtered do
        local entry = filtered[fi]
        local it = entry.item
        local orig_1 = entry.orig_pos
        if type(it) ~= "table" then it = { title = tostring(it) } end
        if type(orig_1) ~= "number" then orig_1 = fi end

        local ry = L.y
        local raw_idx = numv(it.index, orig_1 - 1)
        local pos0 = orig_1 - 1
        local cur = (it.current == true) or (cur_pos_1 == orig_1)
        local sel = (pm and pm:is_selected(pos0))
            or (type(state.pl_selected) == "table" and state.pl_selected[pos0] == true)
        local is_dragging_this = (type(drag) == "table" and drag.active and drag.from_pos == pos0)

        local fn_str = tostring(it.filename or "")
        local is_url = fn_str:match("^%a[%w+.-]*://") ~= nil
        local title
        if is_url then
            title = strv(it.title, strv(basename(fn_str), strv(it.name, "未命名")))
        else
            -- Local filename display invariant: basename(fn_str) for local files.
            title = strv(basename(fn_str), strv(it.title, strv(it.name, "未命名")))
        end

        local exp_key = (fn_str ~= "" and fn_str) or ("idx:" .. tostring(orig_1))
        local is_exp = (pl_expanded[exp_key] == true)
        local title_fs = floor(12 * s)
        local title_x = cur and (x + floor(48 * s)) or (x + floor(36 * s))

        local fn_key = type(it.filename) == "string" and it.filename:lower() or ""
        local dur = (cur and numv(state.duration, 0) > 0 and state.duration) or dur_map[fn_key]
        local dur_txt = (dur and dur > 0) and fmt_time(dur) or nil
        local dur_w = dur_txt and (text_w(dur_txt, floor(10 * s)) + floor(8 * s)) or 0
        local title_max = max(floor(24 * s), w - (title_x - x) - floor(30 * s) - dur_w)

        local lines = nil
        local line_h = 0
        local pad_v = 0
        local this_row_h = row_h
        if is_exp then
            local wrap_w = max(floor(24 * s), title_max - floor(6 * s))
            lines = (ass_draw and ass_draw.wrap_text) and ass_draw.wrap_text(title, wrap_w, title_fs) or { title }
            line_h = max(floor(16 * s), floor(18.5 * s * font_scale))
            pad_v = max(floor(10 * s), floor(11 * s * max(1, font_scale * 0.9)))
            this_row_h = max(row_h, pad_v * 2 + #lines * line_h)
        end

        row_boxes[fi] = { y = ry, h = this_row_h, pos0 = pos0 }
        L.y = L.y + this_row_h + gap

        if W_vis(L, ry, this_row_h) then
            local cy = ry + row_h * 0.5
            local cy_top = ry + floor(row_h * 0.5)

            local fill_c = cur and theme.accent or "FFFFFF"
            local fill_a = cur and 0.22 or (sel and 0.14 or 0.055)
            local bd_c   = (sel or cur) and theme.accent or "FFFFFF"
            local bd_a   = sel and 0.72 or (cur and 0.45 or 0.10)
            if is_dragging_this then fill_a = 0.04; bd_a = 0.25 end

            W_rr(L, x, ry, w, this_row_h, floor(13 * s),
                 fill_c, fill_a * L.fade, 1, bd_c, bd_a * L.fade)

            local num_x
            if cur then
                W_icon(L, x + floor(14 * s), cy_top, floor(11.5 * s),
                       state.pause and "pause" or "play", theme.accent, 1.0 * L.fade)
                num_x = x + floor(28 * s)
            else
                num_x = x + floor(13 * s)
            end

            W_text(L, num_x, cy_top, fmt("%02d", orig_1), floor(10.5 * s),
                   cur and theme.accent or theme.text_muted,
                   (cur and 0.96 or 0.58) * L.fade, 4)

            local title_alpha = (cur and 1.0 or (sel and 0.96 or 0.86)) * L.fade
            if is_exp then
                for li = 1, #lines do
                    local ly = ry + pad_v + (li - 0.5) * line_h
                    W_text(L, title_x, ly, lines[li], title_fs,
                           theme.text_primary, title_alpha, 4, nil)
                end
            else
                W_text(L, title_x, cy, title, title_fs,
                       theme.text_primary, title_alpha, 4, title_max)
            end

            if dur_txt then
                W_text(L, x + w - floor(28 * s), cy_top, dur_txt, floor(10 * s),
                       theme.text_muted, 0.70 * L.fade, 6)
            end

            W_icon(L, x + w - floor(15 * s), cy_top, floor(10.5 * s),
                   "close", theme.text_muted, 0.45 * L.fade)

            local item_ref = it
            local p0 = pos0
            local r0 = raw_idx
            local exp_is = is_exp
            local exp_key_row = exp_key
            W_hit(L, "drawer_pl_" .. tostring(orig_1), x, ry,
                      w - floor(28 * s), this_row_h, {
                          z = 40, pill = false, cursor = "hand",
                          tooltip = "单击选中 / 双击播放 / 拖动排序 / 右键菜单",
                          on_down = function(_, my)
                              if can_drag then
                                  state.pl_drag = {
                                      from_pos = p0,
                                      start_y = my,
                                      cur_y = my,
                                      target_pos = p0,
                                      active = false,
                                  }
                              end
                          end,
                          on_drag = function(_, my)
                              local d = state.pl_drag
                              if not can_drag or type(d) ~= "table" or d.from_pos ~= p0 then return end
                              d.cur_y = my
                              if not d.active and math.abs(my - d.start_y) > floor(6 * s) then
                                  d.active = true
                                  if pm then pm:select_only(p0) end
                              end
                              if d.active then
                                  local target = p0
                                  if #row_boxes > 0 then
                                      local best_i = 1
                                      local best_dist = abs(my - row_boxes[1].y)
                                      for bi = 2, #row_boxes do
                                          local dist = abs(my - row_boxes[bi].y)
                                          if dist < best_dist then
                                              best_dist = dist
                                              best_i = bi
                                          end
                                      end
                                      local box = row_boxes[best_i]
                                      target = box and box.pos0 or (best_i - 1)
                                  end
                                  d.target_pos = clamp(target, 0, #list - 1)
                              end
                          end,
                          on_up = function(mx, my)
                              local d = state.pl_drag
                              state.pl_drag = nil
                              if type(d) == "table" and d.active then
                                  if pm and d.target_pos ~= d.from_pos then
                                      pm:move_item(d.from_pos, d.target_pos)
                                  end
                                  return
                              end
                              local inside_row = mx and my
                                  and mx >= x and mx <= (x + w - floor(28 * s))
                                  and my >= ry and my <= (ry + this_row_h)
                              if inside_row then
                                  if pm then
                                      if pm:is_selected(p0) and #pm:selected_indices() > 1 then
                                          pm:toggle_select(p0)
                                      else
                                          pm:select_only(p0)
                                      end
                                  end
                                  local now_t = now_time()
                                  if (now_t - (state.pl_dbl_suppress_at or -10)) > 0.45 then
                                      state.pl_last_click = { key = exp_key_row, prev = exp_is, t = now_t }
                                      if type(state.pl_expanded) ~= "table" then state.pl_expanded = {} end
                                      if exp_is then
                                          state.pl_expanded[exp_key_row] = nil
                                      else
                                          state.pl_expanded[exp_key_row] = true
                                      end
                                  end
                              end
                          end,
                          on_dbl = function()
                              local now_t = now_time()
                              if type(state.pl_last_click) == "table"
                                  and state.pl_last_click.key == exp_key_row
                                  and (now_t - (state.pl_last_click.t or 0)) <= 0.45 then
                                  if type(state.pl_expanded) ~= "table" then state.pl_expanded = {} end
                                  state.pl_expanded[exp_key_row] =
                                      state.pl_last_click.prev and true or nil
                              end
                              state.pl_dbl_suppress_at = now_t
                              state.pl_drag = nil
                              do_action(actions, "playlist_play", r0)
                          end,
                          on_rclick = function(mx, my)
                              if pm and not pm:is_selected(p0) then
                                  pm:select_only(p0)
                              end
                              open_pl_menu(ctx, pm, item_ref, nil, "item", mx, my)
                          end,
                      })
            W_hit(L, "drawer_pl_del_" .. tostring(orig_1),
                      x + w - floor(27 * s), cy_top - floor(12 * s),
                      floor(24 * s), floor(24 * s), {
                          z = 45, pill = true, cursor = "hand",
                          tooltip = "从播放列表移除|Del",
                          on_click = function()
                              do_action(actions, "playlist_remove", r0)
                          end,
                      })
        end
    end

    -- Draw drag insertion indicator line when reordering (variable-height aware)
    if not L.measure_only and type(drag) == "table" and drag.active and drag.target_pos ~= nil then
        local ti = floor(clamp(drag.target_pos, 0, max(0, #row_boxes - 1))) + 1
        local box = row_boxes[ti] or row_boxes[#row_boxes]
        local ins_y = nil
        if box then
            if drag.target_pos > drag.from_pos then
                ins_y = box.y + box.h + gap * 0.5
            else
                ins_y = box.y - gap * 0.5
            end
        end
        if ins_y and L.ass then
            ins_y = clamp(ins_y, L.body_y + 2, L.body_y + L.body_h - 2)
            L.ass:line(x, ins_y, x + w, ins_y, max(2, floor(2.5 * s)),
                       theme.accent, 0.96 * L.fade, L.clip)
        end
    end
end

MOD_RENDER.pl_list = mod_pl_list

-- ---------------------------------------------------------------------------
-- Module 2 — 音轨
-- ---------------------------------------------------------------------------

local function mod_tracks_audio(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, actions = L.state or {}, L.actions
    local atracks = state.audio_tracks
    if type(atracks) ~= "table" then atracks = {} end

    local aadv_w = floor(78 * s)
    local aadv_h = floor(23 * s)
    if not opts.skip_header then
        local hy = L.y
        L.y = W_mod_header(L, mod, {
            in_custom = opts.in_custom,
            count_text = #atracks,
            right_fn = function(Lh, hx, hy2, right_edge, hh)
                local bx = right_edge - aadv_w
                local by = hy2 + (hh - aadv_h) * 0.5
                W_btn(Lh, bx, by, aadv_w, aadv_h, "drawer_audio_adv", {
                    icon = "settings", text = "高级选项",
                    size = floor(10.0 * s), icon_size = floor(11 * s),
                    z = 45,
                    tooltip = "打开独立音频高级设置（设备/独占/滤镜/声道）",
                    on_click = function()
                        do_action(actions, "open_advanced_settings", "audio")
                    end,
                })
                return aadv_w
            end,
        }) + floor(4 * s)
    end

    local chip_h = floor(34 * s)
    if #atracks == 0 then
        W_text(L, x + floor(4 * s), L.y + chip_h * 0.5, "无可用音轨",
               floor(11.5 * s), theme.text_muted, 0.72 * L.fade, 4)
        L.y = L.y + chip_h
    else
        for i = 1, #atracks do
            local t = atracks[i]
            if type(t) ~= "table" then t = { id = t } end
            local ry = L.y
            L.y = L.y + chip_h + gap_or(L, 6)

            if W_vis(L, ry, chip_h) then
                local sel = t.selected == true
                if not sel and state.aid ~= nil and t.id ~= nil then
                    sel = (tostring(state.aid) == tostring(t.id))
                end
                local cy = ry + chip_h * 0.5
                local label = strv(t.title, strv(t.lang, "音轨 " .. tostring(t.id or i)))

                W_rr(L, x, ry, w, chip_h, floor(11 * s),
                     sel and theme.accent or "FFFFFF", (sel and 0.18 or 0.07) * L.fade,
                     1, sel and theme.accent or "FFFFFF", (sel and 0.42 or 0.12) * L.fade)

                W_text(L, x + floor(12 * s), cy, label, floor(12 * s),
                       theme.text_primary, (sel and 1.0 or 0.84) * L.fade,
                       4, w - floor(112 * s))

                local meta = {}
                if strv(t.lang, nil) then meta[#meta + 1] = tostring(t.lang) end
                if strv(t.codec, nil) then meta[#meta + 1] = tostring(t.codec) end
                local sub = concat(meta, " · ")
                if sub ~= "" then
                    W_text(L, x + w - floor(34 * s), cy, sub, floor(10.5 * s),
                           theme.text_muted, 0.70 * L.fade, 6, floor(88 * s))
                end
                if sel then
                    W_icon(L, x + w - floor(16 * s), cy, floor(12 * s),
                           "check", theme.accent, 1.0 * L.fade)
                end

                W_hit(L, "drawer_audio_" .. tostring(i), x, ry, w, chip_h, {
                    z = 41, pill = false, cursor = "hand", tooltip = label,
                    on_click = function()
                        do_action(actions, "set_audio", t.id)
                    end,
                })
            end
        end
    end

    -- audio delay stepper
    local rh = floor(38 * s)
    local ry = L.y + floor(2 * s)
    local adel = numv(state.audio_delay, 0)
    W_stepper(L, x, ry, w, rh, "drawer_adly", "音频延迟",
              one_dp(adel), {
                  vw = floor(76 * s),
                  minus_tooltip = "音频提前 0.1 秒",
                  value_tooltip = "点击将音频延迟归零",
                  plus_tooltip = "音频延后 0.1 秒",
                  on_minus = function()
                      do_action(actions, "add_audio_delay", -0.1)
                  end,
                  on_value = function()
                      do_action(actions, "reset_audio_delay")
                  end,
                  on_plus = function()
                      do_action(actions, "add_audio_delay", 0.1)
                  end,
                  value_active = abs(adel) > 0.001,
              })
    L.y = ry + rh + floor(12 * s)
end

MOD_RENDER.tracks_audio = mod_tracks_audio

-- ---------------------------------------------------------------------------
-- Module 3 — 字幕
-- ---------------------------------------------------------------------------

local function mod_tracks_sub(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, actions = L.state or {}, L.actions
    local stracks = state.sub_tracks
    if type(stracks) ~= "table" then stracks = {} end

    -- XML danmaku tracks are unrenderable by mpv's ass renderer (codec
    -- "unknown" + title/lang containing "danmaku"); hide them from the list.
    local vis_tracks = {}
    for i = 1, #stracks do
        local tr = stracks[i]
        if type(tr) ~= "table" then tr = { id = tr } end
        local tr_title = tostring(tr.title or tr.lang or "")
        local hide_dm = (tr.codec == "unknown"
            and tr_title:lower():find("danmaku", 1, true) ~= nil)
        if not hide_dm then
            vis_tracks[#vis_tracks + 1] = tr
        end
    end

    local av_w = floor(58 * s)
    local tv_w = floor(44 * s)
    local cc_w = floor(74 * s)
    local btn_h = floor(22 * s)
    local btn_gap = floor(6 * s)

    if not opts.skip_header then
        L.y = W_mod_header(L, mod, {
            in_custom = opts.in_custom,
            count_text = #vis_tracks,
            right_fn = function(Lh, hx, hy, right_edge, hh)
                local btn_y = hy + (hh - btn_h) * 0.5
                local add_x = right_edge - av_w
                local vis_x = add_x - btn_gap - tv_w
                local cc_x = vis_x - btn_gap - cc_w
                local has_cc = state.web_caps and state.web_caps.cc
                local draw_cc = has_cc and cc_x > hx + floor(84 * s)
                local reserved = av_w + btn_gap + tv_w
                if draw_cc then reserved = reserved + btn_gap + cc_w end

                W_btn(Lh, add_x, btn_y, av_w, btn_h, "drawer_sub_add", {
                    text = "+ 外挂", size = floor(10.2 * s),
                    z = 45,
                    tooltip = "加载本地外挂字幕文件",
                    on_click = function()
                        do_dialog(L.ctx, "open_subtitle", function(p)
                            if type(p) == "string" and p ~= "" then
                                do_action(actions, "load_sub_file", p)
                            end
                        end)
                    end,
                })
                local vis_on = (state.sub_visible ~= false)
                W_btn(Lh, vis_x, btn_y, tv_w, btn_h, "drawer_sub_vis", {
                    text = vis_on and "开" or "关",
                    active = vis_on,
                    size = floor(10.5 * s),
                    z = 45,
                    tooltip = "显示或隐藏字幕|V",
                    on_click = function()
                        do_action(actions, "toggle_sub")
                    end,
                })
                if draw_cc then
                    W_btn(Lh, cc_x, btn_y, cc_w, btn_h, "drawer_sub_cc", {
                        text = "网站 CC",
                        active = (state.web_cc_active == true),
                        size = floor(10.0 * s),
                        z = 45,
                        tooltip = state.web_cc_label
                            and ("网站 CC 字幕：" .. tostring(state.web_cc_label) .. "|Shift+C")
                            or "选择网站 CC 字幕|Shift+C",
                        on_click = function()
                            local c = L.ctx
                            if c and type(c.web_cc_menu) == "function" then
                                pcall(c.web_cc_menu)
                            end
                        end,
                    })
                end
                return reserved
            end,
        }) + floor(4 * s)
    end

    local chip_h = floor(34 * s)
    local sid = state.sid
    for i = 0, #vis_tracks do
        local ry2 = L.y
        L.y = L.y + chip_h + gap_or(L, 6)

        if i == 0 then
            local sel = (sid ~= nil and tostring(sid) == "no") or (state.sub_visible == false)
            if W_vis(L, ry2, chip_h) then
                local cy = ry2 + chip_h * 0.5
                W_rr(L, x, ry2, w, chip_h, floor(11 * s),
                     sel and theme.accent or "FFFFFF", (sel and 0.18 or 0.07) * L.fade,
                     1, sel and theme.accent or "FFFFFF", (sel and 0.42 or 0.12) * L.fade)
                W_text(L, x + floor(12 * s), cy, "关闭字幕", floor(12 * s),
                       theme.text_primary, (sel and 1.0 or 0.84) * L.fade, 4)
                if sel then
                    W_icon(L, x + w - floor(16 * s), cy, floor(12 * s),
                           "check", theme.accent, 1.0 * L.fade)
                end
                W_hit(L, "drawer_sub_off", x, ry2, w, chip_h, {
                    z = 41, pill = false, cursor = "hand",
                    tooltip = "关闭字幕显示",
                    on_click = function()
                        do_action(actions, "set_sub", "no")
                    end,
                })
            end
        else
            local t = vis_tracks[i]
            if W_vis(L, ry2, chip_h) then
                local sel = t.selected == true
                if not sel and sid ~= nil and t.id ~= nil then
                    sel = (tostring(sid) == tostring(t.id))
                end
                local cy = ry2 + chip_h * 0.5
                local label = strv(t.title, strv(t.lang, "字幕 " .. tostring(t.id or i)))

                W_rr(L, x, ry2, w, chip_h, floor(11 * s),
                     sel and theme.accent or "FFFFFF", (sel and 0.18 or 0.07) * L.fade,
                     1, sel and theme.accent or "FFFFFF", (sel and 0.42 or 0.12) * L.fade)
                W_text(L, x + floor(12 * s), cy, label, floor(12 * s),
                       theme.text_primary, (sel and 1.0 or 0.84) * L.fade,
                       4, w - floor(112 * s))

                local meta = {}
                if strv(t.lang, nil) then meta[#meta + 1] = tostring(t.lang) end
                if strv(t.codec, nil) then meta[#meta + 1] = tostring(t.codec) end
                local sub = concat(meta, " · ")
                if sub ~= "" then
                    W_text(L, x + w - floor(34 * s), cy, sub, floor(10.5 * s),
                           theme.text_muted, 0.70 * L.fade, 6, floor(88 * s))
                end
                if sel then
                    W_icon(L, x + w - floor(16 * s), cy, floor(12 * s),
                           "check", theme.accent, 1.0 * L.fade)
                end

                W_hit(L, "drawer_sub_" .. tostring(i), x, ry2, w, chip_h, {
                    z = 41, pill = false, cursor = "hand", tooltip = label,
                    on_click = function()
                        do_action(actions, "set_sub", t.id)
                    end,
                })
            end
        end
    end

    -- subtitle fine controls card
    local row_h = floor(34 * s)
    local pad = floor(10 * s)
    local card_h = row_h * 3 + pad * 2
    local cy0 = L.y + floor(4 * s)

    W_rr(L, x, cy0, w, card_h, floor(14 * s),
         "FFFFFF", 0.05 * L.fade, 1, "FFFFFF", 0.12 * L.fade)

    local ix = x + pad
    local iw = w - pad * 2
    local r1 = cy0 + pad
    local scale_v = numv(state.sub_scale, 1.0)
    W_stepper(L, ix, r1, iw, row_h, "drawer_subscale", "字号缩放",
              two_dp(scale_v) .. "x", {
                  mw = floor(32 * s), vw = floor(66 * s),
                  minus_tooltip = "缩小字幕字号 0.1 倍",
                  value_tooltip = "点击恢复默认字号（1.00x）",
                  plus_tooltip = "放大字幕字号 0.1 倍",
                  on_minus = function()
                      do_action(actions, "add_sub_scale", -0.1)
                  end,
                  on_value = function()
                      do_action(actions, "set_sub_scale", 1.0)
                  end,
                  on_plus = function()
                      do_action(actions, "add_sub_scale", 0.1)
                  end,
              })

    local sdelay = numv(state.sub_delay, 0)
    W_stepper(L, ix, r1 + row_h, iw, row_h, "drawer_subdelay", "字幕延迟",
              one_dp(sdelay), {
                  vw = floor(74 * s),
                  minus_tooltip = "字幕提前 0.1 秒",
                  value_tooltip = "点击将字幕延迟归零",
                  plus_tooltip = "字幕延后 0.1 秒",
                  on_minus = function()
                      do_action(actions, "add_sub_delay", -0.1)
                  end,
                  on_value = function()
                      do_action(actions, "reset_sub_delay")
                  end,
                  on_plus = function()
                      do_action(actions, "add_sub_delay", 0.1)
                  end,
                  value_active = abs(sdelay) > 0.001,
              })

    local spos = numv(state.sub_pos, 100)
    W_stepper(L, ix, r1 + row_h * 2, iw, row_h, "drawer_subpos", "垂直位置",
              fmt("%.0f%%", spos), {
                  mw = floor(46 * s), vw = floor(58 * s), pw = floor(46 * s),
                  minus_text = "上移", plus_text = "下移",
                  minus_tooltip = "字幕上移 5%",
                  value_tooltip = "点击恢复默认垂直位置",
                  plus_tooltip = "字幕下移 5%",
                  on_minus = function()
                      do_action(actions, "add_sub_pos", -5)
                  end,
                  on_value = function()
                      do_action(actions, "add_sub_pos", 100 - spos)
                  end,
                  on_plus = function()
                      do_action(actions, "add_sub_pos", 5)
                  end,
              })

    L.y = cy0 + card_h + floor(10 * s)

    local sub_adv_h = floor(34 * s)
    if W_vis(L, L.y, sub_adv_h) then
        W_btn(L, x, L.y, w, sub_adv_h, "drawer_sub_adv", {
            icon = "settings", text = "高级字幕与双语选项...", size = floor(11.0 * s), icon_size = floor(13 * s),
            tooltip = "打开字幕高级设置（双语次字幕/字体样式/ASS覆盖/语言）",
            on_click = function()
                do_action(actions, "open_advanced_settings", "subtitles")
            end,
        })
    end
    L.y = L.y + sub_adv_h + floor(10 * s)
end

MOD_RENDER.tracks_sub = mod_tracks_sub

-- ---------------------------------------------------------------------------
-- Module 4 — 画质均衡器
-- ---------------------------------------------------------------------------

local function mod_video_eq(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, actions = L.state or {}, L.actions
    local rw = floor(52 * s)

    if not opts.skip_header then
        L.y = W_mod_header(L, mod, {
            in_custom = opts.in_custom,
            right_fn = function(Lh, hx, hy, right_edge, hh)
                local bh = floor(22 * s)
                local bx = right_edge - rw
                local by = hy + (hh - bh) * 0.5
                W_btn(Lh, bx, by, rw, bh, "drawer_eq_reset", {
                    text = "复位", size = floor(10.3 * s),
                    z = 45,
                    tooltip = "一键重置所有画质参数",
                    on_click = function()
                        do_action(actions, "reset_eq")
                    end,
                })
                return rw
            end,
        }) + floor(2 * s)
    end

    local eq = state.eq
    if type(eq) ~= "table" then eq = {} end

    for i = 1, #EQ_ROWS do
        local row = EQ_ROWS[i]
        local ry = L.y
        local row_h = floor(44 * s)
        L.y = L.y + row_h

        if W_vis(L, ry, row_h) then
            -- Read the live mpv-synced value first so external resets (toast,
            -- property observers) always show up on the knob while idle.
            local v = numv(state[row.key], numv(eq[row.key], 0))
            W_slider(L, x, ry, w, "drawer_eq_" .. row.key, {
                label = row.label,
                value_text = signed_int(v),
                value = v,
                min = -100, max = 100, center = 0,
                integer = true, step = 1,
                tooltip = row.tip,
                on_change = function(nv)
                    state[row.key] = nv
                    local e2 = state.eq
                    if type(e2) ~= "table" then
                        e2 = {}
                        state.eq = e2
                    end
                    e2[row.key] = nv
                    -- silent: continuous drag must not fire a toast per frame
                    do_action(actions, "set_eq", row.key, nv, true)
                end,
            })
        end
    end
    L.y = L.y + floor(10 * s)
end

MOD_RENDER.video_eq = mod_video_eq

-- ---------------------------------------------------------------------------
-- Module 4b — 画面比例
-- ---------------------------------------------------------------------------

local function mod_video_aspect(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, actions = L.state or {}, L.actions

    if not opts.skip_header then
        L.y = W_mod_header(L, mod, { in_custom = opts.in_custom }) + floor(2 * s)
    end

    local gap = floor(6 * s)
    local chw = floor((w - gap * 4) / 5)
    local chh = floor(30 * s)
    local cur_aspect = strv(state.aspect, "auto")

    for i = 1, #ASPECT_ROWS do
        local row = ASPECT_ROWS[i]
        local mx = x + (i - 1) * (chw + gap)
        if W_vis(L, L.y, chh) then
            W_btn(L, mx, L.y, chw, chh, "drawer_aspect_" .. tostring(i), {
                text = row.label,
                size = floor(10.8 * s),
                active = (cur_aspect == row.mode),
                tooltip = "切换画面比例：" .. row.label,
                on_click = function()
                    do_action(actions, "set_aspect", row.mode)
                end,
            })
        end
    end
    L.y = L.y + chh + floor(12 * s)
end

MOD_RENDER.video_aspect = mod_video_aspect

-- ---------------------------------------------------------------------------
-- Module 5 — 几何变换与硬解
-- ---------------------------------------------------------------------------

local function mod_video_geom(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, actions = L.state or {}, L.actions

    if not opts.skip_header then
        L.y = W_mod_header(L, mod, { in_custom = opts.in_custom }) + floor(4 * s)
    end

    local tg = floor(7 * s)
    local tw = floor((w - tg * 3) / 4)
    local th = floor(58 * s)
    local tile_y = L.y
    L.y = L.y + th + floor(12 * s)

    if W_vis(L, tile_y, th) then
        local rot = round_i(numv(state.rotate, 0))
        W_tile(L, x, tile_y, tw, th, "drawer_rotate", {
            icon = "rotate", label = "旋转", sub = tostring(rot) .. "°",
            tooltip = "顺时针旋转画面 90°|Ctrl+R",
            on_click = function()
                do_action(actions, "cycle_rotate")
            end,
        })
        W_tile(L, x + (tw + tg), tile_y, tw, th, "drawer_hflip", {
            icon = "flip_h", label = "水平镜像",
            active = state.hflip == true,
            tooltip = "水平翻转画面",
            on_click = function()
                do_action(actions, "toggle_hflip")
            end,
        })
        W_tile(L, x + (tw + tg) * 2, tile_y, tw, th, "drawer_vflip", {
            icon = "flip_h", label = "垂直镜像",
            active = state.vflip == true,
            tooltip = "垂直翻转画面",
            on_click = function()
                do_action(actions, "toggle_vflip")
            end,
        })
        W_tile(L, x + (tw + tg) * 3, tile_y, tw, th, "drawer_hwdec", {
            icon = "settings", label = "硬解",
            sub = strv(state.hwdec_current, "auto"),
            active = state.hwdec_current ~= nil and state.hwdec_current ~= "no",
            tooltip = "切换硬件解码模式",
            on_click = function()
                do_action(actions, "cycle_hwdec")
            end,
        })
    end
end

MOD_RENDER.video_geom = mod_video_geom

-- ---------------------------------------------------------------------------
-- Module 6 — Liquid Glass 光学材质
-- ---------------------------------------------------------------------------

local function mod_video_glass(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, actions = L.state or {}, L.actions

    if not opts.skip_header then
        L.y = W_mod_header(L, mod, { in_custom = opts.in_custom }) + floor(2 * s)
    end

    -- 方格压花（原「毛玻璃模糊」）：0 = 纯磨砂玻璃，1.8 = 最深压花格纹
    local emb = clamp(numv(state.blur_str, 1.0), 0.0, 1.8)
    if W_vis(L, L.y, floor(44 * s)) then
        W_slider(L, x, L.y, w, "drawer_glass_blur", {
            label = "方格压花",
            value_text = fmt("%d%%", round_i(emb / 1.8 * 100)),
            value = emb,
            min = 0.0, max = 1.8,
            step = 0.01,
            tooltip = "双方格压花玻璃：0% = 纯磨砂，越高格纹折射与凹凸越强",
            on_change = function(nv)
                state.blur_str = nv
                do_action(actions, "set_glass_blur", nv, true)
            end,
        })
    end
    L.y = L.y + floor(44 * s)

    local refr = clamp(numv(state.refract_str, 1.0), 0.0, 1.8)
    if W_vis(L, L.y, floor(44 * s)) then
        W_slider(L, x, L.y, w, "drawer_glass_refract", {
            label = "光学折射强度",
            value_text = two_dp(refr),
            value = refr,
            min = 0.0, max = 1.8,
            step = 0.01,
            tooltip = "拖动实时调节液态玻璃光学折射弯曲",
            on_change = function(nv)
                state.refract_str = nv
                do_action(actions, "set_glass_refract", nv, true)
            end,
        })
    end
    L.y = L.y + floor(44 * s)

    local gop = clamp(numv(state.glass_opacity, 0.85), 0.15, 1.0)
    if W_vis(L, L.y, floor(44 * s)) then
        W_slider(L, x, L.y, w, "drawer_glass_opacity", {
            label = "玻璃不透明度",
            value_text = fmt("%d%%", round_i(gop * 100)),
            value = gop,
            min = 0.15, max = 1.0,
            step = 0.01,
            tooltip = "拖动实时调节全部液态玻璃面板不透明度",
            on_change = function(nv)
                state.glass_opacity = nv
                do_action(actions, "set_glass_opacity", nv, true)
            end,
        })
    end
    L.y = L.y + floor(44 * s) + floor(10 * s)

    local vadv_h = floor(34 * s)
    if W_vis(L, L.y, vadv_h) then
        W_btn(L, x, L.y, w, vadv_h, "drawer_video_adv", {
            icon = "settings", text = "高级视频与 HDR 渲染选项...", size = floor(11.0 * s), icon_size = floor(13 * s),
            tooltip = "打开独立高级设置（去色带/缩放算法/HDR色调映射/插帧）|Ctrl+,",
            on_click = function()
                do_action(actions, "open_advanced_settings", "video")
            end,
        })
    end
    L.y = L.y + vadv_h + floor(10 * s)
end

MOD_RENDER.video_glass = mod_video_glass

-- ---------------------------------------------------------------------------
-- Module 7 — 播放倍速
-- ---------------------------------------------------------------------------

local function mod_tools_speed(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, actions = L.state or {}, L.actions
    local speed = numv(state.speed, 1.0)

    if not opts.skip_header then
        L.y = W_mod_header(L, mod, {
            in_custom = opts.in_custom,
            right_fn = function(Lh, hx, hy, right_edge, hh)
                local txt = two_dp(speed) .. "x"
                local fs = floor(12 * s)
                W_text(Lh, right_edge, hy + hh * 0.5, txt, fs,
                       theme.accent, 0.95 * L.fade, 6)
                return text_w(txt, fs) + floor(8 * s)
            end,
        }) + floor(4 * s)
    end

    local gap = floor(6 * s)
    local cw = floor((w - gap * 3) / 4)
    local ch = floor(30 * s)

    for i = 1, #SPEED_ROWS do
        local row = SPEED_ROWS[i]
        local col = (i - 1) % 4
        local line = floor((i - 1) / 4)
        local mx = x + col * (cw + gap)
        local my = L.y + line * (ch + gap)
        if W_vis(L, my, ch) then
            W_btn(L, mx, my, cw, ch, "drawer_speed_" .. tostring(i), {
                text = row.label,
                size = floor(10.8 * s),
                active = (abs(speed - row.v) < 0.01),
                tooltip = "将播放速度设为 " .. row.label,
                on_click = function()
                    do_action(actions, "set_speed", row.v)
                end,
            })
        end
    end
    L.y = L.y + (ch + gap) * 2

    local fw = floor((w - gap) / 2)
    if W_vis(L, L.y, ch) then
        W_btn(L, x, L.y, fw, ch, "drawer_speed_down", {
            text = "-0.1x", size = floor(10.8 * s),
            tooltip = "播放速度减慢 0.1 倍",
            on_click = function()
                do_action(actions, "step_speed", -0.1)
            end,
        })
        W_btn(L, x + fw + gap, L.y, fw, ch, "drawer_speed_up", {
            text = "+0.1x", size = floor(10.8 * s),
            tooltip = "播放速度加快 0.1 倍",
            on_click = function()
                do_action(actions, "step_speed", 0.1)
            end,
        })
    end
    L.y = L.y + ch + floor(14 * s)
end

MOD_RENDER.tools_speed = mod_tools_speed

-- ---------------------------------------------------------------------------
-- Module 8 — 界面性能 (new)
-- ---------------------------------------------------------------------------

local function mod_tools_perf(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, actions = L.state or {}, L.actions

    if not opts.skip_header then
        L.y = W_mod_header(L, mod, { in_custom = opts.in_custom }) + floor(4 * s)
    end

    local gap = floor(5 * s)
    local one_row = w >= floor(250 * s)
    local cols = one_row and 4 or 2
    local chip_w = floor((w - gap * (cols - 1)) / cols)
    local chip_h = floor(30 * s)
    local cur_mode = strv(state.perf_mode, "auto")
    local tier_label = "自动"

    for i = 1, #PERF_ROWS do
        local row = PERF_ROWS[i]
        if row.mode == cur_mode then tier_label = row.label end
        local col = (i - 1) % cols
        local line = floor((i - 1) / cols)
        local mx = x + col * (chip_w + gap)
        local my = L.y + line * (chip_h + gap)
        if W_vis(L, my, chip_h) then
            W_btn(L, mx, my, chip_w, chip_h, "drawer_perf_" .. tostring(row.mode), {
                text = row.label,
                size = floor(10.8 * s),
                active = (cur_mode == row.mode),
                tooltip = row.tip,
                on_click = function()
                    do_action(actions, "set_perf_mode", row.mode)
                end,
            })
        end
    end
    local rows = one_row and 1 or 2
    L.y = L.y + (chip_h + gap) * rows

    local status_h = floor(20 * s)
    local status_y = L.y
    if W_vis(L, status_y, status_h) then
        W_text(L, x + floor(2 * s), status_y + status_h * 0.5,
               "当前档位：" .. tier_label .. " · 仅调节 UI 刷新率，不影响视频播放",
               floor(10.0 * s), theme.text_secondary, 0.88 * L.fade, 4,
               max(1, w - floor(4 * s)))
    end
    L.y = status_y + status_h + floor(10 * s)
end

MOD_RENDER.tools_perf = mod_tools_perf

-- ---------------------------------------------------------------------------
-- Module 9 — 彩蛋音效
-- ---------------------------------------------------------------------------

local function mod_tools_sfx(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, ctx = L.state or {}, L.ctx
    if state.sfx_enabled ~= true then return end

    if not opts.skip_header then
        L.y = W_mod_header(L, mod, { in_custom = opts.in_custom }) + floor(2 * s)
    end

    local sfx_vol = clamp(numv(state.sfx_volume, 0.80), 0.0, 1.0)
    if W_vis(L, L.y, floor(44 * s)) then
        W_slider(L, x, L.y, w, "drawer_sfx_volume", {
            label = "音效大小",
            value_text = fmt("%d%%", round_i(sfx_vol * 100)),
            value = sfx_vol,
            min = 0.0, max = 1.0,
            step = 0.05,
            tooltip = "单独调节彩蛋 UI 音效的音量，不影响视频声音",
            on_change = function(nv)
                state.sfx_volume = nv
                local c = L.ctx
                if c and type(c.set_sfx_volume) == "function" then
                    pcall(c.set_sfx_volume, nv)
                end
            end,
        })
    end
    L.y = L.y + floor(44 * s) + floor(10 * s)
end

MOD_RENDER.tools_sfx = mod_tools_sfx

-- ---------------------------------------------------------------------------
-- Module 10 — 进阶影音工具
-- ---------------------------------------------------------------------------

local function mod_tools_media(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, actions = L.state or {}, L.actions

    if not opts.skip_header then
        L.y = W_mod_header(L, mod, { in_custom = opts.in_custom }) + floor(4 * s)
    end

    -- A-B loop card
    local ab_h = floor(62 * s)
    local ab_y = L.y
    L.y = L.y + ab_h + floor(8 * s)

    if W_vis(L, ab_y, ab_h) then
        W_rr(L, x, ab_y, w, ab_h, floor(14 * s),
             "FFFFFF", 0.05 * L.fade, 1, "FFFFFF", 0.12 * L.fade)

        local ab_a = tonumber(state.ab_a)
        local ab_b = tonumber(state.ab_b)
        local a_txt = ab_a and fmt_time(ab_a) or "--:--"
        local b_txt = ab_b and fmt_time(ab_b) or "--:--"

        W_icon(L, x + floor(14 * s), ab_y + floor(17 * s), floor(13 * s),
               "ab_loop", theme.accent, 0.85 * L.fade)
        W_text(L, x + floor(28 * s), ab_y + floor(17 * s), "A-B 循环",
               floor(12 * s), theme.text_primary, 0.92 * L.fade, 4)
        W_text(L, x + floor(14 * s), ab_y + floor(40 * s),
               "A " .. a_txt .. "    B " .. b_txt,
               floor(11 * s), theme.text_muted, 0.78 * L.fade, 4)

        local bh = floor(26 * s)
        local by = ab_y + (ab_h - bh) * 0.5
        local clear_w = floor(48 * s)
        local set_w = floor(76 * s)

        W_btn(L, x + w - floor(12 * s) - clear_w, by, clear_w, bh,
              "drawer_ab_clear", {
                  text = "清除", size = floor(10.5 * s),
                  tooltip = "清除 A-B 循环区间",
                  on_click = function()
                      do_action(actions, "clear_ab_loop")
                  end,
              })
        W_btn(L, x + w - floor(12 * s) - clear_w - floor(6 * s) - set_w,
              by, set_w, bh, "drawer_ab_set", {
                  text = "设置 A/B", size = floor(10.5 * s),
                  active = (ab_a ~= nil or ab_b ~= nil),
                  tooltip = "依次设置 A 点、B 点或清除循环|L",
                  on_click = function()
                      do_action(actions, "toggle_ab_loop")
                  end,
              })
    end

    -- frame / capture row
    local fg = floor(7 * s)
    local fw2 = floor((w - fg * 3) / 4)
    local fh = floor(40 * s)
    local fy = L.y
    L.y = L.y + fh + floor(10 * s)

    if W_vis(L, fy, fh) then
        W_btn(L, x, fy, fw2, fh, "drawer_frame_prev", {
            icon = "frame_prev", text = "上一帧", size = floor(10.2 * s),
            icon_size = floor(13 * s),
            tooltip = "后退一帧|,",
            on_click = function()
                do_action(actions, "frame_back_step")
            end,
        })
        W_btn(L, x + (fw2 + fg), fy, fw2, fh, "drawer_frame_next", {
            icon = "frame_next", text = "下一帧", size = floor(10.2 * s),
            icon_size = floor(13 * s),
            tooltip = "前进一帧|.",
            on_click = function()
                do_action(actions, "frame_step")
            end,
        })
        W_btn(L, x + (fw2 + fg) * 2, fy, fw2, fh, "drawer_screenshot", {
            icon = "camera", text = "截图", size = floor(10.2 * s),
            icon_size = floor(13 * s),
            tooltip = "截取当前画面|S",
            on_click = function()
                do_action(actions, "screenshot", "video")
            end,
        })
        W_btn(L, x + (fw2 + fg) * 3, fy, fw2, fh, "drawer_gif", {
            icon = "gif", text = "录 GIF", size = floor(10.2 * s),
            icon_size = floor(13 * s),
            active = state.gif_recording == true,
            accent = theme.danger,
            tooltip = "点击标记起点/终点导出短 GIF|Ctrl+G",
            on_click = function()
                do_action(actions, "toggle_gif_record")
            end,
        })
    end

    -- audio visualiser toggle
    local vh = floor(36 * s)
    if W_vis(L, L.y, vh) then
        W_btn(L, x, L.y, w, vh, "drawer_audioviz", {
            icon = "wave", text = "频谱分析", size = floor(11 * s),
            icon_size = floor(14 * s),
            active = state.audio_viz == true,
            tooltip = "开关实时 FFT 频谱（lavfi showspectrum）|Ctrl+A",
            on_click = function()
                do_action(actions, "toggle_audio_viz")
            end,
        })
    end
    L.y = L.y + vh + floor(8 * s)

    -- network stream
    if W_vis(L, L.y, vh) then
        W_btn(L, x, L.y, w, vh, "drawer_url", {
            icon = "link", text = "打开网络流 URL", size = floor(11 * s),
            icon_size = floor(14 * s),
            tooltip = "输入并播放网络视频流|Ctrl+U",
            on_click = function()
                do_dialog(L.ctx, "open_url", function(u)
                    if type(u) == "string" and u ~= "" then
                        do_action(actions, "load_files", { u }, false)
                    end
                end)
            end,
        })
    end
    L.y = L.y + vh + floor(14 * s)
end

MOD_RENDER.tools_media = mod_tools_media

-- ---------------------------------------------------------------------------
-- Module 11 — 实时渲染与媒体信息
-- ---------------------------------------------------------------------------

local function mod_tools_info(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, actions = L.state or {}, L.actions

    if not opts.skip_header then
        L.y = W_mod_header(L, mod, { in_custom = opts.in_custom }) + floor(4 * s)
    end

    local info_rows = (type(state.info_rows) == "table") and state.info_rows or {}
    local row_h = floor(24 * s)
    local visible_rows = 6
    local card_h = row_h * visible_rows + floor(12 * s)   -- unchanged footprint
    local card_y = L.y
    local pad_v = floor(6 * s)
    local view_h = card_h - pad_v * 2
    local content_h = row_h * #info_rows
    local info_max = max(0, content_h - view_h)
    local info_scroll = clamp(numv(state.info_scroll, 0), 0, info_max)
    state.info_scroll = info_scroll

    L.y = L.y + card_h + floor(10 * s)

    if W_vis(L, card_y, card_h) then
        W_rr(L, x, card_y, w, card_h, floor(14 * s),
             "FFFFFF", 0.08 * L.fade, 1, "FFFFFF", 0.16 * L.fade)

        if #info_rows == 0 then
            W_text(L, x + w * 0.5, card_y + card_h * 0.5, "无媒体信息",
                   floor(11 * s), theme.text_muted, 0.9 * L.fade, 5)
        else
            -- Clip rows to BOTH the card interior and the host scroll viewport.
            -- The card itself is also clipped to the host above, so its rows
            -- must use the intersection rather than replacing the host clip.
            local old_clip, old_hits = L.clip, L.clip_hits
            local row_clip = intersect_clip(old_clip, x + floor(1 * s), card_y + pad_v,
                                            x + w - floor(1 * s), card_y + pad_v + view_h)
            if row_clip then
                L.clip = row_clip
                L.clip_hits = false

                local ry = card_y + pad_v - info_scroll
                for i = 1, #info_rows do
                    local cy = ry + row_h * 0.5
                    if cy > card_y + pad_v - row_h and cy < card_y + pad_v + view_h + row_h then
                        local r = info_rows[i]
                        W_text(L, x + floor(12 * s), cy, r.label, floor(10.6 * s),
                               theme.text_secondary, 0.92 * L.fade, 4)
                        W_text(L, x + w - floor(12 * s), cy, r.value, floor(11.0 * s),
                               theme.text_primary, 0.96 * L.fade, 6, w - floor(118 * s))
                    end
                    ry = ry + row_h
                end
            end

            L.clip, L.clip_hits = old_clip, old_hits
        end

        -- slim scrollbar hugging the card's right rim (same style as the body one)
        if info_max > 2 then
            local sw_ = max(2, floor(3 * s))
            local thumb_h = max(floor(16 * s), view_h * (view_h / max(content_h, 1)))
            local thumb_y = card_y + pad_v + (view_h - thumb_h) * (info_scroll / info_max)
            local sb_x = x + w - floor(7 * s) - sw_
            W_rr(L, sb_x, thumb_y, sw_, thumb_h, sw_ * 0.5,
                 "FFFFFF", 0.30 * L.fade, 0, nil, 0)
        end

        -- wheel target: higher z than drawer_bg (30), so the wheel stays here
        W_hit(L, "drawer_info_scroll", x, card_y, w, card_h, {
            z = 44, pill = false, cursor = "arrow",
            on_wheel = function(delta)
                local d = delta
                if type(d) == "table" then d = d.delta or d.y or d.dir end
                d = numv(d, 0)
                local step = row_h * 2
                local cur = numv(state.info_scroll, 0)
                if d > 0 then cur = cur - step else cur = cur + step end
                if cur < 0 then cur = 0 end
                if cur > info_max then cur = info_max end
                state.info_scroll = cur
            end,
        })
    end

    local tadv_h = floor(34 * s)
    if W_vis(L, L.y, tadv_h) then
        W_btn(L, x, L.y, w, tadv_h, "drawer_tools_adv", {
            icon = "settings", text = "全部高级选项 (mpv 完整设置)...", size = floor(11.0 * s), icon_size = floor(13 * s),
            tooltip = "打开 mpv 全功能高级设置窗口|Ctrl+,",
            on_click = function()
                do_action(actions, "open_advanced_settings", "playback")
            end,
        })
    end
    L.y = L.y + tadv_h + floor(10 * s)
end

MOD_RENDER.tools_info = mod_tools_info

-- ---------------------------------------------------------------------------
-- Audio helpers (shared by the five audio modules)
-- ---------------------------------------------------------------------------

--- 安全调用 ctx.audio 的冒号方法；引擎未就绪/方法缺失时控件保持可浏览、无副作用。
local function audio_call(ctx, method, ...)
    local a = ctx and ctx.audio
    if type(a) ~= "table" then return nil end
    local fn = a[method]
    if type(fn) ~= "function" then return nil end
    local ok, res = pcall(fn, a, ...)
    if ok then return res end
    return nil
end

local function audio_quick_list(status)
    local raw = type(status) == "table" and status.quick_presets or nil
    if type(raw) ~= "table" or #raw == 0 then return AUDIO_QUICK_PRESETS end
    local out = {}
    for i = 1, #raw do
        local item = raw[i]
        local name = nil
        if type(item) == "string" then
            name = item
        elseif type(item) == "table" then
            name = item.name
        end
        if type(name) == "string" and name ~= "" then out[#out + 1] = name end
    end
    if #out == 0 then return AUDIO_QUICK_PRESETS end
    return out
end

local function audio_frequency_text(hz)
    hz = numv(hz, 0)
    if hz >= 1000 then
        local khz = hz / 1000
        if abs(khz - floor(khz + 0.5)) < 0.001 then
            return fmt("%d kHz", floor(khz + 0.5))
        end
        return fmt("%.1f kHz", khz)
    end
    return fmt("%d Hz", round_i(hz))
end

local function audio_signed_db(v)
    v = numv(v, 0)
    if abs(v) < 0.05 then v = 0 end
    return fmt("%+.1f dB", v)
end

local function audio_plain_db(v)
    v = numv(v, 0)
    if abs(v) < 0.05 then v = 0 end
    return fmt("%.1f dB", v)
end

M.audio_call = audio_call
M.audio_quick_list = audio_quick_list
M.audio_frequency_text = audio_frequency_text
M.audio_signed_db = audio_signed_db
M.audio_plain_db = audio_plain_db

-- ---------------------------------------------------------------------------
-- Module 12 — 音频信号链
-- ---------------------------------------------------------------------------

local function mod_audio_chain(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, ctx = L.state or {}, L.ctx
    local cfg = (type(state.audio) == "table") and state.audio or {}
    local status = (type(state.audio_status) == "table") and state.audio_status or {}
    local src = (type(status.source) == "table") and status.source or {}
    local out = (type(status.output) == "table") and status.output or {}
    local path = (type(status.path) == "table") and status.path or {}
    local fade = L.fade
    local accent_soft = theme.accent_soft or "FFCA7A"
    local success_col = theme.success or "8AE66E"
    local warning_col = theme.warning or "5CC4FF"
    local muted_col = theme.text_muted or "B8A396"
    local secondary_col = theme.text_secondary or "E5D8D0"
    local title_font = theme.font_title or "HYQiHeiX1-65W"
    local medium_font = theme.font_medium or "HarmonyOS Sans SC Medium"

    if not opts.skip_header then
        L.y = W_mod_header(L, mod, { in_custom = opts.in_custom }) + floor(4 * s)
    end

    -- ==== 1. 实时信号链路卡 ==================================================
    local card_h = floor(142 * s)
    local card_y = L.y
    L.y = L.y + card_h + floor(12 * s)

    if W_vis(L, card_y, card_h) then
        W_rr(L, x, card_y, w, card_h, floor(14 * s),
             "FFFFFF", 0.07 * fade, 1, "FFFFFF", 0.14 * fade)

        local head_y = card_y + floor(21 * s)
        if L.ass then
            L.ass:circle(x + floor(12 * s), head_y, max(2, floor(3.0 * s)),
                         success_col, 0.92 * fade, 0, nil, 0, L.clip)
        end
        local title_fs = floor(12.8 * s)
        local head_title = "音频信号链"
        W_text(L, x + floor(20 * s), head_y, head_title, title_fs,
               theme.text_primary, 0.96 * fade, 4, nil, title_font)

        local badge_text, badge_color = nil, accent_soft
        if status.pending == true then
            badge_text, badge_color = "WASAPI · 端点初始化中…", warning_col
        elseif status.bitperfect_degraded == true then
            badge_text, badge_color = "Bit-Perfect 不可用 · 共享输出", warning_col
        elseif status.bitperfect_active == true then
            if status.bitperfect_verified == true or (status.downgrade_reason or "") == "" then
                badge_text, badge_color = "Bit-Perfect · 按源规格输出", success_col
            else
                badge_text, badge_color = "Bit-Perfect 未满足 · 规格不匹配", warning_col
            end
        elseif status.bitperfect_requested == true or cfg.bitperfect == true then
            badge_text, badge_color = "Bit-Perfect 待机 · 仅纯音频", accent_soft
        end
        if badge_text then
            local title_right = x + floor(20 * s) + text_w(head_title, title_fs)
            local badge_max = x + w - floor(10 * s) - title_right - floor(10 * s)
            if badge_max >= floor(34 * s) then
                local bfs = floor(9.4 * s)
                local bw = min(floor(text_w(badge_text, bfs) + floor(14 * s)), badge_max)
                local bh = floor(20 * s)
                local bx = x + w - floor(10 * s) - bw
                local by = card_y + floor(11 * s)
                W_rr(L, bx, by, bw, bh, bh * 0.5,
                     badge_color, 0.15 * fade, 1, badge_color, 0.28 * fade)
                W_text(L, bx + bw * 0.5, by + bh * 0.5, badge_text, bfs,
                       badge_color, 0.96 * fade, 5, max(1, bw - floor(8 * s)), medium_font)
            end
        end

        W_rr(L, x + floor(12 * s), card_y + floor(38 * s),
             w - floor(24 * s), max(1, floor(1 * s)), 0,
             "FFFFFF", 0.10 * fade)

        local source_val = strv(path.source_text, strv(src.spec_text, "等待音频解码"))
        local dsp_val = strv(path.dsp_text, strv(status.dsp_text, "无 DSP 处理"))
        local out_val = strv(path.output_text, strv(out.desc, "输出端点未打开"))
        local chain_col = secondary_col
        if status.bitperfect_degraded == true then
            chain_col = warning_col
        elseif status.pending == true then
            chain_col = warning_col
        elseif status.bitperfect_active == true then
            chain_col = (status.bitperfect_verified == true or (status.downgrade_reason or "") == "") and success_col or warning_col
        end
        local out_col = theme.text_primary
        if status.bitperfect_degraded == true then
            out_col = warning_col
        elseif status.bitperfect_active == true then
            out_col = (status.bitperfect_verified == true or (status.downgrade_reason or "") == "") and success_col or warning_col
        end
        local chain_rows = {
            { label = "解码", value = source_val, color = theme.text_primary },
            { label = "DSP",  value = dsp_val,    color = chain_col },
            { label = "输出", value = out_val,    color = out_col },
        }
        for i = 1, #chain_rows do
            local r = chain_rows[i]
            local ry = card_y + floor((58 + (i - 1) * 27) * s)
            W_text(L, x + floor(12 * s), ry, r.label, floor(10.4 * s),
                   muted_col, 0.84 * fade, 4, floor(34 * s), medium_font)
            W_text(L, x + floor(48 * s), ry, r.value, floor(11.2 * s),
                   r.color, 0.95 * fade, 4, max(1, w - floor(60 * s)), theme.font_ui)
        end
    end
end

MOD_RENDER.audio_chain = mod_audio_chain

-- ---------------------------------------------------------------------------
-- Module 13 — WASAPI 输出端点
-- ---------------------------------------------------------------------------

local function mod_audio_output(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, ctx = L.state or {}, L.ctx
    local cfg = (type(state.audio) == "table") and state.audio or {}
    local status = (type(state.audio_status) == "table") and state.audio_status or {}
    local fade = L.fade
    local gap = floor(6 * s)
    local accent = theme.accent or "FFA84A"
    local accent_soft = theme.accent_soft or "FFCA7A"
    local success_col = theme.success or "8AE66E"
    local warning_col = theme.warning or "5CC4FF"
    local muted_col = theme.text_muted or "B8A396"
    local secondary_col = theme.text_secondary or "E5D8D0"
    local medium_font = theme.font_medium or "HarmonyOS Sans SC Medium"

    local refresh_w = floor(54 * s)
    local refresh_h = floor(22 * s)
    if not opts.skip_header then
        L.y = W_mod_header(L, mod, {
            in_custom = opts.in_custom,
            right_fn = function(Lh, hx, hy, right_edge, hh)
                local bx = right_edge - refresh_w
                local by = hy + (hh - refresh_h) * 0.5
                W_btn(Lh, bx, by, refresh_w, refresh_h, "drawer_audio_refresh", {
                    text = "刷新", size = floor(9.8 * s),
                    z = 45,
                    tooltip = "重新枚举 WASAPI 音频输出端点（audio-device-list）",
                    on_click = function()
                        audio_call(ctx, "refresh_devices", true)
                    end,
                })
                return refresh_w
            end,
        }) + floor(4 * s)
    end

    local devices = status.devices
    if type(devices) ~= "table" or #devices == 0 then
        devices = {
            { name = "auto", description = "", label = "自动选择（系统默认端点）", active = true },
        }
    end
    local shown_devices = min(#devices, 10)
    local dev_h = floor(30 * s)
    local dev_gap = floor(4 * s)
    for i = 1, shown_devices do
        local d = (type(devices[i]) == "table") and devices[i] or {}
        local ry = L.y
        L.y = L.y + dev_h + dev_gap
        if W_vis(L, ry, dev_h) then
            local name = strv(d.name, "auto")
            local label
            if name == "auto" then
                label = strv(d.label, "自动选择（系统默认）")
            else
                label = d.description
                if type(label) ~= "string" or label == "" then label = d.label end
                if type(label) ~= "string" or label == "" then label = name end
            end
            local active
            if type(d.active) == "boolean" then
                active = d.active
            else
                active = (name == strv(cfg.device, "auto"))
            end
            W_rr(L, x, ry, w, dev_h, floor(9 * s),
                 active and accent or "FFFFFF", (active and 0.15 or 0.06) * fade,
                 1, active and accent or "FFFFFF", (active and 0.34 or 0.10) * fade)
            W_text(L, x + floor(10 * s), ry + dev_h * 0.5, label, floor(10.7 * s),
                   active and theme.text_primary or secondary_col,
                   (active and 1.0 or 0.88) * fade, 4,
                   max(1, w - floor(34 * s)), medium_font)
            if active then
                W_icon(L, x + w - floor(15 * s), ry + dev_h * 0.5,
                       floor(12.5 * s), "check", accent, 0.96 * fade)
            end
            local dev_name = name
            local dev_label = label
            W_hit(L, "drawer_audio_device_" .. i, x, ry, w, dev_h, {
                z = 41,
                pill = { x = x, y = ry, w = w, h = dev_h, r = floor(9 * s) },
                cursor = "hand",
                tooltip = "切换 WASAPI 输出端点（audio-device）：" .. dev_label,
                on_click = function()
                    audio_call(ctx, "set_device", dev_name)
                end,
            })
        end
    end
    if #devices > 10 then
        local note_h = floor(20 * s)
        local note_y = L.y
        L.y = L.y + note_h + floor(4 * s)
        if W_vis(L, note_y, note_h) then
            W_text(L, x + floor(2 * s), note_y + note_h * 0.5,
                   "仅显示前 10 个设备，其余请刷新或调整系统音频设置",
                   floor(9.3 * s), muted_col, 0.76 * fade, 4, w, theme.font_ui)
        end
    end
    L.y = L.y + floor(4 * s)

    -- ---- 模式开关：WASAPI 独占 / Bit-Perfect ---------------------------------
    local half_w = floor((w - gap) / 2)
    local mode_h = floor(32 * s)
    local mode_y = L.y
    L.y = L.y + mode_h + floor(4 * s)
    local excl_req = status.exclusive_requested
    if type(excl_req) ~= "boolean" then excl_req = (cfg.exclusive == true) end
    local bp_on = cfg.bitperfect
    if type(bp_on) ~= "boolean" then bp_on = (status.bitperfect_requested == true) end
    if W_vis(L, mode_y, mode_h) then
        W_btn(L, x, mode_y, half_w, mode_h, "drawer_audio_exclusive", {
            icon = "audio", text = "WASAPI 独占", size = floor(10.7 * s),
            icon_size = floor(13 * s), active = excl_req,
            tooltip = "WASAPI 独占模式（audio-exclusive）：以独占方式打开输出端点；Bit-Perfect 会强制启用",
            on_click = function()
                audio_call(ctx, "set_exclusive", not excl_req)
            end,
        })
        W_btn(L, x + half_w + gap, mode_y, half_w, mode_h, "drawer_audio_bitperfect", {
            icon = "sparkles", text = "Bit-Perfect", size = floor(10.7 * s),
            icon_size = floor(13 * s), active = bp_on,
            tooltip = "Bit-Perfect：WASAPI 独占、按源采样率/PCM 容器直出；旁路 SoXR、ReplayGain、EQ、Crossfeed、Limiter 与软件音量",
            on_click = function()
                audio_call(ctx, "set_bitperfect", not bp_on)
            end,
        })
    end

    local mode_status, mode_color
    if status.bitperfect_degraded == true then
        mode_status = "Bit-Perfect 不可用 · WASAPI 独占初始化失败，已回退共享"
        mode_color = warning_col
    elseif status.pending == true then
        mode_status = "WASAPI · 端点初始化中…"
        mode_color = warning_col
    elseif status.bitperfect_active == true then
        if status.bitperfect_verified == true then
            mode_status = "Bit-Perfect 已核验 · 输出规格与源一致"
            mode_color = success_col
        elseif type(status.downgrade_reason) == "string" and status.downgrade_reason ~= "" then
            mode_status = "Bit-Perfect 未满足 · " .. status.downgrade_reason
            mode_color = warning_col
        else
            mode_status = "WASAPI 独占已建立 · 输出规格待确认"
            mode_color = success_col
        end
    elseif bp_on then
        mode_status = "Bit-Perfect 待机 · 仅纯音频播放时生效"
        mode_color = accent_soft
    elseif excl_req then
        mode_status = "WASAPI 独占已选 · 播放时生效"
        mode_color = accent_soft
    else
        mode_status = "WASAPI 共享 · 按音频设置处理"
        mode_color = muted_col
    end
    local mode_st_h = floor(21 * s)
    local mode_st_y = L.y
    L.y = L.y + mode_st_h + floor(4 * s)
    if W_vis(L, mode_st_y, mode_st_h) then
        W_text(L, x + floor(3 * s), mode_st_y + mode_st_h * 0.5, mode_status,
               floor(10.0 * s), mode_color, 0.92 * fade, 4,
               max(1, w - floor(6 * s)), medium_font)
    end

    -- ---- Gapless / S/PDIF ---------------------------------------------------
    local sw_y = L.y
    local sw_h = floor(30 * s)
    L.y = L.y + sw_h + floor(8 * s)
    local gapless_on = cfg.gapless ~= false
    local spdif_on = cfg.spdif == true
    if W_vis(L, sw_y, sw_h) then
        W_btn(L, x, sw_y, half_w, sw_h, "drawer_audio_gapless", {
            text = "无缝播放", size = floor(10.4 * s), active = gapless_on,
            tooltip = "无缝播放 / gapless-audio",
            on_click = function()
                audio_call(ctx, "set_gapless", not gapless_on)
            end,
        })
        W_btn(L, x + half_w + gap, sw_y, half_w, sw_h, "drawer_audio_spdif", {
            text = "S/PDIF 比特流透传", size = floor(10.2 * s), active = spdif_on,
            tooltip = "S/PDIF IEC 61937 比特流透传（AC3/EAC3/DTS/DTS-HD/TrueHD），需独占端点与接收设备支持",
            on_click = function()
                audio_call(ctx, "set_spdif", not spdif_on)
            end,
        })
    end

    -- ---- 声道模式 ------------------------------------------------------------
    local cap_h = floor(20 * s)
    local cap_y = L.y
    L.y = L.y + cap_h + floor(2 * s)
    if W_vis(L, cap_y, cap_h) then
        W_text(L, x + floor(2 * s), cap_y + cap_h * 0.5, "声道模式",
               floor(9.8 * s), secondary_col, 0.78 * fade, 4, w, medium_font)
    end
    local chip_gap = floor(6 * s)
    local chip_w3 = floor((w - chip_gap * 2) / 3)
    local chip_h = floor(30 * s)
    local ch_y = L.y
    L.y = L.y + chip_h + floor(12 * s)
    local ch_mode = strv(cfg.channel_mode, "auto")
    for i = 1, #AUDIO_CHANNEL_CHOICES do
        local row = AUDIO_CHANNEL_CHOICES[i]
        local mode = row.mode
        local label = row.label
        local bx = x + (i - 1) * (chip_w3 + chip_gap)
        if W_vis(L, ch_y, chip_h) then
            W_btn(L, bx, ch_y, chip_w3, chip_h, "drawer_audio_channel_" .. i, {
                text = label, size = floor(10.5 * s),
                active = (ch_mode == mode),
                tooltip = row.tip or ("声道模式：" .. label),
                on_click = function()
                    audio_call(ctx, "set_channel_mode", mode)
                end,
            })
        end
    end
end

MOD_RENDER.audio_output = mod_audio_output

-- ---------------------------------------------------------------------------
-- Module 14 — SoXR 重采样与输出格式
-- ---------------------------------------------------------------------------

local function mod_audio_resample(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, ctx = L.state or {}, L.ctx
    local cfg = (type(state.audio) == "table") and state.audio or {}
    local fade = L.fade
    local gap = floor(6 * s)
    local muted_col = theme.text_muted or "B8A396"
    local half_w = floor((w - gap) / 2)
    local chip_gap = floor(6 * s)
    local chip_w3 = floor((w - chip_gap * 2) / 3)

    if not opts.skip_header then
        L.y = W_mod_header(L, mod, { in_custom = opts.in_custom }) + floor(4 * s)
    end

    -- 重采样档位 2×2
    local res_h = floor(32 * s)
    local res_w = half_w
    local res_start = L.y
    local res_mode = strv(cfg.resample_mode, "native")
    for i = 1, #AUDIO_RESAMPLE_CHOICES do
        local row = AUDIO_RESAMPLE_CHOICES[i]
        local mode = row.mode
        local label = row.label
        local tip = row.tip
        local col = (i - 1) % 2
        local line = floor((i - 1) / 2)
        local bx = x + col * (res_w + gap)
        local by = res_start + line * (res_h + gap)
        if W_vis(L, by, res_h) then
            W_btn(L, bx, by, res_w, res_h, "drawer_audio_resample_" .. i, {
                text = label, size = floor(10.4 * s),
                active = (res_mode == mode), tooltip = tip,
                on_click = function()
                    audio_call(ctx, "set_resample_mode", mode)
                end,
            })
        end
    end
    L.y = res_start + 2 * res_h + gap + floor(10 * s)

    -- 目标采样率 3×2
    local rate_val = numv(cfg.target_rate, 0)
    local rate_start = L.y
    for i = 1, #AUDIO_RATE_CHOICES do
        local row = AUDIO_RATE_CHOICES[i]
        local label = row.label
        local val = row.value
        local col = (i - 1) % 3
        local line = floor((i - 1) / 3)
        local bx = x + col * (chip_w3 + chip_gap)
        local by = rate_start + line * (res_h + gap)
        if W_vis(L, by, res_h) then
            W_btn(L, bx, by, chip_w3, res_h, "drawer_audio_rate_" .. i, {
                text = label, size = floor(10.4 * s),
                active = (abs(rate_val - val) < 0.5),
                tooltip = (val == 0) and "目标采样率不指定（audio-samplerate=0：由源/端点协商）"
                    or ("目标采样率：" .. label .. " Hz"),
                on_click = function()
                    audio_call(ctx, "set_target_rate", val)
                end,
            })
        end
    end
    L.y = rate_start + 2 * res_h + gap + floor(10 * s)

    -- 输出格式 3 档
    local fmt_y = L.y
    L.y = L.y + res_h + floor(4 * s)
    local fmt_mode = strv(cfg.output_format, "auto")
    for i = 1, #AUDIO_FORMAT_CHOICES do
        local row = AUDIO_FORMAT_CHOICES[i]
        local mode = row.mode
        local label = row.label
        local tip = row.tip
        local bx = x + (i - 1) * (chip_w3 + chip_gap)
        if W_vis(L, fmt_y, res_h) then
            W_btn(L, bx, fmt_y, chip_w3, res_h, "drawer_audio_format_" .. i, {
                text = label, size = floor(10.1 * s),
                active = (fmt_mode == mode), tooltip = tip,
                on_click = function()
                    audio_call(ctx, "set_output_format", mode)
                end,
            })
        end
    end
    local fmt_note_h = floor(20 * s)
    local fmt_note_y = L.y
    L.y = L.y + fmt_note_h + floor(12 * s)
    if W_vis(L, fmt_note_y, fmt_note_h) then
        W_text(L, x + floor(2 * s), fmt_note_y + fmt_note_h * 0.5,
               "“24-bit”写入 s32 容器；实际位深由端点协商（见输出遥测）",
               floor(9.3 * s), muted_col, 0.72 * fade, 4,
               max(1, w - floor(4 * s)), theme.font_ui)
    end
end

MOD_RENDER.audio_resample = mod_audio_resample

-- ---------------------------------------------------------------------------
-- Module 15 — ReplayGain
-- ---------------------------------------------------------------------------

local function mod_audio_rg(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, ctx = L.state or {}, L.ctx
    local cfg = (type(state.audio) == "table") and state.audio or {}
    local fade = L.fade
    local gap = floor(6 * s)
    local chip_gap = floor(6 * s)
    local chip_w3 = floor((w - chip_gap * 2) / 3)
    local chip_h = floor(30 * s)
    local slider_h = floor(44 * s)
    local ctl_h = floor(32 * s)

    if not opts.skip_header then
        L.y = W_mod_header(L, mod, { in_custom = opts.in_custom }) + floor(4 * s)
    end

    local rg_y = L.y
    L.y = L.y + chip_h + floor(8 * s)
    local rg_mode = strv(cfg.replaygain, "no")
    for i = 1, #AUDIO_RG_CHOICES do
        local row = AUDIO_RG_CHOICES[i]
        local mode = row.mode
        local label = row.label
        local bx = x + (i - 1) * (chip_w3 + chip_gap)
        if W_vis(L, rg_y, chip_h) then
            W_btn(L, bx, rg_y, chip_w3, chip_h, "drawer_audio_rg_" .. i, {
                text = label, size = floor(10.5 * s),
                active = (rg_mode == mode),
                tooltip = "ReplayGain 模式：" .. label,
                on_click = function()
                    audio_call(ctx, "set_replaygain", mode)
                end,
            })
        end
    end

    local rp = clamp(numv(cfg.replaygain_preamp, 0), -15, 15)
    if W_vis(L, L.y, slider_h) then
        W_slider(L, x, L.y, w, "drawer_audio_rg_preamp", {
            label = "预放大（Preamp）", value_text = audio_signed_db(rp),
            value = rp, min = -15, max = 15, center = 0, step = 0.5,
            tooltip = "ReplayGain Preamp：叠加在 track/album 增益上的预放大（-15…+15 dB）",
            on_change = function(nv)
                audio_call(ctx, "set_replaygain_preamp", nv)
            end,
        })
    end
    L.y = L.y + slider_h

    local fb = clamp(numv(cfg.replaygain_fallback, 0), -15, 15)
    if W_vis(L, L.y, slider_h) then
        W_slider(L, x, L.y, w, "drawer_audio_rg_fallback", {
            label = "Fallback 增益", value_text = audio_signed_db(fb),
            value = fb, min = -15, max = 15, center = 0, step = 0.5,
            tooltip = "ReplayGain Fallback：无 RG 标签时的默认增益（-15…+15 dB）",
            on_change = function(nv)
                audio_call(ctx, "set_replaygain_fallback", nv)
            end,
        })
    end
    L.y = L.y + slider_h

    local rg_clip = cfg.replaygain_clip ~= false
    local rg_clip_y = L.y
    L.y = L.y + ctl_h + floor(8 * s)
    if W_vis(L, rg_clip_y, ctl_h) then
        W_btn(L, x, rg_clip_y, w, ctl_h, "drawer_audio_rg_clip", {
            icon = "shield", text = "ReplayGain 防削波", size = floor(10.8 * s),
            icon_size = floor(13 * s), active = rg_clip,
            tooltip = "replaygain-clip：按峰值限制 ReplayGain 增益，避免数字削波",
            on_click = function()
                audio_call(ctx, "set_replaygain_clip", not rg_clip)
            end,
        })
    end
end

MOD_RENDER.audio_rg = mod_audio_rg

-- ---------------------------------------------------------------------------
-- Module 16 — DSP 与电平保护
-- ---------------------------------------------------------------------------

local function mod_audio_dsp(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, ctx = L.state or {}, L.ctx
    local cfg = (type(state.audio) == "table") and state.audio or {}
    local slider_h = floor(44 * s)
    local ctl_h = floor(32 * s)

    if not opts.skip_header then
        L.y = W_mod_header(L, mod, { in_custom = opts.in_custom }) + floor(4 * s)
    end

    local cf_on = cfg.crossfeed_enabled == true
    local cf_y = L.y
    L.y = L.y + ctl_h + floor(4 * s)
    if W_vis(L, cf_y, ctl_h) then
        W_btn(L, x, cf_y, w, ctl_h, "drawer_audio_crossfeed", {
            icon = "headphones", text = "Crossfeed 交叉馈送", size = floor(10.8 * s),
            icon_size = floor(13 * s), active = cf_on,
            tooltip = "FFmpeg crossfeed：将部分对侧声道串入同侧以减轻耳机听音的头中效应",
            on_click = function()
                audio_call(ctx, "set_crossfeed", not cf_on)
            end,
        })
    end
    local cfv = clamp(numv(cfg.crossfeed_strength, 0.4), 0.05, 0.80)
    if W_vis(L, L.y, slider_h) then
        W_slider(L, x, L.y, w, "drawer_audio_crossfeed_strength", {
            label = "Crossfeed 强度", value_text = fmt("%d%%", round_i(cfv * 100)),
            value = cfv, min = 0.05, max = 0.80, step = 0.05,
            tooltip = "crossfeed strength（5%…80%，range=0.5、slope=0.5）；关闭时仍可调整参数",
            on_change = function(nv)
                audio_call(ctx, "set_crossfeed_strength", nv)
            end,
        })
    end
    L.y = L.y + slider_h + floor(4 * s)

    local lim_on = cfg.limiter_enabled == true
    local lim_y = L.y
    L.y = L.y + ctl_h + floor(4 * s)
    if W_vis(L, lim_y, ctl_h) then
        W_btn(L, x, lim_y, w, ctl_h, "drawer_audio_limiter", {
            icon = "shield", text = "alimiter 前视限幅器", size = floor(10.8 * s),
            icon_size = floor(13 * s), active = lim_on,
            tooltip = "FFmpeg alimiter（lookahead，attack=5 ms、release=50 ms、level=disabled），自有 DSP 链末端",
            on_click = function()
                audio_call(ctx, "set_limiter", not lim_on)
            end,
        })
    end
    local ceiling_v = clamp(numv(cfg.limiter_ceiling_db, -0.5), -6, 0)
    if W_vis(L, L.y, slider_h) then
        W_slider(L, x, L.y, w, "drawer_audio_limiter_ceiling", {
            label = "限幅阈值", value_text = fmt("%.1f dBFS", ceiling_v + 0.0),
            value = ceiling_v, min = -6, max = 0, step = 0.1,
            tooltip = "alimiter limit 阈值（-6.0…0.0 dBFS；线性幅度 10^(dB/20)）",
            on_change = function(nv)
                audio_call(ctx, "set_limiter_ceiling", nv)
            end,
        })
    end
    L.y = L.y + slider_h + floor(8 * s)
end

MOD_RENDER.audio_dsp = mod_audio_dsp

-- ---------------------------------------------------------------------------
-- Module 17 — 18 段均衡器
-- ---------------------------------------------------------------------------

local function mod_audio_eq(L, mod, opts)
    local s, x, w = L.s, L.x, L.w
    local state, ctx = L.state or {}, L.ctx
    local cfg = (type(state.audio) == "table") and state.audio or {}
    local status = (type(state.audio_status) == "table") and state.audio_status or {}
    local fade = L.fade
    local gap = floor(6 * s)
    local accent = theme.accent or "FFA84A"
    local warning_col = theme.warning or "5CC4FF"
    local muted_col = theme.text_muted or "B8A396"
    local secondary_col = theme.text_secondary or "E5D8D0"
    local medium_font = theme.font_medium or "HarmonyOS Sans SC Medium"

    local eq_on = cfg.eq_enabled
    if type(eq_on) ~= "boolean" then eq_on = (status.eq_enabled == true) end
    local eq_sw_w = floor(66 * s)
    local eq_sw_h = floor(22 * s)

    if not opts.skip_header then
        L.y = W_mod_header(L, mod, {
            in_custom = opts.in_custom,
            right_fn = function(Lh, hx, hy, right_edge, hh)
                local bx = right_edge - eq_sw_w
                local by = hy + (hh - eq_sw_h) * 0.5
                W_btn(Lh, bx, by, eq_sw_w, eq_sw_h, "drawer_audio_eq_enable", {
                    text = eq_on and "EQ 开" or "EQ 关", size = floor(9.8 * s),
                    active = eq_on,
                    z = 45,
                    tooltip = "开启或关闭 18 段均衡器（关闭后工作曲线保留）",
                    on_click = function()
                        audio_call(ctx, "set_eq_enabled", not eq_on)
                    end,
                })
                return eq_sw_w
            end,
        }) + floor(4 * s)
    end

    local preset_name = strv(cfg.eq_preset, strv(status.preset, "Flat"))
    local preset_dirty = status.preset_dirty == true
    local quick_list = audio_quick_list(status)
    local qfs = floor(10.2 * s)
    local qh = floor(28 * s)
    local qgap = floor(5 * s)
    local qx, qy = x, L.y
    local placed = {}
    for i = 1, #quick_list do
        local name = quick_list[i]
        local chip_w = min(w, floor(text_w(name, qfs) + floor(20 * s)))
        local min_chip = floor(46 * s)
        if chip_w < min_chip then chip_w = min_chip end
        if chip_w > w then chip_w = w end
        if qx > x and (qx + chip_w) > x + w then
            qx = x
            qy = qy + qh + qgap
        end
        placed[#placed + 1] = { name = name, x = qx, y = qy, w = chip_w }
        qx = qx + chip_w + qgap
    end
    L.y = qy + qh + floor(6 * s)
    for i = 1, #placed do
        local p = placed[i]
        local pname = p.name
        if W_vis(L, p.y, qh) then
            W_btn(L, p.x, p.y, p.w, qh, "drawer_audio_eq_quick_" .. i, {
                text = pname, size = qfs,
                active = (not preset_dirty and preset_name == pname),
                r = floor(14 * s),
                tooltip = "应用快速预设：" .. pname,
                on_click = function()
                    audio_call(ctx, "set_eq_preset", pname)
                end,
            })
        end
    end

    -- 全部内置 + 已导入预设 stepper
    local step_h = floor(30 * s)
    local step_y = L.y
    L.y = L.y + step_h + floor(6 * s)
    if W_vis(L, step_y, step_h) then
        local presets = (type(status.presets) == "table") and status.presets or {}
        local n = #presets
        local idx = 0
        for i = 1, n do
            local pi = presets[i]
            if type(pi) == "table" and tostring(pi.name) == preset_name then
                idx = i
                break
            end
        end
        if idx < 1 then
            idx = round_i(numv(status.preset_index, 1))
            if idx < 1 or idx > max(1, n) then idx = 1 end
        end
        local val_text = preset_name
        if preset_dirty then val_text = val_text .. " *" end
        local smw = floor(30 * s)
        local spw = floor(30 * s)
        local sg = floor(5 * s)
        local reserve = floor(58 * s)
        local svw = w - smw - spw - sg * 2 - reserve
        if svw < floor(76 * s) then svw = floor(76 * s) end
        W_stepper(L, x, step_y, w, step_h, "drawer_audio_eq_preset", "预设", val_text, {
            mw = smw, pw = spw, vw = svw, gap = sg, bh = floor(26 * s),
            minus_tooltip = "上一个 EQ 预设（全部内置/已导入）",
            plus_tooltip = "下一个 EQ 预设（全部内置/已导入）",
            value_tooltip = "当前预设：" .. preset_name .. (preset_dirty and "（已调整）" or ""),
            on_minus = function()
                if n > 0 then
                    local ti = ((idx - 2) % n) + 1
                    local pi = presets[ti]
                    if type(pi) == "table" and pi.name then
                        audio_call(ctx, "set_eq_preset", pi.name)
                    end
                end
            end,
            on_plus = function()
                if n > 0 then
                    local ti = (idx % n) + 1
                    local pi = presets[ti]
                    if type(pi) == "table" and pi.name then
                        audio_call(ctx, "set_eq_preset", pi.name)
                    end
                end
            end,
        })
    end

    -- 导入 / 复位
    local io_h = floor(32 * s)
    local io_y = L.y
    L.y = L.y + io_h + floor(10 * s)
    if W_vis(L, io_y, io_h) then
        local io_w = floor((w - gap) / 2)
        W_btn(L, x, io_y, io_w, io_h, "drawer_audio_eq_import", {
            icon = "file", text = "导入 .feq", size = floor(10.4 * s),
            icon_size = floor(13 * s),
            tooltip = "导入 foobar2000 .feq 18 段均衡器预设",
            on_click = function()
                audio_call(ctx, "open_feq_dialog")
            end,
        })
        W_btn(L, x + io_w + gap, io_y, io_w, io_h, "drawer_audio_eq_reset", {
            icon = "reset", text = "复位 0 dB", size = floor(10.4 * s),
            icon_size = floor(13 * s),
            tooltip = "工作曲线归零并切回 Flat（保留 EQ 开关状态）",
            on_click = function()
                audio_call(ctx, "reset_eq")
            end,
        })
    end

    -- 18 段柱状图 + 频段点选
    local bands = (type(cfg.eq_bands) == "table") and cfg.eq_bands or {}
    local band_idx = round_i(clamp(numv(cfg.eq_band, numv(status.eq_band, 1)), 1, 18))
    local band_freq = AUDIO_EQ_FREQS[band_idx] or 55
    local band_val = clamp(numv(bands[band_idx], 0), -20, 20)
    local chart_h = floor(80 * s)
    local chart_y = L.y
    L.y = L.y + chart_h + floor(8 * s)
    if W_vis(L, chart_y, chart_h) then
        W_rr(L, x, chart_y, w, chart_h, floor(12 * s),
             "FFFFFF", 0.045 * fade, 1, "FFFFFF", 0.10 * fade)
        local pad_x = floor(10 * s)
        local inner_w = max(1, w - pad_x * 2)
        local col_w = inner_w / 18
        local graph_y = chart_y + floor(5 * s)
        local graph_h = floor(56 * s)
        local center_y = graph_y + graph_h * 0.5
        local half_range = max(1, graph_h * 0.5 - floor(6 * s))

        if L.ass then
            L.ass:rect(x + pad_x, center_y, inner_w, max(1, floor(1 * s)),
                       "FFFFFF", 0.18 * fade, L.clip)
        end

        -- 选中频段列高亮 / 描边
        local sel_cx = x + pad_x + (band_idx - 0.5) * col_w
        W_rr(L, sel_cx - col_w * 0.36, graph_y, col_w * 0.72, graph_h,
             floor(5 * s), "FFFFFF", 0.08 * fade,
             1, "FFFFFF", 0.22 * fade)

        for i = 1, 18 do
            local cx = x + pad_x + (i - 0.5) * col_w
            local val = clamp(numv(bands[i], 0), -20, 20)
            local active = (i == band_idx)
            local bar_w = max(max(2, floor(2.2 * s)), floor(col_w * 0.34))
            if bar_w > col_w * 0.70 then bar_w = max(2, floor(col_w * 0.70)) end
            local mag = abs(val) / 20 * half_range
            if mag < floor(1.2 * s) then mag = floor(1.2 * s) end
            local by = center_y - mag
            if val < 0 then by = center_y end
            local bar_col = (val < 0) and warning_col or accent
            W_rr(L, cx - bar_w * 0.5, by, bar_w, mag, bar_w * 0.5,
                 bar_col, (active and 0.96 or 0.68) * fade)
            if active then
                local dot_y = (val < 0) and (center_y + mag) or (center_y - mag)
                local dr = max(floor(2.2 * s), bar_w * 0.55)
                if L.ass then
                    L.ass:circle(cx, dot_y, dr, "FFFFFF", 0.96 * fade,
                                 max(1, floor(1 * s)), accent, 0.82 * fade, L.clip)
                end
            end
        end

        local lab_fs = floor(8.7 * s)
        local lab_y = chart_y + floor(71 * s)
        W_text(L, x + pad_x, lab_y, "55", lab_fs, muted_col, 0.78 * fade, 4, nil, medium_font)
        W_text(L, x + w * 0.5, lab_y, "1.2k", lab_fs, muted_col, 0.78 * fade, 5, nil, medium_font)
        W_text(L, x + w - pad_x, lab_y, "20k", lab_fs, muted_col, 0.78 * fade, 6, nil, medium_font)

        for i = 1, 18 do
            local bi = i
            local hx = x + pad_x + (i - 1) * col_w
            local val = clamp(numv(bands[i], 0), -20, 20)
            local freq = AUDIO_EQ_FREQS[i] or 0
            local tip = fmt("选择频段 %02d · %s · %s",
                            bi, audio_frequency_text(freq), audio_signed_db(val))
            W_hit(L, "drawer_audio_eq_band_" .. bi,
                  hx, chart_y + floor(2 * s), col_w, chart_h - floor(4 * s), {
                      z = 43, pill = false, cursor = "hand", tooltip = tip,
                      on_click = function()
                          audio_call(ctx, "select_eq_band", bi)
                      end,
                  })
        end
    end

    -- 选中频段滑块（EQ 关闭时仍可编辑工作曲线）
    local slider_h = floor(44 * s)
    if W_vis(L, L.y, slider_h) then
        W_slider(L, x, L.y, w, "drawer_audio_eq_gain", {
            label = fmt("频段 %02d · %s", band_idx, audio_frequency_text(band_freq)),
            value_text = audio_signed_db(band_val),
            value = band_val, min = -20, max = 20, center = 0, step = 0.5,
            tooltip = "拖动调节选中频段的增益；EQ 关闭时仍可编辑，下次开启生效",
            on_change = function(nv)
                audio_call(ctx, "set_eq_band", band_idx, nv)
            end,
        })
    end
    L.y = L.y + slider_h + floor(2 * s)

    -- ==== 7. 尾部提示（按宽度预先分行，再统一 max_w 裁剪） ==================
    local tip_fs = floor(9.9 * s)
    local tip_lh = floor(17 * s)
    local tip_lines = {
        "Bit-Perfect 生效时旁路 SoXR、ReplayGain、EQ、",
        "Crossfeed、Limiter，并固定软件音量为 unity gain；",
        "退出 Bit-Perfect 或切回视频时恢复 DSP 与 video-sync。",
    }
    for i = 1, #tip_lines do
        local ty = L.y
        L.y = L.y + tip_lh
        if W_vis(L, ty, tip_lh) then
            W_text(L, x + floor(1 * s), ty + tip_lh * 0.5, tip_lines[i], tip_fs,
                   secondary_col, 0.92 * fade, 4, max(1, w - floor(2 * s)), medium_font)
        end
    end
    L.y = L.y + floor(8 * s)
end

MOD_RENDER.audio_eq = mod_audio_eq

-- ---------------------------------------------------------------------------
-- Compact header action for detached floating windows
-- ---------------------------------------------------------------------------

function M.render_module_header_action(L, mod, x_right, y, h, opts)
    if type(L) ~= "table" or type(mod) ~= "table" then return 0 end
    local s = L.s or 1
    local state = L.state or {}
    local actions = L.actions
    local ctx = L.ctx
    local hh = numv(h, floor(32 * s))
    local bh = floor(min(max(floor(18 * s), hh - floor(8 * s)), floor(24 * s)))
    if bh < floor(14 * s) then bh = floor(14 * s) end
    local by = numv(y, 0) + (hh - bh) * 0.5
    local right_edge = numv(x_right, (L.x or 0) + (L.w or 0))
    local min_left = (L.x or 0) + floor(72 * s)
    local mid = mod.id

    if mid == "video_eq" then
        local bw = floor(30 * s)
        if right_edge - bw < min_left then return 0 end
        W_btn(L, right_edge - bw, by, bw, bh, "hdr_act_" .. mid .. "_reset", {
            icon = "reset", icon_size = floor(12 * s), z = 45,
            tooltip = "一键重置所有画质参数",
            on_click = function()
                do_action(actions, "reset_eq")
            end,
        })
        return bw
    elseif mid == "tracks_audio" then
        local bw = floor(30 * s)
        if right_edge - bw < min_left then return 0 end
        W_btn(L, right_edge - bw, by, bw, bh, "hdr_act_" .. mid .. "_adv", {
            icon = "settings", icon_size = floor(12 * s), z = 45,
            tooltip = "打开独立音频高级设置（设备/独占/滤镜/声道）",
            on_click = function()
                do_action(actions, "open_advanced_settings", "audio")
            end,
        })
        return bw
    elseif mid == "audio_output" then
        local bw = floor(30 * s)
        if right_edge - bw < min_left then return 0 end
        W_btn(L, right_edge - bw, by, bw, bh, "hdr_act_" .. mid .. "_refresh", {
            icon = "refresh", icon_size = floor(12 * s), z = 45,
            tooltip = "重新枚举 WASAPI 音频输出端点（audio-device-list）",
            on_click = function()
                audio_call(ctx, "refresh_devices", true)
            end,
        })
        return bw
    elseif mid == "audio_eq" then
        local cfg = (type(state.audio) == "table") and state.audio or {}
        local status = (type(state.audio_status) == "table") and state.audio_status or {}
        local eq_on = cfg.eq_enabled
        if type(eq_on) ~= "boolean" then eq_on = (status.eq_enabled == true) end
        local bw = floor(48 * s)
        if right_edge - bw < min_left then return 0 end
        W_btn(L, right_edge - bw, by, bw, bh, "hdr_act_" .. mid .. "_eq", {
            text = eq_on and "EQ 开" or "EQ 关",
            size = floor(9.6 * s),
            active = eq_on,
            z = 45,
            tooltip = "开启或关闭 18 段均衡器（关闭后工作曲线保留）",
            on_click = function()
                audio_call(ctx, "set_eq_enabled", not eq_on)
            end,
        })
        return bw
    end
    return 0
end

-- ---------------------------------------------------------------------------
-- Detached module placeholder (shown in the module's home tab)
-- ---------------------------------------------------------------------------

function M.render_detached_placeholder(L, mod_id, loc)
    if type(L) ~= "table" then return 0 end
    local mod = M.BY_ID[mod_id]
    if not mod then return numv(L.y, 0) end
    local s = L.s or 1
    local x, w = L.x, L.w
    local y = numv(L.y, 0)
    local h = floor(34 * s)
    L.y = y + h + floor(6 * s)
    if L.measure_only then
        return L.y
    end

    local actions = L.actions
    local fade = numv(L.fade, 1)
    W_rr(L, x, y, w, h, floor(11 * s),
         "FFFFFF", 0.04 * fade, 1, "FFFFFF", 0.14 * fade)
    W_icon(L, x + floor(16 * s), y + h * 0.5, floor(13 * s),
           mod.icon, theme.accent, 0.82 * fade)

    local btn_w = floor(48 * s)
    local btn_h = floor(24 * s)
    local btn_x = x + w - floor(8 * s) - btn_w
    local btn_y = y + (h - btn_h) * 0.5
    local badge = (loc == "custom") and "已移至「自定义」" or "已悬浮显示"
    local badge_fs = floor(9.8 * s)
    local badge_w = text_w(badge, badge_fs) + floor(10 * s)
    local title_x = x + floor(29 * s)
    local title_max = max(floor(24 * s),
        w - (title_x - x) - btn_w - badge_w - floor(20 * s))
    W_text(L, title_x, y + h * 0.5, mod.title, floor(11.5 * s),
           theme.text_secondary, 0.90 * fade, 4, title_max)

    local badge_x = btn_x - floor(6 * s) - badge_w
    if badge_x > title_x + floor(24 * s) then
        W_text(L, badge_x + badge_w * 0.5, y + h * 0.5, badge, badge_fs,
               theme.text_muted, 0.74 * fade, 5, badge_w)
    end

    W_btn(L, btn_x, btn_y, btn_w, btn_h, "mod_placeholder_ret_" .. tostring(mod_id), {
        text = "收回",
        size = floor(10.0 * s),
        r = floor(9 * s),
        tooltip = "收回模块到当前页签",
        on_click = function()
            dock_back(L.state or {}, L.actions, mod_id)
        end,
    })
    return L.y
end

-- ---------------------------------------------------------------------------
-- Public module renderers
-- ---------------------------------------------------------------------------

function M.render_module(L, mod_id, opts)
    if type(L) ~= "table" then return 0 end
    opts = opts or {}
    local mod = M.BY_ID[mod_id]
    if not mod then return numv(L.y, 0) end
    local state = L.state or {}
    if mod.conditional == "sfx" and state.sfx_enabled ~= true then
        return numv(L.y, 0)
    end
    local fn = MOD_RENDER[mod_id]
    if not fn then return numv(L.y, 0) end

    local LP = {}
    for k, v in pairs(L) do LP[k] = v end
    LP.s = numv(LP.s, 1)
    if LP.s <= 0 then LP.s = 1 end
    LP.fade = numv(LP.fade, 1)
    LP.state = LP.state or {}
    LP.actions = LP.actions or {}
    LP.ctx = LP.ctx or {}
    LP.y = numv(L.y, 0)
    if opts.id_prefix ~= nil then
        LP.id_prefix = opts.id_prefix
    end
    if LP.id_prefix == nil then LP.id_prefix = "" end

    fn(LP, mod, opts)
    L.y = LP.y
    return L.y
end

function M.render_custom(L, opts)
    if type(L) ~= "table" then return 0 end
    opts = opts or {}
    local state = L.state or {}
    local cm = (type(state.custom_modules) == "table") and state.custom_modules or {}
    local base_prefix = L.id_prefix or opts.id_prefix or ""
    local boxes = {}

    for i = 1, #cm do
        local it = cm[i]
        local id = (type(it) == "table") and it.id or it
        local mod = M.BY_ID[id]
        if mod and not (mod.conditional == "sfx" and state.sfx_enabled ~= true) then
            local y0 = numv(L.y, 0)
            local LP = {}
            for k, v in pairs(L) do LP[k] = v end
            LP.id_prefix = base_prefix .. tostring(id) .. "_"
            LP.y = y0
            M.render_module(LP, id, {
                in_custom = true,
                skip_header = opts.skip_header,
            })
            L.y = LP.y
            boxes[#boxes + 1] = {
                id = id,
                x = L.x,
                y = y0,
                w = L.w,
                h = max(1, LP.y - y0),
            }
        end
    end
    state.custom_mod_boxes = boxes
    return numv(L.y, 0)
end

function M.render_tab(L, tab_id, opts)
    if type(L) ~= "table" then return 0 end
    opts = opts or {}
    if tab_id == "custom" then
        return M.render_custom(L, opts)
    end
    local state = L.state or {}
    local mods = M.BY_TAB[tab_id] or {}
    local base_prefix = L.id_prefix or opts.id_prefix or ""

    for i = 1, #mods do
        local mod = mods[i]
        if not (mod.conditional == "sfx" and state.sfx_enabled ~= true) then
            local loc = get_location(state, mod.id)
            local LP = {}
            for k, v in pairs(L) do LP[k] = v end
            LP.id_prefix = base_prefix .. mod.id .. "_"
            LP.y = numv(L.y, 0)
            if loc == "tab" then
                M.render_module(LP, mod.id, {
                    in_custom = false,
                    skip_header = opts.skip_header,
                })
            else
                M.render_detached_placeholder(LP, mod.id, loc)
            end
            L.y = LP.y
        end
    end
    return numv(L.y, 0)
end

return M
