--[[
    liquid_glass_ui / services / thumbnails.lua

    Zero-dependency async BGRA preview frames, extracted by mpv itself and shown
    through mpv's overlay (id 42). No ffmpeg, no console windows, no blocking.

    Cache: %TEMP%\lg_mpv_thumbs\<pathhash>_<bucket>_<w>x<h>.bgra   (LRU, 40 files)

    Lua 5.1 / LuaJIT only.
]]

local mp = require("mp")
local utils = require("mp.utils")

local M = {}

local CACHE_SUBDIR = "lg_mpv_thumbs"
local OVERLAY_ID = 42
local MAX_CACHE = 128
local MAX_SLOTS = 4            -- 并行抽取槽位（单次实测 ~180 ms）
local MAX_QUEUE = 6            -- 待抽取队列上限（交互请求优先，超出丢最旧的预取）
local PREFETCH_IDLE = 0.22     -- 悬停静止多久后预取相邻桶
local NEAR_SNAP = 12           -- 最近已缓存帧允许的最大桶距离（否则宁可留旧帧）
local WARM_CAP = 120           -- 单文件背景预热的最大帧数
local WARM_GAP = 0.35          -- 预热帧之间的间隔，避免持续占满一个核
local NON_LOCAL = { "http://", "https://", "av://", "edl://", "memory://" }

local cache_dir = nil
local mpv_exe = nil
local on_updated = nil

local running = 0              -- 正在跑的抽取数
local inflight = {}            -- reqid -> req
local inflight_by_key = {}     -- key -> req（避免同一帧并发重复抽取）
local queue = {}               -- 待抽取（尾部=最新交互请求，优先派发）
local queued = {}              -- key -> true，避免重复排队
local prefetch_timer = nil     -- 悬停静止后触发预取
local latest_key = nil         -- 最新请求的缓存键
local latest_tag = nil         -- 最新请求的文件标签（hash_path 结果）
local shown = nil              -- 当前显示的帧表

local index = {}               -- key -> { path, size, used, tag, bucket, w, h }
local clock = 0

-- ---------------------------------------------------------------- path utils

local function join(a, b)
    if not a or a == "" then
        return b
    end
    a = a:gsub("[/\\]+$", "")
    return a .. "\\" .. b
end

local function dirname(p)
    if type(p) ~= "string" then
        return nil
    end
    p = p:gsub("[/\\]+$", "")
    local d = p:match("^(.*)[/\\][^/\\]+$")
    if d == nil or d == "" then
        return nil
    end
    return d
end

local function file_size(p)
    local info = utils.file_info(p)
    if info and not info.is_dir then
        return info.size
    end
    return nil
end

local function tick()
    clock = clock + 1
    return clock
end

-- Cache filenames are <8-hex tag>_<bucket>_<w>x<h>.bgra (see M.request).
local function parse_cache_name(name)
    if type(name) ~= "string" then
        return nil
    end
    local tag, bucket, w, h = name:match("^(%x%x%x%x%x%x%x%x)_(%d+)_(%d+)x(%d+)%.bgra$")
    if not tag then
        return nil
    end
    return tag, tonumber(bucket), tonumber(w), tonumber(h)
end

-- ---------------------------------------------------------------- environment

local function resolve_exe()
    -- Portable layout: <mpv root>\mpv.exe, config lives in <mpv root>\portable_config.
    -- Candidate list + on-disk validation, so a wrong guess can never stick.
    local cands = {}

    local ok_e, exe_dir = pcall(mp.command_native, { "expand-path", "~~exe_dir/mpv.exe" })
    if ok_e and type(exe_dir) == "string" and exe_dir ~= "" and not exe_dir:find("~~", 1, true) then
        cands[#cands + 1] = exe_dir
    end

    local ok, cfg = pcall(mp.find_config_file, ".")
    if ok and type(cfg) == "string" and cfg ~= "" then
        -- find_config_file(".") may return "<cfgdir>." — normalise before dirname.
        local base = cfg:gsub("[/\\]+$", ""):gsub("[/\\]%.$", "")
        local d1 = dirname(base)
        if d1 then
            cands[#cands + 1] = join(d1, "mpv.exe")
            local d2 = dirname(d1)
            if d2 then
                cands[#cands + 1] = join(d2, "mpv.exe")
            end
        end
    end

    cands[#cands + 1] = "mpv.exe"

    for _, cand in ipairs(cands) do
        local info = utils.file_info(cand)
        if info and not info.is_dir then
            return cand
        end
    end

    return "mpv.exe"
end

local scan_cache_dir

local function ensure_cache_dir()
    if cache_dir then
        return cache_dir
    end

    local base = os.getenv("TEMP") or os.getenv("TMP") or "."
    local dir = join(base, CACHE_SUBDIR)
    local win_dir = dir:gsub("/", "\\")

    local info = utils.file_info(dir)
    if not (info and info.is_dir) then
        -- capture_stdout keeps the helper console-less on Windows.
        pcall(function()
            mp.command_native({
                name = "subprocess",
                playback_only = false,
                capture_stdout = true,
                capture_stderr = true,
                args = { "cmd", "/c", "mkdir", win_dir },
            })
        end)
        info = utils.file_info(win_dir)
        if not (info and info.is_dir) then
            -- Degrade gracefully instead of failing every extraction.
            dir = base
        else
            dir = win_dir
        end
    else
        dir = win_dir
    end

    cache_dir = dir
    if dir == win_dir and scan_cache_dir then
        pcall(scan_cache_dir, dir)
    end
    return dir
end

-- ---------------------------------------------------------------- cache

local function evict()
    local keys = {}
    for k, v in pairs(index) do
        if v.size and file_size(v.path) == nil then
            index[k] = nil
        else
            keys[#keys + 1] = k
        end
    end

    if #keys <= MAX_CACHE then
        return
    end

    table.sort(keys, function(a, b)
        return (index[a].used or 0) < (index[b].used or 0)
    end)

    local excess = #keys - MAX_CACHE
    for i = 1, excess do
        local k = keys[i]
        local v = index[k]
        if v then
            os.remove(v.path)
            index[k] = nil
        end
    end
end

-- Startup scan: prune stale/oversized cache files and register survivors so the
-- LRU budget is enforced across sessions too.
scan_cache_dir = function(dir)
    local entries = utils.readdir(dir, "files")
    if type(entries) ~= "table" then
        return
    end

    local files = {}
    for _, name in ipairs(entries) do
        if type(name) == "string" then
            local tag, bucket, w, h = parse_cache_name(name)
            if tag then
                local path = join(dir, name)
                local info = utils.file_info(path)
                local want = w * h * 4
                if info and not info.is_dir and info.size == want then
                    files[#files + 1] = {
                        key = name:match("^(.*)%.bgra$") or name,
                        name = name,
                        path = path,
                        size = want,
                        tag = tag,
                        bucket = bucket,
                        w = w,
                        h = h,
                        mtime = tonumber(info.mtime) or 0,
                    }
                else
                    pcall(os.remove, path)
                end
            end
        end
    end

    table.sort(files, function(a, b)
        if a.mtime ~= b.mtime then
            return a.mtime < b.mtime
        end
        return a.name < b.name
    end)

    local first_keep = 1
    if #files > MAX_CACHE then
        first_keep = #files - MAX_CACHE + 1
        for i = 1, first_keep - 1 do
            pcall(os.remove, files[i].path)
        end
    end

    for i = first_keep, #files do
        local f = files[i]
        index[f.key] = {
            path = f.path, size = f.size, used = tick(),
            tag = f.tag, bucket = f.bucket, w = f.w, h = f.h,
        }
    end
end

-- ---------------------------------------------------------------- overlay

-- overlay-add returns no payload, so success == "did not raise".
local function overlay_add(path, x, y, w, h)
    local ok, res, err = pcall(mp.command_native, {
        "overlay-add",
        tostring(OVERLAY_ID),
        tostring(math.floor(x)),
        tostring(math.floor(y)),
        path,
        "0",
        "bgra",
        tostring(w),
        tostring(h),
        tostring(w * 4),
    })
    return ok and err == nil
end

local function show(req)
    if not req then
        return false
    end
    if overlay_add(req.out_file, req.x, req.y, req.w, req.h) then
        shown = req
        return true
    end
    return false
end

-- ---------------------------------------------------------------- extraction

local function extract_args(req)
    return {
        mpv_exe,
        "--no-config",
        "--no-audio",
        "--no-sub",
        "--no-osc",
        "--no-terminal",
        "--msg-level=all=no",
        "--hwdec=no",
        "--hr-seek=no",
        -- 单线程 + 跳过环路滤波：只解一帧时这两项能明显压低启动开销
        "--vd-lavc-threads=1",
        "--vd-lavc-skiploopfilter=all",
        "--no-cache",
        "--start=" .. tostring(req.bucket),
        "--frames=1",
        "--vf=scale=" .. req.w .. ":" .. req.h .. ":flags=fast_bilinear,format=bgra",
        "--of=rawvideo",
        "--ovc=rawvideo",
        "--o=" .. req.out_file,
        req.path,
    }
end

local function queue_remove(key)
    for i = #queue, 1, -1 do
        if queue[i].key == key then
            table.remove(queue, i)
            queued[key] = nil
            return true
        end
    end
    queued[key] = nil
    return false
end

local function enqueue(req)
    -- 已经跑过 / 已在队列里：不重复排队，但仍更新 latest_key 让完成回调能显示
    if queued[req.key] then
        if req.prio then
            -- 交互请求：把它挪到队尾（最新优先）
            queue_remove(req.key)
        else
            return
        end
    end
    if index[req.key] then
        return
    end
    if inflight_by_key[req.key] then
        local inf = inflight_by_key[req.key]
        if req.prio then
            inf.prio = true
            inf.x = req.x
            inf.y = req.y
            inf.step = req.step or inf.step
        end
        return
    end

    queue[#queue + 1] = req
    queued[req.key] = true

    -- 队列超限：从队首（最旧/预取）丢，交互请求留在队尾
    while #queue > MAX_QUEUE do
        local dropped = table.remove(queue, 1)
        if dropped then
            queued[dropped.key] = nil
        end
    end
end

local pump
local schedule_prefetch
local pump_warm
local extractor = nil      -- 测试钩子：替换真实抽取实现（见 M._set_extractor）

-- 背景预热：第一次悬停某文件后，按网格把整条时间轴的稀疏帧逐步备好。
-- 只在"没有交互请求、没有在跑的抽取"时走一帧，绝不和光标抢槽位。
local warm_path = nil
local warm_queue = {}
local warm_timer = nil

local function finish_extract(req, success)
    if req.done then
        return
    end
    req.done = true
    running = math.max(0, running - 1)
    queued[req.key] = nil
    if req.reqid then
        inflight[req.reqid] = nil
    end
    if inflight_by_key[req.key] == req then
        inflight_by_key[req.key] = nil
    end

    local want = req.w * req.h * 4
    local size = file_size(req.out_file)
    if not req.aborted and size == want then
        index[req.key] = {
            path = req.out_file, size = want, used = tick(),
            tag = req.tag, bucket = req.bucket, w = req.w, h = req.h,
        }
        if req.key == latest_key then
            show(req)
        end
        if on_updated then
            pcall(on_updated, req.key)
        end
    elseif size ~= nil and not req.aborted then
        index[req.key] = nil
        os.remove(req.out_file)
        if not success and mp and mp.msg then
            mp.msg.verbose("thumbnails: extraction failed for " .. tostring(req.path))
        end
    end
    if req.aborted and req.out_file
        and not (index[req.key] and index[req.key].path == req.out_file)
        and file_size(req.out_file) ~= nil then
        pcall(os.remove, req.out_file)
    end

    evict()
    pump()
    if pump_warm then
        pump_warm()
    end
end

local function start_extract(req)
    running = running + 1
    inflight_by_key[req.key] = req

    local cb = function(success)
        finish_extract(req, success)
    end

    -- 测试钩子优先（沙箱里 mpv 的 subprocess 不可用，验证调度只能走这条路）
    if extractor then
        local ok = pcall(extractor, req, cb)
        if not ok then
            cb(false)
        end
        return
    end

    local ok_call, id_or_err = pcall(mp.command_native_async, {
        name = "subprocess",
        playback_only = false,
        -- 不捕获管道：抽取结果直接写进 --o= 的文件，多两个管道只会更慢
        capture_stdout = false,
        capture_stderr = false,
        args = extract_args(req),
    }, cb)

    -- mpv returns an opaque table handle (not a number) from command_native_async.
    if ok_call and id_or_err ~= nil then
        req.reqid = id_or_err
        inflight[req.reqid] = req
    else
        -- 起不来（受限环境 / exe 缺失）：立刻收尾，别让槽位和计数卡住
        cb(false)
    end
end

pump = function()
    while running < MAX_SLOTS and #queue > 0 do
        local req = table.remove(queue)
        if req then
            queued[req.key] = nil
            if not index[req.key] and not inflight_by_key[req.key] then
                start_extract(req)
            end
        end
    end
end

-- 新目标离某个在跑的抽取太远：直接掐掉，别浪费解码时间
local function abort_superseded(req)
    for reqid, inf in pairs(inflight) do
        if inf.prio and math.abs(inf.bucket - req.bucket) >= 2 * math.max(inf.step or 1, 1) then
            inf.aborted = true
            pcall(mp.abort_async_command, reqid)
        end
    end
end

--- 背景预热泵：严格让路——有交互请求排队或在跑时一动不动，帧间还留 WARM_GAP
pump_warm = function()
    if running > 0 or #queue > 0 or warm_timer then
        return
    end
    while #warm_queue > 0 do
        local req = table.remove(warm_queue)
        if req and not index[req.key] and not queued[req.key]
            and not inflight_by_key[req.key] then
            queued[req.key] = true
            start_extract(req)
            warm_timer = mp.add_timeout(WARM_GAP, function()
                warm_timer = nil
                pump_warm()
            end)
            return
        end
    end
end

--- 开始为某个文件铺预热网格（只在首次悬停时触发，换片自动重置）
local function start_warm(req, duration)
    if warm_path == req.path then
        return
    end
    warm_path = req.path
    warm_queue = {}

    if type(duration) ~= "number" or duration <= 8 then
        return
    end

    -- 网格间隔要 ≤ 最近帧兜底半径（NEAR_SNAP×step），否则会出现"够不到"的空档
    local base = 10
    if duration > 10800 then
        base = 40
    elseif duration > 1200 then
        base = 20
    end
    local interval = math.max(base, math.ceil(duration / WARM_CAP))

    local dir = ensure_cache_dir()
    local n = 0
    local b = 0
    while b < duration and n < WARM_CAP do
        local k = req.tag .. "_" .. b .. "_" .. req.w .. "x" .. req.h
        if not index[k] then
            warm_queue[#warm_queue + 1] = {
                key = k, tag = req.tag, path = req.path, bucket = b, step = 1,
                w = req.w, h = req.h, x = req.x, y = req.y,
                out_file = join(dir, k .. ".bgra"), prio = false, warm = true,
            }
            n = n + 1
        end
        b = b + interval
    end
end

local function hash_path(path)
    local h = 5381
    local lower = path:lower()
    for i = 1, #lower do
        h = (h * 33 + lower:byte(i)) % 4294967296
    end
    return string.format("%08x", h)
end

local function is_local(path)
    local lower = path:lower()
    for _, prefix in ipairs(NON_LOCAL) do
        if lower:sub(1, #prefix) == prefix then
            return false
        end
    end
    if lower:match("^%a[%w+.-]*://") and lower:sub(1, 5) ~= "file:" then
        return false
    end
    return true
end

-- ---------------------------------------------------------------- public API

--- @param cb function(cache_key) invoked whenever a new frame became available
function M.init(cb)
    on_updated = cb
    mpv_exe = resolve_exe()
    ensure_cache_dir()
    return M
end

--- 同文件同尺寸下，返回桶距离最近的已缓存帧（用于"立刻跟手"的兜底显示）
local function nearest_cached(tag, w, h, bucket, max_dist)
    local best_key, best_path, best_d = nil, nil, nil
    for k, v in pairs(index) do
        if v.tag == tag and v.w == w and v.h == h and v.bucket then
            local d = math.abs(v.bucket - bucket)
            if d <= max_dist and (best_d == nil or d < best_d) then
                best_key, best_path, best_d = k, v.path, d
            end
        end
    end
    return best_key, best_path, best_d
end

--- 悬停静止 PREFETCH_IDLE 后，预取左右相邻桶（低优先级）：滑动时更容易命中缓存
schedule_prefetch = function(req)
    if prefetch_timer then
        prefetch_timer:kill()
        prefetch_timer = nil
    end

    prefetch_timer = mp.add_timeout(PREFETCH_IDLE, function()
        prefetch_timer = nil
        if latest_key ~= req.key then
            return                         -- 鼠标已经移走，预取无意义
        end

        local step = req.step or 1
        local dir = ensure_cache_dir()
        for _, d in ipairs({ step, -step, 2 * step, -2 * step, 3 * step, -3 * step }) do
            local tb = req.bucket + d
            if tb >= 0 then
                local k = req.tag .. "_" .. tb .. "_" .. req.w .. "x" .. req.h
                if not index[k] and not queued[k] then
                    enqueue({
                        key = k, tag = req.tag, path = req.path, bucket = tb, step = step,
                        w = req.w, h = req.h, x = req.x, y = req.y,
                        out_file = join(dir, k .. ".bgra"), prio = false,
                    })
                end
            end
        end
        pump()
    end)
end

--- Ask for a preview frame. Never blocks; returns false for unsupported input.
function M.request(media_path, time_sec, w, h, disp_x, disp_y, duration)
    if type(media_path) ~= "string" or media_path == "" then
        return false
    end
    if not is_local(media_path) then
        return false
    end

    w = math.floor(tonumber(w) or 320)
    h = math.floor(tonumber(h) or 180)
    if w <= 0 or h <= 0 or w > 4096 or h > 4096 then
        return false
    end

    local step = 1
    if type(duration) == "number" and duration > 3600 then
        step = 4
    elseif type(duration) == "number" and duration > 1200 then
        step = 2
    end

    local t = tonumber(time_sec) or 0
    if t < 0 then
        t = 0
    end

    local bucket = math.floor(t / step + 0.5) * step
    local dir = ensure_cache_dir()
    local tag = hash_path(media_path)
    local key = tag .. "_" .. bucket .. "_" .. w .. "x" .. h
    local out_file = join(dir, key .. ".bgra")

    local req = {
        key = key,
        tag = tag,
        path = media_path,
        bucket = bucket,
        step = step,
        w = w,
        h = h,
        x = math.floor(tonumber(disp_x) or 0),
        y = math.floor(tonumber(disp_y) or 0),
        out_file = out_file,
        prio = true,
    }

    latest_key = key
    latest_tag = tag

    -- 1) 精确命中：内存索引即可，不做任何落盘探测
    local hit = index[key]
    if hit and hit.size == w * h * 4 then
        hit.used = tick()
        show(req)
        schedule_prefetch(req)
        return true
    end

    -- 2) 未命中：先用最近的已缓存帧顶上去，让卡片位置跟着鼠标走
    local _, near_path, near_d = nearest_cached(tag, w, h, bucket, NEAR_SNAP * step)
    if near_path then
        show({
            out_file = near_path, x = req.x, y = req.y, w = w, h = h,
            key = latest_key, tag = tag,
        })
    end

    -- 3) 排队抽取（最新交互请求优先，同时掐掉跑偏的在跑任务）
    if not index[key] then
        if inflight_by_key[key] then
            local inf = inflight_by_key[key]
            inf.prio = true
            inf.x = req.x
            inf.y = req.y
            inf.step = step
        else
            enqueue(req)
        end
        abort_superseded(req)
        pump()
    end
    -- 4) 首次悬停该文件：铺背景预热网格（空闲时才走，永不抢槽位）
    start_warm(req, duration)
    if pump_warm then
        pump_warm()
    end
    schedule_prefetch(req)
    return true
end

--- Move the visible overlay without re-extracting anything.
function M.move(disp_x, disp_y)
    if not shown then
        return false
    end

    local x = math.floor(tonumber(disp_x) or shown.x)
    local y = math.floor(tonumber(disp_y) or shown.y)
    if x == shown.x and y == shown.y then
        return false
    end

    if overlay_add(shown.out_file, x, y, shown.w, shown.h) then
        shown.x = x
        shown.y = y
        return true
    end

    return false
end

--- Remove the overlay (keeps the cache warm).
function M.hide()
    local ok, res, err = pcall(mp.command_native, {
        "overlay-remove",
        tostring(OVERLAY_ID),
    })
    shown = nil
    latest_key = nil
    latest_tag = nil

    -- 收起预览时把没意义的排队的抽取与预取一起取消，别继续烧 CPU
    if prefetch_timer then
        prefetch_timer:kill()
        prefetch_timer = nil
    end
    if warm_timer then
        pcall(function() warm_timer:kill() end)
        warm_timer = nil
    end
    warm_queue = {}
    queue = {}
    queued = {}
    for reqid, inf in pairs(inflight) do
        if not inf.prio then
            inf.aborted = true
            pcall(mp.abort_async_command, reqid)
        end
    end
    return ok and err == nil
end

--- Remove the overlay and delete every cached .bgra file.
function M.clear()
    M.hide()

    if warm_timer then
        warm_timer:kill()
        warm_timer = nil
    end
    warm_queue = {}
    warm_path = nil
    for reqid, inf in pairs(inflight) do
        inf.aborted = true
        pcall(mp.abort_async_command, reqid)
    end

    queue = {}
    queued = {}
    index = {}

    local dir = cache_dir
    if not dir then
        return
    end

    local entries = utils.readdir(dir, "files")
    if type(entries) ~= "table" then
        return
    end

    for _, name in ipairs(entries) do
        if type(name) == "string" and parse_cache_name(name) then
            os.remove(join(dir, name))
        end
    end
end

-- Introspection helpers (used by the verification script / views).
function M.overlay_id()
    return OVERLAY_ID
end

--- 测试钩子：替换真实抽取实现 fn(req, done)。done(success) 由调度器接管。
--- 传 nil 恢复默认（起 mpv 子进程）。仅供验证脚本使用。
function M._set_extractor(fn)
    extractor = fn
end

function M.stats()
    local count = 0
    for _ in pairs(index) do
        count = count + 1
    end
    return {
        cached = count,
        busy = running > 0,
        running = running,
        queued = #queue,
        slots = MAX_SLOTS,
        shown = shown ~= nil,
        shown_key = shown and shown.key or nil,
    }
end

function M.cache_path()
    return ensure_cache_dir()
end

function M.mpv_exe_path()
    if not mpv_exe then
        mpv_exe = resolve_exe()
    end
    return mpv_exe
end

return M
