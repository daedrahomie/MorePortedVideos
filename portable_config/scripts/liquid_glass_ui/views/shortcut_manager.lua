--[[
  views/shortcut_manager.lua
  LiquidGlass-MPV — 自定义快捷键管理模态面板

  设计要点
  --------
  * 全屏外圈遮罩只压暗“卡片包围盒以外”的区域，卡片本体使用 GPU Liquid Glass 槽
    {10, 9, 5, 8, 6, 3}；弹层槽 (5/8/9/10) 额外绘制 shader 补偿的 anti-ghost veil，
    并调用 core.occlusion 处理下层玻璃遮挡。全部槽被占用时退化为深色玻璃卡。
  * 左侧 7 个分类 chip；右侧可滚动的动作卡片（标题 + 最多两行中文说明 + 玻璃
    keycap）；底部是状态消息与“恢复当前默认 / 全部恢复到默认（两击确认）/ 关闭”。
  * 时间系数固定 a=1，不做自驱动动画；仅在状态变化时请求重绘（若 ctx 提供
    request_redraw）。捕获中的呼吸效果只随现有重绘更新，不额外占用渲染循环。
  * 本文件只读展示 kb 返回的数据；自己的 UI 子状态全部放在 state.shortcut_mgr。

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

local floor, ceil, min, max, abs, sin = math.floor, math.ceil, math.min, math.max, math.abs, math.sin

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

local function now_time()
    if type(mp) == "table" and type(mp.get_time) == "function" then
        local ok, v = pcall(mp.get_time)
        if ok and type(v) == "number" then return v end
    end
    return 0
end

local function request_redraw(ctx)
    if type(ctx) == "table" and type(ctx.request_redraw) == "function" then
        pcall(ctx.request_redraw)
    end
end

local function tw(str, fs_raw)
    return ass_draw.estimate_text_width(str, fs_raw)
end

--- 目标“有效像素字号” -> ass:text 需要的 raw size（ass_draw 会再乘 theme.font_boost）。
--- 这样在用户调整全局字体大小时，行高与两行说明仍不会溢出卡片。
local function raw_fs(eff_px, boost)
    return max(6, floor(eff_px / boost + 0.5))
end

-- ---------------------------------------------------------------------------
-- Slots / 主题常量
-- ---------------------------------------------------------------------------

local CANDIDATE_SLOTS = { 10, 9, 5, 8, 6, 3 }
-- s5/s8/s9/s10 由 shader 应用 popVeil 补偿；s3/s6 无 veil。
local POP_SLOTS = { [5] = true, [8] = true, [9] = true, [10] = true }

-- 快捷键设置卡片的专属不透明度策略（只影响本模态窗；其他面板仍用全局玻璃不透明度）：
--   * 基础可见不透明度 75%（即使全局玻璃不透明度更低，也不低于此基础）。
--   * 全局玻璃不透明度高于默认 0.85 并调向 1.0 时，本卡片名义强度线性增强，
--     最高到默认不透明度设置的 175%（1.75 × 0.85 = 1.4875）；可见不透明度
--     以 98.5% 封顶（超出部分用同色叠层表达，背景接近不可见）。
--   * 额外叠层色沿用玻璃 tint "22140E"，用 1-(1-G)(1-E)=P 反算 E，
--     其中 G 是 shader 在卡体中心的名义 tint（不含亮度/边角收窄项）。
local CARD_BASE_OPACITY = 0.75
local CARD_MAX_NOMINAL = 1.75 * 0.85
local CARD_MAX_VISIBLE = 0.985

local function extra_opacity_veil(state)
    local gop = clamp(numv(state.glass_opacity, 0.85), 0.15, 1.0)
    local opT = clamp((gop - 0.15) / 0.85, 0, 1)
    local g_center = clamp(0.06 + 0.72 * opT, 0.04, 0.86)
    local p_nom = CARD_BASE_OPACITY
    if gop > 0.85 then
        local t = clamp((gop - 0.85) / 0.15, 0, 1)
        p_nom = CARD_BASE_OPACITY + (CARD_MAX_NOMINAL - CARD_BASE_OPACITY) * t
    end
    local p = min(p_nom, CARD_MAX_VISIBLE)
    local e = 1 - (1 - p) / max(1 - g_center, 0.001)
    return clamp(e, 0, 0.985)
end

local CAT_ICON_FALLBACK = {
    playback = "play",
    sound = "vol_mid",
    subtitles = "subtitles",
    window = "mini",
    panels = "tracks",
    capture = "camera",
    tools = "tools",
}

local CAT_TITLE_FALLBACK = {
    playback = "播放控制",
    sound = "声音与速度",
    subtitles = "字幕与轨道",
    window = "窗口控制",
    panels = "面板导航",
    capture = "截图与文件",
    tools = "工具与其他",
}

local KEY_ALIASES = {
    SPACE = "Space", ENTER = "Enter", TAB = "Tab", BS = "Backspace",
    DEL = "Delete", PGUP = "PgUp", PGDWN = "PgDn",
    UP = "↑", DOWN = "↓", LEFT = "←", RIGHT = "→",
    ESC = "Esc", SHIFT = "Shift", CTRL = "Ctrl", ALT = "Alt",
    HOME = "Home", END = "End", INS = "Insert", INSERT = "Insert",
    KP_ENTER = "Enter",
    MBTN_LEFT = "左键", MBTN_RIGHT = "右键", MBTN_MID = "中键",
    MBTN_BACK = "后退键", MBTN_FORWARD = "前进键",
    WHEEL_UP = "滚轮↑", WHEEL_DOWN = "滚轮↓",
    WHEEL_LEFT = "滚轮←", WHEEL_RIGHT = "滚轮→",
}

--- 局部 keycap 文本格式化：SPACE→Space、F12 保持大写、s→S、方向变箭头。
local function format_key(raw)
    local str = tostring(raw or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if str == "" then return "" end
    if str == "+" then return "+" end

    local function map_part(seg)
        if seg == "+" then return "+" end
        local up = seg:upper()
        local mapped = KEY_ALIASES[up]
        if mapped then return mapped end
        if #seg == 1 then return up end
        if seg:match("^[fF]%d+$") then return up end
        return seg
    end

    local parts = {}
    if str:sub(-2) == "++" then
        local prefix = str:sub(1, -3)
        for seg in (prefix .. "+"):gmatch("(.-)%+") do
            if seg ~= "" then parts[#parts + 1] = map_part(seg) end
        end
        parts[#parts + 1] = "+"
    else
        for seg in (str .. "+"):gmatch("(.-)%+") do
            if seg ~= "" then parts[#parts + 1] = map_part(seg) end
        end
    end
    if #parts == 0 then return str end
    return table.concat(parts, "+")
end

-- ---------------------------------------------------------------------------
-- 服务读取（全部 pcall；不改服务返回的数据）
-- ---------------------------------------------------------------------------

local function service_ready(kb)
    if type(kb) ~= "table" then return false end
    local required = {
        "categories", "actions", "effective_keys", "is_overridden",
        "begin_capture", "end_capture", "capturing_id",
        "reset_action", "reset_all",
    }
    for i = 1, #required do
        if type(kb[required[i]]) ~= "function" then return false end
    end
    return true
end

local function kb_categories(kb)
    local ok, res = pcall(kb.categories, kb)
    if not ok or type(res) ~= "table" then return {} end
    local out = {}
    for i = 1, #res do
        local c = res[i]
        if type(c) == "table" and c.id ~= nil then out[#out + 1] = c end
    end
    return out
end

local function kb_actions(kb, cat_id)
    local ok, res = pcall(kb.actions, kb, cat_id)
    if not ok or type(res) ~= "table" then return {} end
    local out = {}
    for i = 1, #res do
        local a = res[i]
        if type(a) == "table" and a.id ~= nil then out[#out + 1] = a end
    end
    return out
end

local function kb_keys(kb, id)
    local ok, res = pcall(kb.effective_keys, kb, id)
    if not ok or res == nil then return {} end
    if type(res) == "string" then return { res } end
    if type(res) ~= "table" then return {} end
    local out = {}
    for i = 1, #res do
        if res[i] ~= nil then out[#out + 1] = res[i] end
    end
    return out
end

local function kb_overridden(kb, id)
    if id == nil then return false end
    local ok, res = pcall(kb.is_overridden, kb, id)
    return ok and res == true
end

local function kb_capturing(kb)
    local ok, res = pcall(kb.capturing_id, kb)
    if not ok or res == nil or res == false then return nil end
    return res
end

local function kb_message(kb)
    if type(kb.message) ~= "function" then return nil end
    local ok, res = pcall(kb.message, kb)
    if ok and type(res) == "string" and res ~= "" then return res end
    return nil
end

local function cat_icon(c)
    local name = c.icon
    if type(name) == "string" and name ~= "" then
        if not icons_mod or type(icons_mod.exists) ~= "function" or icons_mod.exists(name) then
            return name
        end
    end
    return CAT_ICON_FALLBACK[tostring(c.id)] or "settings"
end

local function cat_title(c)
    local t = c.title
    if type(t) == "string" and t ~= "" then return t end
    return CAT_TITLE_FALLBACK[tostring(c.id)] or tostring(c.id)
end

local function guess_tone(msg)
    local m = tostring(msg or "")
    if m:find("失败", 1, true) or m:find("错误", 1, true) or m:find("无效", 1, true)
        or m:find("冲突", 1, true) or m:find("占用", 1, true) or m:find("取消", 1, true)
        or m:find("不可用", 1, true) or m:find("请为", 1, true) or m:find("请换", 1, true)
        or m:find("未找到", 1, true) or m:find("忽略", 1, true) then
        return "warning"
    end
    if m:find("已恢复", 1, true) or m:find("已保存", 1, true) or m:find("成功", 1, true)
        or m:find("已更新", 1, true) or m:find("已修改", 1, true) or m:find("已绑定", 1, true)
        or m:find("已设置", 1, true) or m:find("已为", 1, true)
        or m:find("已使用默认", 1, true) or m:find("已加载", 1, true) then
        return "success"
    end
    return "info"
end

-- ---------------------------------------------------------------------------
-- 文本与 keycap 排布
-- ---------------------------------------------------------------------------

--- 按像素宽度 wrap，最多 max_lines 行；超出时末行加 "..."。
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
    local ell_w = tw(ell, fs_raw)
    local budget = max(1, limit - ell_w)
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

local function measure_pills(labels, fs_raw, pad, gap)
    local widths, total = {}, 0
    for i = 1, #labels do
        local w = ceil(tw(labels[i], fs_raw) * 1.06) + 2 * pad
        widths[i] = max(1, w)
        total = total + widths[i]
    end
    total = total + max(0, #labels - 1) * gap
    return total, widths
end

--- 多键 keycap 排布：优先间距/内边距微调，其次缩小字号，再截断；
--- 键位太多放不下时折叠为 “首键 + +N”。
local function make_key_layout(keys, max_w, fs_eff, s, boost, key_h)
    if type(keys) ~= "table" or max_w <= 1 then return nil end
    local labels = {}
    for i = 1, #keys do
        local k = format_key(keys[i])
        if k ~= "" then labels[#labels + 1] = k end
    end
    if #labels == 0 then return nil end

    local fs_raw = raw_fs(fs_eff, boost)
    local pad = floor(8 * s + 0.5)
    local pad_min = max(2, floor(4 * s + 0.5))
    local gap = floor(6 * s + 0.5)
    local gap_min = max(1, floor(3 * s + 0.5))
    local min_fs = max(7, fs_raw - 3)

    local total, widths = measure_pills(labels, fs_raw, pad, gap)
    local guard = 0
    while total > max_w and guard < 90 do
        guard = guard + 1
        if pad > pad_min then pad = pad - 1
        elseif gap > gap_min then gap = gap - 1
        elseif fs_raw > min_fs then fs_raw = fs_raw - 1
        else break end
        total, widths = measure_pills(labels, fs_raw, pad, gap)
    end

    if total > max_w and #labels > 2 then
        labels = { labels[1], "+" .. tostring(#labels - 1) }
        total, widths = measure_pills(labels, fs_raw, pad, gap)
        guard = 0
        while total > max_w and guard < 50 do
            guard = guard + 1
            if pad > pad_min then pad = pad - 1
            elseif gap > gap_min then gap = gap - 1
            elseif fs_raw > min_fs then fs_raw = fs_raw - 1
            else break end
            total, widths = measure_pills(labels, fs_raw, pad, gap)
        end
    end

    if total > max_w then
        -- 最后手段：压缩内边距并按每颗胶囊平均预算截断文字。
        pad = min(pad, max(2, floor(3 * s + 0.5)))
        gap = min(gap, gap_min)
        local n = #labels
        local avail = max_w - (n - 1) * gap - n * 2 * pad
        if avail < n * max(8, floor(12 * s + 0.5)) and n > 1 then
            labels = { labels[1], "+" .. tostring(n - 1) }
            n = #labels
            avail = max_w - (n - 1) * gap - n * 2 * pad
        end
        local each = floor(avail / n)
        if each < 2 then
            pad = 1
            gap = 1
            labels = { labels[1] }
            each = max(1, max_w - 2)
        end
        for i = 1, #labels do
            labels[i] = ass_draw.truncate(labels[i], max(1, each), fs_raw)
        end
        total, widths = measure_pills(labels, fs_raw, pad, gap)
        if total > max_w then
            -- 极窄兜底：只保留第一颗，保证绝不越出卡片。
            labels = { ass_draw.truncate(labels[1] or "", max(1, max_w - 2 * pad), fs_raw) }
            total, widths = measure_pills(labels, fs_raw, pad, gap)
            if widths[1] > max_w then
                pad = 0
                widths[1] = max_w
                total = max_w
            end
        end
    end

    return {
        labels = labels, widths = widths, total = total,
        pad = pad, gap = gap, fs_raw = fs_raw, fs_eff = fs_raw * boost,
        key_h = key_h,
    }
end

--- 单个状态胶囊（未绑定 / 自定义徽标等）。
local function make_pill_layout(label, max_w, fs_eff, s, boost, pad_s, h_s)
    local fs_raw = raw_fs(fs_eff, boost)
    local pad = floor((pad_s or 9) * s + 0.5)
    local w = ceil(tw(label, fs_raw) * 1.04) + 2 * pad
    local h = floor((h_s or 22) * s + 0.5)
    if w > max_w then
        pad = max(2, floor(pad * 0.6))
        w = max(2, max_w)
    end
    local text_w = max(1, w - 2 * pad)
    if tw(label, fs_raw) > text_w then
        label = ass_draw.truncate(label, text_w, fs_raw)
        w = min(max_w, ceil(tw(label, fs_raw) * 1.04) + 2 * pad)
        if w < 2 then w = 2 end
    end
    return { label = label, w = w, h = h, fs_raw = fs_raw, pad = pad, text_max = max(1, w - 2 * pad) }
end

--- 捕获提示胶囊（含小圆点指示）。
local function make_capture_layout(max_w, fs_eff, s, boost)
    local label = "请按下新按键…（Esc 取消）"
    local fs_raw = raw_fs(fs_eff, boost)
    local pad = floor(11 * s + 0.5)
    local dot_r = max(2, floor(3.2 * s + 0.5))
    local dot_gap = floor(7 * s + 0.5)
    local extra = 2 * pad + 2 * dot_r + dot_gap
    local max_text_w = max(4, max_w - extra)
    local min_fs = max(7, fs_raw - 3)
    while fs_raw > min_fs and tw(label, fs_raw) > max_text_w do
        fs_raw = fs_raw - 1
    end
    if tw(label, fs_raw) > max_text_w then
        label = ass_draw.truncate(label, max_text_w, fs_raw)
    end
    local text_w = ceil(tw(label, fs_raw) * 1.03)
    local w = max(8, min(max_w, extra + text_w))
    return {
        label = label, w = w, h = floor(27 * s + 0.5),
        fs_raw = fs_raw, pad = pad, dot_r = dot_r, dot_gap = dot_gap,
        text_max = max(1, w - pad - (2 * dot_r + dot_gap) - floor(4 * s + 0.5)),
    }
end

-- ---------------------------------------------------------------------------
-- 状态动作
-- ---------------------------------------------------------------------------

local function close_panel(state, kb, ctx, ui)
    if type(ui) == "table" then
        ui.open_seen = false
        ui.confirm_reset_until = 0
        ui.note = nil
        ui.note_until = 0
        ui.note_tone = nil
    end
    if type(kb) == "table" and type(kb.end_capture) == "function" then
        pcall(kb.end_capture, kb)
    end
    local closed = false
    if type(ctx) == "table" and type(ctx.close_shortcut_manager) == "function" then
        closed = pcall(ctx.close_shortcut_manager)
    end
    if not closed then
        state.shortcut_manager_open = false
    end
end

-- ---------------------------------------------------------------------------
-- Renderer
-- ---------------------------------------------------------------------------

function M.render(ass, hit, state, actions, ctx)
    if type(ass) ~= "table" or type(state) ~= "table" then return end
    ctx = (type(ctx) == "table") and ctx or {}
    local kb = ctx.keybindings
    local ui = state.shortcut_mgr

    -- 关闭状态：不注册任何 hit / slot；离开打开态时清理一次捕获。
    if state.shortcut_manager_open ~= true then
        if type(ui) == "table" and ui.open_seen then
            ui.open_seen = false
            ui.confirm_reset_until = 0
            if type(kb) == "table" and type(kb.end_capture) == "function" then
                pcall(kb.end_capture, kb)
            end
        end
        return
    end

    -- 服务缺失时安全退化：不渲染、不抛错。
    if not service_ready(kb) then
        if type(ui) == "table" then ui.open_seen = false end
        return
    end

    if type(ui) ~= "table" then
        ui = {}
        state.shortcut_mgr = ui
    end

    local now = now_time()
    local was_open = (ui.open_seen == true)
    ui.open_seen = true
    if not was_open then
        ui.scroll = numv(ui.scroll, 0)
        ui.confirm_reset_until = 0
        ui.ensure_visible = true
        ui.note = nil
        ui.note_until = 0
        ui.note_tone = nil
    end
    if type(state.slots) ~= "table" then state.slots = {} end

    local sw = max(1, floor(numv(state.w, 1280)))
    local sh = max(1, floor(numv(state.h, 720)))
    local s = numv(state.scale, 0)
    if s <= 0 then
        s = theme.calc_scale(sw, sh, numv(state.dpi, 1))
    end
    s = clamp(s, 0.6, 4.0)
    local boost = numv(theme.font_boost, 1.2)
    if boost < 0.5 or boost > 3.0 then boost = 1.2 end
    local A = 1.0

    -- 卡片几何（与约定公式一致）
    local cw = min(floor(900 * s + 0.5), sw - floor(72 * s + 0.5))
    local ch = min(floor(600 * s + 0.5), sh - floor(64 * s + 0.5))
    if cw < 1 then cw = sw end
    if ch < 1 then ch = sh end
    cw = max(1, min(sw, cw))
    ch = max(1, min(sh, ch))
    local cx = floor((sw - cw) * 0.5 + 0.5)
    local cy = floor((sh - ch) * 0.5 + 0.5)
    local cr = min(floor(28 * s + 0.5), floor(min(cw, ch) * 0.5))

    local mx, my = tonumber(state.mx), tonumber(state.my)
    local function hover(x, y, w, h)
        if state.mouse_in_window == false then return false end
        if not mx or not my then return false end
        return mx >= x and mx <= x + w and my >= y and my <= y + h
    end

    -- 同一帧重复 render 防御：清掉自己上一轮留下的槽标记。
    local old_slot = ui.slot_index
    if old_slot and type(state.slots[old_slot]) == "table"
        and state.slots[old_slot].shortcut_manager == true then
        state.slots[old_slot] = nil
    end
    local slot_idx = nil
    for i = 1, #CANDIDATE_SLOTS do
        local idx = CANDIDATE_SLOTS[i]
        if state.slots[idx] == nil then slot_idx = idx; break end
    end
    ui.slot_index = slot_idx

    -- 1) 外围遮罩（四个矩形 + 四角圆弧补片：只压暗卡片外的区域，
    --    四块圆弧补片把包围盒四角超出圆角卡片的像素也盖住，不留亮角；
    --    卡片内部与自身 GPU 玻璃完全不被压暗）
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
        -- corner, using the exact same cubic control points as round_rect_path.
        -- They are disjoint simple filled shapes (no winding-rule hole needed).
        local k = 0.55228475 * cr
        local x0, y0, x1, y1 = cx, cy, cx + cw, cy + ch
        local function n(v)
            if type(v) == "number" then return string.format("%.1f", v) end
            return tostring(v)
        end
        local function seg(t)
            for i = 1, #t do t[i] = n(t[i]) end
            return table.concat(t, " ")
        end
        local path = table.concat({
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

    -- 2) 卡片玻璃槽 / 弹层 veil / 遮挡 / 兜底卡
    if slot_idx then
        state.slots[slot_idx] = {
            x = cx, y = cy, w = cw, h = ch, r = cr, a = A,
            shortcut_manager = true,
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
    -- 快捷键设置专属高不透明度叠层：基础 75%，随全局玻璃不透明度在默认值
    -- 之上继续增强，最高对应默认设置的 175%（可见不透明度封顶 98.5%）。
    local extra_veil = extra_opacity_veil(state)
    if extra_veil > 0.001 then
        ass:round_rect(cx, cy, cw, ch, cr, "22140E", extra_veil * A, 0, nil, nil)
    end

    -- 3) 数据
    local cats = kb_categories(kb)
    local active_cat = nil
    for i = 1, #cats do
        if cats[i].id == ui.cat_id then active_cat = cats[i]; break end
    end
    if not active_cat then active_cat = cats[1] end
    ui.cat_id = active_cat and active_cat.id or nil

    local rows = {}
    if active_cat then rows = kb_actions(kb, active_cat.id) end

    local selected_idx = nil
    for i = 1, #rows do
        if rows[i].id == ui.selected_id then selected_idx = i; break end
    end
    if not selected_idx then
        if #rows > 0 then
            selected_idx = 1
            ui.selected_id = rows[1].id
        else
            ui.selected_id = nil
        end
        ui.ensure_visible = true
    end

    local capturing_id = kb_capturing(kb)
    local svc_message = kb_message(kb)

    -- 4) 布局
    local pad_x = floor(22 * s + 0.5)
    local header_h = floor(66 * s + 0.5)
    local footer_pad_top = floor(10 * s + 0.5)
    local footer_pad_bottom = floor(10 * s + 0.5)
    local help_h = floor(18 * s + 0.5)
    local btn_h = floor(38 * s + 0.5)
    local footer_h = footer_pad_top + btn_h + help_h + footer_pad_bottom
    local footer_y = cy + ch - footer_h
    local body_top = cy + header_h
    local body_bottom = max(body_top + 1, footer_y - floor(8 * s + 0.5))
    local content_w = max(1, cw - 2 * pad_x)

    -- 侧栏宽度：默认 170*s，窄面板收到 140*s（更窄时再降为 108*s）
    local sb_w = (cw < floor(680 * s + 0.5)) and floor(140 * s + 0.5) or floor(170 * s + 0.5)
    if cw < floor(500 * s + 0.5) then sb_w = floor(108 * s + 0.5) end
    sb_w = max(1, min(sb_w, max(1, content_w - floor(40 * s + 0.5))))
    local sb_x = cx + pad_x
    local sb_y = body_top + floor(6 * s + 0.5)
    local sb_bottom = body_bottom
    local sb_avail = max(1, sb_bottom - sb_y)

    local cat_gap = floor(4 * s + 0.5)
    local cat_h = floor(36 * s + 0.5)
    local cat_n = #cats
    if cat_n > 0 then
        local total_h = cat_n * cat_h + (cat_n - 1) * cat_gap
        if total_h > sb_avail then
            cat_h = max(floor(26 * s + 0.5), floor((sb_avail - (cat_n - 1) * cat_gap) / cat_n))
            total_h = cat_n * cat_h + (cat_n - 1) * cat_gap
            if total_h > sb_avail then
                cat_gap = floor(2 * s + 0.5)
                cat_h = max(floor(24 * s + 0.5), floor((sb_avail - (cat_n - 1) * cat_gap) / cat_n))
            end
        end
    end

    local sb_gap = floor(16 * s + 0.5)
    local list_x = sb_x + sb_w + sb_gap
    local list_right = cx + cw - pad_x
    local list_w = max(1, list_right - list_x)
    local rhead_h = floor(34 * s + 0.5)
    local vp_x, vp_y = list_x, body_top + rhead_h + floor(4 * s + 0.5)
    local vp_w = list_w
    local vp_h = max(1, body_bottom - vp_y)

    local row_gap = floor(6 * s + 0.5)
    local row_h = floor(56 * s + 0.5)
    local compact = (vp_h < floor(4.4 * row_h + 0.5))
    if compact then
        row_h = floor(50 * s + 0.5)
        row_gap = floor(5 * s + 0.5)
    end
    local row_r = min(floor(16 * s + 0.5), floor(row_h * 0.32))
    local content_h = 0
    if #rows > 0 then
        content_h = #rows * row_h + (#rows - 1) * row_gap + floor(4 * s + 0.5)
    end
    local max_scroll = max(0, content_h - vp_h)
    local scroll = clamp(numv(ui.scroll, 0), 0, max_scroll)
    if ui.ensure_visible then
        if selected_idx then
            local top = (selected_idx - 1) * (row_h + row_gap)
            local bottom = top + row_h
            if top < scroll then scroll = top
            elseif bottom > scroll + vp_h then scroll = bottom - vp_h end
        end
        scroll = clamp(scroll, 0, max_scroll)
        ui.ensure_visible = false
    end
    ui.scroll = scroll
    local sb_reserve = (max_scroll > 0) and floor(10 * s + 0.5) or 0
    local row_w = max(1, vp_w - sb_reserve)
    local list_clip = ass_draw.clip(vp_x, vp_y, vp_x + vp_w, vp_y + vp_h)

    -- 两击确认过期清理（不额外起定时器；下一次重绘自然刷新）
    local confirm_until_val = numv(ui.confirm_reset_until, 0)
    if confirm_until_val ~= 0 and now > confirm_until_val then
        ui.confirm_reset_until = 0
        if ui.note_tone == "confirm" then
            ui.note = nil
            ui.note_until = 0
            ui.note_tone = nil
        end
        -- 只请求一次重绘，让“确认恢复全部”的按钮外观及时回到普通态；
        -- 下一帧 confirm_reset_until 已为 0，不会形成重绘循环。
        request_redraw(ctx)
    end
    local confirming = numv(ui.confirm_reset_until, 0) > now and numv(ui.confirm_reset_until, 0) > 0

    -- 5) 局部动作闭包
    local function clear_confirm()
        ui.confirm_reset_until = 0
        if ui.note_tone == "confirm" then
            ui.note = nil
            ui.note_until = 0
            ui.note_tone = nil
        end
    end

    local function set_note(text, tone, dur)
        ui.note = tostring(text or "")
        ui.note_tone = tone or "info"
        ui.note_until = now_time() + (dur or 4.0)
    end

    -- 服务失败时通常已经把本地化原因写进 kb:message()（返回值第二项可能是
    -- "conflict" / "save_failed" 这类内部错误码，不直接展示给用户）。
    local function fail_note(fallback)
        ui.note = nil
        ui.note_until = 0
        ui.note_tone = nil
        local m = kb_message(kb)
        if not m then set_note(fallback, "warning", 4.0) end
    end

    local function do_close()
        close_panel(state, kb, ctx, ui)
        request_redraw(ctx)
    end

    local function do_begin_capture(row_id)
        local t = now_time()
        clear_confirm()
        ui.selected_id = row_id
        ui.note = nil
        ui.note_until = 0
        ui.note_tone = nil
        local okc, res, err = pcall(kb.begin_capture, kb, row_id)
        if not okc then
            set_note("开始捕获失败：" .. tostring(res), "warning", 4.0)
        elseif res == false then
            fail_note("开始捕获失败，请稍后重试")
        else
            ui.note_until = t - 0.01
        end
        request_redraw(ctx)
    end

    local function do_reset_current()
        clear_confirm()
        local sid = ui.selected_id
        if sid == nil then
            set_note("请先选择一个功能", "warning", 3.0)
            request_redraw(ctx)
            return
        end
        if not kb_overridden(kb, sid) then
            set_note("当前已是默认按键", "info", 3.0)
            request_redraw(ctx)
            return
        end
        local okr, res, err = pcall(kb.reset_action, kb, sid)
        if not okr then
            set_note("恢复当前默认失败：" .. tostring(res), "warning", 4.0)
        elseif res == false then
            fail_note("恢复当前默认失败，请稍后重试")
        else
            set_note("已恢复当前功能的默认按键", "success", 3.5)
        end
        request_redraw(ctx)
    end

    local function do_reset_all()
        local t = now_time()
        local until_t = numv(ui.confirm_reset_until, 0)
        if until_t > 0 and t <= until_t then
            ui.confirm_reset_until = 0
            local okr, res, err = pcall(kb.reset_all, kb)
            if not okr then
                set_note("恢复全部默认失败：" .. tostring(res), "warning", 4.0)
            elseif res == false then
                fail_note("恢复全部默认失败，请稍后重试")
            else
                set_note("已全部恢复默认按键", "success", 3.5)
            end
        else
            ui.confirm_reset_until = t + 2.5
            set_note("再次点击「确认恢复全部」以恢复全部默认按键", "confirm", 2.6)
        end
        request_redraw(ctx)
    end

    -- 6) 命中注册助手
    local function ah(id, x, y, w, h, opts)
        if type(hit) == "table" and type(hit.add) == "function" then
            pcall(hit.add, hit, id, x, y, w, h, opts)
        end
    end

    -- 滚动逻辑：main 传入 +1 向上滚（内容上移），-1 向下滚。
    local function scroll_wheel(d)
        local dd = d
        if type(dd) == "table" then dd = dd.delta or dd.y or dd.dir or 0 end
        dd = tonumber(dd) or 0
        if dd == 0 or max_scroll <= 0 then return end
        local step = max(8, floor(row_h * 0.85 + 0.5))
        local cur = clamp(numv(ui.scroll, 0), 0, max_scroll)
        if dd > 0 then cur = cur - step
        elseif dd < 0 then cur = cur + step
        else return end
        ui.scroll = clamp(cur, 0, max_scroll)
        request_redraw(ctx)
    end

    local function inside_card(x, y)
        return x and y and x >= cx and x <= cx + cw and y >= cy and y <= cy + ch
    end
    local function inside_list(x, y)
        return x and y and x >= vp_x and x <= vp_x + vp_w and y >= vp_y and y <= vp_y + vp_h
    end

    -- 最底层全屏 blocker（z=300）：吞点击 / 右键 / 滚轮；点击卡片外关闭。
    ah("lg_shortcut_blocker", 0, 0, sw, sh, {
        z = 300,
        cursor = "arrow",
        on_click = function(x, y)
            local px = tonumber(x); local py = tonumber(y)
            if not px then px = tonumber(state.mx) end
            if not py then py = tonumber(state.my) end
            if not inside_card(px, py) then
                do_close()
            end
        end,
        on_rclick = function() end,
        on_wheel = function(d)
            local px = tonumber(state.mx); local py = tonumber(state.my)
            if inside_list(px, py) then scroll_wheel(d) end
        end,
    })
    -- 列表视口背景（z=310）：滚轮滚动；空白区域点击被吞掉且不关闭面板。
    ah("lg_shortcut_list_bg", vp_x, vp_y, vp_w, vp_h, {
        z = 310,
        cursor = "arrow",
        on_wheel = function(d) scroll_wheel(d) end,
    })

    -- 7) 顶部标题区
    local bubble_sz = floor(36 * s + 0.5)
    local bubble_cx = cx + pad_x + bubble_sz * 0.5
    local hdr_mid_y = cy + floor(header_h * 0.5)
    ass:circle(bubble_cx, hdr_mid_y, bubble_sz * 0.5, theme.accent, 0.16,
        max(1, floor(1.1 * s + 0.5)), theme.accent, 0.45)
    ass:icon(bubble_cx, hdr_mid_y, floor(18 * s + 0.5), "settings", theme.accent, 0.98, icons_mod)

    local title_x = cx + pad_x + bubble_sz + floor(13 * s + 0.5)
    local close_sz = floor(34 * s + 0.5)
    local close_x = cx + cw - pad_x - close_sz
    local close_y = cy + floor((header_h - close_sz) * 0.5)
    local hdr_text_w = max(1, close_x - title_x - floor(12 * s + 0.5))

    ass:text(title_x, cy + floor(25 * s + 0.5), "快捷键设置", {
        size = raw_fs(floor(23 * s + 0.5), boost),
        font = theme.font_title, color = theme.text_primary, alpha = 0.98,
        align = 4, shadow = 0.55, max_w = hdr_text_w,
    })
    ass:text(title_x, cy + floor(48 * s + 0.5), "选择一项功能后按下新按键，修改立即生效并自动保存", {
        size = raw_fs(floor(12.2 * s + 0.5), boost),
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
    ah("lg_shortcut_close", close_x, close_y, close_sz, close_sz, {
        z = 313, pill = true, cursor = "hand", tooltip = "关闭|Esc",
        on_click = function() do_close() end,
    })

    -- 顶部分隔线
    local hair = max(1, floor(1 * s + 0.5))
    ass:rect(cx + pad_x, cy + header_h, cw - 2 * pad_x, hair, "FFFFFF", 0.09)

    -- 8) 左侧分类 chips
    local sep_x = sb_x + sb_w + floor(sb_gap * 0.5)
    ass:line(sep_x, body_top + floor(8 * s + 0.5), sep_x,
        body_bottom - floor(2 * s + 0.5), hair, "FFFFFF", 0.07)

    local cat_label_raw = raw_fs(floor(14.2 * s + 0.5), boost)
    local cat_icon_sz = floor(15 * s + 0.5)
    for i = 1, #cats do
        local c = cats[i]
        local ry = sb_y + (i - 1) * (cat_h + cat_gap)
        local active = (active_cat and c.id == active_cat.id)
        local chov = hover(sb_x, ry, sb_w, cat_h)
        local rr = min(floor(12 * s + 0.5), floor(cat_h * 0.38))
        if active then
            ass:round_rect(sb_x, ry, sb_w, cat_h, rr, theme.accent, 0.17,
                max(1, floor(1.2 * s + 0.5)), theme.accent, 0.48)
            local bar_h = max(4, floor(cat_h * 0.42))
            local bar_w = max(2, floor(3 * s + 0.5))
            ass:pill(sb_x + floor(5 * s + 0.5), ry + (cat_h - bar_h) * 0.5,
                bar_w, bar_h, theme.accent, 0.95)
        elseif chov then
            ass:round_rect(sb_x, ry, sb_w, cat_h, rr, "FFFFFF", 0.075,
                hair, "FFFFFF", 0.16)
        else
            ass:round_rect(sb_x, ry, sb_w, cat_h, rr, "FFFFFF", 0.03,
                hair, "FFFFFF", 0.065)
        end

        local icx = sb_x + floor(21 * s + 0.5)
        local icy = ry + cat_h * 0.5
        ass:icon(icx, icy, cat_icon_sz, cat_icon(c),
            active and theme.accent or theme.text_secondary,
            active and 1.0 or (chov and 0.96 or 0.80), icons_mod)

        local tx = sb_x + floor(38 * s + 0.5)
        local tmax = max(1, sb_w - floor(38 * s + 0.5) - floor(9 * s + 0.5))
        local ctitle = cat_title(c)
        ass:text(tx, icy, ctitle, {
            size = cat_label_raw,
            font = active and (theme.font_medium or theme.font_ui) or (theme.font_ui or theme.font_medium),
            color = active and theme.text_primary or theme.text_secondary,
            alpha = active and 1.0 or (chov and 0.96 or 0.85),
            align = 4, shadow = 0.4, max_w = tmax,
        })

        local cid = c.id
        ah("lg_shortcut_cat_" .. tostring(cid), sb_x, ry, sb_w, cat_h, {
            z = 311,
            pill = { x = sb_x, y = ry, w = sb_w, h = cat_h, r = rr },
            cursor = "hand",
            tooltip = "切换到「" .. ctitle .. "」",
            on_click = function()
                clear_confirm()
                ui.cat_id = cid
                ui.selected_id = nil
                ui.scroll = 0
                ui.ensure_visible = true
                request_redraw(ctx)
            end,
        })
    end

    -- 侧栏底部小字说明（空间足够才画）
    if cat_n > 0 then
        local note_x = sb_x + floor(8 * s + 0.5)
        local note_w = max(1, sb_w - floor(16 * s + 0.5))
        local note_raw = raw_fs(floor(10.4 * s + 0.5), boost)
        local note_eff = note_raw * boost
        local note_line_h = note_eff * 1.2
        local note_y = sb_y + cat_n * cat_h + (cat_n - 1) * cat_gap + floor(12 * s + 0.5)
        local note_lines = fit_lines("自定义会覆盖默认键，原默认键自动停用", note_w, note_raw, 2)
        local remain = sb_bottom - note_y
        if #note_lines > 0 and remain >= ceil(#note_lines * note_line_h + 2 * s) then
            local clip_note = ass_draw.clip(sb_x, note_y - floor(2 * s + 0.5), sb_x + sb_w, sb_bottom)
            for li = 1, #note_lines do
                ass:text(note_x, note_y + (li - 0.5) * note_line_h, note_lines[li], {
                    size = note_raw, font = theme.font_ui, color = theme.text_muted,
                    alpha = 0.62, align = 4, shadow = 0.3, clip = clip_note, max_w = note_w + 2,
                })
            end
        end
    end

    -- 9) 右侧分类标题 + 项目数徽标
    local rtitle = active_cat and cat_title(active_cat) or "快捷功能"
    local rtitle_raw = raw_fs(floor(20.5 * s + 0.5), boost)
    local count_txt = tostring(#rows) .. " 项"
    local cb_raw = raw_fs(floor(11.5 * s + 0.5), boost)
    local cb_pad = floor(10 * s + 0.5)
    local cb_h = floor(22 * s + 0.5)
    local cb_w = ceil(tw(count_txt, cb_raw) * 1.04) + 2 * cb_pad
    local cb_x = list_right - cb_w
    local rhead_cy = body_top + rhead_h * 0.5
    ass:round_rect(cb_x, rhead_cy - cb_h * 0.5, cb_w, cb_h, cb_h * 0.5,
        "FFFFFF", 0.06, hair, "FFFFFF", 0.14)
    ass:text(cb_x + cb_w * 0.5, rhead_cy, count_txt, {
        size = cb_raw, font = theme.font_medium or theme.font_ui,
        color = theme.text_secondary, alpha = 0.86, align = 5, shadow = 0.3,
        max_w = max(1, cb_w - 2),
    })
    ass:text(list_x, rhead_cy, rtitle, {
        size = rtitle_raw, font = theme.font_title, color = theme.text_primary,
        alpha = 0.97, align = 4, shadow = 0.5,
        max_w = max(1, cb_x - list_x - floor(10 * s + 0.5)),
    })

    -- 10) 动作列表行
    local row_label_raw = raw_fs(floor((compact and 15.5 or 16.5) * s + 0.5), boost)
    local row_desc_raw = raw_fs(floor((compact and 12.5 or 13.2) * s + 0.5), boost)
    local label_eff = row_label_raw * boost
    local desc_eff = row_desc_raw * boost
    local desc_line_h = desc_eff * 1.14
    local text_gap = desc_eff * (compact and 0.13 or 0.14)
    local left_pad = floor(16 * s + 0.5)
    local right_pad = floor(14 * s + 0.5)
    local key_sep_gap = floor(14 * s + 0.5)
    local key_eff = floor((compact and 12.6 or 13.2) * s + 0.5)
    local badge_eff = floor(11.2 * s + 0.5)
    local key_h = floor(25 * s + 0.5)
    local capture_eff = floor((compact and 12.2 or 12.8) * s + 0.5)
    local badge_gap = floor(7 * s + 0.5)
    local badge_raw = raw_fs(badge_eff, boost)
    local badge_padx = floor(7 * s + 0.5)
    local badge_w = ceil(tw("自定义", badge_raw) * 1.04) + 2 * badge_padx
    local badge_h = floor(21 * s + 0.5)

    for i = 1, #rows do
        local a = rows[i]
        local rid = a.id
        local ry = vp_y - scroll + (i - 1) * (row_h + row_gap)
        if ry + row_h > vp_y + 0.01 and ry < vp_y + vp_h - 0.01 then
            local is_sel = (rid == ui.selected_id)
            local is_cap = (capturing_id ~= nil and rid == capturing_id)
            local r_hov = (not is_cap) and hover(vp_x, ry, row_w, row_h)
            local rcy = ry + row_h * 0.5
            local pulse = is_cap and (0.5 + 0.5 * sin(now * 4.2)) or 0

            -- 行卡片
            if is_cap then
                ass:round_rect(vp_x, ry, row_w, row_h, row_r, theme.accent, 0.17 + 0.05 * pulse,
                    max(1, floor(1.6 * s + 0.5)), theme.accent, 0.72 + 0.2 * pulse, list_clip)
            elseif is_sel then
                ass:round_rect(vp_x, ry, row_w, row_h, row_r, theme.accent,
                    r_hov and 0.15 or 0.115, max(1, floor(1.1 * s + 0.5)), theme.accent,
                    r_hov and 0.45 or 0.34, list_clip)
            else
                ass:round_rect(vp_x, ry, row_w, row_h, row_r, "FFFFFF",
                    r_hov and 0.075 or 0.04, hair, "FFFFFF",
                    r_hov and 0.16 or 0.08, list_clip)
            end

            -- 右侧 keycap / 捕获提示区域
            local avail_w = max(1, row_w - left_pad - right_pad)
            local max_zone = min(floor(250 * s + 0.5), floor(row_w * 0.45))
            max_zone = max(floor(70 * s + 0.5), max_zone)
            local text_min = floor(150 * s + 0.5)
            if avail_w - key_sep_gap - max_zone < text_min then
                max_zone = max(floor(56 * s + 0.5), avail_w - key_sep_gap - text_min)
            end

            local zone_w, zone_mode, cap_layout, key_layout, badge_show, ghost_layout
            if is_cap then
                zone_mode = "capture"
                cap_layout = make_capture_layout(max_zone, capture_eff, s, boost)
                zone_w = cap_layout.w
                badge_show = false
            else
                zone_mode = "normal"
                local keys = kb_keys(kb, rid)
                badge_show = kb_overridden(kb, rid)
                local rem_zone = max_zone
                if badge_show then rem_zone = max(1, max_zone - badge_w - badge_gap) end
                if #keys > 0 then
                    key_layout = make_key_layout(keys, rem_zone, key_eff, s, boost, key_h)
                end
                if not key_layout then
                    ghost_layout = make_pill_layout("未绑定", rem_zone, key_eff * 0.96, s, boost, 9, 22)
                end
                zone_w = (badge_show and (badge_w + badge_gap) or 0)
                    + (key_layout and key_layout.total or 0)
                    + (ghost_layout and ghost_layout.w or 0)
                if zone_w > max_zone then zone_w = max_zone end
            end
            local key_sep = (zone_w > 0) and key_sep_gap or 0
            local text_col_w = max(1, avail_w - key_sep - zone_w)
            local text_x = vp_x + left_pad

            -- 左侧文字：标题 + 最多两行说明
            local label = tostring(a.label or rid or "")
            if label == "" then label = tostring(rid or "") end
            local desc = tostring(a.desc or "")
            if desc == "" then desc = "点击后按下新按键，修改会立即生效并自动保存" end
            local desc_lines = fit_lines(desc, text_col_w, row_desc_raw, 2)
            if #desc_lines == 0 then desc_lines = { " " } end
            local block_h = label_eff + text_gap + #desc_lines * desc_line_h
            local block_top = rcy - block_h * 0.5
            ass:text(text_x, block_top + label_eff * 0.5, label, {
                size = row_label_raw, font = theme.font_medium or theme.font_ui,
                color = (is_cap or is_sel) and theme.text_primary or theme.text_secondary,
                alpha = is_cap and 1.0 or (is_sel and 0.98 or (r_hov and 0.96 or 0.90)),
                align = 4, shadow = 0.45, clip = list_clip, max_w = text_col_w,
            })
            local desc_y0 = block_top + label_eff + text_gap
            for li = 1, #desc_lines do
                ass:text(text_x, desc_y0 + (li - 0.5) * desc_line_h, desc_lines[li], {
                    size = row_desc_raw, font = theme.font_ui,
                    color = is_cap and theme.text_primary or theme.text_muted,
                    alpha = is_cap and 0.86 or (is_sel and 0.82 or 0.74),
                    align = 4, shadow = 0.35, clip = list_clip, max_w = text_col_w + 2,
                })
            end

            -- 绘制右侧区域（右对齐）
            local zx = vp_x + row_w - right_pad - zone_w
            if zone_mode == "capture" and cap_layout then
                local cap = cap_layout
                local x0 = vp_x + row_w - right_pad - cap.w
                local kh = cap.h
                ass:round_rect(x0, rcy - kh * 0.5, cap.w, kh, kh * 0.5,
                    theme.accent, 0.24, max(1, floor(1.2 * s + 0.5)), theme.accent_soft, 0.72, list_clip)
                local dot_x = x0 + cap.pad + cap.dot_r
                ass:circle(dot_x, rcy, cap.dot_r, theme.accent_soft, 0.70 + 0.30 * pulse, 0, nil, nil, list_clip)
                local tx0 = x0 + cap.pad + 2 * cap.dot_r + cap.dot_gap
                ass:text(tx0, rcy, cap.label, {
                    size = cap.fs_raw, font = theme.font_medium or theme.font_ui,
                    color = theme.text_primary, alpha = 0.98, align = 4, shadow = 0.3,
                    clip = list_clip, max_w = max(1, x0 + cap.w - cap.pad - tx0),
                })
            elseif zone_mode == "normal" then
                local ox = zx
                if badge_show then
                    local by = rcy - badge_h * 0.5
                    ass:round_rect(ox, by, badge_w, badge_h, badge_h * 0.5, theme.accent, 0.14,
                        max(1, floor(1 * s + 0.5)), theme.accent, 0.36, list_clip)
                    ass:text(ox + badge_w * 0.5, rcy, "自定义", {
                        size = badge_raw, font = theme.font_medium or theme.font_ui,
                        color = theme.accent_soft, alpha = 0.95, align = 5, shadow = 0.25,
                        clip = list_clip, max_w = max(1, badge_w - 2 * badge_padx + 2),
                    })
                    ox = ox + badge_w + badge_gap
                end
                if key_layout then
                    local kl = key_layout
                    local k_r = min(floor(7 * s + 0.5), floor(kl.key_h * 0.42))
                    for ki = 1, #kl.labels do
                        local kw = kl.widths[ki]
                        ass:round_rect(ox, rcy - kl.key_h * 0.5, kw, kl.key_h, k_r,
                            "FFFFFF", is_sel and 0.13 or 0.105, hair, "FFFFFF",
                            is_sel and 0.28 or 0.22, list_clip)
                        ass:text(ox + kw * 0.5, rcy, kl.labels[ki], {
                            size = kl.fs_raw, font = theme.font_medium or theme.font_ui,
                            color = theme.text_primary, alpha = 0.95, align = 5, shadow = 0.3,
                            clip = list_clip, max_w = max(1, kw - 2 * kl.pad + floor(2 * s + 0.5)),
                        })
                        ox = ox + kw + kl.gap
                    end
                elseif ghost_layout then
                    local gh = ghost_layout
                    ass:round_rect(ox, rcy - gh.h * 0.5, gh.w, gh.h, gh.h * 0.5,
                        "FFFFFF", 0.03, hair, "FFFFFF", 0.10, list_clip)
                    ass:text(ox + gh.w * 0.5, rcy, gh.label, {
                        size = gh.fs_raw, font = theme.font_ui, color = theme.text_muted,
                        alpha = 0.74, align = 5, shadow = 0.25, clip = list_clip,
                        max_w = max(1, gh.w - 2 * gh.pad + 2),
                    })
                end
            end

            -- 命中区：只注册可见且手工 clamp 到列表视口的区域
            local hy1 = max(ry, vp_y)
            local hy2 = min(ry + row_h, vp_y + vp_h)
            if hy2 - hy1 > 0.5 and row_w > 1 then
                local row_label = label
                ah("lg_shortcut_row_" .. tostring(rid), vp_x, hy1, row_w, hy2 - hy1, {
                    z = 311,
                    pill = { x = vp_x, y = hy1, w = row_w, h = hy2 - hy1, r = row_r },
                    cursor = "hand",
                    tooltip = is_cap and "请按下新按键…（Esc 取消）"
                        or ("更改「" .. row_label .. "」的快捷键"),
                    on_click = function() do_begin_capture(rid) end,
                })
            end
        end
    end

    -- 空分类占位
    if #rows == 0 and vp_h > floor(40 * s + 0.5) then
        local ey = vp_y + vp_h * 0.40
        ass:icon(vp_x + row_w * 0.5, ey, floor(34 * s + 0.5), "settings",
            theme.text_muted, 0.45, nil, list_clip)
        ass:text(vp_x + row_w * 0.5, ey + floor(36 * s + 0.5), "此分类暂无可用快捷键", {
            size = raw_fs(floor(16 * s + 0.5), boost), font = theme.font_medium or theme.font_ui,
            color = theme.text_secondary, alpha = 0.76, align = 5, shadow = 0.4,
            clip = list_clip, max_w = max(1, row_w - floor(20 * s + 0.5)),
        })
        ass:text(vp_x + row_w * 0.5, ey + floor(60 * s + 0.5), "可在左侧切换其他分类", {
            size = raw_fs(floor(12 * s + 0.5), boost), font = theme.font_ui,
            color = theme.text_muted, alpha = 0.62, align = 5, shadow = 0.3,
            clip = list_clip, max_w = max(1, row_w - floor(20 * s + 0.5)),
        })
    end

    -- 滚动条
    if max_scroll > 0 and vp_h > floor(16 * s + 0.5) then
        local track_w = max(2, floor(3 * s + 0.5))
        local track_x = vp_x + vp_w - track_w - floor(2 * s + 0.5)
        local track_y = vp_y + floor(2 * s + 0.5)
        local track_h = max(1, vp_h - floor(4 * s + 0.5))
        local ratio = min(1, vp_h / max(1, content_h))
        local thumb_h = min(track_h, max(floor(24 * s + 0.5), floor(track_h * ratio)))
        local travel = track_h - thumb_h
        local thumb_y = track_y + (max_scroll > 0 and (scroll / max_scroll) * travel or 0)
        ass:round_rect(track_x, track_y, track_w, track_h, track_w * 0.5,
            "FFFFFF", 0.08, 0, nil, nil, list_clip)
        ass:round_rect(track_x, thumb_y, track_w, thumb_h, track_w * 0.5,
            theme.accent, 0.66, 0, nil, nil, list_clip)
    end

    -- 11) 底部状态 + 按钮
    ass:rect(cx + pad_x, footer_y, cw - 2 * pad_x, hair, "FFFFFF", 0.09)
    local action_cy = footer_y + footer_pad_top + btn_h * 0.5

    local msg, tone
    if type(ui.note) == "string" and ui.note ~= "" and now < numv(ui.note_until, 0) then
        msg = ui.note
        tone = ui.note_tone or "info"
    else
        if ui.note ~= nil then
            ui.note = nil
            ui.note_until = 0
            ui.note_tone = nil
            request_redraw(ctx)
        end
        if type(svc_message) == "string" and svc_message:gsub("%s+", "") ~= "" then
            msg = svc_message
            tone = guess_tone(svc_message)
        else
            msg = "选择一项功能后按下新按键，修改立即生效并自动保存"
            tone = "fixed"
        end
    end
    msg = tostring(msg or ""):gsub("[\r\n]+", " ")

    -- 按钮排布：空间不足自动切短标签并收紧内边距；常规窗口保留完整按钮名。
    local labels = { "恢复当前默认", confirming and "确认恢复全部" or "全部恢复到默认", "关闭" }
    local short_labels = { "恢复当前", confirming and "确认全部恢复" or "全部恢复", "关闭" }
    local btn_icons = { "reset", "refresh", "close" }
    local btn_fs_eff = floor(13.2 * s + 0.5)
    local btn_pad = floor(13 * s + 0.5)
    local btn_icon = floor(13.5 * s + 0.5)
    local btn_icon_gap = floor(6 * s + 0.5)
    local btn_gap = floor(8 * s + 0.5)

    local function compute_buttons(labels_)
        local fs_raw_ = raw_fs(btn_fs_eff, boost)
        local widths_, total_ = {}, 0
        for bi = 1, #labels_ do
            local bw_ = ceil(tw(labels_[bi], fs_raw_) * 1.05) + 2 * btn_pad + btn_icon + btn_icon_gap
            widths_[bi] = bw_
            total_ = total_ + bw_
        end
        total_ = total_ + (#labels_ - 1) * btn_gap
        return total_, widths_, fs_raw_
    end

    local btn_total, btn_widths, btn_fs_raw = compute_buttons(labels)
    if btn_total > content_w - floor(140 * s + 0.5) then
        labels = short_labels
        btn_pad = floor(9 * s + 0.5)
        btn_icon_gap = floor(4 * s + 0.5)
        btn_gap = floor(6 * s + 0.5)
        btn_total, btn_widths, btn_fs_raw = compute_buttons(labels)
    end
    local shrink_guard = 0
    while btn_total > content_w - floor(12 * s + 0.5) and shrink_guard < 30 do
        shrink_guard = shrink_guard + 1
        if btn_pad > floor(5 * s + 0.5) then
            btn_pad = btn_pad - 1
        elseif btn_gap > floor(3 * s + 0.5) then
            btn_gap = btn_gap - 1
        elseif btn_fs_eff > floor(10 * s + 0.5) then
            btn_fs_eff = btn_fs_eff - 1
            btn_pad = floor(8 * s + 0.5)
        else
            break
        end
        btn_total, btn_widths, btn_fs_raw = compute_buttons(labels)
    end
    if btn_total > content_w - floor(8 * s + 0.5) then
        btn_icon = 0
        btn_icon_gap = 0
        btn_pad = max(3, floor(6 * s + 0.5))
        btn_total, btn_widths, btn_fs_raw = compute_buttons(labels)
    end

    local msg_gap = floor(14 * s + 0.5)
    local msg_avail = content_w - btn_total - msg_gap
    local show_msg = msg_avail >= floor(60 * s + 0.5)

    if show_msg then
        local msg_raw = raw_fs(floor(12.8 * s + 0.5), boost)
        local dot_r = max(2, floor(3 * s + 0.5))
        local dot_gap = floor(8 * s + 0.5)
        local msg_text_w = max(1, msg_avail - 2 * dot_r - dot_gap)
        local lines = fit_lines(msg, msg_text_w, msg_raw, 2)
        if #lines == 0 then lines = { " " } end
        local col, ma = theme.text_muted, 0.78
        if tone == "success" then col, ma = theme.success, 0.96
        elseif tone == "warning" or tone == "confirm" then col, ma = theme.warning, 0.97
        elseif tone == "error" then col, ma = theme.danger, 0.97
        elseif tone == "info" then col, ma = theme.accent_soft, 0.96
        end
        local lh = msg_raw * boost * 1.18
        local total_h = #lines * lh
        local dot_x = cx + pad_x + dot_r
        ass:circle(dot_x, action_cy, dot_r, col, (tone == "fixed") and 0.55 or 0.9)
        local tx = dot_x + dot_r + dot_gap
        for li = 1, #lines do
            local yy = action_cy - total_h * 0.5 + (li - 0.5) * lh
            ass:text(tx, yy, lines[li], {
                size = msg_raw, font = theme.font_ui, color = col, alpha = ma,
                align = 4, shadow = 0.35, max_w = msg_text_w + 2,
            })
        end
    end

    local bx = cx + cw - pad_x - btn_total
    for bi = 1, #labels do
        local bwid = btn_widths[bi]
        local by = action_cy - btn_h * 0.5
        local b_hov = hover(bx, by, bwid, btn_h)
        local is_confirm = (bi == 2 and confirming)
        local cur_over = false
        if bi == 1 and ui.selected_id ~= nil then
            cur_over = kb_overridden(kb, ui.selected_id)
        end
        local visual_enabled = is_confirm or bi == 3 or (bi == 2 and #cats > 0) or (bi == 1 and cur_over)

        local fill_col, fill_a = "FFFFFF", 0.07
        local bd_col, bd_a = "FFFFFF", 0.22
        local txt_col, txt_a = theme.text_primary, 0.94
        local icol, ia = theme.text_secondary, 0.90
        if is_confirm then
            fill_col, fill_a = theme.warning, (b_hov and 0.26 or 0.18)
            bd_col, bd_a = theme.warning, (b_hov and 0.90 or 0.72)
            txt_col, txt_a = theme.text_primary, 1.0
            icol, ia = theme.warning, 1.0
        elseif not visual_enabled then
            fill_col, fill_a = "FFFFFF", 0.028
            bd_col, bd_a = "FFFFFF", 0.08
            txt_col, txt_a = theme.text_muted, 0.54
            icol, ia = theme.text_muted, 0.50
        elseif b_hov then
            fill_col, fill_a = theme.accent, 0.14
            bd_col, bd_a = theme.accent, 0.52
            txt_col, txt_a = theme.text_primary, 0.98
            icol, ia = theme.accent_soft, 0.98
        end

        ass:round_rect(bx, by, bwid, btn_h, btn_h * 0.5, fill_col, fill_a,
            max(1, floor(1.1 * s + 0.5)), bd_col, bd_a)
        local cx_content = bx + btn_pad
        if btn_icon > 0 then
            ass:icon(cx_content + btn_icon * 0.5, action_cy, btn_icon, btn_icons[bi], icol, ia, icons_mod)
            cx_content = cx_content + btn_icon + btn_icon_gap
        end
        ass:text(cx_content, action_cy, labels[bi], {
            size = btn_fs_raw, font = theme.font_medium or theme.font_ui,
            color = txt_col, alpha = txt_a, align = 4, shadow = 0.35,
            max_w = max(1, bx + bwid - btn_pad - cx_content),
        })

        local bid = "lg_shortcut_btn_close"
        local tip = "关闭|Esc"
        if bi == 1 then
            bid = "lg_shortcut_btn_reset_current"
            tip = "恢复所选功能的默认按键"
        elseif bi == 2 then
            bid = "lg_shortcut_btn_reset_all"
            tip = confirming and "再次点击以确认恢复全部默认"
                or "将全部自定义按键恢复为默认（需点击两次确认）"
        end
        local btn_index = bi
        ah(bid, bx, by, bwid, btn_h, {
            z = 312,
            pill = { x = bx, y = by, w = bwid, h = btn_h, r = btn_h * 0.5 },
            cursor = "hand", tooltip = tip,
            on_click = function()
                if btn_index == 1 then do_reset_current()
                elseif btn_index == 2 then do_reset_all()
                else do_close() end
            end,
        })
        bx = bx + bwid + btn_gap
    end

    -- 12) 最底层帮助小字：保存路径 + Esc 提示
    local help_raw = raw_fs(floor(10.6 * s + 0.5), boost)
    local help_y = footer_y + footer_pad_top + btn_h + help_h * 0.5
    local left_txt = "自定义按键保存在 portable_config/lg_shortcuts.json"
    local right_txt = "Esc 取消捕获 · 关闭界面"
    local rwidth = tw(right_txt, help_raw)
    local lwidth = tw(left_txt, help_raw)
    local hgap = floor(16 * s + 0.5)
    if lwidth + rwidth + hgap <= content_w then
        ass:text(cx + pad_x, help_y, left_txt, {
            size = help_raw, font = theme.font_ui, color = theme.text_muted,
            alpha = 0.62, align = 4, shadow = 0.25, max_w = content_w - rwidth - hgap,
        })
        ass:text(cx + cw - pad_x, help_y, right_txt, {
            size = help_raw, font = theme.font_ui, color = theme.text_muted,
            alpha = 0.68, align = 6, shadow = 0.25,
        })
    else
        ass:text(cx + cw - pad_x, help_y, right_txt, {
            size = help_raw, font = theme.font_ui, color = theme.text_muted,
            alpha = 0.68, align = 6, shadow = 0.25, max_w = content_w,
        })
        local lmax = content_w - rwidth - hgap
        if lmax > floor(50 * s + 0.5) then
            ass:text(cx + pad_x, help_y, left_txt, {
                size = help_raw, font = theme.font_ui, color = theme.text_muted,
                alpha = 0.62, align = 4, shadow = 0.25, max_w = lmax,
            })
        end
    end
end

return M
