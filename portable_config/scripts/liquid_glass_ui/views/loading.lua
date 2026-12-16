--[[
  views/loading.lua
  LiquidGlass-MPV — Apple Liquid Glass / visionOS startup loading screen.

  Pure ASS vector rendering:
    * NEVER touches the GPU glass slot table (zero shader cache flush)
    * single font family only: HarmonyOS Sans SC, regular weight
    * full-screen midnight canvas keeps the ASS bounding box rock steady
      (0,0,sw,sh) so the overlay texture size never rebuilds between frames
    * full opacity response: every primitive's alpha is multiplied by
      `state.startup_loading_alpha`; alpha <= 0.005 emits nothing at all so
      the cross-layer fade on ov_menu (z=3) stays perfectly smooth

  Visual stack (back to front):
    1. deep midnight canvas (#080B0E)
    2. two slow breathing aurora glows (top-left ice cyan / bottom-right deep
       ocean blue), each built from layered low-alpha concentric discs
    3. centered liquid-glass loading badge (cy = sh * 0.46):
         soft outer halo -> translucent glass body -> 1px scaled rim ->
         top specular arc -> 12-segment rotating comet trail ->
         gently breathing rounded play glyph
    4. "MorePortedVideos" wordmark
    5. glass capsule progress bar + luminous front dot + sweeping shimmer
    6. single-line status label
    7. full-screen silent click blocker `lg_startup_blocker` (z = 350) while
       alpha > 0.5, so clicks never leak to not-yet-ready UI underneath

  Public API
  ----------
    M.render(ass, hit, state, actions, ctx)
    M.draw(...)                    -- alias of M.render
    M.reset()                      -- drop internal caches

  Runtime: mpv Lua (Lua 5.1 / LuaJIT). No `//`, no bitwise ops, no goto.
]]

local M = {}

local floor, min, max, sqrt = math.floor, math.min, math.max, math.sqrt
local cos, sin, pi = math.cos, math.sin, math.pi
local fmt, concat = string.format, table.concat

-- ---------------------------------------------------------------------------
-- Small numeric helpers
-- ---------------------------------------------------------------------------

local function num(v, default)
    v = tonumber(v)
    if not v or v ~= v then return default end
    return v
end

local function clamp(v, lo, hi)
    v = tonumber(v)
    if not v or v ~= v then return lo end
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function f2(v)
    v = tonumber(v) or 0
    if v ~= v or v == math.huge or v == -math.huge then v = 0 end
    local s = fmt("%.2f", v)
    if s == "-0.00" then return "0.00" end
    return s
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
if type(theme) ~= "table" then theme = {} end
local ass_draw = load_mod({ "core.ass_draw", "ass_draw" })

local function fallback_alpha_hex(a01)
    local a = clamp(a01, 0, 1)
    return fmt("%02X", floor((1 - a) * 255 + 0.5))
end

local alpha_hex
if ass_draw and type(ass_draw.alpha_hex) == "function" then
    alpha_hex = ass_draw.alpha_hex
else
    alpha_hex = fallback_alpha_hex
end

local function clip_tbl(x1, y1, x2, y2)
    if ass_draw and type(ass_draw.clip) == "function" then
        local ok, c = pcall(ass_draw.clip, x1, y1, x2, y2)
        if ok and type(c) == "table" then return c end
    end
    return { x1 = x1, y1 = y1, x2 = x2, y2 = y2 }
end

-- ---------------------------------------------------------------------------
-- Palette & typography
-- ---------------------------------------------------------------------------

local BG_MIDNIGHT = "0E0B08"   -- #080B0E (ASS BGR)
local COLOR_RIM   = (type(theme.glass_rim) == "string" and theme.glass_rim) or "FFFFFF"
local COLOR_ACCENT = (type(theme.accent) == "string" and theme.accent) or "FFA84A"
local COLOR_CYAN   = (type(theme.accent_cyan) == "string" and theme.accent_cyan) or "F0D85E"
local COLOR_DEEP   = "F6823B"  -- #3B82F6 deep ocean blue (ASS BGR)
local COLOR_BRAND  = "F8FAFC"  -- bright clean white
local COLOR_STATUS = "CBD5E1"  -- soft ice grey

local FONT_UI = "HarmonyOS Sans SC"

-- ---------------------------------------------------------------------------
-- Time helpers
-- ---------------------------------------------------------------------------

--- Seconds elapsed since startup began.
--- Accepts an explicit elapsed field, or derives it from state.now / started.
local function elapsed_of(st)
    local direct = num(st.startup_elapsed, nil) or num(st.loading_elapsed, nil)
        or num(st.elapsed, nil)
    if direct then
        if direct < 0 then direct = 0 end
        return direct
    end

    local now = num(st.now, nil)
    if not now and type(mp) == "table" and type(mp.get_time) == "function" then
        local ok, t = pcall(mp.get_time)
        if ok then now = num(t, nil) end
    end
    if not now then now = 0 end

    local started = num(st.startup_started, nil) or num(st.loading_started, nil)
        or num(st.started, nil) or num(st.boot_started, nil)
        or num(st.startup_start_time, nil) or num(st.loading_start_time, nil) or 0

    local e = now - started
    if e < 0 or e ~= e then e = 0 end
    return e
end

-- ---------------------------------------------------------------------------
-- Path helpers (custom rounded triangle + smooth arc bands)
-- ---------------------------------------------------------------------------

local TRI_CACHE = {}
local TRI_CACHE_N = 0

--- Emit one filled ASS vector path with the same override vocabulary as
--- core/ass_draw.lua (absolute pixel coords, \an7\pos(0,0)).
local function raw_path(ass, color_bgr, a01, path)
    local a = clamp(a01, 0, 1)
    if a <= 0.001 or type(path) ~= "string" or #path == 0 then return end
    local tag = "{\\an7\\pos(0,0)\\p1\\bord0\\shad0"
        .. "\\1c&H" .. tostring(color_bgr or COLOR_RIM) .. "&"
        .. "\\1a&H" .. alpha_hex(a) .. "&}"
    ass:raw(tag .. path .. "{\\p0}")
end

--- Emit a smooth Gaussian-blurred disc (cubic-bezier circle + \blur) to avoid
--- stepped concentric banding in ambient aurora glows and halos.
local function blur_disc(ass, cx, cy, r, color_bgr, a01, blur_px, clip)
    local a = clamp(a01, 0, 1)
    if a <= 0.001 or r <= 0.5 then return end
    local k = r * 0.5522847498
    local x0, y0 = cx - r, cy - r
    local x1, y1 = cx + r, cy + r
    local path = concat({
        "m", f2(cx), f2(y0),
        "b", f2(cx + k), f2(y0), f2(x1), f2(cy - k), f2(x1), f2(cy),
        "b", f2(x1), f2(cy + k), f2(cx + k), f2(y1), f2(cx), f2(y1),
        "b", f2(cx - k), f2(y1), f2(x0), f2(cy + k), f2(x0), f2(cy),
        "b", f2(x0), f2(cy - k), f2(cx - k), f2(y0), f2(cx), f2(y0),
    }, " ")
    local ctag = ""
    if type(clip) == "table" then
        ctag = string.format("\\clip(%d,%d,%d,%d)",
            floor(clip.x1 or 0), floor(clip.y1 or 0),
            floor(clip.x2 or 0), floor(clip.y2 or 0))
    end
    local b = clamp(num(blur_px, 0), 0, 140)
    local tag = "{\\an7\\pos(0,0)" .. ctag .. "\\p1\\bord0\\shad0"
        .. (b > 0.1 and ("\\blur" .. f2(b)) or "")
        .. "\\1c&H" .. tostring(color_bgr or COLOR_ACCENT) .. "&"
        .. "\\1a&H" .. alpha_hex(a) .. "&}"
    ass:raw(tag .. path .. "{\\p0}")
end

--- Closed arc band (thick circular arc) from a0 to a1 (radians, 0 = +x,
--- positive = clockwise in y-down ASS coordinates).
local function arc_band_path(cx, cy, r, a0, a1, thickness, steps)
    local half = thickness * 0.5
    local ro = r + half
    local ri = r - half
    if ri < 0.1 then ri = 0.1 end
    steps = floor(num(steps, 4))
    if steps < 1 then steps = 1 end

    local pts = {}
    for i = 0, steps do
        local a = a0 + (a1 - a0) * (i / steps)
        pts[#pts + 1] = f2(cx + cos(a) * ro) .. " " .. f2(cy + sin(a) * ro)
    end
    for i = steps, 0, -1 do
        local a = a0 + (a1 - a0) * (i / steps)
        pts[#pts + 1] = f2(cx + cos(a) * ri) .. " " .. f2(cy + sin(a) * ri)
    end

    local out = { "m", pts[1] }
    for i = 2, #pts do
        out[#out + 1] = "l"
        out[#out + 1] = pts[i]
    end
    return concat(out, " ")
end

--- Rounded right-pointing play triangle path, optically centered on (cx, cy).
local function rounded_triangle_path(cx, cy, sz)
    local pts = {
        { cx - 0.26 * sz, cy - 0.40 * sz },  -- top-left
        { cx + 0.52 * sz, cy },              -- right tip
        { cx - 0.26 * sz, cy + 0.40 * sz },  -- bottom-left
    }
    local rc = sz * 0.16
    if rc < 0.5 then rc = 0.5 end

    local tin, tout = {}, {}
    for i = 1, 3 do
        local v = pts[i]
        local pr = pts[(i == 1) and 3 or (i - 1)]
        local nx = pts[(i == 3) and 1 or (i + 1)]
        local pdx, pdy = pr[1] - v[1], pr[2] - v[2]
        local ndx, ndy = nx[1] - v[1], nx[2] - v[2]
        local plen = sqrt(pdx * pdx + pdy * pdy)
        local nlen = sqrt(ndx * ndx + ndy * ndy)
        if plen < 1e-6 then plen = 1; pdx, pdy = 1, 0 end
        if nlen < 1e-6 then nlen = 1; ndx, ndy = 1, 0 end
        local r = min(rc, plen * 0.42, nlen * 0.42)
        local pux, puy = pdx / plen, pdy / plen
        local nux, nuy = ndx / nlen, ndy / nlen
        tin[i] = { v[1] + pux * r, v[2] + puy * r }
        tout[i] = { v[1] + nux * r, v[2] + nuy * r }
    end

    local out = { "m", f2(tout[1][1]) .. " " .. f2(tout[1][2]) }
    local function add_corner(i)
        local v, p1, p2 = pts[i], tin[i], tout[i]
        local c1x = p1[1] + (v[1] - p1[1]) * 0.6666667
        local c1y = p1[2] + (v[2] - p1[2]) * 0.6666667
        local c2x = p2[1] + (v[1] - p2[1]) * 0.6666667
        local c2y = p2[2] + (v[2] - p2[2]) * 0.6666667
        out[#out + 1] = "b"
        out[#out + 1] = f2(c1x) .. " " .. f2(c1y) .. " "
            .. f2(c2x) .. " " .. f2(c2y) .. " "
            .. f2(p2[1]) .. " " .. f2(p2[2])
    end
    for i = 2, 3 do
        out[#out + 1] = "l"
        out[#out + 1] = f2(tin[i][1]) .. " " .. f2(tin[i][2])
        add_corner(i)
    end
    out[#out + 1] = "l"
    out[#out + 1] = f2(tin[1][1]) .. " " .. f2(tin[1][2])
    add_corner(1)
    return concat(out, " ")
end

local function tri_path_cached(cx, cy, sz)
    local key = f2(cx) .. "|" .. f2(cy) .. "|" .. f2(sz)
    local cached = TRI_CACHE[key]
    if cached then return cached end
    local path = rounded_triangle_path(cx, cy, sz)
    if TRI_CACHE_N >= 48 then
        TRI_CACHE = {}
        TRI_CACHE_N = 0
    end
    TRI_CACHE[key] = path
    TRI_CACHE_N = TRI_CACHE_N + 1
    return path
end

-- ---------------------------------------------------------------------------
-- Drawing blocks
-- ---------------------------------------------------------------------------

local function draw_aurora(ass, sw, sh, alpha, breath_a, breath_b, full_clip)
    local unit = max(sw, sh)
    local base = unit * 0.30
    local glow_blur = clamp(unit * 0.095, 48, 128)

    local tlx, tly = sw * 0.14, sh * 0.12
    local brx, bry = sw * 0.86, sh * 0.88
    local tsize = 0.94 + 0.06 * breath_a
    local bsize = 0.94 + 0.06 * breath_b

    blur_disc(ass, tlx, tly, base * tsize, COLOR_ACCENT,
        (0.11 + 0.03 * breath_a) * alpha, glow_blur, full_clip)
    blur_disc(ass, brx, bry, base * 1.06 * bsize, COLOR_DEEP,
        (0.14 + 0.04 * breath_b) * alpha, glow_blur, full_clip)
end

local function draw_badge(ass, cx, cy, R, s, alpha, phase, breath_a)
    -- 1) silky Gaussian outer halo (zero stepped rings)
    blur_disc(ass, cx, cy, R * 1.18, COLOR_ACCENT,
        (0.13 + 0.05 * breath_a) * alpha, clamp(R * 0.68, 12, 42))

    -- 2) translucent liquid-glass body + razor-thin scaled rim
    ass:circle(cx, cy, R, COLOR_ACCENT, 0.065 * alpha)
    local rim_bw = max(1, s)
    ass:circle(cx, cy, R, COLOR_RIM, 0, rim_bw, COLOR_RIM, 0.34 * alpha)

    -- 3) top specular highlight arc (around 270deg = straight up)
    local top_a0 = 205 * pi / 180
    local top_a1 = 335 * pi / 180
    raw_path(ass, COLOR_RIM, 0.44 * alpha,
        arc_band_path(cx, cy, R, top_a0, top_a1, max(1, rim_bw * 1.25), 18))

    -- 4) rotating comet orbit: 12 smoothly decaying arc segments
    local ang = phase % (2 * pi)
    if ang < 0 then ang = ang + 2 * pi end
    local head = ang - pi * 0.5
    local SEGS = 12
    local SWEEP = 1.92
    local segw = SWEEP / SEGS
    local max_thick = max(1.6, 2.4 * s)
    for i = 0, SEGS - 1 do
        local t0 = i / SEGS
        local t1 = (i + 1) / SEGS
        local tm = (t0 + t1) * 0.5
        local falloff = (1 - tm) ^ 1.35
        local seg_a = 0.98 * falloff * alpha
        if seg_a > 0.002 then
            local a1 = head - t0 * SWEEP + segw * 0.06
            local a0 = head - t1 * SWEEP - segw * 0.10
            local thick = max(1.0, max_thick * (0.34 + 0.66 * falloff))
            raw_path(ass, COLOR_CYAN, seg_a,
                arc_band_path(cx, cy, R, a0, a1, thick, 4))
        end
    end

    -- 5) gently breathing rounded play glyph (alpha 0.86..1.0)
    local play_breath = 0.5 + 0.5 * sin(phase * 0.55)
    local tri_sz = R * 0.92
    local play_a = (0.86 + 0.14 * play_breath) * alpha
    raw_path(ass, COLOR_BRAND, play_a, tri_path_cached(cx, cy, tri_sz))
end

local function draw_progress(ass, cx, brand_y, sw, s, alpha, phase, elapsed, prog)
    local bar_w = min(240 * s, sw * 0.42)
    local bar_h = max(4, floor(4.5 * s))
    if bar_w < bar_h then bar_w = bar_h end
    local bar_x = cx - bar_w * 0.5
    local bar_y = brand_y + 42 * s
    local bar_r = bar_h * 0.5
    local bw = max(1, s)

    -- glass track: hairline rim + translucent white groove
    ass:pill(bar_x, bar_y, bar_w, bar_h, "FFFFFF", 0.14 * alpha)
    ass:pill(bar_x, bar_y, bar_w, bar_h, "FFFFFF", 0, bw, "FFFFFF", 0.20 * alpha,
        clip_tbl(bar_x, bar_y, bar_x + bar_w, bar_y + bar_h))

    -- ice-cyan highlight fill
    local fill_w = bar_w * prog
    if fill_w < bar_h then fill_w = bar_h end
    if fill_w > bar_w then fill_w = bar_w end
    if fill_w > 0 then
        ass:pill(bar_x, bar_y, fill_w, bar_h, COLOR_ACCENT, 0.92 * alpha)
        local inset = bar_h * 0.5
        local hi_w = fill_w - inset * 2
        if hi_w > 1 then
            ass:pill(bar_x + inset, bar_y + bar_h * 0.20, hi_w,
                max(1, bar_h * 0.34), COLOR_CYAN, 0.55 * alpha)
        end
    end

    -- sweeping aurora shimmer while startup is still in flight
    if prog < 0.99 then
        local inner_x = bar_x + bar_r
        local inner_w = max(1, bar_w - bar_h)
        local shim_clip = clip_tbl(inner_x, bar_y, inner_x + inner_w, bar_y + bar_h)
        local shim_w = max(bar_h * 3.0, bar_w * 0.15)
        local u = (elapsed * 0.62) % 1.0
        if u ~= u or u < 0 then u = 0 end
        local shim_x = inner_x - shim_w + u * (inner_w + shim_w * 2)
        ass:pill(shim_x, bar_y, shim_w, bar_h, COLOR_CYAN,
            0.16 * alpha, 0, nil, nil, shim_clip)
        local core_w = max(bar_h, shim_w * 0.42)
        ass:pill(shim_x + (shim_w - core_w) * 0.5, bar_y, core_w, bar_h,
            "FFFFFF", 0.26 * alpha, 0, nil, nil, shim_clip)
    end

    -- luminous front dot (smooth blurred bloom + bright core)
    if fill_w > 0 then
        local pulse = 0.5 + 0.5 * sin(phase * 0.9)
        local dcx = bar_x + fill_w - bar_h * 0.5
        local dcy = bar_y + bar_h * 0.5
        blur_disc(ass, dcx, dcy, bar_h * 1.35, COLOR_CYAN,
            (0.42 + 0.16 * pulse) * alpha, clamp(bar_h * 1.1, 3, 10))
        ass:circle(dcx, dcy, max(1, bar_h * 0.56), "FFFFFF", 0.95 * alpha)
    end

    -- crisp glass rim redrawn above fills / shimmer
    ass:pill(bar_x, bar_y, bar_w, bar_h, "FFFFFF", 0, bw, "FFFFFF", 0.20 * alpha)

    return bar_y + bar_h
end

-- ---------------------------------------------------------------------------
-- Hit registration helper
-- ---------------------------------------------------------------------------

local function add_hit(hit, id, x, y, w, h, opts)
    if type(hit) ~= "table" or type(hit.add) ~= "function" then return nil end
    local ok, region = pcall(hit.add, hit, id, x, y, w, h, opts)
    if ok then return region end
    return nil
end

-- ---------------------------------------------------------------------------
-- Public API
-- ---------------------------------------------------------------------------

--- Drop internal caches (call when restarting / tearing down the startup view).
function M.reset()
    TRI_CACHE = {}
    TRI_CACHE_N = 0
    return true
end

function M.render(ass, hit, state, actions, ctx)
    if type(ass) ~= "table" then return 0 end
    local st = (type(state) == "table") and state or {}

    -- Global opacity multiplier: every drawn element honours it.
    local av = tonumber(st.startup_loading_alpha)
    if not av or av ~= av then av = 1.0 end
    local alpha = clamp(av, 0, 1)
    if alpha <= 0.005 then return 0 end

    local sw = num(st.w, 1280)
    if sw <= 0 then sw = 1280 end
    local sh = num(st.h, 720)
    if sh <= 0 then sh = 720 end

    local s = num(st.dpi_scale, nil) or num(st.dpi, 1)
    if s <= 0 then s = 1 end

    local pv = tonumber(st.startup_progress)
    if not pv or pv ~= pv then pv = 0.15 end
    local prog = clamp(pv, 0.06, 1.0)

    local elapsed = elapsed_of(st)
    local phase = elapsed * 2.6
    local breath_a = 0.5 + 0.5 * sin(phase * 0.48)
    local breath_b = 0.5 + 0.5 * sin(phase * 0.48 + 2.1)

    local full_clip = clip_tbl(0, 0, sw, sh)

    -- 1) full-screen midnight canvas locks the ASS bounding box every frame
    ass:rect(0, 0, sw, sh, BG_MIDNIGHT, alpha)

    -- 2) slow breathing aurora glows
    draw_aurora(ass, sw, sh, alpha, breath_a, breath_b, full_clip)

    -- 3) centered liquid-glass loading badge
    local cx = sw * 0.5
    local cy = sh * 0.46
    local R = min(34 * s, min(sw, sh) * 0.16)
    if R <= 0 then R = 34 * s end
    draw_badge(ass, cx, cy, R, s, alpha, phase, breath_a)

    -- 4) brand wordmark (single font family, regular weight)
    local brand_y = cy + R + 42 * s
    ass:text(cx, brand_y, "MorePortedVideos", {
        size = 24 * s,
        font = FONT_UI,
        keep_font = true,
        color = COLOR_BRAND,
        alpha = 0.98 * alpha,
        align = 5,
        bold = false,
        shadow = 0,
        clip = full_clip,
        max_w = sw * 0.88,
    })

    -- 5) glass capsule progress bar
    local bar_bottom = draw_progress(ass, cx, brand_y, sw, s, alpha, phase, elapsed, prog)

    -- 6) single-line status label
    local label_y = bar_bottom + 28 * s
    local label_text = tostring(st.startup_label or "正在初始化液态玻璃界面…")
    ass:text(cx, label_y, label_text, {
        size = 13 * s,
        font = FONT_UI,
        keep_font = true,
        color = COLOR_STATUS,
        alpha = 0.72 * alpha,
        align = 5,
        bold = false,
        shadow = 0,
        clip = full_clip,
        max_w = sw * 0.86,
    })

    -- 7) silent full-screen click blocker while mostly opaque
    if alpha > 0.5 then
        local begin_drag = nil
        if type(ctx) == "table" and type(ctx.begin_drag) == "function" then
            begin_drag = ctx.begin_drag
        end
        local region = add_hit(hit, "lg_startup_blocker", 0, 0, sw, sh, {
            z = 350,
            cursor = "arrow",
            on_down = function(mx, my)
                if begin_drag then pcall(begin_drag, mx, my) end
            end,
            on_rclick = function() end,
            on_wheel = function() end,
        })
        if region then return 1 end
    end
    return 0
end

M.draw = M.render

return M
