--[[
  views/topbar.lua
  LiquidGlass-MPV - floating top capsules (media title + window controls).

  Slot contract (shared with views/dock.lua and main.lua):
      state.slots[1] = top-left media / brand capsule
      state.slots[2] = top-right window control capsule

  Every glass surface registers its geometry into state.slots[]; the GPU GLSL
  shader paints the real frosted glass, refraction, Fresnel rim and shadow.
  This file therefore only calls ass:glass_fallback(...) - a no-op over the
  video area while GPU glass is active - and then draws crisp vector content
  (icons, text, translucent active chips, hairline dividers) on top.

  Runtime: mpv Lua (Lua 5.1 / LuaJIT). No slashes-slash division shortcut,
  no goto, no bitwise operators.
]]

local M = {}

local floor, min, max, abs = math.floor, math.min, math.max, math.abs
local sin = math.sin
local fmt = string.format

-- ---------------------------------------------------------------------------
-- Numeric helpers
-- ---------------------------------------------------------------------------

local function num(v, d)
    v = tonumber(v)
    if not v or v ~= v then return d end
    return v
end

local function clamp(v, lo, hi)
    v = num(v, lo)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function short_khz(sr)
    sr = num(sr, 0)
    if sr <= 0 then return "" end
    local khz = sr / 1000
    if abs(khz - floor(khz + 0.5)) < 0.001 then
        return fmt("%d", floor(khz + 0.5))
    end
    return fmt("%.3g", khz)
end

--- Pure-audio source badge. `status.source.badge_spec` is authoritative;
--- structured fields rebuild the same FLAC 24/96 shape for partial fixtures.
local function audio_source_badge(state)
    local st = type(state.audio_status) == "table" and state.audio_status or {}
    local src = type(st.source) == "table" and st.source or {}
    local spec = src.badge_spec
    if type(spec) == "string" and spec ~= "" and spec ~= "AUDIO" then
        return spec
    end
    if src.is_dsd == true then return "DSD" end

    local codec = src.codec_name
    if type(codec) ~= "string" or codec == "" then codec = src.codec end
    local codec_txt = ""
    if type(codec) == "string" and codec ~= "" then codec_txt = codec:upper() end

    local bits = num(src.bitdepth, 0)
    local bits_txt = ""
    if bits > 0 and src.bits_known ~= false then
        bits_txt = fmt("%d", floor(bits + 0.5))
    end
    local rate_txt = short_khz(src.samplerate)
    local parts = {}
    if codec_txt ~= "" then parts[#parts + 1] = codec_txt end
    if bits_txt ~= "" and rate_txt ~= "" then
        parts[#parts + 1] = bits_txt .. "/" .. rate_txt
    elseif bits_txt ~= "" then
        parts[#parts + 1] = bits_txt .. "-bit"
    elseif rate_txt ~= "" then
        parts[#parts + 1] = rate_txt .. " kHz"
    end
    if #parts == 0 then return "AUDIO" end
    return table.concat(parts, " ")
end

-- ---------------------------------------------------------------------------
-- Defensive module loading
-- ---------------------------------------------------------------------------

local function try_require(name)
    local ok, mod = pcall(require, name)
    if ok and type(mod) == "table" then return mod end
    return nil
end

local theme_mod = try_require("core.theme") or try_require("theme")
local ass_mod   = try_require("core.ass_draw") or try_require("ass_draw")
local icons_mod = try_require("core.icons") or try_require("icons")
local occlusion = try_require("core.occlusion")

local FALLBACK_THEME = {
    font_title         = "HYQiHeiX1-65W",
    font_medium        = "HarmonyOS Sans SC Medium",
    font_ui            = "HarmonyOS Sans SC",
    font_display       = "HarmonyOS Sans SC Medium",
    font_mono          = "Cascadia Mono",
    text_primary       = "FFFFFF",
    text_secondary     = "E5D8D0",
    text_muted         = "B8A396",
    accent             = "FFA84A",
    accent_soft        = "FFCA7A",
    accent_cyan        = "F0D85E",
    danger             = "6B6BFF",
    success            = "8AE66E",
    warning            = "5CC4FF",
    track_bg           = "FFFFFF",
    track_cache        = "FFFFFF",
    track_fill         = "FFA84A",
    divider            = "FFFFFF",
    glass_rim          = "FFFFFF",
    metrics            = {
        top_h        = 42,
        top_r        = 21,
        top_margin_t = 16,
        top_margin_x = 20,
        drawer_w     = 368,
        drawer_margin = 16,
    },
}

local function pick(th, key, default)
    local v = th and th[key]
    if type(v) == "string" and v ~= "" then return v end
    return default
end

local function metric(th, key, default)
    local m = th and th.metrics
    if type(m) == "table" then
        local v = tonumber(m[key])
        if v and v > 0 then return v end
    end
    return default
end

-- ---------------------------------------------------------------------------
-- Spring bank / action plumbing
-- ---------------------------------------------------------------------------

local function anim_get(state, name, default)
    local a = state and state.anim
    if type(a) == "table" then
        local g = a.get
        if type(g) == "function" then
            local ok, v = pcall(g, a, name)
            if ok then
                v = tonumber(v)
                if v and v == v then return v end
            end
        end
    end
    return default
end

local function anim_set(state, name, target)
    local a = state and state.anim
    if type(a) ~= "table" then return end
    local f = a.set
    if type(f) == "function" then
        pcall(f, a, name, target)
    end
end

local function act(actions, name, ...)
    if type(actions) ~= "table" then return nil end
    local fn = actions[name]
    if type(fn) ~= "function" then return nil end
    local ok, res = pcall(fn, actions, ...)
    if ok then return res end
    return nil
end

-- ---------------------------------------------------------------------------
-- Text measurement / helpers
-- ---------------------------------------------------------------------------

local function estimate(str, size)
    if ass_mod and type(ass_mod.estimate_text_width) == "function" then
        local ok, w = pcall(ass_mod.estimate_text_width, str, size)
        if ok then
            w = tonumber(w)
            if w and w == w then return w end
        end
    end
    local n = 0
    if type(str) == "string" then n = #str end
    return n * size * 0.56
end

local function truncate(ass, str, max_px, size)
    if type(str) ~= "string" then return "" end
    if not max_px or max_px <= 0 then return "..." end
    if type(ass) == "table" and type(ass.truncate) == "function" then
        local ok, out = pcall(ass.truncate, str, max_px, size)
        if ok and type(out) == "string" then return out end
    end
    if ass_mod and type(ass_mod.truncate) == "function" then
        local ok, out = pcall(ass_mod.truncate, str, max_px, size)
        if ok and type(out) == "string" then return out end
    end
    return str
end

--- Slot payload: named fields *and* positional fields, so every consumer
--- convention ({ x, y, w, h, r, a }) resolves to the same geometry.
local function slot(x, y, w, h, r, a)
    return {
        x = x, y = y, w = w, h = h, r = r, a = a,
        [1] = x, [2] = y, [3] = w, [4] = h, [5] = r, [6] = a,
    }
end

local function glass(ass, x, y, w, h, r, a, state)
    if type(ass) ~= "table" then return end
    if type(ass.glass_fallback) ~= "function" then return end
    if w <= 0 or h <= 0 or a <= 0 then return end
    ass:glass_fallback(x, y, w, h, r, a, state)
end

local function pulse01()
    return 0.70 + 0.30 * abs(sin(os.clock() * 3.4))
end

-- ---------------------------------------------------------------------------
-- Render
-- ---------------------------------------------------------------------------

function M.render(ass, hit, state, actions, ctx)
    if type(ass) ~= "table" then return end
    state = state or {}
    ctx = (type(ctx) == "table") and ctx or {}
    actions = (type(actions) == "table") and actions or {}

    local th = theme_mod
    if type(ctx.theme) == "table" then th = ctx.theme end
    if type(th) ~= "table" then th = FALLBACK_THEME end

    local icons = icons_mod
    if type(ctx.icons) == "table" then icons = ctx.icons end

    local slots = state.slots
    if type(slots) ~= "table" then
        slots = {}
        state.slots = slots
    end

    local can_hit = (type(hit) == "table" and type(hit.add) == "function")
    local function add_hit(id, x, y, w, h, opts)
        if can_hit and w > 0 and h > 0 then
            hit:add(id, x, y, w, h, opts)
        end
    end

    local s = num(state.scale, 1)
    if s <= 0 then s = 1 end

    local w_win = num(state.w, 1280)
    if w_win <= 0 then w_win = 1280 end

    -- --- visibility ---------------------------------------------------------
    -- state.idle keeps the capsules on screen even when ui_alpha has settled
    -- to zero; during playback everything fades/slides with the springs.
    local alpha
    if state.idle then
        alpha = 1
    else
        alpha = clamp(anim_get(state, "ui_alpha", 1), 0, 1)
    end

    if alpha <= 0.01 then
        slots[1] = nil
        slots[2] = nil
        return
    end

    local top_y = clamp(anim_get(state, "top_y", 1), 0, 1)
    if state.idle then top_y = 1 end
    local slide_offset = (1 - top_y) * (-26 * s)

    -- --- layout -------------------------------------------------------------
    local top_h = floor(metric(th, "top_h", 42) * s)
    if top_h < 8 then top_h = 8 end
    local top_r = top_h * 0.5
    local pad_x = floor(metric(th, "top_margin_x", 20) * s)
    local y = floor(metric(th, "top_margin_t", 16) * s + slide_offset)

    -- Proportional perimeter gaps: 18 * s between the two capsules, 16 * s
    -- between distinct glass surfaces, 20 * s window inset.
    local gap_caps = floor(18 * s)
    if gap_caps < 1 then gap_caps = 1 end

    local mx = num(state.mx, -1)
    local my = num(state.my, -1)

    local mini_mode = (state.mini_mode and true or false)
    if w_win < 600 then mini_mode = true end

    -- =======================================================================
    -- Right window control capsule (slot 2)
    -- =======================================================================

    local btn = floor(top_h * 0.68)
    if btn < 10 then btn = 10 end
    local gap = floor(top_h * 0.10)
    if gap < 1 then gap = 1 end
    local ipad = floor(top_h * 0.16)
    if ipad < 2 then ipad = 2 end
    local div_w = max(1, floor(1 * s))

    local max_icon = "maximize"
    local max_act = "toggle_maximize"
    local max_tip = state.fullscreen and "退出全屏|F"
        or (state.maximized and "还原窗口" or "最大化窗口")
    if state.fullscreen then
        max_icon = "fullscreen_exit"
        max_act = "toggle_fullscreen"
    elseif state.maximized then
        max_icon = "restore"
    end

    local items = {}
    items[#items + 1] = {
        id = "top_pin",
        icon = (state.ontop and "pin_filled" or "pin"),
        acc = (state.ontop and true or false),
        act = "toggle_ontop",
        tip = state.ontop and "取消窗口置顶|T" or "窗口置顶|T",
    }
    items[#items + 1] = {
        id = "top_mini",
        icon = "mini",
        acc = (state.mini_mode and true or false),
        act = "toggle_mini_mode",
        tip = state.mini_mode and "退出迷你悬浮窗|Alt+M" or "迷你悬浮窗|Alt+M",
    }
    if not mini_mode then
        items[#items + 1] = {
            id = "top_info",
            icon = "info",
            acc = ((state.drawer_open and state.drawer_tab == "playlist") and true or false),
            drawer = "playlist",
            tip = "播放列表与进阶工具|F6",
        }
    end
    items[#items + 1] = { div = true }
    if not mini_mode then
        items[#items + 1] = {
            id = "top_minimize",
            icon = "minimize",
            act = "minimize",
            tip = "最小化窗口",
        }
    end
    items[#items + 1] = {
        id = "top_maximize",
        icon = max_icon,
        act = max_act,
        tip = max_tip,
    }
    items[#items + 1] = {
        id = "top_close",
        icon = "close",
        act = "quit",
        danger = true,
        tip = "退出播放器|Ctrl+Q",
    }

    local function measure_items(bw, gw, dw)
        local total = 0
        for i = 1, #items do
            local it = items[i]
            local wi = it.div and dw or bw
            it.w = wi
            total = total + wi
            if i > 1 then total = total + gw end
        end
        return total
    end

    local avail_right = w_win - pad_x * 2
    local content_w = measure_items(btn, gap, div_w)
    local rw = ipad * 2 + content_w

    if avail_right > 0 and rw > avail_right then
        local k = avail_right / rw
        if k > 0.2 then
            btn = max(8, floor(btn * k))
            gap = max(1, floor(gap * k))
            ipad = max(2, floor(ipad * k))
            div_w = max(1, floor(div_w))
            content_w = measure_items(btn, gap, div_w)
            rw = ipad * 2 + content_w
        end
    end

    local rx = w_win - pad_x - rw
    if rx < pad_x then rx = pad_x end

    slots[2] = slot(rx, y, rw, top_h, top_r, alpha)
    glass(ass, rx, y, rw, top_h, top_r, alpha, state)
    if occlusion and type(occlusion.fill) == "function" then
        occlusion.fill(ass, state, rx, y, rw, top_h, top_r, alpha, { exclude = 2 })
    end

    local cursor = rx + ipad
    local btn_cy = y + top_h * 0.5
    local ic_size = floor(btn * 0.62)
    if ic_size < 8 then ic_size = 8 end
    local div_col = pick(th, "divider", "FFFFFF")
    local div_th = max(1, floor(1 * s))

    for i = 1, #items do
        local it = items[i]
        if it.div then
            local dlx = cursor + div_w * 0.5
            ass:line(dlx, y + top_h * 0.30, dlx, y + top_h * 0.70,
                div_th, div_col, 0.18 * alpha)
            cursor = cursor + div_w + gap
        else
            local bw = it.w or btn
            local bx = cursor
            local by = y + (top_h - btn) * 0.5
            local hovered = (mx >= bx and mx <= bx + bw and my >= by and my <= by + btn)

            if it.acc then
                ass:round_rect(bx, by, bw, btn, btn * 0.5,
                    pick(th, "accent", "FFA84A"), 0.20 * alpha)
            elseif it.danger and hovered then
                ass:round_rect(bx, by, bw, btn, btn * 0.5,
                    pick(th, "danger", "6B6BFF"), 0.22 * alpha)
            elseif hovered then
                ass:round_rect(bx, by, bw, btn, btn * 0.5, "FFFFFF", 0.12 * alpha)
            end

            local icol = pick(th, "text_primary", "FFFFFF")
            local ia = 0.86
            if it.danger and hovered then
                icol = pick(th, "danger", "6B6BFF")
                ia = 1.0
            elseif it.acc then
                icol = pick(th, "accent", "FFA84A")
                ia = 1.0
            elseif hovered then
                ia = 1.0
            end

            ass:icon(bx + bw * 0.5, by + btn * 0.5, ic_size, it.icon, icol, ia * alpha, icons)

            local item = it
            add_hit(item.id, bx, by, bw, btn, {
                z = 40,
                pill = true,
                tooltip = item.tip,
                on_click = function()
                    if item.drawer then
                        if type(ctx.toggle_drawer) == "function" then
                            pcall(ctx.toggle_drawer, item.drawer)
                        end
                    else
                        act(actions, item.act)
                    end
                end,
            })

            cursor = cursor + bw + gap
        end
    end

    -- =======================================================================
    -- Left capsule: media title + spec badges (slot 1)
    -- =======================================================================

    slots[1] = nil
    local lx = pad_x

    -- The left capsule always stops `gap_caps` short of the right capsule so
    -- the two glass surfaces can never touch, at any window width.
    local right_limit = rx - gap_caps
    local has_media = (state.has_media and true or false)

    local lipad = floor(top_h * 0.15)
    if lipad < 2 then lipad = 2 end

    if has_media and (right_limit - lx) > floor(80 * s) then
        local fbtn = floor(top_h * 0.70)
        if fbtn < 10 then fbtn = 10 end
        local title_size = floor(14 * s)
        if title_size < 9 then title_size = 9 end
        local fgap = floor(8 * s)

        local title = state.media_title
        if type(title) ~= "string" or title == "" then title = state.filename end
        if type(title) ~= "string" or title == "" then title = "Untitled" end

        -- --- micro badges ---------------------------------------------------
        local badges = {}
        -- LIVE badge has priority: it is shown at any window width as long as
        -- `t_limit` still leaves room for the title below.
        if state.is_live == true then
            badges[#badges + 1] = {
                text = "LIVE",
                color = pick(th, "danger", "6B6BFF"),
                a = 0.28,
                pulse = true,
            }
        end
        if w_win >= 920 then
            local res
            if state.is_audio_only then
                res = audio_source_badge(state)
            else
                local vh = num(state.video_h, 0)
                if vh >= 2000 then
                    res = "4K"
                elseif vh >= 1400 then
                    res = "1440p"
                elseif vh >= 1000 then
                    res = "1080p"
                elseif vh >= 700 then
                    res = "720p"
                elseif vh > 0 then
                    res = fmt("%dp", floor(vh + 0.5))
                end
            end
            if res then
                badges[#badges + 1] = {
                    text = res,
                    color = pick(th, "text_primary", "FFFFFF"),
                    a = 0.16,
                }
            end

            -- 纯音频：规格之后仅追加“真实遥测”徽章。WASAPI EXC 只在握手确认
            -- 独占后出现；BIT-PERFECT 只认真实 verified，不把请求态当已生效。
            if state.is_audio_only then
                local ast = type(state.audio_status) == "table" and state.audio_status or {}
                if ast.exclusive_active == true then
                    badges[#badges + 1] = {
                        text = "WASAPI EXC",
                        color = pick(th, "accent", "FFA84A"),
                        a = 0.22,
                    }
                end
                if ast.bitperfect_verified == true then
                    badges[#badges + 1] = {
                        text = "BIT-PERFECT",
                        color = pick(th, "success", "8AE66E"),
                        a = 0.24,
                    }
                end
            end

            local hdr = state.hdr_label
            if type(hdr) == "string" and hdr ~= "" then
                badges[#badges + 1] = {
                    text = hdr:upper(),
                    color = pick(th, "warning", "5CC4FF"),
                    a = 0.22,
                }
            end

            local fps = num(state.fps, 0)
            if fps > 1 then
                badges[#badges + 1] = {
                    text = fmt("%dfps", floor(fps + 0.5)),
                    color = pick(th, "text_primary", "FFFFFF"),
                    a = 0.14,
                }
            end

            if state.gif_recording then
                badges[#badges + 1] = {
                    text = "REC GIF",
                    color = pick(th, "danger", "6B6BFF"),
                    a = 0.26,
                    pulse = true,
                }
            end
        end

        local bpad = floor(6 * s)
        local bsize = floor(9.5 * s)
        if bsize < 7 then bsize = 7 end
        local bh = floor(top_h * 0.44)
        if bh < 11 then bh = 11 end
        local bgap = floor(5 * s)

        local badges_w = 0
        for i = 1, #badges do
            local b = badges[i]
            b.w = floor(estimate(b.text, bsize) + bpad * 2 + 0.5)
            b.h = bh
            badges_w = badges_w + b.w
            if i > 1 then badges_w = badges_w + bgap end
        end

        local gap_tb = floor(12 * s)
        local head_w = lipad * 2 + fbtn + fgap
        -- Keep the rounded title budget at least one full estimate wide;
        -- flooring the capsule width otherwise shaves <1 px and truncates
        -- short filenames such as "probe.wav" to "probe.w...".
        local natural_title = min(math.ceil(estimate(title, title_size)) + floor(2 * s), floor(340 * s))
        local lw_nat = head_w + natural_title
        if badges_w > 0 then lw_nat = lw_nat + gap_tb + badges_w end

        local lw = floor(min(lw_nat, right_limit - lx))
        if lw > 0 then
            local tx = lx + lipad + fbtn + fgap
            local b_start = lx + lw - lipad - badges_w
            local t_limit = b_start - gap_tb - tx

            -- 空间不足时先丢末尾的音频遥测徽章（BIT-PERFECT → WASAPI EXC），
            -- 保住规格/标题；再沿用原有“整组丢弃”兜底。绝不挤占窗口按钮。
            local drop_guard = 0
            while #badges > 1 and t_limit < floor(40 * s) and drop_guard < 16 do
                drop_guard = drop_guard + 1
                badges[#badges] = nil
                badges_w = 0
                for j = 1, #badges do
                    local bj = badges[j]
                    badges_w = badges_w + bj.w
                    if j > 1 then badges_w = badges_w + bgap end
                end
                lw_nat = head_w + natural_title
                if badges_w > 0 then lw_nat = lw_nat + gap_tb + badges_w end
                lw = floor(min(lw_nat, right_limit - lx))
                b_start = lx + lw - lipad - badges_w
                t_limit = b_start - gap_tb - tx
            end

            if #badges > 0 and t_limit < floor(40 * s) then
                badges = {}
                badges_w = 0
                lw_nat = head_w + natural_title
                lw = floor(min(lw_nat, right_limit - lx))
                b_start = lx + lw - lipad
                t_limit = b_start - tx
            end

            if t_limit >= floor(16 * s) then
                slots[1] = slot(lx, y, lw, top_h, top_r, alpha)
                glass(ass, lx, y, lw, top_h, top_r, alpha, state)
                if occlusion and type(occlusion.fill) == "function" then
                    occlusion.fill(ass, state, lx, y, lw, top_h, top_r, alpha, { exclude = 1 })
                end

                -- --- folder quick-open --------------------------------------
                local fbx = lx + lipad
                local fby = y + (top_h - fbtn) * 0.5
                local f_hover = (mx >= fbx and mx <= fbx + fbtn
                    and my >= fby and my <= fby + fbtn)

                ass:round_rect(fbx, fby, fbtn, fbtn, fbtn * 0.5,
                    "FFFFFF", (f_hover and 0.16 or 0.09) * alpha)
                ass:icon(fbx + fbtn * 0.5, fby + fbtn * 0.5,
                    floor(fbtn * 0.56), "folder",
                    pick(th, "text_primary", "FFFFFF"),
                    (f_hover and 1.0 or 0.88) * alpha, icons)

                add_hit("top_open_files", fbx, fby, fbtn, fbtn, {
                    z = 40,
                    pill = true,
                    tooltip = "打开媒体文件|Ctrl+O",
                    on_click = function()
                        local dialogs = ctx.dialogs
                        local cb = function(p)
                            if type(p) == "table" and #p > 0 then
                                act(actions, "load_files", p, false)
                            end
                        end
                        if type(dialogs) == "table"
                            and type(dialogs.open_files) == "function" then
                            local ok = pcall(dialogs.open_files, cb)
                            if not ok then
                                ok = pcall(dialogs.open_files, dialogs, cb)
                            end
                            if ok then return end
                        end
                        act(actions, "open_files")
                    end,
                })

                -- --- title ---------------------------------------------------
                local tdraw = truncate(ass, title, t_limit, title_size)
                ass:text(tx, y + top_h * 0.5, tdraw, {
                    size = title_size,
                    font = pick(th, "font_title", "HYQiHeiX1-65W"),
                    color = pick(th, "text_primary", "FFFFFF"),
                    alpha = 0.96 * alpha,
                    align = 4,
                    bold = false,
                    shadow = 0.5,
                    clip = { x1 = tx, y1 = y + 2, x2 = tx + t_limit, y2 = y + top_h - 2 },
                })

                -- --- badges --------------------------------------------------
                local bx = b_start
                local badge_cy = y + top_h * 0.5
                for i = 1, #badges do
                    local b = badges[i]
                    local pulse = 1.0
                    if b.pulse then pulse = pulse01() end
                    local by = badge_cy - b.h * 0.5
                    ass:pill(bx, by, b.w, b.h, b.color, b.a * alpha * pulse)
                    ass:text(bx + b.w * 0.5, badge_cy, b.text, {
                        size = bsize,
                        font = pick(th, "font_medium", "HarmonyOS Sans SC Medium"),
                        color = b.color,
                        alpha = 0.96 * alpha * pulse,
                        align = 5,
                        bold = false,
                        shadow = 0,
                    })
                    bx = bx + b.w + bgap
                end

                -- --- window drag region over the title ----------------------
                add_hit("top_title_drag", tx, y, max(1, t_limit), top_h, {
                    z = 5,
                    pill = false,
                    data = { window_drag = true },
                    on_dbl = function()
                        act(actions, "toggle_maximize")
                    end,
                })
            end
        end
    elseif (not has_media) and state.idle then
        -- Keep welcome screen ultra-clean: center Liquid Glass hero card holds the brand;
        -- only expose an invisible top drag strip to move/maximize the frameless window.
        slots[1] = nil
        add_hit("top_brand_drag", lx, y, max(1, floor(right_limit - lx)), top_h, {
            z = 5,
            pill = false,
            data = { window_drag = true },
            on_dbl = function()
                act(actions, "toggle_maximize")
            end,
        })
    end

    return true
end

return M
