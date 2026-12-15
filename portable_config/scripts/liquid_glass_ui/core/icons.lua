-- LiquidGlass-MPV Apple SF Symbols Inspired ASS Vector Icons (0..24 ViewBox)
-- All shapes are closed filled polygons / rings safe for libass {\p1} rendering.
-- Lua 5.1 / LuaJIT compatible.

local icons = {}

local cos, sin, sqrt, pi, floor = math.cos, math.sin, math.sqrt, math.pi, math.floor
local fmt, concat = string.format, table.concat

-- Primitive builders operating in normalized 0..24 viewbox coordinates
-- Each primitive returns an ASS path segment string (closed contour).

local function f1(n)
    return fmt("%.2f", n)
end

local function poly(pts)
    local out = { "m " .. f1(pts[1]) .. " " .. f1(pts[2]) .. " l" }
    for i = 3, #pts, 2 do
        out[#out + 1] = " " .. f1(pts[i]) .. " " .. f1(pts[i + 1])
    end
    return concat(out)
end

local function rect(x, y, w, h)
    return poly({ x, y, x + w, y, x + w, y + h, x, y + h })
end

local function rrect(x, y, w, h, r)
    r = math.min(r or 0, w * 0.5, h * 0.5)
    if r <= 0.05 then
        return rect(x, y, w, h)
    end
    local k = 0.55228475 * r
    local x0, y0, x1, y1 = x, y, x + w, y + h
    return concat({
        "m ", f1(x0 + r), " ", f1(y0),
        " l ", f1(x1 - r), " ", f1(y0),
        " b ", f1(x1 - r + k), " ", f1(y0), " ", f1(x1), " ", f1(y0 + r - k), " ", f1(x1), " ", f1(y0 + r),
        " l ", f1(x1), " ", f1(y1 - r),
        " b ", f1(x1), " ", f1(y1 - r + k), " ", f1(x1 - r + k), " ", f1(y1), " ", f1(x1 - r), " ", f1(y1),
        " l ", f1(x0 + r), " ", f1(y1),
        " b ", f1(x0 + r - k), " ", f1(y1), " ", f1(x0), " ", f1(y1 - r + k), " ", f1(x0), " ", f1(y1 - r),
        " l ", f1(x0), " ", f1(y0 + r),
        " b ", f1(x0), " ", f1(y0 + r - k), " ", f1(x0 + r - k), " ", f1(y0), " ", f1(x0 + r), " ", f1(y0),
    })
end

-- Counter-clockwise rounded rect cutout (for ring / hollow frames in non-zero winding rule)
local function rrect_ccw(x, y, w, h, r)
    r = math.min(r or 0, w * 0.5, h * 0.5)
    local x0, y0, x1, y1 = x, y, x + w, y + h
    if r <= 0.05 then
        return poly({ x0, y0, x0, y1, x1, y1, x1, y0 })
    end
    local k = 0.55228475 * r
    return concat({
        "m ", f1(x0 + r), " ", f1(y0),
        " b ", f1(x0 + r - k), " ", f1(y0), " ", f1(x0), " ", f1(y0 + r - k), " ", f1(x0), " ", f1(y0 + r),
        " l ", f1(x0), " ", f1(y1 - r),
        " b ", f1(x0), " ", f1(y1 - r + k), " ", f1(x0 + r - k), " ", f1(y1), " ", f1(x0 + r), " ", f1(y1),
        " l ", f1(x1 - r), " ", f1(y1),
        " b ", f1(x1 - r + k), " ", f1(y1), " ", f1(x1), " ", f1(y1 - r + k), " ", f1(x1), " ", f1(y1 - r),
        " l ", f1(x1), " ", f1(y0 + r),
        " b ", f1(x1), " ", f1(y0 + r - k), " ", f1(x1 - r + k), " ", f1(y0), " ", f1(x1 - r), " ", f1(y0),
        " l ", f1(x0 + r), " ", f1(y0),
    })
end

local function frame(x, y, w, h, r, t)
    return rrect(x, y, w, h, r) .. " " .. rrect_ccw(x + t, y + t, w - 2 * t, h - 2 * t, math.max(0, r - t * 0.7))
end

local function circle(cx, cy, r, ccw)
    local k = 0.55228475 * r
    if not ccw then
        return concat({
            "m ", f1(cx), " ", f1(cy - r),
            " b ", f1(cx + k), " ", f1(cy - r), " ", f1(cx + r), " ", f1(cy - k), " ", f1(cx + r), " ", f1(cy),
            " b ", f1(cx + r), " ", f1(cy + k), " ", f1(cx + k), " ", f1(cy + r), " ", f1(cx), " ", f1(cy + r),
            " b ", f1(cx - k), " ", f1(cy + r), " ", f1(cx - r), " ", f1(cy + k), " ", f1(cx - r), " ", f1(cy),
            " b ", f1(cx - r), " ", f1(cy - k), " ", f1(cx - k), " ", f1(cy - r), " ", f1(cx), " ", f1(cy - r),
        })
    else
        return concat({
            "m ", f1(cx), " ", f1(cy - r),
            " b ", f1(cx - k), " ", f1(cy - r), " ", f1(cx - r), " ", f1(cy - k), " ", f1(cx - r), " ", f1(cy),
            " b ", f1(cx - r), " ", f1(cy + k), " ", f1(cx - k), " ", f1(cy + r), " ", f1(cx), " ", f1(cy + r),
            " b ", f1(cx + k), " ", f1(cy + r), " ", f1(cx + r), " ", f1(cy + k), " ", f1(cx + r), " ", f1(cy),
            " b ", f1(cx + r), " ", f1(cy - k), " ", f1(cx + k), " ", f1(cy - r), " ", f1(cx), " ", f1(cy - r),
        })
    end
end

local function ring(cx, cy, r_out, r_in)
    return circle(cx, cy, r_out, false) .. " " .. circle(cx, cy, r_in, true)
end

-- Closed thick capsule-like bar between (x1,y1) and (x2,y2) with width w
local function bar(x1, y1, x2, y2, w)
    w = w or 2.0
    local dx, dy = x2 - x1, y2 - y1
    local len = sqrt(dx * dx + dy * dy)
    if len < 0.001 then
        return circle(x1, y1, w * 0.5)
    end
    local nx, ny = -dy / len * (w * 0.5), dx / len * (w * 0.5)
    local ex, ey = dx / len * (w * 0.35), dy / len * (w * 0.35)
    return poly({
        x1 - ex + nx, y1 - ey + ny,
        x2 + ex + nx, y2 + ey + ny,
        x2 + ex - nx, y2 + ey - ny,
        x1 - ex - nx, y1 - ey - ny,
    })
end

-- Closed thick circular arc from deg1 to deg2 (0 = right, 90 = down)
local function arc(cx, cy, r, deg1, deg2, t, steps)
    steps = steps or 12
    local half = (t or 2.0) * 0.5
    local ro, ri = r + half, math.max(0.2, r - half)
    local a1, a2 = deg1 * pi / 180, deg2 * pi / 180
    local pts = {}
    for i = 0, steps do
        local a = a1 + (a2 - a1) * (i / steps)
        pts[#pts + 1] = cx + cos(a) * ro
        pts[#pts + 1] = cy + sin(a) * ro
    end
    for i = steps, 0, -1 do
        local a = a1 + (a2 - a1) * (i / steps)
        pts[#pts + 1] = cx + cos(a) * ri
        pts[#pts + 1] = cy + sin(a) * ri
    end
    return poly(pts)
end

local function join(...)
    return concat({ ... }, " ")
end

-- Pre-built icon definitions in 0..24 ViewBox
local DEFS = {}

-- Playback controls
DEFS.play = poly({ 6.8, 4.2, 19.6, 12.0, 6.8, 19.8 })
DEFS.pause = join(rrect(5.5, 4.5, 4.6, 15.0, 1.8), rrect(13.9, 4.5, 4.6, 15.0, 1.8))
DEFS.prev = join(rrect(4.5, 5.2, 2.8, 13.6, 1.1), poly({ 18.8, 5.4, 8.8, 12.0, 18.8, 18.6 }))
DEFS.next = join(poly({ 5.2, 5.4, 15.2, 12.0, 5.2, 18.6 }), rrect(16.7, 5.2, 2.8, 13.6, 1.1))
DEFS.rewind = join(poly({ 11.8, 5.6, 3.6, 12.0, 11.8, 18.4 }), poly({ 20.4, 5.6, 12.2, 12.0, 20.4, 18.4 }))
DEFS.forward = join(poly({ 3.6, 5.6, 11.8, 12.0, 3.6, 18.4 }), poly({ 12.2, 5.6, 20.4, 12.0, 12.2, 18.4 }))
DEFS.frame_prev = join(rrect(4.2, 5.5, 2.4, 13.0, 0.9), rrect(8.4, 5.5, 2.4, 13.0, 0.9), poly({ 19.5, 5.8, 12.4, 12.0, 19.5, 18.2 }))
DEFS.frame_next = join(poly({ 4.5, 5.8, 11.6, 12.0, 4.5, 18.2 }), rrect(13.2, 5.5, 2.4, 13.0, 0.9), rrect(17.4, 5.5, 2.4, 13.0, 0.9))

-- Volume icons
local speaker = poly({ 3.2, 9.0, 7.2, 9.0, 12.2, 4.6, 12.2, 19.4, 7.2, 15.0, 3.2, 15.0 })
DEFS.vol_low = join(speaker, arc(12.2, 12.0, 3.4, -42, 42, 1.8, 8))
DEFS.vol_mid = join(speaker, arc(12.2, 12.0, 3.4, -44, 44, 1.8, 8), arc(12.2, 12.0, 6.4, -46, 46, 1.8, 10))
DEFS.vol_high = join(speaker, arc(12.2, 12.0, 3.3, -44, 44, 1.7, 8), arc(12.2, 12.0, 6.2, -48, 48, 1.7, 10), arc(12.2, 12.0, 9.1, -50, 50, 1.7, 12))
DEFS.vol_mute = join(speaker, bar(15.2, 8.8, 20.8, 15.2, 2.0), bar(20.8, 8.8, 15.2, 15.2, 2.0))

-- Window & fullscreen controls
DEFS.fullscreen = join(
    bar(4.2, 4.2, 9.5, 4.2, 2.0), bar(4.2, 4.2, 4.2, 9.5, 2.0),
    bar(19.8, 4.2, 14.5, 4.2, 2.0), bar(19.8, 4.2, 19.8, 9.5, 2.0),
    bar(4.2, 19.8, 9.5, 19.8, 2.0), bar(4.2, 19.8, 4.2, 14.5, 2.0),
    bar(19.8, 19.8, 14.5, 19.8, 2.0), bar(19.8, 19.8, 19.8, 14.5, 2.0)
)
DEFS.fullscreen_exit = join(
    bar(9.2, 9.2, 4.2, 9.2, 2.0), bar(9.2, 9.2, 9.2, 4.2, 2.0),
    bar(14.8, 9.2, 19.8, 9.2, 2.0), bar(14.8, 9.2, 14.8, 4.2, 2.0),
    bar(9.2, 14.8, 4.2, 14.8, 2.0), bar(9.2, 14.8, 9.2, 19.8, 2.0),
    bar(14.8, 14.8, 19.8, 14.8, 2.0), bar(14.8, 14.8, 14.8, 19.8, 2.0)
)
DEFS.mini = join(frame(3.0, 4.5, 18.0, 15.0, 2.6, 1.9), rrect(11.8, 11.2, 7.2, 6.2, 1.4))
DEFS.pin = join(poly({ 8.0, 4.0, 16.0, 4.0, 14.8, 10.6, 18.0, 13.4, 18.0, 15.2, 6.0, 15.2, 6.0, 13.4, 9.2, 10.6 }), rrect(11.0, 15.0, 2.0, 5.5, 0.8))
DEFS.pin_filled = join(poly({ 7.4, 3.6, 16.6, 3.6, 15.2, 10.6, 18.6, 13.4, 18.6, 15.6, 5.4, 15.6, 5.4, 13.4, 8.8, 10.6 }), rrect(10.8, 15.4, 2.4, 5.6, 1.0))
DEFS.minimize = rrect(4.8, 11.1, 14.4, 2.0, 1.0)
DEFS.maximize = frame(4.8, 4.8, 14.4, 14.4, 2.8, 1.9)
DEFS.restore = join(frame(4.2, 7.2, 12.4, 12.4, 2.4, 1.8), bar(8.2, 4.6, 19.4, 4.6, 1.8), bar(19.4, 4.6, 19.4, 15.8, 1.8))
DEFS.close = join(bar(5.8, 5.8, 18.2, 18.2, 2.1), bar(18.2, 5.8, 5.8, 18.2, 2.1))

-- Drawer tabs & media controls
DEFS.playlist = join(
    rrect(4.0, 5.6, 16.0, 2.2, 1.1),
    rrect(4.0, 10.9, 16.0, 2.2, 1.1),
    rrect(4.0, 16.2, 10.5, 2.2, 1.1),
    poly({ 16.5, 14.4, 21.0, 17.3, 16.5, 20.2 })
)
DEFS.tracks = join(
    rrect(3.5, 6.0, 17.0, 2.0, 1.0), circle(8.5, 7.0, 2.4),
    rrect(3.5, 11.0, 17.0, 2.0, 1.0), circle(15.5, 12.0, 2.4),
    rrect(3.5, 16.0, 17.0, 2.0, 1.0), circle(10.5, 17.0, 2.4)
)
DEFS.video = join(
    frame(3.0, 5.2, 18.0, 13.6, 2.8, 1.9),
    poly({ 10.0, 8.6, 15.8, 12.0, 10.0, 15.4 })
)
DEFS.tools = join(
    bar(5.5, 18.5, 14.2, 9.8, 2.6),
    arc(16.6, 7.4, 3.6, 35, 305, 2.1, 14),
    circle(5.5, 18.5, 1.5)
)
do
    -- Settings gear: ring + 8 teeth
    local parts = { ring(12.0, 12.0, 6.2, 3.2) }
    for i = 0, 7 do
        local a = i * pi / 4
        local x1 = 12.0 + cos(a) * 5.6
        local y1 = 12.0 + sin(a) * 5.6
        local x2 = 12.0 + cos(a) * 9.2
        local y2 = 12.0 + sin(a) * 9.2
        parts[#parts + 1] = bar(x1, y1, x2, y2, 2.5)
    end
    DEFS.settings = concat(parts, " ")
end
DEFS.subtitles = join(
    frame(3.0, 4.8, 18.0, 14.4, 2.8, 1.8),
    rrect(6.0, 11.4, 5.2, 1.8, 0.8),
    rrect(12.6, 11.4, 5.4, 1.8, 0.8),
    rrect(6.0, 14.6, 8.6, 1.8, 0.8),
    rrect(15.8, 14.6, 2.2, 1.8, 0.8)
)
DEFS.audio = join(
    rrect(4.2, 9.5, 2.2, 5.0, 1.1),
    rrect(8.2, 5.8, 2.2, 12.4, 1.1),
    rrect(12.2, 4.0, 2.2, 16.0, 1.1),
    rrect(16.2, 7.0, 2.2, 10.0, 1.1),
    rrect(20.0, 10.0, 2.2, 4.0, 1.1)
)
DEFS.speed = join(
    arc(12.0, 14.2, 8.2, 180, 360, 2.0, 16),
    bar(12.0, 14.4, 16.8, 9.2, 2.0),
    circle(12.0, 14.4, 2.1)
)
DEFS.camera = join(
    frame(3.0, 6.8, 18.0, 12.6, 2.8, 1.9),
    poly({ 8.2, 6.8, 9.6, 4.4, 14.4, 4.4, 15.8, 6.8 }),
    ring(12.0, 13.1, 3.6, 1.7)
)
DEFS.gif = join(
    frame(2.8, 5.2, 18.4, 13.6, 2.8, 1.9),
    circle(7.8, 12.0, 2.4),
    rrect(11.6, 9.5, 2.0, 5.0, 0.8),
    rrect(15.0, 9.5, 4.0, 1.6, 0.7),
    rrect(15.0, 9.5, 1.7, 5.0, 0.7),
    rrect(15.0, 11.7, 3.2, 1.5, 0.6)
)
DEFS.ab_loop = join(
    arc(12.0, 12.0, 7.6, 200, 345, 2.0, 12),
    poly({ 17.8, 5.6, 20.8, 9.6, 15.8, 9.8 }),
    arc(12.0, 12.0, 7.6, 20, 165, 2.0, 12),
    poly({ 6.2, 18.4, 3.2, 14.4, 8.2, 14.2 }),
    circle(12.0, 12.0, 2.0)
)
DEFS.info = join(
    ring(12.0, 12.0, 9.0, 7.1),
    circle(12.0, 7.6, 1.3),
    rrect(10.9, 10.5, 2.2, 6.4, 1.0)
)

-- File, folder, link, playlist utilities
DEFS.folder = join(
    poly({ 3.0, 6.2, 9.6, 6.2, 11.6, 8.2, 21.0, 8.2, 21.0, 18.8, 3.0, 18.8 }),
    rrect_ccw(5.0, 10.2, 14.0, 6.6, 1.0)
)
DEFS.file = join(
    poly({ 5.2, 3.2, 14.2, 3.2, 18.8, 7.8, 18.8, 20.8, 5.2, 20.8 }),
    poly({ 7.2, 5.2, 7.2, 18.8, 16.8, 18.8, 16.8, 9.0, 13.0, 9.0, 13.0, 5.2 })
)
DEFS.link = join(
    frame(3.2, 8.5, 10.4, 7.0, 3.5, 1.9),
    frame(10.4, 8.5, 10.4, 7.0, 3.5, 1.9)
)
DEFS.trash = join(
    rrect(4.2, 5.8, 15.6, 2.0, 0.9),
    rrect(9.0, 3.5, 6.0, 2.0, 0.9),
    frame(6.0, 8.2, 12.0, 12.4, 1.8, 1.8),
    rrect(9.4, 10.8, 1.6, 7.0, 0.7),
    rrect(13.0, 10.8, 1.6, 7.0, 0.7)
)
DEFS.refresh = join(
    arc(12.0, 12.0, 7.6, 45, 330, 2.0, 16),
    poly({ 19.6, 4.4, 20.4, 10.2, 14.8, 9.2 })
)
DEFS.reset = join(
    arc(12.0, 12.0, 7.6, -150, 135, 2.0, 16),
    poly({ 4.4, 4.4, 3.6, 10.2, 9.2, 9.2 })
)
-- Home: roof apex → eaves → walls, with a door notch cut out of the base
DEFS.home = poly({ 12.0, 3.0, 21.0, 10.4, 21.0, 20.6, 16.2, 20.6, 16.2, 14.2,
                   7.8, 14.2, 7.8, 20.6, 3.0, 20.6, 3.0, 10.4 })

-- Loop & shuffle modes
DEFS.loop_off = join(
    rrect(4.0, 7.5, 14.5, 2.0, 1.0),
    poly({ 16.4, 4.8, 21.0, 8.5, 16.4, 12.2 }),
    rrect(5.5, 14.5, 14.5, 2.0, 1.0),
    poly({ 7.6, 11.8, 3.0, 15.5, 7.6, 19.2 })
)
DEFS.loop_all = join(
    bar(4.5, 7.6, 17.5, 7.6, 2.0), bar(4.5, 7.6, 4.5, 11.6, 2.0),
    poly({ 16.4, 4.4, 20.8, 7.6, 16.4, 10.8 }),
    bar(19.5, 16.4, 6.5, 16.4, 2.0), bar(19.5, 16.4, 19.5, 12.4, 2.0),
    poly({ 7.6, 13.2, 3.2, 16.4, 7.6, 19.6 })
)
DEFS.loop_one = join(
    DEFS.loop_all,
    rrect(11.1, 9.2, 1.9, 5.6, 0.8)
)
DEFS.shuffle = join(
    bar(3.6, 7.0, 9.0, 7.0, 2.0), bar(9.0, 7.0, 15.2, 17.0, 2.0), bar(15.2, 17.0, 18.6, 17.0, 2.0),
    poly({ 17.0, 14.2, 21.2, 17.0, 17.0, 19.8 }),
    bar(3.6, 17.0, 9.0, 17.0, 2.0), bar(9.0, 17.0, 15.2, 7.0, 2.0), bar(15.2, 7.0, 18.6, 7.0, 2.0),
    poly({ 17.0, 4.2, 21.2, 7.0, 17.0, 9.8 })
)

-- Video geometry & effects
DEFS.aspect = join(
    frame(2.8, 5.2, 18.4, 13.6, 2.4, 1.9),
    bar(6.2, 8.6, 9.5, 8.6, 1.7), bar(6.2, 8.6, 6.2, 11.6, 1.7),
    bar(17.8, 15.4, 14.5, 15.4, 1.7), bar(17.8, 15.4, 17.8, 12.4, 1.7)
)
DEFS.rotate = join(
    arc(12.0, 12.4, 7.4, 30, 300, 2.0, 16),
    poly({ 16.2, 3.6, 19.8, 8.8, 13.8, 9.2 })
)
DEFS.flip_h = join(
    rrect(11.2, 4.2, 1.6, 15.6, 0.8),
    poly({ 3.4, 12.0, 9.2, 6.4, 9.2, 17.6 }),
    poly({ 20.6, 12.0, 14.8, 6.4, 14.8, 17.6 })
)
DEFS.wave = join(
    rrect(3.2, 10.6, 2.2, 2.8, 1.1),
    rrect(6.8, 7.4, 2.2, 9.2, 1.1),
    rrect(10.9, 4.2, 2.2, 15.6, 1.1),
    rrect(15.0, 7.0, 2.2, 10.0, 1.1),
    rrect(18.6, 9.8, 2.2, 4.4, 1.1)
)
DEFS.music = join(
    rrect(9.4, 5.2, 2.1, 11.4, 0.9),
    rrect(17.2, 4.0, 2.1, 10.8, 0.9),
    poly({ 9.4, 5.2, 19.3, 3.8, 19.3, 6.4, 9.4, 7.8 }),
    circle(8.0, 16.8, 2.8),
    circle(15.8, 15.2, 2.8)
)

-- High-quality audio controls (same closed 0..24 filled-contour language)
DEFS.headphones = join(
    arc(12.0, 13.0, 8.0, 180, 360, 2.2, 18),
    rrect(3.4, 12.6, 3.8, 7.6, 1.7),
    rrect(16.8, 12.6, 3.8, 7.6, 1.7)
)
DEFS.equalizer = join(
    rrect(4.2, 12.0, 2.2, 8.0, 1.1),
    rrect(8.1, 7.0, 2.2, 13.0, 1.1),
    rrect(12.0, 4.0, 2.2, 16.0, 1.1),
    rrect(15.9, 8.5, 2.2, 11.5, 1.1),
    rrect(19.8, 11.0, 2.2, 9.0, 1.1)
)
DEFS.shield = poly({
    12.0, 2.8, 19.4, 5.9, 19.4, 11.1, 17.5, 15.5, 14.6, 18.8,
    12.0, 20.8, 9.4, 18.8, 6.5, 15.5, 4.6, 11.1, 4.6, 5.9
})

-- UI micro icons
DEFS.check = join(bar(4.8, 12.5, 9.8, 17.5, 2.3), bar(9.8, 17.5, 19.4, 6.8, 2.3))
DEFS.chevron_right = join(bar(9.0, 5.6, 15.6, 12.0, 2.1), bar(15.6, 12.0, 9.0, 18.4, 2.1))
DEFS.chevron_down = join(bar(5.6, 9.0, 12.0, 15.6, 2.1), bar(12.0, 15.6, 18.4, 9.0, 2.1))
DEFS.plus = join(rrect(4.6, 10.9, 14.8, 2.2, 1.1), rrect(10.9, 4.6, 2.2, 14.8, 1.1))
DEFS.minus = rrect(4.6, 10.9, 14.8, 2.2, 1.1)
DEFS.sparkles = join(
    poly({ 11.0, 2.6, 13.0, 9.0, 19.4, 11.0, 13.0, 13.0, 11.0, 19.4, 9.0, 13.0, 2.6, 11.0, 9.0, 9.0 }),
    poly({ 18.6, 14.4, 19.4, 16.8, 21.8, 17.6, 19.4, 18.4, 18.6, 20.8, 17.8, 18.4, 15.4, 17.6, 17.8, 16.8 })
)

-- Web直连功能专属图标（弹幕 / 弹幕设置 / 章节 / 清晰度 / 账号）
DEFS.danmaku = join(
    frame(2.4, 4.2, 19.2, 15.6, 3.0, 1.9),
    rrect(8.6, 7.2, 10.0, 2.2, 1.1),
    rrect(5.2, 10.9, 9.8, 2.2, 1.1),
    rrect(9.8, 14.6, 8.8, 2.2, 1.1)
)
DEFS.danmaku_settings = join(
    rrect(3.2, 4.8, 9.4, 2.0, 1.0),
    rrect(14.4, 4.8, 6.4, 2.0, 1.0),
    rrect(3.2, 11.1, 17.6, 1.8, 0.9), circle(15.4, 12.0, 2.4),
    rrect(3.2, 17.3, 17.6, 1.8, 0.9), circle(8.6, 18.2, 2.4)
)
DEFS.chapters = join(
    rrect(4.2, 6.0, 1.2, 12.0, 0.6),
    circle(4.8, 6.0, 1.9),
    circle(4.8, 12.0, 1.9),
    circle(4.8, 18.0, 1.9),
    rrect(9.2, 4.9, 11.4, 2.2, 1.1),
    rrect(9.2, 10.9, 9.2, 2.2, 1.1),
    rrect(9.2, 16.9, 11.4, 2.2, 1.1)
)
DEFS.quality = join(
    frame(2.4, 4.6, 19.2, 14.8, 3.0, 1.8),
    rrect(5.8, 8.2, 1.7, 7.6, 0.5),
    rrect(9.5, 8.2, 1.7, 7.6, 0.5),
    rrect(6.8, 11.1, 3.4, 1.7, 0.4),
    poly({ 12.8, 8.2, 16.0, 8.2, 18.2, 10.2, 18.2, 13.8, 16.0, 15.8, 12.8, 15.8 }),
    poly({ 14.5, 9.8, 14.5, 14.2, 15.7, 14.2, 16.6, 13.2, 16.6, 10.8, 15.7, 9.8 })
)
-- CC: rounded frame matching `quality`, with two crisp "C" glyphs inside
DEFS.cc = join(
    frame(2.4, 4.6, 19.2, 14.8, 3.0, 1.8),
    arc(8.4, 12.0, 3.0, 46, 314, 1.7, 12),
    arc(15.6, 12.0, 3.0, 46, 314, 1.7, 12)
)
DEFS.account = join(
    circle(12.0, 7.6, 3.7),
    "m 4.4 19.8 b 4.4 15.0 7.6 13.0 12.0 13.0 b 16.4 13.0 19.6 15.0 19.6 19.8 b 19.6 20.6 19.0 21.0 18.2 21.0 l 5.8 21.0 b 5.0 21.0 4.4 20.6 4.4 19.8"
)

-- Pre-tokenize each definition once for ultra-fast scaling & translation
local TOKEN_CACHE = {}

local function get_tokens(name)
    local cached = TOKEN_CACHE[name]
    if cached then
        return cached
    end
    local raw = DEFS[name]
    if not raw then
        return nil
    end
    local toks = {}
    for tok in raw:gmatch("%S+") do
        local num = tonumber(tok)
        if num ~= nil then
            toks[#toks + 1] = num
        else
            toks[#toks + 1] = tok
        end
    end
    TOKEN_CACHE[name] = toks
    return toks
end

local function alpha_hex(a01)
    a01 = a01 or 1.0
    if a01 < 0 then a01 = 0 elseif a01 > 1 then a01 = 1 end
    return fmt("%02X", floor((1 - a01) * 255 + 0.5))
end

local function transform_path(toks, ox, oy, scale)
    local out = {}
    local is_x = true
    for i = 1, #toks do
        local v = toks[i]
        if type(v) == "string" then
            out[#out + 1] = v
            is_x = true
        else
            if is_x then
                out[#out + 1] = fmt("%.1f", ox + v * scale)
            else
                out[#out + 1] = fmt("%.1f", oy + v * scale)
            end
            is_x = not is_x
        end
    end
    return concat(out, " ")
end

function icons.exists(name)
    return DEFS[name] ~= nil
end

function icons.names()
    local list = {}
    for k in pairs(DEFS) do
        list[#list + 1] = k
    end
    table.sort(list)
    return list
end

-- Lightweight bounded render cache to avoid per-frame string allocation / GC churn
local RENDER_CACHE = {}
local RENDER_CACHE_COUNT = 0

function icons.render(name, cx, cy, size, color_bgr, alpha01, clip)
    local toks = get_tokens(name)
    if not toks then
        return ""
    end
    size = size or 20
    local qx = floor(cx * 2 + 0.5) * 0.5
    local qy = floor(cy * 2 + 0.5) * 0.5
    local qs = floor(size * 2 + 0.5) * 0.5
    local ahex = alpha_hex(alpha01)
    local col = color_bgr or "FFFFFF"
    local cstr = clip or ""
    local key = name .. "|" .. qx .. "|" .. qy .. "|" .. qs .. "|" .. col .. "|" .. ahex .. "|" .. cstr
    local hit = RENDER_CACHE[key]
    if hit then
        return hit
    end

    local scale = qs / 24.0
    local ox = qx - qs * 0.5
    local oy = qy - qs * 0.5
    local path = transform_path(toks, ox, oy, scale)
    local clip_tag = clip and ("\\clip(" .. clip .. ")") or ""
    local res = fmt("{\\an7\\pos(0,0)\\bord0\\shad0%s\\1c&H%s&\\1a&H%s&\\p1}%s{\\p0}", clip_tag, col, ahex, path)

    if RENDER_CACHE_COUNT >= 320 then
        RENDER_CACHE = {}
        RENDER_CACHE_COUNT = 0
    end
    RENDER_CACHE[key] = res
    RENDER_CACHE_COUNT = RENDER_CACHE_COUNT + 1
    return res
end

return icons
