--[[
    liquid_glass_ui / services / bili_vod.lua

    哔哩哔哩普通点播视频（BV / av）直连解析：
      view -> WBI 签名 /x/player/wbi/playurl -> UPOS 优先 CDN 节点选择。

    设计约束：
      * 独立服务模块，不 require 兄弟服务（Cookie 头通过 set_cookie_provider 注入）。
      * 纯 Lua 5.1 / LuaJIT（无 //、无位运算符、无 goto）。
      * 所有 curl 固定带 --noproxy "*"、--compressed、Chrome 131 UA、Referer。

    API:
      M.set_cookie_provider(fn)
      M.invalidate_cache()
      M._md5(str)
      M._wbi_sign(params, img_key, sub_key[, ts])
      M.pick_best_url(entry)
      M.parse_view(obj, page_num)
      M.parse_playurl(obj, req_qn)
      M.resolve(parsed, req_qn, cb)
]]

local mp = require("mp")
local utils = require("mp.utils")

local M = {}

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

local CHROME_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
local DEFAULT_REFERER = "https://www.bilibili.com/"
local CURL_TIMEOUT = 12
local VIEW_CACHE_TTL = 15 * 60
local PLAY_CACHE_TTL = 5 * 60
local WBI_CACHE_TTL = 60 * 60

local FNVAL_FULL = 4048
local DM_IMG_STR = "V2ViR0wgMS4wIChPcGVuR0wgRVMgMi4wIENocm9taXVtKQ"
local DM_COVER_IMG_STR = "QU5HTEUgKE5WSURJQSwgTlZJRElBIEdlRm9yY2UgUlRYIDQwOTAgRDMxMSlH"
local DM_IMG_INTER = '{"ds":[],"wh":[3421,2100,24],"of":[200,400,200]}'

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

local function json_parse(text)
    if type(text) ~= "string" or text == "" then
        return nil
    end
    local ok, data = pcall(utils.parse_json, text)
    if ok and type(data) == "table" then
        return data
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

-- ------------------------------------------------------------------ MD5 (RFC 1321)

local ok_bit, bit = pcall(require, "bit")
local U32 = 4294967296

local function u32(x)
    return x % U32
end

local band, bor, bxor, bnot, rol
if ok_bit and bit then
    band = function(a, b) return u32(bit.band(a, b)) end
    bor = function(a, b) return u32(bit.bor(a, b)) end
    bxor = function(a, b) return u32(bit.bxor(a, b)) end
    bnot = function(a) return u32(bit.bnot(a)) end
    rol = function(a, s) return u32(bit.rol(a, s)) end
else
    local function bitop(a, b, op)
        a = u32(math.floor(a))
        b = u32(math.floor(b))
        local res, p = 0, 1
        for _ = 1, 32 do
            local x = a % 2
            local y = b % 2
            if op == "and" then
                if x == 1 and y == 1 then res = res + p end
            elseif op == "or" then
                if x == 1 or y == 1 then res = res + p end
            else
                if x ~= y then res = res + p end
            end
            a = (a - x) / 2
            b = (b - y) / 2
            p = p * 2
        end
        return res
    end
    band = function(a, b) return bitop(a, b, "and") end
    bor = function(a, b) return bitop(a, b, "or") end
    bxor = function(a, b) return bitop(a, b, "xor") end
    bnot = function(a) return U32 - 1 - u32(math.floor(a)) end
    local function lshift(a, s)
        a = u32(math.floor(a))
        s = s % 32
        if s <= 0 then return a end
        return u32((a % (2 ^ (32 - s))) * 2 ^ s)
    end
    local function rshift(a, s)
        a = u32(math.floor(a))
        s = s % 32
        if s <= 0 then return a end
        return math.floor(a / 2 ^ s)
    end
    rol = function(a, s)
        a = u32(math.floor(a))
        s = s % 32
        if s == 0 then return a end
        return u32(lshift(a, s) + rshift(a, 32 - s))
    end
end

local MD5_K = {
    0xd76aa478, 0xe8c7b756, 0x242070db, 0xc1bdceee,
    0xf57c0faf, 0x4787c62a, 0xa8304613, 0xfd469501,
    0x698098d8, 0x8b44f7af, 0xffff5bb1, 0x895cd7be,
    0x6b901122, 0xfd987193, 0xa679438e, 0x49b40821,
    0xf61e2562, 0xc040b340, 0x265e5a51, 0xe9b6c7aa,
    0xd62f105d, 0x02441453, 0xd8a1e681, 0xe7d3fbc8,
    0x21e1cde6, 0xc33707d6, 0xf4d50d87, 0x455a14ed,
    0xa9e3e905, 0xfcefa3f8, 0x676f02d9, 0x8d2a4c8a,
    0xfffa3942, 0x8771f681, 0x6d9d6122, 0xfde5380c,
    0xa4beea44, 0x4bdecfa9, 0xf6bb4b60, 0xbebfbc70,
    0x289b7ec6, 0xeaa127fa, 0xd4ef3085, 0x04881d05,
    0xd9d4d039, 0xe6db99e5, 0x1fa27cf8, 0xc4ac5665,
    0xf4292244, 0x432aff97, 0xab9423a7, 0xfc93a039,
    0x655b59c3, 0x8f0ccc92, 0xffeff47d, 0x85845dd1,
    0x6fa87e4f, 0xfe2ce6e0, 0xa3014314, 0x4e0811a1,
    0xf7537e82, 0xbd3af235, 0x2ad7d2bb, 0xeb86d391,
}

local MD5_S = {
    7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
    5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
    4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
    6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
}

function M._md5(str)
    str = tostring(str or "")
    local len = #str
    local bits = len * 8
    local msg = str .. "\128"
    local pad = (56 - (len + 1) % 64) % 64
    msg = msg .. string.rep("\0", pad)
    msg = msg .. string.char(
        bits % 256, math.floor(bits / 256) % 256,
        math.floor(bits / 65536) % 256, math.floor(bits / 16777216) % 256,
        0, 0, 0, 0)

    local words = {}
    local wi = 0
    for i = 1, #msg, 4 do
        local b1, b2, b3, b4 = msg:byte(i, i + 3)
        wi = wi + 1
        words[wi] = b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
    end

    local A, B, C, D = 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476
    local blocks = math.floor(#words / 16)
    for blk = 0, blocks - 1 do
        local base = blk * 16
        local a, b, c, d = A, B, C, D
        for i = 0, 63 do
            local f, g
            if i < 16 then
                f = bor(band(b, c), band(bnot(b), d))
                g = i
            elseif i < 32 then
                f = bor(band(d, b), band(bnot(d), c))
                g = (5 * i + 1) % 16
            elseif i < 48 then
                f = bxor(bxor(b, c), d)
                g = (3 * i + 5) % 16
            else
                f = bxor(c, bor(b, bnot(d)))
                g = (7 * i) % 16
            end
            local sum = (a + f + MD5_K[i + 1] + words[base + g + 1]) % U32
            local tmp = d
            d = c
            c = b
            b = (b + rol(sum, MD5_S[i + 1])) % U32
            a = tmp
        end
        A = (A + a) % U32
        B = (B + b) % U32
        C = (C + c) % U32
        D = (D + d) % U32
    end

    local function le_hex(v)
        return string.format("%02x%02x%02x%02x",
            v % 256, math.floor(v / 256) % 256,
            math.floor(v / 65536) % 256, math.floor(v / 16777216) % 256)
    end
    return le_hex(A) .. le_hex(B) .. le_hex(C) .. le_hex(D)
end

-- ------------------------------------------------------------------ WBI

local MIXIN_KEY_ENC_TAB = {
    46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35,
    27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13,
    37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
    22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52,
}

local function mixin_key_of(img_key, sub_key)
    local raw = tostring(img_key or "") .. tostring(sub_key or "")
    local out = {}
    for i = 1, 32 do
        local idx = MIXIN_KEY_ENC_TAB[i] + 1
        out[i] = raw:sub(idx, idx)
    end
    return table.concat(out)
end

local function urlencode(s)
    s = tostring(s or "")
    return (s:gsub("([^%w%-%._~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

local function wbi_filter_value(s)
    return (tostring(s or ""):gsub("[!'()*]", ""))
end

function M._wbi_sign(params, img_key, sub_key, ts)
    params = type(params) == "table" and params or {}
    ts = ts or (params.wts ~= nil and tonumber(params.wts)) or os.time()
    local mixin = mixin_key_of(img_key, sub_key)

    local keys, seen = {}, {}
    for k in pairs(params) do
        local ks = tostring(k)
        if ks ~= "wts" and not seen[ks] then
            seen[ks] = true
            keys[#keys + 1] = ks
        end
    end
    seen.wts = true
    keys[#keys + 1] = "wts"
    table.sort(keys)

    local parts = {}
    for _, k in ipairs(keys) do
        local v
        if k == "wts" then
            v = ts
        else
            v = params[k]
            if v == nil then v = params[tonumber(k)] end
        end
        if v ~= nil then
            parts[#parts + 1] = urlencode(k) .. "=" .. urlencode(wbi_filter_value(v))
        end
    end
    local qs = table.concat(parts, "&")
    local w_rid = M._md5(qs .. mixin)
    return qs .. "&w_rid=" .. w_rid
end

-- ------------------------------------------------------------------ CDN 节点优选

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

--- 从流条目中优选官方 UPOS 节点，规避慢速 PCDN/MCDN。
function M.pick_best_url(entry)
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

-- ------------------------------------------------------------------ 纯函数解析

--- 解析 x/web-interface/view 响应
function M.parse_view(obj, page_num)
    if type(obj) ~= "table" then
        return nil, "bad-view"
    end
    if obj.code ~= nil and tonum(obj.code) ~= 0 then
        return nil, err_text(obj)
    end
    local d = type(obj.data) == "table" and obj.data or obj
    if type(d) ~= "table" then
        return nil, "bad-view"
    end

    local redirect_url = type(d.redirect_url) == "string" and d.redirect_url or nil
    if redirect_url == "" then
        redirect_url = nil
    end

    local pages = {}
    if type(d.pages) == "table" then
        for idx, p in ipairs(d.pages) do
            if type(p) == "table" then
                pages[#pages + 1] = {
                    page = math.floor(tonum(p.page) or idx),
                    cid = p.cid,
                    part = tostring(p.part or ""),
                    duration = tonum(p.duration) or 0,
                }
            end
        end
        table.sort(pages, function(a, b)
            return a.page < b.page
        end)
    end

    local req_p = math.max(1, math.floor(tonum(page_num) or 1))
    local cur_cid = d.cid
    local cur_part = ""
    local cur_dur = tonum(d.duration) or 0
    local cur_page = 1
    local page_fallback = false

    if #pages > 0 then
        local target = nil
        for _, pg in ipairs(pages) do
            if pg.page == req_p then
                target = pg
                break
            end
        end
        if not target then
            target = pages[1]
            page_fallback = true
        end
        cur_cid = target.cid or cur_cid
        cur_part = target.part or ""
        if target.duration > 0 then
            cur_dur = target.duration
        end
        cur_page = target.page
    end

    return {
        bvid = type(d.bvid) == "string" and d.bvid ~= "" and d.bvid or nil,
        aid = d.aid,
        title = tostring(d.title or ""),
        cid = cur_cid,
        duration = cur_dur,
        pages = pages,
        current_page = cur_page,
        part = cur_part,
        redirect_url = redirect_url,
        page_fallback = page_fallback,
        requested_page = page_fallback and req_p or nil,
    }
end

local function pick_audio_entry(holder)
    if type(holder) ~= "table" then
        return nil
    end
    if M.pick_best_url(holder) then
        return holder
    end
    for _, a in ipairs(holder) do
        if M.pick_best_url(a) then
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
    if c == "avc1" or c == "avc" then return 3 end
    if c == "av01" or c == "av1" then return 2 end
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

--- 解析 x/player/wbi/playurl 或 x/player/playurl 响应
function M.parse_playurl(obj, req_qn)
    if type(obj) ~= "table" then
        return nil, "no-stream"
    end
    if obj.code ~= nil and tonum(obj.code) ~= 0 then
        return nil, err_text(obj)
    end

    local r = obj
    if type(obj.data) == "table" then
        r = obj.data
    elseif type(obj.result) == "table" then
        r = obj.result
    end

    local dash = type(r.dash) == "table" and r.dash or nil
    local dash_videos = dash and type(dash.video) == "table" and dash.video or nil
    local has_dash = dash_videos ~= nil and #dash_videos > 0
    local is_durl = type(r.durl) == "table" and #r.durl > 0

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
        local q = tonum(r.quality)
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
    local is_preview = (tonum(r.is_preview) == 1) or (tonum(obj.is_preview) == 1)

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

    if type(r.support_formats) == "table" and #r.support_formats > 0 then
        for _, sf in ipairs(r.support_formats) do
            if type(sf) == "table" then
                local q = tonum(sf.quality or sf.qn)
                local desc = sf.new_description or sf.display_desc or sf.description or sf.format or ""
                push_quality(q, tostring(desc))
            end
        end
    elseif type(r.accept_quality) == "table" and #r.accept_quality > 0 then
        local descs = type(r.accept_description) == "table" and r.accept_description or {}
        for i, qv in ipairs(r.accept_quality) do
            push_quality(tonum(qv), tostring(descs[i] or ""))
        end
    end
    for q in pairs(avail) do
        push_quality(q, "")
    end
    table.sort(qualities, function(a, b)
        return a.qn > b.qn
    end)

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
                if type(v) == "table" and (max_id == nil or tonum(v.id) == max_id) then
                    cands[#cands + 1] = v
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
            return tostring(M.pick_best_url(a) or "") > tostring(M.pick_best_url(b) or "")
        end)

        local v, video_url = nil, nil
        for _, c in ipairs(cands) do
            local u = M.pick_best_url(c)
            if u then
                v = c
                video_url = u
                break
            end
        end

        local sel_qn = (v and tonum(v.id)) or target_qn
        local vmeta = QN_META[sel_qn] or {}
        local height = vmeta.height or (v and tonum(v.height)) or 1080
        local dr = vmeta.dr or "SDR"
        local quality_label = vmeta.label or find_quality_label(qualities, sel_qn) or tostring(sel_qn or "")

        local audio_url = nil
        local has_dolby_audio = false
        local has_hires_audio = false

        local dolby = type(dash.dolby) == "table" and dash.dolby or nil
        if dolby then
            local a = pick_audio_entry(dolby.audio)
            if a then
                audio_url = M.pick_best_url(a)
                has_dolby_audio = audio_url ~= nil
            end
        end
        if not audio_url and type(dash.flac) == "table" then
            local a = pick_audio_entry(dash.flac.audio)
            if a then
                audio_url = M.pick_best_url(a)
                has_hires_audio = audio_url ~= nil
            end
        end
        if not audio_url and type(dash.audio) == "table" then
            local best = nil
            for _, a in ipairs(dash.audio) do
                if M.pick_best_url(a) then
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
                audio_url = M.pick_best_url(best)
            end
        end

        if not video_url then
            return nil, "no-stream"
        end
        return {
            format_type = "dash",
            video_url = video_url,
            audio_url = audio_url,
            qn = sel_qn,
            height = height,
            dr = dr,
            quality_label = quality_label,
            qualities = qualities,
            has_dolby_audio = has_dolby_audio,
            has_hires_audio = has_hires_audio,
            requested_qn = req_num,
            downgraded = (req_num ~= nil and tonum(sel_qn) ~= req_num),
            available_qns = available_qns,
            is_preview = is_preview,
        }
    end

    if is_durl then
        local video_url = nil
        if #r.durl > 1 then
            local parts = {}
            local first_valid = nil
            for _, seg in ipairs(r.durl) do
                local u = M.pick_best_url(seg)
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
            local first = r.durl[1]
            video_url = M.pick_best_url(first)
        end
        if not video_url then
            video_url = M.pick_best_url({ backup_url = r.backup_url })
        end
        if not video_url then
            return nil, "no-stream"
        end
        local q = tonum(r.quality)
        local vmeta = QN_META[q] or {}
        local height = vmeta.height or 1080
        local dr = vmeta.dr or "SDR"
        local quality_label = vmeta.label or find_quality_label(qualities, q) or tostring(q or "")
        return {
            format_type = "durl",
            video_url = video_url,
            audio_url = nil,
            qn = q,
            height = height,
            dr = dr,
            quality_label = quality_label,
            qualities = qualities,
            has_dolby_audio = false,
            has_hires_audio = false,
            requested_qn = req_num,
            downgraded = (req_num ~= nil and tonum(q) ~= req_num),
            available_qns = available_qns,
            is_preview = is_preview,
        }
    end

    return nil, "no-stream"
end

-- ------------------------------------------------------------------ 缓存与网络

local view_cache = {}
local play_cache = {}
local wbi_cache = { at = 0, img_key = nil, sub_key = nil, buvid3 = nil, buvid_at = 0 }

function M.invalidate_cache()
    play_cache = {}
    view_cache = {}
    wbi_cache.at = 0
    wbi_cache.img_key = nil
    wbi_cache.sub_key = nil
end

local function cache_get(tbl, key, ttl)
    local e = tbl[key]
    if type(e) ~= "table" then
        return nil
    end
    if os.time() - (tonum(e.ts) or 0) > ttl then
        tbl[key] = nil
        return nil
    end
    return e.data
end

local function cache_put(tbl, key, data)
    if type(key) == "string" and key ~= "" and data ~= nil then
        tbl[key] = { ts = os.time(), data = data }
    end
end

--- 响应 dash.video / durl 实际包含的最高 qn（不盲信请求值）
local function max_avail_qn_of(play_json)
    if type(play_json) ~= "table" then
        return 0
    end
    local r = play_json
    if type(r.data) == "table" then
        r = r.data
    elseif type(r.result) == "table" then
        r = r.result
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

--- 写播放缓存：记录实际可用最高清晰度与请求值；降级响应不得覆盖更优缓存
local function cache_put_play(key, play_json, req_qn)
    if type(key) ~= "string" or key == "" or type(play_json) ~= "table" then
        return
    end
    local new_max = max_avail_qn_of(play_json)
    local old = cache_get(play_cache, key, PLAY_CACHE_TTL)
    if type(old) == "table" then
        local old_max = tonum(old.avail_max_qn) or 0
        if new_max < old_max then
            return
        end
    end
    cache_put(play_cache, key, {
        json = play_json,
        avail_max_qn = new_max,
        requested_qn = tonum(req_qn),
    })
end

-- ---------------------------------------------------------------- curl 配置

local curl_cookie_cfg_seq = 100000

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
        log_warn("[bili_vod] cookie-cfg: open-failed path=" .. tostring(path))
        return nil
    end
    local ok_w = f:write('header = "Cookie: ' .. curl_cookie_cfg_escape(cookie) .. '"\n')
    f:close()
    if not ok_w then
        pcall(os.remove, path)
        log_warn("[bili_vod] cookie-cfg: write-failed path=" .. tostring(path))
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

local function run_curl(url, referer, cookie, cb)
    local args = {
        "curl", "-s", "--compressed", "--max-time", tostring(CURL_TIMEOUT),
        "--noproxy", "*",
        "-A", CHROME_UA,
        "-H", "Referer: " .. tostring(referer or DEFAULT_REFERER),
        "-H", "Origin: https://www.bilibili.com",
    }
    local cfg_path = make_curl_cookie_cfg(cookie)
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
        local json = json_parse(tostring(res.stdout or ""))
        if not json then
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

    mp.add_timeout(CURL_TIMEOUT + 4, function()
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

local function key_from_url(u)
    u = tostring(u or "")
    return u:match("([^/]+)%.[^./]+$") or u:match("([^/]+)$")
end

local wbi_waiters = nil

local function ensure_wbi_and_buvid(user_cookie, cb)
    local now = os.time()
    local need_wbi = not (wbi_cache.img_key and wbi_cache.sub_key and (now - wbi_cache.at) < WBI_CACHE_TTL)
    local has_user_b3 = type(user_cookie) == "string" and user_cookie:find("buvid3=", 1, true) ~= nil
    local need_b3 = not has_user_b3 and not (wbi_cache.buvid3 and (now - wbi_cache.buvid_at) < WBI_CACHE_TTL)

    if not need_wbi and not need_b3 then
        cb(wbi_cache.img_key, wbi_cache.sub_key, wbi_cache.buvid3)
        return
    end

    if wbi_waiters then
        wbi_waiters[#wbi_waiters + 1] = cb
        return
    end
    wbi_waiters = { cb }

    local pending = (need_wbi and 1 or 0) + (need_b3 and 1 or 0)
    local function step()
        pending = pending - 1
        if pending <= 0 then
            local q = wbi_waiters or {}
            wbi_waiters = nil
            for i = 1, #q do
                pcall(q[i], wbi_cache.img_key, wbi_cache.sub_key, wbi_cache.buvid3)
            end
        end
    end

    if need_wbi then
        run_curl("https://api.bilibili.com/x/web-interface/nav", DEFAULT_REFERER, user_cookie, function(nav)
            if type(nav) == "table" and type(nav.data) == "table" and type(nav.data.wbi_img) == "table" then
                local ik = key_from_url(nav.data.wbi_img.img_url)
                local sk = key_from_url(nav.data.wbi_img.sub_url)
                if type(ik) == "string" and ik ~= "" and type(sk) == "string" and sk ~= "" then
                    wbi_cache.img_key = ik
                    wbi_cache.sub_key = sk
                    wbi_cache.at = os.time()
                end
            end
            step()
        end)
    end

    if need_b3 then
        run_curl("https://api.bilibili.com/x/frontend/finger/spi", DEFAULT_REFERER, user_cookie, function(spi)
            if type(spi) == "table" and type(spi.data) == "table" then
                local b3 = spi.data.b_3 or spi.data.buvid3
                if type(b3) == "string" and b3 ~= "" then
                    wbi_cache.buvid3 = b3
                    wbi_cache.buvid_at = os.time()
                end
            end
            step()
        end)
    end
end

local function build_cookie(user_cookie, buvid3, ts)
    local parts = {}
    if type(user_cookie) == "string" and user_cookie ~= "" then
        parts[#parts + 1] = user_cookie
    end
    if type(buvid3) == "string" and buvid3 ~= "" then
        if not (type(user_cookie) == "string" and user_cookie:find("buvid3=", 1, true)) then
            parts[#parts + 1] = "buvid3=" .. buvid3
        end
    end
    if not (type(user_cookie) == "string" and user_cookie:find("b_nut=", 1, true)) then
        parts[#parts + 1] = "b_nut=" .. tostring(ts or os.time())
    end
    return table.concat(parts, "; ")
end

local function vid_from_parsed(parsed)
    parsed = type(parsed) == "table" and parsed or {}
    local id = tostring(parsed.id or "")
    local bv = id:match("^([Bb][Vv][%w]+)$")
    if bv then
        return "BV" .. bv:sub(3), nil, "bvid=" .. ("BV" .. bv:sub(3))
    end
    local av = id:match("^[Aa][Vv](%d+)$") or id:match("^(%d+)$")
    if av then
        return nil, av, "aid=" .. av
    end
    return nil, nil, nil
end

--- 异步解析普通视频直链。cb(result, nil) 或 cb(nil, err)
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
    local bvid, aid, id_key = vid_from_parsed(parsed)
    if not id_key then
        cb(nil, "bad-video-id")
        return cancel
    end

    local page_num = math.max(1, math.floor(tonum(parsed and parsed.p) or 1))
    local user_cookie = get_cookie()
    local auth_tag = (type(user_cookie) == "string" and user_cookie ~= "") and "1" or "0"
    local auth_ver = get_auth_version()
    local qnum = tonum(req_qn) or 127

    local cached_raw_view = cache_get(view_cache, id_key, VIEW_CACHE_TTL)

    local function after_view(raw_view, view_err)
        if cancelled then return end
        if not raw_view then
            cb(nil, view_err or "view-failed")
            return
        end
        local view, verr = M.parse_view(raw_view, page_num)
        if not view then
            cb(nil, verr or "view-parse-failed")
            return
        end
        if view.redirect_url and view.redirect_url:find("/bangumi/play/", 1, true) then
            cb({ redirect_url = view.redirect_url }, nil)
            return
        end
        if view.cid == nil then
            cb(nil, "no-cid")
            return
        end

        local function fmt_id(v)
            if type(v) == "number" then return string.format("%.0f", v) end
            return tostring(v or "")
        end
        local video_id = view.bvid or (view.aid and ("av" .. fmt_id(view.aid)) or parsed.id)
        local referer = "https://www.bilibili.com/video/" .. tostring(video_id) .. "/"
        local pkey = id_key .. ":" .. fmt_id(view.cid) .. ":" .. auth_tag .. ":v" .. tostring(auth_ver)

        local function finish_with_play_json(play_json)
            if cancelled then return end
            local play, perr = M.parse_playurl(play_json, req_qn)
            if not play then
                cb(nil, perr or "play-parse-failed")
                return
            end
            log_info(string.format(
                "[bili_vod] resolved bvid=%s req_qn=%s actual_qn=%s downgraded=%s auth=%s avail=[%s]",
                tostring(view.bvid or video_id), tostring(play.requested_qn), tostring(play.qn),
                tostring(play.downgraded == true), auth_tag,
                table.concat(play.available_qns or {}, ",")))
            cb({
                video_url = play.video_url,
                audio_url = play.audio_url,
                qn = play.qn,
                height = play.height,
                dr = play.dr,
                quality_label = play.quality_label,
                qualities = play.qualities,
                has_dolby_audio = play.has_dolby_audio,
                has_hires_audio = play.has_hires_audio,
                format_type = play.format_type,
                pages = view.pages,
                current_page = view.current_page,
                title = view.title,
                part = view.part,
                cid = view.cid,
                aid = view.aid,
                bvid = view.bvid,
                duration = view.duration,
                referer = referer,
                requested_qn = play.requested_qn,
                downgraded = play.downgraded,
                available_qns = play.available_qns,
                is_preview = play.is_preview,
            }, nil)
        end

        local cached_play = cache_get(play_cache, pkey, PLAY_CACHE_TTL)
        if cached_play and type(cached_play.json) == "table" then
            -- 若请求特定 qn 且缓存里不含可用流（可能刚切了高画质或需要重拉），允许重拉一次；
            -- 否则直接复用缓存完成 0ms 清晰度切换。
            local req_num = tonum(req_qn)
            local hit_ok = true
            if req_num then
                local test_play = M.parse_playurl(cached_play.json, req_num)
                if not test_play or test_play.downgraded or tonum(test_play.qn) ~= req_num then
                    hit_ok = false
                end
            else
                -- 默认/“best”请求必须只有在缓存是按最高画质请求时才复用，
                -- 避免先前 qn=32 的低画质缓存污染后续 best 请求。
                local cached_req = tonum(cached_play.requested_qn)
                if cached_req ~= nil and cached_req < 127 then
                    hit_ok = false
                end
            end
            if hit_ok then
                finish_with_play_json(cached_play.json)
                return
            end
        end

        ensure_wbi_and_buvid(user_cookie, function(img_key, sub_key, buvid3)
            if cancelled then return end
            local ts = os.time()
            local cookie_hdr = build_cookie(user_cookie, buvid3, ts)
            local try_look = not (type(user_cookie) == "string" and user_cookie ~= "")

            local function fallback_legacy_playurl(reason)
                if reason then
                    log_warn("[bili_vod] wbi->legacy reason=" .. tostring(reason))
                end
                local q_param = view.bvid and ("bvid=" .. view.bvid) or ("aid=" .. fmt_id(view.aid))
                local legacy_url = "https://api.bilibili.com/x/player/playurl?" .. q_param
                    .. "&cid=" .. fmt_id(view.cid)
                    .. "&qn=" .. tostring(qnum)
                    .. "&fnval=" .. tostring(FNVAL_FULL)
                    .. "&fnver=0&fourk=1"
                    .. (try_look and "&try_look=1" or "")
                local legacy_cancel = run_curl(legacy_url, referer, cookie_hdr, function(ljson, lerr)
                    if cancelled then return end
                    if not ljson then
                        cb(nil, lerr or "playurl-failed")
                        return
                    end
                    if ljson.code ~= nil and tonum(ljson.code) ~= 0 then
                        cb(nil, err_text(ljson))
                        return
                    end
                    cache_put_play(pkey, ljson, req_qn)
                    finish_with_play_json(ljson)
                end)
                track(legacy_cancel)
            end

            if type(img_key) == "string" and img_key ~= "" and type(sub_key) == "string" and sub_key ~= "" then
                local params = {
                    cid = tostring(view.cid),
                    qn = tostring(qnum),
                    fnval = tostring(FNVAL_FULL),
                    fnver = "0",
                    fourk = "1",
                    web_location = "1315873",
                    dm_img_list = "[]",
                    dm_img_str = DM_IMG_STR,
                    dm_cover_img_str = DM_COVER_IMG_STR,
                    dm_img_inter = DM_IMG_INTER,
                }
                if try_look then
                    params.try_look = "1"
                end
                if view.bvid then
                    params.bvid = view.bvid
                elseif view.aid then
                    params.avid = fmt_id(view.aid)
                else
                    params.avid = fmt_id(aid)
                end
                local qs = M._wbi_sign(params, img_key, sub_key, ts)
                local wbi_url = "https://api.bilibili.com/x/player/wbi/playurl?" .. qs
                local wbi_cancel = run_curl(wbi_url, referer, cookie_hdr, function(wjson, werr)
                    if cancelled then return end
                    if type(wjson) == "table" and (wjson.code == nil or tonum(wjson.code) == 0) then
                        local ok_play = M.parse_playurl(wjson, req_qn)
                        if ok_play then
                            cache_put_play(pkey, wjson, req_qn)
                            finish_with_play_json(wjson)
                            return
                        end
                        fallback_legacy_playurl("parse-no-stream")
                        return
                    end
                    if type(wjson) ~= "table" then
                        fallback_legacy_playurl("curl-" .. tostring(werr or "failed"))
                    else
                        fallback_legacy_playurl("code=" .. tostring(wjson.code))
                    end
                end)
                track(wbi_cancel)
            else
                fallback_legacy_playurl("no-wbi-key")
            end
        end)
    end

    if cached_raw_view then
        -- 提前预热 WBI 密钥，但无需重复请求 view
        after_view(cached_raw_view, nil)
        return cancel
    end

    -- 第 1 阶段并发：view + WBI/buvid3 预热
    local got_view = false
    local view_res, view_err_msg = nil, nil
    ensure_wbi_and_buvid(user_cookie, function() end)

    local view_url = "https://api.bilibili.com/x/web-interface/view?" .. id_key
    local view_cancel = run_curl(view_url, DEFAULT_REFERER, user_cookie, function(vjson, verr)
        if cancelled then return end
        if got_view then return end
        got_view = true
        if vjson and (vjson.code == nil or tonum(vjson.code) == 0) then
            cache_put(view_cache, id_key, vjson)
        end
        view_res, view_err_msg = vjson, verr
        after_view(view_res, view_err_msg)
    end)
    track(view_cancel)

    return cancel
end

return M
