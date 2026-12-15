--[[
  views/drawer.lua
  LiquidGlass-MPV — Slot 3: right-hand floating Apple Liquid Glass drawer.

  One translucent glass card inset from the right / top / bottom edges, with
  five segmented tabs (列表 / 轨道 / 画面 / 音频 / 工具) plus a dynamic sixth
  「自定义」 tab that appears while modules are dragged or custom modules
  exist. All 18 feature sections are delegated to views/drawer_modules.lua.

  Contract
  --------
      local drawer = require "views.drawer"
      drawer.render(ass, hit, state, actions, ctx)

  * `ass`     ass_draw builder (core/ass_draw.lua)
  * `hit`     hit_test registry (core/hit_test.lua)
  * `state`   shared UI state (see main.lua); only geometry + media fields read
  * `actions` services/media_actions.lua instance
  * `ctx`     { dialogs = services/dialogs.lua, ... }

  Runtime: Lua 5.1 / LuaJIT — no `//`, no bitwise ops, no goto.
]]

local M = {}

local floor, min, max = math.floor, math.min, math.max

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
        font_mono    = "Cascadia Mono",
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

-- Modular feature sections (18 draggable modules + custom tab helpers).
local drawer_modules = try_require("views.drawer_modules", "drawer_modules")

-- Hidden "Eye" emblem (same module as the welcome-page corner button), used for
-- the drawer's bottom-right sound-theme toggle. Optional: nil = not drawn.
local nwn_eye = try_require("nwn_eye_ass")
local occlusion = try_require("core.occlusion")

local clip_of = (ass_draw and ass_draw.clip) or function(x1, y1, x2, y2)
    return { x1 = x1, y1 = y1, x2 = x2, y2 = y2 }
end

local text_w = (ass_draw and ass_draw.estimate_text_width) or function(s, fs)
    s = tostring(s or "")
    fs = tonumber(fs) or 12
    return #s * fs * 0.55
end

-- ---------------------------------------------------------------------------
-- Small helpers
-- ---------------------------------------------------------------------------

local function numv(v, d)
    v = tonumber(v)
    if not v or v ~= v then return d end
    return v
end

local function clamp(v, lo, hi)
    v = numv(v, lo)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function strv(v, d)
    if type(v) == "number" then return tostring(v) end
    if type(v) ~= "string" or v == "" then return d end
    return v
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
    return fallback
end

local function anim_set(anim, name, target)
    if type(anim) ~= "table" then return end
    pcall(function() anim:set(name, target) end)
end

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

-- ---------------------------------------------------------------------------
-- Design tokens
-- ---------------------------------------------------------------------------

local TABS = {
    { id = "playlist", icon = "playlist", label = "列表",
      tip = "播放列表管理|Tab" },
    { id = "tracks",   icon = "tracks",   label = "轨道",
      tip = "音轨切换与字幕微调|F7" },
    { id = "video",    icon = "video",    label = "画面",
      tip = "画质均衡器、比例与玻璃材质|F5" },
    { id = "audio",    icon = "audio",    label = "音频",
      tip = "音频输出、DSP 与 18 段均衡器|F9" },
    { id = "tools",    icon = "tools",    label = "工具",
      tip = "倍速、A-B 循环、GIF 与硬件信息|F8" },
}

M.TABS = TABS

local ALL_TABS = {}
for i = 1, #TABS do
    ALL_TABS[i] = TABS[i]
end
ALL_TABS[#ALL_TABS + 1] = {
    id = "custom",
    icon = "sparkles",
    label = "自定义",
    tip = "自定义功能面板（拖动任意功能标题即可放入）",
}
M.ALL_TABS = ALL_TABS

M.TAB_INDEX = {
    playlist = 1,
    tracks   = 2,
    video    = 3,
    audio    = 4,
    tools    = 5,
    custom   = 6,
}

local LOOP_ICON = {
    off      = "loop_off",
    playlist = "loop_all",
    file     = "loop_one",
    shuffle  = "shuffle",
}

local LOOP_LABEL = {
    off      = "不循环",
    playlist = "列表循环",
    file     = "单曲循环",
    shuffle  = "随机播放",
}

--- Hover tooltip for the footer loop button: always states the current mode.
local LOOP_TIP = {
    off      = "当前：不循环（点击切换）",
    playlist = "当前：列表循环",
    file     = "当前：单曲循环",
    shuffle  = "当前：随机播放",
}

-- ---------------------------------------------------------------------------
-- Widget layer — every helper takes the shared layout table `L`
-- ---------------------------------------------------------------------------

local function W_text(L, x, y, str, size, color, alpha, align, maxw, font_override)
    if str == nil then return end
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
    if w <= 0 or h <= 0 then return end
    L.ass:round_rect(x, y, w, h, r, color or "FFFFFF", alpha or 0,
                     bw or 0, bcolor or color or "FFFFFF", balpha or alpha or 0,
                     L.clip)
end

local function W_icon(L, cx, cy, size, name, color, alpha)
    if not name or size <= 0 then return end
    L.ass:icon(cx, cy, size, name, color or theme.text_primary,
               clamp(numv(alpha, 1), 0, 1), nil, L.clip)
end

--- Add a hit region clipped vertically to the active scroll viewport (when L.clip_hits is true)
--- so partially scrolled items never intercept clicks or hover tooltips over the tab bar / footer.
local function W_hit(L, id, x, y, w, h, opts)
    local y1, y2 = y, y + h
    if L.clip and L.clip_hits then
        local cy1 = numv(L.clip.y1, y1)
        local cy2 = numv(L.clip.y2, y2)
        if y1 < cy1 then y1 = cy1 end
        if y2 > cy2 then y2 = cy2 end
        if (y2 - y1) <= 1 then return nil end
    end
    return L.hit:add(id, x, y1, w, y2 - y1, opts)
end

--- Glass action pill with an optional icon and/or label.
--- o = { icon=, text=, active=, accent=, size=, icon_size=, z=, r=, clip_icon=,
---       on_click=, on_down=, on_drag=, on_up=, on_wheel=, tooltip=, pill= }
local function W_btn(L, x, y, w, h, id, o)
    o = o or {}
    local s = L.s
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
    elseif o.icon and has_text then
        local tw = text_w(label, fs)
        local gap = floor(5 * s)
        local total = isz + gap + tw
        local cx = x + (w - total) * 0.5
        W_icon(L, cx + isz * 0.5, cy, isz, o.icon, col, txt_a)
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

-- ---------------------------------------------------------------------------
-- Playlist context-menu helper (shared with the drawer footer)
-- ---------------------------------------------------------------------------

local function open_pl_menu(ctx, pm, clicked_item, album_id, mode, ax, ay)
    if not pm or type(pm.build_context_menu) ~= "function" then return end
    local tree = pm:build_context_menu(clicked_item, album_id, mode)
    if ctx and type(ctx.open_custom_menu) == "function" then
        ctx.open_custom_menu(tree, ax, ay)
    end
end

-- ---------------------------------------------------------------------------
-- Public entry point
-- ---------------------------------------------------------------------------

function M.render(ass, hit, state, actions, ctx)
    if type(ass) ~= "table" or type(hit) ~= "table" then return end
    state = state or {}
    actions = actions or {}
    ctx = ctx or {}
    if type(state.slots) ~= "table" then state.slots = {} end

    -- ---- slide spring ------------------------------------------------------
    local slide = anim_get(state.anim, "drawer_slide", nil)
    if slide == nil then
        slide = 1                -- no spring bank driving us: render fully open
    end
    if slide < 0.005 then
        state.slots[3] = nil
        state.drawer_rect = nil
        state.drawer_body_rect = nil
        state.drawer_custom_tab_rect = nil
        state.drawer_home_tab_rect = nil
        state.custom_mod_boxes = {}
        return
    end

    -- ---- geometry ----------------------------------------------------------
    local s = numv(state.scale, nil)
    if not s or s <= 0 then
        s = (theme.calc_scale and theme.calc_scale(state.w, state.h)) or 1
    end
    local m = theme.metrics
    local sw = numv(state.w, 1920)
    local sh = numv(state.h, 1080)

    local dw = floor(min(numv(m.drawer_w, 368) * s, sw * 0.44))
    local min_w = floor(290 * s)
    if dw < min_w then dw = min_w end

    local top_clear = floor((numv(m.top_margin_t, 14) + numv(m.top_h, 42) + 16) * s)
    local bot_clear = floor(numv(m.drawer_margin, 14) * s)
    local dh = max(floor(260 * s), sh - top_clear - bot_clear)
    local target_x = sw - dw - floor(numv(m.drawer_margin, 14) * s)
    local dx = floor(target_x + (1 - slide) * (dw + 36 * s))
    local dy = top_clear
    local dr = floor(numv(m.drawer_r, 26) * s)
    local alpha = min(1, slide * 1.15)

    state.slots[3] = { x = dx, y = dy, w = dw, h = dh, r = dr, a = alpha,
                       assVeil = 0.0 }
    if type(ass.glass_fallback) == "function" then
        ass:glass_fallback(dx, dy, dw, dh, dr, alpha, state)
    end
    if occlusion and type(occlusion.fill) == "function" then
        occlusion.fill(ass, state, dx, dy, dw, dh, dr, alpha, { exclude = 3 })
    end
    -- Pure GPU Liquid Glass (zero extra ASS dark veil) so Drawer matches Topbar,
    -- Dock, Welcome and Toast with 100% identical optical density across the slider.

    -- Drag-and-drop geometry recorded for views/drawer_modules.lua.
    state.drawer_rect = { x = dx, y = dy, w = dw, h = dh }
    state.drawer_custom_tab_rect = nil
    state.drawer_home_tab_rect = nil
    state.custom_mod_boxes = {}

    -- ---- background blocker + wheel scrolling -------------------------------
    local function scroll_by(delta)
        local d = delta
        if type(d) == "table" then d = d.delta or d.y or d.dir end
        d = numv(d, 0)
        local maxs = numv(state.drawer_max_scroll, 0)
        local step = 44 * s
        local cur = numv(state.drawer_scroll, 0)
        if d > 0 then
            cur = cur - step
        elseif d < 0 then
            cur = cur + step
        end
        state.drawer_scroll = clamp(cur, 0, maxs)
    end

    hit:add("drawer_bg", dx, dy, dw, dh, {
        z = 30, pill = false, cursor = "arrow",
        on_wheel = function(delta) scroll_by(delta) end,
        on_rclick = function(mx, my)
            if state.drawer_tab == "playlist" and ctx and ctx.pm then
                open_pl_menu(ctx, ctx.pm, nil, nil, "bg", mx, my)
            elseif ctx and type(ctx.open_menu) == "function" then
                ctx.open_menu(mx, my)
            end
        end,
    })

    -- ---- header: segmented liquid glass tab bar ----------------------------
    local bar_h = floor(38 * s)
    local bar_y = dy + floor(14 * s)
    local bar_x = dx + floor(14 * s)
    local bar_w = dw - floor(28 * s)

    local show_custom = drawer_modules and drawer_modules.has_custom_tab
        and drawer_modules.has_custom_tab(state)
    local vis_tabs = show_custom and M.ALL_TABS or M.TABS
    if state.drawer_tab == "custom" and not show_custom then
        state.drawer_tab = "playlist"
        anim_set(state.anim, "drawer_tab_x", M.TAB_INDEX.playlist - 1)
    end

    local tab_count = #vis_tabs
    local tab_w = bar_w / tab_count

    ass:round_rect(bar_x, bar_y, bar_w, bar_h, bar_h * 0.5,
                   "FFFFFF", 0.09 * alpha, 1, "FFFFFF", 0.10 * alpha)

    local tab = strv(state.drawer_tab, M.TABS[1].id)
    if M.TAB_INDEX[tab] == nil then tab = M.TABS[1].id end
    if tab == "custom" and not show_custom then tab = M.TABS[1].id end

    local tab_f = anim_get(state.anim, "drawer_tab_x", M.TAB_INDEX[tab] - 1)
    tab_f = clamp(tab_f, 0, tab_count - 1)

    local ind_x = bar_x + tab_w * tab_f + floor(3 * s)
    local ind_w = tab_w - floor(6 * s)
    local ind_h = bar_h - floor(6 * s)
    ass:round_rect(ind_x, bar_y + floor(3 * s), ind_w, ind_h, ind_h * 0.5,
                   "FFFFFF", 0.22 * alpha, 1, "FFFFFF", 0.30 * alpha)

    local drag = (type(state.mod_drag) == "table") and state.mod_drag or nil
    local drag_active = (drag ~= nil and drag.active == true)
    local pulse = 0.5
    if drag_active then
        local now = nil
        if drawer_modules and type(drawer_modules.now_time) == "function" then
            local ok, t = pcall(drawer_modules.now_time)
            if ok and type(t) == "number" then now = t end
        end
        if not now then now = os.clock() end
        pulse = 0.5 + 0.5 * math.sin(now * 6.0)
    end

    for i = 1, tab_count do
        local t = vis_tabs[i]
        local tab_x1 = bar_x + tab_w * (i - 1)
        local tab_x2 = bar_x + tab_w * i
        local cx = bar_x + tab_w * (i - 0.5)
        local cy = bar_y + bar_h * 0.5
        local active = (t.id == tab)

        if t.id == "custom" then
            state.drawer_custom_tab_rect = {
                x = tab_x1, y = bar_y, w = tab_w, h = bar_h,
            }
            if drag_active then
                local inset = floor(2 * s)
                local pw = tab_w - inset * 2
                local ph = bar_h - inset * 2
                if pw > 0 and ph > 0 then
                    local fa = (0.07 + 0.08 * pulse) * alpha
                    local ba = (0.40 + 0.38 * pulse) * alpha
                    ass:round_rect(tab_x1 + inset, bar_y + inset, pw, ph,
                                   ph * 0.5, theme.accent, fa,
                                   max(1, floor(1.2 * s)),
                                   theme.accent, ba)
                end
            end
        end
        if drag_active and t.id == drag.source_tab then
            state.drawer_home_tab_rect = {
                x = tab_x1, y = bar_y, w = tab_w, h = bar_h,
            }
        end

        -- 五/六等分后按 tab_w 预算自适应收紧 icon / gap / font，窄抽屉仍保证
        -- 每个标签完整可读；不靠截断中文来腾地方。
        local budget = tab_w - floor(6 * s)
        if budget < floor(14 * s) then budget = tab_w end
        local isz = floor(15 * s)
        local fs = floor(11.5 * s)
        local tgap = floor(4 * s)
        local min_isz = max(6, floor(8 * s))
        local min_fs = max(6, floor(8.5 * s))
        local min_gap = max(1, floor(2 * s))
        local total = isz + tgap + text_w(t.label, fs)
        local fit_guard = 0
        while total > budget and fit_guard < 96 do
            fit_guard = fit_guard + 1
            if tgap > min_gap then
                tgap = tgap - 1
            elseif isz > min_isz then
                isz = isz - 1
            elseif fs > min_fs then
                fs = fs - 1
            else
                break
            end
            total = isz + tgap + text_w(t.label, fs)
        end
        local label_w = min(text_w(t.label, fs), max(1, budget - isz - tgap))
        local sx = cx - (isz + tgap + label_w) * 0.5
        local tab_clip = clip_of(tab_x1 + floor(1 * s), bar_y,
                                 tab_x2 - floor(1 * s), bar_y + bar_h)

        local col = active and theme.text_primary or theme.text_secondary
        local aa = (active and 1.0 or 0.72) * alpha

        ass:icon(sx + isz * 0.5, cy, isz, t.icon,
                 active and theme.accent or col, aa, nil, tab_clip)
        ass:text(sx + isz + tgap + label_w * 0.5, cy, t.label, {
            size = fs,
            font = active and (theme.font_title or "HYQiHeiX1-65W") or (theme.font_editorial or "HYQiHeiX1-55W"),
            color = col, alpha = aa,
            align = 5, bold = false, shadow = 0.5,
            max_w = max(1, label_w), clip = tab_clip,
        })

        local tid = t.id
        local t_anim_index = i - 1
        hit:add("drawer_tab_" .. t.id,
                tab_x1, bar_y, tab_w, bar_h, {
                    z = 42, pill = true, cursor = "hand",
                    tooltip = t.tip or t.label,
                    on_click = function()
                        state.drawer_tab = tid
                        state.last_drawer_tab = tid
                        state.drawer_scroll = 0
                        anim_set(state.anim, "drawer_tab_x", t_anim_index)
                        if tid == "audio" then
                            audio_call(ctx, "refresh_devices", true)
                        end
                        if ctx and type(ctx.set_pl_search_active) == "function" then
                            ctx.set_pl_search_active(false)
                        end
                        if ctx and type(ctx.sync_playlist_keys) == "function" then
                            ctx.sync_playlist_keys()
                        end
                    end,
                })
    end

    -- hairline below the header
    ass:rect(dx + floor(14 * s), dy + floor(57 * s),
             dw - floor(28 * s), max(1, floor(1 * s)),
             "FFFFFF", 0.10 * alpha)

    -- ---- body / footer geometry --------------------------------------------
    -- Hidden sound-theme emblem parked in the very bottom-right corner. It is
    -- latched: once the theme has been armed at least once (`state.sfx_ever`),
    -- the button stays here even while the theme is switched off, so it can be
    -- used to switch it back on. While it is visible the footer reserves room
    -- for it, so it never lands on top of a real control.
    local sfx_eye_on = (state.sfx_ever == true) and (type(nwn_eye) == "table")
    local eye_sz = floor(16 * s)
    local eye_inset = floor(9 * s)
    local eye_reserve = sfx_eye_on and (eye_sz + floor(12 * s)) or 0

    local footer_h = (tab == "playlist") and floor(52 * s) or (floor(14 * s) + eye_reserve)
    local body_x = dx + floor(14 * s)
    local body_y = dy + floor(64 * s)
    local body_w = dw - floor(32 * s)
    local body_h = dh - floor(64 * s) - footer_h

    state.drawer_body_rect = { x = body_x, y = body_y, w = body_w, h = body_h }

    local clip = clip_of(dx + floor(4 * s), body_y,
                         dx + dw - floor(4 * s), body_y + body_h)

    local scroll = clamp(numv(state.drawer_scroll, 0),
                         0, max(0, numv(state.drawer_max_scroll, 0)))

    local L = {
        ass = ass, hit = hit, state = state, actions = actions, ctx = ctx,
        s = s, fade = alpha, clip = clip, clip_hits = true,
        x = body_x, w = body_w,
        body_y = body_y, body_h = body_h,
        y = body_y + floor(6 * s) - scroll,
    }

    -- ---- active tab body: delegate to views/drawer_modules.lua -------------
    if tab == "custom" then
        local list = (type(state.custom_modules) == "table") and state.custom_modules or {}
        if #list == 0 then
            local card_h = floor(124 * s)
            local cy = L.y + floor(8 * s)
            W_rr(L, L.x, cy, L.w, card_h, floor(16 * s),
                 "FFFFFF", 0.055 * L.fade, 1, theme.accent, 0.22 * L.fade)
            W_icon(L, L.x + L.w * 0.5, cy + floor(38 * s), floor(22 * s),
                   "sparkles", theme.accent, 0.86 * L.fade)
            W_text(L, L.x + L.w * 0.5, cy + floor(70 * s),
                   "将任意功能标题拖到此处，自由组合专属面板",
                   floor(11 * s), theme.text_primary, 0.90 * L.fade, 5,
                   L.w - floor(24 * s))
            L.y = cy + card_h + floor(10 * s)
        else
            for i = 1, #list do
                local mid = list[i]
                local my0 = L.y
                drawer_modules.render_module(L, mid, {
                    in_custom = true,
                    actions = actions,
                    ctx = ctx,
                })
                state.custom_mod_boxes[#state.custom_mod_boxes + 1] = {
                    id = mid,
                    idx = i,
                    y = my0,
                    h = L.y - my0,
                }
            end
        end

        -- insertion indicator line while dragging over "自定义"
        if drag_active then
            local insert_idx = tonumber(drag.insert_idx)
            if insert_idx == nil and drawer_modules
                and type(drawer_modules.compute_drag_target) == "function" then
                local ok, target = pcall(drawer_modules.compute_drag_target,
                                         state, drag.cur_x, drag.cur_y)
                if ok and type(target) == "table" then
                    insert_idx = tonumber(target.insert_idx)
                end
            end
            if insert_idx ~= nil then
                local boxes = state.custom_mod_boxes
                local gap = floor(4 * s)
                local line_y = nil
                if type(boxes) == "table" and #boxes > 0 then
                    local idx = floor(insert_idx)
                    if idx < 0 then idx = 0 end
                    if idx > #boxes then idx = #boxes end
                    if idx == 0 then
                        line_y = boxes[1].y - gap
                    elseif idx >= #boxes then
                        local last = boxes[#boxes]
                        line_y = last.y + last.h + gap
                    else
                        local a, b = boxes[idx], boxes[idx + 1]
                        line_y = (a.y + a.h + b.y) * 0.5
                    end
                else
                    line_y = L.y + gap
                end
                if line_y then
                    line_y = clamp(line_y, body_y + 2, body_y + body_h - 2)
                    L.ass:line(body_x, line_y, body_x + body_w, line_y,
                               max(2, floor(2.5 * s)), theme.accent,
                               0.96 * L.fade, L.clip)
                end
            end
        end
    else
        local mods = {}
        if drawer_modules and type(drawer_modules.BY_TAB) == "table" then
            mods = drawer_modules.BY_TAB[tab] or {}
        end

        -- sleek drop-back banner when dragging a custom/float module home
        if drag_active
            and (drag.source == "custom" or drag.source == "float")
            and drag.source_tab == tab then
            local title = drag.title
            if title == nil and drawer_modules and type(drawer_modules.BY_ID) == "table" then
                local dmod = drawer_modules.BY_ID[drag.mod_id]
                if dmod then title = dmod.title end
            end
            title = strv(title, "此功能")
            local bh = floor(30 * s)
            local by = L.y
            W_rr(L, L.x, by, L.w, bh, floor(10 * s),
                 theme.accent, 0.14 * L.fade, 1, theme.accent, 0.45 * L.fade)
            W_icon(L, L.x + floor(16 * s), by + bh * 0.5, floor(13 * s),
                   "sparkles", theme.accent, 0.92 * L.fade)
            W_text(L, L.x + floor(30 * s), by + bh * 0.5,
                   "松开可将「" .. title .. "」放回此页签",
                   floor(10.6 * s), theme.text_primary, 0.94 * L.fade, 4,
                   L.w - floor(40 * s))
            L.y = by + bh + floor(6 * s)
        end

        if drawer_modules and type(drawer_modules.render_module) == "function" then
            for i = 1, #mods do
                local mod = mods[i]
                if not (mod.conditional == "sfx" and not state.sfx_enabled) then
                    local loc = drawer_modules.get_location(state, mod.id)
                    if loc == "tab" then
                        drawer_modules.render_module(L, mod.id, {
                            in_custom = false,
                            actions = actions,
                            ctx = ctx,
                        })
                    else
                        drawer_modules.render_detached_placeholder(L, mod.id, loc)
                    end
                end
            end
        end
    end

    -- ---- scrolling range + slim glass scrollbar ----------------------------
    local content_top = body_y + floor(6 * s)
    local content_h = (L.y + scroll) - content_top + floor(8 * s)
    local max_scroll = max(0, content_h - body_h)
    state.drawer_max_scroll = max_scroll
    local final_scroll = clamp(numv(state.drawer_scroll, 0), 0, max_scroll)
    state.drawer_scroll = final_scroll

    if max_scroll > 2 then
        local sw_ = max(2, floor(3.5 * s))
        local track_h = max(floor(28 * s), body_h * (body_h / max(content_h, 1)))
        local track_y = body_y + (body_h - track_h) * (final_scroll / max_scroll)
        local sb_x = dx + dw - floor(6 * s) - sw_
        W_rr(L, sb_x, track_y, sw_, track_h, sw_ * 0.5,
             "FFFFFF", 0.28 * alpha, 0, nil, 0)
    end

    -- ---- footer toolbar (PotPlayer playlist actions) -----------------------
    if tab == "playlist" then
        L.clip = clip_of(dx + floor(4 * s), dy, dx + dw - floor(4 * s), dy + dh)
        L.clip_hits = false
        local fy = dy + dh - footer_h
        ass:rect(dx + floor(14 * s), fy, dw - floor(28 * s),
                 max(1, floor(1 * s)), "FFFFFF", 0.10 * alpha)

        local pm = ctx and ctx.pm
        local gap = floor(7 * s)
        local pw = floor((body_w - gap * 3 - (sfx_eye_on and (eye_sz + floor(10 * s)) or 0)) / 4)
        local ph = floor(32 * s)
        local py = fy + (footer_h - ph) * 0.5
        local fs = floor(10.5 * s)
        local isz = floor(13 * s)

        local loop_mode = strv(state.loop_mode, "off")
        local loop_icon = LOOP_ICON[loop_mode] or "loop_off"

        W_btn(L, body_x, py, pw, ph, "drawer_pl_add", {
            icon = "plus", text = "添加", size = fs, icon_size = isz,
            z = 41,
            tooltip = "添加文件 / 文件夹 / 网络流 / 导入列表",
            on_click = function()
                if pm then
                    open_pl_menu(ctx, pm, nil, nil, "add", body_x, py - floor(10 * s))
                else
                    do_dialog(ctx, "open_files", function(p)
                        if type(p) == "table" and #p > 0 then
                            do_action(actions, "load_files", p, state.has_media)
                        end
                    end)
                end
            end,
        })
        W_btn(L, body_x + (pw + gap), py, pw, ph, "drawer_pl_delmenu", {
            icon = "trash", text = "删除", size = fs, icon_size = isz,
            z = 41,
            tooltip = "移除选中项 / 清理无效文件 / 去重 / 清空",
            on_click = function()
                if pm then
                    open_pl_menu(ctx, pm, nil, nil, "remove", body_x + (pw + gap), py - floor(10 * s))
                else
                    do_action(actions, "playlist_clear")
                end
            end,
        })
        W_btn(L, body_x + (pw + gap) * 2, py, pw, ph, "drawer_pl_sort", {
            icon = "refresh", text = "排序", size = fs, icon_size = isz,
            z = 41,
            tooltip = "按名称 / 时间 / 大小 / 扩展名 / 随机排序",
            on_click = function()
                if pm then
                    open_pl_menu(ctx, pm, nil, nil, "sort", body_x + (pw + gap) * 2, py - floor(10 * s))
                end
            end,
        })
        W_btn(L, body_x + (pw + gap) * 3, py, pw, ph, "drawer_pl_loop", {
            icon = loop_icon, size = fs, icon_size = floor(15 * s),
            active = (loop_mode ~= "off"),
            z = 41,
            tooltip = LOOP_TIP[loop_mode] or LOOP_LABEL[loop_mode] or loop_mode,
            on_click = function()
                do_action(actions, "cycle_loop_mode")
            end,
        })
    end

    -- ---- hidden sound-theme emblem (bottom-right corner) ---------------------
    -- Second access point for the easter egg while it is armed: same glyph, same
    -- reveal-on-hover, same toggle. Drawn last and hit at z = 50 so it always
    -- wins the hit-test inside its own little box, and the footer reserve above
    -- guarantees it never overlaps a real control.
    if sfx_eye_on then
        local t = clamp(anim_get(state.anim, "eye_d_a", 0), 0, 1)
        local e = t * t * (3 - 2 * t)      -- smoothstep
        local armed = (state.sfx_enabled == true)
        local ecx = dx + dw - eye_inset - eye_sz * 0.5
        local ecy = dy + dh - eye_inset - eye_sz * 0.5
        -- armed: cool silver + sapphire bloom; dormant: a fainter silver ghost
        local a_silver = clamp(((armed and 0.12 or 0.09)
            + (armed and 0.30 or 0.24) * e) * alpha, 0, 1)
        local a_tint = armed and clamp((0.05 + 0.40 * e) * alpha, 0, 1) or 0
        local ok1, body1 = pcall(nwn_eye.render_icon, ecx, ecy, eye_sz,
            theme.text_secondary or "F0E8E2", a_silver, nil)
        if ok1 and type(body1) == "string" and body1 ~= "" then ass:raw(body1) end
        if a_tint > 0 then
            local ok2, body2 = pcall(nwn_eye.render_icon, ecx, ecy, eye_sz,
                theme.accent or "FFA84A", a_tint, nil)
            if ok2 and type(body2) == "string" and body2 ~= "" then ass:raw(body2) end
        end

        local pad_hit = max(4, floor(4 * s))
        local hx = ecx - eye_sz * 0.5 - pad_hit
        local hy = ecy - eye_sz * 0.5 - pad_hit
        local hw = eye_sz + pad_hit * 2
        hit:add("lg_drawer_eye", hx, hy, hw, hw, {
            z = 50, cursor = "hand",
            -- no pill / no tooltip: still a discovery, the brightness is the cue
            on_click = function()
                if ctx and type(ctx.sfx_toggle) == "function" then
                    pcall(ctx.sfx_toggle)
                end
            end,
        })
    end

    return true
end

return M
