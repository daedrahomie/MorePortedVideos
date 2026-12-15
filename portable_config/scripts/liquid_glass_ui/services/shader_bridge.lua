--[[
    liquid_glass_ui / services / shader_bridge.lua

    Pushes the UI geometry into the liquid_glass.glsl //!PARAM uniforms through
    the mpv "glsl-shader-opts" key/value list. Every name emitted here must exist
    verbatim in shaders/liquid_glass.glsl.

    Global : u_time u_idle u_audio u_blur_str u_refract_str u_mx u_my u_smin_k
    Hover  : hv_x hv_y hv_w hv_h hv_r hv_a
    PlayBtn: pb_x pb_y pb_r pb_a pb_hov pb_press
    Slots  : s0_x..s0_a  ...  s10_x..s10_a   (11 slots x 6 params)

    Lua 5.1 / LuaJIT only.
]]

local mp = mp

local M = {}

local PROP = "glsl-shader-opts"
local SLOT_COUNT = 11

-- Last payload handed to mpv + single-in-flight async coalescing queue.
-- Eliminates ~6ms synchronous VO-thread stall on every animation frame!
local last_payload = nil
local in_flight = false
local in_flight_handle = nil
local pending_payload = nil
local push_gen = 0
local min_interval = 0.0
local last_dispatch_at = -1.0

-- ---------------------------------------------------------------- number utils

local function num(v, def)
    local n = tonumber(v)
    if n == nil or n ~= n then
        return def or 0
    end
    if n == math.huge or n == -math.huge then
        return def or 0
    end
    return n
end

local function clamp(v, lo, hi)
    v = num(v, lo)
    if v < lo then
        return lo
    end
    if v > hi then
        return hi
    end
    return v
end

function M.set_min_interval(sec)
    min_interval = clamp(sec, 0.0, 0.10)
end

-- Half-pixel quantization for geometry, 0.005 quantization for alpha to avoid redundant VO flushes.
local function f2(v)
    v = math.floor(num(v, 0) * 2 + 0.5) * 0.5
    if v > -0.005 and v < 0.005 then
        v = 0
    end
    return string.format("%.1f", v)
end

local function f3(v)
    v = math.floor(num(v, 0) * 200 + 0.5) / 200
    if v > -0.0005 and v < 0.0005 then
        v = 0
    end
    return string.format("%.3f", v)
end

local function f5(v)
    v = num(v, 0)
    if v > -0.000005 and v < 0.000005 then
        v = 0
    end
    return string.format("%.5f", v)
end

-- ---------------------------------------------------------------- geometry

-- The shader works in output-shader pixels; the UI works in window pixels.
local function shift(v, origin)
    return num(v, 0) - num(origin, 0)
end

-- state.slots uses canonical 0..7 indexing matching liquid_glass.glsl s0..s7.
local function slot_reader(slots)
    if type(slots) ~= "table" then
        return nil
    end
    return function(i)
        return slots[i]
    end
end

local function emit_slot(parts, i, slot, ox, oy)
    local prefix = "s" .. i .. "_"
    local a = 0

    if type(slot) == "table" then
        a = clamp(slot.a, 0, 1)
        if a > 0.002 then
            parts[#parts + 1] = prefix .. "x=" .. f2(shift(slot.x, ox))
            parts[#parts + 1] = prefix .. "y=" .. f2(shift(slot.y, oy))
            parts[#parts + 1] = prefix .. "w=" .. f2(num(slot.w, 0))
            parts[#parts + 1] = prefix .. "h=" .. f2(num(slot.h, 0))
            parts[#parts + 1] = prefix .. "r=" .. f2(num(slot.r, 0))
            parts[#parts + 1] = prefix .. "a=" .. f3(a)
            return
        end
    end

    -- Inactive slot: only emit zero alpha to keep uniform payload compact & fast to parse.
    parts[#parts + 1] = prefix .. "a=0.000"
end

local function emit_hover(parts, hover, ox, oy)
    local a = 0
    if type(hover) == "table" then
        a = clamp(hover.a, 0, 1)
    end

    if a > 0.002 then
        parts[#parts + 1] = "hv_x=" .. f2(shift(hover.x, ox))
        parts[#parts + 1] = "hv_y=" .. f2(shift(hover.y, oy))
        parts[#parts + 1] = "hv_w=" .. f2(num(hover.w, 0))
        parts[#parts + 1] = "hv_h=" .. f2(num(hover.h, 0))
        parts[#parts + 1] = "hv_r=" .. f2(num(hover.r, 0))
        parts[#parts + 1] = "hv_a=" .. f3(a)
        return
    end

    parts[#parts + 1] = "hv_a=0.000"
end

local function emit_play_btn(parts, pb, ox, oy)
    local a = 0
    if type(pb) == "table" then
        a = clamp(pb.a, 0, 1)
    end
    if a > 0.002 and num(pb.r, 0) > 1.0 then
        parts[#parts + 1] = "pb_x=" .. f2(shift(pb.x, ox))
        parts[#parts + 1] = "pb_y=" .. f2(shift(pb.y, oy))
        parts[#parts + 1] = "pb_r=" .. f2(num(pb.r, 0))
        parts[#parts + 1] = "pb_a=" .. f3(a)
        parts[#parts + 1] = "pb_hov=" .. f3(clamp(pb.hov, 0, 1))
        parts[#parts + 1] = "pb_press=" .. f3(clamp(pb.press, 0, 1))
        return
    end
    parts[#parts + 1] = "pb_a=0.000"
end

local function build_payload(state, now_sec)
    state = state or {}

    local ox = num(state.ml, 0)
    local oy = num(state.mt, 0)

    local idle_val = 0.0
    if state.idle == true or (state.is_audio_only == true and not state.audio_viz) then
        idle_val = 1.0
    elseif type(state.idle) == "number" then
        idle_val = clamp(state.idle, 0, 1)
    end
    local audio_val = clamp(state.audio_level ~= nil and state.audio_level or state.audio, 0, 1)

    -- Freeze u_time during video playback (Pass 0 only uses u_time in idle aurora mode).
    -- This cuts glsl-shader-opts property writes from 60/sec down to 0/sec while UI is steady!
    local shader_time = 0.0
    if idle_val > 0.005 then
        shader_time = math.floor(num(now_sec, 0) * 30 + 0.5) / 30
    end

    local parts = {
        "u_time=" .. string.format("%.3f", shader_time),
        "u_idle=" .. f3(idle_val),
        "u_audio=" .. f3(audio_val),
        "u_blur_str=" .. f3(clamp(state.blur_str ~= nil and state.blur_str or 1.0, 0.0, 3.0)),
        "u_refract_str=" .. f3(clamp(state.refract_str ~= nil and state.refract_str or 1.0, 0.0, 3.0)),
        "u_glass_opacity=" .. f3(clamp(state.glass_opacity ~= nil and state.glass_opacity or 0.85, 0.15, 1.0)),
        "u_mx=" .. f2(shift(state.mx ~= nil and state.mx or -1000, ox)),
        "u_my=" .. f2(shift(state.my ~= nil and state.my or -1000, oy)),
        "u_smin_k=" .. f2(clamp(state.smin_k ~= nil and state.smin_k or 16.0, 0.0, 64.0)),
        "u_dpi=" .. f3(clamp(state.scale ~= nil and state.scale or (state.dpi or 1.0), 0.65, 2.5)),
        "u_vid_x=" .. f5(state.vid_x ~= nil and state.vid_x or 0.0),
        "u_vid_y=" .. f5(state.vid_y ~= nil and state.vid_y or 0.0),
        "u_vid_w=" .. f5(state.vid_w ~= nil and state.vid_w or 1.0),
        "u_vid_h=" .. f5(state.vid_h ~= nil and state.vid_h or 1.0),
    }

    emit_hover(parts, state.hover_pill or state.hover, ox, oy)
    emit_play_btn(parts, state.play_btn, ox, oy)

    local get = slot_reader(state.slots)
    for i = 0, SLOT_COUNT - 1 do
        local slot = nil
        if get then
            slot = get(i)
        end
        emit_slot(parts, i, slot, ox, oy)
    end

    return table.concat(parts, ",")
end

-- ---------------------------------------------------------------- public API

local function dispatch_async(payload)
    if in_flight then
        pending_payload = payload
        return
    end
    in_flight = true
    local my_gen = push_gen
    local ok, handle = pcall(mp.command_native_async, { "set", PROP, payload }, function()
        if my_gen ~= push_gen then
            return          -- superseded by a forced synchronous push
        end
        in_flight = false
        in_flight_handle = nil
        local nxt = pending_payload
        if nxt ~= nil then
            pending_payload = nil
            dispatch_async(nxt)
        end
    end)
    if not ok or handle == nil then
        in_flight = false
        in_flight_handle = nil
        pcall(mp.set_property, PROP, payload)
        return
    end
    in_flight_handle = handle
end

--- Push current UI state into the shader uniforms (non-blocking async coalesced).
-- @param state  UI state table (ml/mt margins, hover, slots, ...)
-- @param now_sec animation clock in seconds
-- @param force  bypass the dirty check (and flush synchronously if needed)
-- @return boolean true when the payload changed and was dispatched
function M.push(state, now_sec, force)
    local payload = build_payload(state, now_sec)

    if not force and payload == last_payload then
        return false
    end

    local has_slots = false
    if state and type(state.slots) == "table" and next(state.slots) ~= nil then
        has_slots = true
    elseif state and state.play_btn ~= nil then
        has_slots = true
    elseif state and state.hover_pill and num(state.hover_pill.a, 0) > 0.002 then
        has_slots = true
    end

    if not force and min_interval > 0 and has_slots and last_payload ~= nil and last_dispatch_at >= 0 then
        local tnow = num(now_sec, 0)
        if (tnow - last_dispatch_at) < min_interval then
            return false
        end
    end

    last_payload = payload
    if force then
        push_gen = push_gen + 1
        if in_flight_handle ~= nil then
            pcall(mp.abort_async_command, in_flight_handle)
        end
        in_flight = false
        in_flight_handle = nil
        pending_payload = nil
        pcall(mp.set_property, PROP, payload)
    else
        dispatch_async(payload)
    end
    last_dispatch_at = num(now_sec, 0)
    return true
end

--- Collapse every slot / hover pill to alpha 0 and force one flush.
function M.reset()
    last_payload = nil
    return M.push({ slots = {}, hover = nil, idle = 0, audio = 0 }, 0, true)
end

--- Current cached payload ("" before the first push). Used by tests.
function M.payload()
    return last_payload or ""
end

--- Every PARAM name this bridge writes, in emission order.
function M.param_names()
    local names = {
        "u_time", "u_idle", "u_audio", "u_blur_str", "u_refract_str", "u_glass_opacity",
        "u_mx", "u_my", "u_smin_k", "u_dpi",
        "u_vid_x", "u_vid_y", "u_vid_w", "u_vid_h",
        "hv_x", "hv_y", "hv_w", "hv_h", "hv_r", "hv_a",
        "pb_x", "pb_y", "pb_r", "pb_a", "pb_hov", "pb_press",
    }
    for i = 0, SLOT_COUNT - 1 do
        local p = "s" .. i .. "_"
        names[#names + 1] = p .. "x"
        names[#names + 1] = p .. "y"
        names[#names + 1] = p .. "w"
        names[#names + 1] = p .. "h"
        names[#names + 1] = p .. "r"
        names[#names + 1] = p .. "a"
    end
    return names
end

return M
