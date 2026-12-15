--[[
  views/welcome.lua
  LiquidGlass-MPV — Slot 7 hero surfaces.

  Two modes share Slot 7:
    * Idle welcome hero : state.idle == true and not state.has_media
    * Audio-only stage   : state.has_media and state.is_audio_only and not state.audio_viz

  The GPU GLSL shader paints the real optical frosted glass (refraction,
  Fresnel rim, shadow) for every registered slot. This view therefore only
  calls `ass:glass_fallback(...)`, which never lays an opaque dark fill over
  video-area pixels — everything drawn on top of the slot is a low-alpha
  white/accent tint, a hairline rim, an icon or text.

  Public API
  ----------
    M.render(ass, hit, state, actions, ctx)   -- draw + register hit regions
    M.draw(...)                               -- alias of M.render
    M.mode(state)                             -- "idle" | "stage" | nil

  Runtime: mpv Lua (Lua 5.1 / LuaJIT). No `//`, no bitwise operators, no goto.
]]

local M = {}

local floor, min, max, abs = math.floor, math.min, math.max, math.abs
local fmt = string.format

-- ---------------------------------------------------------------------------
-- Small numeric helpers
-- ---------------------------------------------------------------------------

local function num(v, default)
    v = tonumber(v)
    if not v or v ~= v then return default end
    return v
end

local function clamp(v, lo, hi)
    v = num(v, lo)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

--- Shared Liquid Glass opacity slider (0.15..1.00, default 0.85).
--- Mirrors the shader's u_glass_opacity so every surface reacts identically.
local function glass_opacity_of(state)
    local g = num(state and state.glass_opacity, 0.85)
    if g < 0.15 then
        g = 0.15
    elseif g > 1.0 then
        g = 1.0
    end
    return g
end

--- Sub-card hairline gain: slightly crisper rims as the glass gets denser.
local function glass_rim_gain(state)
    local opT = (glass_opacity_of(state) - 0.15) / 0.85
    return 0.86 + 0.28 * opT
end

-- ---------------------------------------------------------------------------
-- Dependencies (defensive: works with `core.x` or bare `x` module names)
-- ---------------------------------------------------------------------------

local function load_mod(names)
    for i = 1, #names do
        local ok, mod = pcall(require, names[i])
        if ok and type(mod) == "table" then return mod end
    end
    return nil
end

local theme = load_mod({ "core.theme", "theme" })
local ass_draw = load_mod({ "core.ass_draw", "ass_draw" })

-- Optional drop-in art module (portable_config/assets/nwn_eye_ass.lua) — the
-- Neverwinter "Eye" emblem used by the hidden corner button. Missing module is
-- never fatal: the button simply does not render or register.
local nwn_eye = load_mod({ "nwn_eye_ass" })

if type(theme) ~= "table" then
    theme = {
        font_title     = "HYQiHeiX1-65W",
        font_editorial = "HYQiHeiX1-55W",
        font_ui        = "HarmonyOS Sans SC",
        font_medium    = "HarmonyOS Sans SC Medium",
        font_display   = "HarmonyOS Sans SC Medium",
        text_primary = "FFFFFF",
        text_secondary = "E5D8D0",
        text_muted = "B8A396",
        accent = "FFA84A",
        accent_soft = "FFCA7A",
        accent_cyan = "F0D85E",
        danger = "6B6BFF",
        track_bg = "FFFFFF",
        glass_rim = "FFFFFF",
        metrics = {
            top_margin_t = 16, top_h = 42,
            dock_h = 84, dock_margin_b = 20,
        },
    }
end

local METRICS = type(theme.metrics) == "table" and theme.metrics or {}

-- ---------------------------------------------------------------------------
-- Proportional spacing — one shared margin unit for every floating surface.
--   GAP_UNIT  = floor(16 * s) between two distinct glass surfaces
--   GAP_EDGE  = floor(20 * s) window inset when the drawer is closed
--   GAP_TOPBAR / GAP_DRAWER = crisp floor(18 * s) clearance gaps
-- The safe box keeps the hero card clear of the topbar capsules, the dock
-- island and the open drawer at every window size.
-- ---------------------------------------------------------------------------

local GAP_UNIT = 16
local GAP_EDGE = 20
local GAP_TOPBAR = 18
local GAP_DRAWER = 18

--- Always leaves a crisp proportional 18 * s gap below the topbar capsules.
local function safe_top_of(s)
    local tm = num(METRICS.top_margin_t, 14)
    local th = num(METRICS.top_h, 42)
    return floor((tm + th + GAP_TOPBAR) * s)
end

--- Horizontal safe box: the open drawer reserves its own width plus a gap.
--- Returns safe_left, safe_right, drawer_w, drawer_m.
local function safe_x_of(sw, slide, s)
    local drawer_w = floor(min(num(METRICS.drawer_w, 356) * s, sw * 0.44))
    local drawer_m = floor(num(METRICS.drawer_margin, 14) * s)
    local safe_left = floor(GAP_EDGE * s)
    local gap_d = floor(GAP_DRAWER * s)
    local edge = floor(GAP_EDGE * s)
    local safe_right = sw - slide * (drawer_w + drawer_m + gap_d)
        - (1 - slide) * edge
    return safe_left, safe_right, drawer_w, drawer_m
end

local function font_ui()
    local f = theme.font_ui
    if type(f) ~= "string" or f == "" then f = "HarmonyOS Sans SC" end
    return f
end

local function font_title()
    local f = theme.font_title
    if type(f) ~= "string" or f == "" then f = "HYQiHeiX1-65W" end
    return f
end

local function font_editorial()
    local f = theme.font_editorial
    if type(f) ~= "string" or f == "" then f = "HYQiHeiX1-55W" end
    return f
end

local function font_medium()
    local f = theme.font_medium
    if type(f) ~= "string" or f == "" then f = "HarmonyOS Sans SC Medium" end
    return f
end

local function font_display()
    return font_title()
end

local RIM = theme.glass_rim or "FFFFFF"
local TRACK = theme.track_bg or "FFFFFF"
local ACCENT = theme.accent or "FFA84A"
local ACCENT_SOFT = theme.accent_soft or ACCENT

-- ---------------------------------------------------------------------------
-- Text metrics / time formatting
-- ---------------------------------------------------------------------------

local function text_width(str, size)
    if ass_draw and type(ass_draw.estimate_text_width) == "function" then
        local ok, w = pcall(ass_draw.estimate_text_width, str, size)
        if ok and type(w) == "number" and w == w then return w end
    end
    return #tostring(str or "") * num(size, 12) * 0.56
end

local function fmt_time(sec)
    if ass_draw and type(ass_draw.fmt_time) == "function" then
        local ok, v = pcall(ass_draw.fmt_time, sec)
        if ok and type(v) == "string" and v ~= "" then return v end
    end
    local t = num(sec, 0)
    if t < 0 then t = 0 end
    t = floor(t)
    local h = floor(t / 3600)
    local m = floor((t % 3600) / 60)
    local s = t % 60
    if h > 0 then return fmt("%d:%02d:%02d", h, m, s) end
    return fmt("%02d:%02d", m, s)
end

local function basename(p)
    if type(p) ~= "string" or p == "" then return "" end
    return p:match("([^/\\]+)$") or p
end

local function clip_of(x, y, w, h)
    if ass_draw and type(ass_draw.clip) == "function" then
        local ok, c = pcall(ass_draw.clip, x, y, x + w, y + h)
        if ok and type(c) == "table" then return c end
    end
    return { x1 = x, y1 = y, x2 = x + w, y2 = y + h }
end

-- ---------------------------------------------------------------------------
-- State helpers
-- ---------------------------------------------------------------------------

local function scale_of(state)
    local s = tonumber(state.scale)
    if s and s == s and s > 0 then return clamp(s, 0.4, 4) end
    if type(theme.calc_scale) == "function" then
        local ok, v = pcall(theme.calc_scale, num(state.w, 1280), num(state.h, 720))
        if ok and type(v) == "number" and v == v and v > 0 then return v end
    end
    return 1
end

local function anim_get(state, name, default)
    local anim = state.anim
    if type(anim) == "table" and type(anim.get) == "function" then
        local ok, v = pcall(anim.get, anim, name)
        if ok and type(v) == "number" and v == v then return v end
    end
    return default or 0
end

local function call_action(actions, method, ...)
    if type(actions) ~= "table" then return nil end
    local fn = actions[method]
    if type(fn) ~= "function" then return nil end
    local ok, res = pcall(fn, actions, ...)
    if ok then return res end
    return nil
end

-- ---------------------------------------------------------------------------
-- Dialog bridges (ctx.dialogs may be dot- or colon-style; support both)
-- ---------------------------------------------------------------------------

local function dialogs_of(ctx)
    local d = ctx and ctx.dialogs
    if type(d) == "table" then return d end
    return nil
end

local function invoke_dialog(d, names, cb)
    if type(d) ~= "table" then return false end
    for i = 1, #names do
        local fn = d[names[i]]
        if type(fn) == "function" then
            local ok = pcall(fn, cb)
            if ok then return true end
            ok = pcall(fn, d, cb)
            if ok then return true end
        end
    end
    return false
end

local function load_dialog_result(actions, p, append)
    if type(p) == "string" then
        if #p > 0 then call_action(actions, "load_files", { p }, append) end
    elseif type(p) == "table" and #p > 0 then
        call_action(actions, "load_files", p, append)
    end
end

local function open_files_dialog(actions, ctx)
    invoke_dialog(dialogs_of(ctx), { "open_files", "pick_files" }, function(p)
        load_dialog_result(actions, p, false)
    end)
end

local function open_folder_dialog(actions, ctx)
    invoke_dialog(dialogs_of(ctx), { "open_folder", "pick_folder" }, function(p)
        load_dialog_result(actions, p, false)
    end)
end

local function open_url_dialog(actions, ctx)
    invoke_dialog(dialogs_of(ctx), { "open_url", "pick_url" }, function(u)
        if type(u) == "string" and u ~= "" then
            call_action(actions, "load_files", { u }, false)
        end
    end)
end

-- ---------------------------------------------------------------------------
-- Drawing helpers
-- ---------------------------------------------------------------------------

local function add_hit(hit, id, x, y, w, h, opts)
    if type(hit) ~= "table" or type(hit.add) ~= "function" then return nil end
    local ok, region = pcall(hit.add, hit, id, x, y, w, h, opts)
    if ok then return region end
    return nil
end

--- Register the slot surface. NEVER an opaque fill: the shader owns the glass.
local function glass(ass, x, y, w, h, r, a, state)
    if type(ass) ~= "table" then return end
    if type(ass.glass_fallback) ~= "function" then return end
    pcall(ass.glass_fallback, ass, x, y, w, h, r, a, state)
end

-- ---------------------------------------------------------------------------
-- Hidden "Eye" emblem — a discreet bottom-left button on the idle hero
--
--   * ~23 px, sits in the corner like a hidden trinket (~16% composite alpha)
--   * hovering lifts it to a clear sapphire glyph (~68% composite alpha),
--     driven by the `eye_a` spring so the reveal never snaps
--   * deliberately draws NO glass fallback, NO panel fill and NO hover pill:
--     only the vector silhouette itself, so red line #1 (assVeil = 0 on every
--     normal panel) stays intact
--   * registered as a real hit region (z = 13) with a click hook reserved for
--     the feature that will be attached later
-- ---------------------------------------------------------------------------

local EYE_BASE_PX   = 18      -- master size before the DPI scale factor
local EYE_REST_A    = 0.12    -- resting cool-silver silhouette alpha
local EYE_HOVER_A   = 0.30    -- extra silhouette alpha at full hover
local EYE_REST_TINT = 0.05    -- resting sapphire accent alpha
local EYE_HOVER_TINT = 0.40   -- extra sapphire accent alpha at full hover

local function render_eye(ass, hit, state, actions, ctx, s, sw, sh, a)
    if type(nwn_eye) ~= "table" or type(nwn_eye.render_icon) ~= "function" then
        return 0
    end
    if a <= 0.004 then return 0 end

    local t = clamp(anim_get(state, "eye_a", 0.0), 0, 1)
    -- smoothstep: fast enough to read as a hover response, still eased
    local e = t * t * (3 - 2 * t)

    local size = max(12, floor(EYE_BASE_PX * s))
    local margin = max(8, floor(14 * s))
    local cx = floor(margin + size * 0.5)
    local cy = floor(sh - margin - size * 0.5)

    -- tiny windows: the hero card reaches the corner, so step aside entirely
    local card = state.slots[7]
    if type(card) == "table" then
        local gap = floor(6 * s)
        local cw_ = num(card.w, 0)
        if cw_ > 0 and (cx + size * 0.5 + gap) > num(card.x, sw)
            and (cy + size * 0.5 + gap) > num(card.y, sh) then
            return 0
        end
    end

    local a_silver = clamp((EYE_REST_A + EYE_HOVER_A * e) * a, 0, 1)
    local a_tint = clamp((EYE_REST_TINT + EYE_HOVER_TINT * e) * a, 0, 1)

    -- Two stacked copies of the same path: a constant cool-silver silhouette
    -- plus a sapphire pass that only blooms under the cursor.
    local ok1, body1 = pcall(nwn_eye.render_icon, cx, cy, size,
        theme.text_secondary or "F0E8E2", a_silver, nil)
    if ok1 and type(body1) == "string" and body1 ~= "" then
        ass:raw(body1)
    end
    local ok2, body2 = pcall(nwn_eye.render_icon, cx, cy, size, ACCENT, a_tint, nil)
    if ok2 and type(body2) == "string" and body2 ~= "" then
        ass:raw(body2)
    end

    local pad_hit = max(4, floor(5 * s))
    local hx = cx - size * 0.5 - pad_hit
    local hy = cy - size * 0.5 - pad_hit
    local hw = size + pad_hit * 2
    add_hit(hit, "lg_welcome_eye", hx, hy, hw, hw, {
        z = 13,
        cursor = "hand",
        -- no `pill` and no `tooltip` on purpose: the opacity lift IS the
        -- affordance, everything else would give the easter egg away
        on_click = function()
            -- 彩蛋开关：播放 sim_healcond 并切换全局音效主题。刻意不给任何提示
            -- （无 toast、无 tooltip），音效本身与随后的变化才是唯一的反馈。
            if type(ctx) == "table" and type(ctx.sfx_toggle) == "function" then
                pcall(ctx.sfx_toggle)
            end
        end,
    })
    return 1
end

-- ---------------------------------------------------------------------------
-- Mode 1 — idle welcome hero
-- ---------------------------------------------------------------------------

local function render_idle(ass, hit, state, actions, ctx, s)
    local sw = num(state.w, 1280)
    local sh = num(state.h, 720)
    local a = clamp(anim_get(state, "welcome_alpha", 1.0), 0, 1)

    local slide = clamp(anim_get(state, "drawer_slide", 0.0), 0, 1)

    -- --- proportional safe box: topbar clearance on top, dock/edge below,
    --     drawer clearance on the right, proportional inset on the left ------
    local safe_top = safe_top_of(s)
    local safe_bot = sh - floor(GAP_EDGE * s)
    local safe_left, safe_right = safe_x_of(sw, slide, s)

    local avail_w = max(floor(220 * s), safe_right - safe_left)
    local avail_h = max(floor(180 * s), safe_bot - safe_top)

    local cw = floor(min(620 * s, avail_w))
    local ch = floor(min(408 * s, avail_h))
    local cr = floor(30 * s)

    -- spring entrance: subtle vertical rise (1 - alpha) * 18 * s
    local rise = (1 - a) * 18 * s
    local x = floor(safe_left + (avail_w - cw) * 0.5)
    local y = floor(safe_top + (avail_h - ch) * 0.5 + rise)
    if y < safe_top then y = safe_top end
    local y_max = safe_bot - ch
    if y_max < safe_top then y_max = safe_top end
    if y > y_max then y = y_max end

    state.slots[7] = { x = x, y = y, w = cw, h = ch, r = cr, a = a }
    glass(ass, x, y, cw, ch, cr, a, state)

    if a <= 0.004 then return 0 end

    local clip = clip_of(x, y, cw, ch)
    local pad = floor(22 * s)
    local count = 0

    -- Vertical compaction: on short windows the inner rhythm squeezes gently
    -- (0.72x .. 1.0x) so the 3 action cards and the recent list never clip or
    -- crowd the card edge, while tall windows keep the airy 408 * s layout.
    local vy = clamp(ch / (408 * s), 0.72, 1.0)

    -- --- emblem: authentic vector mpv default logo -------------------------
    local bx = x + cw * 0.5
    local by = y + 48 * s * vy
    local lr = floor(26 * s * clamp(vy, 0.78, 1.0))
    -- Soft drop halo behind logo
    ass:circle(bx, by + 2 * s, lr * 1.07, "08040C", 0.28 * a)
    -- Outer silver-white ring
    ass:circle(bx, by, lr, "F0ECF2", 0.94 * a)
    -- Main classic mpv violet disc (#5B2161 -> BGR 61215B)
    ass:circle(bx, by, lr * 0.90, "61215B", 0.98 * a)
    -- Eccentric inner deep-plum disc (#3B0D40 -> BGR 400D3B)
    ass:circle(bx + lr * 0.07, by - lr * 0.05, lr * 0.67, "400D3B", 0.95 * a)
    -- Center-left luminous white core disc (#F5F2F7 -> BGR F7F2F5)
    ass:circle(bx - lr * 0.02, by + lr * 0.02, lr * 0.45, "F7F2F5", 0.98 * a)
    -- Crisp violet play triangle inside white core
    ass:icon(bx + lr * 0.01, by + lr * 0.02, lr * 0.48, "play", "5A1D5E", 0.98 * a)

    -- --- title -------------------------------------------------------------
    ass:text(bx, y + 92 * s * vy, "MPV", {
        size = floor(24 * s * clamp(vy, 0.82, 1.0)), font = font_title(), color = theme.text_primary or "FFFFFF",
        alpha = 0.98 * a, align = 5, bold = false, shadow = 0.8, spacing = 1.4,
        clip = clip, max_w = cw - 2 * pad,
    })

    -- --- 3 primary liquid action cards -------------------------------------
    local acts = {
        { icon = "file",   label = "打开文件",   tip = "选择本地视频或音频文件|Ctrl+O",
          fn = function() open_files_dialog(actions, ctx) end },
        { icon = "folder", label = "打开文件夹", tip = "扫描并加载整个媒体文件夹|Ctrl+Shift+O",
          fn = function() open_folder_dialog(actions, ctx) end },
        { icon = "link",   label = "打开网络流", tip = "打开在线视频或直播流链接|Ctrl+U",
          fn = function() open_url_dialog(actions, ctx) end },
    }

    local row_y = floor(y + 118 * s * vy)
    local row_h = floor(68 * s * vy)
    local gap = floor(GAP_UNIT * s)
    local aw = floor((cw - 2 * pad - 2 * gap) / 3)
    if aw < floor(24 * s) then aw = floor(24 * s) end

    local rim_gain = glass_rim_gain(state)
    local act_icon = min(18 * s, row_h * 0.42)
    local act_fs = floor(min(12 * s, row_h * 0.24))

    for i = 1, #acts do
        local t = acts[i]
        local ax = x + pad + (i - 1) * (aw + gap)
        ass:round_rect(ax, row_y, aw, row_h, min(18 * s, row_h * 0.30), TRACK, 0.09 * a, 1, RIM, 0.16 * a * rim_gain, clip)
        ass:icon(ax + aw * 0.5, row_y + row_h * 0.368, act_icon, t.icon, theme.text_primary or "FFFFFF", 0.94 * a)
        ass:text(ax + aw * 0.5, row_y + row_h * 0.735, t.label, {
            size = act_fs, font = font_editorial(), color = theme.text_primary or "FFFFFF",
            alpha = 0.95 * a, align = 5, shadow = 0.5,
            clip = clip, max_w = aw - 10 * s,
        })
        add_hit(hit, "lg_welcome_action_" .. i, ax, row_y, aw, row_h, {
            z = 10,
            pill = { x = ax, y = row_y, w = aw, h = row_h, r = min(18 * s, row_h * 0.30) },
            cursor = "hand",
            tooltip = t.tip or t.label,
            on_click = t.fn,
        })
        count = count + 1
    end

    -- --- recent history ----------------------------------------------------
    local history_enabled = state.recent_history ~= false
    local list = history_enabled and state.recent or {}
    if type(list) ~= "table" then list = {} end

    local hdr_y = floor(y + 204 * s * vy)
    ass:text(x + pad, hdr_y, history_enabled and "最近播放" or "最近播放已关闭", {
        size = floor(13 * s * clamp(vy, 0.86, 1.0)), font = font_title(), color = theme.text_secondary or "F0E8E2",
        alpha = 0.92 * a, align = 4, bold = false, shadow = 0.5, clip = clip,
    })

    if history_enabled and #list > 0 then
        local clr_w = 46 * s
        local clr_x2 = x + cw - pad
        -- centred inside its own hover pill (was right-aligned to the pill edge)
        ass:text(clr_x2 - clr_w * 0.5, hdr_y, "清空", {
            size = 11.5 * s, font = font_ui(), color = theme.text_muted or "B8A396",
            alpha = 0.90 * a, align = 5, shadow = 0.4, clip = clip,
        })
        add_hit(hit, "lg_welcome_clear_recent",
            clr_x2 - clr_w, hdr_y - 11 * s, clr_w, 22 * s, {
                z = 11,
                pill = { x = clr_x2 - clr_w, y = hdr_y - 11 * s, w = clr_w, h = 22 * s, r = 11 * s },
                cursor = "hand",
                tooltip = "清空最近播放历史",
                on_click = function() call_action(actions, "clear_recent") end,
            })
        count = count + 1
    end

    local eh = floor(38 * s * vy)
    local egap = floor(4 * s * vy)
    local ey0 = floor(y + 220 * s * vy)
    local shown = #list
    if shown > 4 then shown = 4 end
    local rec_fs = floor(min(12 * s, eh * 0.34))
    local rec_meta = floor(min(10.5 * s, eh * 0.30))
    local rec_icon = min(12 * s, eh * 0.34)

    for i = 1, shown do
        local item = list[i]
        if type(item) == "table" then
            local ey = ey0 + (i - 1) * (eh + egap)
            local rx = x + pad
            local rw = cw - 2 * pad
            local rr = 12 * s

            ass:round_rect(rx, ey, rw, eh, rr, TRACK, 0.055 * a, 1, RIM, 0.10 * a * rim_gain, clip)
            ass:icon(rx + 17 * s, ey + eh * 0.5, rec_icon, "play", ACCENT, 0.92 * a)

            local title = item.title
            if type(title) ~= "string" or title == "" then title = basename(item.path) end
            if title == "" then title = "未命名媒体" end

            local dur = num(item.dur, 0)
            local pos = num(item.pos, 0)
            if pos < 0 then pos = 0 end
            if dur > 0 and pos > dur then pos = dur end

            local p_txt = nil
            local p_w = 0
            if dur > 0 then
                p_txt = fmt_time(pos) .. " / " .. fmt_time(dur)
                p_w = text_width(p_txt, rec_meta) + 12 * s
            end

            local tx = rx + 31 * s
            local max_title = rw - (31 * s) - 12 * s - p_w
            if max_title < 24 * s then max_title = 24 * s end

            ass:text(tx, ey + eh * 0.5, title, {
                size = rec_fs, font = font_ui(), color = theme.text_primary or "FFFFFF",
                alpha = 0.94 * a, align = 4, shadow = 0.45,
                clip = clip, max_w = max_title,
            })

            if p_txt then
                ass:text(rx + rw - 12 * s, ey + eh * 0.5, p_txt, {
                    size = rec_meta, font = font_ui(), color = theme.text_muted or "B8A396",
                    alpha = 0.90 * a, align = 6, shadow = 0.4, clip = clip,
                })

                -- tiny liquid progress line hugging the bottom of the row
                local b_w = rw - 24 * s
                local b_h = max(2 * s, 1)
                local b_x = rx + 12 * s
                local b_y = ey + eh - 5 * s
                if b_w > 0 then
                    ass:round_rect(b_x, b_y, b_w, b_h, b_h * 0.5, TRACK, 0.12 * a, 0, nil, nil, clip)
                    local fill = clamp(pos / dur, 0, 1)
                    if fill > 0 then
                        local fw = b_w * fill
                        if fw < b_h then fw = b_h end
                        ass:round_rect(b_x, b_y, fw, b_h, b_h * 0.5, ACCENT, 0.88 * a, 0, nil, nil, clip)
                    end
                end
            end

            local path = item.path
            add_hit(hit, "lg_welcome_recent_" .. i, rx, ey, rw, eh, {
                z = 10,
                pill = { x = rx, y = ey, w = rw, h = eh, r = rr },
                cursor = "hand",
                tooltip = "继续播放：" .. tostring(title),
                data = item,
                on_click = function()
                    if type(path) == "string" and path ~= "" then
                        call_action(actions, "load_files", { path }, false)
                    end
                end,
            })
            count = count + 1
        end
    end

    -- --- empty state: airy drop zone ---------------------------------------
    if #list == 0 then
        local dz_y = floor(y + 220 * s * vy)
        local dz_h = floor(96 * s * vy)
        local dz_w = cw - 2 * pad
        if dz_w > 0 then
            ass:round_rect(x + pad, dz_y, dz_w, dz_h,
                min(16 * s, dz_h * 0.24), TRACK, 0.035 * a, 1, RIM, 0.12 * a * rim_gain, clip)
            ass:icon(x + cw * 0.5, dz_y + dz_h * 0.34,
                min(18 * s, dz_h * 0.20), "folder", theme.text_muted or "B8A396", 0.55 * a)
            ass:text(x + cw * 0.5, dz_y + dz_h * 0.68,
                history_enabled and "将视频或音频文件拖放到窗口任意位置即可播放"
                    or "已停止记录最近播放，可在高级设置中重新开启", {
                    size = floor(min(11.5 * s, dz_h * 0.15)), font = font_ui(), color = theme.text_muted or "B8A396",
                    alpha = 0.82 * a, align = 5, shadow = 0.4,
                    clip = clip, max_w = dz_w - 24 * s,
                })
            count = count + 1
        end
    end

    -- --- hidden corner emblem (drawn last: sits above the card's hairline) --
    count = count + render_eye(ass, hit, state, actions, ctx, s, sw, sh, a)

    return count
end

-- ---------------------------------------------------------------------------
-- Mode 2 — audio-only stage
-- ---------------------------------------------------------------------------
local function legacy_audio_spec(state)
    local parts = {}
    local codec = state.audio_codec
    if type(codec) ~= "string" or codec == "" then codec = state.codec end
    if type(codec) == "string" and codec ~= "" then
        parts[#parts + 1] = codec:upper()
    end
    local sr = num(state.audio_samplerate, 0)
    if sr > 0 then
        parts[#parts + 1] = fmt("%.3g kHz", sr / 1000)
    end
    local bits = num(state.audio_bitdepth, 0)
    if bits > 0 then
        parts[#parts + 1] = fmt("%d-bit", floor(bits))
    end
    local chn = num(state.audio_channels, 0)
    if chn > 0 then
        if chn == 1 then
            parts[#parts + 1] = "单声道"
        elseif chn == 2 then
            parts[#parts + 1] = "立体声"
        else
            parts[#parts + 1] = fmt("%d 声道", floor(chn))
        end
    end
    if #parts == 0 then return "高解析音频" end
    return table.concat(parts, " · ")
end

local function stage_source_spec(state)
    local st = type(state.audio_status) == "table" and state.audio_status or {}
    local src = type(st.source) == "table" and st.source or {}

    -- 引擎给出的完整规格最权威；缺失时再用 status.source 的结构化字段拼装，
    -- 最后才回落到旧的幽灵遥测字段，保证旧状态/直接调用视图不崩。
    if type(src.spec_text) == "string" and src.spec_text ~= "" then
        return src.spec_text
    end
    if type(src.badge_spec) == "string" and src.badge_spec ~= ""
        and src.badge_spec ~= "AUDIO" then
        return src.badge_spec
    end
    if src.is_dsd == true then return "DSD" end

    local parts = {}
    local codec = src.codec_name
    if type(codec) ~= "string" or codec == "" then codec = src.codec end
    if type(codec) == "string" and codec ~= "" then
        parts[#parts + 1] = codec:upper()
    end
    local bits = num(src.bitdepth, 0)
    if bits > 0 and src.bits_known ~= false then
        parts[#parts + 1] = fmt("%d-bit", floor(bits + 0.5))
    end
    local sr = num(src.samplerate, 0)
    if sr > 0 then
        local khz = sr / 1000
        if abs(khz - floor(khz + 0.5)) < 0.001 then
            parts[#parts + 1] = fmt("%d kHz", floor(khz + 0.5))
        else
            parts[#parts + 1] = fmt("%.3g kHz", khz)
        end
    end
    local chn = num(src.channels, 0)
    if chn > 0 then
        if chn == 1 then
            parts[#parts + 1] = "单声道"
        elseif chn == 2 then
            parts[#parts + 1] = "立体声"
        else
            parts[#parts + 1] = fmt("%d 声道", floor(chn + 0.5))
        end
    elseif type(src.layout) == "string" and src.layout ~= "" then
        parts[#parts + 1] = src.layout
    end
    if #parts > 0 then return table.concat(parts, " · ") end

    local legacy = legacy_audio_spec(state)
    if type(legacy) == "string" and legacy ~= "" then return legacy end
    return "高解析音频"
end

local function render_stage(ass, hit, state, actions, ctx, s)
    local sw = num(state.w, 1280)
    local sh = num(state.h, 720)
    local a = clamp(anim_get(state, "welcome_alpha", 1.0), 0, 1)

    local slide = clamp(anim_get(state, "drawer_slide", 0.0), 0, 1)

    -- --- proportional safe box: the bottom dock island is visible in this mode,
    --     so the card reserves dock height + margin + a crisp 18 * s gap ------
    local safe_top = safe_top_of(s)
    local dock_h = num(METRICS.dock_h, 82)
    local dock_b = num(METRICS.dock_margin_b, 18)
    local safe_bot = sh - floor((dock_b + dock_h + GAP_TOPBAR) * s)
    local safe_left, safe_right = safe_x_of(sw, slide, s)

    local avail_w = max(floor(220 * s), safe_right - safe_left)
    local avail_h = max(floor(180 * s), safe_bot - safe_top)

    local cw = floor(min(480 * s, avail_w))
    local ch = floor(min(232 * s, avail_h))
    local cr = floor(26 * s)

    local rise = (1 - a) * 18 * s
    local x = floor(safe_left + (avail_w - cw) * 0.5)
    local y = floor(safe_top + (avail_h - ch) * 0.5 + rise)
    if y < safe_top then y = safe_top end
    local y_max = safe_bot - ch
    if y_max < safe_top then y_max = safe_top end
    if y > y_max then y = y_max end

    state.slots[7] = { x = x, y = y, w = cw, h = ch, r = cr, a = a }
    glass(ass, x, y, cw, ch, cr, a, state)

    if a <= 0.004 then return 0 end

    local clip = clip_of(x, y, cw, ch)
    local count = 0

    -- gentle vertical compaction so the stage never clips on short windows
    local vy = clamp(ch / (232 * s), 0.72, 1.0)

    local st = type(state.audio_status) == "table" and state.audio_status or {}
    local src = type(st.source) == "table" and st.source or {}
    local out = type(st.output) == "table" and st.output or {}
    local path = type(st.path) == "table" and st.path or {}

    local stage_color = theme.text_secondary or "F0E8E2"
    if st.bitperfect_degraded == true then
        stage_color = theme.warning or "5CC4FF"
    elseif st.bitperfect_active == true then
        if st.bitperfect_verified == true or (st.downgrade_reason or "") == "" then
            stage_color = theme.success or ACCENT
        else
            stage_color = theme.warning or "5CC4FF"
        end
    elseif st.pending == true then
        stage_color = theme.warning or "5CC4FF"
    end

    -- --- luminous music medallion ------------------------------------------
    local med_space = clamp(floor(cw * 0.34), floor(40 * s), floor(152 * s))
    local med_r = floor(min(46 * s, med_space * 0.38) * clamp(vy, 0.78, 1.0))
    local mc_x = x + floor(med_space * 0.52)
    local mc_y = y + ch * 0.44 + floor(8 * s)
    ass:circle(mc_x, mc_y, med_r * 1.42, ACCENT, 0.07 * a)
    ass:circle(mc_x, mc_y, med_r, ACCENT, 0.20 * a)
    ass:circle(mc_x, mc_y, med_r, RIM, 0, 1, RIM, 0.30 * a)
    ass:icon(mc_x, mc_y, med_r * 0.78, "music", theme.text_primary or "FFFFFF", 0.95 * a)

    -- --- text block --------------------------------------------------------
    local tx = x + med_space
    local text_w = cw - med_space - floor(20 * s)
    if text_w < floor(24 * s) then text_w = floor(24 * s) end

    local title = state.media_title or state.title
    if type(title) ~= "string" or title == "" then title = "未知音频" end

    ass:text(tx, y + floor(44 * s * vy), title, {
        size = floor(17 * s * clamp(vy, 0.84, 1.0)), font = font_display(), color = theme.text_primary or "FFFFFF",
        alpha = 0.97 * a, align = 4, bold = true, shadow = 0.6,
        clip = clip, max_w = text_w,
    })

    local spec = stage_source_spec(state)
    local spec_fs = floor(10.2 * s)
    local spec_h = floor(22 * s)
    local spec_y = y + floor(64 * s * vy)
    local spec_w = min(text_w, floor(text_width(spec, spec_fs) + 20 * s))
    if spec_w > 0 then
        ass:round_rect(tx, spec_y, spec_w, spec_h, spec_h * 0.5, TRACK, 0.10 * a, 1, RIM, 0.16 * a, clip)
        ass:text(tx + spec_w * 0.5, spec_y + spec_h * 0.5, spec, {
            size = spec_fs, font = font_ui(), color = theme.text_secondary or "F0E8E2",
            alpha = 0.92 * a, align = 5, shadow = 0.4,
            clip = clip, max_w = max(floor(12 * s), spec_w - floor(14 * s)),
        })
    end

    -- --- two-line signal path + explicit status summary --------------------
    local dsp_line = path.dsp_text
    if type(dsp_line) ~= "string" or dsp_line == "" then dsp_line = st.dsp_text end
    if type(dsp_line) ~= "string" or dsp_line == "" then
        dsp_line = (st.bitperfect_active == true) and "Bit-Perfect · DSP 全旁路" or "无 DSP 处理"
    end
    local out_line = path.output_text
    if type(out_line) ~= "string" or out_line == "" then out_line = out.desc end
    if type(out_line) ~= "string" or out_line == "" then out_line = "输出端点未打开" end

    local p_lbl_w = floor(38 * s)
    local p_fs = floor(11 * s)
    local p1_y = y + floor(102 * s * vy)
    local p2_y = y + floor(124 * s * vy)
    ass:text(tx, p1_y, "DSP", {
        size = floor(10 * s), font = font_medium(), color = theme.text_muted or "B8A396",
        alpha = 0.82 * a, align = 4, shadow = 0.4, clip = clip, max_w = p_lbl_w - floor(4 * s),
    })
    ass:text(tx + p_lbl_w, p1_y, dsp_line, {
        size = p_fs, font = font_medium(), color = stage_color,
        alpha = 0.95 * a, align = 4, shadow = 0.45, clip = clip,
        max_w = max(floor(12 * s), text_w - p_lbl_w),
    })
    ass:text(tx, p2_y, "输出", {
        size = floor(10 * s), font = font_ui(), color = theme.text_muted or "B8A396",
        alpha = 0.82 * a, align = 4, shadow = 0.4, clip = clip, max_w = p_lbl_w - floor(4 * s),
    })
    ass:text(tx + p_lbl_w, p2_y, out_line, {
        size = p_fs, font = font_ui(), color = stage_color,
        alpha = 0.95 * a, align = 4, shadow = 0.45, clip = clip,
        max_w = max(floor(12 * s), text_w - p_lbl_w),
    })

    local status_text, status_color
    if st.bitperfect_degraded == true then
        status_text = "Bit-Perfect 不可用 · WASAPI 独占初始化失败，已回退共享"
        status_color = theme.warning or "5CC4FF"
    elseif st.pending == true then
        status_text = "WASAPI · 端点初始化中…"
        status_color = theme.warning or "5CC4FF"
    elseif st.bitperfect_active == true then
        if st.bitperfect_verified == true then
            status_text = "Bit-Perfect 已核验 · 输出规格与源一致"
            status_color = theme.success or ACCENT
        elseif type(st.downgrade_reason) == "string" and st.downgrade_reason ~= "" then
            status_text = "Bit-Perfect 未满足 · " .. st.downgrade_reason
            status_color = theme.warning or "5CC4FF"
        else
            status_text = "WASAPI 独占已建立 · 输出规格待确认"
            status_color = theme.success or ACCENT
        end
    elseif (type(state.audio) == "table" and state.audio.bitperfect == true)
        or st.bitperfect_requested == true then
        status_text = "Bit-Perfect 待机 · 仅纯音频播放时生效"
        status_color = ACCENT_SOFT
    elseif st.exclusive_active == true then
        status_text = "WASAPI EXC · 独占输出"
        status_color = ACCENT
    elseif st.exclusive_requested == true then
        status_text = "WASAPI 独占已选 · 播放时生效"
        status_color = theme.warning or "5CC4FF"
    else
        status_text = "WASAPI 共享 · 按音频设置处理"
        status_color = theme.text_muted or "B8A396"
    end

    local status_y = y + floor(148 * s * vy)
    ass:circle(tx + floor(3.5 * s), status_y, max(2, floor(2.6 * s)), status_color, 0.90 * a, 0, nil, 0, clip)
    ass:text(tx + floor(12 * s), status_y, status_text, {
        size = floor(10.4 * s), font = font_medium(), color = status_color,
        alpha = 0.94 * a, align = 4, shadow = 0.4, clip = clip,
        max_w = max(floor(12 * s), text_w - floor(12 * s)),
    })

    -- --- visualiser pill button -------------------------------------------
    local label = "启用实时频谱（showspectrum）"
    local btn_h = floor(32 * s)
    local btn_y = y + floor(174 * s * vy)
    local btn_fs = floor(11 * s)
    local lbl_w = text_width(label, btn_fs)
    local icon_sz = min(floor(13 * s), btn_h * 0.42)
    local igap = floor(7 * s)
    local btn_w = min(text_w, floor(28 * s + icon_sz + igap + lbl_w))
    local shown_lbl_w = max(0, min(lbl_w, btn_w - floor(24 * s) - icon_sz - igap))
    local g_w = icon_sz + igap + shown_lbl_w
    local gx = tx + max(0, (btn_w - g_w) * 0.5)

    ass:round_rect(tx, btn_y, btn_w, btn_h, btn_h * 0.5, ACCENT, 0.16 * a, 1, ACCENT_SOFT, 0.34 * a, clip)
    ass:icon(gx + icon_sz * 0.5, btn_y + btn_h * 0.5, icon_sz, "wave", ACCENT_SOFT, 0.95 * a)
    if shown_lbl_w > floor(8 * s) then
        ass:text(gx + icon_sz + igap + shown_lbl_w * 0.5, btn_y + btn_h * 0.5, label, {
            size = btn_fs, font = font_ui(), color = theme.text_primary or "FFFFFF",
            alpha = 0.95 * a, align = 5, shadow = 0.45,
            clip = clip, max_w = max(floor(6 * s), shown_lbl_w),
        })
    end

    add_hit(hit, "lg_welcome_audio_viz", tx, btn_y, btn_w, btn_h, {
        z = 12,
        pill = { x = tx, y = btn_y, w = btn_w, h = btn_h, r = btn_h * 0.5 },
        cursor = "hand",
        tooltip = "启用实时 FFT 频谱（lavfi showspectrum）|Ctrl+A",
        on_click = function() call_action(actions, "toggle_audio_viz") end,
    })
    count = count + 1

    return count
end

-- ---------------------------------------------------------------------------
-- Public API
-- ---------------------------------------------------------------------------

function M.mode(state)
    if type(state) ~= "table" then return nil end
    if state.idle == true and not state.has_media then return "idle" end
    if state.has_media == true and state.is_audio_only == true and not state.audio_viz then
        return "stage"
    end
    return nil
end

function M.render(ass, hit, state, actions, ctx)
    if type(state) ~= "table" then state = {} end
    if type(state.slots) ~= "table" then state.slots = {} end

    local mode = M.mode(state)
    if mode == nil then
        -- normal video playback: give Slot 7 back to whoever claims it next
        state.slots[7] = nil
        return 0
    end

    local s = scale_of(state)
    if mode == "idle" then
        return render_idle(ass, hit, state, actions, ctx, s)
    end
    return render_stage(ass, hit, state, actions, ctx, s)
end

M.draw = M.render

return M
