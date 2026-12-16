--[[
    liquid_glass_ui / services / bili_live.lua

    哔哩哔哩直播直连解析：room_id → get_info → getRoomPlayInfo → HLS/FLV 直链。

    API
      M.set_cookie_header_provider(fn)  fn() 返回 "SESSDATA=...; ..." | nil
      M._parse_playinfo(data, preferred_qn)
          -> { stream_url, backup_urls, qualities, qn } | nil（测试用纯函数）
      M.resolve(room_id, qn, cb)
          -> cb({ stream_url, backup_urls, title, room_id, qn, qualities,
                  is_live = true, referer }, nil)
             或 cb(nil, "not-live" | "api-error:..." | ...)

    所有 curl 调用固定带：
      --noproxy "*"、Chrome 131 UA、Referer: https://live.bilibili.com/
      （有登录态时附带 Cookie 头）
]]

local mp = require("mp")
local utils = require("mp.utils")

local M = {}

local CHROME_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
local LIVE_REFERER = "https://live.bilibili.com/"
local CURL_TIMEOUT = 15

--- 清晰度文案（getRoomPlayInfo 的 accept_qn 取值）
local QN_LABELS = {
    [10000] = "原画 (4K/高码)",
    [400] = "蓝光",
    [250] = "超清",
    [150] = "高清",
    [80] = "流畅",
}

local cookie_header_provider = nil

--- 注入 Cookie 头提供者（通常接 bili_auth.cookie_header）
function M.set_cookie_header_provider(fn)
    cookie_header_provider = type(fn) == "function" and fn or nil
end

local function get_cookie_header()
    if type(cookie_header_provider) ~= "function" then
        return nil
    end
    local ok, h = pcall(cookie_header_provider)
    if ok and type(h) == "string" and h ~= "" then
        return h
    end
    return nil
end

-- ---------------------------------------------------------------- 解析

local function proto_rank(protocol, format)
    local p = tostring(protocol or ""):lower()
    local f = tostring(format or ""):lower()
    if p == "http_hls" and f == "ts" then return 300 end
    if p == "http_hls" and f == "fmp4" then return 280 end
    if p == "http_stream" and f == "flv" then return 260 end
    if p == "http_hls" then return 200 end
    if p == "http_stream" then return 150 end
    return 0
end

local function codec_rank(codec)
    local c = tostring(codec or ""):lower()
    if c == "avc" or c == "avc1" or c == "h264" then return 3 end
    if c == "av1" then return 2 end
    if c == "hevc" or c == "h265" then return 1 end
    return 0
end

local function build_url(entry, ui)
    if type(ui) ~= "table" then return nil end
    local host = tostring(ui.host or ""):gsub("/+$", "")
    if host == "" then return nil end
    local base = tostring(entry.base_url or "")
    if base ~= "" and base:sub(1, 1) ~= "/" then
        base = "/" .. base
    end
    local extra = tostring(ui.extra or "")
    if extra ~= "" then
        if base:find("?", 1, true) then
            local tail = base:sub(-1)
            extra = extra:gsub("^[?&]+", "")
            if extra ~= "" and tail ~= "?" and tail ~= "&" then
                extra = "&" .. extra
            end
        elseif extra:sub(1, 1) ~= "?" then
            extra = "?" .. extra:gsub("^&+", "")
        end
    end
    return host .. base .. extra
end

--- 纯函数：解析 getRoomPlayInfo 响应，选主/备直链与清晰度列表
function M._parse_playinfo(data, preferred_qn)
    if type(data) ~= "table" or type(data.data) ~= "table" then
        return nil
    end
    local playurl_info = data.data.playurl_info
    if type(playurl_info) ~= "table" or type(playurl_info.playurl) ~= "table" then
        return nil
    end
    local playurl = playurl_info.playurl
    local pref = tonumber(preferred_qn)

    local entries = {}
    local accepts = {}

    for _, st in ipairs(playurl.stream or {}) do
        if type(st) == "table" then
            local protocol = st.protocol_name
            for _, fm in ipairs(st.format or {}) do
                if type(fm) == "table" then
                    local format = fm.format_name
                    for _, co in ipairs(fm.codec or {}) do
                        if type(co) == "table" then
                            local cur_qn = tonumber(co.current_qn)
                            if cur_qn then
                                accepts[cur_qn] = true
                            end
                            if type(co.accept_qn) == "table" then
                                for _, q in ipairs(co.accept_qn) do
                                    local qn_v = tonumber(q)
                                    if qn_v then
                                        accepts[qn_v] = true
                                    end
                                end
                            end
                            entries[#entries + 1] = {
                                protocol = protocol,
                                format = format,
                                codec = co.codec_name,
                                current_qn = cur_qn,
                                base_url = co.base_url,
                                url_info = type(co.url_info) == "table" and co.url_info or {},
                            }
                        end
                    end
                end
            end
        end
    end

    -- 清晰度列表：按 qn 降序；height 用 qn 作代理值，方便抽屉/菜单复用
    local qn_list = {}
    for qn_v in pairs(accepts) do
        qn_list[#qn_list + 1] = qn_v
    end
    table.sort(qn_list, function(a, b) return a > b end)
    local qualities = {}
    for _, qn_v in ipairs(qn_list) do
        qualities[#qualities + 1] = {
            qn = qn_v,
            height = qn_v,
            label = QN_LABELS[qn_v] or tostring(qn_v),
        }
    end

    local function has_url(e)
        if type(e.base_url) ~= "string" or e.base_url == "" then
            return false
        end
        for _, ui in ipairs(e.url_info or {}) do
            if type(ui) == "table" and type(ui.host) == "string" and ui.host ~= "" then
                return true
            end
        end
        return false
    end

    -- 排序：指定 qn 精确匹配 > qn 高者（未指定时）> 协议（hls ts > hls fmp4 >
    -- http_stream flv）> 编码（avc > av1 > hevc）
    table.sort(entries, function(a, b)
        if pref then
            local am = (a.current_qn == pref) and 1 or 0
            local bm = (b.current_qn == pref) and 1 or 0
            if am ~= bm then return am > bm end
        end
        if not pref then
            local aq, bq = a.current_qn or 0, b.current_qn or 0
            if aq ~= bq then return aq > bq end
        end
        local ap = proto_rank(a.protocol, a.format)
        local bp = proto_rank(b.protocol, b.format)
        if ap ~= bp then return ap > bp end
        local ac = codec_rank(a.codec)
        local bc = codec_rank(b.codec)
        if ac ~= bc then return ac > bc end
        return (a.current_qn or 0) > (b.current_qn or 0)
    end)

    local chosen = nil
    for _, e in ipairs(entries) do
        if has_url(e) then
            chosen = e
            break
        end
    end
    if not chosen then
        return { stream_url = nil, backup_urls = {}, qualities = qualities, qn = pref }
    end

    local primary_idx = nil
    local stream_url = nil
    for i, ui in ipairs(chosen.url_info) do
        local u = build_url(chosen, ui)
        if type(u) == "string" and u ~= "" then
            primary_idx = i
            stream_url = u
            break
        end
    end
    local backup_urls, seen = {}, {}
    if stream_url then
        seen[stream_url] = true
    end
    local function push_backup(u)
        if type(u) == "string" and u ~= "" and not seen[u] then
            seen[u] = true
            backup_urls[#backup_urls + 1] = u
        end
    end

    -- 1) 同一所选 codec/stream 的其余 url_info 节点
    for i, ui in ipairs(chosen.url_info) do
        if i ~= primary_idx then
            push_backup(build_url(chosen, ui))
        end
    end
    -- 2) 同 qn 的其它 codec / protocol
    local chosen_qn = chosen.current_qn
    for _, e in ipairs(entries) do
        if e ~= chosen and e.current_qn == chosen_qn then
            for _, ui in ipairs(e.url_info) do
                push_backup(build_url(e, ui))
            end
        end
    end
    -- 3) 其它 qn
    for _, e in ipairs(entries) do
        if e ~= chosen and e.current_qn ~= chosen_qn then
            for _, ui in ipairs(e.url_info) do
                push_backup(build_url(e, ui))
            end
        end
    end

    local cur_qn = chosen.current_qn or pref or (qualities[1] and qualities[1].qn) or nil
    return {
        stream_url = stream_url,
        backup_urls = backup_urls,
        qualities = qualities,
        qn = cur_qn,
    }
end

-- ---------------------------------------------------------------- curl

local function curl_config_escape(s)
    local v = tostring(s or ""):gsub("[\r\n]", "")
    v = v:gsub("\\", "\\\\"):gsub('"', '\\"')
    return v
end

local curl_cookie_cfg_seq = 300000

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
    local ok_w = f:write('header = "Cookie: ' .. curl_config_escape(cookie) .. '"\n')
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

--- 异步 curl → 解析 JSON 表；cb(json|nil, err)
local function run_curl(url, cb)
    local args = {
        "curl", "-s", "--compressed", "--max-time", tostring(CURL_TIMEOUT),
        "--noproxy", "*",
        "-A", CHROME_UA,
        "-H", "Referer: " .. LIVE_REFERER,
    }
    local cookie = get_cookie_header()
    local cfg_path = make_curl_cookie_cfg(cookie)
    if cfg_path ~= nil then
        args[#args + 1] = "-K"
        args[#args + 1] = cfg_path
    end
    args[#args + 1] = url

    local finished = false
    local cancelled = false
    local handle = nil
    local timer = nil
    local function cleanup_cfg()
        if cfg_path ~= nil then
            local p = cfg_path
            cfg_path = nil
            cleanup_curl_cookie_cfg(p)
        end
    end
    local function finish(data, err)
        if finished then return end
        finished = true
        cleanup_cfg()
        if timer then
            pcall(function() timer:kill() end)
            timer = nil
        end
        cb(data, err)
    end

    local cmd = {
        name = "subprocess", playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = args,
    }
    local ok, h = pcall(mp.command_native_async, cmd, function(success, res)
        cleanup_cfg()
        if finished or cancelled then return end
        if not success or type(res) ~= "table" then
            finish(nil, "curl-failed")
            return
        end
        local body = tostring(res.stdout or "")
        local json = utils.parse_json(body)
        if type(json) ~= "table" then
            finish(nil, "parse-failed")
            return
        end
        finish(json, nil)
    end)

    if not ok or h == nil then
        cleanup_cfg()
        finish(nil, "spawn-failed")
        return nil
    end
    if finished then
        cleanup_cfg()
        return nil
    end
    handle = h

    timer = mp.add_timeout(CURL_TIMEOUT + 5, function()
        if finished or cancelled then return end
        if handle ~= nil then
            local h0 = handle
            handle = nil
            pcall(mp.abort_async_command, h0)
        end
        cleanup_cfg()
        finish(nil, "timeout")
    end)

    return function()
        if cancelled then
            cleanup_cfg()
            return
        end
        cancelled = true
        if timer then
            pcall(function() timer:kill() end)
            timer = nil
        end
        if handle ~= nil then
            local h0 = handle
            handle = nil
            pcall(mp.abort_async_command, h0)
        end
        cleanup_cfg()
    end
end

-- ---------------------------------------------------------------- 解析入口

--- 解析直播间直链。cb(result, nil) 或 cb(nil, err)
function M.resolve(room_id, qn, cb)
    cb = cb or function() end
    if room_id == nil or tostring(room_id) == "" then
        cb(nil, "bad-room-id")
        return false
    end
    local qnum = tonumber(qn) or 10000

    local info_url = "https://api.live.bilibili.com/room/v1/Room/get_info?room_id="
        .. tostring(room_id)

    local cancelled = false
    local active_cancel = nil
    local function cancel()
        cancelled = true
        local c = active_cancel
        active_cancel = nil
        if c then pcall(c) end
    end

    local c1 = run_curl(info_url, function(info, err)
        if cancelled then return end
        active_cancel = nil
        if not info then
            cb(nil, err or "info-failed")
            return
        end
        if tonumber(info.code) ~= 0 then
            cb(nil, "api-error:" .. tostring(info.code))
            return
        end
        local d = type(info.data) == "table" and info.data or nil
        if not d then
            cb(nil, "bad-info")
            return
        end
        if tonumber(d.live_status) ~= 1 then
            cb(nil, "not-live")
            return
        end
        local real_id = tonumber(d.room_id) or room_id
        local title = tostring(d.title or "")

        local play_url = "https://api.live.bilibili.com/xlive/web-room/v2/index/getRoomPlayInfo?room_id="
            .. tostring(real_id)
            .. "&protocol=0,1&format=0,1,2&codec=0,1&qn=" .. tostring(qnum)
            .. "&ptype=8&dolby=5&panorama=1"

        local c2 = run_curl(play_url, function(play, err2)
            if cancelled then return end
            active_cancel = nil
            if not play then
                cb(nil, err2 or "playinfo-failed")
                return
            end
            if tonumber(play.code) ~= 0 then
                cb(nil, "api-error:" .. tostring(play.code))
                return
            end
            local parsed = M._parse_playinfo(play, qnum)
            if not parsed or type(parsed.stream_url) ~= "string" or parsed.stream_url == "" then
                cb(nil, "no-stream")
                return
            end
            cb({
                stream_url = parsed.stream_url,
                backup_urls = parsed.backup_urls or {},
                title = title,
                room_id = real_id,
                qn = parsed.qn or qnum,
                qualities = parsed.qualities or {},
                is_live = true,
                referer = LIVE_REFERER .. tostring(real_id),
            }, nil)
        end)
        active_cancel = c2
    end)

    if c1 == nil then
        return nil
    end
    active_cancel = c1
    return cancel
end

return M
