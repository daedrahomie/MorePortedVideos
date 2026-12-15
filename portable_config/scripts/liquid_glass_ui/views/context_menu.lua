--[[
  views/context_menu.lua
  LiquidGlass-MPV — Apple Liquid Glass cascading right-click context menu.

  Supports up to 3 cascading glass levels simultaneously:
      Level 0 -> state.slots[5]
      Level 1 -> state.slots[9]
      Level 2 -> state.slots[10]

  Preserves the exact Liquid Glass midnight sapphire styling while rendering:
    * Official MPV multi-level menu tree (services/mpv_menu.lua)
    * Custom PotPlayer playlist menus (services/playlist_manager.lua)
    * Smart edge flipping, per-level viewport height clamping & wheel scrolling
    * Disabled state, checked indicator dot, chevron_right submenu cue, shortcuts

  Runtime: mpv Lua (Lua 5.1 / LuaJIT). No `//`, no bitwise operators, no goto.
]]

local M = {}

local floor, min, max = math.floor, math.min, math.max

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

local function load_mod(names)
    for i = 1, #names do
        local ok, mod = pcall(require, names[i])
        if ok and type(mod) == "table" then return mod end
    end
    return nil
end

local theme    = load_mod({ "core.theme", "theme" })
local ass_draw = load_mod({ "core.ass_draw", "ass_draw" })
local mpv_menu = load_mod({ "services.mpv_menu", "mpv_menu" })
local occlusion = load_mod({ "core.occlusion" })

if type(theme) ~= "table" then
    theme = {
        font_ui = "HarmonyOS Sans SC",
        font_medium = "HarmonyOS Sans SC Medium",
        text_primary = "FFFFFF",
        text_secondary = "E5D8D0",
        text_muted = "B8A396",
        accent = "FFA84A",
        danger = "6B6BFF",
        track_bg = "FFFFFF",
        divider = "FFFFFF",
        glass_rim = "FFFFFF",
    }
end

local RIM       = theme.glass_rim or "FFFFFF"
local TRACK     = theme.track_bg or "FFFFFF"
local ACCENT    = theme.accent or "FFA84A"
local DANGER    = theme.danger or "6B6BFF"
local MUTED     = theme.text_muted or "B8A396"
local SECONDARY = theme.text_secondary or "E5D8D0"

local function font_ui()
    local f = theme.font_ui
    if type(f) ~= "string" or f == "" then f = "HarmonyOS Sans SC" end
    return f
end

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

local function add_hit(hit, id, x, y, w, h, opts)
    if type(hit) ~= "table" or type(hit.add) ~= "function" then return nil end
    local ok, region = pcall(hit.add, hit, id, x, y, w, h, opts)
    if ok then return region end
    return nil
end

local function glass_popover(ass, x, y, w, h, r, a, state)
    if type(ass) ~= "table" then return end
    if type(ass.glass_fallback) == "function" then
        pcall(ass.glass_fallback, ass, x, y, w, h, r, a, state)
    end
    -- Exact shader-compensated ASS anti-ghosting veil (BGR "22140E" == shader midnight navy
    -- vec3(0.055, 0.078, 0.135); GPU shader Slots 5/9/10 subtract this exact alpha so total
    -- transmittance over video matches every other Liquid Glass panel 1:1).
    local gop = num(state.glass_opacity, 0.85)
    if gop < 0.15 then gop = 0.15 elseif gop > 1.0 then gop = 1.0 end
    local opT = (gop - 0.15) / 0.85
    ass:round_rect(x, y, w, h, r, "22140E", (0.04 + 0.28 * opT) * a)
end

-- Legacy fallback wrapper when mpv_menu.lua is unavailable in unit tests
function M.build_items(state, actions, ctx)
    if mpv_menu and type(mpv_menu.build_tree) == "function" then
        return mpv_menu.build_tree(state, actions, ctx)
    end
    return {}
end

local SLOT_BY_LEVEL = { [0] = 5, [1] = 9, [2] = 10 }

local function clear_menu_slots(state, from_level)
    if type(state.slots) ~= "table" then return end
    for lv = from_level or 0, 2 do
        local sl = SLOT_BY_LEVEL[lv]
        if sl then state.slots[sl] = nil end
    end
end

local function close_menu(state)
    state.menu_open = false
    state.menu_path = {}
    state.menu_scroll = {}
    state.menu_tree = nil
    clear_menu_slots(state, 0)
end

local function compute_level_width(items, s, sw)
    local max_label = 0
    local max_sc = 0
    local has_sub_or_chk = false
    for i = 1, #items do
        local it = items[i]
        if type(it) == "table" and it.type ~= "sep" then
            local lbl = tostring(it.label or it.title or "")
            local lw = text_width(lbl, 12.2 * s)
            if lw > max_label then max_label = lw end
            local sc = tostring(it.shortcut or "")
            if sc ~= "" then
                local scw = text_width(sc, 10 * s)
                if scw > max_sc then max_sc = scw end
            end
            if it.type == "submenu" or it.checked then
                has_sub_or_chk = true
            end
        end
    end
    local extra_r = (max_sc > 0 and (max_sc + 14 * s) or 0) + (has_sub_or_chk and 18 * s or 0)
    local w = floor(clamp(36 * s + max_label + extra_r + 24 * s, 210 * s, min(360 * s, sw - 28 * s)))
    return w
end

local function measure_items_height(items, item_h, sep_h, pad)
    local h = pad * 2
    for i = 1, #items do
        local it = items[i]
        if type(it) == "table" and it.type == "sep" then
            h = h + sep_h
        else
            h = h + item_h
        end
    end
    return h
end

local function render_level(ass, hit, state, actions, ctx, level, items, ax, ay, parent_rect, s, a)
    if type(items) ~= "table" or #items == 0 then
        clear_menu_slots(state, level)
        return 0
    end

    local sw = num(state.w, 1280)
    local sh = num(state.h, 720)
    local item_h = floor(25 * s)
    local sep_h  = floor(7 * s)
    local pad    = floor(6 * s)
    local mr     = floor(15 * s)
    local mw     = compute_level_width(items, s, sw)
    local raw_h  = measure_items_height(items, item_h, sep_h, pad)
    local margin = floor(12 * s)
    local top_bound = margin
    local bot_bound = sh - margin
    if state.ui_visible then
        local s1 = state.slots[1] or state.slots[2]
        local s0 = state.slots[0]
        local ui_top = (type(s1) == "table" and (s1.a or 0) > 0.05)
            and floor(num(s1.y, 0) + num(s1.h, 0) + 6 * s)
            or floor(62 * s)
        local ui_bot = (type(s0) == "table" and (s0.a or 0) > 0.05)
            and floor(num(s0.y, sh) - 6 * s)
            or (sh - floor((state.mini_mode and 96 or 110) * s))
        if (ui_bot - ui_top) >= floor(200 * s) then
            top_bound = ui_top
            bot_bound = ui_bot
        end
    end
    local max_h  = max(floor(90 * s), bot_bound - top_bound)
    if raw_h > max_h then
        -- Compact row height gracefully on smaller windows so full MPV menus fit cleanly
        local n_items, n_seps = 0, 0
        for i = 1, #items do
            if type(items[i]) == "table" and items[i].type == "sep" then
                n_seps = n_seps + 1
            else
                n_items = n_items + 1
            end
        end
        if n_items > 0 then
            local compact_sep = floor(5 * s)
            local budget = max_h - pad * 2 - n_seps * compact_sep
            local fit_h = floor(budget / n_items)
            if fit_h >= floor(18.5 * s) then
                item_h = fit_h
                sep_h = compact_sep
                raw_h = measure_items_height(items, item_h, sep_h, pad)
            else
                item_h = floor(20 * s)
                sep_h = compact_sep
                raw_h = measure_items_height(items, item_h, sep_h, pad)
            end
        end
    end
    local mh     = min(raw_h, max_h)
    local content_h = raw_h - pad * 2
    local view_h    = mh - pad * 2
    local max_scroll = max(0, content_h - view_h)

    -- Resolve panel x/y with smart edge flipping
    local px, py
    if level == 0 or not parent_rect then
        px = ax
        py = ay
        if px + mw > sw - margin then px = px - mw end
        if py + mh > bot_bound then py = py - mh end
    else
        local gap = floor(6 * s)
        px = parent_rect.x + parent_rect.w + gap
        if px + mw > sw - margin then
            px = parent_rect.x - mw - gap
        end
        py = ay - pad
        if py + mh > bot_bound then
            py = bot_bound - mh
        end
    end
    px = floor(clamp(px, margin, max(margin, sw - mw - margin)))
    py = floor(clamp(py, top_bound, max(top_bound, bot_bound - mh)))

    if type(state.menu_scroll) ~= "table" then state.menu_scroll = {} end
    local scroll = clamp(num(state.menu_scroll[level], 0), 0, max_scroll)
    state.menu_scroll[level] = scroll

    local slot_idx = SLOT_BY_LEVEL[level]
    if slot_idx then
        state.slots[slot_idx] = { x = px, y = py, w = mw, h = mh, r = mr, a = a, z = 100 + level * 10 }
    end
    glass_popover(ass, px, py, mw, mh, mr, a, state)
    local gop = num(state.glass_opacity, 0.85)
    if gop < 0.15 then gop = 0.15 elseif gop > 1.0 then gop = 1.0 end
    local popT = (gop - 0.15) / 0.85
    local pop_veil = (0.04 + 0.28 * popT) * a
    if slot_idx and occlusion and type(occlusion.fill) == "function" then
        occlusion.fill(ass, state, px, py, mw, mh, mr, a,
            { exclude = slot_idx, veil = pop_veil })
    end

    local z_base = 95 + level * 10
    add_hit(hit, "lg_menu_blocker_" .. level, px, py, mw, mh, {
        z = z_base,
        cursor = "arrow",
        on_click = function()
            close_menu(state)
        end,
        on_wheel = function(d)
            if max_scroll <= 0 then return end
            local delta = (type(d) == "table") and (d.delta or d.y or 0) or (tonumber(d) or 0)
            local step = floor(34 * s)
            local cur = num(state.menu_scroll[level], 0)
            if delta > 0 then cur = cur - step elseif delta < 0 then cur = cur + step end
            state.menu_scroll[level] = clamp(cur, 0, max_scroll)
        end,
    })

    if a <= 0.004 then return 0 end

    local ptr_x, ptr_y = num(state.mx, -1000), num(state.my, -1000)
    local in_panel = (ptr_x >= px and ptr_x <= px + mw and ptr_y >= py and ptr_y <= py + mh)
    local clip = clip_of(px + floor(2 * s), py + pad, mw - floor(4 * s), view_h)

    if type(state.menu_path) ~= "table" then state.menu_path = {} end

    local cur_y = py + pad - scroll
    local active_sub_idx = state.menu_path[level + 1]
    local active_sub_node = nil
    local active_sub_y = nil
    local count = 0

    for i = 1, #items do
        local it = items[i]
        if type(it) ~= "table" then it = {} end
        if it.type == "sep" then
            if cur_y + sep_h >= py + pad - 2 and cur_y <= py + mh - pad + 2 then
                ass:line(px + 12 * s, cur_y + sep_h * 0.5, px + mw - 12 * s, cur_y + sep_h * 0.5,
                    max(1, floor(1 * s)), theme.divider or "FFFFFF", 0.11 * a, clip)
            end
            cur_y = cur_y + sep_h
        else
            local iy = cur_y
            local cy = iy + item_h * 0.5
            local visible = (iy + item_h >= py + pad - 2) and (iy <= py + mh - pad + 2)
            local disabled = (it.disabled == true)
            local dangerous = (it.danger == true)
            local is_sub = (it.type == "submenu" and type(it.children) == "table")

            -- Check live hover to drive cascading submenus smoothly
            local ix1, ix2 = px + floor(6 * s), px + mw - floor(6 * s)
            local iy1 = max(iy, py + pad)
            local iy2 = min(iy + item_h, py + mh - pad)
            local hovered = in_panel and (ptr_x >= ix1 and ptr_x <= ix2 and ptr_y >= iy1 and ptr_y <= iy2)
            if hovered then
                if is_sub and not disabled then
                    state.menu_path[level + 1] = i
                    for k = level + 2, 4 do state.menu_path[k] = nil end
                    active_sub_idx = i
                else
                    state.menu_path[level + 1] = nil
                    for k = level + 2, 4 do state.menu_path[k] = nil end
                    active_sub_idx = nil
                end
            end

            if is_sub and active_sub_idx == i and not disabled then
                active_sub_node = it
                active_sub_y = iy
            end

            if visible then
                if (hovered or active_sub_idx == i) and not disabled then
                    ass:round_rect(ix1, iy, ix2 - ix1, item_h, floor(9 * s),
                        TRACK, 0.10 * a, 0, nil, nil, clip)
                end

                local alpha_scale = disabled and 0.36 or 1.0
                local icon_name = it.icon
                if type(icon_name) ~= "string" or icon_name == "" then icon_name = "info" end
                local icon_col = dangerous and DANGER or (it.checked and ACCENT or SECONDARY)
                ass:icon(px + floor(18 * s), cy, floor(13 * s), icon_name, icon_col, 0.92 * a * alpha_scale, nil, clip)

                local right_x = px + mw - floor(12 * s)
                local right_used = 0
                if is_sub then
                    ass:icon(right_x - floor(4 * s), cy, floor(10 * s), "chevron_right", MUTED, 0.85 * a * alpha_scale, nil, clip)
                    right_used = floor(15 * s)
                elseif it.checked then
                    ass:circle(right_x - floor(5 * s), cy, floor(2.4 * s), ACCENT, 0.96 * a * alpha_scale, 0, nil, 0, clip)
                    right_used = floor(13 * s)
                end

                local sc = it.shortcut
                if type(sc) ~= "string" then sc = "" end
                local sc_w = 0
                if sc ~= "" then
                    local sc_rx = right_x - right_used
                    sc_w = text_width(sc, 9.2 * s)
                    ass:text(sc_rx, cy, sc, {
                        size = 9.2 * s, font = font_ui(), color = MUTED,
                        alpha = 0.85 * a * alpha_scale, align = 6, shadow = 0.35, clip = clip,
                    })
                    right_used = right_used + sc_w + floor(8 * s)
                end

                local label_x = px + floor(32 * s)
                local label_max = max(floor(30 * s), right_x - right_used - label_x - floor(4 * s))
                local label = tostring(it.label or it.title or "")

                ass:text(label_x, cy, label, {
                    size = 11.4 * s, font = font_ui(),
                    color = dangerous and DANGER or (it.checked and ACCENT or (theme.text_primary or "FFFFFF")),
                    alpha = (dangerous and 0.98 or 0.94) * a * alpha_scale,
                    align = 4, shadow = 0.45, clip = clip, max_w = label_max,
                })

                if iy2 > iy1 + 1 then
                    local item_ref = it
                    local item_idx = i
                    add_hit(hit, "lg_menu_item_" .. level .. "_" .. i, ix1, iy1, ix2 - ix1, iy2 - iy1, {
                        z = z_base + 5,
                        pill = { x = ix1, y = iy1, w = ix2 - ix1, h = iy2 - iy1, r = floor(9 * s) },
                        cursor = disabled and "arrow" or "hand",
                        on_click = function()
                            if disabled then return end
                            if is_sub then
                                state.menu_path[level + 1] = item_idx
                                state.menu_scroll[level + 1] = 0
                                return
                            end
                            if state.menu_mode == "mpv" and mpv_menu and type(mpv_menu.exec) == "function" then
                                mpv_menu.exec(item_ref, state, actions, ctx)
                            elseif type(item_ref.action) == "function" then
                                pcall(item_ref.action)
                            end
                            close_menu(state)
                        end,
                    })
                end
            end

            count = count + 1
            cur_y = cur_y + item_h
        end
    end

    -- Slim glass scrollbar if menu exceeds viewport height
    if max_scroll > 2 then
        local sb_w = max(2, floor(3 * s))
        local sb_h = max(floor(22 * s), view_h * (view_h / max(content_h, 1)))
        local sb_y = py + pad + (view_h - sb_h) * (scroll / max_scroll)
        ass:round_rect(px + mw - floor(5 * s) - sb_w, sb_y, sb_w, sb_h, sb_w * 0.5, "FFFFFF", 0.30 * a)
    end

    -- Recurse into active cascading submenu (up to level 2 -> slot 10)
    if active_sub_node and level < 2 and type(active_sub_node.children) == "table" and #active_sub_node.children > 0 then
        count = count + render_level(ass, hit, state, actions, ctx,
            level + 1, active_sub_node.children,
            px + mw, active_sub_y or py,
            { x = px, y = py, w = mw, h = mh }, s, a)
    else
        clear_menu_slots(state, level + 1)
    end

    return count
end

function M.render(ass, hit, state, actions, ctx)
    if type(state) ~= "table" then state = {} end
    if type(state.slots) ~= "table" then state.slots = {} end

    local a = clamp(anim_get(state, "menu_alpha", 1.0), 0, 1)
    if (not state.menu_open and a < 0.01) or a < 0.01 then
        clear_menu_slots(state, 0)
        return 0
    end

    local items = state.menu_tree
    if type(items) ~= "table" or #items == 0 then
        items = state.menu_items
    end
    if type(items) ~= "table" or #items == 0 then
        items = M.build_items(state, actions, ctx)
        state.menu_tree = items
    end
    if type(items) ~= "table" or #items == 0 then
        clear_menu_slots(state, 0)
        return 0
    end

    local s  = scale_of(state)
    local sw = num(state.w, 1280)
    local sh = num(state.h, 720)
    local ax = tonumber(state.menu_x) or (sw - 252 * s - 16 * s)
    local ay = tonumber(state.menu_y) or (sh * 0.32)

    return render_level(ass, hit, state, actions, ctx, 0, items, ax, ay, nil, s, a)
end

M.draw = M.render

return M
