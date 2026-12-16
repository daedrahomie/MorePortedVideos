--[[
    liquid_glass_ui / services / web_subtitles.lua

    网页直连字幕：站内字幕发现、纯函数转换器、B 站 WBI 签名、独立 CC 轨挂载。

    设计要点
      * 纯 Lua RFC 1321 MD5（LuaJIT bit 优先，无 bit 时退回纯算术），无外部依赖。
      * B 站 WBI 签名：mixinKeyEncTab 取前 32 项 + RFC3986 编码 + w_rid。
      * 字幕转换器全部是纯函数，可单测：
          M.bili_json_to_cues / M.clean_vtt_to_cues / M.json3_to_cues / M.cues_to_srt
      * 字幕缓存统一落 ~~/cache/lg_web_subs（不可用时回落 %TEMP%\lg_web_subs）。
      * 独立 CC 轨：只按 track id 精确移除“我们自己挂的那一条”，绝不动
        sub-visibility / sub-pos，也绝不裸调 sub-remove。

    API
      M._md5(str)                                   -> 32 位小写 hex
      M._wbi_sign(params, img_key, sub_key[, ts])   -> 已签名 query string
      M.bili_json_to_cues(json_text)                -> { {start,stop,text}, ... }
      M.clean_vtt_to_cues(vtt_text)                 -> 同上（兼容 YouTube 自动字幕）
      M.json3_to_cues(json3_text)                   -> 同上
      M.cues_to_srt(cues)                           -> UTF-8 SRT 文本
      M.discover_youtube(meta)                      -> { tracks, need_login = false }
      M.discover_bilibili(id, cid, page_num, cookie_header, cb)
                                                    -> cb({ cid, tracks, need_login }, err)
      M.load_track(track, opts, cb)                 -> cb({ srt_path, cues, track }, err)
      M.mount_standalone(srt_path, label)           -> ok[, err]
      M.unmount() / M.cleanup()
]]

local mp = require("mp")
local utils = require("mp.utils")

local M = {}

local CACHE_SUB = "lg_web_subs"
local CHROME_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
local REFERER = "https://www.bilibili.com/"
local cookie_provider = nil
local last_bili_cookie = nil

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

-- ------------------------------------------------------------------ MD5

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
        -- 先截掉高 s 位再左移，保证乘积 < 2^32（double 可精确表示）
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

--- 纯 Lua RFC 1321 MD5（返回 32 位小写 hex）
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

--- B 站 WBI 签名：返回完整 query string（含 wts 与 w_rid）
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

local WBI_TTL = 3600
local wbi_cache = { at = 0, img_key = nil, sub_key = nil, buvid3 = nil, buvid_at = 0 }

local function key_from_url(u)
    u = tostring(u or "")
    return u:match("([^/]+)%.[^./]+$") or u:match("([^/]+)$")
end

-- ------------------------------------------------------------------ 纯函数工具

--- 码点 → UTF-8 字节串
local function utf8_char(cp)
    cp = math.floor(tonumber(cp) or 0)
    if cp < 0 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then
        cp = 0xFFFD
    end
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 64), 0x80 + (cp % 64))
    elseif cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 4096),
            0x80 + (math.floor(cp / 64) % 64), 0x80 + (cp % 64))
    end
    return string.char(0xF0 + math.floor(cp / 262144),
        0x80 + (math.floor(cp / 4096) % 64),
        0x80 + (math.floor(cp / 64) % 64), 0x80 + (cp % 64))
end
M._utf8_char = utf8_char

local function html_unescape(s)
    s = tostring(s or "")
    s = s:gsub("&#[xX](%x+);", function(h) return utf8_char(tonumber(h, 16)) end)
    s = s:gsub("&#(%d+);", function(d) return utf8_char(tonumber(d, 10)) end)
    s = s:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", '"'):gsub("&apos;", "'")
    s = s:gsub("&nbsp;", "\194\160")
    s = s:gsub("&amp;", "&")
    return s
end

local function trim(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function strip_bom_ws(s)
    s = tostring(s or ""):gsub("^\239\187\191", "")
    local i = 1
    local n = #s
    while i <= n and s:byte(i) <= 32 do
        i = i + 1
    end
    return s:sub(i)
end

local function sort_cues(cues)
    table.sort(cues, function(a, b)
        if a.start ~= b.start then return a.start < b.start end
        return a.stop < b.stop
    end)
    return cues
end

local function parse_vtt_time(s)
    if type(s) ~= "string" then return nil end
    s = trim(s)
    local a, b, c, d = s:match("^(%d+):(%d+):(%d+)[%.,](%d+)$")
    if a then
        return tonumber(a) * 3600 + tonumber(b) * 60 + tonumber(c) + tonumber(d) / (10 ^ #d)
    end
    a, b, c = s:match("^(%d+):(%d+)[%.,](%d+)$")
    if a then
        return tonumber(a) * 60 + tonumber(b) + tonumber(c) / (10 ^ #c)
    end
    a, b, c = s:match("^(%d+):(%d+):(%d+)$")
    if a then
        return tonumber(a) * 3600 + tonumber(b) * 60 + tonumber(c)
    end
    a, b = s:match("^(%d+):(%d+)$")
    if a then
        return tonumber(a) * 60 + tonumber(b)
    end
    return nil
end

-- ------------------------------------------------------------------ 转换器

--- B 站字幕 JSON：{ body = { { from=秒, to=秒, content=文本 }, ... } }
function M.bili_json_to_cues(json_text)
    local out = {}
    local data = json_parse(json_text)
    if not data or type(data.body) ~= "table" then
        return out
    end
    for _, b in ipairs(data.body) do
        if type(b) == "table" then
            local content = b.content
            if type(content) == "string" then
                content = content:gsub("\r", "")
                content = content:gsub("^\n+", ""):gsub("%s+$", "")
                if content ~= "" then
                    local from = tonumber(b.from) or 0
                    local to = tonumber(b.to) or from
                    if to - from < 0.3 then
                        to = from + 0.3
                    end
                    out[#out + 1] = { start = from, stop = to, text = content }
                end
            end
        end
    end
    return sort_cues(out)
end

--- VTT → cues：兼容 YouTube 人工字幕与自动字幕（滚动行、内联时间标签、实体）
function M.clean_vtt_to_cues(vtt_text)
    local out = {}
    if type(vtt_text) ~= "string" or vtt_text == "" then
        return out
    end
    local text = vtt_text:gsub("\r\n", "\n"):gsub("\r", "\n"):gsub("^\239\187\191", "")
    local lines = {}
    for line in (text .. "\n"):gmatch("(.-)\n") do
        lines[#lines + 1] = line
    end

    -- 空行分块
    local blocks, cur = {}, {}
    for _, line in ipairs(lines) do
        if line:match("^%s*$") then
            if #cur > 0 then
                blocks[#blocks + 1] = cur
                cur = {}
            end
        else
            cur[#cur + 1] = line
        end
    end
    if #cur > 0 then
        blocks[#blocks + 1] = cur
    end

    local items = {}
    for _, blk in ipairs(blocks) do
        local ts_idx = nil
        local skip = false
        for i, line in ipairs(blk) do
            if i == 1 then
                local fl = (line:match("^%s*(%S+)") or ""):lower()
                if fl == "webvtt" or fl == "kind:" or fl == "language:"
                    or fl == "note" or fl == "style" or fl == "region" then
                    skip = true
                    break
                end
            end
            if line:find("-->", 1, true) then
                ts_idx = i
                break
            end
        end
        if ts_idx and not skip then
            local ts_line = blk[ts_idx]
            local arrow = ts_line:find("-->", 1, true)
            local lhs = ts_line:sub(1, arrow - 1)
            local rhs = ts_line:sub(arrow + 3)
            local start_s = lhs:match("^%s*(%S+)")
            local stop_s = rhs:match("^%s*(%S+)")
            local start = parse_vtt_time(start_s)
            local stop = parse_vtt_time(stop_s)
            if start and stop then
                local payload = {}
                for i = ts_idx + 1, #blk do
                    local line = blk[i]
                    line = line:gsub("<[^>]*>", "")          -- <00:00:01.200> / <c> / <c.color...> / <b> ...
                    line = html_unescape(line)
                    line = trim(line)
                    if line ~= "" then
                        payload[#payload + 1] = line
                    end
                end
                if #payload > 0 then
                    items[#items + 1] = { start = start, stop = stop, lines = payload }
                end
            end
        end
    end

    -- YouTube 自动字幕滚动行去重 + 相邻同文合并
    local prev_last = nil
    for _, it in ipairs(items) do
        local dur = it.stop - it.start
        if dur >= 0.05 then
            local ls = {}
            for _, l in ipairs(it.lines) do ls[#ls + 1] = l end
            if #ls >= 2 and prev_last ~= nil and ls[1] == prev_last then
                table.remove(ls, 1)
            end
            if #ls > 0 then
                local cue_text = table.concat(ls, "\n")
                prev_last = ls[#ls]
                local last = out[#out]
                if last and last.text == cue_text and it.start <= last.stop + 0.1 then
                    if it.stop > last.stop then
                        last.stop = it.stop
                    end
                else
                    local stop = it.stop
                    if stop <= it.start then
                        stop = it.start + 0.05
                    end
                    out[#out + 1] = { start = it.start, stop = stop, text = cue_text }
                end
            end
        end
    end
    return sort_cues(out)
end

--- YouTube json3 → cues
function M.json3_to_cues(json3_text)
    local out = {}
    local data = json_parse(json3_text)
    if not data or type(data.events) ~= "table" then
        return out
    end
    for _, ev in ipairs(data.events) do
        if type(ev) == "table" and type(ev.segs) == "table" then
            local parts = {}
            for _, seg in ipairs(ev.segs) do
                if type(seg) == "table" and type(seg.utf8) == "string" then
                    parts[#parts + 1] = seg.utf8
                end
            end
            local text = table.concat(parts)
            text = text:gsub("\r", ""):gsub("^%s+", ""):gsub("%s+$", "")
            if text ~= "" then
                local start = (tonumber(ev.tStartMs) or 0) / 1000
                local dur = (tonumber(ev.dDurationMs) or 0) / 1000
                local stop = start + dur
                if stop <= start then
                    stop = start + 0.3
                end
                out[#out + 1] = { start = start, stop = stop, text = text }
            end
        end
    end
    return sort_cues(out)
end

local function srt_time(sec)
    sec = math.max(0, tonumber(sec) or 0)
    local ms = math.floor(sec * 1000 + 0.5)
    local h = math.floor(ms / 3600000)
    ms = ms % 3600000
    local m = math.floor(ms / 60000)
    ms = ms % 60000
    local s = math.floor(ms / 1000)
    ms = ms % 1000
    return string.format("%02d:%02d:%02d,%03d", h, m, s, ms)
end

--- cues → 合法 UTF-8 SRT 文本
function M.cues_to_srt(cues)
    local out = {}
    local idx = 0
    for _, c in ipairs(cues or {}) do
        if type(c) == "table" then
            local text = tostring(c.text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
            if text ~= "" then
                idx = idx + 1
                local start = tonumber(c.start) or 0
                local stop = tonumber(c.stop) or (start + 0.3)
                if stop <= start then stop = start + 0.3 end
                out[#out + 1] = tostring(idx) .. "\n" .. srt_time(start)
                    .. " --> " .. srt_time(stop) .. "\n" .. text .. "\n\n"
            end
        end
    end
    return table.concat(out)
end

-- ------------------------------------------------------------------ 站内发现

--- YouTube：委托 ytdlp.extract_youtube_subtitles(meta)
function M.discover_youtube(meta)
    local tracks = {}
    local ok, ytdlp = pcall(require, "services.ytdlp")
    if ok and type(ytdlp) == "table" and type(ytdlp.extract_youtube_subtitles) == "function" then
        local ok2, res = pcall(ytdlp.extract_youtube_subtitles, meta)
        if ok2 and type(res) == "table" then
            for _, t in ipairs(res) do
                if type(t) == "table" then
                    if t.site == nil then t.site = "youtube" end
                    tracks[#tracks + 1] = t
                end
            end
        end
    end
    return { tracks = tracks, need_login = false }
end

local function norm_url(u)
    u = tostring(u or "")
    if u:sub(1, 2) == "//" then
        return "https:" .. u
    end
    if u:match("^%a[%w+.-]*://") then
        return u
    end
    if u ~= "" then
        return "https://" .. u
    end
    return u
end

local function curl_config_escape(s)
    local v = tostring(s or ""):gsub("[\r\n]", "")
    v = v:gsub("\\", "\\\\"):gsub('"', '\\"')
    return v
end

local curl_cookie_cfg_seq = 500000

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

--- 异步 curl：cb(body|nil, err|nil)；返回 cancel() 闭包（spawn 失败返回 false）
local function curl_async(o, cb)
    o = type(o) == "table" and o or {}
    cb = cb or function() end
    local args = { "curl", "-s" }
    if o.fail ~= false then
        args[#args + 1] = "-f"
    end
    args[#args + 1] = "--compressed"
    args[#args + 1] = "--max-time"
    args[#args + 1] = tostring(o.max_time or 12)
    if type(o.proxy_url) == "string" and o.proxy_url ~= "" then
        args[#args + 1] = "--proxy"
        args[#args + 1] = o.proxy_url
    elseif o.noproxy then
        args[#args + 1] = "--noproxy"
        args[#args + 1] = "*"
    end
    args[#args + 1] = "-A"
    args[#args + 1] = o.ua or CHROME_UA
    local cookie = (type(o.cookie) == "string" and o.cookie ~= "") and o.cookie or nil
    for _, h in ipairs(o.headers or {}) do
        if type(h) == "string" then
            local c = h:match("^%s*[Cc][Oo][Oo][Kk][Ii][Ee]%s*:%s*(.*)$")
            if c ~= nil then
                cookie = c
            else
                args[#args + 1] = "-H"
                args[#args + 1] = h
            end
        end
    end
    local cfg_path = make_curl_cookie_cfg(cookie)
    if cfg_path ~= nil then
        args[#args + 1] = "-K"
        args[#args + 1] = cfg_path
    end
    args[#args + 1] = o.url

    local finished = false
    local handle = nil
    local timer = nil
    local function cleanup_cfg()
        if cfg_path ~= nil then
            local p = cfg_path
            cfg_path = nil
            cleanup_curl_cookie_cfg(p)
        end
    end
    local function finish(body, err)
        if finished then return end
        finished = true
        cleanup_cfg()
        if timer then
            pcall(function() timer:kill() end)
            timer = nil
        end
        cb(body, err)
    end

    local cmd = {
        name = "subprocess", playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = args,
    }
    local ok, h = pcall(mp.command_native_async, cmd, function(success, res)
        cleanup_cfg()
        if finished then return end
        handle = nil
        local r = type(res) == "table" and res or {}
        local status = tonumber(r.status) or 0
        local out = (success and status == 0) and tostring(r.stdout or "") or ""
        if success and status == 0 and out ~= "" then
            finish(out, nil)
        else
            local e = tostring(r.stderr or "")
            if (not success or status ~= 0) and e ~= "" then
                finish(nil, e:sub(1, 160))
            elseif status ~= 0 then
                finish(nil, "exit-" .. tostring(status))
            elseif e ~= "" and out == "" then
                finish(nil, e:sub(1, 160))
            else
                finish(nil, "empty")
            end
        end
    end)
    if not ok or not h then
        cleanup_cfg()
        cb(nil, "spawn-failed")
        return false
    end
    if finished then
        cleanup_cfg()
        return function() end
    end
    handle = h
    local max_time = tonumber(o.max_time) or 15
    if type(mp) == "table" and type(mp.add_timeout) == "function" then
        local ok_t, t = pcall(mp.add_timeout, max_time + 5, function()
            if finished then return end
            if handle ~= nil then
                local h0 = handle
                handle = nil
                pcall(mp.abort_async_command, h0)
            end
            cleanup_cfg()
            finish(nil, "timeout")
        end)
        if ok_t and t then timer = t end
    end
    return function()
        if finished then
            cleanup_cfg()
            return
        end
        finished = true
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

local function bili_headers(cookie)
    local h = { "Referer: " .. REFERER }
    if type(cookie) == "string" and cookie ~= "" then
        h[#h + 1] = "Cookie: " .. cookie
    end
    return h
end

local function has_sessdata(c)
    return type(c) == "string" and c:find("SESSDATA=", 1, true) ~= nil
end

local function get_bili_cookie_header()
    local candidates = {}
    if type(cookie_provider) == "function" then
        local ok, v = pcall(cookie_provider)
        if ok and type(v) == "string" and v ~= "" then
            candidates[#candidates + 1] = v
        end
    end
    local ok_a, bili_auth = pcall(require, "services.bili_auth")
    if ok_a and type(bili_auth) == "table" and type(bili_auth.cookie_header) == "function" then
        local ok2, v = pcall(bili_auth.cookie_header)
        if ok2 and type(v) == "string" and v ~= "" then
            candidates[#candidates + 1] = v
        end
    end
    if type(last_bili_cookie) == "string" and last_bili_cookie ~= "" then
        candidates[#candidates + 1] = last_bili_cookie
    end
    for _, c in ipairs(candidates) do
        if has_sessdata(c) then
            return c
        end
    end
    return candidates[1]
end

--- 注入 Cookie 头提供者（通常接 bili_auth.cookie_header）
function M.set_cookie_provider(fn)
    cookie_provider = type(fn) == "function" and fn or nil
end

local function get_wbi_keys_async(cookie_header, cb)
    local now = os.time()
    if wbi_cache.img_key and wbi_cache.sub_key and (now - wbi_cache.at) < WBI_TTL then
        cb(wbi_cache.img_key, wbi_cache.sub_key)
        return
    end
    curl_async({
        url = "https://api.bilibili.com/x/web-interface/nav",
        headers = bili_headers(cookie_header),
        fail = true, max_time = 8, noproxy = true,
    }, function(body)
        local nav = body and json_parse(body) or nil
        if type(nav) == "table" and type(nav.data) == "table" and type(nav.data.wbi_img) == "table" then
            local ik = key_from_url(nav.data.wbi_img.img_url)
            local sk = key_from_url(nav.data.wbi_img.sub_url)
            if type(ik) == "string" and ik ~= "" and type(sk) == "string" and sk ~= "" then
                wbi_cache.img_key = ik
                wbi_cache.sub_key = sk
                wbi_cache.at = os.time()
            end
        end
        cb(wbi_cache.img_key, wbi_cache.sub_key)
    end)
end

local function get_buvid3_async(cookie_header, cb)
    local now = os.time()
    if wbi_cache.buvid3 and (now - wbi_cache.buvid_at) < WBI_TTL then
        cb(wbi_cache.buvid3)
        return
    end
    curl_async({
        url = "https://api.bilibili.com/x/frontend/finger/spi",
        headers = bili_headers(cookie_header),
        fail = true, max_time = 8, noproxy = true,
    }, function(body)
        local spi = body and json_parse(body) or nil
        if type(spi) == "table" and type(spi.data) == "table" then
            local b3 = spi.data.b_3 or spi.data.buvid3
            if type(b3) == "string" and b3 ~= "" then
                wbi_cache.buvid3 = b3
                wbi_cache.buvid_at = os.time()
                cb(b3)
                return
            end
        end
        cb(wbi_cache.buvid3)
    end)
end

--- B 站字幕发现：view 取 cid → WBI 签名 player/wbi/v2 → 字幕列表
--- cb({ cid = cid, tracks = {...}, need_login = bool }, err|nil)
function M.discover_bilibili(id, cid, page_num, cookie_header, cb)
    local function finish(res, err)
        if cb then cb(res, err) end
    end
    if type(cookie_header) == "string" and cookie_header ~= "" then
        last_bili_cookie = cookie_header
    end
    local raw_id = trim(tostring(id or ""))
    if raw_id == "" then
        finish({ cid = cid, tracks = {}, need_login = false }, "bad-id")
        return false
    end

    local bvid, aid
    local bv_cap = raw_id:match("[Bb][Vv]([%w]+)")
    local av_cap = raw_id:match("^[aA][vV](%d+)$")
        or raw_id:match("[?&]aid=(%d+)")
        or raw_id:match("[/^]av(%d+)")
    if bv_cap then
        bvid = "BV" .. bv_cap
    elseif av_cap then
        aid = av_cap
    else
        bvid = raw_id
    end

    local view_url
    if bvid then
        view_url = "https://api.bilibili.com/x/web-interface/view?bvid=" .. urlencode(bvid)
    else
        view_url = "https://api.bilibili.com/x/web-interface/view?aid=" .. urlencode(aid)
    end

    local spawned = curl_async({
        url = view_url,
        headers = bili_headers(cookie_header),
        fail = true, max_time = 10, noproxy = true,
    }, function(body, err)
        if not body then
            finish({ cid = cid, tracks = {}, need_login = false }, err or "view-failed")
            return
        end
        local obj = json_parse(body)
        local data = (type(obj) == "table" and type(obj.data) == "table") and obj.data or nil
        if not data then
            finish({ cid = cid, tracks = {}, need_login = false }, "view-parse-failed")
            return
        end

        local view_cid = data.cid
        local pnum_raw = tonumber(page_num)
        local pnum = pnum_raw or 1
        if type(data.pages) == "table" then
            local matched = nil
            for idx, pg in ipairs(data.pages) do
                if type(pg) == "table" then
                    local pno = tonumber(pg.page)
                    if pno ~= nil then
                        if pno == pnum then
                            matched = pg
                            break
                        end
                    elseif idx == pnum then
                        matched = pg
                    end
                end
            end
            if not matched then
                local pg = data.pages[pnum]
                if type(pg) == "table" and pg.page == nil then
                    matched = pg
                end
            end
            if type(matched) == "table" and matched.cid ~= nil then
                view_cid = matched.cid
            end
        end
        if pnum_raw ~= nil and view_cid ~= nil and view_cid ~= "" and view_cid ~= 0 then
            cid = view_cid
        elseif cid == nil or cid == "" or cid == 0 then
            cid = view_cid
        end
        if cid == nil or cid == "" then
            finish({ cid = nil, tracks = {}, need_login = false }, "no-cid")
            return
        end

        local view_subtitles = {}
        if type(data.subtitle) == "table" and type(data.subtitle.list) == "table" then
            view_subtitles = data.subtitle.list
        end

        get_wbi_keys_async(cookie_header, function(img_key, sub_key)
            if not img_key or not sub_key then
                finish({ cid = cid, tracks = {}, need_login = false }, "no-wbi-keys")
                return
            end

            local function fetch_player(cookie_final)
                if type(cookie_final) == "string" and cookie_final ~= "" then
                    last_bili_cookie = cookie_final
                end
                local params = { cid = tostring(cid) }
                if bvid then
                    params.bvid = bvid
                else
                    params.aid = tostring(aid)
                end
                local qs = M._wbi_sign(params, img_key, sub_key)
                local player_url = "https://api.bilibili.com/x/player/wbi/v2?" .. qs

                curl_async({
                    url = player_url,
                    headers = bili_headers(cookie_final),
                    fail = true, max_time = 10, noproxy = true,
                }, function(body2, err2)
                    if not body2 then
                        finish({ cid = cid, tracks = {}, need_login = false }, err2 or "player-failed")
                        return
                    end
                    local obj2 = json_parse(body2)
                    local d2 = (type(obj2) == "table" and type(obj2.data) == "table") and obj2.data or nil
                    if not d2 then
                        finish({ cid = cid, tracks = {}, need_login = false }, "player-parse-failed")
                        return
                    end

                    local function track_from(s, needs_login)
                        if type(s) ~= "table" then return nil end
                        local lang = tostring(s.lan or s.lang or "")
                        local u = norm_url(s.subtitle_url or s.url or "")
                        return {
                            id = tostring(s.id or lang),
                            lang = lang,
                            label = tostring(s.lan_doc or s.label or lang),
                            url = u,
                            site = "bilibili",
                            auto = (tonumber(s.ai_type) == 1) or (lang:match("^ai%-") ~= nil),
                            needs_login = needs_login == true,
                            cookie = cookie_final,
                        }
                    end

                    local tracks = {}
                    local subs = (type(d2.subtitle) == "table" and type(d2.subtitle.subtitles) == "table")
                        and d2.subtitle.subtitles or {}
                    for _, s in ipairs(subs) do
                        local t = track_from(s, false)
                        if t and t.url ~= "" then
                            tracks[#tracks + 1] = t
                        end
                    end

                    if #tracks == 0 and d2.need_login_subtitle == true and #view_subtitles > 0 then
                        for _, s in ipairs(view_subtitles) do
                            local t = track_from(s, true)
                            if t then
                                tracks[#tracks + 1] = t
                            end
                        end
                        finish({ cid = cid, tracks = tracks, need_login = true }, nil)
                    else
                        finish({ cid = cid, tracks = tracks, need_login = false }, nil)
                    end
                end)
            end

            if type(cookie_header) ~= "string" or cookie_header == "" then
                get_buvid3_async(cookie_header, function(b3)
                    fetch_player(b3 and ("buvid3=" .. b3) or cookie_header)
                end)
            else
                fetch_player(cookie_header)
            end
        end)
    end)

    return spawned
end

-- ------------------------------------------------------------------ 缓存 / 文件

local function ensure_dir()
    local dir
    local ok, base = pcall(mp.command_native, { "expand-path", "~~/cache" })
    if ok and type(base) == "string" and base ~= "" and not base:find("~~", 1, true) then
        dir = base .. "\\" .. CACHE_SUB
    else
        dir = (os.getenv("TEMP") or ".") .. "\\" .. CACHE_SUB
    end
    dir = dir:gsub("/", "\\")
    local info = utils.file_info(dir)
    if not (info and info.is_dir) then
        pcall(function()
            mp.command_native({
                name = "subprocess", playback_only = false,
                capture_stdout = true, capture_stderr = true,
                args = { "cmd", "/c", "mkdir", dir },
            })
        end)
    end
    return dir
end

local file_seq = 0
local owned_files = {}

local function unique_srt_path(prefix)
    local dir = ensure_dir()
    file_seq = file_seq + 1
    local safe = tostring(prefix or "sub"):gsub("[^%w%._%-]", "_"):sub(1, 40)
    if safe == "" then safe = "sub" end
    local name = string.format("lgsub_%d_%d_%s.srt", os.time(), file_seq, safe)
    return dir .. "\\" .. name
end

local function write_text(path, text)
    local f = io.open(path, "wb")
    if not f then return false end
    f:write(text)
    f:close()
    owned_files[path] = true
    return true
end

-- ------------------------------------------------------------------ 字幕加载

local function load_bili_track(track, opts, cb)
    local url = norm_url((type(track.url) == "string" and track.url ~= "") and track.url or opts.url)
    if url == "" then
        cb(nil, "bad-url")
        return false
    end
    local cookie = nil
    if type(opts.cookie) == "string" and opts.cookie ~= "" then
        cookie = opts.cookie
    elseif type(opts.cookie_header) == "string" and opts.cookie_header ~= "" then
        cookie = opts.cookie_header
    else
        local from_state = get_bili_cookie_header()
        if type(track.cookie) == "string" and track.cookie ~= "" then
            if has_sessdata(track.cookie) or not has_sessdata(from_state) then
                cookie = track.cookie
            else
                cookie = from_state
            end
        else
            cookie = from_state
        end
    end
    return curl_async({
        url = url,
        headers = { "Referer: " .. REFERER },
        cookie = cookie,
        fail = true, max_time = 15, noproxy = true,
    }, function(body, err)
        if not body then
            cb(nil, err or "fetch-failed")
            return
        end
        local cues = M.bili_json_to_cues(body)
        if #cues == 0 then
            cb(nil, "empty-subs")
            return
        end
        local srt = M.cues_to_srt(cues)
        local path = unique_srt_path(opts.out_prefix or ("bili_" .. tostring(track.id or track.lang or "sub")))
        if not write_text(path, srt) then
            cb(nil, "write-failed")
            return
        end
        cb({ srt_path = path, cues = cues, track = track }, nil)
    end)
end

local function load_yt_track(track, opts, cb)
    local cache_dir = ensure_dir()
    local function finish_with_text(raw, label)
        local t = strip_bom_ws(raw)
        local cues
        if t:sub(1, 6) == "WEBVTT" then
            cues = M.clean_vtt_to_cues(raw)
        elseif t:sub(1, 1) == "{" then
            cues = M.json3_to_cues(raw)
        else
            cb(nil, label or "bad-format")
            return
        end
        if #cues == 0 then
            cb(nil, "empty-subs")
            return
        end
        local srt = M.cues_to_srt(cues)
        local path = unique_srt_path(opts.out_prefix or ("yt_" .. tostring(track.id or track.lang or "sub")))
        if not write_text(path, srt) then
            cb(nil, "write-failed")
            return
        end
        cb({ srt_path = path, cues = cues, track = track }, nil)
    end

    local function try_ytdlp(last_err)
        local ok_m, ytdlp = pcall(require, "services.ytdlp")
        if not ok_m or type(ytdlp) ~= "table" or type(ytdlp.fetch_youtube_subtitle) ~= "function" then
            cb(nil, last_err or "ytdlp-missing")
            return false
        end
        local page_url = opts.url or track.page_url or track.video_url
        local started = ytdlp.fetch_youtube_subtitle(
            page_url, track.id, track.auto, opts.proxy_url, cache_dir,
            function(filepath, ext, err)
                if not filepath then
                    cb(nil, err or last_err or "ytdlp-failed")
                    return
                end
                local f = io.open(filepath, "rb")
                if not f then
                    cb(nil, "read-failed")
                    return
                end
                local content = f:read("*a") or ""
                f:close()
                pcall(os.remove, filepath)
                ext = tostring(ext or ""):lower()
                local t = strip_bom_ws(content)
                if ext == "json3" or t:sub(1, 1) == "{" then
                    local cues = M.json3_to_cues(content)
                    if #cues == 0 then
                        cb(nil, "empty-subs")
                        return
                    end
                    local srt = M.cues_to_srt(cues)
                    local path = unique_srt_path(opts.out_prefix or ("yt_" .. tostring(track.id or track.lang or "sub")))
                    if not write_text(path, srt) then
                        cb(nil, "write-failed")
                        return
                    end
                    cb({ srt_path = path, cues = cues, track = track }, nil)
                else
                    finish_with_text(content, "empty-subs")
                end
            end)
        -- fetch_youtube_subtitle 无论成功失败都会走回调（含同步早退分支）
        return started
    end

    local direct_url = (type(track.url) == "string" and track.url ~= "") and track.url or nil
    if direct_url then
        curl_async({
            url = direct_url,
            proxy_url = opts.proxy_url,
            max_time = 10, fail = true,
            ua = track.ua or CHROME_UA,
        }, function(body, err)
            local t = strip_bom_ws(body or "")
            local is_vtt = t:sub(1, 6) == "WEBVTT"
            local is_json = t:sub(1, 1) == "{"
            if (is_vtt or is_json) and not t:lower():find("<html", 1, true) then
                finish_with_text(body)
            else
                try_ytdlp(err)
            end
        end)
    else
        try_ytdlp(nil)
    end
    return true
end

--- 加载一条字幕轨并落成 .srt；cb({ srt_path, cues, track }, nil) 或 cb(nil, err)
function M.load_track(track, opts, cb)
    cb = cb or function() end
    if type(track) ~= "table" then
        cb(nil, "bad-track")
        return false
    end
    opts = type(opts) == "table" and opts or {}
    local site = tostring(track.site or "youtube"):lower()
    if site == "bilibili" then
        return load_bili_track(track, opts, cb)
    end
    return load_yt_track(track, opts, cb)
end

-- ------------------------------------------------------------------ 独立 CC 轨挂载

local mount_state = {
    srt_path = nil,
    track_id = nil,
    mounted = false,
}

local function norm_path(p)
    if type(p) ~= "string" then return "" end
    return p:gsub("/", "\\"):lower()
end

local function find_sub_track_id_by_path(path)
    local want = norm_path(path)
    if want == "" then return nil end
    local tl = mp.get_property_native("track-list") or {}
    for _, tr in ipairs(tl) do
        if type(tr) == "table" and tr.type == "sub"
            and norm_path(tr["external-filename"]) == want then
            return tr.id
        end
    end
    return nil
end

--- 只移除我们自己挂的那条 CC 轨（按 id / 精确文件路径）
local function remove_mounted_track()
    local tl = mp.get_property_native("track-list") or {}
    local want = mount_state.srt_path and norm_path(mount_state.srt_path) or nil
    for _, tr in ipairs(tl) do
        if type(tr) == "table" and tr.type == "sub" then
            local by_id = (mount_state.track_id ~= nil and tr.id == mount_state.track_id)
            local by_path = (want ~= nil and want ~= "" and norm_path(tr["external-filename"]) == want)
            if by_id or by_path then
                pcall(mp.commandv, "sub-remove", tostring(tr.id))
            end
        end
    end
    mount_state.track_id = nil
end

--- 挂载独立 CC 字幕轨（sub-add select）
function M.mount_standalone(srt_path, label)
    if type(srt_path) ~= "string" or srt_path == "" then
        return false, "bad-path"
    end
    remove_mounted_track()
    local title = "CC: " .. tostring(label or "字幕")
    local ok = mp.commandv("sub-add", srt_path, "select", title)
    if not ok then
        mount_state.srt_path = nil
        mount_state.mounted = false
        return false, "sub-add-failed"
    end
    mount_state.srt_path = srt_path
    mount_state.mounted = true
    mount_state.track_id = find_sub_track_id_by_path(srt_path)
    if mount_state.track_id == nil then
        -- track-list 偶尔异步更新：短暂延后补记 id
        mp.add_timeout(0.25, function()
            if mount_state.srt_path == srt_path and mount_state.track_id == nil then
                mount_state.track_id = find_sub_track_id_by_path(srt_path)
            end
        end)
    end
    return true
end

--- 卸载 CC 轨并清掉本目录生成的临时字幕文件，复位状态
function M.unmount()
    remove_mounted_track()
    local path = mount_state.srt_path
    if type(path) == "string" and path ~= "" then
        pcall(os.remove, path)
        owned_files[path] = nil
    end
    mount_state.srt_path = nil
    mount_state.track_id = nil
    mount_state.mounted = false
    return true
end

function M.cleanup()
    M.unmount()
    for path in pairs(owned_files) do
        pcall(os.remove, path)
    end
    owned_files = {}
    mount_state.srt_path = nil
    mount_state.track_id = nil
    mount_state.mounted = false
    return true
end

function M.status()
    return {
        mounted = mount_state.mounted,
        srt_path = mount_state.srt_path,
        track_id = mount_state.track_id,
        wbi_cached = (wbi_cache.img_key ~= nil),
    }
end

return M
