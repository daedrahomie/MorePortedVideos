--[[
    liquid_glass_ui / services / danmaku.lua

    哔哩哔哩原生弹幕：拉 XML → 解析 → 独立 OSD 叠加层（ass-events）按 DWM VBlank
    硬件 VSync 逐帧绘制，不再落盘 .ass、不再挂字幕轨。

    数据源（公开接口，无需登录）：
      主：https://api.bilibili.com/x/v2/dm/web/seg.so?type=1&oid=<cid>&segment_index=<idx>
          （桌面 Web Protobuf 分段弹幕，纯 Lua wire 解码）
      备：https://api.bilibili.com/x/v1/dm/list.so?oid=<cid>
          https://comment.bilibili.com/<cid>.xml
      curl --compressed 负责 deflate 解压；cid 由 ytdlp 元数据或
      https://api.bilibili.com/x/web-interface/view?bvid=<BV...> 提供。

    纯函数（可单测）：
      M.parse_xml(xml)            -> { {t,mode,size,color,text}, ... }
      M.parse_seg_protobuf(bin)   -> { {t,mode,size,color,text,...}, ... }
      M.build_ass(items, opts, width, height[, cc_cues]) -> ass 文本（向后兼容）
      M.measure(text, size)       -> 估算像素宽
      M._create_clock()           -> 相位锁定虚拟播放时钟
      M.layout_items(items, opts, width, height) -> 轨道分配 / 布局
      M.render_frame_ass(layout, t_now)          -> 当前帧 ass-events 文本
    副作用：
      M.fetch(cid, cb[, opts])    -> 异步 curl；cb(items|nil, err)（items._source = seg.so|xml）
      M.apply(items, opts, cb, cc_cues) / M.disable() /
      M.cleanup() / M.set_cc_cues(cues) / M.set_cid(cid) /
      M.set_perf_lite(flag) / M.status()
      M.defaults()                -> M.DEFAULT 的副本（外部不可直接改 M.DEFAULT）
      M.remove_ytdlp_xml_tracks() -> 移除 yt-dlp 塞进来的不可渲染 XML 弹幕轨

    运行时：mpv Lua（Lua 5.1 / LuaJIT）——无 //、无位运算、无 goto。
]]

local mp = require("mp")
local utils = require("mp.utils")

local M = {}

local CACHE_SUB = "lg_danmaku"
local CURL_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

M.DEFAULT = {
    enabled = false,
    font_scale = 1.0,   -- 字号倍率（相对 sub-font-size）
    opacity = 0.85,     -- 整体不透明度
    speed = 1.0,        -- 滚动速度倍率（越大越快）
    density = 1.6,      -- 同屏密度（0.3~1.6）：bilibili 默认最高密度，可在弹幕设置滑块调低
    area = 0.85,        -- 弹幕占用画面高度比例（0.2~1.0），默认保留底部字幕安全区
    ttl = 5.0,          -- 兼容旧参：未提供 fixed_ttl 时的顶/底停留秒数
    fixed_ttl = 5.0,    -- 顶部/底部弹幕停留秒数
    scroll_dur = 12.0,  -- 1920 宽度下滚动基准时长（约 160 px/s）
    outline_ratio = 0.042, -- 描边宽度按字号等比缩放（28px ≈ 1.18，clamp 0.65~1.80）
    bold = false,
    max_items = 24000,  -- 单次最多渲染多少条（热门视频不再被 4000 砍掉）
}

local state = {
    opts = nil,
    items = nil,
    ass_path = nil,      -- 旧版缓存 .ass 路径（兼容字段，新版恒为 nil）
    track_id = nil,      -- 旧版弹幕字幕轨 id（兼容字段）
    cid = nil,
    url = nil,
    prev_sid = nil,      -- 旧版字幕轨快照（兼容字段）
    cc_cues = nil,       -- 独立 CC 字幕（网页字幕） cues，可选
    enabled = false,
    ov_danmaku = nil,    -- 独立 OSD 弹幕层（ass-events, z=0）
    layout = nil,        -- M.layout_items 的产物
    clock = nil,         -- M._create_clock() 虚拟播放时钟
    perf_lite = false,
    hi_res_active = false,
    vsync_timer = nil,
    last_vb = -1,
    last_dwm_refresh = 0,
    last_ass = nil,
    hooks_registered = false,
}

local function copy(t)
    local o = {}
    for k, v in pairs(t or {}) do o[k] = v end
    return o
end

--- 默认参数副本：外部改返回值不会污染 M.DEFAULT
function M.defaults()
    return copy(M.DEFAULT)
end

local function opts_now()
    return state.opts or M.DEFAULT
end

--- 诊断日志：纯标准 Lua 测试环境（无 mp.msg）下静默跳过；永不抛错
local function info_log(fmt, ...)
    if type(mp) == "table" and mp.msg and type(mp.msg.info) == "function" then
        local msg = string.format(fmt, ...)
        pcall(mp.msg.info, msg)
    end
end

-- ---------------------------------------------------------------- 纯函数

--- 粗略估算文本像素宽：按 UTF-8 码点迭代；3+ 字节 1.0em，2 字节 0.6em，ASCII 0.55em
function M.measure(text, size)
    local w = 0
    local s = tostring(text or "")
    for ch in s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        local n = #ch
        if n >= 3 then
            w = w + 1.0
        elseif n == 2 then
            w = w + 0.6
        else
            w = w + 0.55
        end
    end
    return w * size
end

--- 码点 → UTF-8 字节串
local function utf8_char(cp)
    cp = math.floor(tonumber(cp) or 0)
    if cp < 0 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then
        cp = 0xFFFD
    end
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 64), 0x80 + (cp % 64))
    elseif cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 4096),
            0x80 + (math.floor(cp / 64) % 64), 0x80 + (cp % 64))
    end
    return string.char(0xF0 + math.floor(cp / 262144),
        0x80 + (math.floor(cp / 4096) % 64),
        0x80 + (math.floor(cp / 64) % 64), 0x80 + (cp % 64))
end
M._utf8_char = utf8_char

local function xml_unescape(s)
    s = tostring(s or "")
    s = s:gsub("&#[xX](%x+);", function(h) return utf8_char(tonumber(h, 16)) end)
    s = s:gsub("&#(%d+);", function(d) return utf8_char(tonumber(d, 10)) end)
    s = s:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", '"'):gsub("&apos;", "'")
    return (s:gsub("&amp;", "&"))
end
M._xml_unescape = xml_unescape

local function split_commas(s)
    local t = {}
    for part in (tostring(s or "") .. ","):gmatch("([^,]*),") do
        t[#t + 1] = part
    end
    return t
end

--- 解析哔哩哔哩 XML：<d p="t,mode,size,color,ts,pool,uid,rowid" ...>text</d>
--- 属性顺序/引号风格都容错（p 不一定排第一）
function M.parse_xml(xml)
    -- 兼容桥：fetch 现返回已解析的 items 表；旧调用方执行 parse_xml(fetch结果) 时原样透传
    if type(xml) == "table" then
        return xml
    end
    local out = {}
    if type(xml) ~= "string" then
        return out
    end
    for attrs, text in xml:gmatch("<d%s+([^>]-)>([^<]*)</d>") do
        local p = attrs:match('p%s*=%s*"([^"]*)"') or attrs:match("p%s*=%s*'([^']*)'")
        if p then
            local f = split_commas(p)
            local t = tonumber(f[1])
            if t then
                out[#out + 1] = {
                    t = t,
                    mode = tonumber(f[2]) or 1,
                    size = tonumber(f[3]) or 25,
                    color = tonumber(f[4]) or 0xFFFFFF,
                    text = xml_unescape(text),
                }
            end
        end
    end
    table.sort(out, function(a, b) return a.t < b.t end)
    return out
end

local function ass_time(sec)
    sec = math.max(0, tonumber(sec) or 0)
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = math.floor(sec % 60)
    local cs = math.floor((sec - math.floor(sec)) * 100 + 0.5)
    if cs >= 100 then cs = 99 end
    return string.format("%d:%02d:%02d.%02d", h, m, s, cs)
end

local function ass_escape(text)
    local s = tostring(text or ""):gsub("\\", "\\\\"):gsub("{", "\\{"):gsub("}", "\\}")
    s = s:gsub("\r", ""):gsub("\n", " ")
    return s
end

--- CC 用：保留换行，转成 ASS 的 \N
local function ass_cc_text(text)
    local s = tostring(text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
    s = s:gsub("\\", "\\\\"):gsub("{", "\\{"):gsub("}", "\\}")
    s = s:gsub("\n", "\\N")
    return s
end

--- CC 布局用：转义 ASS 特殊字符，同时保留真实换行与已有的 \N 换行
local function ass_cc_escape(text)
    local s = tostring(text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
    if s == "" then return "" end
    local out = {}
    local pos = 1
    local len = #s
    local function push_seg(seg)
        if seg ~= "" then out[#out + 1] = ass_escape(seg) end
    end
    while pos <= len do
        local nl = s:find("\n", pos, true)
        local bn = s:find("\\N", pos, true)
        if nl and (not bn or nl < bn) then
            push_seg(s:sub(pos, nl - 1))
            out[#out + 1] = "\\N"
            pos = nl + 1
        elseif bn then
            push_seg(s:sub(pos, bn - 1))
            out[#out + 1] = "\\N"
            pos = bn + 2
        else
            push_seg(s:sub(pos))
            break
        end
    end
    return table.concat(out)
end

local function ass_color(rgb)
    local r = math.floor(rgb / 65536) % 256
    local g = math.floor(rgb / 256) % 256
    local b = rgb % 256
    return string.format("&H%02X%02X%02X&", b, g, r)
end

local function clamp_num(v, lo, hi)
    v = tonumber(v)
    if not v or v ~= v then return lo end
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

--- 单条描边宽度：默认按字号等比缩放（0.042），显式 opts.outline 则按 28px 基准缩放
local function outline_for(size, opts)
    local explicit = opts and tonumber(opts.outline) or nil
    if explicit and explicit > 0 then
        return explicit * (size / 28.0)
    end
    local ratio = opts and tonumber(opts.outline_ratio) or nil
    if not ratio or ratio <= 0 then ratio = M.DEFAULT.outline_ratio end
    return clamp_num(size * ratio, 0.65, 1.80)
end

local function shadow_for(size)
    return clamp_num(size * 0.028, 0.50, 1.10)
end

--- 统一计算该画布/参数下的版式参数（build_ass 与 layout_items 共用）
local function style_doc_params(opts, W, H)
    opts = opts or {}
    local base = math.max(12, math.floor(H * 0.026))
    local font = math.max(1, math.floor(base * (tonumber(opts.font_scale) or 1.0)))
    local opacity = clamp_num(opts.opacity or 0.85, 0.0, 1.0)
    local a_text = math.floor(255 * (1 - opacity) + 0.5)
    local a_shadow = math.floor(255 * (1 - opacity * 0.86) + 0.5)
    if a_shadow < a_text then a_shadow = a_text end
    if a_shadow > 255 then a_shadow = 255 end

    local density = clamp_num(opts.density or 1.6, 0.3, 1.6)
    local dnorm = clamp_num((density - 0.3) / 1.3, 0, 1)
    local area_in = clamp_num(opts.area or 0.85, 0.2, 1.0)
    local eff_area = clamp_num(area_in * (0.55 + 0.45 * dnorm), 0.42, 0.92)
    local lane_h = math.max(font + 2, math.floor(font * 1.12))
    local lines = math.max(1, math.floor((H * eff_area) / lane_h))
    local gap = font * clamp_num(1.35 - 0.65 * dnorm, 0.30, 1.50)

    local scroll_dur = math.max(2.0, tonumber(opts.scroll_dur) or M.DEFAULT.scroll_dur)
    local speed = clamp_num(opts.speed or 1.0, 0.2, 5.0)
    local px_per_sec = math.max(35, (W / scroll_dur) * speed)

    local fixed_ttl = tonumber(opts.fixed_ttl)
    if not fixed_ttl then fixed_ttl = tonumber(opts.ttl) end
    if not fixed_ttl then fixed_ttl = M.DEFAULT.fixed_ttl end
    fixed_ttl = clamp_num(fixed_ttl, 2.0, 15.0)

    local max_layers = 1
    if density >= 0.9 then
        if density >= 1.4 then
            max_layers = 3
        elseif density >= 1.0 then
            max_layers = 2
        end
    end

    return {
        base = base, font = font, opacity = opacity,
        a_text = a_text, a_shadow = a_shadow,
        density = density, dnorm = dnorm, eff_area = eff_area,
        lane_h = lane_h, lines = lines, gap = gap,
        scroll_dur = scroll_dur, speed = speed, px_per_sec = px_per_sec,
        fixed_ttl = fixed_ttl, max_layers = max_layers,
    }
end

--- 轨道网格：每层独立记录 entry_free / exit_t，主层严格防追尾，溢出层受控叠层
local function new_lane_grid(P)
    local grid = { lanes = {} }
    for layer = 0, P.max_layers - 1 do
        grid.lanes[layer] = {}
    end
    return grid
end

local function scroll_lane_ok(st, t, v, gap)
    if not st then return true end
    if t < st.entry_free then return false end
    if t >= st.exit_t then return true end
    if v <= st.v + 1e-6 then return true end
    -- 后发弹幕更快时计算追尾时刻：必须晚于前一条完全离屏（exit_t）
    local gap_now = st.v * (t - st.t0) - st.w
    if gap_now < 0 then gap_now = 0 end
    local catch_t = t + gap_now / (v - st.v)
    return catch_t >= st.exit_t - 1e-6
end

local function alloc_scroll_slot(P, grid, t, w, v, dur, gap, H)
    local chosen_layer, chosen_lane
    local arr0 = grid.lanes[0]
    for i = 0, P.lines - 1 do
        if scroll_lane_ok(arr0[i], t, v, gap) then
            chosen_layer = 0
            chosen_lane = i
            break
        end
    end
    if chosen_lane == nil and P.max_layers > 1 then
        local best_exit = math.huge
        for layer = 1, P.max_layers - 1 do
            local arr = grid.lanes[layer]
            for i = 0, P.lines - 1 do
                local st = arr[i]
                if scroll_lane_ok(st, t, v, gap) then
                    local ex = st and st.exit_t or 0
                    if ex < best_exit then
                        best_exit = ex
                        chosen_layer = layer
                        chosen_lane = i
                    end
                end
            end
        end
    end
    if chosen_lane == nil then
        return nil
    end
    local layer = chosen_layer or 0
    local off = 0
    if layer > 0 then
        off = math.floor(P.lane_h * (layer / P.max_layers) + 0.5)
    end
    local y = math.floor(chosen_lane * P.lane_h + P.font * 0.15) + off
    if y < 0 then y = 0 end
    local ymax = H - P.font
    if ymax < 0 then ymax = 0 end
    if y > ymax then y = ymax end

    grid.lanes[layer][chosen_lane] = {
        t0 = t, w = w, v = v,
        exit_t = t + dur,
        entry_free = t + (w + gap) / v,
    }
    return layer, chosen_lane, y
end

--- 把弹幕列表转成完整 ASS。opts 见 M.DEFAULT；width/height 为 PlayRes 分辨率。
--- cc_cues（可选）：{ { start=秒, stop=秒, text=文本 }, ... }，以独立 CC 样式渲染。
--- 向后兼容：保留 Layer=0（滚动）/ Layer=1（固定）/ Layer=10（CC）布局。
function M.build_ass(items, opts, width, height, cc_cues)
    opts = copy(opts or M.DEFAULT)
    local W = math.floor(tonumber(width) or 1920)
    local H = math.floor(tonumber(height) or 1080)
    if W <= 0 then W = 1920 end
    if H <= 0 then H = 1080 end

    local P = style_doc_params(opts, W, H)
    local font = P.font
    local bold = opts.bold and -1 or 0
    local style_bord = outline_for(font, opts)
    local style_shad = shadow_for(font)

    local grid = new_lane_grid(P)
    local top_free, bot_free = {}, {}

    local ev = {}
    local head = {
        "[Script Info]", "ScriptType: v4.00+",
        string.format("PlayResX: %d", W), string.format("PlayResY: %d", H),
        "WrapStyle: 2", "ScaledBorderAndShadow: yes", "",
        "[V4+ Styles]",
        "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour,"
            .. " Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle,"
            .. " Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding",
        string.format("Style: DM,HarmonyOS Sans SC,%d,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,%d,0,0,0,100,100,0,0,1,%.2f,%.2f,7,0,0,0,1",
            font, bold, style_bord, style_shad),
    }

    local has_cc = type(cc_cues) == "table" and #cc_cues > 0
    if has_cc then
        local cc_font = math.max(24, math.floor(H * 0.038))
        head[#head + 1] = string.format(
            "Style: CC,HarmonyOS Sans SC,%d,&H00FFFFFF,&H00FFFFFF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,2.4,1.2,2,40,40,36,1",
            cc_font)
    end

    head[#head + 1] = ""
    head[#head + 1] = "[Events]"
    head[#head + 1] = "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text"

    local max_items = math.max(1, tonumber(opts.max_items) or M.DEFAULT.max_items)
    local count = 0
    for _, d in ipairs(items or {}) do
        if count >= max_items then break end
        if type(d) == "table" then
            local text = tostring(d.text or "")
            if text ~= "" then
                local mode = tonumber(d.mode) or 1
                local size = math.max(10, math.floor(font * (tonumber(d.size) or 25) / 25.0))
                local w = M.measure(text, size)
                local color = ass_color(tonumber(d.color) or 0xFFFFFF)
                local bord = outline_for(size, opts)
                local shad = shadow_for(size)
                local tag_head = string.format(
                    "{\\an7\\c%s\\1a&H%02X&\\3a&H%02X&\\4a&H%02X&\\bord%.2f\\shad%.2f",
                    color, P.a_text, P.a_text, P.a_shadow, bord, shad)
                local t = tonumber(d.t) or 0
                local ok = false

                if mode == 1 or mode == 2 or mode == 3 or mode == 6 then
                    local dur = clamp_num((W + w) / P.px_per_sec, 3.5, 28.0)
                    local v = (W + w) / dur
                    local layer, lane, y = alloc_scroll_slot(P, grid, t, w, v, dur, P.gap, H)
                    if lane ~= nil then
                        local x0, x1 = W, -w
                        if mode == 6 then x0, x1 = -w, W end
                        ev[#ev + 1] = string.format(
                            "Dialogue: 0,%s,%s,DM,,0,0,0,,%s\\move(%d,%d,%d,%d)}%s",
                            ass_time(t), ass_time(t + dur), tag_head,
                            x0, y, x1, y, ass_escape(text))
                        ok = true
                    end
                elseif mode == 4 or mode == 5 then
                    -- 顶部（5）/ 底部（4）固定弹幕
                    local is_top = (mode == 5)
                    local free = is_top and top_free or bot_free
                    local lane
                    for i = 0, P.lines - 1 do
                        if (free[i] or 0) <= t then
                            lane = i
                            break
                        end
                    end
                    if lane then
                        local dur = P.fixed_ttl
                        local y, an
                        if is_top then
                            y = math.floor(lane * P.lane_h + font * 0.15)
                            an = "\\an8"
                        else
                            y = math.floor(H - size - lane * P.lane_h)
                            an = "\\an2"
                        end
                        ev[#ev + 1] = string.format(
                            "Dialogue: 1,%s,%s,DM,,0,0,0,,%s%s\\pos(%d,%d)}%s",
                            ass_time(t), ass_time(t + dur), tag_head,
                            an, math.floor(W / 2), y, ass_escape(text))
                        free[lane] = t + dur
                        ok = true
                    end
                end

                if ok then count = count + 1 end
            end
        end
    end

    -- 独立 CC 字幕：Layer=10，样式 CC
    if has_cc then
        for _, c in ipairs(cc_cues) do
            if type(c) == "table" then
                local text = tostring(c.text or "")
                if text ~= "" then
                    local st = tonumber(c.start or c.t) or 0
                    local sp = tonumber(c.stop or c["end"]) or (st + 3.0)
                    if sp <= st then sp = st + 0.3 end
                    ev[#ev + 1] = string.format("Dialogue: 10,%s,%s,CC,,0,0,0,,%s",
                        ass_time(st), ass_time(sp), ass_cc_text(text))
                end
            end
        end
    end

    return table.concat(head, "\n") .. "\n" .. table.concat(ev, "\n") .. "\n"
end

--- 相位锁定虚拟播放时钟：
--- mpv 的 time-pos 每 20~42ms 才跳一次，直接拿它驱动逐帧动画会看到锯齿。
--- 这里用墙钟按 speed 外推位置，再把 time-pos 的小误差平滑滤掉（>0.12s 判定为 seek 直接 snap）。
function M._create_clock()
    local clock = {
        anchor_pos = 0,
        anchor_wall = 0,
        speed = 1.0,
        playing = false,
        frozen_pos = 0,
    }

    function clock:snap(pos, now)
        self.anchor_pos = tonumber(pos) or 0
        self.anchor_wall = tonumber(now) or 0
        self.frozen_pos = self.anchor_pos
    end

    function clock:sync(pos, now)
        pos = tonumber(pos) or 0
        now = tonumber(now) or 0
        if not self.playing then
            self.anchor_pos = pos
            self.anchor_wall = now
            self.frozen_pos = pos
            return
        end
        local est = self.anchor_pos + (now - self.anchor_wall) * self.speed
        local err = pos - est
        if math.abs(err) > 0.12 then
            self:snap(pos, now)
            return
        end
        local new_pos = est + err * 0.15
        self.anchor_pos = new_pos
        self.anchor_wall = now
    end

    function clock:set_speed(sp, now)
        sp = tonumber(sp) or 1.0
        if sp <= 0 then sp = 1.0 end
        now = tonumber(now) or 0
        if self.playing then
            self.anchor_pos = self.anchor_pos + (now - self.anchor_wall) * self.speed
            self.anchor_wall = now
        end
        self.speed = sp
    end

    function clock:set_playing(flag, now)
        now = tonumber(now) or 0
        flag = (flag == true)
        if flag == self.playing then return end
        if flag then
            self.anchor_pos = self.frozen_pos
            self.anchor_wall = now
            self.playing = true
        else
            self.frozen_pos = self.anchor_pos + (now - self.anchor_wall) * self.speed
            self.anchor_pos = self.frozen_pos
            self.anchor_wall = now
            self.playing = false
        end
    end

    function clock:estimate(now, lead_sec)
        now = tonumber(now) or 0
        lead_sec = tonumber(lead_sec) or 0
        if not self.playing then
            return self.frozen_pos
        end
        return self.anchor_pos + (now - self.anchor_wall) * self.speed + lead_sec * self.speed
    end

    return clock
end

--- 一次性 O(N) 轨道分配 + 样式预拼接（滚动/固定/无纵向重叠复用 build_ass 的规则）。
--- 返回 { W, H, font, opts, max_dur, entries, cc_entries, cc_max_dur, ...诊断字段 }，entries 按 t0 升序。
function M.layout_items(items, opts, width, height, cc_cues)
    local copy_opts = copy(opts or M.DEFAULT)
    opts = copy_opts
    local W = math.floor(tonumber(width) or 1920)
    local H = math.floor(tonumber(height) or 1080)
    if W <= 0 then W = 1920 end
    if H <= 0 then H = 1080 end

    local P = style_doc_params(opts, W, H)
    local font = P.font
    local bold_flag = opts.bold and 1 or 0

    local grid = new_lane_grid(P)
    local top_free, bot_free = {}, {}
    local entries = {}
    local max_dur = 1.0
    local processed = 0
    local placed = 0

    local max_items = math.max(1, tonumber(opts.max_items) or M.DEFAULT.max_items)
    local item_list = type(items) == "table" and items or {}
    local total = #item_list
    local sample = total > max_items
    local iter = sample and max_items or total
    for k = 1, iter do
        local d
        if sample then
            d = item_list[math.floor((k - 1) * total / max_items) + 1]
        else
            d = item_list[k]
        end
        if type(d) == "table" then
            local text = tostring(d.text or "")
            if text ~= "" then
                processed = processed + 1
                local mode = tonumber(d.mode) or 1
                local size = math.max(10, math.floor(font * (tonumber(d.size) or 25) / 25.0))
                local w = M.measure(text, size)
                local color = ass_color(tonumber(d.color) or 0xFFFFFF)
                local t = tonumber(d.t) or 0
                local body = ass_escape(text)
                local bord = outline_for(size, opts)
                local shad = shadow_for(size)
                local ok = false

                if mode == 1 or mode == 2 or mode == 3 or mode == 6 then
                    local dur = clamp_num((W + w) / P.px_per_sec, 3.5, 28.0)
                    local v = (W + w) / dur
                    local layer, lane, y = alloc_scroll_slot(P, grid, t, w, v, dur, P.gap, H)
                    if lane ~= nil then
                        local t0 = t
                        local t1 = t0 + dur
                        local x0, x1 = W, -w
                        if mode == 6 then x0, x1 = -w, W end
                        local prefix = string.format(
                            "{\\an7\\fnHarmonyOS Sans SC\\fs%d\\b%d\\bord%.2f\\shad%.2f\\1c%s\\3c&H000000&\\4c&H000000&\\1a&H%02X&\\3a&H%02X&\\4a&H%02X&",
                            size, bold_flag, bord, shad, color, P.a_text, P.a_text, P.a_shadow)
                        entries[#entries + 1] = {
                            t0 = t0, t1 = t1, dur = dur,
                            x0 = x0, x1 = x1, y = y, scroll = true,
                            prefix = prefix, body = body,
                            text = text, size = size, color = color, mode = mode,
                            layer = layer or 0, lane = lane, bord = bord, shad = shad,
                        }
                        if dur > max_dur then max_dur = dur end
                        ok = true
                    end
                elseif mode == 4 or mode == 5 then
                    local is_top = (mode == 5)
                    local free = is_top and top_free or bot_free
                    local lane
                    for i = 0, P.lines - 1 do
                        if (free[i] or 0) <= t then
                            lane = i
                            break
                        end
                    end
                    if lane then
                        local dur = P.fixed_ttl
                        local t0 = t
                        local t1 = t0 + dur
                        local x = math.floor(W / 2)
                        local y, an_num
                        if is_top then
                            y = math.floor(lane * P.lane_h + font * 0.15)
                            an_num = 8
                        else
                            y = math.floor(H - size - lane * P.lane_h)
                            an_num = 2
                        end
                        local line = string.format(
                            "{\\an%d\\pos(%d,%d)\\fnHarmonyOS Sans SC\\fs%d\\b%d\\bord%.2f\\shad%.2f\\1c%s\\3c&H000000&\\4c&H000000&\\1a&H%02X&\\3a&H%02X&\\4a&H%02X&}%s",
                            an_num, x, y, size, bold_flag, bord, shad, color,
                            P.a_text, P.a_text, P.a_shadow, body)
                        entries[#entries + 1] = {
                            t0 = t0, t1 = t1, dur = dur,
                            x = x, y = y, an = an_num, scroll = false,
                            line = line, body = body,
                            text = text, size = size, color = color, mode = mode,
                            bord = bord, shad = shad,
                        }
                        free[lane] = t1
                        if dur > max_dur then max_dur = dur end
                        ok = true
                    end
                end

                if ok then placed = placed + 1 end
            end
        end
    end

    table.sort(entries, function(a, b)
        if a.t0 == b.t0 then
            return (a.t1 or 0) < (b.t1 or 0)
        end
        return a.t0 < b.t0
    end)

    local dropped = processed - placed
    info_log("[danmaku] layout total=%d placed=%d dropped=%d lanes=%d area=%.2f scroll_dur=%.1f bord=%.2f",
        processed, placed, dropped, P.lines, P.eff_area, P.scroll_dur, outline_for(font, opts))

    local cc_entries = {}
    local cc_max_dur = 1.0
    if type(cc_cues) == "table" and #cc_cues > 0 then
        local cc_font = math.max(18, math.floor(H * 0.032))
        local cc_y = math.floor(H * 0.88)
        local cc_x = math.floor(W / 2)
        local cc_prefix = string.format(
            "{\\an2\\pos(%d,%d)\\fnHarmonyOS Sans SC\\fs%d\\b1\\bord2.2\\shad1.2\\1c&HFFFFFF&\\3c&H000000&\\4c&H80000000&}",
            cc_x, cc_y, cc_font)
        for _, c in ipairs(cc_cues) do
            if type(c) == "table" then
                local t0 = tonumber(c.t0 or c.start) or 0
                local t1 = tonumber(c.t1 or c.stop) or 0
                local text = tostring(c.text or "")
                if text ~= "" and t1 > t0 then
                    local dur = t1 - t0
                    if dur > cc_max_dur then cc_max_dur = dur end
                    cc_entries[#cc_entries + 1] = {
                        t0 = t0, t1 = t1, text = text,
                        line = cc_prefix .. ass_cc_escape(text),
                    }
                end
            end
        end
        table.sort(cc_entries, function(a, b)
            if a.t0 == b.t0 then return a.t1 < b.t1 end
            return a.t0 < b.t0
        end)
    end

    return {
        W = W, H = H,
        font = font,
        opts = copy_opts,
        max_dur = max_dur,
        entries = entries,
        cc_entries = cc_entries,
        cc_max_dur = cc_max_dur,
        lanes = P.lines,
        eff_area = P.eff_area,
        scroll_dur = P.scroll_dur,
        max_layers = P.max_layers,
        total = processed,
        placed = placed,
        dropped = dropped,
        bord = outline_for(font, opts),
    }
end

--- 渲染 t_now 时刻的活动弹幕（ass-events 事件体，每行一条，无 Dialogue 前缀）。
--- 滚动条用 %.2f 亚像素坐标；固定条直接发射预拼好的整行。
function M.render_frame_ass(layout, t_now)
    if type(layout) ~= "table" then
        return ""
    end
    local entries = type(layout.entries) == "table" and layout.entries or {}
    local cc_entries = type(layout.cc_entries) == "table" and layout.cc_entries or {}
    local n = #entries
    local cc_n = #cc_entries
    if n == 0 and cc_n == 0 then
        return ""
    end
    t_now = tonumber(t_now) or 0
    local out = {}

    if n > 0 then
        local max_dur = tonumber(layout.max_dur) or 28
        if max_dur < 0 then max_dur = 0 end
        local win_start = t_now - max_dur - 0.1

        -- 二分：第一个 t0 >= win_start 的条目
        local lo, hi = 1, n
        local idx = n + 1
        while lo <= hi do
            local mid = math.floor((lo + hi) / 2)
            local e = entries[mid]
            if (tonumber(e.t0) or 0) < win_start then
                lo = mid + 1
            else
                idx = mid
                hi = mid - 1
            end
        end

        for i = idx, n do
            local e = entries[i]
            local t0 = tonumber(e.t0) or 0
            if t0 > t_now then break end
            local t1 = tonumber(e.t1) or (t0 + (tonumber(e.dur) or 0))
            if t_now < t1 then
                if e.scroll == true then
                    local dur = tonumber(e.dur)
                    if not dur or dur <= 0 then dur = t1 - t0 end
                    if not dur or dur <= 0 then dur = 1e-6 end
                    local prog = (t_now - t0) / dur
                    local x = (tonumber(e.x0) or 0) + ((tonumber(e.x1) or 0) - (tonumber(e.x0) or 0)) * prog
                    out[#out + 1] = string.format("%s\\pos(%.2f,%d)}%s", e.prefix, x, e.y, e.body)
                else
                    out[#out + 1] = e.line
                end
            end
        end
    end

    if cc_n > 0 then
        local cc_max_dur = tonumber(layout.cc_max_dur) or 0
        if cc_max_dur < 0 then cc_max_dur = 0 end
        local cc_win_start = t_now - cc_max_dur - 0.1
        local lo, hi = 1, cc_n
        local idx = cc_n + 1
        while lo <= hi do
            local mid = math.floor((lo + hi) / 2)
            local e = cc_entries[mid]
            if (tonumber(e.t0) or 0) < cc_win_start then
                lo = mid + 1
            else
                idx = mid
                hi = mid - 1
            end
        end
        for i = idx, cc_n do
            local e = cc_entries[i]
            local t0 = tonumber(e.t0) or 0
            if t0 > t_now then break end
            local t1 = tonumber(e.t1) or 0
            if t_now < t1 then
                out[#out + 1] = e.line
            end
        end
    end
    return table.concat(out, "\n")
end

-- ---------------------------------------------------------------- 运行时：OSD + DWM VSync

--- 单调墙钟（秒）：mpv 内部时钟；纯测试回落 os.clock
local function now_wall()
    if type(mp) == "table" and type(mp.get_time) == "function" then
        local ok, v = pcall(mp.get_time)
        if ok and tonumber(v) then
            return tonumber(v)
        end
    end
    return os.clock()
end

local function prop_num(name, default)
    if type(mp) == "table" and type(mp.get_property_number) == "function" then
        local ok, v = pcall(mp.get_property_number, name, default)
        if ok and tonumber(v) then
            return tonumber(v)
        end
    end
    return default
end

local function prop_native(name, default)
    if type(mp) == "table" and type(mp.get_property_native) == "function" then
        local ok, v = pcall(mp.get_property_native, name, default)
        if ok then return v end
    end
    return default
end

local function read_playing()
    if prop_native("pause", false) == true then return false end
    if prop_native("paused-for-cache", false) == true then return false end
    if prop_native("core-idle", false) == true then return false end
    return true
end

-- ---- Win32 FFI（安全 pcall；无 FFI 环境回落纯脚本定时） ----

local WIN32 = nil                      -- nil=未初始化 / false=不可用 / table=可用
local DWM_STRUCT_SIZE = 292

local function init_win32()
    if WIN32 ~= nil then
        return WIN32
    end
    local ok, api = pcall(function()
        local ffi = require("ffi")
        -- 精确匹配实测成功的 #pragma pack(1) 292 字节 DWM_TIMING_INFO 布局
        pcall(ffi.cdef, [[
#pragma pack(1)
typedef struct {
    unsigned int cbSize;
    unsigned int rateRefresh_Num;
    unsigned int rateRefresh_Den;
    unsigned long long qpcRefreshPeriod;
    unsigned int rateCompose_Num;
    unsigned int rateCompose_Den;
    unsigned long long qpcVBlank;
    unsigned long long cRefresh;
    unsigned int cDXRefresh;
    unsigned long long qpcCompose;
    unsigned long long cFrame;
    unsigned int cDXPresent;
    unsigned long long cRefreshFrame;
    unsigned long long cFrameSubmitted;
    unsigned int cDXPresentSubmitted;
    unsigned long long cFrameConfirmed;
    unsigned int cDXPresentConfirmed;
    unsigned long long cRefreshConfirmed;
    unsigned int cDXRefreshConfirmed;
    unsigned long long cFramesLate;
    unsigned int cFramesOutstanding;
    unsigned long long cFrameDisplayed;
    unsigned long long qpcFrameDisplayed;
    unsigned long long cRefreshFrameDisplayed;
    unsigned long long cFrameComplete;
    unsigned long long qpcFrameComplete;
    unsigned long long cFramePending;
    unsigned long long qpcFramePending;
    unsigned long long cFramesDisplayed;
    unsigned long long cFramesComplete;
    unsigned long long cFramesPending;
    unsigned long long cFramesAvailable;
    unsigned long long cFramesDropped;
    unsigned long long cFramesMissed;
    unsigned long long cRefreshNextDisplayed;
    unsigned long long cRefreshNextPresented;
    unsigned long long cRefreshesDisplayed;
    unsigned long long cRefreshesPresented;
    unsigned long long cRefreshStarted;
    unsigned long long cPixelsReceived;
    unsigned long long cPixelsDrawn;
    unsigned long long cBuffersEmpty;
} LG_DWM_TIMING_INFO_V2;
#pragma pack()
        ]])
        pcall(ffi.cdef, [[
            int32_t DwmGetCompositionTimingInfo(void *hmonitor, LG_DWM_TIMING_INFO_V2 *pTimingInfo);
            int QueryPerformanceCounter(int64_t *lpPerformanceCount);
            int QueryPerformanceFrequency(int64_t *lpFrequency);
            unsigned int timeBeginPeriod(unsigned int uPeriod);
            unsigned int timeEndPeriod(unsigned int uPeriod);
        ]])

        local ok_d, dwmapi = pcall(ffi.load, "dwmapi")
        local ok_k, kernel32 = pcall(ffi.load, "kernel32")
        local ok_w, winmm = pcall(ffi.load, "winmm")
        if not (ok_d and ok_k and ok_w and dwmapi and kernel32 and winmm) then
            error("win32 dll load failed")
        end

        local freq_buf = ffi.new("int64_t[1]")
        freq_buf[0] = 0
        if kernel32.QueryPerformanceFrequency(freq_buf) == 0 then
            error("qpf failed")
        end
        local freq = tonumber(freq_buf[0])
        if not freq or freq <= 0 then
            error("qpf invalid")
        end

        local qpc_buf = ffi.new("int64_t[1]")
        qpc_buf[0] = 0
        if kernel32.QueryPerformanceCounter(qpc_buf) == 0 then
            error("qpc failed")
        end

        local info = ffi.new("LG_DWM_TIMING_INFO_V2")
        local size = tonumber(ffi.sizeof("LG_DWM_TIMING_INFO_V2"))
        if size ~= DWM_STRUCT_SIZE then
            error("dwm struct size mismatch: " .. tostring(size))
        end

        local function qpc()
            qpc_buf[0] = 0
            if kernel32.QueryPerformanceCounter(qpc_buf) == 0 then
                return nil
            end
            return tonumber(qpc_buf[0])
        end

        local function dwm_get()
            info.cbSize = size
            return tonumber(dwmapi.DwmGetCompositionTimingInfo(nil, info))
        end

        return {
            ffi = ffi,
            freq = freq,
            info = info,
            size = size,
            qpc = qpc,
            dwm_get = dwm_get,
            timeBeginPeriod = function(ms)
                return tonumber(winmm.timeBeginPeriod(ms))
            end,
            timeEndPeriod = function(ms)
                return tonumber(winmm.timeEndPeriod(ms))
            end,
            -- 缓存状态
            has_info = false,
            info_ok = false,
            qpc_vblank = 0,
            qpc_period = 0,
            hz = 0,
        }
    end)
    if ok and type(api) == "table" then
        WIN32 = api
    else
        WIN32 = false
    end
    return WIN32
end

--- 节流（>=1.0s）刷新 DWM 合成时序；返回当前 DWM 时序是否有效
local function win32_refresh(api, now)
    if api.has_info and state.last_dwm_refresh ~= 0
        and (now - state.last_dwm_refresh) < 1.0 then
        return api.info_ok == true
    end
    state.last_dwm_refresh = now
    api.has_info = true
    local hr = api.dwm_get()
    if hr == 0 then
        local period = tonumber(api.info.qpcRefreshPeriod) or 0
        local vblank = tonumber(api.info.qpcVBlank) or 0
        if period > 0 and api.freq > 0 then
            api.qpc_vblank = vblank
            api.qpc_period = period
            api.hz = api.freq / period
            api.info_ok = true
        else
            api.info_ok = false
        end
    else
        api.info_ok = false
    end
    return api.info_ok == true
end

--- DWM 之外的刷新率来源：display-fps / estimated-display-fps，默认 60
local function display_hz()
    local hz = prop_num("display-fps", 0)
    if not hz or hz <= 0 then
        hz = prop_num("estimated-display-fps", 0)
    end
    if not hz or hz <= 0 or hz ~= hz then
        hz = 60
    end
    if hz < 24 then hz = 24 end
    if hz > 360 then hz = 360 end
    return hz
end

local function current_hz()
    local api = init_win32()
    if type(api) == "table" and win32_refresh(api, now_wall()) and api.hz and api.hz > 0 then
        return api.hz
    end
    return display_hz()
end

--- 独立弹幕 OSD 层：ass-events, z=0（严格位于 main 的 ov_base z=1 之下）
local function ensure_overlay()
    if state.ov_danmaku then
        return state.ov_danmaku
    end
    if type(mp) == "table" and type(mp.create_osd_overlay) == "function" then
        local ok, ov = pcall(mp.create_osd_overlay, "ass-events")
        if ok and ov then
            pcall(function() ov.z = 0 end)
            state.ov_danmaku = ov
        end
    end
    return state.ov_danmaku
end

-- 模块加载时尝试创建一次（纯标准 Lua 测试环境里 mp.create_osd_overlay 不存在时自动跳过）
pcall(ensure_overlay)

--- 自适应画布：H 固定 1080，W 按 osd-dimensions 宽高比缩放，clamp 到 640~3840
local function compute_canvas_res(dim)
    local W, H = 1920, 1080
    if type(dim) ~= "table" then
        local d = prop_native("osd-dimensions", nil)
        if type(d) == "table" then dim = d end
    end
    if type(dim) == "table" then
        local ow = tonumber(dim.w) or 0
        local oh = tonumber(dim.h) or 0
        if ow > 0 and oh > 0 then
            local w = math.floor(1080 * ow / oh + 0.5)
            if w < 640 then w = 640 end
            if w > 3840 then w = 3840 end
            W = w
        end
    end
    return W, H
end

--- 把一帧 ass-events 推给 OSD（内容/分辨率没变就不写，避免重复空串刷屏）
local function render_at(t_now)
    local layout = state.layout
    if not layout then return end
    local data = M.render_frame_ass(layout, t_now) or ""
    local ov = ensure_overlay()
    if not ov then
        state.last_ass = data
        return
    end
    local res_changed = (ov.res_x ~= layout.W) or (ov.res_y ~= layout.H)
    if data == state.last_ass and not res_changed then
        return
    end
    state.last_ass = data
    pcall(function()
        if res_changed then
            ov.res_x = layout.W
            ov.res_y = layout.H
        end
        ov.data = data
        ov:update()
    end)
end

local function start_hires()
    if state.hi_res_active then return end
    local api = init_win32()
    if type(api) == "table" and api.timeBeginPeriod then
        pcall(api.timeBeginPeriod, 1)
    end
    state.hi_res_active = true
end

local function stop_hires()
    if not state.hi_res_active then return end
    state.hi_res_active = false
    local api = init_win32()
    if type(api) == "table" and api.timeEndPeriod then
        pcall(api.timeEndPeriod, 1)
    end
end

local function stop_vsync_timer()
    local t = state.vsync_timer
    state.vsync_timer = nil
    if t then
        pcall(function() t:kill() end)
    end
end

--- 每帧 VSync tick：锁 DWM VBlank 相位，提前 dt_lead 估计出下一帧应显示的弹幕位置
local function vsync_tick()
    if not state.enabled or state.layout == nil then return end
    local now = now_wall()
    local dt_lead = 0

    local api = init_win32()
    if type(api) == "table" and win32_refresh(api, now) then
        local now_q = api.qpc()
        if now_q then
            local period = api.qpc_period
            local vb = math.floor((now_q - api.qpc_vblank) / period)
            if vb == state.last_vb then
                return
            end
            local hz = api.hz or 60
            -- perf_lite 且高刷屏（>75Hz）时隔帧渲染，省一半合成开销
            if state.perf_lite and hz > 75 and (vb % 2 ~= 0) then
                state.last_vb = vb
                return
            end
            state.last_vb = vb
            local period_sec = period / api.freq
            dt_lead = ((vb + 1) * period + api.qpc_vblank - now_q) / api.freq
            if dt_lead < 0 then dt_lead = 0 end
            if dt_lead > period_sec then dt_lead = period_sec end
        end
    end

    local c = state.clock
    if not c then return end
    local t_now = c:estimate(now, dt_lead)
    render_at(t_now)
end

--- 定时器启停：仅在 enabled + 有布局 + 播放中运行；
--- 其余情况停表并配对 timeEndPeriod(1)，但保留最后一帧冻结画面（0 CPU）。
local function sync_timer_state()
    local should_run = (state.enabled == true)
        and (state.layout ~= nil)
        and read_playing()

    if should_run then
        start_hires()
        local api = init_win32()
        local dwm_ok = false
        if type(api) == "table" then
            dwm_ok = win32_refresh(api, now_wall())
        end
        local interval
        if dwm_ok then
            interval = 0.002      -- 轮询 DWM VBlank
        else
            interval = 1.0 / display_hz()
        end
        if state.vsync_timer == nil then
            if type(mp) == "table" and type(mp.add_periodic_timer) == "function" then
                local ok, t = pcall(mp.add_periodic_timer, interval, vsync_tick)
                if ok and t then state.vsync_timer = t end
            end
        else
            local cur = state.vsync_timer.timeout
            if cur == nil or math.abs(cur - interval) > 1e-6 then
                state.vsync_timer.timeout = interval
                pcall(function()
                    state.vsync_timer:kill()
                    state.vsync_timer:resume()
                end)
            end
        end
    else
        stop_vsync_timer()
        stop_hires()
    end
end

--- 按当前画布重建布局并立即刷新 1 帧
local function rebuild_layout()
    local has_cc = type(state.cc_cues) == "table" and #state.cc_cues > 0
    if state.opts == nil and state.items == nil and not has_cc and state.layout == nil then
        return
    end
    local W, H = compute_canvas_res()
    state.layout = M.layout_items(state.items or {}, state.opts or opts_now(), W, H, state.cc_cues)
    state.last_vb = -1
    state.last_ass = nil
    local c = state.clock
    local t_now
    if c then
        t_now = c:estimate(now_wall(), 0)
    else
        t_now = prop_num("time-pos", 0)
    end
    render_at(t_now)
end

--- seek / playback-restart：直接从 mpv time-pos 重新锁相并刷新 1 帧
local function snap_from_mp()
    local c = state.clock
    if not c then return end
    local now = now_wall()
    local pos = prop_num("time-pos", 0)
    c:snap(pos, now)
    render_at(c:estimate(now, 0))
end

--- pause / paused-for-cache / core-idle 变化：同步 playing，启停表，刷新 1 帧（冻结/恢复）
local function on_play_state_change()
    if not state.enabled then return end
    local c = state.clock
    if not c then return end
    local now = now_wall()
    local playing = read_playing()
    c:set_playing(playing, now)
    sync_timer_state()
    render_at(c:estimate(now, 0))
end

--- 惰性注册属性/事件回调（首次 apply 时只注册一次）
local function register_hooks()
    if state.hooks_registered then return end
    state.hooks_registered = true

    if type(mp) == "table" and type(mp.observe_property) == "function" then
        pcall(mp.observe_property, "time-pos", "number", function(_, v)
            if not state.enabled then return end
            local pos = tonumber(v)
            if not pos then return end
            local c = state.clock
            if not c then return end
            local now = now_wall()
            c:sync(pos, now)
            -- 暂停中没有 VSync tick，由 time-pos 变化补一帧
            if not read_playing() then
                render_at(c:estimate(now, 0))
            end
        end)
        pcall(mp.observe_property, "pause", "bool", function()
            on_play_state_change()
        end)
        pcall(mp.observe_property, "paused-for-cache", "bool", function()
            on_play_state_change()
        end)
        pcall(mp.observe_property, "core-idle", "bool", function()
            on_play_state_change()
        end)
        pcall(mp.observe_property, "speed", "number", function(_, v)
            if state.clock then
                state.clock:set_speed(tonumber(v) or 1.0, now_wall())
            end
        end)
        pcall(mp.observe_property, "osd-dimensions", "native", function(_, dim)
            if not state.enabled then return end
            local cur = state.layout
            if not cur then return end
            local nW = compute_canvas_res(dim)
            if math.abs(nW - (tonumber(cur.W) or 0)) >= 4 then
                rebuild_layout()
            end
        end)
    end

    if type(mp) == "table" and type(mp.register_event) == "function" then
        pcall(mp.register_event, "seek", function()
            if state.enabled then snap_from_mp() end
        end)
        pcall(mp.register_event, "playback-restart", function()
            if state.enabled then snap_from_mp() end
        end)
    end
end

--- 清空 OSD 弹幕层（data="" 刷新后销毁，下次 apply 重建）
local function clear_overlay()
    local ov = state.ov_danmaku
    state.last_ass = nil
    if not ov then return end
    pcall(function()
        ov.data = ""
        if type(ov.update) == "function" then ov:update() end
    end)
    pcall(function()
        if type(ov.remove) == "function" then ov:remove() end
    end)
    state.ov_danmaku = nil
end

-- ---------------------------------------------------------------- 副作用

local function legacy_cache_dir()
    local dir
    local ok, base = pcall(mp.command_native, { "expand-path", "~~/cache" })
    if ok and type(base) == "string" and base ~= "" and not base:find("~~", 1, true) then
        dir = base .. "\\" .. CACHE_SUB
    else
        dir = (os.getenv("TEMP") or ".") .. "\\" .. CACHE_SUB
    end
    return (dir:gsub("/", "\\"))
end

--- 清理旧版残留的 danmaku_*.ass 缓存文件（新版运行期不再写盘）
local function cleanup_legacy_files()
    if state.ass_path then
        pcall(os.remove, state.ass_path)
        state.ass_path = nil
    end
    local dir = legacy_cache_dir()
    local ok, list = pcall(utils.readdir, dir)
    if ok and type(list) == "table" then
        for _, name in ipairs(list) do
            if type(name) == "string" and name:lower():match("^danmaku_.*%.ass$") then
                pcall(os.remove, dir .. "\\" .. name)
            end
        end
    end
end

local function norm_path(p)
    if type(p) ~= "string" then return "" end
    return p:gsub("/", "\\"):lower()
end

--- 旧版兼容：清理旧版本挂过的弹幕字幕轨（按 id / 精确文件路径 / 精确标题），
--- 不裸 sub-remove，不动 sub-visibility。
local function remove_our_danmaku_tracks()
    local tl = mp.get_property_native("track-list") or {}
    local want = state.ass_path and norm_path(state.ass_path) or ""
    for _, tr in ipairs(tl) do
        if type(tr) == "table" and tr.type == "sub" then
            local by_id = (state.track_id ~= nil and tr.id == state.track_id)
            local by_path = (want ~= "" and norm_path(tr["external-filename"]) == want)
            if by_id or by_path then
                pcall(mp.commandv, "sub-remove", tostring(tr.id))
            end
        end
    end
    state.track_id = nil
end

--- 移除 yt-dlp 塞进来的不可渲染 B 站 XML 弹幕轨（绝不是我们自己的 ASS）
function M.remove_ytdlp_xml_tracks()
    local tl = mp.get_property_native("track-list") or {}
    local our_path = state.ass_path and norm_path(state.ass_path) or ""
    for _, tr in ipairs(tl) do
        if type(tr) == "table" and tr.type == "sub" then
            local fn = type(tr["external-filename"]) == "string" and tr["external-filename"] or ""
            local is_ours = (our_path ~= "" and norm_path(fn) == our_path)
                or (state.track_id ~= nil and tr.id == state.track_id)
            if not is_ours then
                local ext = tr.ext and tostring(tr.ext) or nil
                local is_xml_ext = (ext ~= nil and ext:lower():find("%.xml") ~= nil)
                    or (fn:lower():find("%.xml") ~= nil)
                local codec = tostring(tr.codec or ""):lower()
                local label = tostring(tr.title or tr.lang or ""):lower()
                local is_ytdlp_dm = (codec == "unknown" and label:find("danmaku", 1, true) ~= nil)
                local fn_l = fn:lower()
                local title_l = tostring(tr.title or ""):lower()
                local is_bili_dm = fn_l:find("comment.bilibili.com", 1, true) ~= nil
                    or fn_l:find("bilibili", 1, true) ~= nil
                    or fn_l:find("danmaku", 1, true) ~= nil
                    or title_l:find("comment.bilibili.com", 1, true) ~= nil
                    or title_l:find("bilibili", 1, true) ~= nil
                    or title_l:find("danmaku", 1, true) ~= nil
                if (is_xml_ext or is_ytdlp_dm) and is_bili_dm then
                    pcall(mp.commandv, "sub-remove", tostring(tr.id))
                end
            end
        end
    end
    return true
end

--- 有效弹幕 XML 判定（0 弹幕视频的 <i> 头 / <chatid> 也算成功）
local function valid_danmaku_xml(out)
    if type(out) ~= "string" or out == "" then
        return false
    end
    return (out:find("<i[%s>]") ~= nil)
        or (out:find("<chatid>", 1, true) ~= nil)
        or (out:find("<d%s+p=") ~= nil)
end

-- ---------------------------------------------------------------- Protobuf wire 解码（纯 Lua 5.1/LuaJIT，无位运算）

local function pb_read_varint(s, pos)
    local len = #s
    local result = 0
    local shift = 0
    while pos <= len do
        local b = string.byte(s, pos)
        pos = pos + 1
        if shift < 56 then
            result = result + (b % 128) * (2 ^ shift)
        end
        if b < 128 then
            return result, pos
        end
        shift = shift + 7
        if shift > 70 then
            return nil, pos
        end
    end
    return nil, pos
end

local function pb_read_bytes(s, pos)
    local len = #s
    local n, p = pb_read_varint(s, pos)
    if not n then return nil, len + 1 end
    if n < 0 or n > len - p + 1 then
        return nil, len + 1
    end
    return string.sub(s, p, p + n - 1), p + n
end

local function pb_skip_field(s, pos, wt)
    local len = #s
    if wt == 0 then
        local v, p = pb_read_varint(s, pos)
        if v == nil then return nil end
        return p
    elseif wt == 1 then
        if pos + 7 > len then return nil end
        return pos + 8
    elseif wt == 2 then
        local n, p = pb_read_varint(s, pos)
        if not n then return nil end
        if n < 0 or n > len - p + 1 then return nil end
        return p + n
    elseif wt == 5 then
        if pos + 3 > len then return nil end
        return pos + 4
    end
    return nil
end

local function pb_decode_elem(buf)
    local pos, len = 1, #buf
    -- 兼容两种字段编号：任务约定 weight=11/pool=12；线上 proto 为 weight=9/pool=11
    local id, progress, mode, fontsize, color, content, f9, f11, f12
    while pos <= len do
        local key, p = pb_read_varint(buf, pos)
        if not key then break end
        local wt = key % 8
        local field = math.floor(key / 8)
        if field == 0 then break end
        pos = p
        local v, p2
        if field == 1 and wt == 0 then
            v, p2 = pb_read_varint(buf, pos)
            if not v then break end
            id = v; pos = p2
        elseif field == 2 and wt == 0 then
            v, p2 = pb_read_varint(buf, pos)
            if not v then break end
            progress = v; pos = p2
        elseif field == 3 and wt == 0 then
            v, p2 = pb_read_varint(buf, pos)
            if not v then break end
            mode = v; pos = p2
        elseif field == 4 and wt == 0 then
            v, p2 = pb_read_varint(buf, pos)
            if not v then break end
            fontsize = v; pos = p2
        elseif field == 5 and wt == 0 then
            v, p2 = pb_read_varint(buf, pos)
            if not v then break end
            color = v; pos = p2
        elseif field == 7 and wt == 2 then
            local str
            str, p2 = pb_read_bytes(buf, pos)
            if not str then break end
            content = str; pos = p2
        elseif field == 9 and wt == 0 then
            v, p2 = pb_read_varint(buf, pos)
            if not v then break end
            f9 = v; pos = p2
        elseif field == 11 and wt == 0 then
            v, p2 = pb_read_varint(buf, pos)
            if not v then break end
            f11 = v; pos = p2
        elseif field == 12 and wt == 0 then
            v, p2 = pb_read_varint(buf, pos)
            if not v then break end
            f12 = v; pos = p2
        else
            p2 = pb_skip_field(buf, pos, wt)
            if not p2 then break end
            pos = p2
        end
    end
    local weight, pool
    if f9 ~= nil then
        weight = f9
        pool = f11 or f12
    else
        weight = f11
        pool = f12
    end
    if pool == 2 then return nil end
    if content == nil or content == "" then return nil end
    local sz = tonumber(fontsize) or 25
    if sz <= 0 then sz = 25 end
    local col = tonumber(color) or 0xFFFFFF
    if col < 0 then col = 0xFFFFFF end
    col = col % 0x1000000
    local t = (tonumber(progress) or 0) / 1000.0
    if t < 0 then t = 0 end
    return {
        id = tonumber(id) or 0,
        t = t,
        mode = tonumber(mode) or 1,
        size = sz,
        color = col,
        text = content,
        weight = tonumber(weight) or 0,
        pool = tonumber(pool) or 0,
    }
end

--- 解码 DmSegMobileReply（field 1 = repeated DanmakuElem）；畸形/截断数据安全返回已解出部分
function M.parse_seg_protobuf(bin)
    local out = {}
    if type(bin) ~= "string" or bin == "" then
        return out
    end
    local pos, len = 1, #bin
    while pos <= len do
        local key, p = pb_read_varint(bin, pos)
        if not key then break end
        local wt = key % 8
        local field = math.floor(key / 8)
        if field == 0 then break end
        pos = p
        if field == 1 and wt == 2 then
            local buf, p2 = pb_read_bytes(bin, pos)
            if not buf then break end
            pos = p2
            local item = pb_decode_elem(buf)
            if item then out[#out + 1] = item end
        else
            local p2 = pb_skip_field(bin, pos, wt)
            if not p2 then break end
            pos = p2
        end
    end
    table.sort(out, function(a, b)
        if a.t == b.t then
            return (tonumber(a.id) or 0) < (tonumber(b.id) or 0)
        end
        return a.t < b.t
    end)
    return out
end

local function dedupe_items(list)
    local seen = {}
    local out = {}
    for _, it in ipairs(list or {}) do
        if type(it) == "table" then
            local t = tonumber(it.t) or 0
            local mode = tonumber(it.mode) or 1
            local text = tostring(it.text or "")
            local key
            if type(it.id) == "number" and it.id ~= 0 then
                key = string.format("i:%.0f|%.3f|%d|%s", it.id, t, mode, text)
            else
                key = string.format("k:%.3f|%d|%s", t, mode, text)
            end
            if not seen[key] then
                seen[key] = true
                out[#out + 1] = it
            end
        end
    end
    table.sort(out, function(a, b)
        local ta, tb = tonumber(a.t) or 0, tonumber(b.t) or 0
        if ta == tb then
            return (tonumber(a.id) or 0) < (tonumber(b.id) or 0)
        end
        return ta < tb
    end)
    return out
end

-- ---------------------------------------------------------------- curl 配置

local curl_cookie_cfg_seq = 400000

local function curl_cookie_cfg_dir()
    local d = os.getenv("TEMP")
    if type(d) ~= "string" or d == "" then
        d = os.getenv("TMP")
    end
    if type(d) == "string" and d ~= "" then
        return d
    end
    local ok, p = pcall(mp.command_native, { "expand-path", "~~/cache" })
    if ok and type(p) == "string" and p ~= "" then
        return p
    end
    return "."
end

local function curl_cookie_cfg_escape(s)
    local v = tostring(s or ""):gsub("[\r\n]", "")
    v = v:gsub("\\", "\\\\"):gsub('"', '\\"')
    return v
end

--- 写 curl '-K <path>' 临时配置文件；优先复用 bili_auth 实现，失败时本地兜底
local function make_curl_cookie_cfg(cookie)
    if type(cookie) ~= "string" or cookie == "" then
        return nil
    end
    local ok_ba, ba = pcall(require, "services.bili_auth")
    if ok_ba and type(ba) == "table" and type(ba.make_curl_cookie_cfg) == "function" then
        local ok_m, p = pcall(ba.make_curl_cookie_cfg, cookie)
        if ok_m and type(p) == "string" and p ~= "" then
            return p
        end
    end
    local dir = curl_cookie_cfg_dir()
    if dir:sub(-1) == "\\" or dir:sub(-1) == "/" then
        dir = dir:sub(1, -2)
    end
    curl_cookie_cfg_seq = curl_cookie_cfg_seq + 1
    local pid = 0
    local ok_p, v = pcall(mp.get_property_number, "pid")
    if ok_p and type(v) == "number" then pid = v end
    local path = dir .. "\\lg_bili_ck_" .. tostring(pid) .. "_" .. tostring(os.time())
        .. "_" .. tostring(curl_cookie_cfg_seq) .. ".cfg"
    local f = io.open(path, "wb")
    if not f then
        return nil
    end
    local ok_w = f:write('header = "Cookie: ' .. curl_cookie_cfg_escape(cookie) .. '"\n')
    f:close()
    if not ok_w then
        pcall(os.remove, path)
        return nil
    end
    return path
end

local function cleanup_curl_cookie_cfg(path)
    if type(path) ~= "string" or path == "" then
        return
    end
    local ok_ba, ba = pcall(require, "services.bili_auth")
    if ok_ba and type(ba) == "table" and type(ba.cleanup_curl_cookie_cfg) == "function" then
        pcall(ba.cleanup_curl_cookie_cfg, path)
        return
    end
    pcall(os.remove, path)
end

local function build_fetch_args(url, opts)
    local args = {
        "curl", "-s", "--compressed", "--max-time", "12",
        "--noproxy", "*", "-f",
        "-A", CURL_UA,
        "-H", "Referer: https://www.bilibili.com/",
        "-H", "Origin: https://www.bilibili.com",
    }
    local cookie = nil
    if type(opts) == "table" then
        if type(opts.cookie) == "string" and opts.cookie ~= "" then
            cookie = opts.cookie
        elseif type(opts.cookie_header) == "string" and opts.cookie_header ~= "" then
            cookie = opts.cookie_header
        end
    end
    local cfg_path = make_curl_cookie_cfg(cookie)
    if cfg_path ~= nil then
        args[#args + 1] = "-K"
        args[#args + 1] = cfg_path
    end
    args[#args + 1] = url
    return args, cfg_path
end

--- 异步拉取弹幕：优先桌面 Web Protobuf 分段接口（seg.so），全部失败/0 条静默回落 XML。
--- cb(items, err)；items 表附带 _source = "seg.so"|"xml"、_segs、_raw 便于诊断。
function M.fetch(cid, cb, opts)
    local function fmt_int_id(v)
        if type(v) == "number" then
            if v ~= v or v == math.huge or v == -math.huge then return "" end
            return string.format("%.0f", v)
        end
        local s = tostring(v or "")
        local n = tonumber(s)
        if n and s:find("[eE]") then
            return string.format("%.0f", n)
        end
        return s
    end
    cid = fmt_int_id(cid)
    if cid == "" then
        if cb then cb(nil, "no-cid") end
        return false
    end
    opts = type(opts) == "table" and opts or {}
    local aid = opts.aid
    if aid ~= nil then
        aid = fmt_int_id(aid)
        if aid == "" then aid = nil end
    end
    local duration = tonumber(opts.duration) or 0
    local cookie = nil
    if type(opts.cookie) == "string" and opts.cookie ~= "" then
        cookie = opts.cookie
    elseif type(opts.cookie_header) == "string" and opts.cookie_header ~= "" then
        cookie = opts.cookie_header
    end

    local finished = false
    local cancelled = false
    local handles = {}
    local timer = nil

    local function cleanup_entry(e)
        if type(e) == "table" and e.cfg_path ~= nil then
            local p = e.cfg_path
            e.cfg_path = nil
            cleanup_curl_cookie_cfg(p)
        end
    end

    local function abort_all()
        local hs = {}
        local entries = {}
        for h, e in pairs(handles) do
            hs[#hs + 1] = h
            if type(e) == "table" then entries[#entries + 1] = e end
        end
        handles = {}
        for _, h in ipairs(hs) do
            pcall(mp.abort_async_command, h)
        end
        for _, e in ipairs(entries) do
            cleanup_entry(e)
        end
    end

    local function finish(items, err)
        if finished then return end
        finished = true
        if timer then
            pcall(function() timer:kill() end)
            timer = nil
        end
        abort_all()
        local src, segs, raw = "none", 0, 0
        if type(items) == "table" then
            src = tostring(items._source or "none")
            segs = tonumber(items._segs) or 0
            raw = tonumber(items._raw) or #items
        end
        info_log("[danmaku] fetch source=%s segs=%d raw=%d", src, segs, raw)
        if cb then cb(items, err) end
    end

    local function spawn_curl(url, done)
        if finished or cancelled then return false end
        local args, cfg_path = build_fetch_args(url, { cookie = cookie })
        local cmd = {
            name = "subprocess", playback_only = false,
            capture_stdout = true, capture_stderr = true,
            args = args,
        }
        local entry = { cfg_path = cfg_path }
        local ok, h = pcall(mp.command_native_async, cmd, function(success, res)
            cleanup_entry(entry)
            if finished or cancelled then return end
            if entry.h ~= nil then
                handles[entry.h] = nil
                entry.h = nil
            end
            local body = nil
            if success and type(res) == "table" then
                local raw = tostring(res.stdout or "")
                if raw ~= "" then body = raw end
            end
            done(body)
        end)
        if not ok or not h then
            cleanup_entry(entry)
            done(nil)
            return false
        end
        entry.h = h
        if finished or cancelled then
            cleanup_entry(entry)
            pcall(mp.abort_async_command, h)
            return false
        end
        handles[h] = entry
        return true
    end

    local function fallback_xml()
        if finished or cancelled then return end
        local urls = {
            "https://api.bilibili.com/x/v1/dm/list.so?oid=" .. cid,
            "https://comment.bilibili.com/" .. cid .. ".xml",
        }
        local uidx = 1
        local function try_next(last_err)
            if finished or cancelled then return end
            local url = urls[uidx]
            if not url then
                finish(nil, last_err or "empty")
                return
            end
            uidx = uidx + 1
            spawn_curl(url, function(body)
                if finished or cancelled then return end
                if body and valid_danmaku_xml(body) then
                    local items = M.parse_xml(body)
                    items._source = "xml"
                    items._segs = 0
                    items._raw = #items
                    finish(items, nil)
                else
                    try_next((body and body ~= "") and "invalid" or "fetch-failed")
                end
            end)
        end
        try_next()
    end

    local collected = {}
    local raw_total = 0
    local segs_ok = 0

    local function merge_and_finish()
        if finished or cancelled then return end
        local merged = dedupe_items(collected)
        if #merged > 0 then
            merged._source = "seg.so"
            merged._segs = segs_ok
            merged._raw = raw_total
            finish(merged, nil)
        else
            fallback_xml()
        end
    end

    local seg_base = "https://api.bilibili.com/x/v2/dm/web/seg.so?type=1&oid=" .. cid
    if aid ~= nil then
        seg_base = seg_base .. "&pid=" .. tostring(aid)
    end

    local function fetch_seg(idx, done)
        local url = seg_base .. "&segment_index=" .. tostring(idx)
        spawn_curl(url, function(body)
            if finished or cancelled then return end
            if not body then
                done(nil, 0)
                return
            end
            local items = M.parse_seg_protobuf(body)
            done(items, #items)
        end)
    end

    if type(mp) == "table" and type(mp.add_timeout) == "function" then
        local ok_t, t = pcall(mp.add_timeout, 45, function()
            if finished or cancelled then return end
            abort_all()
            finish(nil, "timeout")
        end)
        if ok_t and t then timer = t end
    end

    local segs = 0
    if duration > 0 then
        segs = math.ceil(duration / 360)
        if segs < 1 then segs = 1 end
        if segs > 12 then segs = 12 end
    end

    if segs > 0 then
        -- 已知时长：最多 4 并发，按索引分批拉完 segs 段
        local next_idx = 1
        local in_flight = 0
        local completed = 0
        local function pump()
            while in_flight < 4 and next_idx <= segs and not finished and not cancelled do
                local idx = next_idx
                next_idx = next_idx + 1
                in_flight = in_flight + 1
                fetch_seg(idx, function(items, cnt)
                    if finished or cancelled then return end
                    in_flight = in_flight - 1
                    completed = completed + 1
                    if items and cnt and cnt > 0 then
                        segs_ok = segs_ok + 1
                        raw_total = raw_total + cnt
                        for _, it in ipairs(items) do collected[#collected + 1] = it end
                    end
                    if completed >= segs then
                        merge_and_finish()
                    else
                        pump()
                    end
                end)
            end
        end
        pump()
    else
        -- 未知时长：先拉第 1 段，非空且 >=200 条才按序继续，最多 4 段；空段/失败立即停止
        local idx = 1
        local function probe()
            if finished or cancelled then return end
            if idx > 4 then
                merge_and_finish()
                return
            end
            local cur = idx
            fetch_seg(cur, function(items, cnt)
                if finished or cancelled then return end
                if items and cnt and cnt > 0 then
                    segs_ok = segs_ok + 1
                    raw_total = raw_total + cnt
                    for _, it in ipairs(items) do collected[#collected + 1] = it end
                    if cnt >= 200 and cur < 4 then
                        idx = cur + 1
                        probe()
                    else
                        merge_and_finish()
                    end
                else
                    merge_and_finish()
                end
            end)
        end
        probe()
    end

    if finished and timer then
        pcall(function() timer:kill() end)
        timer = nil
    end
    return function()
        if finished or cancelled then return end
        cancelled = true
        finished = true
        if timer then
            pcall(function() timer:kill() end)
            timer = nil
        end
        abort_all()
    end
end

--- 挂载弹幕：纯 OSD 叠加层 + DWM VSync 运行时（不再写 .ass / sub-add / sub-remove）
function M.apply(items, opts, cb, cc_cues)
    state.opts = copy(opts or opts_now())
    if items then state.items = items end
    if cc_cues ~= nil then
        state.cc_cues = cc_cues
    end
    state.enabled = true
    if state.opts then state.opts.enabled = true end

    ensure_overlay()

    -- 旧版（字幕轨）残留清理；不动其他字幕轨
    cleanup_legacy_files()
    pcall(M.remove_ytdlp_xml_tracks)

    -- 初始化虚拟时钟与 playing 状态（播放倍率取 mpv speed，不是弹幕速度 opts.speed）
    if not state.clock then
        state.clock = M._create_clock()
    end
    local now = now_wall()
    local pos = prop_num("time-pos", 0)
    local playing = read_playing()
    state.clock:set_playing(false, now)
    state.clock:set_speed(prop_num("speed", 1.0), now)
    state.clock:snap(pos, now)
    state.clock:set_playing(playing, now)

    state.last_vb = -1
    state.last_dwm_refresh = 0
    state.last_ass = nil

    register_hooks()
    rebuild_layout()
    sync_timer_state()
    if cb then cb(true) end
    return true
end

--- 只存/清 CC cues（set_cc_cues(nil) 显式清除）
function M.set_cc_cues(cues)
    if cues == nil then
        state.cc_cues = nil
    elseif type(cues) == "table" then
        state.cc_cues = cues
    end
    local has_cc = type(state.cc_cues) == "table" and #state.cc_cues > 0
    if state.enabled or has_cc then
        if not state.clock then
            state.clock = M._create_clock()
            local now = now_wall()
            state.clock:snap(prop_num("time-pos", 0), now)
            state.clock:set_speed(prop_num("speed", 1.0), now)
            state.clock:set_playing(read_playing(), now)
        end
        if has_cc then
            state.enabled = true
            if state.opts then state.opts.enabled = true end
        end
        register_hooks()
        rebuild_layout()
        sync_timer_state()
    elseif state.layout ~= nil then
        rebuild_layout()
        sync_timer_state()
    end
    return true
end

--- 性能档位：perf_lite 时高刷屏隔帧渲染
function M.set_perf_lite(flag)
    state.perf_lite = (flag == true)
    return state.perf_lite
end

function M.disable()
    state.enabled = false
    stop_vsync_timer()
    stop_hires()
    clear_overlay()
    cleanup_legacy_files()
    pcall(remove_our_danmaku_tracks)
    if state.prev_sid ~= nil then
        pcall(mp.set_property_native, "sid", state.prev_sid == false and "no" or state.prev_sid)
    end
    state.ass_path = nil
    state.items = nil
    state.track_id = nil
    state.prev_sid = nil
    state.layout = nil
    state.clock = nil
    state.last_ass = nil
    state.last_vb = -1
    state.last_dwm_refresh = 0
    if state.opts then
        state.opts.enabled = false
    end
    return true
end

--- 退出/切源时清理：停表 + 释放 timeBeginPeriod(1) + 清空 OSD + 清残留 + 复位状态
function M.cleanup()
    state.enabled = false
    stop_vsync_timer()
    stop_hires()
    clear_overlay()
    cleanup_legacy_files()
    pcall(remove_our_danmaku_tracks)
    state.ass_path = nil
    state.items = nil
    state.prev_sid = nil
    state.cid = nil
    state.cc_cues = nil
    state.track_id = nil
    state.layout = nil
    state.clock = nil
    state.last_ass = nil
    state.last_vb = -1
    state.last_dwm_refresh = 0
    if state.opts then
        state.opts.enabled = false
    end
    return true
end

function M.status()
    local api = init_win32()
    local dwm_ok = false
    if type(api) == "table" then
        dwm_ok = win32_refresh(api, now_wall())
    end
    local hz = display_hz()
    if dwm_ok and type(api) == "table" and api.hz and api.hz > 0 then
        hz = api.hz
    end
    return {
        enabled = (state.enabled == true),
        count = state.items and #state.items or 0,
        cc_count = (type(state.cc_cues) == "table") and #state.cc_cues or 0,
        cid = state.cid,
        path = state.ass_path,
        track_id = state.track_id,
        opts = opts_now(),
        vsync = dwm_ok,
        refresh_hz = hz,
        mode = "osd-vsync",
    }
end

function M.set_cid(cid)
    state.cid = cid
end

return M
