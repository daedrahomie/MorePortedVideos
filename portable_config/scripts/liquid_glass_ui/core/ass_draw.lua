--[[
  core/ass_draw.lua
  LiquidGlass-MPV — ASS vector drawing + text layout engine.

  Everything this module emits is a *complete* ASS event body (no timing, no
  "Dialogue:" prefix), ready to be concatenated with "\n" into an
  `ass-events` OSD overlay:

      local d = ass_draw.new()
      d:glass_fallback(x, y, w, h, r, 0.9, state)
      d:text(x, y, "Hello", { size = 22 })
      overlay.data = d:build()

  Geometry note
  -------------
  libass maps `\p1` path units 1:1 onto script pixels (`ass_render.c`:
  `scale.x = info->scale_x * w * screen_scale_x / par_scale_x` — the font size
  is *not* part of the drawing scale). Every shape here therefore uses
  `\an7\pos(0,0)` plus absolute pixel coordinates, which gives pixel-exact
  placement with zero alignment drift.

  Runtime: mpv Lua (Lua 5.1 / LuaJIT) — no `//`, no bitwise ops, no goto.
]]

local M = {}

local floor, min, max, abs, sqrt = math.floor, math.min, math.max, math.abs, math.sqrt
local fmt, concat = string.format, table.concat

-- ---------------------------------------------------------------------------
-- Theme dependency (defensive: also works when loaded as `theme`)
-- ---------------------------------------------------------------------------

local theme
do
    local ok, mod = pcall(require, "core.theme")
    if not ok or type(mod) ~= "table" then
        ok, mod = pcall(require, "theme")
    end
    if ok and type(mod) == "table" then theme = mod end
end
if not theme then
    theme = {
        font_ui            = "HarmonyOS Sans SC",
        text_primary       = "FFFFFF",
        glass_fallback_bg  = "1C1410",
        glass_rim          = "FFFFFF",
    }
end

local function clamp(v, lo, hi)
    v = tonumber(v) or 0
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function num(v, default)
    v = tonumber(v)
    if not v or v ~= v then return default end
    return v
end

-- ---------------------------------------------------------------------------
-- Formatting helpers
-- ---------------------------------------------------------------------------

--- "%.1f" without ever producing "-0.0".
local function f1(v)
    local s = fmt("%.1f", num(v, 0))
    if s == "-0.0" then return "0.0" end
    return s
end

local function iround(v)
    local n = num(v, 0)
    if n < 0 then n = n - 0.5 else n = n + 0.5 end
    return floor(n)
end

local function clip_tag(clip)
    if type(clip) ~= "table" then return "" end
    local x1 = num(clip.x1 or clip[1] or clip.x, nil)
    local y1 = num(clip.y1 or clip[2] or clip.y, nil)
    local x2 = num(clip.x2 or clip[3], nil)
    local y2 = num(clip.y2 or clip[4], nil)
    if not (x1 and y1 and x2 and y2) then return "" end
    if x2 < x1 then x1, x2 = x2, x1 end
    if y2 < y1 then y1, y2 = y2, y1 end
    return fmt("\\clip(%d,%d,%d,%d)", iround(x1), iround(y1), iround(x2), iround(y2))
end

--- Build a rectangle clip table from four numbers.
function M.clip(x1, y1, x2, y2)
    return { x1 = x1, y1 = y1, x2 = x2, y2 = y2 }
end

-- ---------------------------------------------------------------------------
-- Static helpers
-- ---------------------------------------------------------------------------

--- ASS alpha byte from an opacity 0..1 (1.0 -> "00" opaque, 0.0 -> "FF" clear).
function M.alpha_hex(a01)
    local a = clamp(num(a01, 1.0), 0, 1)
    return fmt("%02X", floor((1 - a) * 255 + 0.5))
end

--- Escape user supplied text so it can never open an ASS override block.
function M.escape(str)
    if str == nil then return "" end
    local s = tostring(str)
    -- 1. Flatten real line breaks: ASS renders one event per overlay line.
    s = s:gsub("\r\n", " "):gsub("\r", " "):gsub("\n", " ")
    -- 2. Escape the two ASS control characters, then the override delimiters.
    s = s:gsub("\\", "\\\239\187\191") -- neutralises user supplied \N / \n / \h without doubling backslashes
    s = s:gsub("{", "\\{")
    s = s:gsub("}", "\\}")
    return s
end

--- Seconds -> "MM:SS" or "H:MM:SS". nil / NaN / negative -> "00:00".
function M.fmt_time(sec)
    sec = tonumber(sec)
    if not sec or sec ~= sec or sec < 0 or sec == math.huge then
        return "00:00"
    end
    local total = floor(sec)
    local h = floor(total / 3600)
    local m = floor((total % 3600) / 60)
    local s = total % 60
    if h > 0 then
        return fmt("%d:%02d:%02d", h, m, s)
    end
    return fmt("%02d:%02d", m, s)
end

-- --- UTF-8 ------------------------------------------------------------------

--- Decode one UTF-8 sequence starting at byte index `i`.
--- @return codepoint, next_byte_index, byte_length
local function decode_utf8(s, i)
    local n = #s
    local b = s:byte(i)
    if not b then return nil, i, 0 end
    if b < 0x80 then return b, i + 1, 1 end

    local len, cp
    if b >= 0xF0 and b <= 0xF4 then
        len, cp = 4, b - 0xF0
    elseif b >= 0xE0 then
        len, cp = 3, b - 0xE0
    elseif b >= 0xC0 then
        len, cp = 2, b - 0xC0
    else
        return b, i + 1, 1          -- stray continuation byte
    end

    if i + len - 1 > n then return b, i + 1, 1 end
    for k = 1, len - 1 do
        local cb = s:byte(i + k)
        if not cb or cb < 0x80 or cb > 0xBF then
            return b, i + 1, 1      -- malformed: consume a single byte
        end
        cp = cp * 64 + (cb - 0x80)
    end
    return cp, i + len, len
end

M.decode_utf8 = decode_utf8

--- True for East-Asian wide / emoji code points (counted at ~0.98 em).
local function is_wide(cp)
    if cp < 0x1100 then return false end
    return (cp >= 0x1100 and cp <= 0x115F)      -- Hangul Jamo
        or (cp >= 0x2E80 and cp <= 0x303E)      -- CJK radicals, punctuation
        or (cp >= 0x3041 and cp <= 0x33FF)      -- Kana, CJK compat
        or (cp >= 0x3400 and cp <= 0x4DBF)      -- CJK ext A
        or (cp >= 0x4E00 and cp <= 0x9FFF)      -- CJK unified
        or (cp >= 0xA000 and cp <= 0xA4CF)      -- Yi
        or (cp >= 0xAC00 and cp <= 0xD7A3)      -- Hangul syllables
        or (cp >= 0xF900 and cp <= 0xFAFF)      -- CJK compat ideographs
        or (cp >= 0xFE30 and cp <= 0xFE6F)      -- CJK compat forms
        or (cp >= 0xFF00 and cp <= 0xFF60)      -- fullwidth forms
        or (cp >= 0xFFE0 and cp <= 0xFFE6)      -- fullwidth signs
        or (cp >= 0x1F300 and cp <= 0x1F9FF)    -- emoji
        or (cp >= 0x20000 and cp <= 0x3FFFD)    -- CJK ext B+
end

--- Rough advance width of a single code point, calibrated to libass Microsoft YaHei UI.
local function char_em(cp, nbytes)
    if cp < 0x20 then return 0 end
    if cp < 0x7F then return 0.48 end           -- ASCII
    if is_wide(cp) then return 0.85 end         -- CJK / emoji
    if nbytes >= 3 then return 0.78 end         -- other multibyte scripts
    return 0.50                                 -- Latin-1 / Cyrillic / Greek
end

local function effective_fs(font_size)
    local fs = num(font_size, 16)
    if fs <= 0 then fs = 16 end
    local boost = num(theme.font_boost, 1.0)
    if boost < 0.5 or boost > 3.0 then boost = 1.0 end
    return fs * boost
end

--- UTF-8 aware pixel width estimator.
function M.estimate_text_width(str, font_size)
    if str == nil then return 0 end
    local s = tostring(str)
    local fs = effective_fs(font_size)
    local total = 0
    local i, n = 1, #s
    while i <= n do
        local cp, ni, nb = decode_utf8(s, i)
        if not cp then break end
        total = total + char_em(cp, nb or 1)
        i = ni
    end
    return total * fs
end

--- UTF-8 safe truncation. Never splits a multi-byte sequence; appends "...".
function M.truncate(str, max_px, font_size)
    if str == nil then return "" end
    local s = tostring(str)
    local fs = num(font_size, 16)
    if fs <= 0 then fs = 16 end
    local limit = tonumber(max_px)
    if not limit or limit <= 0 or limit ~= limit then return s end
    if M.estimate_text_width(s, fs) <= limit then return s end

    local ell = "..."
    local budget = limit - M.estimate_text_width(ell, fs)
    if budget <= 0 then return ell end

    local efs = effective_fs(fs)
    local out, used = {}, 0
    local i, n = 1, #s
    while i <= n do
        local cp, ni, nb = decode_utf8(s, i)
        if not cp then break end
        local w = char_em(cp, nb or 1) * efs
        if used + w > budget then break end
        used = used + w
        out[#out + 1] = s:sub(i, ni - 1)
        i = ni
    end
    if #out == 0 then return ell end
    return concat(out) .. ell
end

--- True for code points that are reasonable soft line-break positions.
local function is_soft_break(cp)
    return cp == 0x20 or cp == 0x5F or cp == 0x2D or cp == 0x2E
        or cp == 0x5D or cp == 0x29 or cp == 0x2F or cp == 0x5C
        or cp == 0xFF0C or cp == 0x3001
end

--- UTF-8 aware pixel-width text wrapping.
--- Splits on explicit newlines and soft-wraps overlong paragraphs to `max_px`.
--- @return table array of wrapped lines (at least { "" })
function M.wrap_text(str, max_px, font_size)
    if str == nil then return { "" } end
    local s = tostring(str)
    if s == "" then return { "" } end

    local fs = num(font_size, 16)
    if fs <= 0 then fs = 16 end
    local limit = tonumber(max_px)
    if not limit or limit <= 0 or limit ~= limit then limit = nil end
    local efs = effective_fs(fs)

    local normalized = s:gsub("\r\n", "\n"):gsub("\r", "")
    local paras = {}
    do
        local start = 1
        local n = #normalized
        while true do
            local nl = normalized:find("\n", start, true)
            if not nl then
                paras[#paras + 1] = normalized:sub(start, n)
                break
            end
            paras[#paras + 1] = normalized:sub(start, nl - 1)
            start = nl + 1
        end
    end
    if #paras > 1 and paras[#paras] == "" then
        paras[#paras] = nil
    end

    if not limit then
        if #paras == 0 then return { "" } end
        return paras
    end

    local out = {}
    for p = 1, #paras do
        local para = paras[p]
        local plen = #para
        if plen == 0 then
            out[#out + 1] = ""
        else
            local line_start = 1
            local used = 0
            local soft_byte_end = nil
            local soft_w = 0
            local i = 1

            while i <= plen do
                local cp, ni, nb = decode_utf8(para, i)
                if not cp then break end
                local cw = char_em(cp, nb or 1) * efs

                if used + cw > limit and i > line_start then
                    local break_at
                    if soft_byte_end and soft_byte_end > line_start
                        and soft_w >= used * 0.70 then
                        break_at = soft_byte_end
                    else
                        break_at = i
                    end
                    out[#out + 1] = para:sub(line_start, break_at - 1)
                    line_start = break_at
                    -- Trim leading ASCII spaces on wrapped continuation lines.
                    while line_start <= plen and para:byte(line_start) == 0x20 do
                        line_start = line_start + 1
                    end
                    i = line_start
                    used = 0
                    soft_byte_end = nil
                    soft_w = 0
                else
                    used = used + cw
                    if is_soft_break(cp) then
                        soft_byte_end = ni
                        soft_w = used
                    end
                    i = ni
                end
            end

            if line_start <= plen then
                out[#out + 1] = para:sub(line_start, plen)
            elseif #out == 0 then
                out[#out + 1] = ""
            end
        end
    end

    if #out == 0 then out[1] = "" end
    return out
end

-- ---------------------------------------------------------------------------
-- Vector paths
-- ---------------------------------------------------------------------------

--- Exact rounded-rectangle path using cubic Bezier corner arcs (`b` command).
--- @return string ASS drawing path (coordinates with one decimal)
function M.round_rect_path(x, y, w, h, r)
    x, y = num(x, 0), num(y, 0)
    w, h = num(w, 0), num(h, 0)
    if w < 0 then x = x + w; w = -w end
    if h < 0 then y = y + h; h = -h end

    local rr = num(r, 0)
    if rr < 0 then rr = 0 end
    rr = min(rr, w * 0.5, h * 0.5)

    if rr <= 0.05 then
        return table.concat({
            "m", f1(x), f1(y),
            "l", f1(x + w), f1(y),
            "l", f1(x + w), f1(y + h),
            "l", f1(x), f1(y + h),
        }, " ")
    end

    local k = 0.55228475 * rr
    local x0, y0 = x, y
    local x1, y1 = x + w, y + h

    return table.concat({
        "m", f1(x0 + rr), f1(y0),

        "l", f1(x1 - rr), f1(y0),
        "b", f1(x1 - rr + k), f1(y0), f1(x1), f1(y0 + rr - k), f1(x1), f1(y0 + rr),

        "l", f1(x1), f1(y1 - rr),
        "b", f1(x1), f1(y1 - rr + k), f1(x1 - rr + k), f1(y1), f1(x1 - rr), f1(y1),

        "l", f1(x0 + rr), f1(y1),
        "b", f1(x0 + rr - k), f1(y1), f1(x0), f1(y1 - rr + k), f1(x0), f1(y1 - rr),

        "l", f1(x0), f1(y0 + rr),
        "b", f1(x0), f1(y0 + rr - k), f1(x0 + rr - k), f1(y0), f1(x0 + rr), f1(y0),
    }, " ")
end

--- Exact circle path built from four cubic Bezier quadrants.
function M.circle_path(cx, cy, r)
    cx, cy = num(cx, 0), num(cy, 0)
    local rr = num(r, 0)
    if rr <= 0 then return "m " .. f1(cx) .. " " .. f1(cy) end
    local k = 0.55228475 * rr
    return table.concat({
        "m", f1(cx), f1(cy - rr),
        "b", f1(cx + k), f1(cy - rr), f1(cx + rr), f1(cy - k), f1(cx + rr), f1(cy),
        "b", f1(cx + rr), f1(cy + k), f1(cx + k), f1(cy + rr), f1(cx), f1(cy + rr),
        "b", f1(cx - k), f1(cy + rr), f1(cx - rr), f1(cy + k), f1(cx - rr), f1(cy),
        "b", f1(cx - rr), f1(cy - k), f1(cx - k), f1(cy - rr), f1(cx), f1(cy - rr),
    }, " ")
end

-- ---------------------------------------------------------------------------
-- Builder
-- ---------------------------------------------------------------------------

local Builder = {}
Builder.__index = Builder

function M.new()
    return setmetatable({ lines = {}, n = 0 }, Builder)
end

function Builder:_push(line)
    if type(line) == "string" and #line > 0 then
        self.n = self.n + 1
        self.lines[self.n] = line
    end
    return self
end

--- Append a fully formed ASS event body.
function Builder:raw(line)
    return self:_push(line)
end

function Builder:build()
    return concat(self.lines, "\n")
end

function Builder:count()
    return self.n
end

--- Common override block for a filled drawing at absolute coordinates.
local function fill_tag(color_bgr, alpha01, clip, extra)
    local tag = "{\\an7\\pos(0,0)\\p1\\bord0\\shad0"
        .. "\\1c&H" .. tostring(color_bgr or "FFFFFF") .. "&"
        .. "\\1a&H" .. M.alpha_hex(alpha01) .. "&"
    tag = tag .. clip_tag(clip)
    if extra and #extra > 0 then tag = tag .. extra end
    return tag .. "}"
end

--- Override block for an outlined (stroke) drawing: invisible fill + \bord.
local function stroke_tag(border_w, border_bgr, border_alpha01, clip)
    local tag = "{\\an7\\pos(0,0)\\p1\\shad0"
        .. "\\1a&HFF&"
        .. "\\bord" .. f1(border_w)
        .. "\\3c&H" .. tostring(border_bgr or "FFFFFF") .. "&"
        .. "\\3a&H" .. M.alpha_hex(border_alpha01) .. "&"
    tag = tag .. clip_tag(clip)
    return tag .. "}"
end

local END_TAG = "{\\p0}"

-- --- solid rectangles -------------------------------------------------------

function Builder:rect(x, y, w, h, color_bgr, alpha01, clip)
    x, y = num(x, 0), num(y, 0)
    w, h = num(w, 0), num(h, 0)
    if w < 0 then x = x + w; w = -w end
    if h < 0 then y = y + h; h = -h end
    if w <= 0 or h <= 0 then return self end
    if num(alpha01, 1) <= 0 then return self end

    local path = concat({
        "m", f1(x), f1(y),
        "l", f1(x + w), f1(y),
        "l", f1(x + w), f1(y + h),
        "l", f1(x), f1(y + h),
    }, " ")
    return self:_push(fill_tag(color_bgr, alpha01, clip) .. path .. END_TAG)
end

-- --- rounded rectangles (fill + optional border) ----------------------------

function Builder:round_rect(x, y, w, h, r, color_bgr, alpha01, border_w,
                            border_bgr, border_alpha01, clip)
    x, y = num(x, 0), num(y, 0)
    w, h = num(w, 0), num(h, 0)
    if w < 0 then x = x + w; w = -w end
    if h < 0 then y = y + h; h = -h end
    if w <= 0 or h <= 0 then return self end

    local bw = num(border_w, 0)
    local a = num(alpha01, 1)
    local path = M.round_rect_path(x, y, w, h, num(r, 0))

    -- Fill: skipped when fully transparent. With `bw > 0` and `a <= 0` this
    -- degenerates into a border-only surface, exactly as specified.
    if a > 0 then
        self:_push(fill_tag(color_bgr, a, clip) .. path .. END_TAG)
    end

    if bw > 0 then
        local ba = border_alpha01
        if ba == nil then ba = a end
        if num(ba, 1) > 0 then
            self:_push(stroke_tag(bw, border_bgr or color_bgr, ba, clip) .. path .. END_TAG)
        end
    end

    return self
end

-- --- circles ----------------------------------------------------------------

function Builder:circle(cx, cy, r, color_bgr, alpha01, border_w, border_bgr,
                        border_alpha01, clip)
    local rr = num(r, 0)
    if rr <= 0 then return self end
    local path = M.circle_path(cx, cy, rr)
    local a = num(alpha01, 1)

    if a > 0 then
        self:_push(fill_tag(color_bgr, a, clip) .. path .. END_TAG)
    end

    local bw = num(border_w, 0)
    if bw > 0 then
        local ba = border_alpha01
        if ba == nil then ba = a end
        if num(ba, 1) > 0 then
            self:_push(stroke_tag(bw, border_bgr or color_bgr, ba, clip) .. path .. END_TAG)
        end
    end
    return self
end

-- --- capsules ---------------------------------------------------------------

function Builder:pill(x, y, w, h, color_bgr, alpha01, border_w, border_bgr,
                      border_alpha01, clip)
    local r = min(abs(num(w, 0)), abs(num(h, 0))) * 0.5
    return self:round_rect(x, y, w, h, r, color_bgr, alpha01, border_w,
                           border_bgr, border_alpha01, clip)
end

-- --- Liquid Glass fallback --------------------------------------------------

--- Dark translucent Liquid Glass surface, used ONLY where the GPU shader
--- cannot reach: i.e. inside the letterbox margins, or everywhere when GPU
--- glass is disabled.
---
--- CRITICAL: when the rect sits completely inside the video region and the GPU
--- glass is active, no opaque fill is emitted at all (that would hide the real
--- refraction) — only a razor-thin inner top highlight.
function Builder:glass_fallback(x, y, w, h, r, alpha01, state)
    x, y = num(x, 0), num(y, 0)
    w, h = num(w, 0), num(h, 0)
    if w < 0 then x = x + w; w = -w end
    if h < 0 then y = y + h; h = -h end
    if w <= 0 or h <= 0 then return self end

    local a = num(alpha01, 1)
    if a <= 0 then return self end

    state = state or {}
    local sw = num(state.w, 1920)
    local sh = num(state.h, 1080)
    local ml = num(state.ml, 0)
    local mt = num(state.mt, 0)
    local mr = num(state.mr, 0)
    local mb = num(state.mb, 0)

    local vx1, vy1 = ml, mt
    local vx2, vy2 = sw - mr, sh - mb

    local gpu = (state.gpu_glass_active ~= false)
        and (vx2 > vx1 + 0.5) and (vy2 > vy1 + 0.5)

    local bg = theme.glass_fallback_bg or "1C1410"
    local rim = theme.glass_rim or "FFFFFF"

    -- --- 1. GPU glass disabled entirely: paint the whole surface ------------
    if not gpu then
        self:round_rect(x, y, w, h, r, bg, 0.72 * a, 1, rim, 0.24 * a)
        return self
    end

    -- --- 2. Fully inside the video region: GPU shader renders the complete
    --        physical specular rim and curved bezel (never emit a flat ASS bar
    --        that would stick out past rounded corners).
    if x >= vx1 - 0.01 and y >= vy1 - 0.01
        and (x + w) <= vx2 + 0.01 and (y + h) <= vy2 + 0.01 then
        return self
    end

    -- --- 3. Straddles the letterbox: paint only the margin strips, clipped so
    --        every video-area pixel keeps the pure GPU refracted glass.
    local strips = {
        { 0,   0,   sw,      vy1,              },
        { 0,   vy2, sw,      sh - vy2,         },
        { 0,   vy1, vx1,     vy2 - vy1,        },
        { vx2, vy1, sw - vx2, vy2 - vy1,       },
    }

    for i = 1, #strips do
        local st = strips[i]
        local sx, sy, swd, shd = st[1], st[2], st[3], st[4]
        if swd > 0.5 and shd > 0.5 then
            local ix1 = max(x, sx)
            local iy1 = max(y, sy)
            local ix2 = min(x + w, sx + swd)
            local iy2 = min(y + h, sy + shd)
            if (ix2 - ix1) > 0.5 and (iy2 - iy1) > 0.5 then
                local clip = { x1 = ix1, y1 = iy1, x2 = ix2, y2 = iy2 }
                self:round_rect(x, y, w, h, r, bg, 0.72 * a, 1, rim, 0.24 * a, clip)
            end
        end
    end

    return self
end

-- --- lines ------------------------------------------------------------------

--- Straight line segment rendered as a closed quad (no rotation tags needed,
--- so it stays pixel exact and works with any thickness).
function Builder:line(x1, y1, x2, y2, thickness, color_bgr, alpha01, clip)
    x1, y1 = num(x1, 0), num(y1, 0)
    x2, y2 = num(x2, 0), num(y2, 0)
    local t = num(thickness, 1)
    if t <= 0 then return self end
    local a = num(alpha01, 1)
    if a <= 0 then return self end

    local dx, dy = x2 - x1, y2 - y1
    local len = sqrt(dx * dx + dy * dy)
    if len < 0.0001 then return self end

    local ux, uy = dx / len, dy / len
    local px, py = -uy * t * 0.5, ux * t * 0.5

    local path = concat({
        "m", f1(x1 + px), f1(y1 + py),
        "l", f1(x2 + px), f1(y2 + py),
        "l", f1(x2 - px), f1(y2 - py),
        "l", f1(x1 - px), f1(y1 - py),
    }, " ")
    return self:_push(fill_tag(color_bgr, a, clip) .. path .. END_TAG)
end

-- --- text -------------------------------------------------------------------

--- opts = {
---   size = 16, font = theme.font_ui, color = theme.text_primary, alpha = 1.0,
---   align = 7, bold = false, shadow = 0.6, clip = nil, max_w = nil,
---   spacing = nil, italic = false,
--- }
function Builder:text(x, y, str, opts)
    opts = opts or {}
    if str == nil then return self end

    local raw_size = num(opts.size, 16)
    if raw_size <= 0 then raw_size = 16 end
    local size = effective_fs(raw_size)
    local font
    if not opts.keep_font and type(theme.ui_font_override) == "string" and theme.ui_font_override ~= "" then
        font = theme.ui_font_override
    else
        font = opts.font or theme.font_ui or "HarmonyOS Sans SC"
    end
    local fe = opts.charset
    if fe == nil then fe = theme.ui_charset end
    fe = tonumber(fe)
    local fe_tag = ""
    if fe and fe >= 0 and fe <= 255 and iround(fe) ~= 1 then
        fe_tag = "\\fe" .. fmt("%d", iround(fe))
    end
    local color = opts.color or theme.text_primary or "FFFFFF"
    local a = num(opts.alpha, 1.0)
    local align = num(opts.align, 7)
    -- Prevent libass synthetic faux-bold on dedicated weight faces (HYQiHeiX1-55W/65W & HarmonyOS Medium)
    local is_fixed_weight = (type(font) == "string") and (font:find("^HYQiHei") ~= nil or font:find("Medium$") ~= nil)
    local bold = (opts.bold and not is_fixed_weight) and 1 or 0
    local shadow = num(opts.shadow, 0.6)

    local raw = tostring(str)
    if opts.max_w then
        raw = M.truncate(raw, opts.max_w, raw_size)
    end
    local body = M.escape(raw)
    if #body == 0 then return self end

    -- Subtle optical vertical centering compensation for HarmonyOS Sans SC & HYQiHeiX1 in libass
    local py = y
    local ia = iround(align)
    if ia == 4 or ia == 5 or ia == 6 then
        py = y - size * 0.028
    end

    local tag = "{\\an" .. fmt("%d", ia)
        .. "\\pos(" .. fmt("%d", iround(x)) .. "," .. fmt("%d", iround(py)) .. ")"
        .. "\\fn" .. tostring(font)
        .. fe_tag
        .. "\\fs" .. fmt("%d", iround(size))
        .. "\\b" .. fmt("%d", bold)
        .. (opts.italic and "\\i1" or "")
        .. "\\bord0"
        .. "\\shad" .. f1(shadow)
        .. "\\4c&H000000&\\4a&HB8&"
        .. "\\1c&H" .. tostring(color) .. "&"
        .. "\\1a&H" .. M.alpha_hex(a) .. "&"
    if opts.spacing then
        tag = tag .. "\\fsp" .. f1(opts.spacing)
    end
    tag = tag .. clip_tag(opts.clip) .. "}"

    return self:_push(tag .. body)
end

-- --- icons ------------------------------------------------------------------

local function clip_coords(clip)
    if type(clip) == "string" then
        return (#clip > 0) and clip or nil
    end
    if type(clip) ~= "table" then return nil end
    local x1 = num(clip.x1 or clip[1] or clip.x, nil)
    local y1 = num(clip.y1 or clip[2] or clip.y, nil)
    local x2 = num(clip.x2 or clip[3], nil)
    local y2 = num(clip.y2 or clip[4], nil)
    if not (x1 and y1 and x2 and y2) then return nil end
    if x2 < x1 then x1, x2 = x2, x1 end
    if y2 < y1 then y1, y2 = y2, y1 end
    return fmt("%d,%d,%d,%d", iround(x1), iround(y1), iround(x2), iround(y2))
end

function Builder:icon(cx, cy, size, name, color_bgr, alpha01, icons_mod, clip)
    -- Allow calling either :icon(..., icons_mod, clip) or :icon(..., clip) directly
    if clip == nil and (type(icons_mod) == "string"
        or (type(icons_mod) == "table" and type(icons_mod.render) ~= "function")) then
        clip = icons_mod
        icons_mod = nil
    end

    local icons = icons_mod
    if type(icons) ~= "table" or type(icons.render) ~= "function" then
        local ok, mod = pcall(require, "core.icons")
        if not ok or type(mod) ~= "table" then
            ok, mod = pcall(require, "icons")
        end
        if ok and type(mod) == "table" then icons = mod end
    end
    if type(icons) ~= "table" or type(icons.render) ~= "function" then
        return self
    end

    local ok, out = pcall(icons.render, name, cx, cy, size, color_bgr, alpha01, clip_coords(clip))
    if not ok or type(out) ~= "string" or #out == 0 then return self end

    for line in (out .. "\n"):gmatch("(.-)\n") do
        if #line > 0 then self:_push(line) end
    end
    return self
end

return M
