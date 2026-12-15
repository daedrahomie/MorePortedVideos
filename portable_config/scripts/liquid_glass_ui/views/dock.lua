--[[
  views/dock.lua
  LiquidGlass-MPV - floating bottom control island.

  Slot contract (shared with views/topbar.lua and main.lua):
      state.slots[0] = dock island
      state.slots[6] = seekbar hover thumbnail / timestamp preview card

  Every glass surface registers its geometry into state.slots[]; the GPU GLSL
  shader paints the real frosted glass, refraction, Fresnel rim and shadow.
  This file therefore only calls ass:glass_fallback(...) - a no-op over the
  video area while GPU glass is active - and then draws crisp vector content
  (seek track, icons, text, translucent active chips, hairline notches) on top.

  Runtime: mpv Lua (Lua 5.1 / LuaJIT). No slashes-slash division shortcut,
  no goto, no bitwise operators.
]]

local M = {}

local floor, min, max, abs, sin = math.floor, math.min, math.max, math.abs, math.sin
local fmt = string.format

-- ---------------------------------------------------------------------------
-- Numeric helpers
-- ---------------------------------------------------------------------------

local function num(v, d)
    v = tonumber(v)
    if not v or v ~= v then return d end
    return v
end

local function clamp(v, lo, hi)
    v = num(v, lo)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

-- ---------------------------------------------------------------------------
-- Defensive module loading
-- ---------------------------------------------------------------------------

local function try_require(name)
    local ok, mod = pcall(require, name)
    if ok and type(mod) == "table" then return mod end
    return nil
end

local theme_mod = try_require("core.theme") or try_require("theme")
local ass_mod   = try_require("core.ass_draw") or try_require("ass_draw")
local icons_mod = try_require("core.icons") or try_require("icons")
local web_adapters_mod = try_require("services.web_adapters") or try_require("web_adapters")
local occlusion = try_require("core.occlusion")

local FALLBACK_THEME = {
    font_ui            = "HarmonyOS Sans SC",
    font_editorial     = "HYQiHeiX1-55W",
    font_medium        = "HarmonyOS Sans SC Medium",
    font_display       = "HarmonyOS Sans SC Medium",
    font_mono          = "Cascadia Mono",
    text_primary       = "FFFFFF",
    text_secondary     = "E5D8D0",
    text_muted         = "B8A396",
    accent             = "FFA84A",
    accent_soft        = "FFCA7A",
    accent_cyan        = "F0D85E",
    danger             = "6B6BFF",
    success            = "8AE66E",
    warning            = "5CC4FF",
    track_bg           = "FFFFFF",
    track_cache        = "FFFFFF",
    track_fill         = "FFA84A",
    divider            = "FFFFFF",
    glass_rim          = "FFFFFF",
    metrics            = {
        dock_h        = 84,
        dock_r        = 28,
        dock_margin_b = 20,
        dock_max_w    = 880,
        drawer_w      = 368,
        drawer_margin = 16,
        thumb_w       = 240,
        thumb_h       = 135,
        thumb_r       = 16,
    },
}

local function pick(th, key, default)
    local v = th and th[key]
    if type(v) == "string" and v ~= "" then return v end
    return default
end

local function metric(th, key, default)
    local m = th and th.metrics
    if type(m) == "table" then
        local v = tonumber(m[key])
        if v and v > 0 then return v end
    end
    return default
end

-- ---------------------------------------------------------------------------
-- Spring bank / action plumbing
-- ---------------------------------------------------------------------------

local function anim_get(state, name, default)
    local a = state and state.anim
    if type(a) == "table" then
        local g = a.get
        if type(g) == "function" then
            local ok, v = pcall(g, a, name)
            if ok then
                v = tonumber(v)
                if v and v == v then return v end
            end
        end
    end
    return default
end

local function anim_set(state, name, target)
    local a = state and state.anim
    if type(a) ~= "table" then return end
    local f = a.set
    if type(f) == "function" then
        pcall(f, a, name, target)
    end
end

local function act(actions, name, ...)
    if type(actions) ~= "table" then return nil end
    local fn = actions[name]
    if type(fn) ~= "function" then return nil end
    local ok, res = pcall(fn, actions, ...)
    if ok then return res end
    return nil
end

--- Last numeric argument of a wheel callback (signatures vary by caller).
local function wheel_delta(...)
    local last = nil
    local n = select("#", ...)
    for i = 1, n do
        local v = select(i, ...)
        if type(v) == "number" then last = v end
    end
    return last or 0
end

-- ---------------------------------------------------------------------------
-- Text helpers
-- ---------------------------------------------------------------------------

local function estimate(str, size)
    if ass_mod and type(ass_mod.estimate_text_width) == "function" then
        local ok, w = pcall(ass_mod.estimate_text_width, str, size)
        if ok then
            w = tonumber(w)
            if w and w == w then return w end
        end
    end
    local n = 0
    if type(str) == "string" then n = #str end
    return n * size * 0.56
end

local function truncate(ass, str, max_px, size)
    if type(str) ~= "string" then return "" end
    if not max_px or max_px <= 0 then return "..." end
    if type(ass) == "table" and type(ass.truncate) == "function" then
        local ok, out = pcall(ass.truncate, str, max_px, size)
        if ok and type(out) == "string" then return out end
    end
    if ass_mod and type(ass_mod.truncate) == "function" then
        local ok, out = pcall(ass_mod.truncate, str, max_px, size)
        if ok and type(out) == "string" then return out end
    end
    return str
end

local function fmt_time(ass, sec)
    if type(ass) == "table" and type(ass.fmt_time) == "function" then
        local ok, out = pcall(ass.fmt_time, sec)
        if ok and type(out) == "string" then return out end
    end
    if ass_mod and type(ass_mod.fmt_time) == "function" then
        local ok, out = pcall(ass_mod.fmt_time, sec)
        if ok and type(out) == "string" then return out end
    end
    sec = tonumber(sec)
    if not sec or sec ~= sec or sec < 0 then return "00:00" end
    local total = floor(sec)
    local hh = floor(total / 3600)
    local mm = floor((total % 3600) / 60)
    local ss = total % 60
    if hh > 0 then return fmt("%d:%02d:%02d", hh, mm, ss) end
    return fmt("%02d:%02d", mm, ss)
end

local function fmt_speed(v)
    local r = floor(v * 100 + 0.5) / 100
    local whole = floor(r + 0.5)
    if abs(r - whole) < 0.001 then
        return fmt("%.1f", r)
    end
    local out = fmt("%.2f", r)
    if out:sub(-1) == "0" then out = out:sub(1, -2) end
    return out
end

local SPEED_CYCLE = { 1.0, 1.25, 1.5, 2.0, 0.75 }

local function next_speed(cur)
    for i = 1, #SPEED_CYCLE do
        if abs(cur - SPEED_CYCLE[i]) < 0.02 then
            local nxt = SPEED_CYCLE[i + 1]
            if not nxt then nxt = SPEED_CYCLE[1] end
            return nxt
        end
    end
    return 1.0
end

--- Slot payload: named fields *and* positional fields, so every consumer
--- convention ({ x, y, w, h, r, a }) resolves to the same geometry.
local function slot(x, y, w, h, r, a)
    return {
        x = x, y = y, w = w, h = h, r = r, a = a,
        [1] = x, [2] = y, [3] = w, [4] = h, [5] = r, [6] = a,
    }
end

local function glass(ass, x, y, w, h, r, a, state)
    if type(ass) ~= "table" then return end
    if type(ass.glass_fallback) ~= "function" then return end
    if w <= 0 or h <= 0 or a <= 0 then return end
    ass:glass_fallback(x, y, w, h, r, a, state)
end

--- Chapter title covering `t` (nil when there is nothing useful to show).
local function chapter_at(state, t)
    local chapters = state.chapters
    if type(chapters) ~= "table" then return nil end
    local n = #chapters
    if n <= 0 then return nil end
    if n > 500 then n = 500 end

    local best, best_t = nil, nil
    for i = 1, n do
        local ch = chapters[i]
        local ct, name = nil, nil
        if type(ch) == "number" then
            ct = ch
        elseif type(ch) == "table" then
            ct = tonumber(ch.time or ch.start or ch[1])
            name = ch.title or ch.name or ch[2]
        end
        if ct and ct <= (t + 0.0005) then
            if (not best_t) or ct > best_t then
                best_t = ct
                if type(name) == "string" and name ~= "" then
                    best = name
                end
            end
        end
    end
    return best
end

local function set_speed(actions, v)
    if type(actions) ~= "table" then return end
    local f = actions.set_speed
    if type(f) == "function" then
        pcall(f, actions, v)
        return
    end
    f = actions.speed_set
    if type(f) == "function" then
        pcall(f, actions, v)
    end
end

-- Module local, survives frames: seek throttle clock + overlay bookkeeping.
local last_seek_clock = 0
local thumb_visible = false

-- ---------------------------------------------------------------------------
-- Web buffering / resolving status pill (idle slot 5)
-- ---------------------------------------------------------------------------

local function web_site_label(state)
    local lbl = state and state.web_site_label
    if type(lbl) == "string" and lbl ~= "" then return lbl end
    local site = state and state.web_site
    if web_adapters_mod and type(web_adapters_mod.site_label) == "function" then
        local ok, out = pcall(web_adapters_mod.site_label, site)
        if ok and type(out) == "string" and out ~= "" then return out end
    end
    if site == "bilibili" then return "哔哩哔哩" end
    if site == "youtube" then return "YouTube" end
    return "网页"
end

local function read_buffer_snap(state)
    local buf = nil
    if type(state.web_buffer) == "table" then buf = state.web_buffer end
    if type(state.web_buffering_data) == "table" then buf = state.web_buffering_data end

    local function pick_num(a, b, c, d)
        local v = state[a]
        if type(v) ~= "number" then v = state[b] end
        if type(v) ~= "number" then v = state[c] end
        if type(v) ~= "number" and type(buf) == "table" then v = buf[d] end
        if type(v) ~= "number" or v ~= v then return nil end
        return v
    end

    local cur = pick_num("web_buffering_cur", "web_buffer_cur", "buffer_cur", "cur")
    local target = pick_num("web_buffering_target", "web_buffer_target", "buffer_target", "target")
    local pct = pick_num("web_buffering_pct", "web_buffer_pct", "buffer_pct", "pct")
    local speed = pick_num("web_buffering_speed_bps", "web_buffering_speed", "web_buffer_speed_bps", "speed_bps")
    if not speed then
        speed = tonumber(state.buffer_speed_bps) or tonumber(state.web_buffering_rate) or 0
    end

    cur = tonumber(cur) or tonumber(state.cache_end) or 0
    target = tonumber(target) or 6.0
    if target <= 0 then target = 1.0 end
    if not pct then pct = clamp(cur / target, 0, 1) end
    return max(0, cur), target, clamp(pct, 0, 1), max(0, tonumber(speed) or 0)
end

local function fmt_rate(bps)
    bps = tonumber(bps) or 0
    if bps <= 0 then return "" end
    if bps >= 1048576 then
        return fmt("%.1f MB/s", bps / 1048576)
    end
    local kb = floor(bps / 1024 + 0.5)
    if kb < 1 then kb = 1 end
    return fmt("%d KB/s", kb)
end

--- Draw (or clear) the buffering / link-resolving glass pill on `slots[5]`.
--- Always clears slots[5] first so stale pills never leak between frames.
local function draw_buffer_pill(ass, state, th, layout)
    local slots = state.slots
    if type(slots) ~= "table" then
        slots = {}
        state.slots = slots
    end
    slots[5] = nil

    local pending = (state.web_pending == true)
    local buffering = (state.web_buffering == true)
    if not (pending or buffering) then return end
    if not (state.has_media == true or pending) then return end
    if type(ass) ~= "table" then return end

    layout = type(layout) == "table" and layout or {}
    local s = num(layout.s, 1)
    if s <= 0 then s = 1 end
    local w_win = num(layout.w_win, 1280)
    local h_win = num(layout.h_win, 720)
    if w_win <= 0 then w_win = 1280 end
    if h_win <= 0 then h_win = 720 end
    local dslide = clamp(num(layout.drawer_slide, 0), 0, 1)

    local cur, target, pct, speed = read_buffer_snap(state)
    local text
    if buffering then
        text = fmt("正在缓冲 · %.1fs / %.1fs", cur, target)
        local rate = fmt_rate(speed)
        if rate ~= "" then text = text .. " · " .. rate end
    else
        text = "正在解析" .. web_site_label(state) .. "…"
    end

    -- Horizontal safe box: mirror dock.lua's drawer-aware available width.
    local mw = metric(th, "drawer_w", 356)
    local mm = metric(th, "drawer_margin", 14)
    local dw_px = floor(min(mw * s, w_win * 0.44))
    local dm_px = floor(mm * s)
    local gap_surface = floor(18 * s)
    local edge_in = floor(20 * s)
    local avail_w = floor(w_win - dslide * (dw_px + dm_px + gap_surface) - edge_in)
    if avail_w < floor(160 * s) then
        avail_w = max(floor(160 * s), w_win * 0.35)
    end

    local fs = floor(12 * s)
    if fs < 9 then fs = 9 end
    local pad = floor(14 * s)
    if pad < 8 then pad = 8 end
    local dot_r = max(2, floor(3.2 * s))
    local gap_dot = floor(8 * s)
    if gap_dot < 4 then gap_dot = 4 end

    local est_w = estimate(text, fs)
    local bw = floor(est_w + pad * 2 + dot_r * 2 + gap_dot)
    local min_w = floor(120 * s)
    if bw < min_w then bw = min_w end
    local max_w = max(floor(96 * s), avail_w - floor(16 * s))
    if bw > max_w then bw = max_w end

    local bh = floor(38 * s)
    if bh < 24 then bh = 24 end
    local br = bh * 0.5

    local center_x
    if layout.dock_visible then
        center_x = num(layout.dock_x, 0) + num(layout.dock_w, w_win) * 0.5
    else
        center_x = avail_w * 0.5
    end
    local bx = floor(center_x - bw * 0.5)
    local min_x = floor(8 * s)
    local max_x = max(min_x, floor(avail_w - bw))
    bx = clamp(bx, min_x, max_x)

    local top_y_base = floor((metric(th, "top_margin_t", 16)
        + metric(th, "top_h", 42) + 16) * s)
    local gap = floor(14 * s)
    if gap < 8 then gap = 8 end
    local by
    if layout.dock_visible then
        by = floor(num(layout.dock_y, h_win) - gap - bh)
    else
        by = top_y_base
    end

    -- Avoid the toast capsule occupying slots[4].
    local toast = slots[4]
    if type(toast) == "table" then
        local tx = num(toast.x or toast[1], 0)
        local ty = num(toast.y or toast[2], 0)
        local tw = num(toast.w or toast[3], 0)
        local thh = num(toast.h or toast[4], 0)
        local guard = floor(8 * s)
        local h_overlap = not (bx + bw + guard <= tx or bx >= tx + tw + guard)
        local v_overlap = not (by + bh + guard <= ty or by >= ty + thh + guard)
        if h_overlap and v_overlap then
            local below = ty + thh + gap
            local dock_top = layout.dock_visible and (num(layout.dock_y, h_win) - gap) or h_win
            if below + bh <= dock_top then
                by = below
            else
                local above = ty - gap - bh
                if above >= floor(8 * s) then
                    by = above
                else
                    by = below
                end
            end
        end
    end

    local top_min = floor(8 * s)
    if layout.dock_visible then
        local max_top = max(top_min, num(layout.dock_y, h_win) - floor(4 * s) - bh)
        if by > max_top then by = max_top end
    end
    by = clamp(by, top_min, max(top_min, floor(h_win - bh - floor(8 * s))))

    local b_alpha = 1.0
    slots[5] = slot(bx, by, bw, bh, br, b_alpha)
    glass(ass, bx, by, bw, bh, br, b_alpha, state)
    if occlusion and type(occlusion.fill) == "function" then
        occlusion.fill(ass, state, bx, by, bw, bh, br, b_alpha, { exclude = 5 })
    end

    local accent = pick(th, "accent", "FFA84A")
    local c_primary = pick(th, "text_primary", "FFFFFF")
    local show_prog = buffering and pct > 0
    local cy = by + bh * 0.5 - (show_prog and floor(2 * s) or 0)

    local dot_x = bx + pad + dot_r
    local pulse = 0.55 + 0.45 * abs(sin(os.clock() * 4.2))
    ass:circle(dot_x, cy, dot_r * 1.9, accent, 0.16 * pulse * b_alpha)
    ass:circle(dot_x, cy, dot_r, accent, 0.95 * b_alpha)

    local text_x = bx + pad + dot_r * 2 + gap_dot
    local text_w_max = max(floor(20 * s), bx + bw - pad - text_x)
    local shown = truncate(ass, text, text_w_max, fs)
    ass:text(text_x, cy, shown, {
        size = fs,
        font = pick(th, "font_medium", "HarmonyOS Sans SC Medium"),
        color = c_primary,
        alpha = 0.96 * b_alpha,
        align = 4,
        bold = false,
        shadow = 0.4,
    })

    if show_prog then
        local bar_pad = floor(12 * s)
        local prog_w = max(1, bw - bar_pad * 2)
        local prog_h = max(2, floor(2.5 * s))
        local py = floor(by + bh - prog_h - floor(5 * s))
        ass:pill(bx + bar_pad, py, prog_w, prog_h, "FFFFFF", 0.14 * b_alpha)
        local fill_w = clamp(pct, 0, 1) * prog_w
        if fill_w > 0.5 then
            ass:pill(bx + bar_pad, py, fill_w, prog_h, accent, 0.94 * b_alpha)
        end
    end
end

-- ---------------------------------------------------------------------------
-- Render
-- ---------------------------------------------------------------------------

function M.render(ass, hit, state, actions, ctx)
    if type(ass) ~= "table" then
        if type(state) == "table" and type(state.slots) == "table" then
            state.slots[5] = nil
        end
        return
    end
    state = state or {}
    ctx = (type(ctx) == "table") and ctx or {}
    actions = (type(actions) == "table") and actions or {}

    local th = theme_mod
    if type(ctx.theme) == "table" then th = ctx.theme end
    if type(th) ~= "table" then th = FALLBACK_THEME end

    local icons = icons_mod
    if type(ctx.icons) == "table" then icons = ctx.icons end

    local function fallback_scale(win_w, win_h)
        local fn = nil
        if type(th) == "table" and type(th.calc_scale) == "function" then
            fn = th.calc_scale
        elseif type(theme_mod) == "table" and type(theme_mod.calc_scale) == "function" then
            fn = theme_mod.calc_scale
        end
        if fn then
            local ok, v = pcall(fn, win_w, win_h, state.dpi)
            if ok then
                v = num(v, 0)
                if v > 0 then return v end
            end
        end
        return 1
    end

    local slots = state.slots
    if type(slots) ~= "table" then
        slots = {}
        state.slots = slots
    end

    local can_hit = (type(hit) == "table" and type(hit.add) == "function")
    local function add_hit(id, x, y, w, h, opts)
        if can_hit and w > 0 and h > 0 then
            hit:add(id, x, y, w, h, opts)
        end
    end

    local thumbs = nil
    if type(ctx.thumbnails) == "table" then thumbs = ctx.thumbnails end

    local function hide_thumbs()
        if thumbs and type(thumbs.hide) == "function" then
            if not pcall(thumbs.hide) then
                pcall(thumbs.hide, thumbs)
            end
        end
        thumb_visible = false
    end

    -- --- visibility ---------------------------------------------------------
    local w0 = num(state.w, 1280)
    local h0 = num(state.h, 720)
    if w0 <= 0 then w0 = 1280 end
    if h0 <= 0 then h0 = 720 end
    local s0 = num(state.scale, 0)
    if s0 <= 0 then s0 = fallback_scale(w0, h0) end
    local dslide0 = clamp(
        anim_get(state, "drawer_slide", (state.drawer_open and 1 or 0)), 0, 1)
    if state.idle or not state.has_media then
        slots[0] = nil
        slots[6] = nil
        state.play_btn = nil
        hide_thumbs()
        draw_buffer_pill(ass, state, th, {
            s = s0, w_win = w0, h_win = h0, drawer_slide = dslide0,
            dock_visible = false,
        })
        return false
    end

    local alpha = clamp(anim_get(state, "ui_alpha", 1), 0, 1)
    if alpha <= 0.01 then
        slots[0] = nil
        slots[6] = nil
        state.play_btn = nil
        hide_thumbs()
        draw_buffer_pill(ass, state, th, {
            s = s0, w_win = w0, h_win = h0, drawer_slide = dslide0,
            dock_visible = false,
        })
        return false
    end

    local s = num(state.scale, 0)
    if s <= 0 then s = fallback_scale(w0, h0) end

    local w_win = num(state.w, 1280)
    local h_win = num(state.h, 720)
    if w_win <= 0 then w_win = 1280 end
    if h_win <= 0 then h_win = 720 end

    local mx = num(state.mx, -1)
    local my = num(state.my, -1)

    local dock_y_anim = clamp(anim_get(state, "dock_y", 1), 0, 1)
    local y_off = (1 - dock_y_anim) * (34 * s)

    local drawer_slide = clamp(
        anim_get(state, "drawer_slide", (state.drawer_open and 1 or 0)), 0, 1)

    -- Proportional perimeter gaps shared with every other floating surface:
    -- 18 * s between distinct glass surfaces, 20 * s window inset.
    local gap_surface = floor(18 * s)
    local edge_in = floor(20 * s)

    -- --- geometry -----------------------------------------------------------
    local mw = metric(th, "drawer_w", 356)
    local mm = metric(th, "drawer_margin", 14)
    local dw_px = floor(min(mw * s, w_win * 0.44))
    local dm_px = floor(mm * s)

    -- The open drawer reserves its own width + margin + a crisp 18 * s gap.
    local avail_w = floor(w_win - drawer_slide * (dw_px + dm_px + gap_surface)
        - edge_in)
    if avail_w < floor(160 * s) then
        avail_w = max(floor(160 * s), w_win * 0.35)
    end

    local dock_w = floor(min(
        metric(th, "dock_max_w", 820) * s,
        max(floor(380 * s), floor(avail_w - 40 * s))))
    local dock_w_cap = floor(avail_w - edge_in)
    if dock_w > dock_w_cap and dock_w_cap >= floor(160 * s) then
        dock_w = dock_w_cap
    end
    if dock_w < floor(160 * s) then dock_w = floor(160 * s) end

    local base_h = metric(th, "dock_h", 84)
    if state.mini_mode then base_h = 70 end
    local dock_h = floor(base_h * s)
    if dock_h < floor(40 * s) then dock_h = floor(40 * s) end

    local dock_r = floor(min(metric(th, "dock_r", 28) * s, dock_h * 0.42))
    local dock_x = floor((avail_w - dock_w) * 0.5)
    if dock_x < floor(8 * s) then dock_x = floor(8 * s) end
    local dock_y_pos = floor(h_win - dock_h - metric(th, "dock_margin_b", 20) * s + y_off)

    slots[0] = slot(dock_x, dock_y_pos, dock_w, dock_h, dock_r, alpha)
    glass(ass, dock_x, dock_y_pos, dock_w, dock_h, dock_r, alpha, state)
    if occlusion and type(occlusion.fill) == "function" then
        occlusion.fill(ass, state, dock_x, dock_y_pos, dock_w, dock_h, dock_r, alpha, { exclude = 0 })
    end

    -- Container blocker: clicking empty dock space must not reach the video.
    add_hit("dock_bg", dock_x, dock_y_pos, dock_w, dock_h, {
        z = 10,
        pill = false,
        on_click = function() end,
    })

    -- =======================================================================
    -- Row 1 - precision liquid seekbar
    -- =======================================================================

    local edge = floor(22 * s)
    local bar_x = dock_x + edge
    local bar_w = dock_w - edge * 2
    if bar_w < 16 then
        bar_x = dock_x + floor(8 * s)
        bar_w = dock_w - floor(16 * s)
    end
    if bar_w < 8 then bar_w = 8 end

    local bar_cy = dock_y_pos + floor(17 * s)
    local hit_h = floor(22 * s)
    if hit_h < 16 then hit_h = 16 end

    local dur = num(state.duration, 0)
    local pos = num(state.time_pos, 0)
    if pos < 0 then pos = 0 end
    if dur > 0 and pos > dur then pos = dur end
    local ratio = 0
    if dur > 0 then ratio = clamp(pos / dur, 0, 1) end

    local live_mode = (state.is_live == true)
    local live_static = live_mode and ((not state.seekable) or dur <= 0)

    local seek_expand = clamp(anim_get(state, "seek_expand", 0), 0, 1)
    local thumb_alpha = clamp(anim_get(state, "thumb_alpha", 0), 0, 1)

    -- --- hover bookkeeping (drives next frame's springs) --------------------
    local dragging = (state.drag_target == "seek")
    local hovering_bar = (mx >= bar_x and mx <= bar_x + bar_w
        and my >= bar_cy - hit_h * 0.5 and my <= bar_cy + hit_h * 0.5)

    if dur > 0 and not live_static and (dragging or hovering_bar) then
        local hx = clamp(mx, bar_x, bar_x + bar_w)
        local ht = clamp((hx - bar_x) / bar_w, 0, 1) * dur
        state.hover_seek = {
            active = true,
            x = hx,
            time = ht,
            chapter = chapter_at(state, ht),
        }
        anim_set(state, "thumb_alpha", 1)
        anim_set(state, "seek_expand", 1)
    else
        local hs = state.hover_seek
        if type(hs) == "table" then hs.active = false end
        anim_set(state, "thumb_alpha", 0)
        if not dragging then anim_set(state, "seek_expand", 0) end
    end

    -- --- track stack --------------------------------------------------------
    local track_h = (4 + 3 * seek_expand) * s
    if track_h < 2 then track_h = 2 end
    local track_y = bar_cy - track_h * 0.5

    ass:pill(bar_x, track_y, bar_w, track_h, pick(th, "track_bg", "FFFFFF"),
        0.18 * alpha)

    local cache_end = num(state.cache_end, 0)
    if live_static then
        -- Non-seekable live stream: a calm full-width track with a gentle pulse
        -- while playing, and no misleading seek knob.
        local pulse = 1.0
        if state.pause ~= true then
            pulse = 0.78 + 0.22 * abs(sin(os.clock() * 2.4))
        end
        ass:pill(bar_x, track_y, bar_w, track_h,
            pick(th, "track_cache", "FFFFFF"), 0.26 * alpha * pulse)
    else
        local cache_ranges = state.cache_ranges
        if dur > 0 and type(cache_ranges) == "table" and #cache_ranges > 0 then
            for i = 1, #cache_ranges do
                local cr = cache_ranges[i]
                if type(cr) == "table" then
                    local rs = tonumber(cr.start or cr[1])
                    local re = tonumber(cr["end"] or cr.finish or cr[2])
                    if rs and re and re > rs then
                        rs = clamp(rs, 0, dur)
                        re = clamp(re, 0, dur)
                        if re > rs then
                            local x0 = bar_x + (rs / dur) * bar_w
                            local w0 = ((re - rs) / dur) * bar_w
                            if w0 > 1 then
                                ass:pill(x0, track_y, w0, track_h,
                                    pick(th, "track_cache", "FFFFFF"), 0.30 * alpha)
                            end
                        end
                    end
                end
            end
        elseif dur > 0 and cache_end > 0 then
            local cw = clamp(cache_end / dur, 0, 1) * bar_w
            if cw > 1 then
                ass:pill(bar_x, track_y, cw, track_h, pick(th, "track_cache", "FFFFFF"),
                    0.30 * alpha)
            end
        end

        -- A-B loop segment + A/B markers
        local ab_a = tonumber(state.ab_a)
        local ab_b = tonumber(state.ab_b)
        local cyan = pick(th, "accent_cyan", "F0D85E")
        if dur > 0 and (ab_a or ab_b) then
            local ra = ab_a and clamp(ab_a / dur, 0, 1) or 0
            local rb = ab_b and clamp(ab_b / dur, 0, 1) or 1
            if rb > ra + 0.0005 then
                ass:pill(bar_x + ra * bar_w, track_y, (rb - ra) * bar_w, track_h,
                    cyan, 0.65 * alpha)
            end

            local marker_h = track_h + floor(4 * s)
            local marker_w = max(1, floor(2 * s))
            local marker_y = bar_cy - marker_h * 0.5
            local lab_size = floor(8 * s)
            if lab_size < 7 then lab_size = 7 end
            local lab_y = bar_cy + track_h * 0.5 + floor(2 * s)

            if ab_a then
                local ax = bar_x + ra * bar_w
                ass:round_rect(ax - marker_w * 0.5, marker_y, marker_w, marker_h,
                    marker_w * 0.5, cyan, 0.90 * alpha)
                if lab_size >= 7 then
                    ass:text(ax, lab_y, "A", {
                        size = lab_size,
                        font = pick(th, "font_medium", "HarmonyOS Sans SC Medium"),
                        color = cyan, alpha = 0.90 * alpha, align = 5, bold = false,
                        shadow = 0,
                    })
                end
            end
            if ab_b then
                local bx2 = bar_x + rb * bar_w
                ass:round_rect(bx2 - marker_w * 0.5, marker_y, marker_w, marker_h,
                    marker_w * 0.5, cyan, 0.90 * alpha)
                if lab_size >= 7 then
                    ass:text(bx2, lab_y, "B", {
                        size = lab_size,
                        font = pick(th, "font_medium", "HarmonyOS Sans SC Medium"),
                        color = cyan, alpha = 0.90 * alpha, align = 5, bold = false,
                        shadow = 0,
                    })
                end
            end
        end

        -- active progress
        if ratio > 0 then
            local pw = ratio * bar_w
            if pw > 0.5 then
                ass:pill(bar_x, track_y, pw, track_h, pick(th, "track_fill", "FFA84A"),
                    0.95 * alpha)
            end
        end

        -- chapter notches
        local chapters = state.chapters
        if dur > 0 and type(chapters) == "table" then
            local n = #chapters
            if n > 400 then n = 400 end
            local tick_w = max(1, floor(1.5 * s))
            local tick_h = track_h * 1.15
            for i = 1, n do
                local ch = chapters[i]
                local ct = nil
                if type(ch) == "number" then
                    ct = ch
                elseif type(ch) == "table" then
                    ct = tonumber(ch.time or ch.start or ch[1])
                end
                if ct then
                    local x = bar_x + clamp(ct / dur, 0, 1) * bar_w
                    if x > bar_x + 1 and x < bar_x + bar_w - 1 then
                        ass:rect(x - tick_w * 0.5, bar_cy - tick_h * 0.5,
                            tick_w, tick_h, "FFFFFF", 0.42 * alpha)
                    end
                end
            end
        end
    end

    -- knob (never shown for a non-seekable live stream)
    local accent = pick(th, "accent", "FFA84A")
    if not live_static then
        local knob_x = bar_x + ratio * bar_w
        local hs_now = state.hover_seek
        if dragging and type(hs_now) == "table" and hs_now.active then
            knob_x = clamp(num(hs_now.x, knob_x), bar_x, bar_x + bar_w)
        end
        local knob_r = (5.5 + 3.0 * seek_expand) * s
        ass:circle(knob_x, bar_cy, knob_r, "FFFFFF", 0.98 * alpha)
        ass:circle(knob_x, bar_cy, knob_r + 1.2 * s, accent, 0,
            max(1, floor(1 * s)), accent, 0.45 * alpha)
    end

    -- --- seek interaction ---------------------------------------------------
    --- `silent` suppresses toast spam while the pointer is dragging the knob.
    local function do_seek(px, force, silent)
        if live_static then return end
        if dur <= 0 then return end
        local now = os.clock()
        if not force and (now - last_seek_clock) < 0.04 then return end
        last_seek_clock = now
        local r = clamp((px - bar_x) / bar_w, 0, 1)
        if silent then
            act(actions, "seek_abs", r * dur, true)
        else
            act(actions, "seek_abs", r * dur)
        end
    end

    add_hit("dock_seek", bar_x - floor(6 * s), bar_cy - hit_h * 0.5,
        bar_w + floor(12 * s), hit_h, {
            z = 20,
            pill = false,
            tooltip = live_static and "直播流实时播放中"
                or "拖动或点击跳转到任意时间点",
            on_down = function(px)
                if live_static then return end
                state.drag_target = "seek"
                anim_set(state, "seek_expand", 1)
                anim_set(state, "thumb_alpha", 1)
                do_seek(num(px, bar_x), true)
            end,
            on_drag = function(px)
                if live_static then return end
                state.drag_target = "seek"
                anim_set(state, "seek_expand", 1)
                anim_set(state, "thumb_alpha", 1)
                do_seek(num(px, bar_x), false, true)
            end,
            on_up = function(px)
                if live_static then return end
                do_seek(num(px, bar_x), true)
                state.drag_target = nil
            end,
        })

    -- =======================================================================
    -- Row 2 - balanced three zone control row
    -- =======================================================================

    local cy = dock_y_pos + dock_h - floor(28 * s)
    local left_x = dock_x + edge
    local tsize = floor(12 * s)
    if tsize < 9 then tsize = 9 end
    local font_disp = pick(th, "font_medium", "HarmonyOS Sans SC Medium")
    local font_ui = pick(th, "font_editorial", "HYQiHeiX1-55W")
    local c_primary = pick(th, "text_primary", "FFFFFF")
    local c_second = pick(th, "text_secondary", "E5D8D0")

    -- --- left zone: timestamp -----------------------------------------------
    local time_w
    if live_mode then
        local live_col = pick(th, "live", "FF5A52")
        local dot_r = max(2, floor(3 * s))
        local dot_cx = left_x + dot_r
        local pulse = 0.55 + 0.45 * abs(sin(os.clock() * 3.2))
        ass:circle(dot_cx, cy, dot_r * 1.8, live_col, 0.16 * pulse * alpha)
        ass:circle(dot_cx, cy, dot_r, live_col, pulse * alpha)

        local lx_txt = left_x + dot_r * 2 + floor(6 * s)
        local live_lbl = "LIVE"
        local w_live = estimate(live_lbl, tsize)
        ass:text(lx_txt, cy, live_lbl, {
            size = tsize, font = font_disp, color = live_col,
            alpha = 0.98 * alpha, align = 4, bold = true, shadow = 0.5,
        })
        time_w = dot_r * 2 + floor(6 * s) + w_live
        if pos > 0 then
            local sep_lbl = " · " .. fmt_time(ass, pos)
            local w_sep2 = estimate(sep_lbl, tsize)
            ass:text(lx_txt + w_live, cy, sep_lbl, {
                size = tsize, font = font_disp, color = c_second,
                alpha = 0.82 * alpha, align = 4, bold = false, shadow = 0.4,
            })
            time_w = time_w + w_sep2
        end
    else
        local cur_lbl = fmt_time(ass, pos)
        local tot_lbl = fmt_time(ass, dur)
        local w_cur = estimate(cur_lbl, tsize)
        local w_sep = estimate(" / ", tsize)
        local w_tot = estimate(tot_lbl, tsize)

        ass:text(left_x, cy, cur_lbl, {
            size = tsize, font = font_disp, color = c_primary,
            alpha = 0.98 * alpha, align = 4, bold = true, shadow = 0.5,
        })
        ass:text(left_x + w_cur, cy, " / ", {
            size = tsize, font = font_disp, color = c_second,
            alpha = 0.55 * alpha, align = 4, bold = false, shadow = 0.4,
        })
        ass:text(left_x + w_cur + w_sep, cy, tot_lbl, {
            size = tsize, font = font_disp, color = c_second,
            alpha = 0.80 * alpha, align = 4, bold = false, shadow = 0.4,
        })

        time_w = w_cur + w_sep + w_tot
    end

    -- --- left zone: expandable volume capsule -------------------------------
    local vol = clamp(num(state.volume, 100), 0, 150)
    local muted = (state.mute and true or false)
    local vol_icon = "vol_high"
    if muted or vol <= 0.5 then
        vol_icon = "vol_mute"
    elseif vol < 34 then
        vol_icon = "vol_low"
    elseif vol < 70 then
        vol_icon = "vol_mid"
    end

    local vol_expand = clamp(anim_get(state, "vol_expand", 0), 0, 1)
    local vol_btn = floor(24 * s)
    if vol_btn < 14 then vol_btn = 14 end
    local vol_icon_size = floor(16 * s)
    if vol_icon_size < 9 then vol_icon_size = 9 end
    local pct_w = floor(34 * s)
    local vx = left_x + time_w + floor(16 * s)

    local cxz = dock_x + dock_w * 0.5
    local hero_r = floor((state.mini_mode and 18 or 21) * s)
    if hero_r < 10 then hero_r = 10 end
    local show_rewind = (dock_w >= floor(520 * s))
    local show_prev = (num(state.playlist_count, 0) > 1) or (dock_w >= floor(620 * s))
    local d1 = floor(34 * s)
    local d2 = floor(66 * s)
    local d_outer = show_rewind and d2 or d1

    local center_left = cxz - ((show_prev and d_outer or (show_rewind and d1 or hero_r)) + floor(16 * s))
    local volume_room = center_left - vx

    local slider_full = floor(76 * s)
    if dock_w < floor(620 * s) then slider_full = floor(48 * s) end
    local slider_budget = volume_room - vol_btn - floor(6 * s) - floor(8 * s) - pct_w
    if slider_full > slider_budget then slider_full = floor(slider_budget) end
    if slider_full < floor(20 * s) then slider_full = 0 end

    local vol_slider_w = floor(slider_full * vol_expand)
    local vol_zone_w = vol_btn
    if slider_full > 0 then
        vol_zone_w = vol_btn + floor(6 * s) + slider_full + floor(8 * s) + pct_w
    end
    local vol_hover = (mx >= vx - 2 * s and mx <= vx + vol_zone_w
        and my >= cy - floor(14 * s) and my <= cy + floor(14 * s))
    local dragging_vol = (state.drag_target == "volume")

    if vol_hover or dragging_vol then
        anim_set(state, "vol_expand", 1)
    else
        anim_set(state, "vol_expand", 0)
    end

    if vol_hover or vol_expand > 0.02 then
        ass:round_rect(vx, cy - vol_btn * 0.5, vol_btn, vol_btn, vol_btn * 0.5,
            "FFFFFF", (vol_hover and 0.14 or 0.07) * alpha)
    end

    ass:icon(vx + vol_btn * 0.5, cy, vol_icon_size, vol_icon,
        pick(th, "text_primary", "FFFFFF"),
        (vol_hover and 1.0 or 0.88) * alpha, icons)

    add_hit("dock_volume", vx, cy - vol_btn * 0.5, vol_btn, vol_btn, {
        z = 30,
        pill = true,
        tooltip = muted and "取消静音|M" or "静音切换（滚轮调节）|M",
        on_click = function()
            act(actions, "toggle_mute")
        end,
        on_wheel = function(...)
            local d = wheel_delta(...)
            if d == 0 then return end
            local nv = clamp(vol + (d > 0 and 5 or -5), 0, 150)
            act(actions, "set_volume", nv)
        end,
    })

    local sx = vx + vol_btn + floor(6 * s)
    if slider_full > 0 and vol_slider_w > 2 then
        local vt_h = floor(4 * s)
        if vt_h < 2 then vt_h = 2 end
        ass:pill(sx, cy - vt_h * 0.5, vol_slider_w, vt_h,
            pick(th, "track_bg", "FFFFFF"), 0.16 * alpha)

        local vr = clamp(vol / 150, 0, 1)
        local fill_w = vol_slider_w * vr
        if fill_w > 0.5 then
            ass:pill(sx, cy - vt_h * 0.5, fill_w, vt_h, accent, 0.90 * alpha)
        end
        ass:circle(sx + fill_w, cy, (2.6 + 1.4 * vol_expand) * s,
            "FFFFFF", 0.96 * alpha)
    end

    if slider_full > 0 and vol_expand > 0.55 then
        local pct_a = clamp((vol_expand - 0.55) / 0.45, 0, 1)
        local px2 = sx + vol_slider_w + floor(8 * s)
        ass:text(px2, cy, fmt("%d%%", floor(vol + 0.5)), {
            size = floor(10 * s), font = font_disp, color = c_second,
            alpha = 0.85 * pct_a * alpha, align = 4, bold = false, shadow = 0,
        })
    end

    --- `silent` suppresses toast spam while the volume knob is being dragged.
    local function set_volume_from(px, silent)
        if slider_full <= 0 then return end
        local r = clamp((px - sx) / slider_full, 0, 1)
        if silent then
            act(actions, "set_volume", r * 150, true)
        else
            act(actions, "set_volume", r * 150)
        end
    end

    if slider_full > 0 and vol_expand > 0.35 then
        add_hit("dock_vol_slider", sx - floor(4 * s), cy - floor(12 * s),
            slider_full + floor(8 * s), floor(24 * s), {
                z = 34,
                pill = false,
                tooltip = "拖动自由调节音量",
                on_down = function(px)
                    state.drag_target = "volume"
                    set_volume_from(num(px, sx))
                end,
                on_drag = function(px)
                    state.drag_target = "volume"
                    set_volume_from(num(px, sx), true)
                end,
                on_up = function(px)
                    set_volume_from(num(px, sx))
                    state.drag_target = nil
                end,
            })
    end

    -- --- shared small icon button helper ------------------------------------
    local function draw_icon_btn(id, ccx, ccy, box, icon, opts)
        opts = opts or {}
        local half = box * 0.5
        local hov = (mx >= ccx - half and mx <= ccx + half
            and my >= ccy - half and my <= ccy + half)

        local chip_a = 0
        if opts.acc then
            chip_a = 0.18
        elseif hov then
            chip_a = 0.13
        end
        if chip_a > 0 then
            local chip_col = "FFFFFF"
            if opts.acc then chip_col = accent end
            ass:round_rect(ccx - half, ccy - half, box, box, half,
                chip_col, chip_a * alpha)
        end

        local icol = c_primary
        local ia = 0.88
        if opts.acc then
            icol = accent
            ia = 1.0
        elseif hov then
            ia = 1.0
        end

        ass:icon(ccx, ccy, floor(box * 0.62), icon, icol, ia * alpha, icons)
        add_hit(id, ccx - half, ccy - half, box, box, {
            z = opts.z or 30,
            pill = true,
            tooltip = opts.tip,
            data = opts.data,
            on_click = opts.on_click,
            on_wheel = opts.on_wheel,
        })
    end

    -- --- center zone --------------------------------------------------------
    local hero_hover = false
    do
        local hdx = mx - cxz
        local hdy = my - cy
        hero_hover = (hdx * hdx + hdy * hdy) <= (hero_r * hero_r)
    end

    local center_box = floor(26 * s)
    if center_box < 16 then center_box = 16 end

    if show_prev then
        draw_icon_btn("dock_prev", cxz - d_outer, cy, center_box, "prev", {
            tip = "上一项|PgUp",
            on_click = function()
                act(actions, "playlist_prev")
            end,
        })
    end
    if show_rewind then
        draw_icon_btn("dock_rewind", cxz - d1, cy, center_box, "rewind", {
            tip = "快退 10 秒|←",
            on_click = function()
                act(actions, "seek", -10)
            end,
        })
    end

    -- hero play / pause — sculpted 3D Liquid Glass convex lens button (GPU shader pb_*)
    do
        local pb_hov = clamp(anim_get(state, "pb_hov", hero_hover and 1 or 0), 0, 1)
        local pb_press = clamp(anim_get(state, "pb_press", 0), 0, 1)
        local gpu_glass = (state.gpu_glass_active ~= false)

        -- Expose normalized lens descriptor for GPU shader + shader_bridge
        state.play_btn = {
            x = cxz,
            y = cy,
            r = hero_r,
            a = alpha,
            hov = pb_hov,
            press = pb_press,
        }

        if not gpu_glass then
            -- Translucent fallback sculpted glass lens when GPU shader is unavailable
            local bg_col = pick(th, "glass_fallback_bg", "1C1410")
            ass:circle(cxz + 1 * s, cy + 2.5 * s, hero_r + 1.5 * s, "000000", 0.34 * alpha)
            ass:circle(cxz, cy, hero_r, bg_col, 0.56 * alpha,
                max(1, floor(1.2 * s)), "FFFFFF", (0.34 + 0.14 * pb_hov) * alpha)
            ass:circle(cxz, cy - 1.5 * s, hero_r * 0.84, "FFFFFF", (0.07 + 0.04 * pb_hov) * alpha)
        end

        local hero_icon, hero_tip
        local icon_dx = 0
        if state.eof_reached == true and state.pause == true then
            hero_icon = "refresh"
            hero_tip = "重新播放（从头开始）|Space"
        elseif state.pause then
            hero_icon = "play"
            hero_tip = "继续播放|Space"
            icon_dx = 1.2 * s
        else
            hero_icon = "pause"
            hero_tip = "暂停|Space"
        end

        local icon_scale = 1.0 + 0.04 * pb_hov - 0.08 * pb_press
        local icon_sz = floor(hero_r * 0.84 * icon_scale)
        local icon_a = (0.96 + 0.04 * pb_hov) * alpha
        -- Crisp optical shadow + bright white glyph floating over the glass dome
        ass:icon(cxz + icon_dx, cy + 0.8 * s, icon_sz, hero_icon,
            "000000", 0.28 * icon_a, icons)
        ass:icon(cxz + icon_dx, cy, icon_sz, hero_icon,
            "FFFFFF", icon_a, icons)

        add_hit("dock_play", cxz - hero_r, cy - hero_r, hero_r * 2, hero_r * 2, {
            z = 34,
            pill = false,
            tooltip = hero_tip,
            on_click = function()
                act(actions, "toggle_pause")
            end,
        })
    end

    if show_rewind then
        draw_icon_btn("dock_forward", cxz + d1, cy, center_box, "forward", {
            tip = "快进 10 秒|→",
            on_click = function()
                act(actions, "seek", 10)
            end,
        })
    end
    draw_icon_btn("dock_next", cxz + d_outer, cy, center_box, "next", {
        tip = "下一项|PgDn",
        on_click = function()
            act(actions, "playlist_next")
        end,
    })

    -- --- right zone ---------------------------------------------------------
    local sp = num(state.speed, 1)
    if sp <= 0 then sp = 1 end
    local sp_label = fmt_speed(sp) .. "x"
    local sp_size = floor(11 * s)
    if sp_size < 8 then sp_size = 8 end
    local sp_w = floor(estimate(sp_label, sp_size) + floor(14 * s))
    local sp_acc = (abs(sp - 1.0) > 0.02)

    local subs_active = (state.sub_visible and true or false)
    if subs_active and type(state.sub_tracks) == "table" then
        subs_active = (#state.sub_tracks > 0)
    end
    local ab_active = ((state.ab_a ~= nil) or (state.ab_b ~= nil))

    local ritems = {}
    ritems[#ritems + 1] = { id = "dock_speed", kind = "speed" }
    ritems[#ritems + 1] = {
        id = "dock_subs", kind = "icon", icon = "subtitles",
        acc = subs_active, tab = "tracks", tip = "字幕开/关|F7",
    }
    if dock_w >= floor(680 * s) and state.is_live ~= true then
        ritems[#ritems + 1] = {
            id = "dock_ab", kind = "icon", icon = "ab_loop", acc = ab_active,
            tip = state.ab_a and "A-B 区间循环（点击设置或清除）|L"
                or "设置 A-B 区间循环|L",
            on_click = function()
                act(actions, "toggle_ab_loop")
            end,
        }
    end
    if dock_w >= floor(740 * s) then
        ritems[#ritems + 1] = {
            id = "dock_cam", kind = "icon", icon = "camera",
            tip = "截取当前视频画面|S",
            on_click = function()
                act(actions, "screenshot", "video")
            end,
        }
    end
    -- 网页直连适配按钮：仅当当前媒体被识别为 bilibili / YouTube 时出现
    local wcaps = state.web_caps
    if wcaps and dock_w >= floor(700 * s) then
        local function web_call(name)
            local fn = ctx and ctx[name]
            if type(fn) == "function" then
                pcall(fn)
            end
        end
        if wcaps.danmaku then
            ritems[#ritems + 1] = {
                id = "dock_dm", kind = "icon", icon = "danmaku",
                acc = (state.danmaku_on == true),
                tip = state.danmaku_on and "关闭弹幕|D" or "开启原生弹幕|D",
                on_click = function() web_call("danmaku_toggle") end,
            }
            ritems[#ritems + 1] = {
                id = "dock_dm_set", kind = "icon", icon = "danmaku_settings",
                tip = "弹幕设置（字号/透明度/速度/密度）",
                on_click = function() web_call("danmaku_settings") end,
            }
        end
        if wcaps.chapters and state.is_live ~= true then
            ritems[#ritems + 1] = {
                id = "dock_chapters", kind = "icon", icon = "chapters",
                tip = "章节选择",
                on_click = function() web_call("web_chapters_menu") end,
            }
        end
        if wcaps.quality then
            ritems[#ritems + 1] = {
                id = "dock_quality", kind = "icon", icon = "quality",
                tip = "清晰度",
                on_click = function() web_call("web_quality_menu") end,
            }
        end
        if wcaps.login then
            local login_tip = "登录哔哩哔哩（扫码 / 解锁 1080P+ / 4K）"
            if state.bili_logged_in then
                local who = (state.bili_uname and state.bili_uname ~= "") and ("：" .. tostring(state.bili_uname)) or "已登录"
                login_tip = "哔哩哔哩" .. who .. "（点击管理 / 退出）"
            end
            ritems[#ritems + 1] = {
                id = "dock_weblogin", kind = "icon", icon = "account",
                acc = (state.bili_logged_in == true),
                tip = login_tip,
                on_click = function() web_call("bili_account_menu") end,
            }
        end
        if wcaps.cc then
            ritems[#ritems + 1] = {
                id = "dock_cc", kind = "icon", icon = "cc",
                acc = (state.web_cc_active == true),
                tip = state.web_cc_label
                    and ("CC 字幕：" .. tostring(state.web_cc_label) .. "|Shift+C")
                    or "CC 字幕（网站字幕）|Shift+C",
                on_click = function() web_call("web_cc_menu") end,
            }
        end
    end

    ritems[#ritems + 1] = {
        id = "dock_playlist", kind = "icon", icon = "playlist",
        acc = (state.drawer_open and true or false),
        tip = "展开/收起右侧液态玻璃面板|Tab",
        on_click = function()
            if type(ctx.toggle_drawer) == "function" then
                pcall(ctx.toggle_drawer, nil)
            end
        end,
    }
    ritems[#ritems + 1] = {
        id = "dock_fullscreen", kind = "icon",
        icon = (state.fullscreen and "fullscreen_exit" or "fullscreen"),
        tip = state.fullscreen and "退出全屏|F" or "全屏播放|F",
        on_click = function()
            act(actions, "toggle_fullscreen")
        end,
    }

    -- fixed cadence for every right zone button: right aligned, left growing
    ritems[1].w = ritems[1].w or sp_w
    for i = 2, #ritems do
        ritems[i].w = center_box
    end

    local gap_r = floor((#ritems >= 9 and 3 or 6) * s)
    local rb_edge = dock_x + dock_w - edge
    local center_right = cxz + d_outer + floor(center_box * 0.5 + 10 * s)

    local function right_total()
        local t = 0
        for i = 1, #ritems do
            t = t + ritems[i].w
            if i > 1 then t = t + gap_r end
        end
        return t
    end

    local function drop_id(id)
        for i = #ritems, 1, -1 do
            if ritems[i].id == id then
                table.remove(ritems, i)
                return true
            end
        end
        return false
    end

    local guard = 0
    while right_total() > (rb_edge - center_right) and guard < 12 do
        guard = guard + 1
        if drop_id("dock_ab") then
            -- dropped A-B loop first so web controls remain visible
        elseif drop_id("dock_cam") then
            -- dropped screenshot
        elseif drop_id("dock_dm_set") then
            -- dropped danmaku settings
        elseif drop_id("dock_chapters") then
            -- dropped web chapters
        elseif drop_id("dock_weblogin") then
            -- dropped web login
        elseif drop_id("dock_cc") then
            -- dropped web CC
        elseif drop_id("dock_quality") then
            -- dropped web quality
        elseif drop_id("dock_dm") then
            -- dropped danmaku toggle
        elseif drop_id("dock_subs") then
            -- dropped tracks
        else
            break
        end
    end

    local rxx = rb_edge - right_total()
    for i = 1, #ritems do
        local it = ritems[i]
        if it.kind == "speed" then
            local hov = (mx >= rxx and mx <= rxx + it.w
                and my >= cy - floor(13 * s) and my <= cy + floor(13 * s))
            local pill_h = floor(20 * s)
            if pill_h < 14 then pill_h = 14 end
            local pill_a = 0.12
            local pill_col = "FFFFFF"
            if sp_acc then
                pill_a = 0.20
                pill_col = accent
            elseif hov then
                pill_a = 0.18
            end
            ass:pill(rxx, cy - pill_h * 0.5, it.w, pill_h, pill_col, pill_a * alpha)
            ass:text(rxx + it.w * 0.5, cy, sp_label, {
                size = sp_size, font = font_disp,
                color = sp_acc and accent or c_primary,
                alpha = (sp_acc and 1.0 or 0.88) * alpha,
                align = 5, bold = sp_acc, shadow = 0,
            })
            add_hit("dock_speed", rxx, cy - pill_h * 0.5, it.w, pill_h, {
                z = 30,
                pill = true,
                tooltip = "切换播放倍速（滚轮微调）|[ / ]",
                data = { alt_tab = "tools" },
                on_click = function()
                    set_speed(actions, next_speed(sp))
                end,
                on_wheel = function(...)
                    local d = wheel_delta(...)
                    if d == 0 then return end
                    local nv = sp + (d > 0 and 0.1 or -0.1)
                    nv = floor(nv * 100 + 0.5) / 100
                    nv = clamp(nv, 0.1, 4.0)
                    set_speed(actions, nv)
                end,
            })
        else
            local tab = it.tab
            draw_icon_btn(it.id, rxx + it.w * 0.5, cy, it.w, it.icon, {
                acc = it.acc,
                tip = it.tip,
                data = tab and { drawer_tab = tab } or nil,
                on_click = it.on_click or function()
                    if tab and type(ctx.toggle_drawer) == "function" then
                        pcall(ctx.toggle_drawer, tab)
                    end
                end,
            })
        end
        rxx = rxx + it.w + gap_r
    end

    -- =======================================================================
    -- Seekbar preview card (slot 6)
    -- =======================================================================

    local hs = state.hover_seek
    local hover_active = (type(hs) == "table" and hs.active and hs.active == true)
    local card_a = thumb_alpha * alpha

    if hover_active and dur > 0 and card_a > 0.02 then
        local hov_t = num(hs.time, 0)
        local hov_x = num(hs.x, bar_x)
        local chap = hs.chapter

        local pad = floor(8 * s)
        if pad < 4 then pad = 4 end
        local cap_h = floor(26 * s)
        if cap_h < 16 then cap_h = 16 end
        local psize = floor(10 * s)
        if psize < 8 then psize = 8 end

        -- --- proportional safe box for the hover preview card -----------------
        -- Never above the topbar capsules, never inside the open drawer, and
        -- always a crisp 14 * s clear of the dock island below.
        local safe_top = floor((metric(th, "top_margin_t", 14)
            + metric(th, "top_h", 42) + gap_surface) * s)
        local safe_left = edge_in
        local safe_right = floor(w_win
            - drawer_slide * (dw_px + dm_px + gap_surface)
            - (1 - drawer_slide) * edge_in)
        local card_gap = floor(14 * s)
        local v_budget = max(0, floor(dock_y_pos - card_gap - safe_top))
        local h_budget = max(floor(80 * s), safe_right - safe_left)

        local want_image = (not state.is_audio_only) and (thumbs ~= nil)
        local fit_tw, fit_thh = 0, 0

        if want_image then
            local tw = floor(metric(th, "thumb_w", 240) * s)
            local thh = floor(metric(th, "thumb_h", 135) * s)
            if tw < 16 then tw = 16 end
            if thh < 9 then thh = 9 end

            -- horizontal fit: the card must stay inside [safe_left, safe_right]
            local card_w = tw + pad * 2
            if card_w > h_budget then
                card_w = h_budget
                tw = card_w - pad * 2
            end

            -- vertical fit: shrink the preview image, keep the dock gap exact
            local card_h = thh + pad + cap_h
            if card_h > v_budget then
                thh = v_budget - pad - cap_h
                card_h = thh + pad + cap_h
            end

            if tw < floor(80 * s) or thh < floor(40 * s) or card_h > v_budget then
                want_image = false
            else
                -- even integers keep the BGRA overlay scaling crisp
                if tw % 2 ~= 0 then tw = tw - 1 end
                if thh % 2 ~= 0 then thh = thh - 1 end
                fit_tw, fit_thh = tw, thh
            end
        end

        if want_image then
            local tw, thh = fit_tw, fit_thh
            local card_w = tw + pad * 2
            local card_h = thh + pad + cap_h
            local card_r = floor(metric(th, "thumb_r", 15) * s)

            local card_x = clamp(hov_x - card_w * 0.5, safe_left,
                max(safe_left, safe_right - card_w))
            local card_y = floor(dock_y_pos - card_gap - card_h)
            if card_y < safe_top then card_y = safe_top end

            slots[6] = slot(card_x, card_y, card_w, card_h, card_r, card_a)
            glass(ass, card_x, card_y, card_w, card_h, card_r, card_a, state)
            if occlusion and type(occlusion.fill) == "function" then
                occlusion.fill(ass, state, card_x, card_y, card_w, card_h, card_r, card_a, { exclude = 6 })
            end

            -- caption strip
            local cap_cy = card_y + pad + thh + cap_h * 0.5
            ass:text(card_x + pad, cap_cy, fmt_time(ass, hov_t), {
                size = psize, font = font_disp, color = c_primary,
                alpha = 0.96 * card_a, align = 4, bold = true, shadow = 0.4,
            })

            if type(chap) == "string" and chap ~= "" then
                local cw = card_w - pad * 2 - estimate(fmt_time(ass, hov_t), psize)
                    - floor(10 * s)
                if cw > floor(20 * s) then
                    ass:text(card_x + card_w - pad, cap_cy,
                        truncate(ass, chap, cw, psize), {
                            size = psize, font = font_ui, color = c_second,
                            alpha = 0.78 * card_a, align = 6, bold = false,
                            shadow = 0,
                        })
                end
            end

            if thumb_alpha > 0.55 and type(thumbs.request) == "function" then
                local ok = pcall(thumbs.request, state.path, hov_t, tw, thh,
                    card_x + pad, card_y + pad, dur)
                if not ok then
                    pcall(thumbs.request, thumbs, state.path, hov_t, tw, thh,
                        card_x + pad, card_y + pad, dur)
                end
                thumb_visible = true
            end
        else
            -- compact timestamp + chapter glass pill (audio-only / no service)
            local label = fmt_time(ass, hov_t)
            local lw = estimate(label, psize)
            local cw = 0
            if type(chap) == "string" and chap ~= "" then
                cw = estimate(chap, psize)
            end
            local ppad = floor(10 * s)
            local pill_w = floor(lw + ppad * 2 + (cw > 0 and (floor(8 * s) + cw) or 0))
            local pill_h = floor(34 * s)
            if pill_h < 20 then pill_h = 20 end

            if pill_w > h_budget and h_budget > floor(60 * s) then
                pill_w = h_budget
                cw = 0
            end
            if pill_w < floor(60 * s) then pill_w = floor(60 * s) end

            if pill_h > v_budget then
                -- no proportional room above the dock: skip instead of colliding
                slots[6] = nil
            else
                local px = clamp(hov_x - pill_w * 0.5, safe_left,
                    max(safe_left, safe_right - pill_w))
                local py = floor(dock_y_pos - card_gap - pill_h)
                if py < safe_top then py = safe_top end

                slots[6] = slot(px, py, pill_w, pill_h, pill_h * 0.5, card_a)
                glass(ass, px, py, pill_w, pill_h, pill_h * 0.5, card_a, state)
                if occlusion and type(occlusion.fill) == "function" then
                    occlusion.fill(ass, state, px, py, pill_w, pill_h, pill_h * 0.5, card_a, { exclude = 6 })
                end

                ass:text(px + ppad, py + pill_h * 0.5, label, {
                    size = psize, font = font_disp, color = c_primary,
                    alpha = 0.96 * card_a, align = 4, bold = true, shadow = 0,
                })
                if cw > 0 then
                    local room = pill_w - ppad * 2 - lw - floor(8 * s)
                    if room > floor(16 * s) then
                        ass:text(px + ppad + lw + floor(8 * s), py + pill_h * 0.5,
                            truncate(ass, chap, room, psize), {
                                size = psize, font = font_ui, color = c_second,
                                alpha = 0.72 * card_a, align = 4, bold = false,
                                shadow = 0,
                            })
                    end
                end
            end

            hide_thumbs()
        end
    else
        slots[6] = nil
        if thumb_visible then
            hide_thumbs()
            thumb_visible = false
        end
    end

    -- Buffering / resolving pill on idle slot 5 (always clears stale slot first).
    draw_buffer_pill(ass, state, th, {
        s = s, w_win = w_win, h_win = h_win, drawer_slide = drawer_slide,
        dock_visible = true, dock_x = dock_x, dock_w = dock_w,
        dock_y = dock_y_pos, dock_h = dock_h,
    })

    return true
end

return M
