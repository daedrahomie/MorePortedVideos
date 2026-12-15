-- ==============================================================================
-- LiquidGlass-MPV Hover Tooltip View (views/tooltip.lua)
-- Renders a crisp Apple Liquid Glass floating explanation capsule (Slot 8)
-- whenever the pointer lingers over any interactive item with `tooltip`.
-- Supports "Description|Shortcut" format (e.g. "画中画迷你窗|Alt+M").
-- Lua 5.1 / LuaJIT compatible.
-- ==============================================================================

local theme    = require("core.theme")
local ass_draw = require("core.ass_draw")
local occlusion_ok, occlusion = pcall(require, "core.occlusion")
if not occlusion_ok or type(occlusion) ~= "table" then occlusion = nil end

local M = {}

local floor, min, max = math.floor, math.min, math.max

local function split_tooltip(raw)
    if type(raw) ~= "string" or raw == "" then
        return "", nil
    end
    local desc, key = raw:match("^(.-)%|(.+)$")
    if desc then
        desc = desc:gsub("^%s+", ""):gsub("%s+$", "")
        key  = key:gsub("^%s+", ""):gsub("%s+$", "")
        if key == "" then key = nil end
        return desc, key
    end
    return raw, nil
end

function M.render(ass, hit, state, actions, ctx)
    if type(state) ~= "table" then return end
    if type(state.slots) ~= "table" then state.slots = {} end

    -- Never overlap right-click menu or active drag operations
    if state.menu_open or state.mouse_down or state.drag_target ~= nil then
        state.slots[8] = nil
        return
    end

    local tt = state.tooltip
    local a = state.anim and state.anim:get("tt_a") or 0
    if a < 0.01 or type(tt) ~= "table" or not tt.text or tt.text == "" then
        state.slots[8] = nil
        return
    end

    local s = state.scale or 1.0
    local desc, shortcut = split_tooltip(tt.text)
    if desc == "" then
        state.slots[8] = nil
        return
    end

    local fs = floor(12.2 * s)
    local kfs = floor(10.5 * s)
    local pad_x = floor(14 * s)
    local h = floor(32 * s)
    local r = h * 0.5

    local desc_w = math.ceil(ass_draw.estimate_text_width(desc, fs) * 1.06)
    local key_w = 0
    local key_pad_x = floor(7 * s)
    local gap = 0
    if shortcut then
        key_w = math.ceil(ass_draw.estimate_text_width(shortcut, kfs) * 1.08) + key_pad_x * 2
        gap = floor(9 * s)
    end

    local content_w = desc_w + gap + key_w
    local target_w = floor(pad_x * 2 + content_w)
    target_w = max(floor(76 * s), min(target_w, floor(460 * s)))

    -- Anchor above the hovered item by default; flip below if near the top edge (e.g. topbar)
    local anchor_cx = (tt.ax or state.mx) + (tt.aw or 0) * 0.5
    local anchor_y  = tt.ay or state.my
    local anchor_h  = tt.ah or 0
    local margin    = floor(10 * s)

    local target_y = anchor_y - h - margin
    local flipped = false
    if target_y < floor(10 * s) or anchor_y < floor(90 * s) then
        target_y = anchor_y + anchor_h + margin
        flipped = true
    end
    if target_y + h > state.h - floor(10 * s) then
        target_y = anchor_y - h - margin
        flipped = false
    end

    local target_x = floor(anchor_cx - target_w * 0.5)
    target_x = max(floor(12 * s), min(target_x, state.w - target_w - floor(12 * s)))

    -- Smoothly drive tooltip spring position & width when sliding across adjacent buttons
    if state.anim then
        if a < 0.08 or not tt.positioned then
            state.anim:snap("tt_x", target_x)
            state.anim:snap("tt_y", target_y)
            state.anim:snap("tt_w", target_w)
            tt.positioned = true
        else
            state.anim:set("tt_x", target_x)
            state.anim:set("tt_y", target_y)
            state.anim:set("tt_w", target_w)
        end
    end

    local x = floor(state.anim and state.anim:get("tt_x") or target_x)
    local rise = (1 - a) * (flipped and (-6 * s) or (6 * s))
    local y = floor((state.anim and state.anim:get("tt_y") or target_y) + rise)
    local w = floor(state.anim and state.anim:get("tt_w") or target_w)

    -- Register GPU Liquid Glass Slot 8 (shader-compensated ASS anti-ghosting veil
    -- matching BGR "22140E" == shader midnight navy so transmittance matches 1:1)
    state.slots[8] = { x = x, y = y, w = w, h = h, r = r, a = a }
    ass:glass_fallback(x, y, w, h, r, a, state)
    local gop = tonumber(state.glass_opacity) or 0.85
    if gop < 0.15 then gop = 0.15 elseif gop > 1.0 then gop = 1.0 end
    local opT = (gop - 0.15) / 0.85
    ass:round_rect(x, y, w, h, r, "22140E", (0.04 + 0.28 * opT) * a)
    if occlusion and type(occlusion.fill) == "function" then
        occlusion.fill(ass, state, x, y, w, h, r, a,
            { exclude = 8, veil = (0.04 + 0.28 * opT) * a })
    end

    local clip = ass_draw.clip(x, y, x + w, y + h)
    local cy = y + h * 0.5

    if not shortcut or key_w <= 0 then
        -- Pure description tooltip: exact native center alignment (align=5)
        ass:text(x + w * 0.5, cy, desc, {
            size = fs,
            font = theme.font_ui,
            color = theme.text_primary,
            alpha = 0.96 * a,
            align = 5,
            bold = false,
            shadow = 0.55,
            clip = clip,
            max_w = max(floor(32 * s), w - pad_x * 2 + floor(4 * s)),
        })
    else
        -- Description + shortcut badge centered as one balanced unit
        local usable = w - pad_x * 2
        local draw_desc_w = min(desc_w, max(floor(32 * s), usable - gap - key_w))
        local group_w = draw_desc_w + gap + key_w
        local start_x = x + (w - group_w) * 0.5

        ass:text(start_x + draw_desc_w * 0.5, cy, desc, {
            size = fs,
            font = theme.font_ui,
            color = theme.text_primary,
            alpha = 0.96 * a,
            align = 5,
            bold = false,
            shadow = 0.55,
            clip = clip,
            max_w = draw_desc_w + floor(4 * s),
        })

        local kh = floor(19 * s)
        local kx = start_x + draw_desc_w + gap
        local ky = cy - kh * 0.5
        ass:round_rect(kx, ky, key_w, kh, floor(6 * s), "FFFFFF", 0.14 * a, 1, "FFFFFF", 0.24 * a, clip)
        ass:text(kx + key_w * 0.5, cy, shortcut, {
            size = kfs,
            font = theme.font_medium or theme.font_ui,
            color = theme.text_secondary,
            alpha = 0.94 * a,
            align = 5,
            bold = false,
            shadow = 0.3,
            clip = clip,
        })
    end
end

return M
