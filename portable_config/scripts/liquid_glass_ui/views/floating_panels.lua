--[[
  views/floating_panels.lua
  LiquidGlass-MPV — detached floating Liquid Glass module windows + drag overlay.

  Provides:
    * M.render(ass, hit, state, actions, ctx) — detached floating panels with
      safe SLOT_COUNT = 11 GPU glass slot borrowing, popVeil / glass_fallback,
      dragging, collapse, dock-back, wheel scrolling and synced ui_alpha fade.
    * M.render_drag_overlay(ass, hit, state, actions, ctx) — Photoshop-style
      drag preview ghost and right-edge custom dock strip.

  Runtime: Lua 5.1 / LuaJIT — no `//`, no bitwise ops, no goto.
]]

local M = {}

local floor, min, max, abs = math.floor, math.min, math.max, math.abs

local SLOT_COUNT = 11
M.SLOT_COUNT = SLOT_COUNT

local function try_require(...)
    local names = { ... }
    for i = 1, #names do
        local ok, mod = pcall(require, names[i])
        if ok and type(mod) == "table" then
            return mod
        end
    end
    return nil
end

local theme = try_require("core.theme", "theme")
if type(theme) ~= "table" then
    theme = {
        font_title = "HYQiHeiX1-65W",
        font_ui = "HarmonyOS Sans SC",
        font_medium = "HarmonyOS Sans SC Medium",
        text_primary = "FFFFFF",
        text_secondary = "E5D8D0",
        text_muted = "B8A396",
        accent = "FFA84A",
        accent_soft = "FFCA7A",
        metrics = {
            top_h = 42, top_margin_t = 14,
            drawer_r = 24, drawer_margin = 14,
        },
    }
end
if type(theme.metrics) ~= "table" then
    theme.metrics = {
        top_h = 42, top_margin_t = 14,
        drawer_r = 24, drawer_margin = 14,
    }
end

local ass_draw = try_require("core.ass_draw", "ass_draw")
local drawer_modules = try_require("views.drawer_modules", "drawer_modules")
local occlusion = try_require("core.occlusion")

local clip_of = (ass_draw and ass_draw.clip) or function(x1, y1, x2, y2)
    return { x1 = x1, y1 = y1, x2 = x2, y2 = y2 }
end

local text_w = (ass_draw and ass_draw.estimate_text_width) or function(s, fs)
    s = tostring(s or "")
    fs = tonumber(fs) or 12
    return #s * fs * 0.55
end

local function numv(v, d)
    v = tonumber(v)
    if not v or v ~= v then return d end
    return v
end

local function clamp(v, lo, hi)
    v = numv(v, lo)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function round_i(v)
    v = numv(v, 0)
    if v < 0 then return floor(v - 0.5) end
    return floor(v + 0.5)
end

local function strv(v, d)
    if type(v) == "number" then return tostring(v) end
    if type(v) ~= "string" or v == "" then return d end
    return v
end

local function anim_get(anim, name, fallback)
    if type(anim) ~= "table" then return fallback end
    local ok, sp = pcall(function() return anim:spring(name) end)
    if ok and type(sp) == "table" then
        return numv(sp.val, fallback)
    end
    if type(anim.get) == "function" then
        local ok2, v = pcall(anim.get, anim, name)
        if ok2 and type(v) == "number" and v == v then return v end
    end
    return fallback
end

local function now_time()
    if mp and type(mp.get_time) == "function" then
        local ok, t = pcall(mp.get_time)
        if ok and type(t) == "number" and t == t then return t end
    end
    return os.clock()
end

local function pt_in(rect, px, py)
    if type(rect) ~= "table" then return false end
    local rx = tonumber(rect.x)
    local ry = tonumber(rect.y)
    local rw = tonumber(rect.w)
    local rh = tonumber(rect.h)
    if not (rx and ry and rw and rh) then return false end
    return px >= rx and px <= rx + rw and py >= ry and py <= ry + rh
end

local function scale_of(state)
    local s = numv(state.scale, nil)
    if not s or s <= 0 then
        s = (theme.calc_scale and theme.calc_scale(state.w, state.h)) or 1
    end
    if not s or s <= 0 then s = 1 end
    return s
end

local function geometry_of(state)
    local s = scale_of(state)
    local m = theme.metrics or {}
    local sw = numv(state.w, 1920)
    local sh = numv(state.h, 1080)
    local margin = floor(numv(m.drawer_margin, 14) * s)
    local top_clear = floor((numv(m.top_margin_t, 14) + numv(m.top_h, 42) + 16) * s)
    return s, sw, sh, margin, top_clear
end

local CANDIDATE_SLOTS = { 6, 7, 10, 9, 5 }

local function clear_owned_slots(state)
    if type(state.slots) ~= "table" then return end
    for i = 1, #CANDIDATE_SLOTS do
        local idx = CANDIDATE_SLOTS[i]
        local rec = state.slots[idx]
        if type(rec) == "table" and rec.floating_panel == true then
            state.slots[idx] = nil
        end
    end
end

local function pick_slot(state, used)
    if type(state.slots) ~= "table" then state.slots = {} end
    if not used[6] and state.slots[6] == nil
        and anim_get(state.anim, "thumb_alpha", 0) < 0.01 then
        return 6
    end
    if not used[7] and state.slots[7] == nil
        and anim_get(state.anim, "welcome_alpha", 0) < 0.01 then
        return 7
    end
    if not used[10] and state.slots[10] == nil and not state.menu_open then
        return 10
    end
    if not used[9] and state.slots[9] == nil and not state.menu_open then
        return 9
    end
    if not used[5] and state.slots[5] == nil and not state.menu_open
        and not state.web_buffering and not state.web_pending then
        return 5
    end
    return nil
end

local function set_tab_x(state, target)
    if type(state) ~= "table" or type(state.anim) ~= "table" then return end
    local anim = state.anim
    if type(anim.snap) == "function" then
        if pcall(anim.snap, anim, "drawer_tab_x", target) then return end
    end
    if type(anim.set) == "function" then
        pcall(anim.set, anim, "drawer_tab_x", target)
    end
end

-- ---------------------------------------------------------------------------
-- Floating panels renderer
-- ---------------------------------------------------------------------------

function M.render(ass, hit, state, actions, ctx)
    if type(ass) ~= "table" then return end
    state = state or {}
    actions = actions or {}
    ctx = ctx or {}
    if type(state.slots) ~= "table" then state.slots = {} end
    if type(drawer_modules) ~= "table" then return end
    if type(state.floating_panels) ~= "table" or #state.floating_panels == 0 then
        clear_owned_slots(state)
        return
    end

    -- Release auto-borrowed GPU slots from our previous frame before checking
    -- availability (never touches slots owned by other views).
    clear_owned_slots(state)

    local ui_alpha = clamp(anim_get(state.anim, "ui_alpha", 1.0), 0, 1)
    if ui_alpha < 0.01 then
        return
    end

    local panels = state.floating_panels
    local s, sw, sh, margin, top_clear = geometry_of(state)
    local used_slots = {}

    local gop = clamp(numv(state.glass_opacity, 0.85), 0.15, 1.0)
    local opT = clamp((gop - 0.15) / 0.85, 0, 1)
    local popVeil = (0.04 + 0.28 * opT) * ui_alpha

    local DM = drawer_modules

    for idx = 1, #panels do
        local panel = panels[idx]
        if type(panel) == "table" and panel.id ~= nil then
            local mod = DM.BY_ID and DM.BY_ID[panel.id]
            local skip = false
            if not mod then
                skip = true
            elseif mod.conditional == "sfx" and state.sfx_enabled ~= true then
                skip = true
            end
            if not skip then
                local header_h = floor(32 * s)
                local pad_x = floor(12 * s)
                local pad_b = floor(10 * s)
                local fw = floor(min(numv(mod.default_w, 336) * s, sw * 0.42))
                local body_max_h = max(floor(90 * s), floor(sh * 0.56))
                local fr = floor(18 * s)
                local z_base = 60 + idx * 5
                local content_w = max(1, fw - pad_x * 2)

                local measured_h = 0
                if not panel.collapsed then
                    local L_meas = {
                        ass = ass,
                        hit = hit,
                        state = state,
                        actions = actions,
                        ctx = ctx,
                        s = s,
                        fade = ui_alpha,
                        x = 0,
                        w = content_w,
                        y = 0,
                        body_y = 0,
                        body_h = 1,
                        clip = nil,
                        clip_hits = false,
                        measure_only = true,
                        z_base = z_base,
                        id_prefix = "float_meas_" .. tostring(panel.id) .. "_",
                    }
                    if type(DM.render_module) == "function" then
                        DM.render_module(L_meas, mod.id, { in_float = true, skip_header = true })
                    end
                    measured_h = numv(L_meas.y, 0)
                end

                local body_h = panel.collapsed and 0 or min(measured_h, body_max_h)
                local fh = panel.collapsed and header_h or (header_h + body_h + pad_b)
                if fh < header_h then fh = header_h end

                local rx = clamp(numv(panel.rx, 0), 0, 1)
                local ry = clamp(numv(panel.ry, 0), 0, 1)
                local max_fx = max(margin, sw - fw - margin)
                local max_fy = max(top_clear, sh - fh - margin)
                local fx = floor(clamp(rx * max(1, sw - fw), margin, max_fx))
                local fy = floor(clamp(ry * max(1, sh - fh), top_clear, max_fy))

                local fdrag = state.float_win_drag
                if type(fdrag) == "table" and fdrag.id == panel.id then
                    fx = floor(clamp(numv(fdrag.cur_x, fx), margin, max_fx))
                    fy = floor(clamp(numv(fdrag.cur_y, fy), top_clear, max_fy))
                end

                -- GPU glass slot borrowing (SLOT_COUNT = 11)
                local slot_idx = pick_slot(state, used_slots)
                if slot_idx then
                    used_slots[slot_idx] = true
                    state.slots[slot_idx] = {
                        x = fx, y = fy, w = fw, h = fh, r = fr,
                        a = ui_alpha, z = z_base,
                        floating_panel = true, id = panel.id,
                    }
                    if slot_idx == 5 or slot_idx == 9 or slot_idx == 10 then
                        if type(ass.round_rect) == "function" then
                            ass:round_rect(fx, fy, fw, fh, fr, "0B101E", popVeil, 0, nil, 0)
                        end
                    end
                    if occlusion and type(occlusion.fill) == "function" then
                        local v = (slot_idx == 5 or slot_idx == 9 or slot_idx == 10)
                            and popVeil or 0
                        occlusion.fill(ass, state, fx, fy, fw, fh, fr, ui_alpha,
                            { exclude = slot_idx, veil = v })
                    end
                else
                    if type(ass.glass_fallback) == "function" then
                        ass:glass_fallback(fx, fy, fw, fh, fr, ui_alpha, state)
                    end
                end

                local max_scroll = max(0, measured_h - body_h)
                local function scroll_panel(delta)
                    if panel.collapsed then return end
                    local d = delta
                    if type(d) == "table" then d = d.delta or d.y or d.dir end
                    d = numv(d, 0)
                    if d == 0 then return end
                    local step = floor(44 * s)
                    local cur = numv(panel.scroll, 0)
                    if d > 0 then
                        cur = cur - step
                    else
                        cur = cur + step
                    end
                    panel.scroll = clamp(cur, 0, max_scroll)
                end

                -- background blocker (z = z_base)
                if type(hit) == "table" and type(hit.add) == "function" then
                    hit:add("float_bg_" .. tostring(panel.id), fx, fy, fw, fh, {
                        z = z_base,
                        pill = { x = fx, y = fy, w = fw, h = fh, r = fr },
                        cursor = "arrow",
                        on_down = function()
                            if type(DM.bring_float_to_front) == "function" then
                                DM.bring_float_to_front(state, panel.id)
                            end
                        end,
                        on_wheel = function(delta) scroll_panel(delta) end,
                    })
                end

                -- title bar ---------------------------------------------------
                local L_title = {
                    ass = ass,
                    hit = hit,
                    state = state,
                    actions = actions,
                    ctx = ctx,
                    s = s,
                    fade = ui_alpha,
                    clip = nil,
                    clip_hits = false,
                    x = fx,
                    y = fy,
                    w = fw,
                    z_base = z_base,
                    id_prefix = "float_" .. tostring(panel.id) .. "_",
                }
                local cy = fy + header_h * 0.5
                local accent = theme.accent or "FFA84A"

                -- subtle drag grip (2 short pill bars)
                local bar_w = max(1, floor(2 * s))
                local bar_h = floor(8 * s)
                if type(DM.W_rr) == "function" then
                    DM.W_rr(L_title, fx + floor(5 * s), cy - bar_h * 0.5,
                            bar_w, bar_h, bar_w * 0.5, "FFFFFF", 0.32 * ui_alpha)
                    DM.W_rr(L_title, fx + floor(8.5 * s), cy - bar_h * 0.5,
                            bar_w, bar_h, bar_w * 0.5, "FFFFFF", 0.32 * ui_alpha)
                end

                local btn_w = floor(22 * s)
                local btn_h = floor(22 * s)
                local btn_gap = floor(4 * s)
                local dock_x = fx + fw - pad_x - btn_w
                local coll_x = dock_x - btn_gap - btn_w
                local act_right = coll_x - btn_gap
                local act_w = 0
                if type(DM.render_module_header_action) == "function" then
                    local ok, w_act = pcall(DM.render_module_header_action,
                        L_title, mod, act_right, fy, header_h)
                    if ok then act_w = numv(w_act, 0) end
                end

                local icon_x = fx + floor(20 * s)
                local title_x = fx + floor(33 * s)
                local title_max = max(floor(24 * s),
                    act_right - act_w - title_x - floor(6 * s))
                if type(DM.W_icon) == "function" then
                    DM.W_icon(L_title, icon_x, cy, floor(14 * s),
                              mod.icon or "sparkles", accent, 0.92 * ui_alpha)
                end
                if type(DM.W_text) == "function" then
                    DM.W_text(L_title, title_x, cy, mod.title or tostring(panel.id),
                              floor(12.5 * s), theme.text_primary, 0.96 * ui_alpha,
                              4, title_max, theme.font_title or "HYQiHeiX1-65W")
                end

                -- collapse + dock-back buttons (z = z_base + 5)
                local btn_y = fy + (header_h - btn_h) * 0.5
                if type(DM.W_btn) == "function" then
                    DM.W_btn(L_title, coll_x, btn_y, btn_w, btn_h, "collapse", {
                        icon = panel.collapsed and "plus" or "minimize",
                        icon_size = floor(11.5 * s),
                        r = floor(10 * s),
                        z = 45,
                        tooltip = panel.collapsed and "展开浮窗" or "折叠浮窗",
                        on_click = function()
                            panel.collapsed = not panel.collapsed
                            if type(DM.save_layout_prefs) == "function" then
                                DM.save_layout_prefs(actions)
                            end
                        end,
                    })
                    DM.W_btn(L_title, dock_x, btn_y, btn_w, btn_h, "dock", {
                        icon = "close",
                        icon_size = floor(11 * s),
                        r = floor(10 * s),
                        z = 45,
                        tooltip = "收回原所属页签",
                        on_click = function()
                            if type(state.float_win_drag) == "table"
                                and state.float_win_drag.id == panel.id then
                                state.float_win_drag = nil
                            end
                            if type(state.mod_drag) == "table"
                                and state.mod_drag.mod_id == panel.id then
                                state.mod_drag = nil
                            end
                            if type(DM.dock_back) == "function" then
                                DM.dock_back(state, actions, panel.id)
                            end
                        end,
                    })
                end

                -- header hairline
                if type(ass.rect) == "function" then
                    ass:rect(fx + pad_x, fy + header_h - max(1, floor(1 * s)),
                             fw - pad_x * 2, max(1, floor(1 * s)),
                             "FFFFFF", 0.10 * ui_alpha)
                end

                -- title bar drag region (exact id float_drag_<id>, z = z_base + 3)
                local drag_x = fx + floor(4 * s)
                local drag_w = max(floor(24 * s),
                    coll_x - floor(4 * s) - drag_x)
                if type(hit) == "table" and type(hit.add) == "function" then
                    hit:add("float_drag_" .. tostring(panel.id), drag_x, fy, drag_w, header_h, {
                        z = z_base + 3,
                        pill = true,
                        cursor = "hand",
                        tooltip = "拖动浮窗；可拖回「自定义」或原页签",
                        on_down = function(mx, my)
                            if type(DM.bring_float_to_front) == "function" then
                                DM.bring_float_to_front(state, panel.id)
                            end
                            local px = numv(mx, 0)
                            local py = numv(my, 0)
                            state.mod_drag = nil
                            state.float_win_drag = {
                                id = panel.id,
                                panel = panel,
                                start_x = px,
                                start_y = py,
                                start_fx = fx,
                                start_fy = fy,
                                cur_x = fx,
                                cur_y = fy,
                                active = false,
                                origin_rx = panel.rx,
                                origin_ry = panel.ry,
                            }
                        end,
                        on_drag = function(mx, my)
                            local fd = state.float_win_drag
                            if type(fd) ~= "table" or fd.id ~= panel.id then return end
                            local px = numv(mx, fd.start_x or 0)
                            local py = numv(my, fd.start_y or 0)
                            local cur_max_fx = max(margin, sw - fw - margin)
                            local cur_max_fy = max(top_clear, sh - fh - margin)
                            local nx = clamp((fd.start_fx or fx) + (px - (fd.start_x or px)),
                                             margin, cur_max_fx)
                            local ny = clamp((fd.start_fy or fy) + (py - (fd.start_y or py)),
                                             top_clear, cur_max_fy)
                            fd.cur_x = nx
                            fd.cur_y = ny
                            if not fd.active
                                and (abs(px - (fd.start_x or px)) + abs(py - (fd.start_y or py)) > floor(6 * s)) then
                                fd.active = true
                            end
                            -- update normalized position live
                            panel.rx = clamp(nx / max(1, sw - fw), 0, 1)
                            panel.ry = clamp(ny / max(1, sh - fh), 0, 1)

                            if fd.active then
                                local d = state.mod_drag
                                if type(d) ~= "table" or d.mod_id ~= panel.id then
                                    d = {
                                        mod_id = panel.id,
                                        title = mod.title,
                                        icon = mod.icon,
                                        source = "float",
                                        source_tab = mod.tab,
                                        start_x = fd.start_x,
                                        start_y = fd.start_y,
                                        cur_x = px,
                                        cur_y = py,
                                        active = true,
                                        hover_custom_since = nil,
                                        from_float = true,
                                    }
                                    state.mod_drag = d
                                end
                                d.cur_x = px
                                d.cur_y = py
                                d.active = true

                                local over_custom_tab = pt_in(state.drawer_custom_tab_rect, px, py)
                                local over_edge = pt_in(state.custom_edge_drop_rect, px, py)
                                local over_drawer = pt_in(state.drawer_rect, px, py)
                                if state.drawer_open and over_custom_tab then
                                    local t = now_time()
                                    if not d.hover_custom_since then d.hover_custom_since = t end
                                    if (t - d.hover_custom_since) >= 0.25
                                        and state.drawer_tab ~= "custom" then
                                        state.drawer_tab = "custom"
                                        state.last_drawer_tab = "custom"
                                        local cidx = tonumber(state.drawer_custom_tab_index)
                                        if not cidx and type(state.drawer_tab_index) == "table" then
                                            cidx = tonumber(state.drawer_tab_index.custom)
                                        end
                                        if not cidx then
                                            cidx = tonumber(DM.CUSTOM_TAB_INDEX) or 5
                                        end
                                        set_tab_x(state, cidx)
                                    end
                                else
                                    d.hover_custom_since = nil
                                end
                                if over_edge then
                                    d.over_custom_edge = true
                                else
                                    d.over_custom_edge = nil
                                end
                                if over_drawer then
                                    d.over_drawer = true
                                else
                                    d.over_drawer = nil
                                end
                            end
                        end,
                        on_up = function(mx, my)
                            local fd = state.float_win_drag
                            if type(fd) ~= "table" or fd.id ~= panel.id then return end
                            state.float_win_drag = nil
                            if not fd.active then
                                if type(state.mod_drag) == "table"
                                    and state.mod_drag.mod_id == panel.id then
                                    state.mod_drag = nil
                                end
                                return
                            end
                            local ux = numv(mx, numv(fd.cur_x, 0))
                            local uy = numv(my, numv(fd.cur_y, 0))
                            local target = nil
                            if type(DM.compute_drag_target) == "function" then
                                target = DM.compute_drag_target(state, ux, uy)
                            end
                            state.mod_drag = nil
                            local kind = target and target.kind or "float"
                            if kind == "custom" then
                                if type(DM.move_to_custom) == "function" then
                                    DM.move_to_custom(state, actions, panel.id, target.insert_idx)
                                end
                            elseif kind == "home_tab" then
                                if type(DM.dock_back) == "function" then
                                    DM.dock_back(state, actions, panel.id)
                                end
                                if mod.tab then
                                    state.drawer_tab = mod.tab
                                    state.last_drawer_tab = mod.tab
                                    local torder = DM.TAB_ORDER
                                    if type(torder) == "table" then
                                        for ti = 1, #torder do
                                            if torder[ti] == mod.tab then
                                                set_tab_x(state, ti - 1)
                                                break
                                            end
                                        end
                                    end
                                end
                            else
                                panel.rx = clamp(numv(panel.rx, 0), 0, 1)
                                panel.ry = clamp(numv(panel.ry, 0), 0, 1)
                                if type(DM.save_layout_prefs) == "function" then
                                    DM.save_layout_prefs(actions)
                                end
                            end
                        end,
                    })
                end

                -- body --------------------------------------------------------
                if not panel.collapsed then
                    local scroll = clamp(numv(panel.scroll, 0), 0, max_scroll)
                    panel.scroll = scroll
                    local clip = clip_of(fx + 2, fy + header_h,
                                         fx + fw - 2, fy + fh - pad_b)
                    local L_body = {
                        ass = ass,
                        hit = hit,
                        state = state,
                        actions = actions,
                        ctx = ctx,
                        s = s,
                        fade = ui_alpha,
                        clip = clip,
                        clip_hits = true,
                        x = fx + pad_x,
                        w = content_w,
                        body_y = fy + header_h,
                        body_h = body_h,
                        y = fy + header_h - scroll,
                        z_base = z_base,
                        id_prefix = "float_" .. tostring(panel.id) .. "_",
                        in_float = true,
                    }
                    if type(DM.render_module) == "function" then
                        DM.render_module(L_body, mod.id, { in_float = true, skip_header = true })
                    end
                    if measured_h > body_h and max_scroll > 0 then
                        local sb_w = max(2, floor(3.5 * s))
                        local track_h = max(floor(22 * s),
                            body_h * (body_h / max(measured_h, 1)))
                        local thumb_y = fy + header_h + (body_h - track_h) * (scroll / max_scroll)
                        local sb_x = fx + fw - floor(6 * s) - sb_w
                        if type(ass.round_rect) == "function" then
                            ass:round_rect(sb_x, thumb_y, sb_w, track_h, sb_w * 0.5,
                                           "FFFFFF", 0.28 * ui_alpha, 0, nil, 0)
                        end
                    end
                end
            end
        end
    end
end

-- ---------------------------------------------------------------------------
-- Photoshop-style drag preview ghost + right-edge custom dock strip
-- ---------------------------------------------------------------------------

function M.render_drag_overlay(ass, hit, state, actions, ctx)
    if type(ass) ~= "table" then return end
    state = state or {}
    local d = state.mod_drag
    if type(d) ~= "table" or not d.active then
        state.custom_edge_drop_rect = nil
        return
    end
    if type(drawer_modules) ~= "table" then return end
    local DM = drawer_modules

    local fade = clamp(anim_get(state.anim, "ui_alpha", 1.0), 0, 1)
    if fade < 0.01 then return end

    local s, sw, sh, margin, top_clear = geometry_of(state)
    local cx = numv(d.cur_x, numv(state.mx, 0))
    local cy = numv(d.cur_y, numv(state.my, 0))
    local mod = DM.BY_ID and DM.BY_ID[d.mod_id]

    -- right-edge custom dock strip when the drawer is closed
    if not state.drawer_open then
        local ex = sw - floor(56 * s)
        local ey = top_clear + floor(20 * s)
        local ew = floor(44 * s)
        local eh = max(floor(180 * s), sh - top_clear - floor(60 * s))
        state.custom_edge_drop_rect = { x = ex, y = ey, w = ew, h = eh }
        local hover = pt_in(state.custom_edge_drop_rect, cx, cy)
        local accent = theme.accent or "FFA84A"
        local col = hover and accent or "FFFFFF"
        local fill_a = (hover and 0.22 or 0.06) * fade
        local rim_a = (hover and 0.78 or 0.18) * fade
        if type(ass.round_rect) == "function" then
            ass:round_rect(ex, ey, ew, eh, ew * 0.5, col, fill_a, 1,
                           hover and accent or "FFFFFF", rim_a)
        end
        local L_ov = {
            ass = ass,
            s = s,
            fade = fade,
            clip = nil,
            measure_only = false,
        }
        if type(DM.W_icon) == "function" then
            DM.W_icon(L_ov, ex + ew * 0.5, ey + floor(28 * s), floor(15 * s),
                      "sparkles", hover and accent or theme.text_secondary,
                      0.92 * fade)
        end
    else
        state.custom_edge_drop_rect = nil
    end

    -- preview ghost near cursor, clamped inside the window
    local title = strv(d.title, (mod and mod.title) or "")
    local cw = floor(min(max(150 * s,
        text_w(title, floor(11.5 * s)) + floor(54 * s)), sw - floor(16 * s)))
    if cw < floor(80 * s) then cw = floor(80 * s) end
    local ch = floor(54 * s)
    local px = clamp(cx + floor(12 * s), floor(8 * s),
                     max(floor(8 * s), sw - cw - floor(8 * s)))
    local py = clamp(cy + floor(12 * s), floor(8 * s),
                     max(floor(8 * s), sh - ch - floor(8 * s)))
    local accent = theme.accent or "FFA84A"

    if type(ass.round_rect) == "function" then
        ass:round_rect(px, py, cw, ch, floor(12 * s),
                       "0B101E", 0.22 * fade,
                       max(1, floor(1.2 * s)), accent, 0.85 * fade)
    end

    local icon_name = strv(d.icon, (mod and mod.icon) or "sparkles")
    if type(ass.icon) == "function" then
        ass:icon(px + floor(19 * s), py + floor(18 * s), floor(15 * s),
                 icon_name, accent, 0.96 * fade, nil, nil)
    end
    if type(ass.text) == "function" then
        ass:text(px + floor(33 * s), py + floor(18 * s), title, {
            size = floor(11.5 * s),
            font = theme.font_medium or theme.font_ui,
            color = theme.text_primary,
            alpha = 0.96 * fade,
            align = 4,
            shadow = 0.5,
            max_w = max(floor(20 * s), cw - floor(44 * s)),
        })
    end

    local target = nil
    if type(DM.compute_drag_target) == "function" then
        target = DM.compute_drag_target(state, cx, cy)
    end
    local kind = target and target.kind or "float"
    local badge = "松开成为悬浮窗"
    if kind == "custom" then
        badge = "放入「自定义」栏"
    elseif kind == "home_tab" then
        badge = "放回原页签"
    elseif kind == "cancel" then
        badge = "松开保持原位"
    end
    if type(ass.text) == "function" then
        ass:text(px + floor(13 * s), py + floor(38 * s), badge, {
            size = floor(9.8 * s),
            font = theme.font_medium or theme.font_ui,
            color = (kind == "custom" or kind == "home_tab") and accent or theme.text_secondary,
            alpha = 0.94 * fade,
            align = 4,
            shadow = 0.4,
            max_w = max(floor(20 * s), cw - floor(24 * s)),
        })
    end
end

return M
