-- LiquidGlass-MPV Core Hit Testing Registry
-- Lua 5.1 / LuaJIT compatible

local hit_test = {}
hit_test.__index = hit_test

function hit_test.new()
    return setmetatable({
        regions = {},
        by_id = {},
        seq = 0,
    }, hit_test)
end

function hit_test:clear()
    self.regions = {}
    self.by_id = {}
    self.seq = 0
end

function hit_test:add(id, x, y, w, h, opts)
    opts = opts or {}
    self.seq = self.seq + 1
    local pill = nil
    if opts.pill == true then
        pill = {
            x = x,
            y = y,
            w = w,
            h = h,
            r = math.min(w, h) * 0.5,
        }
    elseif type(opts.pill) == "table" then
        pill = opts.pill
    end

    local region = {
        id = id,
        x = x,
        y = y,
        w = w,
        h = h,
        z = opts.z or 0,
        seq = self.seq,
        pill = pill,
        cursor = opts.cursor or "hand",
        tooltip = opts.tooltip,
        data = opts.data,
        on_click = opts.on_click,
        on_down = opts.on_down,
        on_drag = opts.on_drag,
        on_up = opts.on_up,
        on_wheel = opts.on_wheel,
        on_dbl = opts.on_dbl,
        on_rclick = opts.on_rclick,
    }
    self.regions[#self.regions + 1] = region
    if id ~= nil then
        self.by_id[id] = region
    end
    return region
end

function hit_test:find(mx, my)
    if not mx or not my then
        return nil
    end
    local best = nil
    local list = self.regions
    for i = 1, #list do
        local r = list[i]
        if mx >= r.x and mx <= (r.x + r.w) and my >= r.y and my <= (r.y + r.h) then
            if (not best) or (r.z > best.z) or (r.z == best.z and r.seq > best.seq) then
                best = r
            end
        end
    end
    return best
end

function hit_test:find_matching(mx, my, predicate)
    if not mx or not my or type(predicate) ~= "function" then
        return nil
    end
    local best = nil
    local list = self.regions
    for i = 1, #list do
        local r = list[i]
        if mx >= r.x and mx <= (r.x + r.w) and my >= r.y and my <= (r.y + r.h) and predicate(r) then
            if (not best) or (r.z > best.z) or (r.z == best.z and r.seq > best.seq) then
                best = r
            end
        end
    end
    return best
end

function hit_test:get(id)
    return self.by_id[id]
end

function hit_test:contains_any(mx, my)
    return self:find(mx, my) ~= nil
end

return hit_test
