--[[
  views/toast.lua
  LiquidGlass-MPV — floating Liquid Glass HUD status capsule (Slot 4).

  Sits just under the top bar, spring-driven in/out, width fitted to its text
  content and an optional thin liquid progress bar (volume / brightness / seek).

  The GPU shader paints the real glass for the registered slot; this view only
  calls `ass:glass_fallback(...)` and never lays an opaque fill over the video.

  Public API
  ----------
    M.render(ass, hit, state, actions, ctx)

  Runtime: mpv Lua (Lua 5.1 / LuaJIT). No `//`, no bitwise operators, no goto.
]]

local M = {}

local floor, min, max = math.floor, math.min, math.max
local fmt = string.format

-- ---------------------------------------------------------------------------
-- Numeric helpers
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

-- ---------------------------------------------------------------------------
-- Dependencies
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
local icons = load_mod({ "core.icons", "icons" })
local occlusion = load_mod({ "core.occlusion" })

if type(theme) ~= "table" then
    theme = {
        font_title = "HYQiHeiX1-65W",
        font_editorial = "HYQiHeiX1-55W",
        font_ui = "HarmonyOS Sans SC",
        text_primary = "FFFFFF",
        text_secondary = "E5D8D0",
        text_muted = "B8A396",
        accent = "FFA84A",
        track_bg = "FFFFFF",
        glass_rim = "FFFFFF",
        metrics = { top_margin_t = 16, top_h = 42, toast_h = 44, toast_r = 22 },
    }
end

local METRICS = type(theme.metrics) == "table" and theme.metrics or {}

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

local RIM = theme.glass_rim or "FFFFFF"
local TRACK = theme.track_bg or "FFFFFF"
local ACCENT = theme.accent or "FFA84A"

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

local function text_width(str, size)
    if ass_draw and type(ass_draw.estimate_text_width) == "function" then
        local ok, w = pcall(ass_draw.estimate_text_width, str, size)
        if ok and type(w) == "number" and w == w then return w end
    end
    return #tostring(str or "") * num(size, 12) * 0.56
end

local function clip_of(x, y, w, h)
    if ass_draw and type(ass_draw.clip) == "function" then
        local ok, c = pcall(ass_draw.clip, x, y, x + w, y + h)
        if ok and type(c) == "table" then return c end
    end
    return { x1 = x, y1 = y, x2 = x + w, y2 = y + h }
end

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

local function glass(ass, x, y, w, h, r, a, state)
    if type(ass) ~= "table" then return end
    if type(ass.glass_fallback) ~= "function" then return end
    pcall(ass.glass_fallback, ass, x, y, w, h, r, a, state)
end

local function as_text(v)
    if type(v) == "string" then return v end
    if v == nil then return "" end
    return tostring(v)
end

--- Will this toast icon actually produce a glyph?
--- Unknown / empty names must never reserve layout width, otherwise the text
--- gets pushed to the right of an invisible icon and the capsule looks skewed.
local function icon_available(name, ctx)
    if type(name) ~= "string" or name == "" then return false end
    local ic = (type(ctx) == "table" and type(ctx.icons) == "table") and ctx.icons or icons
    if type(ic) == "table" and type(ic.exists) == "function" then
        local ok, res = pcall(ic.exists, name)
        if ok then return res == true end
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Public API
-- ---------------------------------------------------------------------------

function M.render(ass, hit, state, actions, ctx)
    if type(state) ~= "table" then state = {} end
    if type(state.slots) ~= "table" then state.slots = {} end

    local a = clamp(anim_get(state, "toast_alpha", 1.0), 0, 1)
    if state.menu_open or clamp(anim_get(state, "menu_alpha", 0.0), 0, 1) > 0.08 then
        state.slots[4] = nil
        return 0
    end
    if a < 0.01 then
        state.slots[4] = nil
        return 0
    end

    local toast = state.toast
    if type(toast) ~= "table" then
        state.slots[4] = nil
        return 0
    end

    local t_title = as_text(toast.title)
    local t_sub = as_text(toast.subtitle)
    local prog = toast.progress
    local has_prog = (type(prog) == "number")

    if t_title == "" and t_sub == "" and not has_prog then
        state.slots[4] = nil
        return 0
    end

    local s = scale_of(state)
    local sw = num(state.w, 1280)

    local padx = 16 * s
    local icon_size = 18 * s
    local icon_gap = 9 * s
    local fs_title = 14 * s
    local fs_sub = 13 * s
    local gap_ts = 8 * s

    -- --- icon availability (resolved BEFORE any width math) ------------------
    -- A phantom / empty icon must never reserve `icon_size + icon_gap`, or the
    -- [icon + gap + text] unit silently shifts right inside the capsule.
    local icon_name = toast.icon
    local has_icon = icon_available(icon_name, ctx)
    local icon_block = has_icon and (icon_size + icon_gap) or 0

    -- Width estimates stay in sync with `ass:text(...)`: both
    -- `ass_draw.estimate_text_width` and `Builder:text` run the *raw* font size
    -- through `effective_fs`, i.e. `theme.font_boost` is applied exactly once on
    -- each side, so the CJK advance widths are never double-boosted or
    -- under-estimated at windowed and fullscreen scales alike.
    local w_title = (t_title ~= "") and text_width(t_title, fs_title) or 0
    local w_sub = (t_sub ~= "") and text_width(t_sub, fs_sub) or 0
    local text_need = w_title
    if w_sub > 0 then
        text_need = text_need + ((w_title > 0) and gap_ts or 0) + w_sub
    end

    local tw = padx * 2 + icon_block + text_need
    if tw < 168 * s then tw = 168 * s end
    if tw > 520 * s then tw = 520 * s end

    local th = (has_prog and 54 or 44) * s
    local tr = th * 0.5

    -- --- proportional safe box ------------------------------------------------
    -- The toast is horizontally centred inside [safe_left, safe_right]; the open
    -- drawer reserves its width + a crisp 16 * s gap on the right, and the toast
    -- always sits exactly 14 * s below the topbar capsules.
    local dslide = clamp(anim_get(state, "drawer_slide", 0.0), 0, 1)
    local dw_px = floor(min(num(METRICS.drawer_w, 356) * s, sw * 0.44))
    local dm_px = floor(num(METRICS.drawer_margin, 14) * s)
    local gap_drawer = floor(16 * s)
    local gap_edge = floor(20 * s)
    local safe_left = gap_edge
    local safe_right = floor(sw - dslide * (dw_px + dm_px + gap_drawer)
        - (1 - dslide) * gap_edge)
    local safe_w = max(floor(88 * s), safe_right - safe_left)

    if tw > safe_w then tw = safe_w end
    if tw > sw - 24 * s then tw = sw - 24 * s end
    if tw < 88 * s then tw = 88 * s end

    local tx = floor(safe_left + (safe_w - tw) * 0.5)
    if tx + tw > safe_right then tx = max(safe_left, safe_right - tw) end

    local base_y = floor((num(METRICS.top_margin_t, 14)
        + num(METRICS.top_h, 42) + 14) * s)
    local ty = floor(base_y + (1 - a) * 10 * s)
    if ty < base_y then ty = base_y end

    state.slots[4] = { x = tx, y = ty, w = tw, h = th, r = tr, a = a }
    glass(ass, tx, ty, tw, th, tr, a, state)
    if occlusion and type(occlusion.fill) == "function" then
        occlusion.fill(ass, state, tx, ty, tw, th, tr, a, { exclude = 4 })
    end
    -- Pure GPU Liquid Glass (zero extra ASS dark veil) so Toast matches Topbar,
    -- Dock, Welcome and Drawer with 100% identical optical density across the slider.

    if a <= 0.004 then return 0 end

    local clip = clip_of(tx, ty, tw, th)
    local text_cy = has_prog and (ty + 21 * s) or (ty + th * 0.5)

    -- --- exact [icon + gap + text] centering --------------------------------
    -- `content_w` is the real drawn unit; it is centred inside the capsule by
    -- `start_x`, so the unit stays dead-centre at every window / fullscreen
    -- scale, with or without an icon.
    local usable_w = max(48 * s, tw - padx * 2)
    local content_w = min(usable_w, icon_block + text_need)
    local start_x = tx + (tw - content_w) * 0.5
    local content_r = start_x + content_w

    if has_icon then
        local icon_cx = start_x + icon_size * 0.5
        local icon_color = toast.icon_color
        if type(icon_color) ~= "string" or icon_color == "" then icon_color = ACCENT end
        ass:icon(icon_cx, text_cy, icon_size, icon_name, icon_color, 0.95 * a)
    end

    local text_x = start_x + icon_block
    local avail = content_r - text_x
    if avail < 24 * s then
        avail = 24 * s
        content_r = text_x + avail
    end

    local title_avail = avail
    if w_sub > 0 then
        title_avail = avail - w_sub - gap_ts
        if title_avail < 24 * s then title_avail = 24 * s end
    end

    if t_title ~= "" then
        if w_sub <= 0 then
            -- Text-only unit: anchor the midpoint of the capsule itself, so the
            -- glyphs are visually centred no matter how the width was clamped.
            -- With an icon: centre the whole [icon + gap + title] block instead.
            local title_cx = has_icon and (text_x + avail * 0.5) or (tx + tw * 0.5)
            ass:text(title_cx, text_cy, t_title, {
                size = fs_title, font = font_title(), color = theme.text_primary or "FFFFFF",
                alpha = 0.98 * a, align = 5, bold = false, shadow = 0.6,
                clip = clip, max_w = (has_icon and (avail + 4 * s) or (usable_w + 4 * s)),
            })
        else
            ass:text(text_x, text_cy, t_title, {
                size = fs_title, font = font_title(), color = theme.text_primary or "FFFFFF",
                alpha = 0.98 * a, align = 4, bold = false, shadow = 0.6,
                clip = clip, max_w = title_avail + 4 * s,
            })
        end
    end

    if t_sub ~= "" then
        local sub_x = text_x
        if t_title ~= "" then
            sub_x = text_x + min(w_title, title_avail) + gap_ts
        end
        local sub_avail = content_r - sub_x
        if sub_avail < 20 * s then sub_avail = 20 * s end
        ass:text(sub_x, text_cy, t_sub, {
            size = fs_sub, font = font_editorial(), color = theme.text_secondary or "F0E8E2",
            alpha = 0.90 * a, align = 4, shadow = 0.45,
            clip = clip, max_w = sub_avail + 4 * s,
        })
    end

    -- --- optional liquid progress bar (symmetrically centered in capsule) ---
    if has_prog then
        local p = clamp(prog, 0, 1)
        local bar_h = 4 * s
        local bar_x = tx + padx
        local bar_w = max(32 * s, tw - padx * 2)
        local bar_y = ty + th - 14 * s
        if bar_w > 0 then
            ass:round_rect(bar_x, bar_y, bar_w, bar_h, bar_h * 0.5, TRACK, 0.18 * a, 0, nil, nil, clip)
            if p > 0 then
                local fw = bar_w * p
                if fw < bar_h then fw = bar_h end
                ass:round_rect(bar_x, bar_y, fw, bar_h, bar_h * 0.5, ACCENT, 0.95 * a, 0, nil, nil, clip)
            end
        end
    end

    return 1
end

M.draw = M.render

return M
