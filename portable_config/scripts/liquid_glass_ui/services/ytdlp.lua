--[[
    liquid_glass_ui / services / ytdlp.lua

    yt-dlp 适配层：定位可执行文件、异步取 JSON 元数据、把"清晰度/章节/cookie"翻译成参数。

    为什么必须有 yt-dlp：YouTube 与哔哩哔哩的高清直链都需要签名/令牌，mpv 自带的
    ytdl_hook 也是调它；本项目不重复造轮子，只做"发现 + 参数 + UI"。

    API
      M.locate()                  -> path | nil        （portable_config/tools → exe 目录 → PATH）
      M.available()               -> bool
      M.probe(url, cb)            -> 异步；cb(meta|nil, err)
      M.qualities(meta)           -> { {height,format_id,qn,dr,fps,vcodec,tbr,label,note}, ... } 由高到低
      M.format_for(spec)          -> --ytdl-format 字符串（nil/"best"/number/{format_id,height,dr}）
      M.chapters(meta)            -> { {time,title}, ... }
      M.set_cookie_provider(fn)   -> fn() 返回 cookie 文件路径（由 bili_auth 注入，避免环依赖）
      M.resolve(url, height, cb)  -> 异步 --no-warnings -g；cb({video,audio}|nil, err)
      M.resolve_youtube(url, height, proxy_url, cb)
                                  -> 多客户端依次尝试（90s 总超时）
                                     cb({video_url,audio_url,user_agent,title,duration,qualities,chapters,meta}, nil)
      M._parse_meta_json(text)    -> meta（测试用）
      M._qualities_from(meta)     -> 同上（测试用）
]]

local mp = require("mp")
local utils = require("mp.utils")

local M = {}

local cached_path = nil          -- nil = 未查过；false = 查过且没找到
local cookie_provider = nil
local PROBE_TIMEOUT = 75

local function join(a, b)
    if not a or a == "" then return b end
    return (a:gsub("[/\\]+$", "")) .. "\\" .. b
end

local function dirname(p)
    if type(p) ~= "string" then return nil end
    return p:match("^(.*)[/\\][^/\\]+$")
end

local function file_exists(p)
    local info = utils.file_info(p)
    return info ~= nil and not info.is_dir
end

local function has_own_launcher(exe)
    if type(exe) ~= "string" or exe == "" then return false end
    local d = dirname(exe)
    if not d then return false end
    return file_exists(join(d, "yt-dlp-core.exe"))
end

local function expand(path)
    local ok, r = pcall(mp.command_native, { "expand-path", path })
    if ok and type(r) == "string" and not r:find("~~", 1, true) then
        return r
    end
    return nil
end

--- 依次尝试：~~/tools/yt-dlp.exe → exe 同级目录 → exe 的上级 → PATH
function M.locate()
    if cached_path == false then
        return nil                      -- 负缓存：where 只跑一次
    end
    if cached_path then
        return cached_path
    end

    local cands = {}
    -- 最高优先级：mpv 同级目录（项目根/便携目录放 yt-dlp.exe 的主场景）
    local exe_ytdlp = expand("~~exe_dir/yt-dlp.exe")
    if exe_ytdlp then cands[#cands + 1] = exe_ytdlp end
    local tools = expand("~~/tools/yt-dlp.exe")
    if tools then cands[#cands + 1] = tools end
    -- 最可靠的一条：让 mpv 自己按 config 搜索路径找（--no-config 下 ~~ 可能失效）
    local ok_cfg, cfg_tools = pcall(mp.find_config_file, "tools/yt-dlp.exe")
    if ok_cfg and type(cfg_tools) == "string" and cfg_tools ~= "" then
        cands[#cands + 1] = cfg_tools
    end
    local ok_cfg2, cfg_tools2 = pcall(mp.find_config_file, "tools\\yt-dlp.exe")
    if ok_cfg2 and type(cfg_tools2) == "string" and cfg_tools2 ~= "" then
        cands[#cands + 1] = cfg_tools2
    end
    -- --no-config 等场景下 ~~ 会退化成相对路径：用 cwd 的便携目录兜底
    local cwd = mp.get_property("working-directory")
    if type(cwd) == "string" and cwd ~= "" then
        cands[#cands + 1] = cwd .. "\\portable_config\\tools\\yt-dlp.exe"
        cands[#cands + 1] = cwd .. "\\tools\\yt-dlp.exe"
    end
    local exe = expand("~~exe_dir/mpv.exe")
    if exe then
        local d = dirname(exe)
        if d then
            cands[#cands + 1] = join(d, "yt-dlp.exe")
            cands[#cands + 1] = join(join(d, "tools"), "yt-dlp.exe")
            cands[#cands + 1] = join(join(d, "portable_config"), "tools\\yt-dlp.exe")
        end
    end
    cands[#cands + 1] = "yt-dlp.exe"

    for _, c in ipairs(cands) do
        if file_exists(c) then
            cached_path = c
            return c
        end
    end

    -- PATH 兜底：用 where 查一次（只查一次，结果缓存，含"没有"）
    local ok, res = pcall(mp.command_native, {
        name = "subprocess", playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = { "where", "yt-dlp.exe" },
    })
    if ok and type(res) == "table" and res.stdout then
        local first = tostring(res.stdout):match("([^\r\n]+)")
        if first and file_exists(first) then
            cached_path = first
            return first
        end
    end

    cached_path = false
    return nil
end

function M.available()
    return M.locate() ~= nil
end

function M.set_cookie_provider(fn)
    cookie_provider = fn
end

local function cookie_args()
    if type(cookie_provider) == "function" then
        local ok, path = pcall(cookie_provider)
        if ok and type(path) == "string" and file_exists(path) then
            return { "--cookies", path }
        end
    end
    return {}
end

--- 纯解析：给一段 yt-dlp -J 的输出，返回 table（测试用）
function M._parse_meta_json(text)
    if type(text) ~= "string" or text == "" then
        return nil
    end
    local ok, data = pcall(utils.parse_json, text)
    if ok and type(data) == "table" then
        return data
    end
    return nil
end

local function height_of(f)
    return tonumber(f.height) or 0
end

local function label_for(h)
    if h >= 4320 then return "4320p (8K)" end
    if h >= 2160 then return "2160p (4K)" end
    if h >= 1440 then return "1440p (2K)" end
    if h >= 1080 then return "1080p (FHD)" end
    if h >= 720 then return "720p (HD)" end
    if h >= 480 then return "480p" end
    if h >= 360 then return "360p" end
    return tostring(h) .. "p"
end

local function lower_of(v)
    if v == nil then return "" end
    return tostring(v):lower()
end

--- 判断一条 format 的动态范围：DV / HDR10 / HLG / HDR / SDR（纯函数，便于单测）
function M._detect_dr(f)
    if type(f) ~= "table" then
        return "SDR"
    end
    local qn = tonumber(f.quality)
    local vcodec = lower_of(f.vcodec)
    local drange = lower_of(f.dynamic_range)
    local fnote = lower_of(f.format_note)
    if qn == 126
        or vcodec:find("dvh1", 1, true) or vcodec:find("dvhe", 1, true)
        or drange:find("dolby", 1, true) or fnote:find("dolby", 1, true)
        or drange:find("dv", 1, true) or fnote:find("dv", 1, true) then
        return "DV"
    end
    if drange:find("hdr10", 1, true) then
        return "HDR10"
    end
    if drange:find("hlg", 1, true) or fnote:find("hlg", 1, true) then
        return "HLG"
    end
    if qn == 125 or drange:find("hdr", 1, true) or fnote:find("hdr", 1, true) then
        return "HDR"
    end
    return "SDR"
end

--- 哔哩哔哩清晰度（qn）代号 → 文案
local BILI_QN_LABELS = {
    [127] = "8K 超高清",
    [126] = "杜比视界",
    [125] = "HDR 真彩",
    [120] = "4K 超清",
    [116] = "1080P60",
    [112] = "1080P 高码率",
    [80] = "1080P",
    [64] = "720P",
    [32] = "480P",
    [16] = "360P",
}
M.BILI_QN_LABELS = BILI_QN_LABELS

--- 哔哩哔哩 qn → yt-dlp 格式选择器（带分辨率/帧率/动态范围偏好）
local BILI_QN_FORMATS = {
    [127] = "bv*[height<=4320]+ba/b[height<=4320]/bv*+ba/b",
    [126] = "bv*[height<=2160][dynamic_range^=DV]+ba/bv*[height<=2160]+ba/b[height<=2160]/bv*+ba/b",
    [125] = "bv*[height<=2160][dynamic_range^=HDR]+ba/bv*[height<=2160][dynamic_range^=HLG]+ba/bv*[height<=2160]+ba/b[height<=2160]/bv*+ba/b",
    [120] = "bv*[height<=2160]+ba/b[height<=2160]/bv*+ba/b",
    [116] = "bv*[height<=1080][fps>=50]+ba/b[height<=1080][fps>=50]/bv*[height<=1080]+ba/b[height<=1080]/bv*+ba/b",
    [112] = "bv*[height<=1080][fps<50]+ba/bv*[height<=1080]+ba/b[height<=1080]/bv*+ba/b",
    [80]  = "bv*[height<=1080]+ba/b[height<=1080]/bv*+ba/b",
    [64]  = "bv*[height<=720]+ba/b[height<=720]/bv*+ba/b",
    [32]  = "bv*[height<=480]+ba/b[height<=480]/bv*+ba/b",
    [16]  = "bv*[height<=360]+ba/b[height<=360]/bv*+ba/b",
}
M.BILI_QN_FORMATS = BILI_QN_FORMATS

local DR_RANK = { DV = 4, HDR10 = 3, HLG = 2, HDR = 2, SDR = 1 }

local function is_av01(f)
    return lower_of(f and f.vcodec):find("av01", 1, true) ~= nil
end

--- 同 key 内挑更优轨：优先非 av01（兼容性更好），再比 fps，再比 tbr
local function track_better(a, b)
    local aa, ba = is_av01(a), is_av01(b)
    if aa ~= ba then return ba end
    local af, bf = tonumber(a.fps) or 0, tonumber(b.fps) or 0
    if af ~= bf then return af > bf end
    local at, bt = tonumber(a.tbr) or 0, tonumber(b.tbr) or 0
    if at ~= bt then return at > bt end
    return tostring(a.format_id or "") > tostring(b.format_id or "")
end

--- 从元数据里归纳出可选清晰度（复合 key 去重、按高度/动态范围/清晰度/帧率/码率降序）。
--- 哔哩哔哩未登录时通常只到 480/720p。
function M._qualities_from(meta)
    local list = {}
    if type(meta) ~= "table" then
        return list
    end
    local formats = {}
    for _, f in ipairs(meta.formats or {}) do
        formats[#formats + 1] = f
    end
    if meta.requested_formats then
        for _, f in ipairs(meta.requested_formats) do
            formats[#formats + 1] = f
        end
    end

    local by_key, order = {}, {}
    for _, f in ipairs(formats) do
        if type(f) == "table" and (f.vcodec and f.vcodec ~= "none") then
            local h = height_of(f)
            if h > 0 then
                local qn = tonumber(f.quality)
                local dr = M._detect_dr(f)
                local fps = tonumber(f.fps) or 0
                local key, lbl
                if qn and BILI_QN_LABELS[qn] then
                    key = "qn_" .. tostring(qn)
                    lbl = BILI_QN_LABELS[qn]
                else
                    key = tostring(h) .. "_" .. dr
                    lbl = label_for(h)
                    if fps >= 48 then
                        lbl = lbl .. string.format(" %dfps", math.floor(fps + 0.5))
                    end
                    if dr ~= "SDR" then
                        lbl = lbl .. " · " .. dr
                    end
                end
                local entry = {
                    height = h,
                    format_id = tostring(f.format_id or ""),
                    qn = qn,
                    dr = dr,
                    fps = fps,
                    vcodec = tostring(f.vcodec or ""),
                    tbr = tonumber(f.tbr) or 0,
                    has_audio = (f.acodec ~= nil and f.acodec ~= "" and f.acodec ~= "none"),
                    label = lbl,
                    note = tostring(f.format_note or f.format_id or ""),
                }
                local prev = by_key[key]
                if not prev then
                    by_key[key] = entry
                    order[#order + 1] = key
                elseif track_better(f, {
                    vcodec = prev.vcodec, fps = prev.fps, tbr = prev.tbr, format_id = prev.format_id,
                }) then
                    by_key[key] = entry
                end
            end
        end
    end

    for _, key in ipairs(order) do
        list[#list + 1] = by_key[key]
    end

    table.sort(list, function(a, b)
        if a.height ~= b.height then return a.height > b.height end
        local ra, rb = DR_RANK[a.dr] or 1, DR_RANK[b.dr] or 1
        if ra ~= rb then return ra > rb end
        local qa, qb = tonumber(a.qn) or 0, tonumber(b.qn) or 0
        if qa ~= qb then return qa > qb end
        if a.fps ~= b.fps then return a.fps > b.fps end
        if a.tbr ~= b.tbr then return a.tbr > b.tbr end
        return tostring(a.format_id) < tostring(b.format_id)
    end)

    -- 哔哩哔哩：高于 720p 且最高档缺失时，提示可能需要登录（仅 B 站，YouTube 不触发）
    local extractor = lower_of(meta.extractor_key or meta.extractor)
    local webpage = lower_of(meta.webpage_url)
    local is_bili = extractor:find("bili", 1, true) ~= nil
        or webpage:find("bilibili", 1, true) ~= nil
    if is_bili then
        local top = list[1] and list[1].height or 0
        if top > 0 and top <= 720 then
            for i, q in ipairs(list) do
                if q.height >= 720 then
                    q.needs_login = true
                end
            end
        end
    end
    return list
end

function M.qualities(meta)
    return M._qualities_from(meta)
end

--- 清晰度 → --ytdl-format。spec 可以是 nil / "best" / number / { format_id, height, dr }。
function M.format_for(spec)
    if spec == nil or spec == "best" then
        return "bv*+ba/b"
    end
    local ts = type(spec)
    if ts == "number" then
        local h = math.floor(spec)
        return string.format("bv*[height<=%d]+ba/b[height<=%d]/bv*+ba/b", h, h)
    end
    if ts == "table" then
        if type(spec.format_id) == "string" and spec.format_id ~= "" then
            local h = tonumber(spec.height)
            if spec.has_audio == true then
                if h and h > 0 then
                    return string.format("%s/bv*[height<=%d]+ba/bv*+ba/b",
                        spec.format_id, math.floor(h))
                end
                return spec.format_id .. "/bv*+ba/b"
            end
            if h and h > 0 then
                return string.format("%s+ba/bv*[height<=%d]+ba/bv*+ba/b",
                    spec.format_id, math.floor(h))
            end
            return spec.format_id .. "+ba/bv*+ba/b"
        end
        local qn = tonumber(spec.qn)
        if qn ~= nil and BILI_QN_FORMATS[qn] ~= nil then
            return BILI_QN_FORMATS[qn]
        end
        local h = tonumber(spec.height)
        if h and h > 0 then
            return M.format_for(h)
        end
        return "bv*+ba/b"
    end
    local n = tonumber(spec)
    if n == nil then
        return "bv*+ba/b"
    end
    local h = math.floor(n)
    return string.format("bv*[height<=%d]+ba/b[height<=%d]/bv*+ba/b", h, h)
end

--- 元数据里的章节（yt-dlp 的 chapters 与 mpv 一样是秒 + 标题）
function M.chapters(meta)
    local out = {}
    if type(meta) ~= "table" or type(meta.chapters) ~= "table" then
        return out
    end
    for _, c in ipairs(meta.chapters) do
        local t = tonumber(c.start_time) or 0
        local title = tostring(c.title or "")
        if title == "" then
            title = string.format("章节 %02d", #out + 1)
        end
        out[#out + 1] = { time = t, title = title }
    end
    table.sort(out, function(a, b) return a.time < b.time end)
    return out
end

--- 项目内的缓存目录（可写、随项目移动）
local function cache_dir()
    local ok, cfg = pcall(mp.find_config_file, ".")
    local base = (ok and type(cfg) == "string" and cfg ~= "") and cfg or nil
    if not base then
        local cwd = mp.get_property("working-directory")
        if type(cwd) == "string" and cwd ~= "" then
            base = cwd .. "\\portable_config"
        end
    end
    if not base then
        return nil
    end
    base = base:gsub("[/\\\\]+$", ""):gsub("[/\\\\]%.$", ""):gsub("/", "\\")
    local c = base .. "\\cache"
    local info = utils.file_info(c)
    if not (info and info.is_dir) then
        pcall(mp.command_native, {
            name = "subprocess", playback_only = false,
            capture_stdout = true, capture_stderr = true,
            args = { "cmd", "/c", "mkdir", c },
        })
    end
    return c
end

--- yt-dlp 的临时目录（PyInstaller 解压用）
function M.temp_dir()
    local c = cache_dir()
    if not c then return nil end
    local d = c .. "\\ytdlp_tmp"
    local info = utils.file_info(d)
    if not (info and info.is_dir) then
        pcall(mp.command_native, {
            name = "subprocess", playback_only = false,
            capture_stdout = true, capture_stderr = true,
            args = { "cmd", "/c", "mkdir", d },
        })
    end
    return d
end

--- 生成（并返回）.cmd 包装器：把 TEMP/TMP/TMPDIR 钉到项目内目录再调用 yt-dlp。
--- 为什么必须要它：PyInstaller 版 yt-dlp 启动要解压到 %TEMP%，用户机器的 %TEMP%
--- 可能为空或不存在（实测 [PYI-xxxx:ERROR] Could not create temporary directory），
--- 而 Lua 无法修改 mpv 进程自己的环境变量，只能靠这层 cmd 转发。
local function wrapper_path()
    local c = cache_dir()
    if not c then return nil end
    local d = M.temp_dir() or c
    local exe = (M.locate() or "yt-dlp.exe"):gsub("/", "\\")
    local script = c .. "\\lg_ytdlp_wrap.cmd"
    local f = io.open(script, "wb")
    if not f then
        return nil
    end
    f:write("@echo off\r\n")
    f:write('set "TEMP=' .. d .. '"\r\n')
    f:write('set "TMP=' .. d .. '"\r\n')
    f:write('set "TMPDIR=' .. d .. '"\r\n')
    f:write('"' .. exe .. '" %*\r\n')
    f:close()
    return script
end

--- 是不是我们自己的 yt-dlp.exe（这种直接 spawn：cmd 会吞 % 并破坏引号）
local function is_ytdlp_exe(p)
    if type(p) ~= "string" or p == "" then return false end
    local base = p:match("([^/\\]+)$") or p
    return base:lower() == "yt-dlp.exe"
end

local function run_ytdlp(ytdlp_args, cb)
    local exe = M.locate()
    if not exe then
        if cb then cb(false, { stdout = "", stderr = "yt-dlp-missing" }) end
        return false
    end
    local args
    if is_ytdlp_exe(exe) then
        -- 直接起 exe：不经过 cmd /c 包装脚本
        args = { exe }
    else
        local script = wrapper_path()
        if script then
            args = { "cmd", "/c", (tostring(script):find("%s") and ("\"" .. tostring(script) .. "\"") or tostring(script)) }
        else
            args = { exe }
        end
    end
    for _, a in ipairs(ytdlp_args) do
        args[#args + 1] = a
    end
    local ok, handle = pcall(mp.command_native_async, {
        name = "subprocess", playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = args,
    }, cb)
    return ok, handle
end

function M.run(ytdlp_args, cb)
    return run_ytdlp(ytdlp_args, cb)
end

--- YouTube 通用网络参数：所有 YouTube 的 yt-dlp 调用都必须带上
local YT_NET_ARGS = { "--socket-timeout", "10", "--retries", "2", "--extractor-retries", "1" }

local function append_args(dst, src)
    for _, a in ipairs(src) do
        dst[#dst + 1] = a
    end
end

local function is_youtube_url(url)
    if type(url) ~= "string" then return false end
    local host = url:match("^%a[%w+.-]*://([^/]+)") or url:match("^([^/:]+)")
    host = tostring(host or ""):lower():gsub(":%d+$", ""):gsub("^www%.", "")
    return host == "youtube.com" or host:match("%.youtube%.com$") ~= nil
        or host == "youtu.be" or host == "youtube-nocookie.com"
end

local function is_bilibili_url(url)
    if type(url) ~= "string" then return false end
    local host = url:match("^%a[%w+.-]*://([^/]+)") or url:match("^([^/:]+)")
    host = tostring(host or ""):lower():gsub(":%d+$", ""):gsub("^www%.", "")
    return host == "bilibili.com" or host:match("%.bilibili%.com$") ~= nil
        or host == "b23.tv" or host == "bili2233.cn"
end

--- 让 %TEMP% 真实可写（缺了就补建）。主要给 mpv 自带 ytdl_hook 用。
function M.ensure_temp_dir()
    local tmp = os.getenv("TEMP") or os.getenv("TMP")
    if not tmp or tmp == "" then
        return false, "no-temp"
    end
    local info = utils.file_info(tmp)
    if info and info.is_dir then
        return true, tmp
    end
    pcall(mp.command_native, {
        name = "subprocess", playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = { "cmd", "/c", "mkdir", tmp },
    })
    info = utils.file_info(tmp)
    return (info and info.is_dir) and true or false, tmp
end

--- 异步探测：yt-dlp -J --no-warnings --no-playlist [--cookies f] -- <url>
function M.probe(url, cb, opts)
    local exe = M.locate()
    if not exe then
        if cb then cb(nil, "yt-dlp-missing") end
        return false
    end
    if type(url) ~= "string" or url == "" then
        if cb then cb(nil, "bad-url") end
        return false
    end
    opts = opts or {}

    local args = { "-J", "--no-warnings", "--no-playlist", "--no-progress" }
    if is_youtube_url(url) then
        append_args(args, YT_NET_ARGS)
        if type(opts.proxy_url) == "string" and opts.proxy_url ~= "" then
            args[#args + 1] = "--proxy"
            args[#args + 1] = opts.proxy_url
        end
    elseif is_bilibili_url(url) then
        args[#args + 1] = "--proxy"
        args[#args + 1] = ""
        for _, a in ipairs(cookie_args()) do
            args[#args + 1] = a
        end
    end
    args[#args + 1] = "--"
    args[#args + 1] = url

    local done = false
    local cur_handle = nil
    local timer = nil
    local function finish(meta, err)
        if done then return end
        done = true
        if timer then
            local t = timer
            timer = nil
            pcall(function() t:kill() end)
        end
        if cb then cb(meta, err) end
    end

    local ok, handle = run_ytdlp(args, function(success, res, err)
        if done then return end
        if not success then
            local err_text = type(res) == "table" and tostring(res.stderr or "") or ""
            finish(nil, err_text ~= "" and err_text:sub(1, 200) or tostring(err or "probe-failed"))
            return
        end
        local out = type(res) == "table" and res.stdout or ""
        local meta = M._parse_meta_json(out)
        if meta then
            finish(meta, nil)
        else
            local e = type(res) == "table" and tostring(res.stderr or "") or ""
            finish(nil, "parse-failed" .. (e ~= "" and (": " .. e:sub(1, 160)) or ""))
        end
    end)

    if not ok then
        finish(nil, "spawn-failed")
        return false
    end
    cur_handle = handle
    if done then return false end

    timer = mp.add_timeout(PROBE_TIMEOUT, function()
        if done then return end
        if handle ~= nil then
            pcall(mp.abort_async_command, handle)
        end
        finish(nil, "timeout")
    end)
    return function()
        if done then return end
        done = true
        if timer then
            local t = timer
            timer = nil
            pcall(function() t:kill() end)
        end
        if cur_handle ~= nil then
            local h = cur_handle
            cur_handle = nil
            pcall(mp.abort_async_command, h)
        end
    end
end

--- 解析直链：yt-dlp -g（走包装器，TEMP 已钉到可写目录）。
--- 返回 cb({ video = url, audio = url|nil }, nil) 或 cb(nil, err)。
--- 这样就不必依赖 mpv 自带 ytdl_hook 调 yt-dlp——某些机器上 PyInstaller 版
--- yt-dlp 在 hook 的进程环境里无法创建临时目录，会直接失败（用户实测）。
function M.resolve(url, height, cb)
    if type(url) ~= "string" or url == "" then
        if cb then cb(nil, "bad-url") end
        return false
    end
    local args = { "--no-warnings", "--no-playlist", "-g",
                   "-f", M.format_for(height or "best") }
    if is_youtube_url(url) then
        append_args(args, YT_NET_ARGS)
    elseif is_bilibili_url(url) then
        args[#args + 1] = "--proxy"
        args[#args + 1] = ""
        for _, a in ipairs(cookie_args()) do
            args[#args + 1] = a
        end
    end
    args[#args + 1] = "--"
    args[#args + 1] = url

    local done = false
    local cur_handle = nil
    local timer = nil
    local function finish(res, err)
        if done then return end
        done = true
        if timer then
            local t = timer
            timer = nil
            pcall(function() t:kill() end)
        end
        if cb then cb(res, err) end
    end

    local ok, handle = run_ytdlp(args, function(success, res)
        if done then return end
        local out = (success and type(res) == "table") and tostring(res.stdout or "") or ""
        local err = (type(res) == "table") and tostring(res.stderr or "") or ""
        local urls = {}
        for line in out:gmatch("[^\r\n]+") do
            if line:match("^https?://") then urls[#urls + 1] = line end
        end
        if #urls == 0 then
            finish(nil, err ~= "" and err:sub(1, 200) or "no-url")
            return
        end
        finish({ video = urls[1], audio = urls[2] }, nil)
    end)

    if not ok then
        finish(nil, "spawn-failed")
        return false
    end
    cur_handle = handle
    if done then return false end
    timer = mp.add_timeout(30, function()
        if done then return end
        if handle ~= nil then
            pcall(mp.abort_async_command, handle)
        end
        finish(nil, "timeout")
    end)
    return function()
        if done then return end
        done = true
        if timer then
            local t = timer
            timer = nil
            pcall(function() t:kill() end)
        end
        if cur_handle ~= nil then
            local h = cur_handle
            cur_handle = nil
            pcall(mp.abort_async_command, h)
        end
    end
end

-- ------------------------------------------------- YouTube 多客户端解析

--- 检测本机已安装的浏览器（用于 --cookies-from-browser 回退）
local function detect_yt_browsers()
    local out = {}
    local defs = {
        { key = "firefox", env = "APPDATA", sub = "\\Mozilla\\Firefox\\Profiles" },
        { key = "edge", env = "LOCALAPPDATA", sub = "\\Microsoft\\Edge\\User Data" },
        { key = "chrome", env = "LOCALAPPDATA", sub = "\\Google\\Chrome\\User Data" },
    }
    for _, d in ipairs(defs) do
        local base = os.getenv(d.env)
        if type(base) == "string" and base ~= "" then
            local ok, info = pcall(utils.file_info, base .. d.sub)
            if ok and info and info.is_dir then
                out[#out + 1] = d.key
            end
        end
    end
    return out
end

local YT_DETECTED_BROWSERS = detect_yt_browsers()

--- 依次尝试的客户端参数（tv_embedded / android_vr 已被 yt-dlp 移除，禁止使用）
--- 有已安装浏览器时：default → cookie:<首个浏览器> → mweb → web_safari → 其它浏览器 cookie
local function build_yt_resolve_clients()
    local list = {}
    local function add(args, key)
        list[#list + 1] = { args = args, key = key }
    end
    add({}, "default")
    if #YT_DETECTED_BROWSERS > 0 then
        local first = YT_DETECTED_BROWSERS[1]
        add({ "--cookies-from-browser", first }, "cookie:" .. first)
        add({ "--extractor-args", "youtube:player_client=mweb" }, "mweb")
        add({ "--extractor-args", "youtube:player_client=web_safari" }, "web_safari")
        for i = 2, #YT_DETECTED_BROWSERS do
            local b = YT_DETECTED_BROWSERS[i]
            add({ "--cookies-from-browser", b }, "cookie:" .. b)
        end
    else
        add({ "--extractor-args", "youtube:player_client=mweb" }, "mweb")
        add({ "--extractor-args", "youtube:player_client=web_safari" }, "web_safari")
        add({ "--cookies-from-browser", "firefox" }, "cookie:firefox")
    end
    return list
end

local YT_RESOLVE_CLIENTS = build_yt_resolve_clients()

local last_yt_client_key = nil          -- 上一次成功的客户端 key（粘性复用，按 key 匹配）
local client_state_loaded = false

local function index_of_client_key(key)
    if type(key) ~= "string" or key == "" then return nil end
    for i, c in ipairs(YT_RESOLVE_CLIENTS) do
        if c.key == key then return i end
    end
    return nil
end

local function yt_client_key_file()
    local c = cache_dir()
    if not c then return nil end
    return c .. "\\lg_yt_client.txt"
end

local function load_last_yt_client_key()
    local path = yt_client_key_file()
    if not path then return end
    local f = io.open(path, "rb")
    if not f then return end
    local key = f:read("*l")
    f:close()
    if type(key) == "string" then
        key = key:gsub("^%s+", ""):gsub("%s+$", "")
        if index_of_client_key(key) then
            last_yt_client_key = key
        end
    end
end

local function ensure_client_state()
    if client_state_loaded then return end
    client_state_loaded = true
    pcall(load_last_yt_client_key)
end

local function save_last_yt_client_key(key)
    if type(key) ~= "string" or key == "" then return end
    local path = yt_client_key_file()
    if not path then return end
    local ok, f = pcall(io.open, path, "wb")
    if ok and f then
        pcall(f.write, f, key .. "\n")
        pcall(f.close, f)
    end
end

local function default_sub_client_key()
    if type(last_yt_client_key) == "string" and index_of_client_key(last_yt_client_key) then
        return last_yt_client_key
    end
    for _, b in ipairs(YT_DETECTED_BROWSERS) do
        local k = "cookie:" .. b
        if index_of_client_key(k) then
            return k
        end
    end
    return "default"
end

--- 粘性优先的客户端尝试顺序：sticky 在前，其余按表顺序兜底
local function ordered_client_indices(sticky_idx)
    local order = {}
    if sticky_idx and YT_RESOLVE_CLIENTS[sticky_idx] then
        order[#order + 1] = sticky_idx
        for i = 1, #YT_RESOLVE_CLIENTS do
            if i ~= sticky_idx then
                order[#order + 1] = i
            end
        end
    else
        for i = 1, #YT_RESOLVE_CLIENTS do
            order[#order + 1] = i
        end
    end
    return order
end

local YT_RESOLVE_TIMEOUT = 90
local YT_CLIENT_TIMEOUT = 28
local YT_RESOLVE_FMT_FALLBACK = "bv*[height<=1080]+ba/b[height<=1080]/bv*+ba/b"

--- 15 分钟元数据缓存：key = 规范化 URL
local YT_META_TTL = 900
local YT_META_CACHE_MAX = 32
local yt_meta_cache = {}

local function cache_put_meta(url, entry)
    local now = os.time()
    for k, v in pairs(yt_meta_cache) do
        local fetched = type(v) == "table" and (tonumber(v.fetched_at) or 0) or 0
        if (now - fetched) >= YT_META_TTL then
            yt_meta_cache[k] = nil
        end
    end
    yt_meta_cache[url] = entry
    local count = 0
    for _ in pairs(yt_meta_cache) do count = count + 1 end
    while count > YT_META_CACHE_MAX do
        local oldest_key, oldest_at = nil, nil
        for k, v in pairs(yt_meta_cache) do
            if k ~= url then
                local t = (type(v) == "table" and tonumber(v.fetched_at)) or 0
                if oldest_key == nil or t < oldest_at then
                    oldest_key = k
                    oldest_at = t
                end
            end
        end
        if oldest_key == nil then
            for k, v in pairs(yt_meta_cache) do
                local t = (type(v) == "table" and tonumber(v.fetched_at)) or 0
                if oldest_key == nil or t < oldest_at then
                    oldest_key = k
                    oldest_at = t
                end
            end
        end
        if oldest_key == nil then break end
        yt_meta_cache[oldest_key] = nil
        count = count - 1
    end
end

--- 风控 / 格式类报错：命中就换下一个客户端
local YT_BLOCK_HINTS = {
    "not a bot",
    "Sign in",
    "Requested format is not available",
    "page needs to be reloaded",
}

local function ua_of(f)
    if type(f) ~= "table" then return nil end
    local h = f.http_headers
    if type(h) ~= "table" then return nil end
    return h["User-Agent"] or h["user-agent"]
end

--- requested_formats 两项 → video/audio；否则退回视频 url 或 meta.url
local function pick_resolve_urls(meta)
    local video_url, audio_url
    local rf = meta.requested_formats
    if type(rf) == "table" then
        local f1, f2 = rf[1], rf[2]
        if type(f1) == "table" then
            video_url = f1.url
        end
        if type(f2) == "table" and f2.url then
            audio_url = f2.url
        end
    end
    if type(video_url) ~= "string" then
        video_url = meta.url
    end
    return video_url, audio_url
end

-- ------------------------------------------------- YouTube 字幕提取

--- 从 yt-dlp 字幕条目里挑 vtt（优先）或 json3
local function pick_vtt_or_json3(list)
    if type(list) ~= "table" then return nil end
    local vtt, json3
    for _, e in ipairs(list) do
        if type(e) == "table" and type(e.url) == "string" and e.url ~= "" then
            local ext = tostring(e.ext or ""):lower()
            if ext == "vtt" and not vtt then
                vtt = e
            elseif ext == "json3" and not json3 then
                json3 = e
            end
        end
    end
    if vtt then return vtt, "vtt" end
    if json3 then return json3, "json3" end
    return nil
end

local SUB_LANG_PRIORITY = {
    ["zh-Hans"] = 3, ["zh-Hant"] = 4, ["zh-CN"] = 5, ["zh-TW"] = 6,
    ["en"] = 7, ["ja"] = 8, ["ko"] = 9,
}

local function sub_lang_priority(key, meta_lang, is_auto)
    if is_auto and key:match("%-orig$") then return 1 end
    if meta_lang and key == meta_lang then return 2 end
    if SUB_LANG_PRIORITY[key] then return SUB_LANG_PRIORITY[key] end
    return 100
end

--- 把 meta.subtitles / meta.automatic_captions 归一成 UI 可用的字幕列表
function M.extract_youtube_subtitles(meta)
    local out, seen = {}, {}
    if type(meta) ~= "table" then
        return out
    end
    local meta_ua = ua_of(meta)
    local meta_lang = type(meta.language) == "string" and meta.language or nil

    local function collect(dict, is_auto)
        if type(dict) ~= "table" then return end
        local keys = {}
        for k, v in pairs(dict) do
            if type(k) == "string" and k ~= "" and k ~= "live_chat" and type(v) == "table" then
                keys[#keys + 1] = k
            end
        end
        table.sort(keys, function(a, b)
            local pa = sub_lang_priority(a, meta_lang, is_auto)
            local pb = sub_lang_priority(b, meta_lang, is_auto)
            if pa ~= pb then return pa < pb end
            return a < b
        end)
        for _, key in ipairs(keys) do
            if not seen[key] then
                local entry, ext = pick_vtt_or_json3(dict[key])
                if entry then
                    seen[key] = true
                    local label = entry.name
                    if type(label) ~= "string" or label == "" then
                        label = key
                    end
                    out[#out + 1] = {
                        id = key,
                        lang = key,
                        label = label,
                        auto = is_auto,
                        url = entry.url,
                        ext = ext,
                        ua = ua_of(entry) or meta_ua,
                    }
                end
            end
        end
    end

    collect(meta.subtitles, false)              -- 人工字幕优先（同名语言去重）
    collect(meta.automatic_captions, true)
    return out
end

-- ------------------------------------------------- YouTube 元数据缓存 / 直链选择

local function format_protocol_rank(f, is_live)
    local p = tostring(f.protocol or ""):lower()
    if is_live then
        if p:find("m3u8", 1, true) then return 3 end
        if p == "https" or p == "http" then return 2 end
        return 1
    end
    if p == "https" or p == "http" then return 3 end
    if p:find("m3u8", 1, true) then return 2 end
    return 1
end

local function format_better(a, b, audio_side, is_live)
    local ah, bh = height_of(a), height_of(b)
    if ah ~= bh then return ah > bh end
    if not is_live then
        local aa, ba = is_av01(a), is_av01(b)
        if aa ~= ba then return ba end
    end
    local ap, bp = format_protocol_rank(a, is_live), format_protocol_rank(b, is_live)
    if ap ~= bp then return ap > bp end
    local abr = tonumber(audio_side and (a.abr or a.tbr) or (a.tbr or a.vbr)) or 0
    local bbr = tonumber(audio_side and (b.abr or b.tbr) or (b.tbr or b.vbr)) or 0
    if abr ~= bbr then return abr > bbr end
    return tostring(a.format_id or "") > tostring(b.format_id or "")
end

--- 从 meta.formats 里选出 video_url / audio_url / user_agent
--- spec 兼容 nil / number / { format_id, height, dr }
local function select_formats_from_meta(meta, spec, is_live)
    if type(meta) ~= "table" then return nil, nil, nil end
    local formats = meta.formats
    if type(formats) ~= "table" or #formats == 0 then
        if type(meta.url) == "string" and meta.url ~= "" then
            return meta.url, nil, ua_of(meta)
        end
        return nil, nil, nil
    end

    local spec_id, h, want_dr
    if type(spec) == "table" then
        if type(spec.format_id) == "string" and spec.format_id ~= "" then
            spec_id = spec.format_id
        end
        h = tonumber(spec.height)
        if type(spec.dr) == "string" and spec.dr ~= "" then
            want_dr = spec.dr
        end
    else
        h = tonumber(spec)
    end
    local limit = h or (is_live and 1080 or nil)

    -- 指定 format_id 时先精确命中（直播不使用该路径）
    if spec_id and not is_live then
        local target, best_audio = nil, nil
        for _, f in ipairs(formats) do
            if type(f) == "table" and type(f.url) == "string" and f.url ~= "" then
                local v_ok = (f.vcodec ~= nil and f.vcodec ~= "none")
                local a_ok = (f.acodec ~= nil and f.acodec ~= "none")
                if v_ok and tostring(f.format_id) == spec_id then
                    if not target or format_better(f, target, false, is_live) then
                        target = f
                    end
                elseif a_ok and not v_ok then
                    if not best_audio or format_better(f, best_audio, true, is_live) then
                        best_audio = f
                    end
                end
            end
        end
        if target then
            local is_muxed = (target.acodec ~= nil and target.acodec ~= "" and target.acodec ~= "none")
            local extra_audio = (not is_muxed and best_audio) and best_audio.url or nil
            return target.url, extra_audio, ua_of(target) or ua_of(meta)
        end
    end

    local function scan(max_h, dr_filter)
        local best_combined, best_video, best_audio = nil, nil, nil
        for _, f in ipairs(formats) do
            if type(f) == "table" and type(f.url) == "string" and f.url ~= "" then
                local fh = height_of(f)
                local v_ok = (f.vcodec ~= nil and f.vcodec ~= "none")
                local a_ok = (f.acodec ~= nil and f.acodec ~= "none")
                local under = (max_h == nil) or (fh <= max_h)
                if dr_filter ~= nil and v_ok then
                    under = under and (M._detect_dr(f) == dr_filter)
                end
                if under then
                    if v_ok and fh > 0 then
                        if a_ok then
                            if not best_combined or format_better(f, best_combined, false, is_live) then
                                best_combined = f
                            end
                        else
                            if not best_video or format_better(f, best_video, false, is_live) then
                                best_video = f
                            end
                        end
                    elseif a_ok and not v_ok then
                        if not best_audio or format_better(f, best_audio, true, is_live) then
                            best_audio = f
                        end
                    end
                end
            end
        end
        return best_combined, best_video, best_audio
    end

    local bc, bv, ba = nil, nil, nil
    if want_dr then
        bc, bv, ba = scan(limit, want_dr)
    end
    if not bc and not bv then
        bc, bv, ba = scan(limit)        -- 动态范围没命中时退回纯高度
    end
    if not bc and not bv and limit ~= nil then
        bc, bv, ba = scan(nil)          -- 没有 <= height 的档位时退到全量
    end

    if is_live then
        if bc then
            return bc.url, nil, ua_of(bc) or ua_of(meta)
        end
        if bv then
            return bv.url, ba and ba.url or nil, ua_of(bv) or ua_of(meta)
        end
        return nil, nil, nil
    end
    if bv then
        return bv.url, ba and ba.url or nil, ua_of(bv) or ua_of(meta)
    end
    if bc then
        return bc.url, nil, ua_of(bc) or ua_of(meta)
    end
    return nil, nil, nil
end

local function url_expire_ts(url)
    if type(url) ~= "string" then return nil end
    local e = url:match("[?&]expire=(%d+)") or url:match("/expire/(%d+)")
    return tonumber(e)
end

--- 15 分钟缓存命中时立即返回直链结果（未命中 / 已过期返回 nil）
--- spec 兼容 nil / number / { format_id, height, dr }
function M.resolve_youtube_cached(url, spec)
    if type(url) ~= "string" or url == "" then
        return nil
    end
    local entry = yt_meta_cache[url]
    if type(entry) ~= "table" then
        return nil
    end
    local now = os.time()
    local fetched_at = tonumber(entry.fetched_at) or 0
    if (now - fetched_at) >= YT_META_TTL then
        yt_meta_cache[url] = nil
        return nil
    end
    local is_live = entry.is_live == true
    local video_url, audio_url, sel_ua = select_formats_from_meta(entry.meta, spec, is_live)
    if type(video_url) ~= "string" or video_url == "" then
        return nil
    end
    local function url_fresh(u)
        if type(u) ~= "string" or u == "" then return false end
        local exp = url_expire_ts(u)
        if exp and (exp - now) <= 120 then return false end
        return true
    end
    if not url_fresh(video_url) then
        yt_meta_cache[url] = nil
        return nil
    end
    if audio_url ~= nil and audio_url ~= "" then
        if not url_fresh(audio_url) then
            yt_meta_cache[url] = nil
            return nil
        end
    else
        audio_url = nil
    end
    local meta = entry.meta
    return {
        video_url = video_url,
        audio_url = audio_url,
        user_agent = sel_ua or entry.user_agent or ua_of(meta),
        title = meta.title,
        duration = meta.duration,
        qualities = entry.qualities or M._qualities_from(meta),
        chapters = entry.chapters or M.chapters(meta),
        subtitles = entry.subtitles or M.extract_youtube_subtitles(meta),
        is_live = is_live,
        meta = meta,
        cached = true,
    }
end

--- 解析 YouTube 直链（含音频轨与 UA），失败自动换客户端重试。
--- opts = { is_live = true } 时优先生成单 URL 的 HLS 格式。
--- spec 兼容 nil / number / { format_id, height, dr }
--- cb({ video_url, audio_url, user_agent, title, duration, qualities, chapters, subtitles, is_live, meta }, nil)
--- 或 cb(nil, err)
function M.resolve_youtube(url, spec, proxy_url, cb, opts)
    if type(url) ~= "string" or url == "" then
        if cb then cb(nil, "bad-url") end
        return false
    end
    local exe = M.locate()
    if not exe then
        if cb then cb(nil, "yt-dlp-missing") end
        return false
    end
    opts = opts or {}
    ensure_client_state()

    local hnum = tonumber(spec)
    if hnum == nil and type(spec) == "table" then
        hnum = tonumber(spec.height)
    end
    local fmt
    if opts.is_live == true then
        local h = (hnum and hnum > 0) and math.floor(hnum) or 1080
        fmt = string.format("b[height<=%d]/bv*[height<=%d]+ba/b", h, h)
    elseif type(spec) == "table" then
        fmt = M.format_for(spec)
    elseif tonumber(spec) then
        fmt = M.format_for(tonumber(spec))
    else
        fmt = YT_RESOLVE_FMT_FALLBACK
    end

    local done = false
    local cur_handle = nil
    local total_timer = nil
    local client_timer = nil
    local attempt = 0
    local any_started = false

    local function kill_handle()
        if cur_handle ~= nil then
            local h = cur_handle
            cur_handle = nil
            pcall(mp.abort_async_command, h)
        end
    end

    local function clear_client_timer()
        if client_timer then
            local t = client_timer
            client_timer = nil
            pcall(function() t:kill() end)
        end
    end

    local function clear_total_timer()
        if total_timer then
            local t = total_timer
            total_timer = nil
            pcall(function() t:kill() end)
        end
    end

    local function finish(res, err)
        if done then return end
        done = true
        clear_client_timer()
        clear_total_timer()
        kill_handle()
        if cb then cb(res, err) end
    end

    -- 总超时：任何一个客户端卡死都不至于挂住 UI；同时终止在跑的子进程
    total_timer = mp.add_timeout(YT_RESOLVE_TIMEOUT, function()
        if done then return end
        kill_handle()
        finish(nil, "timeout")
    end)

    local order = ordered_client_indices(index_of_client_key(last_yt_client_key))
    local pos = 0
    local last_err = "resolve-failed"

    local function try_next()
        if done then return end
        clear_client_timer()
        pos = pos + 1
        local idx = order[pos]
        if not idx then
            finish(nil, last_err)
            return
        end
        local client = YT_RESOLVE_CLIENTS[idx]
        attempt = attempt + 1
        local my_attempt = attempt

        local args = { "-j", "--no-warnings", "--no-playlist", "--no-progress" }
        if has_own_launcher(exe) then
            args[#args + 1] = "--lg-single"
        end
        args[#args + 1] = "-f"
        args[#args + 1] = fmt
        append_args(args, YT_NET_ARGS)
        if type(proxy_url) == "string" and proxy_url ~= "" then
            args[#args + 1] = "--proxy"
            args[#args + 1] = proxy_url
        end
        append_args(args, client.args)
        args[#args + 1] = "--"          -- --extractor-args 必须在 -- 之前，之后只留 URL
        args[#args + 1] = url

        cur_handle = nil
        local spawned, handle = run_ytdlp(args, function(success, res)
            if done or my_attempt ~= attempt then return end
            clear_client_timer()
            cur_handle = nil
            local r = (type(res) == "table") and res or {}
            local out = success and tostring(r.stdout or "") or ""
            local err_text = tostring(r.stderr or "")
            local meta = out ~= "" and M._parse_meta_json(out) or nil

            local blocked_hint = nil
            for _, hint in ipairs(YT_BLOCK_HINTS) do
                if err_text:find(hint, 1, true) then
                    blocked_hint = hint
                    break
                end
            end

            if success and type(meta) == "table" then
                local video_url, audio_url = pick_resolve_urls(meta)
                if type(video_url) == "string" and video_url:match("^https?://") then
                    local rf = meta.requested_formats
                    local user_agent = ua_of(type(rf) == "table" and rf[1] or nil) or ua_of(meta)
                    local is_live = (meta.is_live == true or meta.live_status == "is_live")
                    local subtitles = M.extract_youtube_subtitles(meta)
                    local qualities = M._qualities_from(meta)
                    local chapters = M.chapters(meta)
                    last_yt_client_key = client.key
                    save_last_yt_client_key(client.key)
                    cache_put_meta(url, {
                        meta = meta,
                        user_agent = user_agent,
                        qualities = qualities,
                        chapters = chapters,
                        subtitles = subtitles,
                        is_live = is_live,
                        fetched_at = os.time(),
                    })
                    finish({
                        video_url = video_url,
                        audio_url = audio_url,
                        user_agent = user_agent,
                        title = meta.title,
                        duration = meta.duration,
                        qualities = qualities,
                        chapters = chapters,
                        subtitles = subtitles,
                        is_live = is_live,
                        meta = meta,
                    }, nil)
                    return
                end
                last_err = blocked_hint and ("blocked: " .. blocked_hint) or "no-valid-url"
            else
                if err_text ~= "" then
                    last_err = blocked_hint and ("blocked: " .. blocked_hint) or err_text:sub(1, 200)
                else
                    last_err = blocked_hint and ("blocked: " .. blocked_hint) or "resolve-failed"
                end
            end
            try_next()
        end)

        if not spawned then
            last_err = "spawn-failed"
            try_next()
            return
        end
        any_started = true
        if done or my_attempt ~= attempt then
            return
        end
        cur_handle = handle
        client_timer = mp.add_timeout(YT_CLIENT_TIMEOUT, function()
            if done or my_attempt ~= attempt then return end
            clear_client_timer()
            kill_handle()
            if done or my_attempt ~= attempt then return end
            last_err = "timeout"
            try_next()
        end)
    end

    try_next()
    if not any_started then
        return false
    end
    return function()
        if done then return end
        done = true
        clear_client_timer()
        clear_total_timer()
        kill_handle()
    end
end

-- ------------------------------------------------- YouTube 字幕拉取

local sub_seq = 0

local function list_dir_names(dir)
    local out = {}
    if type(utils.readdir) == "function" then
        local ok, files = pcall(utils.readdir, dir)
        if ok and type(files) == "table" then
            return files
        end
    end
    local p = io.popen('dir /b "' .. tostring(dir):gsub("/", "\\") .. '" 2>nul')
    if p then
        for line in p:lines() do
            out[#out + 1] = line
        end
        p:close()
    end
    return out
end

local function find_subtitle_file(out_dir, prefix)
    local names = list_dir_names(out_dir)
    local found, found_ext = nil, nil
    for _, name in ipairs(names) do
        if type(name) == "string" and name:sub(1, #prefix) == prefix then
            local ext = name:match("%.(%w+)$")
            if ext == "vtt" or ext == "json3" then
                found = name
                found_ext = ext
                break
            end
        end
    end
    if not found then
        return nil, nil
    end
    local dir = tostring(out_dir):gsub("[/\\]+$", "")
    return dir .. "\\" .. found, found_ext
end

--- 拉取单条字幕：sticky 客户端优先（未定则默认 firefox cookies），失败依次兜底
--- cb(filepath, ext, err)
function M.fetch_youtube_subtitle(url, lang_key, is_auto, proxy_url, out_dir, cb)
    cb = cb or function() end
    if type(url) ~= "string" or url == "" then
        cb(nil, nil, "bad-url")
        return false
    end
    if type(lang_key) ~= "string" or lang_key == "" then
        cb(nil, nil, "bad-lang")
        return false
    end
    if type(out_dir) ~= "string" or out_dir == "" then
        cb(nil, nil, "bad-out-dir")
        return false
    end
    local exe = M.locate()
    if not exe then
        cb(nil, nil, "yt-dlp-missing")
        return false
    end
    ensure_client_state()

    sub_seq = sub_seq + 1
    local prefix = string.format("lg_yt_sub_%d_%d", os.time(), sub_seq)
    local dir_clean = tostring(out_dir):gsub("[/\\]+$", "")
    local out_tmpl = dir_clean .. "/" .. prefix .. ".%(ext)s"

    local done = false
    local cur_handle = nil
    local total_timer = nil
    local client_timer = nil
    local attempt = 0
    local any_started = false

    local function kill_handle()
        if cur_handle ~= nil then
            local h = cur_handle
            cur_handle = nil
            pcall(mp.abort_async_command, h)
        end
    end

    local function clear_client_timer()
        if client_timer then
            local t = client_timer
            client_timer = nil
            pcall(function() t:kill() end)
        end
    end

    local function clear_total_timer()
        if total_timer then
            local t = total_timer
            total_timer = nil
            pcall(function() t:kill() end)
        end
    end

    local function finish(filepath, ext, err)
        if done then return end
        done = true
        clear_client_timer()
        clear_total_timer()
        kill_handle()
        cb(filepath, ext, err)
    end

    local sticky = index_of_client_key(default_sub_client_key())
    local order = ordered_client_indices(sticky)
    local pos = 0
    local last_err = "no-subtitle"

    local function try_next()
        if done then return end
        clear_client_timer()
        pos = pos + 1
        local idx = order[pos]
        if not idx then
            finish(nil, nil, last_err)
            return
        end
        local client = YT_RESOLVE_CLIENTS[idx]
        attempt = attempt + 1
        local my_attempt = attempt

        local args = { "--skip-download", "--no-warnings", "--no-playlist", "--no-progress" }
        if has_own_launcher(exe) then
            args[#args + 1] = "--lg-single"
        end
        append_args(args, YT_NET_ARGS)
        args[#args + 1] = is_auto and "--write-auto-subs" or "--write-subs"
        args[#args + 1] = "--sub-langs"
        args[#args + 1] = lang_key
        args[#args + 1] = "--sub-format"
        args[#args + 1] = "vtt/json3/best"
        args[#args + 1] = "-o"
        args[#args + 1] = out_tmpl
        if type(proxy_url) == "string" and proxy_url ~= "" then
            args[#args + 1] = "--proxy"
            args[#args + 1] = proxy_url
        end
        append_args(args, client.args)
        args[#args + 1] = "--"
        args[#args + 1] = url

        cur_handle = nil
        local spawned, handle = run_ytdlp(args, function(success, res)
            if done or my_attempt ~= attempt then return end
            clear_client_timer()
            cur_handle = nil
            local r = (type(res) == "table") and res or {}
            local err_text = tostring(r.stderr or "")
            local filepath, ext = find_subtitle_file(dir_clean, prefix)
            if filepath then
                last_yt_client_key = client.key
                save_last_yt_client_key(client.key)
                finish(filepath, ext, nil)
                return
            end
            last_err = err_text ~= "" and err_text:sub(1, 200) or "no-subtitle"
            try_next()
        end)

        if not spawned then
            last_err = "spawn-failed"
            try_next()
            return
        end
        any_started = true
        if done or my_attempt ~= attempt then return end
        cur_handle = handle
        client_timer = mp.add_timeout(YT_CLIENT_TIMEOUT, function()
            if done or my_attempt ~= attempt then return end
            clear_client_timer()
            kill_handle()
            if done or my_attempt ~= attempt then return end
            last_err = "timeout"
            try_next()
        end)
    end

    total_timer = mp.add_timeout(60, function()
        if done then return end
        kill_handle()
        finish(nil, nil, "timeout")
    end)

    try_next()
    if not any_started then
        return false
    end
    return function()
        if done then return end
        done = true
        clear_client_timer()
        clear_total_timer()
        kill_handle()
    end
end

--- 播放参数：把清晰度与 cookie 一起塞给 mpv 的 ytdl 通道
function M.playback_options(height)
    local opts = { ["ytdl-format"] = M.format_for(height) }
    if type(cookie_provider) == "function" then
        local ok, path = pcall(cookie_provider)
        if ok and type(path) == "string" and file_exists(path) then
            opts["ytdl-raw-options"] = "cookies=" .. path
        end
    end
    return opts
end

return M
