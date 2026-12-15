--[[
    liquid_glass_ui / services / audio_presets.lua

    Built-in foobar2000-style 18-band equalizer presets and a strict .feq
    parser. These are FIR approximations for mpv's firequalizer, not a claim
    of sample-accurate SuperEQ compatibility.

    Lua 5.1 / LuaJIT compatible.
]]

local M = {}

local FREQ_HZ = {
    55, 77, 110, 156, 220, 311, 440, 622, 880,
    1200, 1800, 2500, 3500, 5000, 7000, 10000, 14000, 20000,
}

M.FREQ_HZ = FREQ_HZ
M.FREQ = FREQ_HZ

local function copy_gains(gains)
    local out = {}
    for i = 1, #FREQ_HZ do
        out[i] = tonumber(gains and gains[i]) or 0
    end
    return out
end

-- Order matters for the UI stepper: Flat is index 1 by contract, followed by
-- the quick-pick presets and then the rest in a stable alphabetical order.
local SPECS = {
    { name = "Flat", gains = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } },
    { name = "Classic V", gains = { 5, 2, 0, -2, -5, -6, -8, -8, -7, -7, -4, -3, -1, 1, 3, 5, 5, 4 } },
    { name = "Clear", gains = { 1, 1, 0, 0, 0, -3, 0, 0, 0, 0, 0, 0, 0, 0, 2, 2, 2, 1 } },
    { name = "Soft Bass", gains = { 3, 5, 4, 0, -13, -7, -5, -5, -1, 2, 5, 1, -1, -1, -2, -7, -9, -14 } },
    { name = "Air", gains = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 2 } },
    { name = "1965", gains = { -20, -16, -7, -4, -4, -4, -7, -7, 3, 3, -2, -4, 4, 1, 1, -4, -6, -12 } },
    { name = "Brittle", gains = { -12, -10, -9, -8, -7, -6, -5, -3, -2, -2, -2, -2, -1, 1, 4, 4, 1, 0 } },
    { name = "Car Stereo", gains = { -5, 0, 1, 0, 0, -4, -4, -5, -5, -5, -3, -2, -2, 0, 1, 0, -2, -5 } },
    { name = "Dark", gains = { -6, -2, -2, -2, -2, -2, -2, -2, -2, -2, -2, -5, -8, -10, -12, -14, -18, -18 } },
    { name = "DEATH", gains = { 20, 17, 12, 8, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 } },
    { name = "Drums", gains = { 2, 1, 0, 0, 0, -2, 0, -2, 0, 0, 0, 0, 2, 0, 0, 3, 0, 0 } },
    { name = "Home Theater", gains = { 5, 2, 0, -2, -3, -5, -6, -6, -5, -2, -1, 0, -1, -3, 3, 4, 3, 0 } },
    { name = "Loudness", gains = { 4, 4, 4, 2, -2, -2, -2, -2, -2, -2, -2, -4, -10, -7, 0, 3, 4, 4 } },
    { name = "Metal", gains = { 4, 5, 5, 3, 0, -1, -2, -1, 0, 1, 1, 1, 1, 0, -1, -1, -1, -1 } },
    { name = "Pop", gains = { 6, 5, 3, 0, -2, -4, -4, -6, -3, 1, 0, 0, 2, 1, 2, 4, 5, 6 } },
    { name = "Premaster", gains = { 0, 1, 3, 0, -3, -3, 0, 0, 0, 2, 0, 0, 3, 0, 3, 1, 3, 2 } },
    { name = "Presence", gains = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 5, 4, 3, 2, 0, 0, 0, 0 } },
    { name = "Punch & Sparkle", gains = { 3, 5, 3, -1, -3, -5, -5, -3, -2, 1, 1, 1, 0, 2, 1, 3, 5, 3 } },
    { name = "Shimmer", gains = { 0, 0, 0, -2, -2, -7, -5, 0, 0, 0, 0, 0, 4, 1, 3, 3, 4, 0 } },
    { name = "Strings", gains = { -3, -4, -4, -5, -5, -4, -4, -3, -2, -2, -2, -2, -1, 2, 3, 0, -2, -2 } },
}

local BUILTINS = {}
local BY_NAME = {}

for i = 1, #SPECS do
    local entry = {
        name = SPECS[i].name,
        gains = copy_gains(SPECS[i].gains),
        builtin = true,
    }
    BUILTINS[#BUILTINS + 1] = entry
    BY_NAME[string.lower(entry.name)] = entry
end

-- Engine/UI/static checks may consume these read-only registries. Lookups
-- return fresh copies so callers cannot mutate the built-in source tables.
M.BUILTINS = BUILTINS
M.PRESETS = BUILTINS
M.BY_NAME = BY_NAME

--- Return a fresh list of all built-in presets (name, gains, builtin=true).
function M.list()
    local out = {}
    for i = 1, #BUILTINS do
        local src = BUILTINS[i]
        out[i] = { name = src.name, gains = copy_gains(src.gains), builtin = true }
    end
    return out
end

--- Case-insensitive lookup by preset name. Returns a fresh entry or nil.
local function find(name)
    if type(name) ~= "string" then
        return nil
    end
    local key = string.lower(name:match("^%s*(.-)%s*$") or "")
    local src = BY_NAME[key]
    if not src then
        return nil
    end
    return { name = src.name, gains = copy_gains(src.gains), builtin = true }
end

M.find = find
M.get = find
M.lookup = find
M.by_name = find

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

--- Parse a foobar2000 .feq text (18 dB values, BOM/CRLF tolerant).
--- @return table|nil gains, string|nil err
function M.parse_feq(text)
    if type(text) ~= "string" then
        return nil, "expected .feq text"
    end
    if text:sub(1, 3) == "\239\187\191" then
        text = text:sub(4)
    end
    -- Normalise CRLF and lone CR so all three common line endings work.
    text = text:gsub("\r\n", "\n"):gsub("\r", "\n")
    local gains = {}
    local line_no = 0
    local value_no = 0
    for line in (text .. "\n"):gmatch("(.-)\n") do
        line_no = line_no + 1
        local raw = trim(line)
        if raw ~= "" and raw:sub(1, 1) ~= ";" and raw:sub(1, 1) ~= "#" then
            value_no = value_no + 1
            local token = raw:match("^([^%s;#]+)")
            if not token or not token:match("^[+-]?%d*%.?%d+$") then
                return nil, string.format("line %d: invalid number", line_no)
            end
            local v = tonumber(token)
            if not v or v ~= v or v == math.huge or v == -math.huge then
                return nil, string.format("line %d: invalid number", line_no)
            end
            if v < -20 or v > 20 then
                return nil, string.format("line %d: %.2f dB outside -20..20", line_no, v)
            end
            if value_no > #FREQ_HZ then
                return nil, string.format("too many values (expected %d)", #FREQ_HZ)
            end
            gains[value_no] = v
            -- Accept an optional trailing comment, but reject trailing junk
            -- that could hide a malformed second value on the same line.
            local rest = trim(raw:sub(#token + 1))
            if rest ~= "" and rest:sub(1, 1) ~= ";" and rest:sub(1, 1) ~= "#" then
                return nil, string.format("line %d: unexpected trailing text", line_no)
            end
        end
    end
    if value_no ~= #FREQ_HZ then
        return nil, string.format("expected %d bands, got %d", #FREQ_HZ, value_no)
    end
    return gains, nil
end

return M
