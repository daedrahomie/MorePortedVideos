--[[
    liquid_glass_ui / services / web_buffer.lua

    YouTube-style adaptive rebuffering core + mpv property wrapper.

    Pure FSM (unit-testable without mpv):
        local fsm = M._create_fsm({ live = false, now = 0 })
        local res = fsm:step({
            now = 2.0,
            cache_dur = 0.2,
            paused_for_cache = false,
            cache_eof = false,
            eof_reached = false,
            seeking = false,
            duration = 1800,
            time_pos = 120,
            speed_bps = 350000,
        })
        -- res = { action = "pause"|"resume"|"none", buffering = bool,
        --         cur = num, target = num, pct = 0..1, speed_bps = num }

    mpv wrapper:
        M.attach({ is_live = false, on_change = function(snap) ... end })
        M.on_user_pause_toggle(new_paused)
        M.status()
        M.detach()

    Runtime: mpv Lua (Lua 5.1 / LuaJIT). No `//`, no bitwise operators, no goto.
]]

local M = {}

local floor, min, max, abs = math.floor, math.min, math.max, math.abs

local function num(v, d)
    v = tonumber(v)
    if not v or v ~= v then return d or 0 end
    return v
end

local function clamp(v, lo, hi)
    v = num(v, lo)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function is_true(v)
    return v == true
end

-- ---------------------------------------------------------------------------
-- Config defaults
-- ---------------------------------------------------------------------------

local VOD_DEFAULTS = {
    low_water       = 0.6,
    base_target     = 6.0,
    steps           = { 6.0, 10.0, 15.0 },
    max_wait        = 25.0,
    initial_grace   = 1.0,
    force_play_min  = 1.0,
    max_wait_cache  = 1.5,
    recent_exit_win = 45.0,
}

local LIVE_DEFAULTS = {
    low_water       = 0.4,
    base_target     = 3.0,
    steps           = { 3.0, 5.0 },
    max_wait        = 25.0,
    initial_grace   = 1.0,
    force_play_min  = 1.0,
    max_wait_cache  = 1.5,
    recent_exit_win = 45.0,
}

M.DEFAULTS = {
    vod  = VOD_DEFAULTS,
    live = LIVE_DEFAULTS,
}

local function copy_list(src)
    local out = {}
    if type(src) == "table" then
        for i = 1, #src do
            out[i] = num(src[i], 0)
        end
    end
    return out
end

-- ---------------------------------------------------------------------------
-- Pure FSM
-- ---------------------------------------------------------------------------

local FSM = {}
FSM.__index = FSM

local function build_cfg(cfg)
    cfg = type(cfg) == "table" and cfg or {}
    local live = (cfg.live == true) or (cfg.is_live == true)
    local base = live and LIVE_DEFAULTS or VOD_DEFAULTS
    local out = {}
    out.live = live
    out.low_water = num(cfg.low_water, base.low_water)
    out.base_target = num(cfg.base_target, base.base_target)
    out.max_wait = num(cfg.max_wait, base.max_wait)
    out.initial_grace = num(cfg.initial_grace, base.initial_grace)
    out.force_play_min = num(cfg.force_play_min, base.force_play_min)
    out.max_wait_cache = num(cfg.max_wait_cache, base.max_wait_cache)
    out.recent_exit_win = num(cfg.recent_exit_win, base.recent_exit_win)
    out.steps = copy_list(type(cfg.steps) == "table" and cfg.steps or base.steps)
    if #out.steps == 0 then
        out.steps = copy_list(base.steps)
    end
    out.now = num(cfg.now or cfg.attach_at, 0)
    return out
end

function M._create_fsm(cfg)
    local c = build_cfg(cfg)
    local self = setmetatable({}, FSM)
    self.live = c.live
    self.low_water = c.low_water
    self.base_target = c.base_target
    self.steps = c.steps
    self.max_wait = c.max_wait
    self.initial_grace = c.initial_grace
    self.force_play_min = c.force_play_min
    self.max_wait_cache = c.max_wait_cache
    self.recent_exit_win = c.recent_exit_win

    self.attach_at = c.now
    self.buffer_paused = false
    self.user_paused = false
    self.step_idx = 1
    self.target = c.steps[1] or c.base_target
    self.last_exit_at = nil
    self.pause_started_at = nil

    self.cache_dur = 0
    self.speed_bps = 0
    self.duration = 0
    self.time_pos = 0
    self.paused_for_cache = false
    return self
end

function FSM:_result(action, buffering, cache_dur)
    local cur = max(0, num(cache_dur, self.cache_dur))
    local target = num(self.target, self.base_target)
    local pct = 0
    if target > 0 then
        pct = clamp(cur / target, 0, 1)
    end
    return {
        action = action,
        buffering = buffering == true,
        cur = cur,
        target = target,
        pct = pct,
        speed_bps = max(0, num(self.speed_bps, 0)),
    }
end

function FSM:step(ev)
    ev = type(ev) == "table" and ev or {}
    local now = num(ev.now, 0)
    local cache_dur = max(0, num(ev.cache_dur, self.cache_dur))
    self.cache_dur = cache_dur
    self.speed_bps = max(0, num(ev.speed_bps, self.speed_bps))
    if ev.duration ~= nil then
        self.duration = max(0, num(ev.duration, self.duration))
    end
    if ev.time_pos ~= nil then
        self.time_pos = max(0, num(ev.time_pos, self.time_pos))
    end

    local paused_for_cache = is_true(ev.paused_for_cache)
    local cache_eof = is_true(ev.cache_eof)
    local eof_reached = is_true(ev.eof_reached)
    local seeking = is_true(ev.seeking)
    self.paused_for_cache = paused_for_cache

    -- A user pause is sacred: never auto-resume it, never show buffering UI.
    if self.user_paused then
        self.buffer_paused = false
        self.pause_started_at = nil
        return self:_result("none", false, cache_dur)
    end

    local action = "none"
    local buffering = self.buffer_paused

    if self.buffer_paused then
        local elapsed = now - num(self.pause_started_at, now)
        if elapsed < 0 then elapsed = 0 end

        local resume = false
        if cache_eof then
            resume = true
        elseif (not paused_for_cache) and cache_dur >= self.target then
            resume = true
        elseif elapsed >= self.max_wait then
            resume = true
        end

        if resume then
            self.buffer_paused = false
            self.pause_started_at = nil
            self.last_exit_at = now
            action = "resume"
            buffering = false
        end
    else
        local in_grace = (now - self.attach_at) < self.initial_grace
        local blocked = in_grace or seeking or eof_reached or cache_eof
        if (not blocked) and (paused_for_cache or cache_dur < self.low_water) then
            self.buffer_paused = true
            buffering = true
            action = "pause"

            -- Adaptive target: if the last buffer exit was under 45 s ago,
            -- step the target up (6 -> 10 -> 15 s VOD, 3 -> 5 s Live).
            local recent_exit = self.last_exit_at ~= nil
                and (now - self.last_exit_at) >= 0
                and (now - self.last_exit_at) < self.recent_exit_win
            if recent_exit then
                if self.step_idx < #self.steps then
                    self.step_idx = self.step_idx + 1
                end
            else
                self.step_idx = 1
            end

            local target = num(self.steps[self.step_idx], self.base_target)
            if self.duration > 0 then
                local remaining = self.duration - self.time_pos
                local cap = max(1.0, remaining - 0.5)
                if target > cap then
                    target = cap
                end
            end
            self.target = target
            self.pause_started_at = now
        end
    end

    return self:_result(action, buffering, cache_dur)
end

function FSM:on_user_pause_toggle(new_paused)
    if new_paused == true then
        self.user_paused = true
        self.buffer_paused = false
        self.pause_started_at = nil
    elseif new_paused == false then
        self.user_paused = false
        if self.buffer_paused and self.cache_dur >= self.force_play_min then
            self.buffer_paused = false
            self.pause_started_at = nil
        end
    end
    return self.buffer_paused == true
end

-- ---------------------------------------------------------------------------
-- mpv wrapper
-- ---------------------------------------------------------------------------

local function get_mp()
    local ok, m = pcall(require, "mp")
    if ok and type(m) == "table" then
        return m
    end
    return nil
end

local function safe_get_number(m, prop, def)
    if type(m.get_property_number) ~= "function" then return def end
    local ok, v = pcall(m.get_property_number, prop)
    if ok and type(v) == "number" and v == v then return v end
    return def
end

local function safe_get_bool(m, prop, def)
    if type(m.get_property_bool) ~= "function" then return def end
    local ok, v = pcall(m.get_property_bool, prop)
    if ok and type(v) == "boolean" then return v end
    if type(m.get_property_native) == "function" then
        ok, v = pcall(m.get_property_native, prop)
        if ok and type(v) == "boolean" then return v end
    end
    return def
end

local function safe_get_native(m, prop)
    if type(m.get_property_native) ~= "function" then return nil end
    local ok, v = pcall(m.get_property_native, prop)
    if ok and type(v) == "table" then return v end
    return nil
end

local function read_now(m)
    if type(m.get_time) == "function" then
        local ok, t = pcall(m.get_time)
        if ok and type(t) == "number" and t == t then return t end
    end
    return os.clock()
end

local function copy_ranges(ranges)
    local out = {}
    if type(ranges) ~= "table" then return out end
    for i = 1, #ranges do
        local r = ranges[i]
        if type(r) == "table" then
            local s = tonumber(r.start or r[1])
            local e = tonumber(r["end"] or r[2])
            if s and e and e > s then
                out[#out + 1] = { start = s, ["end"] = e }
            end
        end
    end
    return out
end

local S = {
    attached = false,
    fsm = nil,
    opts = nil,
    obs = {},
    timer = nil,
    paused_for_cache = false,
    cache_dur = 0,
    cache_eof = false,
    seeking = false,
    eof_reached = false,
    speed_bps = 0,
    cache_ranges = {},
    auto_paused = false,
    snap = nil,
    last_action = "none",
}

local function apply_cache_state(tbl)
    if type(tbl) ~= "table" then return end
    S.cache_eof = (tbl.eof == true)
    local ranges = tbl["seekable-ranges"]
    local out = {}
    if type(ranges) == "table" then
        for i = 1, #ranges do
            local r = ranges[i]
            if type(r) == "table" then
                local rs = tonumber(r.start or r[1])
                local re = tonumber(r["end"] or r[2])
                if rs and re and re > rs then
                    out[#out + 1] = { start = rs, ["end"] = re }
                end
            end
        end
    end
    S.cache_ranges = out
    local rate = tonumber(tbl["raw-input-rate"])
    if rate and rate >= 0 then
        S.speed_bps = rate
    end
end

local function emit()
    if not S.attached or not S.fsm then return end
    local m = get_mp()
    if not m then return end

    local now = read_now(m)
    local duration = max(0, safe_get_number(m, "duration", 0))
    local time_pos = max(0, safe_get_number(m, "time-pos", 0))

    local res = S.fsm:step({
        now = now,
        cache_dur = S.cache_dur,
        paused_for_cache = S.paused_for_cache,
        cache_eof = S.cache_eof,
        eof_reached = S.eof_reached,
        seeking = S.seeking,
        duration = duration,
        time_pos = time_pos,
        speed_bps = S.speed_bps,
    })

    local function set_pause(paused)
        if type(m.set_property_bool) == "function" then
            pcall(m.set_property_bool, "pause", paused)
        elseif type(m.set_property) == "function" then
            pcall(m.set_property, "pause", paused and "yes" or "no")
        end
    end

    if res.action == "pause" then
        if not S.auto_paused then
            S.auto_paused = true
            set_pause(true)
        end
    elseif res.action == "resume" then
        if S.auto_paused then
            S.auto_paused = false
            set_pause(false)
        end
    elseif S.fsm.buffer_paused and not S.fsm.user_paused and not S.auto_paused then
        -- Keep an already-paused buffer state steady (e.g. after a manual unpause
        -- that did not yet reach force_play_min).
        S.auto_paused = true
        set_pause(true)
    end
    S.last_action = res.action

    local snap = {
        buffering = (res.buffering == true),
        cur = res.cur,
        target = res.target,
        pct = res.pct,
        speed_bps = res.speed_bps,
        cache_ranges = copy_ranges(S.cache_ranges),
    }
    S.snap = snap

    local cb = S.opts and S.opts.on_change
    if type(cb) == "function" then
        pcall(cb, snap)
    end
end

local function refresh_from_mpv(m)
    S.paused_for_cache = safe_get_bool(m, "paused-for-cache", S.paused_for_cache)
    S.cache_dur = max(0, safe_get_number(m, "demuxer-cache-duration", S.cache_dur))
    S.seeking = safe_get_bool(m, "seeking", S.seeking)
    S.eof_reached = safe_get_bool(m, "eof-reached", S.eof_reached)
    local cs = safe_get_native(m, "demuxer-cache-state")
    if cs then
        apply_cache_state(cs)
    end
end

local function tick()
    if not S.attached then return end
    local m = get_mp()
    if not m then return end
    refresh_from_mpv(m)
    emit()
end

function M.attach(opts)
    M.detach()

    local m = get_mp()
    if not m then
        return nil
    end

    opts = type(opts) == "table" and opts or {}
    local now = read_now(m)
    if opts.now ~= nil then now = num(opts.now, now) end
    local live = (opts.is_live == true) or (opts.live == true)

    S = {
        attached = true,
        fsm = M._create_fsm({ live = live, now = now }),
        opts = opts,
        obs = {},
        timer = nil,
        paused_for_cache = false,
        cache_dur = 0,
        cache_eof = false,
        seeking = false,
        eof_reached = false,
        speed_bps = 0,
        cache_ranges = {},
        auto_paused = false,
        snap = nil,
        last_action = "none",
    }
    S.fsm.user_paused = (safe_get_bool(m, "pause", false) == true)

    refresh_from_mpv(m)

    local function observe(prop, kind, handler)
        if type(m.observe_property) ~= "function" then return end
        local fn = function(_, v)
            if not S.attached then return end
            handler(v)
            emit()
        end
        S.obs[#S.obs + 1] = fn
        pcall(m.observe_property, prop, kind, fn)
    end

    observe("paused-for-cache", "bool", function(v)
        S.paused_for_cache = (v == true)
    end)
    observe("demuxer-cache-duration", "number", function(v)
        S.cache_dur = max(0, num(v, 0))
    end)
    observe("demuxer-cache-state", "native", function(v)
        apply_cache_state(v)
    end)
    observe("seeking", "bool", function(v)
        S.seeking = (v == true)
    end)
    observe("eof-reached", "bool", function(v)
        S.eof_reached = (v == true)
    end)

    if type(m.add_periodic_timer) == "function" then
        local ok, timer = pcall(m.add_periodic_timer, 0.25, tick)
        if ok then
            S.timer = timer
        end
    end

    emit()
    return M.status()
end

function M.detach()
    local m = get_mp()
    if type(S.obs) == "table" and m and type(m.unobserve_property) == "function" then
        for i = 1, #S.obs do
            pcall(m.unobserve_property, S.obs[i])
        end
    end
    S.obs = {}

    if S.timer then
        local t = S.timer
        S.timer = nil
        pcall(function()
            if type(t) == "table" and type(t.kill) == "function" then
                t:kill()
            elseif type(t) == "table" and type(t.stop) == "function" then
                t:stop()
            end
        end)
    end

    -- Never leave an auto-pause stuck behind after detaching.
    local user_paused = S.fsm ~= nil and S.fsm.user_paused == true
    local should_resume = S.auto_paused == true
        or (S.fsm ~= nil and S.fsm.buffer_paused == true)
    if should_resume and not user_paused and m then
        if type(m.set_property_bool) == "function" then
            pcall(m.set_property_bool, "pause", false)
        elseif type(m.set_property) == "function" then
            pcall(m.set_property, "pause", "no")
        end
    end

    S = {
        attached = false,
        fsm = nil,
        opts = nil,
        obs = {},
        timer = nil,
        paused_for_cache = false,
        cache_dur = 0,
        cache_eof = false,
        seeking = false,
        eof_reached = false,
        speed_bps = 0,
        cache_ranges = {},
        auto_paused = false,
        snap = nil,
        last_action = "none",
    }
    return true
end

function M.on_user_pause_toggle(new_paused)
    if not S.attached or not S.fsm then
        return false
    end

    -- Take ownership of the pause state so detach() never un-pauses a user.
    S.auto_paused = false
    S.fsm:on_user_pause_toggle(new_paused == true)
    emit()
    return S.fsm.buffer_paused == true
end

function M.status()
    if not S.attached or not S.fsm then
        return {
            attached = false,
            buffering = false,
            cur = 0,
            target = 0,
            pct = 0,
            speed_bps = 0,
            cache_ranges = {},
        }
    end
    local snap = S.snap or {}
    return {
        attached = true,
        buffering = snap.buffering == true,
        cur = num(snap.cur, S.cache_dur),
        target = num(snap.target, S.fsm.target),
        pct = clamp(snap.pct, 0, 1),
        speed_bps = num(snap.speed_bps, S.speed_bps),
        cache_ranges = copy_ranges(S.cache_ranges),
        last_action = S.last_action,
    }
end

return M
