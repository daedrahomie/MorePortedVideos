--[[
    liquid_glass_ui / services / bili_pgc.lua

    哔哩哔哩番剧 / 影视（PGC）直连解析：
    season / ep / media_id → 分集列表 → pgc playurl（DASH / DURL）。

    API
      M.set_cookie_provider(fn)           fn() 返回 "SESSDATA=...; ..." | nil
      M.parse_season(obj, target_ep_id)  纯函数 -> season | nil, err
      M.parse_playurl(obj, req_qn)       纯函数 -> play   | nil, err
      M.fetch_season(parsed, cb)         异步   -> cb(season, err)
      M.resolve(parsed, req_qn, cb)      异步   -> cb(result, err)

    所有 curl 调用固定带：
      --noproxy "*"、Chrome 131 UA、Referer
      （有登录态时附带 Cookie 头）
]]

local mp = require("mp")
local utils = require("mp.utils")

local M = {}

local CHROME_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
local DEFAULT_REFERER = "https://www.bilibili.com/bangumi/play/"
local CURL_TIMEOUT = 15
local CACHE_TTL = 15 * 60

local ok_msg, msg = pcall(require, "mp.msg")

local function log_info(...)
    if ok_msg and type(msg) == "table" and type(msg.info) == "function" then
        pcall(msg.info, ...)
    end
end

local function log_warn(...)
    if ok_msg and type(msg) == "table" and type(msg.warn) == "function" then
        pcall(msg.warn, ...)
    end
end

--- 读取 bili_auth 的认证版本号（用于缓存 key 隔离不同账号/认证状态）
local function get_auth_version()
    local ba = package.loaded and package.loaded["services.bili_auth"]
    if not ba then
        local ok, mod = pcall(require, "services.bili_auth")
        if ok and type(mod) == "table" then
            ba = mod
        end
    end
    if type(ba) == "table" and type(ba.auth_version) == "function" then
        local okv, v = pcall(ba.auth_version)
        if okv and type(v) == "number" then
            return v
        end
    end
    return 0
end

M.FNVAL_FULL = 4048
local FNVAL_FULL = M.FNVAL_FULL

--- 清晰度元信息（表驱动）
local QN_META = {
    [127] = { label = "8K 超高清", height = 4320, dr = "SDR", vip = true },
    [126] = { label = "杜比视界", height = 2160, dr = "DV", vip = true },
    [125] = { label = "HDR 真彩", height = 2160, dr = "HDR", vip = true },
    [120] = { label = "4K 超清", height = 2160, dr = "SDR", vip = true },
    [116] = { label = "1080P60", height = 1080, dr = "SDR", vip = true },
    [112] = { label = "1080P 高码率", height = 1080, dr = "SDR", vip = true },
    [80]  = { label = "1080P 高清", height = 1080, dr = "SDR", login = true },
    [64]  = { label = "720P", height = 720, dr = "SDR" },
    [32]  = { label = "480P", height = 480, dr = "SDR" },
    [16]  = { label = "360P", height = 360, dr = "SDR" },
}
M.QN_META = QN_META

local cookie_provider = nil

--- 注入 Cookie 头提供者（通常接 bili_auth.cookie_header）
function M.set_cookie_provider(fn)
    cookie_provider = type(fn) == "function" and fn or nil
end

local function get_cookie()
    if type(cookie_provider) ~= "function" then
        return nil
    end
    local ok, h = pcall(cookie_provider)
    if ok and type(h) == "string" and h ~= "" then
        return h
    end
    return nil
end

--- 安全 tonumber：boolean / table 不会抛错
local function tonum(v)
    local t = type(v)
    if t == "number" then
        return v
    end
    if t == "string" then
        return tonumber(v)
    end
    return nil
end

local function err_text(obj)
    if type(obj) == "table" and obj.message ~= nil and tostring(obj.message) ~= "" then
        return tostring(obj.message)
    end
    local code = type(obj) == "table" and obj.code or nil
    return "code-" .. tostring(code)
end

-- ---------------------------------------------------------------- 分集解析

--- 纯函数：解析 season 响应（根对象或 result 表），归一化分集列表
function M.parse_season(obj, target_ep_id)
    if type(obj) ~= "table" then
        return nil, "no-episodes"
    end
    if obj.code ~= nil and tonum(obj.code) ~= 0 then
        return nil, err_text(obj)
    end

    local res = obj
    if type(obj.result) == "table" then
        res = obj.result
    end

    local target = nil
    if target_ep_id ~= nil then
        target = tostring(target_ep_id)
        if target == "" then
            target = nil
        end
    end

    local function contains_ep(eps, want)
        if not want or type(eps) ~= "table" then return false end
        for _, ep in ipairs(eps) do
            if type(ep) == "table" and tostring(ep.id or "") == want then
                return true
            end
        end
        return false
    end

    local raw = {}
    if type(res.episodes) == "table" and #res.episodes > 0 then
        raw = res.episodes
    end
    if (#raw == 0 or (target ~= nil and not contains_ep(raw, target))) and type(res.section) == "table" then
        for _, sec in ipairs(res.section) do
            if type(sec) == "table" and type(sec.episodes) == "table" then
                if target ~= nil and contains_ep(sec.episodes, target) then
                    raw = sec.episodes
                    break
                elseif #raw == 0 then
                    for _, ep in ipairs(sec.episodes) do
                        raw[#raw + 1] = ep
                    end
                end
            end
        end
    end
    if #raw == 0 then
        return nil, "no-episodes"
    end

    local list = {}
    local idx = nil
    for _, ep in ipairs(raw) do
        if type(ep) == "table" then
            local i = #list + 1
            local ep_id = tostring(ep.id or "")
            local title = tostring(ep.title or "")
            local long_title = tostring(ep.long_title or "")
            local badge = tostring(ep.badge or "")

            local name
            if title:match("^%d+$") and long_title ~= "" then
                name = "第" .. title .. "话 " .. long_title
            elseif long_title ~= "" and long_title ~= title then
                if title ~= "" then
                    name = title .. " · " .. long_title
                else
                    name = long_title
                end
            else
                name = title
            end
            if name == "" then
                name = "第" .. tostring(i) .. "集"
            end
            if badge ~= "" then
                name = name .. " [" .. badge .. "]"
            end

            local d = tonum(ep.duration)
            local duration = 0
            if d then
                if d >= 1000 then
                    duration = math.floor(d / 1000)
                else
                    duration = math.floor(d)
                end
            end

            list[#list + 1] = {
                index = i,
                page = i,
                ep_id = ep_id,
                cid = ep.cid,
                aid = ep.aid,
                bvid = ep.bvid,
                title = title,
                long_title = long_title,
                badge = badge,
                part = name,
                duration = duration,
                status = tonum(ep.status) or 0,
            }
            if idx == nil and target ~= nil and ep_id == target then
                idx = i
            end
        end
    end

    if #list == 0 then
        return nil, "no-episodes"
    end
    if idx == nil then
        idx = 1
    end

    return {
        season_id = tostring(res.season_id or ""),
        title = tostring(res.title or ""),
        cover = res.cover,
        episodes = list,
        current_index = idx,
        current_ep = list[idx],
    }
end

-- ---------------------------------------------------------------- 播放地址解析

local function host_of(u)
    local h = tostring(u or ""):match("^https?://([^/:?#]+)")
    return h and h:lower() or ""
end

local function url_score(u)
    local h = host_of(u)
    if h == "" then
        return -1
    end
    local is_pcdn_host = h:find("mountaintoys%.cn$") ~= nil
        or h:find("szbdyd%.com$") ~= nil
        or h:find("pcdn", 1, true) ~= nil
        or h:match("^xy%d+x%d+x%d+x%d+xy") ~= nil
    local is_mcdn = h:find("%.mcdn%.bilivideo%.") ~= nil
        or h:find("^mcdn", 1, true) ~= nil
        or h:find("mcdn", 1, true) ~= nil

    if not is_pcdn_host and not is_mcdn then
        if h:match("^upos%-") then
            return 4
        end
        if h:match("^cn%-.*%.bilivideo%.com$") then
            return 3
        end
        if h:match("%.bilivideo%.com$") or h:match("%.bilivideo%.cn$") then
            return 2
        end
        return 2
    end
    if is_mcdn then
        return 1
    end
    if is_pcdn_host then
        return 0
    end
    return 1
end

local function pick_best_url(entry)
    if type(entry) ~= "table" then
        return nil
    end
    local cands = {}
    local seen = {}
    local function push(v)
        if type(v) == "string" and v:match("^https?://") and not seen[v] then
            seen[v] = true
            cands[#cands + 1] = v
        elseif type(v) == "table" then
            for _, item in ipairs(v) do
                if type(item) == "string" and item:match("^https?://") and not seen[item] then
                    seen[item] = true
                    cands[#cands + 1] = item
                end
            end
        end
    end
    push(entry.baseUrl)
    push(entry.base_url)
    push(entry.backupUrl)
    push(entry.backup_url)
    push(entry.url)
    if #cands == 0 then
        return nil
    end
    local best_u, best_score = nil, -1
    for _, u in ipairs(cands) do
        local sc = url_score(u)
        if sc > best_score then
            best_score = sc
            best_u = u
        end
    end
    return best_u
end

M._pick_best_url = pick_best_url
M.pick_best_url = pick_best_url

local function entry_url(entry)
    return pick_best_url(entry)
end

--- 兼容数组表或单表对象（如 dolby.audio / flac.audio）
local function pick_audio_entry(holder)
    if type(holder) ~= "table" then
        return nil
    end
    if entry_url(holder) then
        return holder
    end
    for _, a in ipairs(holder) do
        if entry_url(a) then
            return a
        end
    end
    return nil
end

local function codec_name(v)
    local c = tostring(v.codecs or v.codec or ""):lower()
    local base = c:match("^([^%.]+)") or c
    if base == "" then
        local cid = tonum(v.codecid)
        if cid == 12 then
            base = "hevc"
        elseif cid == 13 then
            base = "av01"
        elseif cid == 7 then
            base = "avc1"
        end
    end
    return base
end

local function video_codec_rank(v, qn)
    local c = codec_name(v)
    if qn == 126 then
        if c == "dvh1" or c == "dvhe" then return 4 end
        if c == "hev1" or c == "hvc1" or c == "hevc" then return 3 end
        if c == "avc1" or c == "avc" then return 2 end
        return 0
    end
    if c == "hev1" or c == "hvc1" or c == "hevc" then return 4 end
    if c == "av01" or c == "av1" then return 3 end
    if c == "avc1" or c == "avc" then return 2 end
    return 0
end

local function find_quality_label(qualities, qn)
    if qn == nil then
        return nil
    end
    for _, q in ipairs(qualities or {}) do
        if q.qn == qn and type(q.label) == "string" and q.label ~= "" then
            return q.label
        end
    end
    return nil
end

--- 纯函数：解析 pgc playurl 响应（根对象 / result / data / 直接 result）
function M.parse_playurl(obj, req_qn)
    if type(obj) ~= "table" then
        return nil, "no-stream"
    end
    if obj.code ~= nil and tonum(obj.code) ~= 0 then
        return nil, err_text(obj)
    end

    local r = obj
    if type(obj.result) == "table" then
        r = obj.result
    elseif type(obj.data) == "table" then
        r = obj.data
    end

    -- v2 结构：流信息在 result.video_info 下，业务字段在 result.play_view_business_info
    -- v1 结构：流信息与业务字段都在 result 根下（info == r）
    local info = r
    if type(r.video_info) == "table" then
        info = r.video_info
    end
    local biz = type(r.play_view_business_info) == "table" and r.play_view_business_info or nil
    local function pick_flag(name)
        local v = r[name]
        if v == nil and info ~= r then
            v = info[name]
        end
        if v == nil and biz then
            v = biz[name]
        end
        return v
    end

    local is_preview_raw = pick_flag("is_preview")
    local is_preview = (tonum(is_preview_raw) == 1) or (is_preview_raw == true)
    local is_drm_raw = pick_flag("is_drm")
    local is_drm = (is_drm_raw == true or tonum(is_drm_raw) == 1)
    local drm_tech_type = tonum(pick_flag("drm_tech_type"))
    if is_drm then
        return { is_drm = true, is_preview = is_preview, drm_tech_type = drm_tech_type }, "drm-protected"
    end

    local dash = type(info.dash) == "table" and info.dash or nil
    local dash_videos = dash and type(dash.video) == "table" and dash.video or nil
    local has_dash = dash_videos ~= nil and #dash_videos > 0
    local is_durl = type(info.durl) == "table" and #info.durl > 0

    -- 可用流集合
    local avail = {}
    if has_dash then
        for _, v in ipairs(dash_videos) do
            if type(v) == "table" then
                local q = tonum(v.id)
                if q then
                    avail[q] = true
                end
            end
        end
    elseif is_durl then
        local q = tonum(info.quality)
        if q then
            avail[q] = true
        end
    end

    local available_qns = {}
    for q in pairs(avail) do
        available_qns[#available_qns + 1] = q
    end
    table.sort(available_qns, function(a, b)
        return a > b
    end)
    local req_num = tonum(req_qn)

    -- 清晰度列表（按 qn 降序）
    local qualities = {}
    local seen_q = {}
    local function push_quality(q, desc)
        if q == nil or seen_q[q] then
            return
        end
        seen_q[q] = true
        local meta = QN_META[q] or {}
        local available = avail[q] == true
        local label = meta.label
        if label == nil then
            if type(desc) == "string" and desc ~= "" then
                label = desc
            else
                label = tostring(q)
            end
        end
        qualities[#qualities + 1] = {
            qn = q,
            height = meta.height or 1080,
            label = label,
            dr = meta.dr or "SDR",
            available = available,
            needs_vip = (meta.vip == true and not available),
            needs_login = (meta.login == true and not available),
        }
    end

    if type(info.support_formats) == "table" and #info.support_formats > 0 then
        for _, sf in ipairs(info.support_formats) do
            if type(sf) == "table" then
                local q = tonum(sf.quality or sf.qn)
                local desc = sf.new_description or sf.display_desc or sf.description or sf.format or ""
                push_quality(q, tostring(desc))
            end
        end
    elseif type(info.accept_quality) == "table" and #info.accept_quality > 0 then
        local descs = type(info.accept_description) == "table" and info.accept_description or {}
        for i, qv in ipairs(info.accept_quality) do
            push_quality(tonum(qv), tostring(descs[i] or ""))
        end
    end
    table.sort(qualities, function(a, b)
        return a.qn > b.qn
    end)

    -- DASH
    if has_dash then
        local req = tonum(req_qn)
        local cands = {}
        if req then
            for _, v in ipairs(dash_videos) do
                if type(v) == "table" and tonum(v.id) == req then
                    cands[#cands + 1] = v
                end
            end
        end
        if #cands == 0 then
            local max_id = nil
            for _, v in ipairs(dash_videos) do
                if type(v) == "table" then
                    local id = tonum(v.id)
                    if id and (max_id == nil or id > max_id) then
                        max_id = id
                    end
                end
            end
            for _, v in ipairs(dash_videos) do
                if type(v) == "table" then
                    if max_id == nil or tonum(v.id) == max_id then
                        cands[#cands + 1] = v
                    end
                end
            end
        end
        if #cands == 0 then
            for _, v in ipairs(dash_videos) do
                if type(v) == "table" then
                    cands[#cands + 1] = v
                end
            end
        end

        local target_qn = tonum(cands[1] and cands[1].id) or req
        table.sort(cands, function(a, b)
            local ar = video_codec_rank(a, target_qn)
            local br = video_codec_rank(b, target_qn)
            if ar ~= br then
                return ar > br
            end
            local ab = tonum(a.bandwidth) or 0
            local bb = tonum(b.bandwidth) or 0
            if ab ~= bb then
                return ab > bb
            end
            return tostring(entry_url(a) or "") > tostring(entry_url(b) or "")
        end)

        local v = nil
        for _, c in ipairs(cands) do
            if entry_url(c) then
                v = c
                break
            end
        end
        if not v then
            v = cands[1]
        end

        local sel_qn = (v and tonum(v.id)) or target_qn
        local vmeta = QN_META[sel_qn] or {}
        local height = vmeta.height or 1080
        local dr = vmeta.dr or "SDR"
        local quality_label = vmeta.label or find_quality_label(qualities, sel_qn) or tostring(sel_qn or "")

        -- 音频轨：杜比优先 → Hi-Res(FLAC) → 普通最大带宽
        local audio_url = nil
        local has_dolby_audio = false
        local has_hires_audio = false

        local dolby = type(dash.dolby) == "table" and dash.dolby or nil
        if dolby then
            local a = pick_audio_entry(dolby.audio)
            if a then
                audio_url = entry_url(a)
                has_dolby_audio = audio_url ~= nil
            end
        end
        if not audio_url and type(dash.flac) == "table" then
            local a = pick_audio_entry(dash.flac.audio)
            if a then
                audio_url = entry_url(a)
                has_hires_audio = audio_url ~= nil
            end
        end
        if not audio_url and type(dash.audio) == "table" then
            local best = nil
            for _, a in ipairs(dash.audio) do
                if entry_url(a) then
                    if not best then
                        best = a
                    else
                        local ab = tonum(a.bandwidth) or 0
                        local bb = tonum(best.bandwidth) or 0
                        if ab > bb or (ab == bb and (tonum(a.id) or 0) > (tonum(best.id) or 0)) then
                            best = a
                        end
                    end
                end
            end
            if best then
                audio_url = entry_url(best)
            end
        end

        local video_url = v and entry_url(v) or nil
        if video_url and video_url ~= "" then
            return {
                format_type = "dash",
                video_url = video_url,
                audio_url = audio_url,
                qn = sel_qn,
                height = height,
                dr = dr,
                quality_label = quality_label,
                is_preview = is_preview,
                is_drm = is_drm,
                qualities = qualities,
                has_dolby_audio = has_dolby_audio,
                has_hires_audio = has_hires_audio,
                requested_qn = req_num,
                downgraded = (req_num ~= nil and tonum(sel_qn) ~= req_num),
                available_qns = available_qns,
                drm_tech_type = drm_tech_type,
            }
        end
    end

    -- DURL
    if is_durl then
        local video_url = nil
        if #info.durl > 1 then
            local parts = {}
            local first_valid = nil
            for _, seg in ipairs(info.durl) do
                local u = pick_best_url(seg)
                if u then
                    first_valid = first_valid or u
                    parts[#parts + 1] = string.format("%%%d%%%s", #u, u)
                end
            end
            if #parts > 1 then
                video_url = "edl://" .. table.concat(parts, ";")
            elseif first_valid then
                video_url = first_valid
            end
        else
            local first = info.durl[1]
            video_url = pick_best_url(first)
        end
        if not video_url then
            video_url = pick_best_url({ backup_url = info.backup_url })
        end

        local q = tonum(info.quality)
        local vmeta = QN_META[q] or {}
        local height = vmeta.height or 1080
        local dr = vmeta.dr or "SDR"
        local quality_label = vmeta.label or find_quality_label(qualities, q) or tostring(q or "")

        if video_url and video_url ~= "" then
            return {
                format_type = "durl",
                video_url = video_url,
                audio_url = nil,
                qn = q,
                height = height,
                dr = dr,
                quality_label = quality_label,
                is_preview = is_preview,
                is_drm = is_drm,
                qualities = qualities,
                has_dolby_audio = false,
                has_hires_audio = false,
                requested_qn = req_num,
                downgraded = (req_num ~= nil and tonum(q) ~= req_num),
                available_qns = available_qns,
                drm_tech_type = drm_tech_type,
            }
        end
    end

    return nil, "no-stream"
end

-- ---------------------------------------------------------------- curl

local curl_cookie_cfg_seq = 200000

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

local function curl_cookie_cfg_escape(s)
    local v = tostring(s or ""):gsub("[\r\n]", "")
    v = v:gsub("\\", "\\\\"):gsub('"', '\\"')
    return v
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
        log_warn("[bili_pgc] cookie-cfg: open-failed path=" .. tostring(path))
        return nil
    end
    local ok_w = f:write('header = "Cookie: ' .. curl_cookie_cfg_escape(cookie) .. '"\n')
    f:close()
    if not ok_w then
        pcall(os.remove, path)
        log_warn("[bili_pgc] cookie-cfg: write-failed path=" .. tostring(path))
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

--- 原始异步 curl → 解析 JSON 表；cb(json|nil, err)
local function curl_once(url, referer, cookie_header, cb)
    local args = {
        "curl", "-s", "--compressed", "--max-time", tostring(CURL_TIMEOUT),
        "--noproxy", "*",
        "-A", CHROME_UA,
        "-H", "Referer: " .. tostring(referer or DEFAULT_REFERER),
        "-H", "Origin: https://www.bilibili.com",
    }
    local cfg_path = make_curl_cookie_cfg(cookie_header)
    if cfg_path ~= nil then
        args[#args + 1] = "-K"
        args[#args + 1] = cfg_path
    end
    args[#args + 1] = url

    local finished = false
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
        cb(data, err)
    end

    local cmd = {
        name = "subprocess", playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = args,
    }
    local ok, handle = pcall(mp.command_native_async, cmd, function(success, res)
        cleanup_cfg()
        if finished then return end
        if not success or type(res) ~= "table" then
            finish(nil, "curl-failed")
            return
        end
        local body = tostring(res.stdout or "")
        local okp, json = pcall(utils.parse_json, body)
        if not okp or type(json) ~= "table" then
            finish(nil, "parse-failed")
            return
        end
        finish(json, nil)
    end)

    if not ok or handle == nil then
        cleanup_cfg()
        finish(nil, "spawn-failed")
        return nil
    end

    local function cancel()
        if finished then
            cleanup_cfg()
            return
        end
        finished = true
        if handle ~= nil then
            local h0 = handle
            handle = nil
            pcall(mp.abort_async_command, h0)
        end
        cleanup_cfg()
    end

    mp.add_timeout(CURL_TIMEOUT + 5, function()
        if finished then return end
        if handle ~= nil then
            local h0 = handle
            handle = nil
            pcall(mp.abort_async_command, h0)
        end
        cleanup_cfg()
        finish(nil, "timeout")
    end)
    return cancel
end

local SPI_URL = "https://api.bilibili.com/x/frontend/finger/spi"
local SPI_TTL = 6 * 60 * 60
local SPI_FAIL_TTL = 60
local spi_cache = { buvid3 = nil, at = 0, fail_at = 0 }
local spi_waiters = nil

--- 在 Cookie 头基础上补齐 buvid3 / b_nut 反爬字段（已存在则不重复追加）
local function build_cookie_with_extras(base_cookie, buvid3)
    local parts = {}
    if type(base_cookie) == "string" and base_cookie ~= "" then
        parts[#parts + 1] = base_cookie
    end
    local has_b3 = type(base_cookie) == "string" and base_cookie:find("buvid3=", 1, true) ~= nil
    if not has_b3 and type(buvid3) == "string" and buvid3 ~= "" then
        parts[#parts + 1] = "buvid3=" .. buvid3
    end
    local has_bnut = type(base_cookie) == "string" and base_cookie:find("b_nut=", 1, true) ~= nil
    if not has_bnut then
        parts[#parts + 1] = "b_nut=" .. tostring(os.time())
    end
    if #parts == 0 then
        return nil
    end
    return table.concat(parts, "; ")
end

--- 轻量拉取 buvid3（SPI 接口缓存 + 并发合并）
local function ensure_buvid3(cb)
    local now = os.time()
    if type(spi_cache.buvid3) == "string" and spi_cache.buvid3 ~= ""
        and (now - (tonum(spi_cache.at) or 0)) < SPI_TTL then
        cb(spi_cache.buvid3)
        return
    end
    if (now - (tonum(spi_cache.fail_at) or 0)) < SPI_FAIL_TTL then
        cb(nil)
        return
    end
    if spi_waiters then
        spi_waiters[#spi_waiters + 1] = cb
        return
    end
    spi_waiters = { cb }
    local user_cookie = get_cookie()
    curl_once(SPI_URL, DEFAULT_REFERER, user_cookie, function(json)
        local b3 = nil
        if type(json) == "table" and type(json.data) == "table" then
            b3 = json.data.b_3 or json.data.buvid3
        end
        if type(b3) == "string" and b3 ~= "" then
            spi_cache.buvid3 = b3
            spi_cache.at = os.time()
            spi_cache.fail_at = 0
        else
            b3 = nil
            spi_cache.fail_at = os.time()
        end
        local q = spi_waiters or {}
        spi_waiters = nil
        for i = 1, #q do
            pcall(q[i], b3)
        end
    end)
end

--- 业务用 run_curl：自动补齐反爬 Cookie 与 Origin，签名与旧调用保持兼容
local function run_curl(url, referer, cb)
    local base_cookie = get_cookie()
    local has_b3 = type(base_cookie) == "string" and base_cookie:find("buvid3=", 1, true) ~= nil
    local now = os.time()
    if has_b3 then
        return curl_once(url, referer, build_cookie_with_extras(base_cookie, nil), cb)
    end
    if type(spi_cache.buvid3) == "string" and spi_cache.buvid3 ~= ""
        and (now - (tonum(spi_cache.at) or 0)) < SPI_TTL then
        return curl_once(url, referer, build_cookie_with_extras(base_cookie, spi_cache.buvid3), cb)
    end
    if (now - (tonum(spi_cache.fail_at) or 0)) < SPI_FAIL_TTL then
        return curl_once(url, referer, build_cookie_with_extras(base_cookie, nil), cb)
    end
    local cancelled = false
    local inner_cancel = nil
    ensure_buvid3(function(b3)
        if cancelled then return end
        inner_cancel = curl_once(url, referer, build_cookie_with_extras(base_cookie, b3), cb)
    end)
    return function()
        cancelled = true
        if type(inner_cancel) == "function" then
            pcall(inner_cancel)
        end
    end
end

-- ---------------------------------------------------------------- 缓存

local season_cache = {}
local play_cache = {}
local PLAY_CACHE_TTL = 300
local PLAY_CACHE_MAX = 32

function M.invalidate_cache()
    season_cache = {}
    play_cache = {}
end

local function cache_get(key)
    local e = season_cache[key]
    if type(e) ~= "table" then
        return nil
    end
    local ts = tonum(e.ts) or 0
    if os.time() - ts > CACHE_TTL then
        season_cache[key] = nil
        return nil
    end
    return e.data
end

local function cache_put(key, data)
    if type(key) == "string" and key ~= "" and type(data) == "table" then
        season_cache[key] = { ts = os.time(), data = data }
    end
end

local function play_cache_get(key)
    local e = play_cache[key]
    if type(e) ~= "table" then
        return nil
    end
    local ts = tonum(e.ts) or 0
    if os.time() - ts > PLAY_CACHE_TTL then
        play_cache[key] = nil
        return nil
    end
    return e.data
end

local function play_cache_put(key, data)
    if type(key) ~= "string" or key == "" or data == nil then
        return
    end
    if play_cache[key] == nil then
        local count = 0
        local oldest_key, oldest_ts = nil, nil
        for k, e in pairs(play_cache) do
            count = count + 1
            local ts = type(e) == "table" and (tonum(e.ts) or 0) or 0
            if oldest_ts == nil or ts < oldest_ts then
                oldest_ts = ts
                oldest_key = k
            end
        end
        if count >= PLAY_CACHE_MAX and oldest_key ~= nil then
            play_cache[oldest_key] = nil
        end
    end
    play_cache[key] = { ts = os.time(), data = data }
end

--- 原始响应里 dash.video / durl 实际包含的最高 qn（v2/v1 通用）
local function pgc_max_avail_qn(play_json)
    if type(play_json) ~= "table" then
        return 0
    end
    local r = play_json
    if type(r.result) == "table" then
        r = r.result
    elseif type(r.data) == "table" then
        r = r.data
    end
    if type(r.video_info) == "table" then
        r = r.video_info
    end
    local dash = type(r.dash) == "table" and r.dash or nil
    local vids = dash and type(dash.video) == "table" and dash.video or nil
    local max = nil
    if vids then
        for _, v in ipairs(vids) do
            if type(v) == "table" then
                local q = tonum(v.id)
                if q and (max == nil or q > max) then
                    max = q
                end
            end
        end
    end
    if max == nil and type(r.durl) == "table" and #r.durl > 0 then
        local q = tonum(r.quality)
        if q then
            max = q
        end
    end
    return max or 0
end

--- 写原始响应缓存；降级响应不得覆盖更高清的旧缓存
local function play_cache_put_safe(key, play_json, req_qn)
    if type(key) ~= "string" or key == "" or type(play_json) ~= "table" then
        return
    end
    local new_max = pgc_max_avail_qn(play_json)
    local old = play_cache_get(key)
    if type(old) == "table" and type(old.json) == "table" then
        local old_max = tonum(old.avail_max_qn) or pgc_max_avail_qn(old.json)
        if new_max < old_max then
            return
        end
    end
    play_cache_put(key, { json = play_json, avail_max_qn = new_max, requested_qn = tonum(req_qn) })
end

--- 在已解析的 season 上按目标 ep_id 重新定位 current_ep（不修改缓存对象）
local function retarget_season(season, target_ep_id)
    if type(season) ~= "table" or target_ep_id == nil or target_ep_id == "" then
        return season
    end
    local target = tostring(target_ep_id)
    local idx = nil
    for i, ep in ipairs(season.episodes or {}) do
        if type(ep) == "table" and ep.ep_id == target then
            idx = i
            break
        end
    end
    if idx == nil or idx == season.current_index then
        return season
    end
    local out = {}
    for k, v in pairs(season) do
        out[k] = v
    end
    out.current_index = idx
    out.current_ep = season.episodes[idx]
    return out
end

-- ---------------------------------------------------------------- 番剧元信息

--- 异步拉取番剧元信息：支持 season_id / ep_id / media_id
--- cb(season, nil) 或 cb(nil, err)
function M.fetch_season(parsed, cb)
    cb = cb or function() end
    parsed = type(parsed) == "table" and parsed or {}
    local cancelled = false
    local cancel_cur = nil
    local function cancel()
        cancelled = true
        local c = cancel_cur
        cancel_cur = nil
        if type(c) == "function" then
            pcall(c)
        end
    end
    local function track(c)
        if type(c) ~= "function" then
            return
        end
        if cancelled then
            pcall(c)
        else
            cancel_cur = c
        end
    end
    local function emit(season, err)
        if cancelled then return end
        cb(season, err)
    end

    local sid = parsed.season_id ~= nil and tostring(parsed.season_id) or ""
    local eid = parsed.ep_id ~= nil and tostring(parsed.ep_id) or ""
    local mid = parsed.media_id ~= nil and tostring(parsed.media_id) or ""
    local requested_ep = eid

    if sid ~= "" then
        local hit = cache_get("season:" .. sid)
        if hit then
            emit(retarget_season(hit, requested_ep ~= "" and requested_ep or nil), nil)
            return cancel
        end
    end
    if eid ~= "" then
        local hit = cache_get("ep:" .. eid)
        if hit then
            emit(retarget_season(hit, eid), nil)
            return cancel
        end
    end

    local function handle_json(json, err)
        if cancelled then return end
        if not json then
            emit(nil, err or "season-failed")
            return
        end
        if json.code ~= nil and tonum(json.code) ~= 0 then
            emit(nil, err_text(json))
            return
        end
        local season, perr = M.parse_season(json, requested_ep ~= "" and requested_ep or nil)
        if not season then
            emit(nil, perr or "parse-failed")
            return
        end
        local key_sid = season.season_id
        if key_sid == "" then
            key_sid = sid
        end
        if key_sid ~= "" then
            if requested_ep ~= "" then
                -- season 缓存保持默认定位（第 1 集），避免污染按 season_id 的后续请求
                cache_put("season:" .. key_sid, M.parse_season(json, nil) or season)
            else
                cache_put("season:" .. key_sid, season)
            end
        end
        if requested_ep ~= "" then
            cache_put("ep:" .. requested_ep, season)
        end
        emit(season, nil)
    end

    local function request_season(s2)
        if cancelled then return end
        if s2 == "" then
            emit(nil, "no-season-id")
            return
        end
        local hit = cache_get("season:" .. s2)
        if hit then
            emit(retarget_season(hit, requested_ep ~= "" and requested_ep or nil), nil)
            return
        end
        local url = "https://api.bilibili.com/pgc/view/web/season?season_id=" .. s2
        local c = run_curl(url, DEFAULT_REFERER, handle_json)
        track(c)
    end

    local function request_ep(e2)
        if cancelled then return end
        if e2 == "" then
            emit(nil, "no-ep-id")
            return
        end
        local hit = cache_get("ep:" .. e2)
        if hit then
            emit(retarget_season(hit, e2), nil)
            return
        end
        local url = "https://api.bilibili.com/pgc/view/web/season?ep_id=" .. e2
        local c = run_curl(url, DEFAULT_REFERER, handle_json)
        track(c)
    end

    if sid ~= "" then
        request_season(sid)
    elseif eid ~= "" then
        request_ep(eid)
    elseif mid ~= "" then
        local url = "https://api.bilibili.com/pgc/review/user?media_id=" .. mid
        local review_cancel = run_curl(url, DEFAULT_REFERER, function(json, err)
            if cancelled then return end
            if not json then
                emit(nil, err or "review-failed")
                return
            end
            if json.code ~= nil and tonum(json.code) ~= 0 then
                emit(nil, err_text(json))
                return
            end
            local res = type(json.result) == "table" and json.result or {}
            local media = type(res.media) == "table" and res.media or {}
            local s2 = media.season_id ~= nil and tostring(media.season_id) or ""
            if s2 == "" then
                emit(nil, "no-season-id")
                return
            end
            request_season(s2)
        end)
        track(review_cancel)
    else
        emit(nil, "no-season-id")
        return cancel
    end

    return cancel
end

-- ---------------------------------------------------------------- 解析入口

--- 解析番剧播放地址。cb(result, nil) 或 cb(nil, err)
function M.resolve(parsed, req_qn, cb)
    cb = cb or function() end
    local cancelled = false
    local cancel_cur = nil
    local function cancel()
        cancelled = true
        local c = cancel_cur
        cancel_cur = nil
        if type(c) == "function" then
            pcall(c)
        end
    end
    local function track(c)
        if type(c) ~= "function" then
            return
        end
        if cancelled then
            pcall(c)
        else
            cancel_cur = c
        end
    end

    local qnum = tonum(req_qn) or 127
    local user_cookie = get_cookie()
    local auth_tag = (type(user_cookie) == "string" and user_cookie ~= "") and "1" or "0"
    local auth_ver = get_auth_version()

    local season_cancel = M.fetch_season(parsed, function(season, err)
        if cancelled then return end
        if not season then
            cb(nil, err or "season-failed")
            return
        end
        local ep = season.current_ep
        if type(ep) ~= "table" then
            cb(nil, "no-episodes")
            return
        end
        local ep_id = tostring(ep.ep_id or "")
        if ep_id == "" or ep.cid == nil then
            cb(nil, "bad-episode")
            return
        end

        local referer = "https://www.bilibili.com/bangumi/play/ep" .. ep_id
        local function emit_result(play)
            if cancelled then return end
            local title = ep.part
            if type(title) ~= "string" or title == "" then
                title = ep.title or ""
            end
            log_info(string.format(
                "[bili_pgc] resolved ep_id=%s req_qn=%s actual_qn=%s downgraded=%s auth=%s avail=[%s]",
                ep_id, tostring(play.requested_qn), tostring(play.qn),
                tostring(play.downgraded == true), auth_tag,
                table.concat(play.available_qns or {}, ",")))
            cb({
                season_id = season.season_id,
                season_title = season.title,
                episodes = season.episodes,
                current_index = season.current_index,
                ep_id = ep_id,
                cid = ep.cid,
                aid = ep.aid,
                bvid = ep.bvid,
                title = title,
                referer = referer,
                format_type = play.format_type,
                video_url = play.video_url,
                audio_url = play.audio_url,
                qn = play.qn,
                height = play.height,
                dr = play.dr,
                quality_label = play.quality_label,
                is_preview = play.is_preview,
                is_drm = play.is_drm,
                qualities = play.qualities,
                has_dolby_audio = play.has_dolby_audio,
                has_hires_audio = play.has_hires_audio,
                requested_qn = play.requested_qn,
                downgraded = play.downgraded,
                available_qns = play.available_qns,
                drm_tech_type = play.drm_tech_type,
            }, nil)
        end

        local pkey = ep_id .. ":" .. auth_tag .. ":v" .. tostring(auth_ver)
        local req_num = tonum(req_qn)
        local cached_play = play_cache_get(pkey)
        if type(cached_play) == "table" and type(cached_play.json) == "table" then
            local parsed_cached, cached_err = M.parse_playurl(cached_play.json, req_qn)
            if parsed_cached and cached_err == nil then
                local hit_ok = true
                if req_num ~= nil then
                    if parsed_cached.downgraded then
                        hit_ok = false
                    end
                else
                    local cached_req = tonum(cached_play.requested_qn)
                    if cached_req ~= nil and cached_req < 127 then
                        hit_ok = false
                    end
                end
                if hit_ok then
                    emit_result(parsed_cached)
                    return
                end
            end
        end

        local has_cookie = (type(user_cookie) == "string" and user_cookie ~= "")
        local try_look_suffix = has_cookie and "" or "&try_look=1"
        local common_query = "ep_id=" .. ep_id
            .. "&cid=" .. tostring(ep.cid)
            .. "&qn=" .. tostring(qnum)
            .. "&fnval=" .. tostring(FNVAL_FULL)
            .. "&fnver=0&fourk=1"
            .. try_look_suffix
        local url_v2 = "https://api.bilibili.com/pgc/player/web/v2/playurl?" .. common_query
            .. "&support_multi_audio=true&from_client=BROWSER&drm_tech_type=2"
        local url_v1 = "https://api.bilibili.com/pgc/player/web/playurl?" .. common_query

        local request_v1
        local function finish_play(json, from_v1)
            if cancelled then return end
            if not json then
                cb(nil, "playurl-failed")
                return
            end
            if json.code ~= nil and tonum(json.code) ~= 0 then
                if not from_v1 then
                    log_warn("[bili_pgc] v2->v1 reason=code=" .. tostring(json.code))
                    request_v1()
                else
                    cb(nil, err_text(json))
                end
                return
            end
            local play, perr = M.parse_playurl(json, req_qn)
            if not play then
                if not from_v1 then
                    log_warn("[bili_pgc] v2->v1 reason=parse-" .. tostring(perr or "no-stream"))
                    request_v1()
                else
                    cb(nil, perr or "no-stream")
                end
                return
            end
            if perr ~= nil then
                cb(nil, perr)
                return
            end
            play_cache_put_safe(pkey, json, req_qn)
            emit_result(play)
        end

        request_v1 = function()
            if cancelled then return end
            local play_cancel = run_curl(url_v1, referer, function(json, err2)
                if cancelled then return end
                if not json then
                    cb(nil, err2 or "playurl-failed")
                    return
                end
                finish_play(json, true)
            end)
            track(play_cancel)
        end

        local play_cancel = run_curl(url_v2, referer, function(json, err2)
            if cancelled then return end
            if not json then
                log_warn("[bili_pgc] v2->v1 reason=" .. tostring(err2 or "curl-failed"))
                request_v1()
                return
            end
            finish_play(json, false)
        end)
        track(play_cancel)
    end)
    if cancel_cur == nil then
        track(season_cancel)
    end

    return cancel
end

return M
