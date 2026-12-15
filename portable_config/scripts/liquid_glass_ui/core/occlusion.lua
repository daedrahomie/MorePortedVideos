--[[
  core/occlusion.lua
  LiquidGlass-MPV - ASS anti-ghost attenuation for overlapping glass panels.

  Lower-layer ASS text and icons are composited above the GPU shader. Wherever
  an upper pane overlaps lower glass slots this helper emits a single flat
  warm dark fill (default "22140E") clipped to the exact union of the
  intersecting lower slot AABBs. The fill is emitted before the upper pane's
  own text and icons, so only lower-layer ASS content is attenuated.

  The fill carries the full nominal tint target. With a lower pane present
  the shader sets its own pane tint to zero (hasLowerPane -> lgTint=0), so
  lower-layer ASS content is attenuated solely by this ASS fill.

  Public API:
      M.fill(ass, state, x, y, w, h, r, a, opts) -> boolean

  opts (optional table):
      exclude = slot index of the upper pane itself (not treated as lower)
      veil    = alpha (0..1, already includes the pane alpha) of an ASS veil
                the pane has already drawn; subtracted from the target amount
      color   = fill colour in ASS BGR hex, default "22140E"

  No hit regions, no global state, no mutation of state. When no lower glass
  intersects the upper pane, nothing is drawn.

  Runtime: mpv Lua (Lua 5.1 / LuaJIT). No //, goto, bitwise operators or
  table.unpack.
]]

local M = {}

local max, min, huge = math.max, math.min, math.huge
local pairs, pcall, tonumber, type, tostring = pairs, pcall, tonumber, type, tostring

local DEFAULT_COLOR = "22140E"
local EPS = 0.000001

-- Overlap emphasis: single panes keep the shader's original look, while an
-- overlapping upper pane lays down a slightly stronger tint veil than its
-- standalone body tint. The GPU defers its whole tint to this ASS fill in
-- overlap pixels, so raising these two constants only deepens overlaps.
-- 1.20 = modest extra step: at glass opacity 0.60 the overlap veil grows
-- from ~44% to ~53%; at 0.85 from ~65% to ~78% (capped at 92%).
local OVERLAP_TINT_BOOST = 1.20
local OVERLAP_TINT_MAX = 0.92

--- Finite number or nil (rejects nil, NaN and +/-Infinity).
local function finite(v)
    v = tonumber(v)
    if not v or v ~= v or v == huge or v == -huge then return nil end
    return v
end

local function clamp(v, lo, hi, default)
    v = finite(v)
    if not v then v = default or lo end
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

--- Numeric ascending sort with exact dedupe.
local function sort_unique(a)
    table.sort(a)
    local out, n = {}, 0
    for i = 1, #a do
        local v = a[i]
        if n == 0 or v ~= out[n] then
            n = n + 1
            out[n] = v
        end
    end
    return out
end

--- Clamp lower geometry to the upper AABB; nil when there is no positive-area
--- intersection.
local function intersect(slot, ux1, uy1, ux2, uy2)
    if type(slot) ~= "table" then return nil end
    local sa = finite(slot.a)
    if not sa or sa <= 0.004 then return nil end
    local sw, sh = finite(slot.w), finite(slot.h)
    if not sw or not sh or sw <= 1 or sh <= 1 then return nil end
    local sx, sy = finite(slot.x), finite(slot.y)
    if not sx or not sy then return nil end
    local x1 = max(ux1, sx)
    local y1 = max(uy1, sy)
    local x2 = min(ux2, sx + sw)
    local y2 = min(uy2, sy + sh)
    if x2 <= x1 + EPS or y2 <= y1 + EPS then return nil end
    return { x1 = x1, y1 = y1, x2 = x2, y2 = y2 }
end

--- Build the rectilinear union of the clamped lower rects clipped to the
--- upper AABB. Returns an ordered list of disjoint rectangles, each expressed
--- in absolute pixels as { x1, y1, x2, y2 }.
local function union_rects(rects, ux1, uy1, ux2, uy2)
    if #rects == 0 then return {} end

    local xs, ys = { ux1, ux2 }, { uy1, uy2 }
    for i = 1, #rects do
        local r = rects[i]
        xs[#xs + 1] = r.x1
        xs[#xs + 1] = r.x2
        ys[#ys + 1] = r.y1
        ys[#ys + 1] = r.y2
    end
    xs = sort_unique(xs)
    ys = sort_unique(ys)

    local nx, ny = #xs - 1, #ys - 1
    if nx < 1 or ny < 1 then return {} end

    -- Mark each elementary grid cell whose centre is covered by a lower rect.
    local covered = {}
    for j = 1, ny do
        local row = {}
        local cy = (ys[j] + ys[j + 1]) * 0.5
        for i = 1, nx do
            local cx = (xs[i] + xs[i + 1]) * 0.5
            local hit = false
            for k = 1, #rects do
                local r = rects[k]
                if cx >= r.x1 and cx <= r.x2 and cy >= r.y1 and cy <= r.y2 then
                    hit = true
                    break
                end
            end
            row[i] = hit
        end
        covered[j] = row
    end

    -- Merge each row's marked cells into horizontal runs, then extend runs
    -- vertically while the exact same column span continues in the next row.
    local runs = {}
    local prev = {}
    for j = 1, ny do
        local row = covered[j]
        local cur = {}
        local i = 1
        while i <= nx do
            if row[i] then
                local c1 = i
                while i <= nx and row[i] do i = i + 1 end
                local c2 = i - 1
                local key = c1 .. ":" .. c2
                local run = prev[key]
                if run then
                    run.y2 = ys[j + 1]
                else
                    run = {
                        x1 = xs[c1], y1 = ys[j],
                        x2 = xs[c2 + 1], y2 = ys[j + 1],
                    }
                    runs[#runs + 1] = run
                end
                cur[key] = run
            else
                i = i + 1
            end
        end
        prev = cur
    end
    return runs
end

--- Emit the anti-ghost fill for an upper glass pane.
--- @return boolean true when at least one fill event was appended
function M.fill(ass, state, x, y, w, h, r, a, opts)
    if type(ass) ~= "table" or type(ass.round_rect) ~= "function" then return false end
    if type(state) ~= "table" then return false end
    if type(opts) ~= "table" then opts = {} end

    -- Target ASS anti-ghost alpha: nominal tint plus the overlap emphasis
    -- multiplier, with no residual GPU tint scaling (the shader zeroes its
    -- pane tint when a lower pane exists).
    local opK = clamp(state.glass_opacity, 0.15, 1.0, 0.85)
    local opT = (opK - 0.15) / 0.85
    local T_nom = clamp(0.06 + 0.72 * opT, 0.04, 0.86, 0.04)
    local T_overlap = clamp(T_nom * OVERLAP_TINT_BOOST, 0.04, OVERLAP_TINT_MAX, 0.04)
    local B = T_overlap * clamp(a, 0, 1, 0)
    local v = clamp(opts.veil, 0, 1, 0)
    if not (B > v + 0.0005) then return false end
    local add = (B - v) / max(1 - v, 0.001)
    add = clamp(add, 0, 1, 0)
    if add <= 0.001 then return false end

    local ux, uy, uw, uh = finite(x), finite(y), finite(w), finite(h)
    if not ux or not uy or not uw or not uh or uw <= 0 or uh <= 0 then return false end
    local ur = finite(r)
    if not ur or ur < 0 then ur = 0 end
    local ux2, uy2 = ux + uw, uy + uh
    if ux2 <= ux or uy2 <= uy then return false end

    local slots = state.slots
    if type(slots) ~= "table" then return false end

    local lower = {}
    local exclude = opts.exclude
    for key, slot in pairs(slots) do
        if key ~= exclude then
            local clipped = intersect(slot, ux, uy, ux2, uy2)
            if clipped then lower[#lower + 1] = clipped end
        end
    end
    if #lower == 0 then return false end

    local runs = union_rects(lower, ux, uy, ux2, uy2)
    if #runs == 0 then return false end

    local color = opts.color
    if type(color) ~= "string" or color == "" then color = DEFAULT_COLOR end

    local emitted = 0
    for i = 1, #runs do
        local run = runs[i]
        local clip = { x1 = run.x1, y1 = run.y1, x2 = run.x2, y2 = run.y2 }
        local ok = pcall(ass.round_rect, ass, ux, uy, uw, uh, ur, color, add,
            0, nil, nil, clip)
        if ok then emitted = emitted + 1 end
    end
    return emitted > 0
end

return M
