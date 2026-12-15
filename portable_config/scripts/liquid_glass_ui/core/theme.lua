--[[
  core/theme.lua
  LiquidGlass-MPV — Apple Liquid Glass (macOS Tahoe / iOS 26 inspired) design tokens.

  Runtime: mpv Lua (Lua 5.1 / LuaJIT). No bitwise operators, no goto, no //.

  Conventions
  -----------
  * Every colour token is stored in ASS `BBGGRR` order (libass `\1c&HBBGGRR&`).
    The original sRGB value is written next to it as a comment.
  * Every opacity helper speaks "alpha 0..1" where 1.0 == fully opaque
    (converted to ASS `00`, which is the *opaque* end of `\1a&Hxx&`).
  * All geometry in `theme.metrics` is authored for a 1x (non-HiDPI) canvas
    and is meant to be multiplied by `theme.calc_scale(w, h)`.
]]

local M = {}

-- ---------------------------------------------------------------------------
-- Small numeric helpers
-- ---------------------------------------------------------------------------

local function clamp(v, lo, hi)
    v = tonumber(v) or 0
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

M.clamp = clamp

local function num(v, default)
    v = tonumber(v)
    if not v or v ~= v then return default end
    return v
end

-- ---------------------------------------------------------------------------
-- Fonts
-- ---------------------------------------------------------------------------

M.DEFAULT_FONTS = {
    font_title     = "HYQiHeiX1-65W",
    font_editorial = "HYQiHeiX1-55W",
    font_ui        = "HarmonyOS Sans SC",
    font_medium    = "HarmonyOS Sans SC Medium",
    font_display   = "HarmonyOS Sans SC Medium",
    font_mono      = "HarmonyOS Sans SC Medium",
}
M.DEFAULT_FONT_BOOST = 1.20
M.DEFAULT_UI_FONT_SIZE = 14
M.DEFAULT_UI_CHARSET = 1

M.ui_font = ""
M.ui_font_override = nil
M.ui_font_size = M.DEFAULT_UI_FONT_SIZE
M.ui_font_scale = 1.0
M.ui_charset = M.DEFAULT_UI_CHARSET

M.font_title     = "HYQiHeiX1-65W"                 -- hero titles, video title, section headers, toast titles
M.font_editorial = "HYQiHeiX1-55W"                 -- subtitles, welcome cards, drawer tabs, playlist titles
M.font_ui        = "HarmonyOS Sans SC"             -- menus, tooltips, body labels, tracks (Regular / true Bold)
M.font_medium    = "HarmonyOS Sans SC Medium"      -- buttons, chips, badges, shortcut keys, timers
M.font_display   = "HarmonyOS Sans SC Medium"      -- clean balanced numerals & telemetry
M.font_mono      = "HarmonyOS Sans SC Medium"      -- technical readouts
M.font_boost     = 1.20                            -- global typography boost for crisp readability on HiDPI screens

--- Apply runtime typography overrides (UI font, font size, ASS charset).
--- An empty / "__default__" font name restores the built-in font set.
--- @return table { font = string, size = integer, charset = integer }
function M.apply_typography(font_name, font_size, charset)
    local fn = nil
    if type(font_name) == "string" then
        fn = font_name:gsub("[\r\n]", "")
        fn = fn:match("^%s*(.-)%s*$") or ""
        if fn == "__default__" or fn == "" then
            fn = nil
        end
    end

    if fn and fn ~= "" then
        M.ui_font = fn
        M.ui_font_override = fn
        M.font_title = fn
        M.font_editorial = fn
        M.font_ui = fn
        M.font_medium = fn
        M.font_display = fn
        M.font_mono = fn
    else
        local d = M.DEFAULT_FONTS
        M.font_title = d.font_title
        M.font_editorial = d.font_editorial
        M.font_ui = d.font_ui
        M.font_medium = d.font_medium
        M.font_display = d.font_display
        M.font_mono = d.font_mono
        M.ui_font = ""
        M.ui_font_override = nil
    end

    local fs = clamp(math.floor(num(font_size, M.DEFAULT_UI_FONT_SIZE) + 0.5), 10, 28)
    M.ui_font_size = fs
    M.ui_font_scale = fs / 14.0
    M.font_boost = M.DEFAULT_FONT_BOOST * M.ui_font_scale

    local cs = clamp(math.floor(num(charset, M.DEFAULT_UI_CHARSET) + 0.5), 0, 255)
    M.ui_charset = cs

    return { font = M.ui_font, size = M.ui_font_size, charset = M.ui_charset }
end

-- ---------------------------------------------------------------------------
-- Colour conversion helpers
-- ---------------------------------------------------------------------------

--- Convert "#RRGGBB" (or "RRGGBB", or the 3-digit "#RGB" shorthand) into the
--- ASS `BBGGRR` string used by `\1c&H...&` / `\3c&H...&`.
--- Always returns 6 uppercase hex characters; malformed input -> "FFFFFF".
function M.rgb_to_bgr(hex_rrggbb)
    local h = tostring(hex_rrggbb or ""):gsub("%s+", ""):gsub("^#", "")
    if #h == 3 and h:match("^%x%x%x$") then
        h = h:sub(1, 1):rep(2) .. h:sub(2, 2):rep(2) .. h:sub(3, 3):rep(2)
    end
    if #h ~= 6 or not h:match("^%x%x%x%x%x%x$") then
        return "FFFFFF"
    end
    local rr = h:sub(1, 2)
    local gg = h:sub(3, 4)
    local bb = h:sub(5, 6)
    return (bb .. gg .. rr):upper()          -- B B G G R R
end

--- Convert an opacity in 0.0 (fully transparent) .. 1.0 (fully opaque) to the
--- ASS alpha byte: 1.0 -> "00" (opaque), 0.0 -> "FF" (transparent).
function M.alpha_hex(opacity_0_to_1)
    local a = clamp(num(opacity_0_to_1, 1.0), 0, 1)
    return string.format("%02X", math.floor((1 - a) * 255 + 0.5))
end

--- Responsive UI scale factor honoring Windows system DPI (`display-hidpi-scale`)
--- calibrated by 1.22x so libass `\fs` and control sizes match Windows 11 native proportions.
function M.calc_scale(w, h, hidpi)
    w = num(w, 1280)
    h = num(h, 720)
    if w <= 0 then w = 1280 end
    if h <= 0 then h = 720 end

    local dpi = clamp(num(hidpi, 1.0), 0.75, 3.0)
    local base_scale = dpi * 1.28

    -- Preserve exact Windows DPI scale on normal/large windows; only shrink gently on tiny windows
    local fit_w = w / (740 * base_scale)
    local fit_h = h / (430 * base_scale)
    local fit = math.min(1.0, fit_w, fit_h)
    if fit < 0.56 then fit = 0.56 end

    return clamp(base_scale * fit, 0.75, 3.4)
end

-- ---------------------------------------------------------------------------
-- Colours (ASS BBGGRR)
-- ---------------------------------------------------------------------------

M.text_primary   = "FFFFFF"   -- #FFFFFF  pure bright white
M.text_secondary = "F0E8E2"   -- #E2E8F0  crisp cool silver
M.text_muted     = "D5C7BC"   -- #BCC7D5  readable light glass grey

M.accent         = "FFA84A"   -- #4AA8FF  Apple sapphire sky blue
M.accent_soft    = "FFCA7A"   -- #7ACAFF  lighter sapphire (tint / hover)
M.accent_cyan    = "F0D85E"   -- #5ED8F0  aqua glint

M.danger         = "6B6BFF"   -- #FF6B6B  Apple coral red
M.success        = "8AE66E"   -- #6EE68A  Apple mint green
M.warning        = "5CC4FF"   -- #FFC45C  Apple amber

M.track_bg       = "FFFFFF"   -- white overlay, use with alpha 0.18
M.track_cache    = "FFFFFF"   -- white overlay, use with alpha 0.34
M.track_fill     = "FFA84A"   -- #4AA8FF  accent fill

M.glass_fallback_bg = "1C1410"  -- #10141C  deep slate, letterbox fallback only
M.glass_rim         = "FFFFFF"  -- razor-thin 1px highlight rim
M.pill_active       = "FFFFFF"  -- active pill capsule
M.divider           = "FFFFFF"  -- hairlines, use with low alpha
M.shadow            = "080604"  -- #040608  drop shadow ink

-- ---------------------------------------------------------------------------
-- Metrics (1x base sizes)
-- ---------------------------------------------------------------------------

M.metrics = {
    -- bottom control dock (proportioned cleanly for enlarged typography & HiDPI)
    dock_h         = 82,
    dock_r         = 27,
    dock_margin_b  = 18,
    dock_max_w     = 820,

    -- top title / info bar
    top_h          = 42,
    top_r          = 21,
    top_margin_t   = 14,
    top_margin_x   = 18,

    -- right side drawer (playlist / tracks / settings)
    drawer_w       = 356,
    drawer_r       = 24,
    drawer_margin  = 14,

    -- toast / transient notice
    toast_h       = 46,
    toast_r       = 23,

    -- floating context menu
    menu_w        = 260,
    menu_r        = 16,
    menu_item_h   = 36,

    -- thumbnail preview card
    thumb_w       = 228,
    thumb_h       = 128,
    thumb_r       = 15,
}

--- Return a copy of `theme.metrics` scaled by `scale` (default: 1).
--- Integers stay integers where they are pixel counts; radii stay fractional.
function M.metrics_scaled(scale)
    local s = num(scale, 1)
    if s <= 0 then s = 1 end
    local out = {}
    for k, v in pairs(M.metrics) do
        if k == "dock_max_w" or k == "drawer_w" or k == "menu_w"
            or k == "thumb_w" or k == "thumb_h" then
            out[k] = math.floor(v * s + 0.5)
        else
            out[k] = math.floor(v * s + 0.5)
        end
    end
    return out
end

return M
