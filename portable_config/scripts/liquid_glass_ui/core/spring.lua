--[[
  core/spring.lua
  LiquidGlass-MPV — second order spring physics for UI motion.

  A spring is a plain table:
      { val, target, vel, stiffness, damping, eps }

  Integration is semi-implicit Euler with sub-stepping, which is stable for the
  stiffness/damping range used by the Liquid Glass UI and never explodes on
  frame spikes (dt is clamped to 0.001 .. 0.05 s).

  Runtime: mpv Lua (Lua 5.1 / LuaJIT).
]]

local M = {}

local DEFAULT_STIFFNESS = 280
local DEFAULT_DAMPING   = 26
local DEFAULT_EPS       = 0.0025

local function num(v, default)
    v = tonumber(v)
    if not v or v ~= v then return default end
    return v
end

-- ---------------------------------------------------------------------------
-- Small math helpers
-- ---------------------------------------------------------------------------

function M.clamp(v, lo, hi)
    v = num(v, lo)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

function M.lerp(a, b, t)
    a = num(a, 0)
    b = num(b, 0)
    t = num(t, 0)
    return a + (b - a) * t
end

-- ---------------------------------------------------------------------------
-- Single spring
-- ---------------------------------------------------------------------------

function M.new(initial, stiffness, damping)
    local v = num(initial, 0)
    return {
        val       = v,
        target    = v,
        vel       = 0,
        stiffness = num(stiffness, DEFAULT_STIFFNESS),
        damping   = num(damping, DEFAULT_DAMPING),
        eps       = DEFAULT_EPS,
    }
end

function M.set(s, target)
    if type(s) ~= "table" then return end
    target = tonumber(target)
    if target then s.target = target end
end

function M.snap(s, value)
    if type(s) ~= "table" then return end
    value = num(value, s.target or 0)
    s.val = value
    s.target = value
    s.vel = 0
end

--- Advance one spring by dt seconds.
--- @return boolean moving  (false once the spring has settled and was snapped)
function M.step(s, dt)
    if type(s) ~= "table" then return false end

    -- Clamp dt so a stalled frame cannot blow the integrator up.
    dt = math.min(math.max(num(dt, 0.016), 0.001), 0.05)

    local stiffness = num(s.stiffness, DEFAULT_STIFFNESS)
    local damping   = num(s.damping, DEFAULT_DAMPING)
    local eps       = num(s.eps, DEFAULT_EPS)

    -- Two substeps for long frames keeps the response frame-rate independent.
    local steps  = (dt > 0.02) and 2 or 1
    local sub_dt = dt / steps

    for _ = 1, steps do
        local acc = -stiffness * (s.val - s.target) - damping * s.vel
        s.vel = s.vel + acc * sub_dt
        s.val = s.val + s.vel * sub_dt
    end

    if math.abs(s.val - s.target) < eps and math.abs(s.vel) < eps * 10 then
        s.val = s.target
        s.vel = 0
        return false
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Named spring bank
-- ---------------------------------------------------------------------------

function M.bank()
    local b = {
        list  = {},   -- name -> spring (hash, for lookup)
        order = {},   -- name array (deterministic stepping order)
        n     = 0,
    }

    local function ensure(self, name)
        name = tostring(name)
        local s = self.list[name]
        if s then return s end
        s = M.new(0, DEFAULT_STIFFNESS, DEFAULT_DAMPING)
        self.list[name] = s
        self.n = self.n + 1
        self.order[self.n] = name
        return s
    end

    function b:add(name, init, stiffness, damping)
        name = tostring(name)
        local s = M.new(init, stiffness, damping)
        if not self.list[name] then
            self.n = self.n + 1
            self.order[self.n] = name
        end
        self.list[name] = s
        return s
    end

    function b:set(name, target)
        local s = ensure(self, name)
        M.set(s, target)
        return s
    end

    function b:snap(name, val)
        local s = ensure(self, name)
        M.snap(s, val)
        return s
    end

    function b:get(name)
        local s = self.list[tostring(name)]
        if not s then return 0 end
        return s.val
    end

    function b:target(name)
        local s = self.list[tostring(name)]
        if not s then return 0 end
        return s.target
    end

    function b:spring(name)
        return self.list[tostring(name)]
    end

    function b:step_all(dt)
        local moving = false
        for i = 1, self.n do
            local s = self.list[self.order[i]]
            if s then
                if M.step(s, dt) then moving = true end
            end
        end
        return moving
    end

    function b:is_moving()
        for i = 1, self.n do
            local s = self.list[self.order[i]]
            if s then
                local eps = num(s.eps, DEFAULT_EPS)
                if math.abs(s.val - s.target) >= eps
                    or math.abs(s.vel) >= eps * 10 then
                    return true
                end
            end
        end
        return false
    end

    return b
end

return M
