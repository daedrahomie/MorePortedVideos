--[[
  views/web_panel.lua
  LiquidGlass-MPV — 在线播放专属模态面板（替代右键 context_menu）

  设计要点
  --------
  * 只读 state.web_panel（nil = 关闭，零输出零 hit）；所有瞬态 UI 状态放在
    state.web_panel_ui（滚动位置等），随面板表切换自动复位。
  * 居中玻璃卡片：宽 min(560*s, 窗口宽 - 72*s)，高按内容自适应并限制在窗口内；
    全屏外围压暗（四边矩形 + 四角圆弧补片，不压暗卡片内部）。
  * GPU 玻璃槽按 {3,6,10,9,5,8} 顺序取空槽；5/8/9/10 是 popup 槽，绘制
    "22140E" anti-ghost veil 并调用 core.occlusion.fill；3/6 无 veil；无槽时
    使用深色圆角兜底卡。不做 shortcut_manager 的特殊高不透明度增强。
  * 两种 kind：
      "menu"    — 可滚动垂直列表（icon + label + checked/danger/disabled/sep）。
      "danmaku" — 4 条带圆形 knob 的滑块 + 恢复默认/关闭按钮，可滚动/压缩行高。
  * 左键点击/拖动由 main.lua 的 hit 分发；滑块只注册 on_down/on_drag，
    不注册 on_click（因此不触发按钮点击音）。关闭只调用 ctx.close_web_panel
    或清 state.web_panel，不新增定时器/按键绑定。

  Runtime: mpv Lua (Lua 5.1 / LuaJIT) — 无 //、无 goto、无按位运算。
]]

local M = {}

local theme = require("core.theme")
local ass_draw = require("core.ass_draw")

local icons_mod = nil
do
    local ok, mod = pcall(require, "core.icons")
    if ok and type(mod) == "table" then icons_mod = mod end
end
local occlusion = nil
do
    local ok, mod = pcall(require, "core.occlusion")
    if ok and type(mod) == "table" then occlusion = mod end
end

local floor, ceil, min, max = math.floor, math.ceil, math.min, math.max
local fmt, concat = string.format, table.concat

local function clamp(v, lo, hi)
    v = tonumber(v)
    if not v or v ~= v then return lo end
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function numv(v, d)
    v = tonumber(v)
    if not v or v ~= v then return d end
    return v
end

local function request_redraw(ctx)
    if type(ctx) == "table" and type(ctx.request_redraw) == "function" then
        pcall(ctx.request_redraw)
    end
end

local function raw_fs(eff_px, boost)
    return max(6, floor(eff_px / boost + 0.5))
end

local function tw(str, fs_raw)
    return ass_draw.estimate_text_width(str, fs_raw)
end

-- ---------------------------------------------------------------------------
-- 槽位 / 图标常量
-- ---------------------------------------------------------------------------

local CANDIDATE_SLOTS = { 3, 6, 10, 9, 5, 8 }
-- s5/s8/s9/s10 由 shader 应用 popVeil 补偿；s3/s6 无 veil。
local POP_SLOTS = { [5] = true, [8] = true, [9] = true, [10] = true }

local TITLE_ICONS = {
    ["清晰度"] = "quality",
    ["章节"] = "chapters",
    ["CC 字幕"] = "cc",
    ["哔哩哔哩账号"] = "account",
    ["弹幕设置"] = "danmaku_settings",
}

local function icon_exists(name)
    if type(name) ~= "string" or name == "" then return false end
    if icons_mod and type(icons_mod.exists) == "function" then
        return icons_mod.exists(name) == true
    end
    return true
end

local function pick_icon(name, title)
    if icon_exists(name) then return name end
    local mapped = TITLE_ICONS[tostring(title or "")]
    if icon_exists(mapped) then return mapped end
    if icon_exists("sparkles") then return "sparkles" end
    if icon_exists("settings") then return "settings" end
    return "sparkles"
end

local function pick_node_icon(name, fallback)
    if icon_exists(name) then return name end
    if icon_exists(fallback) then return fallback end
    return "sparkles"
end

--- 按像素宽度换行，最多 max_lines 行；超出时末行截断并追加 "..."。
local function fit_lines(text, max_w, fs_raw, max_lines)
    local s = tostring(text or ""):gsub("[\r\n]+", " "):gsub("%s+", " ")
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then return {} end
    local limit = max(8, max_w)
    local wrapped = ass_draw.wrap_text(s, limit, fs_raw)
    if #wrapped <= max_lines then return wrapped end
    local out = {}
    for i = 1, max_lines do out[i] = wrapped[i] or "" end
    local ell = "..."
    local budget = limit - tw(ell, fs_raw)
    if budget <= 1 then
        out[max_lines] = ell
    else
        local last = out[max_lines]
        if tw(last, fs_raw) > budget then
            last = ass_draw.truncate(last, budget, fs_raw)
        end
        out[max_lines] = last .. ell
    end
    return out
end

--- 关闭面板：优先 ctx.close_web_panel，其次直接清 state.web_panel。
local function close_with_ctx(state, ctx)
    local ok = false
    if type(ctx) == "table" and type(ctx.close_web_panel) == "function" then
        local okc, res = pcall(ctx.close_web_panel)
        if okc and res ~= false then ok = true end
    end
    if not ok then
        state.web_panel = nil
        state.web_panel_ui = nil
    end
    request_redraw(ctx)
end

-- ---------------------------------------------------------------------------
-- Renderer
-- ---------------------------------------------------------------------------

function M.render(ass, hit, state, actions, ctx)
    if type(ass) ~= "table" or type(state) ~= "table" then return end
    local panel = state.web_panel
    if type(panel) ~= "table" then
        local ui = state.web_panel_ui
        if type(ui) == "table" then
            local slot_index = ui.slot_index
            if slot_index ~= nil and type(state.slots) == "table"
                and type(state.slots[slot_index]) == "table"
                and state.slots[slot_index].web_panel == true then
                state.slots[slot_index] = nil
            end
        end
        if state.web_panel_ui ~= nil then state.web_panel_ui = nil end
        return
    end
    ctx = (type(ctx) == "table") and ctx or {}
    if type(state.slots) ~= "table" then state.slots = {} end

    local sw = max(1, floor(numv(state.w, 1280)))
    local sh = max(1, floor(numv(state.h, 720)))
    local s = numv(state.scale, 0)
    if s <= 0 then s = theme.calc_scale(sw, sh, numv(state.dpi, 1)) end
    s = clamp(s, 0.6, 4.0)
    local boost = numv(theme.font_boost, 1.2)
    if boost < 0.5 or boost > 3.0 then boost = 1.2 end
    local A = 1.0

    local kind = (panel.kind == "danmaku") and "danmaku" or "menu"
    local nodes = (kind == "menu" and type(panel.nodes) == "table") and panel.nodes or {}
    local sliders = (kind == "danmaku" and type(panel.sliders) == "table") and panel.sliders or {}

    -- 视图瞬态状态：按 panel 表身份复位滚动位置
    local ui = state.web_panel_ui
    if type(ui) ~= "table" or ui.panel ~= panel then
        ui = { panel = panel, scroll = 0 }
        state.web_panel_ui = ui
    end

    local function hover(x, y, w, h)
        if state.mouse_in_window == false then return false end
        local mx, my = tonumber(state.mx), tonumber(state.my)
        if not mx or not my then return false end
        return mx >= x and mx <= x + w and my >= y and my <= y + h
    end

    local function ah(id, x, y, w, h, opts)
        if type(hit) == "table" and type(hit.add) == "function" then
            pcall(hit.add, hit, id, x, y, w, h, opts)
        end
    end

    local mx, my = tonumber(state.mx), tonumber(state.my)
    local function pointer_in(x, y, w, h)
        if not mx or not my then return false end
        return mx >= x and mx <= x + w and my >= y and my <= y + h
    end

    -- -----------------------------------------------------------------------
    -- 1) 卡片几何 + 内容自适应高度
    -- -----------------------------------------------------------------------
    local pad_x = floor(24 * s + 0.5)
    local header_h = floor(64 * s + 0.5)
    -- 宽度上限 sw - 72*s（左右各 36*s），高度上限 sh - 64*s（上下各 32*s）；
    -- 极小窗口下仍保留至少 1px 的可用卡片区域。
    local max_w = max(1, sw - floor(72 * s + 0.5))
    local max_h = max(1, sh - floor(64 * s + 0.5))
    local cw = max(1, min(sw, min(floor(560 * s + 0.5), max_w)))

    local body_pad_top = floor(8 * s + 0.5)
    local body_pad_bottom = floor(6 * s + 0.5)
    local hint_h = floor(34 * s + 0.5)
    local btn_h = floor(40 * s + 0.5)
    local btn_top_gap = floor(10 * s + 0.5)
    local help_h = floor(20 * s + 0.5)
    local footer_bottom_pad = floor(10 * s + 0.5)

    local footer_h = 0
    local content_h = 0
    local vp_h = 1
    local pitch, gap = 0, 0           -- danmaku 行距
    local row_h, row_gap, sep_h = 0, 0, 0 -- menu 行高
    local ch = 1
    local max_scroll = 0
    local scroll_step = 1

    if kind == "menu" then
        footer_h = hint_h
        row_h = floor(44 * s + 0.5)
        row_gap = floor(6 * s + 0.5)
        sep_h = floor(13 * s + 0.5)
        content_h = 0
        for i = 1, #nodes do
            local n = nodes[i]
            if type(n) == "table" then
                if n.type == "sep" then
                    content_h = content_h + sep_h
                else
                    content_h = content_h + row_h + row_gap
                end
            end
        end
        local max_body = max(1, max_h - header_h - footer_h - body_pad_top - body_pad_bottom)
        local want_body = (content_h > 0) and content_h or floor(132 * s + 0.5)
        vp_h = min(want_body, max_body)
        ch = min(max_h, header_h + body_pad_top + vp_h + body_pad_bottom + footer_h)
        ch = max(1, ch)
        vp_h = max(1, ch - header_h - footer_h - body_pad_top - body_pad_bottom)
        max_scroll = max(0, content_h - vp_h)
        scroll_step = max(8, floor(row_h * 0.85 + 0.5))
    else
        footer_h = btn_top_gap + btn_h + help_h + footer_bottom_pad
        local n = #sliders
        local desired_pitch = floor(94 * s + 0.5)
        -- Compact pitch floor: lets all four danmaku sliders fit at 1280x720
        -- without scrolling (density, the last row, must be visible directly).
        local min_pitch = floor(50 * s + 0.5)
        if n > 0 then
            local natural_ch = header_h + body_pad_top + n * desired_pitch + body_pad_bottom + footer_h
            if natural_ch <= max_h then
                pitch = desired_pitch
                vp_h = n * desired_pitch
                ch = natural_ch
            else
                local body_avail = max(1, max_h - header_h - body_pad_top - body_pad_bottom - footer_h)
                local fit = floor(body_avail / n)
                if fit >= min_pitch then pitch = fit else pitch = min_pitch end
                vp_h = min(n * pitch, body_avail)
                ch = min(max_h, header_h + body_pad_top + vp_h + body_pad_bottom + footer_h)
            end
            content_h = n * pitch
            if pitch >= floor(88 * s + 0.5) then
                gap = floor(6 * s + 0.5)
            elseif pitch >= floor(74 * s + 0.5) then
                gap = floor(4 * s + 0.5)
            else
                gap = floor(3 * s + 0.5)
            end
        else
            local body_avail = max(1, max_h - header_h - body_pad_top - body_pad_bottom - footer_h)
            vp_h = min(floor(130 * s + 0.5), body_avail)
            ch = min(max_h, header_h + body_pad_top + vp_h + body_pad_bottom + footer_h)
            content_h = 0
        end
        max_scroll = max(0, content_h - vp_h)
        scroll_step = max(12, floor((pitch > 0 and pitch or 70 * s) * 0.9 + 0.5))
    end

    ch = max(1, min(sh, floor(ch + 0.5)))
    cw = max(1, min(sw, floor(cw + 0.5)))
    local cx = floor((sw - cw) * 0.5 + 0.5)
    local cy = floor((sh - ch) * 0.5 + 0.5)
    local cr = min(floor(28 * s + 0.5), floor(min(cw, ch) * 0.5))
    local vp_x = cx + pad_x
    local vp_w = max(1, cw - 2 * pad_x)
    local vp_y = cy + header_h + body_pad_top
    vp_h = max(1, min(vp_h, (cy + ch - footer_h - body_pad_bottom) - vp_y))
    local footer_y = cy + ch - footer_h
    local list_clip = ass_draw.clip(vp_x, vp_y, vp_x + vp_w, vp_y + vp_h)

    -- 滚动（main 传入 +1 向上滚，-1 向下滚）
    local function scroll_wheel(d)
        local dd = d
        if type(dd) == "table" then dd = dd.delta or dd.y or dd.dir or 0 end
        dd = tonumber(dd) or 0
        if dd == 0 or max_scroll <= 0 then return end
        local cur = clamp(numv(ui.scroll, 0), 0, max_scroll)
        if dd > 0 then
            cur = cur - scroll_step
        elseif dd < 0 then
            cur = cur + scroll_step
        else
            return
        end
        ui.scroll = clamp(cur, 0, max_scroll)
        request_redraw(ctx)
    end

    local function inside_card(x, y)
        return x and y and x >= cx and x <= cx + cw and y >= cy and y <= cy + ch
    end
    local function inside_list(x, y)
        return x and y and x >= vp_x and x <= vp_x + vp_w and y >= vp_y and y <= vp_y + vp_h
    end

    local function close_current()
        if state.web_panel ~= panel then return end
        close_with_ctx(state, ctx)
    end
    local panel_ref = panel

    -- -----------------------------------------------------------------------
    -- 2) GPU glass 槽分配
    -- -----------------------------------------------------------------------
    local old_slot = ui.slot_index
    if old_slot and type(state.slots[old_slot]) == "table"
        and state.slots[old_slot].web_panel == true then
        state.slots[old_slot] = nil
    end
    local slot_idx = nil
    for i = 1, #CANDIDATE_SLOTS do
        local idx = CANDIDATE_SLOTS[i]
        if state.slots[idx] == nil then slot_idx = idx; break end
    end
    ui.slot_index = slot_idx

    -- -----------------------------------------------------------------------
    -- 3) 全屏外围压暗：四边矩形 + 四角圆弧补片（只压暗卡片外区域）
    -- -----------------------------------------------------------------------
    local DIM_A = 0.42
    ass:rect(0, 0, sw, cy, "000000", DIM_A)
    if cy + ch < sh then
        ass:rect(0, cy + ch, sw, sh - (cy + ch), "000000", DIM_A)
    end
    if cx > 0 then
        ass:rect(0, cy, cx, ch, "000000", DIM_A)
    end
    if cx + cw < sw then
        ass:rect(cx + cw, cy, sw - (cx + cw), ch, "000000", DIM_A)
    end
    if cr > 0.05 and type(ass.raw) == "function" then
        -- Corner spandrels: square AABB corner minus the card's quarter-circle
        -- corner, using the same cubic Bezier control points as round_rect_path.
        local k = 0.55228475 * cr
        local x0, y0, x1, y1 = cx, cy, cx + cw, cy + ch
        local function n(v)
            if type(v) == "number" then return fmt("%.1f", v) end
            return tostring(v)
        end
        local function seg(t)
            for i = 1, #t do t[i] = n(t[i]) end
            return concat(t, " ")
        end
        local path = concat({
            -- top-left
            seg({ "m", x0, y0, "l", x0 + cr, y0,
                "b", x0 + cr - k, y0, x0, y0 + cr - k, x0, y0 + cr, "l", x0, y0 }),
            -- top-right
            seg({ "m", x1, y0, "l", x1 - cr, y0,
                "b", x1 - cr + k, y0, x1, y0 + cr - k, x1, y0 + cr, "l", x1, y0 }),
            -- bottom-right
            seg({ "m", x1, y1, "l", x1, y1 - cr,
                "b", x1, y1 - cr + k, x1 - cr + k, y1, x1 - cr, y1, "l", x1, y1 }),
            -- bottom-left
            seg({ "m", x0, y1, "l", x0 + cr, y1,
                "b", x0 + cr - k, y1, x0, y1 - cr + k, x0, y1 - cr, "l", x0, y1 }),
        }, " ")
        ass:raw("{\\an7\\pos(0,0)\\p1\\bord0\\shad0\\1c&H000000&\\1a&H"
            .. ass_draw.alpha_hex(DIM_A) .. "&}" .. path .. "{\\p0}")
    end

    -- -----------------------------------------------------------------------
    -- 4) 玻璃槽 / popup veil / occlusion / 兜底卡
    -- -----------------------------------------------------------------------
    if slot_idx then
        state.slots[slot_idx] = {
            x = cx, y = cy, w = cw, h = ch, r = cr, a = A,
            web_panel = true,
        }
        local gop = clamp(numv(state.glass_opacity, 0.85), 0.15, 1.0)
        local opT = clamp((gop - 0.15) / 0.85, 0, 1)
        local popVeil = 0
        if POP_SLOTS[slot_idx] then
            popVeil = (0.04 + 0.28 * opT) * A
            ass:round_rect(cx, cy, cw, ch, cr, "22140E", popVeil, 0, nil, nil)
        end
        if occlusion and type(occlusion.fill) == "function" then
            pcall(occlusion.fill, ass, state, cx, cy, cw, ch, cr, A,
                { exclude = slot_idx, veil = popVeil })
        end
        if type(ass.glass_fallback) == "function" then
            pcall(ass.glass_fallback, ass, cx, cy, cw, ch, cr, A, state)
        end
    else
        ass:round_rect(cx, cy, cw, ch, cr, "1C1410", 0.72 * A, 1, "FFFFFF", 0.24 * A)
    end

    -- -----------------------------------------------------------------------
    -- 5) 全屏 blocker（z=300）：吞点击/右键/滚轮；卡片外点击关闭
    -- -----------------------------------------------------------------------
    ah("lg_web_panel_blocker", 0, 0, sw, sh, {
        z = 300,
        cursor = "arrow",
        on_click = function(x, y)
            local px = tonumber(x)
            local py = tonumber(y)
            if not px then px = tonumber(state.mx) end
            if not py then py = tonumber(state.my) end
            if not inside_card(px, py) then close_current() end
        end,
        on_rclick = function() end,
        on_wheel = function(d)
            local px = tonumber(state.mx)
            local py = tonumber(state.my)
            if inside_list(px, py) then scroll_wheel(d) end
        end,
    })
    ah("lg_web_panel_list_bg", vp_x, vp_y, vp_w, vp_h, {
        z = 310,
        cursor = "arrow",
        on_wheel = function(d) scroll_wheel(d) end,
    })

    -- -----------------------------------------------------------------------
    -- 6) 顶部标题栏
    -- -----------------------------------------------------------------------
    local title_txt = tostring(panel.title or "")
    local icon_name = pick_icon(panel.icon, title_txt)
    local bubble_sz = floor(36 * s + 0.5)
    local bubble_cx = cx + pad_x + bubble_sz * 0.5
    local hdr_mid_y = cy + floor(header_h * 0.5)
    ass:circle(bubble_cx, hdr_mid_y, bubble_sz * 0.5, theme.accent, 0.16,
        max(1, floor(1.1 * s + 0.5)), theme.accent, 0.45)
    ass:icon(bubble_cx, hdr_mid_y, floor(18 * s + 0.5), icon_name, theme.accent, 0.98, icons_mod)

    local close_sz = floor(34 * s + 0.5)
    local close_x = cx + cw - pad_x - close_sz
    local close_y = cy + floor((header_h - close_sz) * 0.5)
    local title_x = cx + pad_x + bubble_sz + floor(13 * s + 0.5)
    local hdr_text_w = max(1, close_x - title_x - floor(12 * s + 0.5))
    ass:text(title_x, cy + floor(24 * s + 0.5), title_txt, {
        size = raw_fs(floor(22 * s + 0.5), boost),
        font = theme.font_title or theme.font_medium or theme.font_ui,
        color = theme.text_primary, alpha = 0.98,
        align = 4, shadow = 0.5, max_w = hdr_text_w,
    })
    local subtitle
    if kind == "danmaku" then
        subtitle = "拖动滑块即时调整弹幕样式"
    else
        subtitle = "点击一项立即生效" .. ((max_scroll > 0) and " · 滚轮可滚动" or "")
    end
    ass:text(title_x, cy + floor(46 * s + 0.5), subtitle, {
        size = raw_fs(floor(11.8 * s + 0.5), boost),
        font = theme.font_ui, color = theme.text_secondary, alpha = 0.76,
        align = 4, shadow = 0.35, max_w = hdr_text_w,
    })

    local close_hov = hover(close_x, close_y, close_sz, close_sz)
    local close_cx, close_cy = close_x + close_sz * 0.5, close_y + close_sz * 0.5
    ass:circle(close_cx, close_cy, close_sz * 0.5,
        close_hov and theme.accent or "FFFFFF", close_hov and 0.20 or 0.065,
        max(1, floor(1 * s + 0.5)), close_hov and theme.accent or "FFFFFF",
        close_hov and 0.62 or 0.24)
    ass:icon(close_cx, close_cy, floor(15 * s + 0.5), "close",
        theme.text_primary, close_hov and 1.0 or 0.88, icons_mod)
    ah("lg_web_panel_close", close_x, close_y, close_sz, close_sz, {
        z = 313, pill = true, cursor = "hand", tooltip = "关闭|Esc",
        on_click = function() close_current() end,
    })

    local hair = max(1, floor(1 * s + 0.5))
    ass:rect(cx + pad_x, cy + header_h, cw - 2 * pad_x, hair, "FFFFFF", 0.09)

    -- 滚动条（菜单列表与滑块列表共用）
    local function draw_scrollbar(scroll, clip)
        if max_scroll <= 0 or content_h <= vp_h or vp_h <= floor(16 * s + 0.5) then return end
        local track_w = max(2, floor(3 * s + 0.5))
        local track_x = vp_x + vp_w - track_w - floor(2 * s + 0.5)
        local track_y = vp_y + floor(2 * s + 0.5)
        local track_h = max(1, vp_h - floor(4 * s + 0.5))
        local ratio = min(1, vp_h / max(1, content_h))
        local thumb_h = min(track_h, max(floor(24 * s + 0.5), floor(track_h * ratio)))
        local travel = track_h - thumb_h
        local thumb_y = track_y + (max_scroll > 0 and (scroll / max_scroll) * travel or 0)
        ass:round_rect(track_x, track_y, track_w, track_h, track_w * 0.5,
            "FFFFFF", 0.08, 0, nil, nil, clip)
        ass:round_rect(track_x, thumb_y, track_w, thumb_h, track_w * 0.5,
            theme.accent, 0.66, 0, nil, nil, clip)
    end

    -- -----------------------------------------------------------------------
    -- 7) 主体：menu 列表 / danmaku 滑块
    -- -----------------------------------------------------------------------
    if kind == "menu" then
        local scroll = clamp(numv(ui.scroll, 0), 0, max_scroll)
        ui.scroll = scroll
        local sb_reserve = (max_scroll > 0) and floor(10 * s + 0.5) or 0
        local row_w = max(1, vp_w - sb_reserve)
        local cur_y = vp_y - scroll
        local icon_sz = floor(17 * s + 0.5)
        local label_raw = raw_fs(floor(14.6 * s + 0.5), boost)
        local row_r = min(floor(12 * s + 0.5), floor(row_h * 0.32))

        if #nodes == 0 then
            ass:text(vp_x + row_w * 0.5, vp_y + vp_h * 0.5, "暂无可选项", {
                size = raw_fs(floor(14 * s + 0.5), boost), font = theme.font_ui,
                color = theme.text_muted, alpha = 0.78, align = 5, shadow = 0.3,
                clip = list_clip, max_w = max(1, row_w - 2 * floor(12 * s + 0.5)),
            })
        end

        for i = 1, #nodes do
            local node = nodes[i]
            if type(node) == "table" then
                if node.type == "sep" then
                    local ly = cur_y + sep_h * 0.5
                    if ly >= vp_y - hair and ly <= vp_y + vp_h + hair then
                        ass:line(vp_x + floor(8 * s + 0.5), ly,
                            vp_x + row_w - floor(8 * s + 0.5), ly,
                            hair, "FFFFFF", 0.10, list_clip)
                    end
                    cur_y = cur_y + sep_h
                else
                    local ry = cur_y
                    local hit_y1 = max(ry, vp_y)
                    local hit_y2 = min(ry + row_h, vp_y + vp_h)
                    if hit_y2 > hit_y1 then
                        local disabled = (node.disabled == true)
                        local danger = (node.danger == true)
                        local checked = (node.checked == true)
                        local rhov = (not disabled) and hover(vp_x, hit_y1, row_w, hit_y2 - hit_y1)
                        local fc, fa = "FFFFFF", 0.045
                        local bc, ba = "FFFFFF", 0.085
                        if disabled then
                            fc, fa = "FFFFFF", 0.022
                            bc, ba = "FFFFFF", 0.05
                        elseif rhov then
                            if danger then
                                fc, fa = theme.danger, 0.17
                                bc, ba = theme.danger, 0.58
                            else
                                fc, fa = theme.accent, 0.16
                                bc, ba = theme.accent, 0.56
                            end
                        elseif danger then
                            fc, fa = theme.danger, 0.065
                            bc, ba = theme.danger, 0.24
                        elseif checked then
                            fc, fa = theme.accent, 0.085
                            bc, ba = theme.accent, 0.28
                        end
                        ass:round_rect(vp_x, ry, row_w, row_h, row_r, fc, fa,
                            max(1, floor(1 * s + 0.5)), bc, ba, list_clip)

                        local icy = ry + row_h * 0.5
                        local icx = vp_x + floor(18 * s + 0.5)
                        local iname = pick_node_icon(node.icon, danger and "trash" or "sparkles")
                        local icol, ia
                        if disabled then
                            icol, ia = theme.text_muted, 0.45
                        elseif danger then
                            icol, ia = theme.danger, rhov and 1.0 or 0.9
                        elseif rhov then
                            icol, ia = theme.accent_soft, 1.0
                        else
                            icol, ia = checked and theme.accent or theme.text_secondary, 0.9
                        end
                        ass:icon(icx, icy, icon_sz, iname, icol, ia, icons_mod, list_clip)

                        local tx = icx + icon_sz * 0.5 + floor(11 * s + 0.5)
                        local right_reserve = floor(32 * s + 0.5)
                        local lmax = max(1, vp_x + row_w - right_reserve - tx)
                        local lcol, la
                        if disabled then
                            lcol, la = theme.text_muted, 0.55
                        elseif danger then
                            lcol, la = theme.danger, rhov and 1.0 or 0.94
                        else
                            lcol, la = theme.text_primary, rhov and 1.0 or (checked and 0.98 or 0.90)
                        end
                        ass:text(tx, icy, tostring(node.label or ""), {
                            size = label_raw,
                            font = (rhov and not disabled) and (theme.font_medium or theme.font_ui) or theme.font_ui,
                            color = lcol, alpha = la, align = 4, shadow = 0.35,
                            max_w = lmax, clip = list_clip,
                        })

                        if checked then
                            local ccx = vp_x + row_w - floor(20 * s + 0.5)
                            local ccol = danger and theme.danger or theme.accent
                            ass:circle(ccx, icy, max(3, floor(8 * s + 0.5)), ccol, 0.20, 0, nil, 0, list_clip)
                            ass:icon(ccx, icy, floor(13 * s + 0.5), "check",
                                danger and theme.danger or theme.accent_soft, 0.98, icons_mod, list_clip)
                        end

                        local opts = {
                            z = 311,
                            pill = { x = vp_x, y = hit_y1, w = row_w, h = hit_y2 - hit_y1, r = row_r },
                            cursor = disabled and "arrow" or "hand",
                        }
                        if not disabled then
                            local action = node.action
                            opts.on_click = function()
                                if type(action) == "function" then pcall(action) end
                                if state.web_panel == panel_ref then close_current() end
                                request_redraw(ctx)
                            end
                        end
                        ah("lg_web_panel_row_" .. tostring(i), vp_x, hit_y1, row_w, hit_y2 - hit_y1, opts)
                    end
                    cur_y = cur_y + row_h + row_gap
                end
            end
        end
        draw_scrollbar(scroll, list_clip)

    else
        -- danmaku sliders
        local scroll = clamp(numv(ui.scroll, 0), 0, max_scroll)
        ui.scroll = scroll
        local sb_reserve = (max_scroll > 0) and floor(10 * s + 0.5) or 0
        local slider_x = cx + pad_x + floor(2 * s + 0.5)
        local track_h = max(4, floor(5 * s + 0.5))
        local knob_r = max(5, floor(6.5 * s + 0.5))
        local halo_r = knob_r + max(2, floor(2 * s + 0.5))
        -- 给滑块两端留出 halo 半径，避免 0%/100% 档位时圆点被列表视口裁成半个。
        local content_right = cx + cw - pad_x - floor(4 * s + 0.5) - sb_reserve
        local knob_pad = halo_r + max(2, floor(2 * s + 0.5))
        local track_x = slider_x + knob_pad
        local track_w = max(20, content_right - track_x - knob_pad)
        local label_raw = raw_fs(floor(14.8 * s + 0.5), boost)
        local value_raw = raw_fs(floor(14.0 * s + 0.5), boost)
        local desc_eff = floor(11.6 * s + 0.5)
        local desc_raw = raw_fs(desc_eff, boost)
        local desc_step = floor(16 * s + 0.5)

        if #sliders == 0 then
            ass:text(vp_x + vp_w * 0.5, vp_y + vp_h * 0.5, "暂无可用设置项", {
                size = raw_fs(floor(14 * s + 0.5), boost), font = theme.font_ui,
                color = theme.text_muted, alpha = 0.78, align = 5, shadow = 0.3,
                clip = list_clip, max_w = max(1, vp_w - 2 * floor(12 * s + 0.5)),
            })
        end

        for i = 1, #sliders do
            local item = sliders[i]
            if type(item) == "table" then
                local row_top = vp_y + (i - 1) * pitch - scroll
                if row_top + pitch > vp_y and row_top < vp_y + vp_h then
                    local block_h = pitch - gap
                    local lo = tonumber(item.min)
                    if not lo then lo = 0 end
                    local hi = tonumber(item.max)
                    if not hi or hi <= lo then hi = lo + 1 end
                    local step = tonumber(item.step) or 0
                    if step < 0 then step = -step end

                    local v = lo
                    if type(item.get) == "function" then
                        local okg, got = pcall(item.get)
                        local t = okg and tonumber(got) or nil
                        if t and t == t then v = t end
                    end
                    v = clamp(v, lo, hi)
                    local vtxt
                    if type(item.format) == "function" then
                        local okf, ftxt = pcall(item.format, v)
                        if okf and ftxt ~= nil then vtxt = tostring(ftxt) else vtxt = tostring(v) end
                    else
                        vtxt = tostring(v)
                    end
                    vtxt = vtxt:gsub("[\r\n]+", " ")

                    local ratio = clamp((v - lo) / (hi - lo), 0, 1)
                    local kx = track_x + track_w * ratio
                    -- 矮行（1280x720 及更小窗口）用紧凑三段式排版：标题 / 一行说明 / 轨道，
                    -- 行高充足时保留原来的宽松间距。
                    local compact = pitch <= floor(64 * s + 0.5)
                    local ly = row_top + floor((compact and 13 or 15.5) * s + 0.5)
                    local track_cy = row_top + block_h - floor((compact and 7 or 15) * s + 0.5)
                    local ty = track_cy - track_h * 0.5

                    -- 左侧标签 + 右侧当前值
                    ass:text(slider_x, ly, tostring(item.label or ""), {
                        size = label_raw, font = theme.font_medium or theme.font_ui,
                        color = theme.text_primary, alpha = 0.96, align = 4, shadow = 0.4,
                        max_w = max(1, track_w - floor(84 * s + 0.5)), clip = list_clip,
                    })
                    ass:text(content_right, ly, vtxt, {
                        size = value_raw, font = theme.font_medium or theme.font_ui,
                        color = theme.accent_soft, alpha = 0.98, align = 6, shadow = 0.4,
                        max_w = max(1, floor(96 * s + 0.5)), clip = list_clip,
                    })

                    -- 描述小字（空间足够时最多两行；压缩时一行并截断）
                    local desc = tostring(item.desc or "")
                    local max_lines = (not compact and block_h >= floor(84 * s + 0.5)) and 2 or 1
                    local lines = fit_lines(desc, track_w - floor(4 * s + 0.5), desc_raw, max_lines)
                    local dy0 = row_top + floor((compact and 26.5 or 30) * s + 0.5)
                    for li = 1, #lines do
                        local yy = dy0 + (li - 1) * desc_step
                        ass:text(slider_x, yy, lines[li], {
                            size = desc_raw, font = theme.font_ui, color = theme.text_muted,
                            alpha = 0.78, align = 4, shadow = 0.25, max_w = track_w, clip = list_clip,
                        })
                    end

                    -- 轨道 + accent fill + 圆形 knob
                    ass:round_rect(track_x, ty, track_w, track_h, track_h * 0.5,
                        "FFFFFF", 0.13, max(1, floor(1 * s + 0.5)), "FFFFFF", 0.10, list_clip)
                    local fill_w = kx - track_x
                    if fill_w > 0.8 then
                        ass:round_rect(track_x, ty, fill_w, track_h, track_h * 0.5,
                            theme.accent, 0.88, 0, nil, nil, list_clip)
                    end
                    ass:circle(kx, track_cy, halo_r, theme.accent, 0.20, 0, nil, 0, list_clip)
                    ass:circle(kx, track_cy, knob_r, "FFFFFF", 0.97,
                        max(1, floor(1.4 * s + 0.5)), theme.accent, 0.58, list_clip)

                    -- 滑块触摸/拖动热区：横跨 track 左右，纵向覆盖 track 上下触摸高度
                    local hit_x = max(cx, track_x - floor(8 * s + 0.5))
                    local hit_w = max(1, min(cx + cw, track_x + track_w + floor(8 * s + 0.5)) - hit_x)
                    local hit_top = track_cy - floor(24 * s + 0.5)
                    local hit_bottom = min(row_top + pitch - floor(1 * s + 0.5),
                        track_cy + floor(24 * s + 0.5))
                    local hy1 = max(hit_top, vp_y)
                    local hy2 = min(hit_bottom, vp_y + vp_h)
                    if hy2 > hy1 then
                        local function apply(px, py_)
                            if type(px) == "table" then px = px.x or px[1] or px.mx end
                            local x = tonumber(px)
                            if not x then return end
                            local rel = clamp((x - track_x) / track_w, 0, 1)
                            local nv = lo + rel * (hi - lo)
                            if step > 0 then
                                -- +1e-9: 避免 0.95/0.1 = 9.499999999999998 这类浮点误差把中点向下舍入
                                nv = floor(nv / step + 0.5 + 1e-9) * step
                                nv = tonumber(fmt("%.6f", nv)) or nv
                            end
                            nv = clamp(nv, lo, hi)
                            if type(item.set) == "function" then pcall(item.set, nv) end
                            request_redraw(ctx)
                        end
                        ah("lg_web_panel_slider_" .. tostring(item.id or i), hit_x, hy1, hit_w, hy2 - hy1, {
                            z = 311, pill = false, cursor = "hand",
                            on_down = apply, on_drag = apply,
                        })
                    end
                end
            end
        end
        draw_scrollbar(scroll, list_clip)
    end

    -- -----------------------------------------------------------------------
    -- 8) 底部：说明 / 按钮
    -- -----------------------------------------------------------------------
    ass:rect(cx + pad_x, footer_y, cw - 2 * pad_x, hair, "FFFFFF", 0.09)
    local content_w = max(1, cw - 2 * pad_x)
    local help_raw = raw_fs(floor(11.0 * s + 0.5), boost)

    local function draw_hint(y, left_txt)
        local right_txt = "Esc 关闭"
        local rwidth = tw(right_txt, help_raw)
        local lwidth = tw(left_txt, help_raw)
        local hgap = floor(14 * s + 0.5)
        ass:text(cx + cw - pad_x, y, right_txt, {
            size = help_raw, font = theme.font_ui, color = theme.text_muted,
            alpha = 0.72, align = 6, shadow = 0.25,
        })
        local lmax = content_w - rwidth - hgap
        if lmax > floor(40 * s + 0.5) then
            ass:text(cx + pad_x, y, left_txt, {
                size = help_raw, font = theme.font_ui, color = theme.text_muted,
                alpha = 0.66, align = 4, shadow = 0.25, max_w = lmax,
            })
        elseif lwidth <= 0 then
            -- 无左侧文案时只保留右侧 Esc 提示
        end
    end

    if kind == "menu" then
        local hint_y = footer_y + hint_h * 0.5 - floor(3 * s + 0.5)
        local left = "点击一项立即生效" .. ((max_scroll > 0) and " · 滚轮滚动列表" or "")
        draw_hint(hint_y, left)
    else
        local action_cy = footer_y + btn_top_gap + btn_h * 0.5
        local labels = { "恢复默认", "关闭" }
        local btn_icons = { "reset", "close" }
        local tips = { "将弹幕设置恢复为默认值", "关闭|Esc" }
        local btn_pad = floor(15 * s + 0.5)
        local btn_icon = floor(14 * s + 0.5)
        local btn_icon_gap = floor(6 * s + 0.5)
        local btn_gap = floor(8 * s + 0.5)
        local btn_fs_eff = floor(13.2 * s + 0.5)
        local btn_fs_raw = raw_fs(btn_fs_eff, boost)

        local function compute_widths(pad, igap, gap_, fsraw)
            local ws, total_ = {}, 0
            for bi = 1, 2 do
                local icon_w = (btn_icon > 0) and (btn_icon + igap) or 0
                ws[bi] = ceil(tw(labels[bi], fsraw) * 1.05) + 2 * pad + icon_w
                total_ = total_ + ws[bi]
            end
            total_ = total_ + gap_
            return total_, ws
        end
        local btn_total, btn_widths = compute_widths(btn_pad, btn_icon_gap, btn_gap, btn_fs_raw)
        local shrink_guard = 0
        while btn_total > content_w - floor(8 * s + 0.5) and shrink_guard < 30 do
            shrink_guard = shrink_guard + 1
            if btn_pad > floor(7 * s + 0.5) then
                btn_pad = btn_pad - 1
            elseif btn_gap > floor(4 * s + 0.5) then
                btn_gap = btn_gap - 1
            elseif btn_icon > 0 then
                btn_icon = 0
            elseif btn_fs_eff > floor(9 * s + 0.5) then
                btn_fs_eff = btn_fs_eff - 1
                btn_fs_raw = raw_fs(btn_fs_eff, boost)
                btn_pad = floor(10 * s + 0.5)
            else
                break
            end
            btn_total, btn_widths = compute_widths(btn_pad, btn_icon_gap, btn_gap, btn_fs_raw)
        end

        local bx = cx + cw - pad_x - btn_total
        for bi = 1, 2 do
            local bwid = btn_widths[bi]
            local by = action_cy - btn_h * 0.5
            local b_hov = hover(bx, by, bwid, btn_h)
            if b_hov then
                ass:round_rect(bx, by, bwid, btn_h, btn_h * 0.5,
                    theme.accent, 0.16, max(1, floor(1.1 * s + 0.5)), theme.accent, 0.54)
            else
                ass:round_rect(bx, by, bwid, btn_h, btn_h * 0.5,
                    "FFFFFF", 0.07, max(1, floor(1.1 * s + 0.5)), "FFFFFF", 0.22)
            end
            local cx_content = bx + btn_pad
            if btn_icon > 0 then
                ass:icon(cx_content + btn_icon * 0.5, action_cy, btn_icon, btn_icons[bi],
                    b_hov and theme.accent_soft or theme.text_secondary, b_hov and 1.0 or 0.90, icons_mod)
                cx_content = cx_content + btn_icon + btn_icon_gap
            end
            ass:text(cx_content, action_cy, labels[bi], {
                size = btn_fs_raw, font = theme.font_medium or theme.font_ui,
                color = theme.text_primary, alpha = b_hov and 1.0 or 0.93,
                align = 4, shadow = 0.35, max_w = max(1, bx + bwid - btn_pad - cx_content),
            })

            local bid = (bi == 1) and "lg_web_panel_reset" or "lg_web_panel_btn_close"
            local btn_index = bi
            ah(bid, bx, by, bwid, btn_h, {
                z = 312,
                pill = { x = bx, y = by, w = bwid, h = btn_h, r = btn_h * 0.5 },
                cursor = "hand", tooltip = tips[bi],
                on_click = function()
                    if btn_index == 1 then
                        if type(panel.reset) == "function" then pcall(panel.reset) end
                        request_redraw(ctx)
                    else
                        close_current()
                    end
                end,
            })
            bx = bx + bwid + btn_gap
        end

        local help_y = footer_y + btn_top_gap + btn_h + help_h * 0.5
        draw_hint(help_y, "拖动滑块即可实时调整弹幕样式")
    end
end

return M
