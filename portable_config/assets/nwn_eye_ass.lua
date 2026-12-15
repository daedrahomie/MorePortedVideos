--[[
  assets/nwn_eye_ass.lua
  LiquidGlass-MPV — Neverwinter Nights "Eye" emblem, native ASS vector module.

  Companion to assets/nwn_eye_liquid_glass.svg. Same 256x256 master geometry,
  same locked palette (ASS BBGGRR), Apple iOS 26 Liquid Glass surface polish.

  Runtime: mpv Lua (Lua 5.1 / LuaJIT) — no `//`, no bitwise operators, no goto.

  ---------------------------------------------------------------------------
  Integration — 5 lines, drop into main.lua + views/welcome.lua
  ---------------------------------------------------------------------------
  1  package.path = "~~/assets/?.lua;" .. package.path          -- once, main.lua
  2  local nwn = require("nwn_eye_ass")
  3  -- inside views/welcome.lua -> M.render(ass, hit, state, actions, ctx):
  4  nwn.draw_emblem(ass, card_cx, card_cy, card_h * 0.62, glass_opacity_of(state))
  5  -- M.ICON_24 is a bare 0..24 path, verbatim DEFS material for core/icons.lua
  ---------------------------------------------------------------------------

  API
  ---
  M.ICON_24          bare `\p1` path string in 0..24 space, exactly the
                     `core/icons.lua` DEFS token format:
                     CW outer eye+tendrils, CCW sclera cutout, CW iris,
                     CCW slit-pupil cutout — non-zero winding throughout.
  M.render_icon(...) single-colour event body, byte-identical layout to
                     `icons.render()`, so it works anywhere `ass:icon()` does.
  M.draw_emblem(ass, cx, cy, size, alpha)
                     full-colour multi-layer Liquid Glass emblem into an
                     `ass_draw` builder (or any object exposing `:raw()`).

  Colour order is ASS `BBGGRR` (libass `\1c&HBGGRR&`), matching core/theme.lua.
]]

local M = {}

local fmt, concat, floor = string.format, table.concat, math.floor
local cos, sin, tan, pi = math.cos, math.sin, math.tan, math.pi

local DEG = pi / 180

-- ---------------------------------------------------------------------------
-- Locked palette — sRGB written beside every ASS BBGGRR token
-- ---------------------------------------------------------------------------

local C = {
    deep   = "361B0E",  -- #0E1B36  deep midnight sapphire glass
    sapp   = "7A3D1C",  -- #1C3D7A  sapphire glass mid tone
    violet = "631F2C",  -- #2C1F63  violet shadow depth
    accent = "FFA84A",  -- #4AA8FF  Apple sapphire accent
    soft   = "FFCA7A",  -- #7ACAFF  soft sapphire tint
    cyan   = "F0D85E",  -- #5ED8F0  aurora aqua cyan
    silver = "F0E8E2",  -- #E2E8F0  frosted silver rim
    white  = "FFFFFF",  -- #FFFFFF  pure white specular
    pupil  = "180B06",  -- #060B18  obsidian pupil core
    ring   = "4A230E",  -- #0E234A  iris outer dark sapphire ring
    edge   = "64351A",  -- #1A3564  sclera edge depth
    ice    = "FFF4E8",  -- #E8F4FF  icy glass sheen
    frost  = "FFE6C6",  -- #C6E6FF  frosted crystal mid
    lav    = "FA8BA7",  -- #A78BFA  aurora lavender (dispersion)
    aurora = "D62E6B",  -- #6B2ED6  aurora violet bloom
    body   = "5E3016",  -- #16305E  crystal body
    bodytl = "7F5033",  -- #33507F  body facet, top-left key light
    ink    = "160A05",  -- #050A16  bevel seat / contact shadow
    bevel  = "CCA88F",  -- #8FA8CC  cold silver bevel lift
    lid    = "FFE4BE",  -- #BEE4FF  frosted inner lid rim
}

-- ---------------------------------------------------------------------------
-- Master geometry, 256x256 space, symmetric across x = 128
-- Token form: "m" x y / "b" c1x c1y c2x c2y x y, exactly libass \p1 syntax.
-- The outer silhouette is a single continuous clockwise cubic-Bezier contour.
-- ---------------------------------------------------------------------------

-- Outer spiked crystal eye frame + 3 liquid-crystal tendrils (CLOCKWISE).
local FRAME = {
    "m", 22, 108,
    -- left wing tip -> outer upper barb
    "b", 33, 104, 46, 91, 54, 80,
    -- concave notch
    "b", 56.5, 83.5, 59, 85.6, 62, 86,
    -- signature left horn, bulging outward to the sharp point
    "b", 63.5, 84, 64.5, 58, 74, 46,
    -- graceful inner curve falling into the arch valley
    "b", 75.5, 51, 79, 62, 88, 70,
    -- convex upper arch, horizontal apex at x = 128
    "b", 99, 66.5, 113, 60, 128, 60,
    -- mirrored upper arch
    "b", 143, 60, 157, 66.5, 168, 70,
    -- signature right horn
    "b", 177, 62, 180.5, 51, 182, 46,
    "b", 191.5, 58, 192.5, 84, 194, 86,
    -- outer upper barb
    "b", 196, 85.8, 199, 82.5, 202, 80,
    -- right wing tip
    "b", 210, 91, 223, 104, 234, 108,
    -- outer lower barb
    "b", 223, 112, 213, 122, 204, 128,
    "b", 200.5, 127.2, 197, 123.6, 194, 122,
    -- secondary lower fang
    "b", 189.5, 127, 183.5, 137.5, 180, 146,
    -- concave fillet into the right tendril
    "b", 175, 147.5, 169, 147, 164, 144,
    -- RIGHT tendril: axis x = 158, droplet tip at y = 194
    "b", 161, 158, 157, 172, 158, 194,
    "b", 152.5, 172, 149.5, 160, 150, 148,
    -- web fillet
    "b", 146, 145.5, 140, 145.2, 136, 150,
    -- CENTER tendril: axis x = 128, boldest, droplet tip at y = 224
    "b", 132, 162, 129.5, 196, 128, 224,
    "b", 126.5, 196, 124, 162, 120, 150,
    -- web fillet
    "b", 116, 145.2, 110, 145.5, 106, 148,
    -- LEFT tendril: axis x = 98, droplet tip at y = 194
    "b", 106.5, 160, 103.5, 172, 98, 194,
    "b", 99, 172, 95, 158, 92, 144,
    -- secondary lower-left fang
    "b", 87, 147, 81, 147.5, 76, 146,
    "b", 72.5, 137.5, 66.5, 127, 62, 122,
    -- outer lower-left barb
    "b", 59, 123.6, 55.5, 127.2, 52, 128,
    -- close back to the left wing tip
    "b", 43, 122, 33, 112, 22, 108,
}

-- Inner sclera almond (COUNTER-CLOCKWISE — becomes the icon cutout).
-- Corners (52,106) / (204,106), upper peak (128,76), lower dip (128,134).
local ALMOND = {
    "m", 52, 106,
    -- lower inner lid, smooth through the dip
    "b", 78, 116, 106, 134, 128, 134,
    "b", 150, 134, 178, 116, 204, 106,
    -- upper inner lid, smooth horizontal peak
    "b", 178, 86, 154, 76, 128, 76,
    "b", 102, 76, 78, 86, 52, 106,
}

-- ---------------------------------------------------------------------------
-- Primitive token generators
-- ---------------------------------------------------------------------------

--- Closed elliptic contour from four cubic quadrants (clockwise / ccw).
local function ellipse_tokens(cx, cy, rx, ry, ccw)
    local kx, ky = 0.55228475 * rx, 0.55228475 * ry
    if not ccw then
        return {
            "m", cx, cy - ry,
            "b", cx + kx, cy - ry, cx + rx, cy - ky, cx + rx, cy,
            "b", cx + rx, cy + ky, cx + kx, cy + ry, cx, cy + ry,
            "b", cx - kx, cy + ry, cx - rx, cy + ky, cx - rx, cy,
            "b", cx - rx, cy - ky, cx - kx, cy - ry, cx, cy - ry,
        }
    end
    return {
        "m", cx, cy - ry,
        "b", cx - kx, cy - ry, cx - rx, cy - ky, cx - rx, cy,
        "b", cx - rx, cy + ky, cx - kx, cy + ry, cx, cy + ry,
        "b", cx + kx, cy + ry, cx + rx, cy + ky, cx + rx, cy,
        "b", cx + rx, cy - ky, cx + kx, cy - ry, cx, cy - ry,
    }
end

--- One cubic approximating the circular arc a1 -> a2 (radians).
--- Returns {x0, y0, c1x, c1y, c2x, c2y, x1, y1}. Signed delta handles both
--- sweep directions, so no branch is needed.
local function arc_cubic(cx, cy, r, a1, a2)
    local d = a2 - a1
    local k = (4 / 3) * tan(d / 4) * r
    local c1, s1 = cos(a1), sin(a1)
    local c2, s2 = cos(a2), sin(a2)
    local x0, y0 = cx + r * c1, cy + r * s1
    local x1, y1 = cx + r * c2, cy + r * s2
    return {
        x0, y0,
        x0 - k * s1, y0 + k * c1,
        x1 + k * s2, y1 - k * c2,
        x1, y1,
    }
end

--- Closed thin crescent (lens) between two radii — a specular catchlight.
local function arc_lens_tokens(cx, cy, ro, ri, a1, a2)
    local o = arc_cubic(cx, cy, ro, a1, a2)
    local i = arc_cubic(cx, cy, ri, a2, a1)
    return {
        "m", o[1], o[2],
        "b", o[3], o[4], o[5], o[6], o[7], o[8],
        "l", i[1], i[2],
        "b", i[3], i[4], i[5], i[6], i[7], i[8],
    }
end

-- ---------------------------------------------------------------------------
-- Coordinate emitter
--
-- A master point is first scaled about (ax, ay) by `k`, then multiplied by
-- `s` and offset by (ox, oy). That single transform covers the 0..24 icon
-- export, the pixel-space emblem, and every concentric inset band.
-- ---------------------------------------------------------------------------

local function emit(tokens, k, ax, ay, s, ox, oy)
    local out, n = {}, 0
    local is_x = true
    for idx = 1, #tokens do
        local v = tokens[idx]
        if type(v) == "string" then
            n = n + 1
            out[n] = v
            is_x = true
        else
            local origin = is_x and ax or ay
            n = n + 1
            if is_x then
                out[n] = fmt("%.2f", ox + (origin + (v - origin) * k) * s)
            else
                out[n] = fmt("%.2f", oy + (origin + (v - origin) * k) * s)
            end
            is_x = not is_x
        end
    end
    return concat(out, " ")
end

-- ---------------------------------------------------------------------------
-- Icon geometry
-- ---------------------------------------------------------------------------

local IRIS  = ellipse_tokens(128, 101, 28, 28, false)      -- clockwise
-- Pointed diamond-almond slit pupil (COUNTER-CLOCKWISE, so it stays an icon
-- cutout). Sharp apexes at (128,86) / (128,118); the convex cheeks peak at
-- (120.5,102) and (135.5,102) with vertical tangents, giving a fierce mystical
-- slit instead of a rounded stadium. Symmetric across x = 128.
local PUPIL = {
    "m", 128, 86,
    "b", 124.4, 91, 120.5, 96.5, 120.5, 102,
    "b", 120.5, 107.5, 124.4, 113, 128, 118,
    "b", 131.6, 113, 135.5, 107.5, 135.5, 102,
    "b", 135.5, 96.5, 131.6, 91, 128, 86,
}

--- Normalized 0..24 single-colour path. Non-zero winding resolves to:
---   frame solid (+1) | sclera hole (0) | iris solid (+1) | pupil hole (0).
M.ICON_24 = concat({
    emit(FRAME,  1, 0, 0, 24 / 256, 0, 0),
    emit(ALMOND, 1, 0, 0, 24 / 256, 0, 0),
    emit(IRIS,   1, 0, 0, 24 / 256, 0, 0),
    emit(PUPIL,  1, 0, 0, 24 / 256, 0, 0),
}, " ")

-- ---------------------------------------------------------------------------
-- Event body formatting — mirrors core/ass_draw.lua `fill_tag` / `stroke_tag`
-- ---------------------------------------------------------------------------

local END_TAG = "{\\p0}"

local function ah(a)
    if a < 0 then a = 0 elseif a > 1 then a = 1 end
    return fmt("%02X", floor((1 - a) * 255 + 0.5))
end

local function fill_tag(color_bgr, a, clip, blur)
    local t = "{\\an7\\pos(0,0)\\p1\\bord0\\shad0"
        .. "\\1c&H" .. color_bgr .. "&\\1a&H" .. ah(a) .. "&"
    if blur and blur > 0 then t = t .. "\\blur" .. fmt("%.1f", blur) end
    if clip then t = t .. "\\clip(" .. clip .. ")" end
    return t .. "}"
end

local function stroke_tag(w, color_bgr, a, clip)
    local t = "{\\an7\\pos(0,0)\\p1\\shad0"
        .. "\\1a&HFF&\\bord" .. fmt("%.1f", w)
        .. "\\3c&H" .. color_bgr .. "&\\3a&H" .. ah(a) .. "&"
    if clip then t = t .. "\\clip(" .. clip .. ")" end
    return t .. "}"
end

local function crect(x1, y1, x2, y2)
    if x2 < x1 then x1, x2 = x2, x1 end
    if y2 < y1 then y1, y2 = y2, y1 end
    return fmt("%d,%d,%d,%d", floor(x1 + 0.5), floor(y1 + 0.5),
        floor(x2 + 0.5), floor(y2 + 0.5))
end

-- ---------------------------------------------------------------------------
-- Single-colour icon renderer (byte-identical layout to icons.render())
-- ---------------------------------------------------------------------------

function M.render_icon(cx, cy, size, color_bgr, alpha01, clip)
    cx = tonumber(cx) or 0
    cy = tonumber(cy) or 0
    size = tonumber(size) or 20
    if size <= 0 then return "" end
    local s = size / 256
    local ox = cx - size * 0.5
    local oy = cy - size * 0.5
    local path = concat({
        emit(FRAME,  1, 0, 0, s, ox, oy),
        emit(ALMOND, 1, 0, 0, s, ox, oy),
        emit(IRIS,   1, 0, 0, s, ox, oy),
        emit(PUPIL,  1, 0, 0, s, ox, oy),
    }, " ")
    local ctag = clip and ("\\clip(" .. clip .. ")") or ""
    return fmt("{\\an7\\pos(0,0)\\bord0\\shad0%s\\1c&H%s&\\1a&H%s&\\p1}%s{\\p0}",
        ctag, color_bgr or C.white, ah(alpha01 or 1), path)
end

-- ---------------------------------------------------------------------------
-- Static sub-shapes for the full-colour emblem (master space)
-- ---------------------------------------------------------------------------

local CAUSTIC   = arc_lens_tokens(128, 101, 24, 20, 18 * DEG, 82 * DEG)
local CATCH     = arc_lens_tokens(128, 101, 19.5, 15.5, 188 * DEG, 252 * DEG)
local CATCH_B   = arc_lens_tokens(128, 101, 21.0, 14.0, 184 * DEG, 256 * DEG)

local GLOW_B    = ellipse_tokens(112, 94, 70, 70, false)
local GLOW_V    = ellipse_tokens(150, 150, 58, 58, false)

local IRIS_DARK = ellipse_tokens(128, 101, 28, 28, false)
local IRIS_BODY = ellipse_tokens(128, 101, 25, 25, false)
local IRIS_CORE = ellipse_tokens(128, 96, 17, 17, false)

local DOT_HALO  = ellipse_tokens(138, 113, 3.6, 3.6, false)
local DOT       = ellipse_tokens(138, 113, 2.1, 2.1, false)

local STREAK_R  = ellipse_tokens(155.1, 172, 1.7, 18, false)
local STREAK_C  = ellipse_tokens(126.6, 190, 2.0, 30, false)
local STREAK_L  = ellipse_tokens(99.5, 172, 1.7, 18, false)
local DROP_R    = ellipse_tokens(156.4, 184, 1.9, 1.9, false)
local DROP_C    = ellipse_tokens(126.6, 212, 2.4, 2.4, false)
local DROP_L    = ellipse_tokens(97.8, 184, 1.9, 1.9, false)

-- Ring form: frame clockwise + almond counter-clockwise -> the frame with
-- the sclera punched out. Non-zero winding, identical to icons.lua `frame()`.
local RING = {}
do
    for i = 1, #FRAME do RING[#RING + 1] = FRAME[i] end
    for i = 1, #ALMOND do RING[#RING + 1] = ALMOND[i] end
end

-- ---------------------------------------------------------------------------
-- Emblem composition
-- ---------------------------------------------------------------------------

local CACHE, CACHE_N = {}, 0

local function compose(cx, cy, size, a)
    local s = size / 256
    local ox = cx - size * 0.5
    local oy = cy - size * 0.5

    -- Liquid Glass optics scale with the emblem: the aurora needs a Gaussian
    -- bloom, and the key rim needs a sub-pixel floor so 76 px stays razor-crisp.
    local blur = math.max(4, size * 0.09)
    local wRim = math.max(0.8, size * 0.0085)

    local o, n = {}, 0
    local function add(tag, d)
        n = n + 1
        o[n] = tag .. d .. END_TAG
    end

    -- master tokens -> pixel space (optionally inset about ax/ay)
    local function P(tokens, k, ax, ay)
        return emit(tokens, k or 1, ax or 128, ay or 128, s, ox, oy)
    end

    local X = function(v) return ox + v * s end

    -- light-direction clip rectangles (screen space)
    local cTop  = crect(ox, oy, ox + size, oy + 128 * s)
    local cLeft = crect(ox, oy, ox + 140 * s, oy + size)
    local cBR   = crect(X(128), oy + 128 * s, ox + size, oy + size)

    -- ---- Layer 0: ambient aurora bloom --------------------------------
    -- libass cannot gradient a `\p1` fill and bare concentric discs leave a
    -- hard circular rim, so the aura is two concentric discs pushed through
    -- `\blur` — a silky, edge-free Liquid Glass aurora bloom.
    local gb, gv = P(GLOW_B), P(GLOW_V)
    add(fill_tag(C.accent, 0.10 * a, nil, blur), gb)
    add(fill_tag(C.accent, 0.16 * a, nil, blur), P(GLOW_B, 0.62))
    add(fill_tag(C.aurora, 0.09 * a, nil, blur), gv)
    add(fill_tag(C.aurora, 0.15 * a, nil, blur), P(GLOW_V, 0.60))

    -- ---- Layer 1: smoked frosted crystal body -------------------------
    local frame = P(FRAME)
    add(fill_tag(C.body, 0.96 * a), frame)
    add(fill_tag(C.bodytl, 0.26 * a, cTop), frame)
    add(fill_tag(C.violet, 0.20 * a, cBR), frame)

    -- ---- Layer 2: luminous frosted sclera (concentric falloff) --------
    -- Bands shrink about (128, 112) so the upper lid stays darker.
    add(fill_tag(C.edge, 0.86 * a), P(ALMOND))
    add(fill_tag(C.accent, 0.30 * a), P(ALMOND, 0.94, 128, 112))
    add(fill_tag(C.soft,   0.34 * a), P(ALMOND, 0.80, 128, 112))
    add(fill_tag(C.frost,  0.30 * a), P(ALMOND, 0.62, 128, 112))
    add(fill_tag(C.ice,    0.28 * a), P(ALMOND, 0.44, 128, 112))

    -- ---- Layer 2: crystal iris, slit pupil, catchlights ---------------
    add(fill_tag(C.ring,   0.95 * a), P(IRIS_DARK))
    add(fill_tag(C.accent, 0.90 * a), P(IRIS_BODY))
    add(fill_tag(C.cyan,   0.80 * a), P(IRIS_CORE))
    add(stroke_tag(3.0 * s, C.ring, 0.85 * a), P(IRIS_DARK))

    -- bottom-right internal caustic crescent (lightBR bounce)
    add(fill_tag(C.lav,  0.26 * a), P(CAUSTIC))
    add(fill_tag(C.cyan, 0.74 * a), P(CAUSTIC))

    -- sleek vertical-almond slit pupil with a luminous inner edge
    add(stroke_tag(math.max(1.1, 2.6 * s), C.soft, 0.20 * a), P(PUPIL))
    add(fill_tag(C.pupil, 0.96 * a), P(PUPIL))
    add(stroke_tag(math.max(0.55, 0.9 * s), C.soft, 0.85 * a), P(PUPIL))

    -- upper-left specular catchlight + opposite caustic dot
    add(fill_tag(C.silver, 0.34 * a), P(CATCH_B))
    add(fill_tag(C.white,  0.92 * a), P(CATCH))
    add(fill_tag(C.cyan,   0.26 * a), P(DOT_HALO))
    add(fill_tag(C.white,  0.78 * a), P(DOT))

    -- ---- Layer 3: mask + sculpted bevel rims --------------------------
    -- The ring fill erases any iris overflow outside the sclera almond,
    -- exactly like the SVG <clipPath> on the iris group.
    local ring = P(RING)
    add(fill_tag(C.body,   0.98 * a), ring)
    add(fill_tag(C.bodytl, 0.26 * a, cTop), ring)
    add(fill_tag(C.violet, 0.30 * a, cBR),  ring)

    -- contact shadow, bevel lift, then the dual-diagonal specular rims
    add(stroke_tag(3.6 * s, C.ink,   0.46 * a), frame)
    add(stroke_tag(1.5 * s, C.bevel, 0.28 * a), frame)
    add(stroke_tag(wRim, C.white, 0.88 * a, cTop), frame)
    add(stroke_tag(wRim, C.white, 0.82 * a, cLeft), frame)
    add(stroke_tag(math.max(1.6, 3.0 * s), C.lav,  0.24 * a, cBR), frame)
    add(stroke_tag(math.max(0.9, 1.5 * s), C.cyan, 0.55 * a, cBR), frame)

    -- frosted inner lid rim
    add(stroke_tag(1.2 * s, C.lid, 0.55 * a), P(ALMOND))

    -- ---- Layer 3: tendril gloss streaks + crystal droplet tips --------
    add(fill_tag(C.white, 0.55 * a), P(STREAK_R))
    add(fill_tag(C.white, 0.60 * a), P(STREAK_C))
    add(fill_tag(C.white, 0.55 * a), P(STREAK_L))
    add(fill_tag(C.white, 0.68 * a), P(DROP_R))
    add(fill_tag(C.white, 0.72 * a), P(DROP_C))
    add(fill_tag(C.white, 0.68 * a), P(DROP_L))

    return concat(o, "\n")
end

--- Full multi-layer render as an ASS event-body string (one event per line).
function M.emblem_events(cx, cy, size, alpha)
    cx = tonumber(cx) or 0
    cy = tonumber(cy) or 0
    size = tonumber(size) or 256
    alpha = tonumber(alpha) or 1
    if alpha < 0 then alpha = 0 elseif alpha > 1 then alpha = 1 end
    if size < 2 or alpha <= 0.004 then return "" end

    local qx = floor(cx * 2 + 0.5) * 0.5
    local qy = floor(cy * 2 + 0.5) * 0.5
    local qs = floor(size * 2 + 0.5) * 0.5
    local key = qx .. "|" .. qy .. "|" .. qs .. "|" .. ah(alpha)

    local hit = CACHE[key]
    if hit then return hit end

    local out = compose(qx, qy, qs, alpha)
    if CACHE_N >= 48 then
        CACHE, CACHE_N = {}, 0
    end
    CACHE[key] = out
    CACHE_N = CACHE_N + 1
    return out
end

--- Draw the full-colour emblem into an `ass_draw` builder.
--- @param ass    core.ass_draw builder (anything exposing :raw(line))
--- @param cx,cy  pixel centre
--- @param size   pixel height of the 256x256 master box
--- @param alpha  opacity 0..1
function M.draw_emblem(ass, cx, cy, size, alpha)
    if type(ass) ~= "table" or type(ass.raw) ~= "function" then
        return false
    end
    size = tonumber(size) or 256
    if size < 2 then return false end
    alpha = tonumber(alpha) or 1
    if alpha < 0 then alpha = 0 elseif alpha > 1 then alpha = 1 end
    if alpha <= 0.004 then return true end

    local body = M.emblem_events(cx, cy, size, alpha)
    for line in (body .. "\n"):gmatch("(.-)\n") do
        if #line > 0 then
            ass:raw(line)
        end
    end
    return true
end

return M
