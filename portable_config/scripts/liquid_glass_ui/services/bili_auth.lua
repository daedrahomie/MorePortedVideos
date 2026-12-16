--[[
    liquid_glass_ui / services / bili_auth.lua

    哔哩哔哩登录态：DPAPI 加密落盘 + 给 yt-dlp 的 Netscape cookie 文件 + 原生扫码/Cookie 登录弹窗。

    安全设计
      * 明文 cookie 只在内存里出现；落盘一律 Windows DPAPI（当前用户作用域，
        附加熵 "LiquidGlassMPV.bili"），换用户/换机器都解不开。
      * 落盘位置 portable_config/watch_later/lg_bili_auth.dat（base64 的 DPAPI 密文）。
      * 供 yt-dlp 用的明文 Netscape 文件写在 %TEMP%，每次使用前重写、退出时删除。
      * 登录优先走原生 tools/lg-bili-login.exe（B 站官方二维码扫码直连 + 手动粘贴 Cookie 兜底），
        彻底规避 Windows 浏览器 SQLite 锁库与 yt-dlp cookies-from-browser 权限崩溃。

    API
      M._encrypt(plain) / M._decrypt(blob)     DPAPI（测试可单独调用）
      M.save(cookie_text) / M.load() / M.clear()
      M.cleanup_temp()        清理 %TEMP% 里的明文 cookie 临时文件（不动 .dat 密文）
      M.cookie_file()         -> 明文 Netscape 路径 | nil
      M.cookie_header()       -> "SESSDATA=...; ..." | nil（内存缓存 5 秒）
      M.logout()              -> 清登录态（clear 的语义别名）
      M.logged_in()           -> bool
      M.account_info()        -> { uname, mid, vip, vip_label } | nil
      M.auth_state()          -> "none"|"pending"|"ok"|"invalid"|"net_error"
      M.auth_version()        -> number（每次 save/logout 或进入 ok/invalid 时递增）
      M.has_stored_cookie()   -> bool（磁盘存在非空 SESSDATA）
      M.is_verified()         -> auth_state == "ok"
      M.is_vip()              -> auth_state == "ok" 且账号缓存 vip == true
      M.verify(cb)            -> 用 nav 接口确认登录态；cb(ok, uname, info)
      M.make_curl_cookie_cfg(cookie_header) -> 写临时 curl -K 配置文件，返回路径 | nil
      M.cleanup_curl_cookie_cfg(path)       -> 删除临时配置文件（幂等）
      M.login(cb)             -> 外部登录弹窗；cb(ok, info)
]]

local mp = require("mp")
local utils = require("mp.utils")
local ffi = require("ffi")

local M = {}

local STORE_NAME = "lg_bili_auth.dat"
local ENTROPY = "LiquidGlassMPV.bili"

-- cdef 重复声明会抛 "attempt to redefine"，用 pcall 包住（模块被多次 require 时不炸）
pcall(function()
    ffi.cdef[[
    typedef struct { unsigned long cbData; unsigned char *pbData; } DATA_BLOB;
    int CryptProtectData(DATA_BLOB *pDataIn, const wchar_t *szDataDescr, DATA_BLOB *pOptionalEntropy,
                         void *pvReserved, void *pPromptStruct, unsigned long dwFlags, DATA_BLOB *pDataOut);
    int CryptUnprotectData(DATA_BLOB *pDataIn, wchar_t **ppszDataDescr, DATA_BLOB *pOptionalEntropy,
                           void *pvReserved, void *pPromptStruct, unsigned long dwFlags, DATA_BLOB *pDataOut);
    void *LocalFree(void *h);
    unsigned long GetLastError(void);
    ]]
end)

local ok_ffi = pcall(function() return ffi.load("crypt32") end)
local crypt32 = ok_ffi and ffi.load("crypt32") or nil
local ok_k32, kernel32 = pcall(ffi.load, "kernel32")

-- ---------------------------------------------------------------- base64

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function b64_encode(data)
    local out = {}
    local n = #data
    for i = 1, n, 3 do
        local a = data:byte(i) or 0
        local b = data:byte(i + 1) or 0
        local c = data:byte(i + 2) or 0
        local v = a * 65536 + b * 256 + c
        local c1 = math.floor(v / 262144) % 64
        local c2 = math.floor(v / 4096) % 64
        local c3 = math.floor(v / 64) % 64
        local c4 = v % 64
        out[#out + 1] = B64:sub(c1 + 1, c1 + 1) .. B64:sub(c2 + 1, c2 + 1)
            .. ((i + 1 <= n) and B64:sub(c3 + 1, c3 + 1) or "=")
            .. ((i + 2 <= n) and B64:sub(c4 + 1, c4 + 1) or "=")
    end
    return table.concat(out)
end

local function b64_decode(s)
    s = tostring(s or ""):gsub("[^%w%+/=]", "")
    local out = {}
    local acc, bits = 0, 0
    for i = 1, #s do
        local ch = s:sub(i, i)
        if ch ~= "=" then
            local idx = B64:find(ch, 1, true)
            if idx then
                acc = acc * 64 + (idx - 1)
                bits = bits + 6
                while bits >= 8 do
                    bits = bits - 8
                    local div = 2 ^ bits
                    local byte = math.floor(acc / div) % 256
                    out[#out + 1] = string.char(byte)
                    acc = acc % div
                end
            end
        end
    end
    return table.concat(out)
end

M._b64_encode = b64_encode
M._b64_decode = b64_decode

-- ---------------------------------------------------------------- DPAPI

local function blob_of(str)
    local n = #str
    local buf = ffi.new("unsigned char[?]", n + 1)
    ffi.copy(buf, str, n)
    local blob = ffi.new("DATA_BLOB")
    blob.cbData = n
    blob.pbData = buf
    return blob, buf
end

local function take_blob(blob)
    local n = tonumber(blob.cbData)
    local out = n > 0 and ffi.string(blob.pbData, n) or ""
    if blob.pbData ~= nil then
        if ok_k32 and kernel32 then
            pcall(function() kernel32.LocalFree(blob.pbData) end)
        end
    end
    return out
end

function M._encrypt(plain)
    if not crypt32 then
        return nil, "no-crypt32"
    end
    local inb, in_buf = blob_of(tostring(plain or ""))
    local out = ffi.new("DATA_BLOB")
    local ent, ent_buf = blob_of(ENTROPY)
    local ok = crypt32.CryptProtectData(inb, nil, ent, nil, nil, 0, out)
    -- 锚定 FFI 缓冲：防止 LuaJIT GC 在 CryptProtectData 调用前后回收 in_buf / ent_buf
    local _ = in_buf, ent_buf
    if ok == 0 then
        return nil, "protect-failed"
    end
    return b64_encode(take_blob(out))
end

function M._decrypt(blob_b64)
    if not crypt32 then
        return nil, "no-crypt32"
    end
    local raw = b64_decode(blob_b64)
    if raw == "" then
        return nil, "empty"
    end
    local inb, in_buf = blob_of(raw)
    local out = ffi.new("DATA_BLOB")
    local ent, ent_buf = blob_of(ENTROPY)
    local ok = crypt32.CryptUnprotectData(inb, nil, ent, nil, nil, 0, out)
    -- 锚定 FFI 缓冲：防止 LuaJIT GC 在 CryptUnprotectData 调用前后回收 in_buf / ent_buf
    local _ = in_buf, ent_buf
    if ok == 0 then
        local gle = ok_k32 and kernel32 and tonumber(kernel32.GetLastError()) or 0
        return nil, "unprotect-failed(0x" .. string.format("%X", gle) .. ")"
    end
    return take_blob(out)
end

-- ---------------------------------------------------------------- 日志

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

-- ---------------------------------------------------------------- 存储

local function store_path()
    -- 优先 expand-path（跟随 mpv 实际配置目录，~~ 已解析）
    local ok, p = pcall(mp.command_native, { "expand-path", "~~/watch_later/" .. STORE_NAME })
    if ok and type(p) == "string" and p ~= "" then
        return p
    end
    local ok2, cfg = pcall(mp.find_config_file, ".")
    local base = (ok2 and type(cfg) == "string") and cfg or "."
    base = base:gsub("[/\\]+$", ""):gsub("[/\\]%.$", "")
    return base .. "\\watch_later\\" .. STORE_NAME
end

function M.store_path()
    return store_path()
end

local COOKIE_HEADER_TTL = 5
local cookie_header_cache = nil
local cookie_header_cache_at = 0
local account_cache = nil
local login_seq = 0
-- 认证状态机：nil 表示尚未从磁盘推导（首次 auth_state() 时按磁盘内容归一）
local current_auth_state = nil   -- "none" | "pending" | "ok" | "invalid" | "net_error"
local auth_version_num = 1

local COOKIE_ORDER = {
    "SESSDATA", "bili_jct", "DedeUserID", "DedeUserID__ckMd5",
    "sid", "buvid3", "buvid4", "b_nut", "bili_ticket",
}

local KNOWN_KEYS = {}
for _, k in ipairs(COOKIE_ORDER) do
    KNOWN_KEYS[k] = true
end

local function invalidate_cookie_header_cache()
    cookie_header_cache = nil
    cookie_header_cache_at = 0
end

local function bump_auth_version()
    auth_version_num = auth_version_num + 1
end

local function set_auth_state(new_state)
    if current_auth_state == new_state then
        return
    end
    current_auth_state = new_state
    if new_state == "ok" or new_state == "invalid" then
        bump_auth_version()
    end
    invalidate_cookie_header_cache()
end

local function copy_file(src_path, dst_path)
    local src = io.open(src_path, "rb")
    if not src then return false end
    local data = src:read("*a")
    src:close()
    if not data then return false end
    local dst = io.open(dst_path, "wb")
    if not dst then return false end
    local wrote = dst:write(data)
    local closed = dst:close()
    return wrote and closed and true or false
end

--- 保存 cookie 文本（支持 "SESSDATA=...; bili_jct=..."、Netscape 全文、或裸 SESSDATA 值）
function M.save(cookie_text)
    local enc, err = M._encrypt(cookie_text)
    if not enc then
        log_warn("[bili_auth] save: encrypt-failed err=" .. tostring(err))
        return false, err
    end
    local p = store_path()
    local tmp_path = p .. ".tmp"
    local bak_path = p .. ".bak"
    local f = io.open(tmp_path, "wb")
    if not f then
        -- 父目录可能不存在（watch_later 尚未创建）：建目录后重试一次
        local dir = p:match("^(.*)[/\\][^/\\]+$")
        if dir and dir ~= "" then
            dir = dir:gsub('"', "")
            pcall(os.execute, 'mkdir "' .. dir .. '" >nul 2>nul')
        end
        f = io.open(tmp_path, "wb")
        if not f then
            log_warn("[bili_auth] save: write-failed after mkdir retry path=" .. tostring(tmp_path))
            return false, "write-failed"
        end
        log_info("[bili_auth] save: created store dir and retried write")
    end
    local wrote = f:write(enc)
    local closed = f:close()
    if not wrote or not closed then
        pcall(os.remove, tmp_path)
        log_warn("[bili_auth] save: write-failed during write path=" .. tostring(tmp_path))
        return false, "write-failed"
    end

    -- 先备份旧文件（覆盖旧 .bak），再原子替换
    local had_old = false
    local oldf = io.open(p, "rb")
    if oldf then
        oldf:close()
        had_old = true
    end
    local bak_ok = false
    if had_old then
        pcall(os.remove, bak_path)
        if os.rename(p, bak_path) then
            bak_ok = true
        elseif copy_file(p, bak_path) then
            pcall(os.remove, p)
            bak_ok = true
        end
        if not bak_ok then
            pcall(os.remove, tmp_path)
            log_warn("[bili_auth] save: backup-failed path=" .. tostring(p))
            return false, "write-failed"
        end
    end

    if not os.rename(tmp_path, p) then
        pcall(os.remove, tmp_path)
        if bak_ok then
            pcall(os.remove, p)
            if not os.rename(bak_path, p) then
                copy_file(bak_path, p)
            end
        end
        log_warn("[bili_auth] save: rename-failed path=" .. tostring(p))
        return false, "write-failed"
    end

    invalidate_cookie_header_cache()
    account_cache = nil
    current_auth_state = "pending"
    bump_auth_version()
    log_info("[bili_auth] save: ok encrypted_len=" .. tostring(#enc))
    return true
end

local function load_store_file(path)
    local f = io.open(path, "rb")
    if not f then
        return nil, "open-failed"
    end
    local blob = f:read("*a")
    f:close()
    if not blob or blob == "" then
        return nil, "empty"
    end
    local plain, derr = M._decrypt(blob)
    if not plain then
        log_warn("[bili_auth] load: decrypt-failed path=" .. tostring(path) .. " err=" .. tostring(derr))
        return nil, derr
    end
    return plain
end

function M.load()
    local p = store_path()
    pcall(os.remove, p .. ".tmp")
    local plain = load_store_file(p)
    if plain then
        return plain
    end
    local bak = p .. ".bak"
    local bplain = load_store_file(bak)
    if bplain then
        log_info("[bili_auth] load: using backup path=" .. tostring(bak))
        return bplain
    end
    return nil
end

function M.clear()
    local p = store_path()
    os.remove(p)
    pcall(os.remove, p .. ".tmp")
    pcall(os.remove, p .. ".bak")
    local tmp = os.getenv("TEMP") or "."
    os.remove(tmp .. "\\lg_bili_cookies.txt")
    M.cleanup_temp()
    invalidate_cookie_header_cache()
    account_cache = nil
    current_auth_state = "none"
    bump_auth_version()
    return true
end

function M.logout()
    return M.clear()
end

function M.cleanup_temp()
    local tmp = os.getenv("TEMP") or "."
    pcall(os.remove, tmp .. "\\lg_bili_cookies.txt")
    pcall(os.remove, tmp .. "\\lg_bili_import.txt")
    if type(utils.readdir) == "function" then
        local ok, entries = pcall(utils.readdir, tmp)
        if ok and type(entries) == "table" then
            for _, name in ipairs(entries) do
                if type(name) == "string" then
                    local base = name:match("([^/\\]+)$") or name
                    if base:match("^lg_bili_login_.*%.json$")
                        or base:match("^lg_bili_cookies%.txt$")
                        or base:match("^lg_bili_import%.txt$") then
                        pcall(os.remove, tmp .. "\\" .. base)
                    end
                end
            end
        end
    end
    return true
end

-- ---------------------------------------------------------------- cookie 解析

local function trim_str(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

--- 剥离首尾成对引号；随后反复剥离尾部逗号（如 `"value",`）
local function strip_val(v)
    v = trim_str(v)
    local changed = true
    while changed do
        changed = false
        local a, b = v:sub(1, 1), v:sub(-1)
        if #v >= 2 and ((a == '"' and b == '"') or (a == "'" and b == "'")) then
            v = v:sub(2, -2)
            changed = true
        end
        if v:sub(-1) == "," then
            v = v:sub(1, -2)
            changed = true
        end
        v = trim_str(v)
    end
    return v
end

local function strip_quotes_only(v)
    v = trim_str(v)
    local changed = true
    while changed do
        changed = false
        local a, b = v:sub(1, 1), v:sub(-1)
        if #v >= 2 and ((a == '"' and b == '"') or (a == "'" and b == "'")) then
            v = v:sub(2, -2)
            changed = true
            v = trim_str(v)
        end
    end
    return v
end

local function list_keys(c)
    if type(c) ~= "table" then
        return "(none)"
    end
    local names = {}
    for k in pairs(c) do
        if type(k) == "string" then
            names[#names + 1] = k
        end
    end
    table.sort(names)
    if #names == 0 then
        return "(none)"
    end
    return table.concat(names, ",")
end

--- 规范化 SESSDATA：去首尾空白引号，修双重编码 %252C/%252c→%2C，裸逗号→%2C
--- 只返回布尔标记用于诊断日志，绝不在日志中输出 SESSDATA 值
local function normalize_sessdata(v)
    if type(v) ~= "string" then
        v = tostring(v or "")
    end
    v = strip_quotes_only(v)
    local has_double = (v:find("%252C", 1, true) ~= nil) or (v:find("%252c", 1, true) ~= nil)
    if has_double then
        v = v:gsub("%%252C", "%%2C")
        v = v:gsub("%%252c", "%%2C")
    end
    if v:find(",", 1, true) then
        v = v:gsub(",", "%%2C")
    end
    return v, has_double
end

--- 归一化已解析的 cookie 表（主要针对 SESSDATA），日志只记 keys 与 has_double_enc
local function finalize_cookies(t)
    if type(t) ~= "table" then
        return t
    end
    if type(t.SESSDATA) == "string" and t.SESSDATA ~= "" then
        local before = t.SESSDATA
        local nv, has_double = normalize_sessdata(t.SESSDATA)
        t.SESSDATA = nv
        if has_double or nv ~= before then
            log_info("[bili_auth] cookie-normalize keys=" .. list_keys(t)
                .. " has_double_enc=" .. tostring(has_double == true))
        end
    end
    return t
end

local function split_tabs(line)
    local f = {}
    local pos = 1
    while true do
        local tab = line:find("\t", pos, true)
        if not tab then
            f[#f + 1] = line:sub(pos)
            break
        end
        f[#f + 1] = line:sub(pos, tab - 1)
        pos = tab + 1
    end
    return f
end

local function try_parse_json_cookie(cleaned)
    local first = cleaned:sub(1, 1)
    if first ~= "{" and first ~= "[" then
        return nil
    end
    local ok, data = pcall(utils.parse_json, cleaned)
    if not ok or type(data) ~= "table" then
        return nil
    end
    local t = {}
    if first == "[" then
        -- JSON 数组：[{"name":"SESSDATA","value":"..."}, ...]
        for _, item in ipairs(data) do
            if type(item) == "table" then
                local name = item.name or item.Name
                local val = item.value or item.Value
                if type(name) == "string" and name:match("^[%w_%-]+$") and val ~= nil then
                    local sv = strip_val(tostring(val))
                    if sv ~= "" then
                        t[name] = sv
                    end
                end
            end
        end
    else
        -- JSON 对象：{"SESSDATA":"...", ...} 或单个 {"name":...,"value":...}
        if type(data.name) == "string" and data.value ~= nil then
            local sv = strip_val(tostring(data.value))
            if KNOWN_KEYS[data.name] and sv ~= "" then
                t[data.name] = sv
            end
        end
        for _, k in ipairs(COOKIE_ORDER) do
            local v = data[k]
            if v ~= nil and (type(v) == "string" or type(v) == "number") then
                local sv = strip_val(tostring(v))
                if sv ~= "" then
                    t[k] = sv
                end
            end
        end
    end
    if next(t) ~= nil then
        return t
    end
    return nil
end

local function header_arg_cookie(arg)
    local val = arg:match("^%s*[Cc][Oo][Oo][Kk][Ii][Ee]%s*:%s*(.*)$")
    if val then
        return trim_str(val)
    end
    return nil
end

--- Copy as cURL：抽取 -H 'Cookie: ...' / --header / -b '...' / --cookie '...'
local function extract_curl_cookie(text)
    local low = text:lower()
    local hpats = { "%-h%s+", "%-%-header%s+" }
    for _, fp in ipairs(hpats) do
        local init = 1
        while true do
            local s, e = low:find(fp, init)
            if not s then
                break
            end
            local prev = s > 1 and low:sub(s - 1, s - 1) or " "
            if s == 1 or prev:find("[%s'\"%(,]") then
                local p = e + 1
                while text:sub(p, p):match("%s") do
                    p = p + 1
                end
                local q = text:sub(p, p)
                local arg
                if q == "'" or q == '"' then
                    local close = text:find(q, p + 1, true)
                    arg = close and text:sub(p + 1, close - 1) or text:sub(p + 1)
                else
                    local nl = text:find("[\r\n]", p)
                    arg = nl and text:sub(p, nl - 1) or text:sub(p)
                end
                local ck = header_arg_cookie(arg)
                if ck and ck ~= "" then
                    return ck
                end
            end
            init = e + 1
        end
    end
    local bpats = { "%-b%s+", "%-%-cookie%s+" }
    for _, fp in ipairs(bpats) do
        local init = 1
        while true do
            local s, e = low:find(fp, init)
            if not s then
                break
            end
            local prev = s > 1 and low:sub(s - 1, s - 1) or " "
            if s == 1 or prev:find("[%s'\"%(,]") then
                local p = e + 1
                while text:sub(p, p):match("%s") do
                    p = p + 1
                end
                local q = text:sub(p, p)
                local arg
                if q == "'" or q == '"' then
                    local close = text:find(q, p + 1, true)
                    arg = close and text:sub(p + 1, close - 1) or text:sub(p + 1)
                else
                    local nl = text:find("[\r\n]", p)
                    arg = nl and text:sub(p, nl - 1) or text:sub(p)
                end
                arg = trim_str(arg)
                if arg ~= "" then
                    return arg
                end
            end
            init = e + 1
        end
    end
    return nil
end

--- 多行 HTTP Request Headers：优先只取 Cookie 头行（含 cookie:\n<val> 续行）
local function extract_http_header_cookie(text)
    if not text:find("[\r\n]") then
        return nil
    end
    local norm = text:gsub("\r\n", "\n"):gsub("\r", "\n")
    local lines = {}
    for line in (norm .. "\n"):gmatch("(.-)\n") do
        lines[#lines + 1] = line
    end
    for i = 1, #lines do
        local m = lines[i]:match("^%s*[Cc]ookie%s*:%s*(.-)%s*$")
        if m then
            if m ~= "" then
                return m
            end
            local j = i + 1
            while j <= #lines and trim_str(lines[j]) == "" do
                j = j + 1
            end
            if j <= #lines then
                local v = trim_str(lines[j])
                if v ~= "" and not v:match("^%s*[%w%-]+%s*:") then
                    return v
                end
            end
        end
    end
    return nil
end

local function parse_tsv_cookies(text, t)
    local norm = text:gsub("\r\n", "\n"):gsub("\r", "\n")
    for line in (norm .. "\n"):gmatch("(.-)\n") do
        local l = line
        if l:sub(1, 1) == "#" then
            if l:sub(1, 10) == "#HttpOnly_" then
                l = l:sub(11)
            else
                l = nil
            end
        end
        if l and l:find("\t", 1, true) then
            local f = split_tabs(l)
            local k1 = (#f >= 2) and trim_str(f[1]) or ""
            if k1 ~= "" and KNOWN_KEYS[k1] then
                -- DevTools Cookies 表：第 1 列是已知 B 站键名时，第 2 列是 value
                local v = strip_val(f[2])
                if v ~= "" then
                    t[k1] = v
                end
            elseif #f >= 7 and trim_str(f[6]) ~= "" and trim_str(f[7]) ~= "" then
                -- Netscape 7 列：name 在第 6 列，value 在第 7 列
                local k = trim_str(f[6])
                local v = strip_val(f[7])
                if k ~= "" and v ~= "" then
                    t[k] = v
                end
            end
        end
    end
end

local function parse_kv_string(s, t)
    local body = trim_str(s)
    body = body:gsub("^%s*[Cc][Oo][Oo][Kk][Ii][Ee]%s*:%s*", "")
    body = body:gsub("\r\n", ";"):gsub("[\r\n]+", ";")
    for part in (body .. ";"):gmatch("([^;]*);") do
        local k, v = part:match("^%s*([%w_%-]+)%s*=%s*(.-)%s*$")
        if k and k ~= "" and k:match("^%a") then
            v = strip_val(v)
            if v ~= "" then
                t[k] = v
            end
        end
    end
end

local function parse_colon_string(s, t)
    for k, v in s:gmatch("([%w_%-]+)%s*:%s*([^;\r\n]+)") do
        if KNOWN_KEYS[k] then
            v = strip_val(v)
            if v ~= "" then
                t[k] = v
            end
        end
    end
end

local function bare_sessdata_candidate(s)
    local v = strip_quotes_only(s)
    if #v < 16 or v:find("[%s;]") then
        return nil
    end
    local no_eq = not v:find("=", 1, true)
    local only_trailing_eq = v:match("^[^=]+=+$") ~= nil
    local has_comma = v:find("%2C", 1, true) ~= nil
        or v:find("%2c", 1, true) ~= nil
        or v:find(",", 1, true) ~= nil
    if no_eq or only_trailing_eq or has_comma then
        return v
    end
    return nil
end

--- 把存起来的 cookie 文本归一成 k=v 表
--- 支持 8 种格式：JSON 数组、JSON 对象、Copy as cURL、多行 HTTP Headers、
--- Netscape TSV、DevTools Cookies TSV、k=v / 冒号写法、裸 SESSDATA 兜底
local function parse_cookies(text)
    local t = {}
    if type(text) ~= "string" then
        return t
    end
    local cleaned = text:gsub("^\239\187\191", "")
    cleaned = trim_str(cleaned)
    if cleaned == "" then
        return t
    end

    -- 1/2) JSON 数组 / JSON 对象
    local json_t = try_parse_json_cookie(cleaned)
    if json_t then
        return finalize_cookies(json_t)
    end

    -- 3) Copy as cURL
    local work = extract_curl_cookie(cleaned)
    -- 4) 多行 HTTP Request Headers（只取 Cookie 头，避免混入其它 HTTP 头键）
    if not work then
        work = extract_http_header_cookie(cleaned)
    end
    if work then
        work = trim_str(work)
        parse_kv_string(work, t)
        parse_colon_string(work, t)
        if not t.SESSDATA or t.SESSDATA == "" then
            local b = bare_sessdata_candidate(work)
            if b then
                t.SESSDATA = b
            end
        end
        return finalize_cookies(t)
    end

    -- 5) Netscape 7 列 TSV / 6) DevTools Cookies 表 TSV
    if cleaned:find("\t", 1, true) then
        parse_tsv_cookies(cleaned, t)
    end

    -- 7) k=v 串 / 冒号写法（含 Cookie: 前缀、引号与尾部逗号剥离）
    parse_kv_string(cleaned, t)
    parse_colon_string(cleaned, t)

    -- 8) 裸 SESSDATA 兜底
    if not t.SESSDATA or t.SESSDATA == "" then
        local b = bare_sessdata_candidate(cleaned)
        if b then
            t.SESSDATA = b
        end
    end
    return finalize_cookies(t)
end

M._parse_cookies = parse_cookies

--- 按统一 COOKIE_ORDER 拼出 "k1=v1; k2=v2"（只输出已知 B 站 cookie 键）
local function build_cookie_header(c)
    if type(c) ~= "table" then
        return nil
    end
    local pair = {}
    for _, name in ipairs(COOKIE_ORDER) do
        local v = c[name]
        if (type(v) == "string" or type(v) == "number") and tostring(v) ~= "" then
            local sv = tostring(v)
            if name == "SESSDATA" then
                local nv, has_double = normalize_sessdata(sv)
                sv = nv
                if has_double then
                    log_info("[bili_auth] cookie-normalize keys=" .. list_keys(c)
                        .. " has_double_enc=true")
                end
            end
            pair[#pair + 1] = name .. "=" .. sv
        end
    end
    if #pair == 0 then
        return nil
    end
    return table.concat(pair, "; ")
end

M._build_cookie_header = build_cookie_header

function M.auth_version()
    return auth_version_num
end

function M.has_stored_cookie()
    local text = M.load()
    if type(text) ~= "string" or text == "" then
        return false
    end
    local ok, c = pcall(parse_cookies, text)
    if not ok or type(c) ~= "table" then
        return false
    end
    return type(c.SESSDATA) == "string" and c.SESSDATA ~= ""
end

function M.auth_state()
    if not M.has_stored_cookie() then
        current_auth_state = "none"
        return "none"
    end
    if current_auth_state == nil or current_auth_state == "none" then
        current_auth_state = "pending"
    end
    return current_auth_state
end

function M.is_verified()
    return M.auth_state() == "ok"
end

function M.is_vip()
    return M.auth_state() == "ok"
        and type(account_cache) == "table"
        and account_cache.vip == true
end

function M.cookie_file()
    if M.auth_state() == "invalid" then
        return nil
    end
    local text = M.load()
    if not text then
        return nil
    end
    local c = parse_cookies(text)
    if not c.SESSDATA or c.SESSDATA == "" then
        return nil
    end
    local tmp = os.getenv("TEMP") or "."
    local path = tmp .. "\\lg_bili_cookies.txt"
    local f = io.open(path, "wb")
    if not f then
        return nil
    end
    f:write("# Netscape HTTP Cookie File\n")
    local exp = os.time() + 86400 * 180
    for _, n in ipairs(COOKIE_ORDER) do
        local v = c[n]
        if (type(v) == "string" or type(v) == "number") and tostring(v) ~= "" then
            local sv = tostring(v):gsub("[\r\n\t]", "")
            f:write(string.format(".bilibili.com\tTRUE\t/\tFALSE\t%d\t%s\t%s\n", exp, n, sv))
        end
    end
    f:close()
    return path
end

function M.logged_in()
    if M.auth_state() == "invalid" then
        return false
    end
    return M.has_stored_cookie()
end

function M.cookie_header()
    if current_auth_state == "invalid" then
        invalidate_cookie_header_cache()
        return nil
    end
    local now = os.time()
    if cookie_header_cache ~= nil and (now - cookie_header_cache_at) < COOKIE_HEADER_TTL then
        if cookie_header_cache == false then
            return nil
        end
        return cookie_header_cache
    end
    if M.auth_state() == "invalid" then
        invalidate_cookie_header_cache()
        return nil
    end
    local c = parse_cookies(M.load())
    if not c.SESSDATA or c.SESSDATA == "" then
        cookie_header_cache = false
        cookie_header_cache_at = now
        return nil
    end
    local header = build_cookie_header(c)
    if not header then
        cookie_header_cache = false
        cookie_header_cache_at = now
        return nil
    end
    cookie_header_cache = header
    cookie_header_cache_at = now
    return cookie_header_cache
end

function M.status()
    local c = parse_cookies(M.load())
    return {
        logged_in = M.logged_in(),
        mid = c.DedeUserID,
        store = store_path(),
        auth_state = M.auth_state(),
        auth_ver = auth_version_num,
    }
end

function M.account_info()
    return account_cache
end

-- ---------------------------------------------------------------- 校验

local function curl_config_escape(s)
    local v = tostring(s or ""):gsub("[\r\n]", "")
    v = v:gsub("\\", "\\\\"):gsub('"', '\\"')
    return v
end

local cookie_cfg_seq = 0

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

local function current_mpv_pid()
    local ok, pid = pcall(mp.get_property_number, "pid")
    if ok and type(pid) == "number" then
        return pid
    end
    return 0
end

--- 为 curl '-K <path>' 生成含 Cookie 头的临时配置文件；无 Cookie 返回 nil
function M.make_curl_cookie_cfg(cookie_header)
    if type(cookie_header) ~= "string" or cookie_header == "" then
        return nil
    end
    local dir = curl_cookie_cfg_dir()
    if dir:sub(-1) == "\\" or dir:sub(-1) == "/" then
        dir = dir:sub(1, -2)
    end
    cookie_cfg_seq = cookie_cfg_seq + 1
    local path = dir .. "\\lg_bili_ck_" .. tostring(current_mpv_pid()) .. "_"
        .. tostring(os.time()) .. "_" .. tostring(cookie_cfg_seq) .. ".cfg"
    local f = io.open(path, "wb")
    if not f then
        log_warn("[bili_auth] cookie-cfg: open-failed path=" .. tostring(path))
        return nil
    end
    local okw = f:write('header = "Cookie: ' .. curl_config_escape(cookie_header) .. '"\n')
    f:close()
    if not okw then
        pcall(os.remove, path)
        log_warn("[bili_auth] cookie-cfg: write-failed path=" .. tostring(path))
        return nil
    end
    return path
end

function M.cleanup_curl_cookie_cfg(path)
    if type(path) == "string" and path ~= "" then
        pcall(os.remove, path)
    end
end

local function mark_auth_invalid()
    account_cache = nil
    invalidate_cookie_header_cache()
    set_auth_state("invalid")
end

local function mark_auth_net_error()
    set_auth_state("net_error")
end

--- 用 nav 接口确认登录态（curl，异步）；
--- cb(ok_login, uname, info, err_reason)（1-3 参旧回调兼容）
function M.verify(cb)
    local text = M.load()
    local c = parse_cookies(text)
    if not c.SESSDATA or c.SESSDATA == "" then
        account_cache = nil
        M.auth_state()
        log_info("[bili_auth] verify: no-sessdata keys=" .. list_keys(c))
        if cb then cb(false, nil, nil, "no-sessdata") end
        return false
    end
    local cookie_header = build_cookie_header(c)
    if not cookie_header then
        account_cache = nil
        M.auth_state()
        log_info("[bili_auth] verify: no-sessdata keys=" .. list_keys(c))
        if cb then cb(false, nil, nil, "no-sessdata") end
        return false
    end

    local cb_done = false
    local function finish(ok_login, uname, info, err_reason)
        if cb_done then
            return
        end
        cb_done = true
        if cb then
            cb(ok_login, uname, info, err_reason)
        end
    end

    local cfg_path = M.make_curl_cookie_cfg(cookie_header)
    local function cleanup_cfg()
        if cfg_path ~= nil then
            local p = cfg_path
            cfg_path = nil
            M.cleanup_curl_cookie_cfg(p)
        end
    end
    local args = {
        "curl", "-s", "--compressed", "--max-time", "10",
        "--noproxy", "*",
        "-H", "Referer: https://www.bilibili.com/",
        "-A", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
    }
    if cfg_path ~= nil then
        args[#args + 1] = "-K"
        args[#args + 1] = cfg_path
    end
    args[#args + 1] = "https://api.bilibili.com/x/web-interface/nav"

    local pok, handle = pcall(mp.command_native_async, {
        name = "subprocess", playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = args,
    }, function(success, res)
        cleanup_cfg()
        local body = ""
        local status = nil
        if type(res) == "table" then
            body = tostring(res.stdout or "")
            status = tonumber(res.status or res.exit_code)
        end
        if not success then
            mark_auth_net_error()
            log_warn("[bili_auth] verify: curl-failed (spawn) keys=" .. list_keys(c))
            finish(false, nil, nil, "curl-failed")
            return
        end
        if status and status ~= 0 then
            mark_auth_net_error()
            log_warn("[bili_auth] verify: curl-failed status=" .. tostring(status))
            finish(false, nil, nil, "curl-failed")
            return
        end
        local okp, data = pcall(utils.parse_json, body)
        if not okp or type(data) ~= "table" then
            mark_auth_net_error()
            log_warn("[bili_auth] verify: parse-failed body_len=" .. tostring(#body))
            finish(false, nil, nil, "parse-failed")
            return
        end
        local code_num = tonumber(data.code)
        if code_num ~= nil and code_num ~= 0 then
            if code_num == -101 then
                mark_auth_invalid()
                log_warn("[bili_auth] verify: invalid code=-101")
                finish(false, nil, nil, "code=-101")
                return
            end
            mark_auth_net_error()
            local reason = "code=" .. tostring(data.code)
            log_warn("[bili_auth] verify: api-error " .. reason)
            finish(false, nil, nil, reason)
            return
        end
        local d = data.data
        local ok_login = type(d) == "table" and d.isLogin == true
        if not ok_login then
            mark_auth_invalid()
            log_warn("[bili_auth] verify: not-logged-in")
            finish(false, nil, nil, "not-logged-in")
            return
        end
        local uname = tostring(d.uname or "")
        local vip_lbl = nil
        if type(d.vip_label) == "table" and type(d.vip_label.text) == "string" and d.vip_label.text ~= "" then
            vip_lbl = d.vip_label.text
        elseif type(d.vip) == "table" and type(d.vip.label) == "table"
            and type(d.vip.label.text) == "string" and d.vip.label.text ~= "" then
            vip_lbl = d.vip.label.text
        end
        local is_vip_flag = ((tonumber(d.vipStatus) or 0) == 1)
            or (type(d.vip) == "table" and (tonumber(d.vip.status) or 0) == 1)
        local info = {
            uname = uname,
            mid = d.mid,
            vip = is_vip_flag == true,
            vip_label = vip_lbl,
        }
        account_cache = info
        set_auth_state("ok")
        log_info("[bili_auth] verify: ok keys=" .. list_keys(c))
        finish(true, uname, info, nil)
    end)

    if not pok or not handle then
        cleanup_cfg()
        mark_auth_net_error()
        log_warn("[bili_auth] verify: async spawn-failed")
        finish(false, nil, nil, "curl-failed")
        return false
    end
    return true
end

-- ---------------------------------------------------------------- 登录弹窗

local function ps_escape_path(p)
    return tostring(p or ""):gsub("'", "''")
end

local function locate_login_exe()
    local ok, p = pcall(mp.command_native, { "expand-path", "~~/tools/lg-bili-login.exe" })
    if ok and type(p) == "string" and p ~= "" then
        local info = utils.file_info(p)
        if info and not info.is_dir then
            return p
        end
    end
    local ok2, cfg = pcall(mp.find_config_file, "tools/lg-bili-login.exe")
    if ok2 and type(cfg) == "string" and cfg ~= "" then
        local info = utils.file_info(cfg)
        if info and not info.is_dir then
            return cfg
        end
    end
    return nil
end

local RESULT_JSON_PREFIX = "LG_BILI_RESULT_JSON:"
local login_in_flight = false

local function parse_login_json_text(s)
    if type(s) ~= "string" then
        return nil
    end
    s = trim_str(s:gsub("^\239\187\191", ""))
    if s == "" then
        return nil
    end
    local ok, data = pcall(utils.parse_json, s)
    if ok and type(data) == "table" then
        return data
    end
    return nil
end

local function read_login_out_file(out)
    if type(out) ~= "string" or out == "" then
        return nil
    end
    local f = io.open(out, "rb")
    if not f then
        return nil
    end
    local body = f:read("*a") or ""
    f:close()
    return body
end

--- 扫描 stdout 中的 LG_BILI_RESULT_JSON: 行（取最后一个可解析的 JSON）
local function scan_stdout_login_json(stdout_text)
    if type(stdout_text) ~= "string" or stdout_text == "" then
        return nil
    end
    local norm = stdout_text:gsub("\r\n", "\n"):gsub("\r", "\n")
    local found = nil
    for line in (norm .. "\n"):gmatch("(.-)\n") do
        local idx = line:find(RESULT_JSON_PREFIX, 1, true)
        if idx then
            local payload = line:sub(idx + #RESULT_JSON_PREFIX)
            local data = parse_login_json_text(payload)
            if data then
                found = data
            end
        end
    end
    return found
end

--- 双通道读取登录结果：--out 文件优先，缺失/为空/无效 JSON 时回落 stdout 的 LG_BILI_RESULT_JSON: 行
local function consume_login_json(out, stdout_text, cb)
    local data = nil
    local source = nil

    local body = read_login_out_file(out)
    if out and out ~= "" then
        pcall(os.remove, out)
    end
    if body and trim_str(body) ~= "" then
        data = parse_login_json_text(body)
        if data then
            source = "file"
        end
    end
    if not data then
        data = scan_stdout_login_json(stdout_text)
        if data then
            source = "stdout"
        end
    end

    if not data then
        log_warn("[bili_auth] login: no valid result json (mode=unknown keys=(none))")
        if cb then cb(false, { reason = "cancelled" }) end
        return
    end

    local mode = tostring(data.mode or "")
    local raw_cookie = data.cookie
    if raw_cookie == nil then
        raw_cookie = ""
    else
        raw_cookie = tostring(raw_cookie)
    end
    log_info("[bili_auth] login: result source=" .. tostring(source) .. " mode=" .. mode)

    if (mode == "qrcode" or mode == "manual") and raw_cookie ~= "" then
        local parsed = parse_cookies(raw_cookie)
        local names = list_keys(parsed)
        local normalized = build_cookie_header(parsed)
        if not parsed.SESSDATA or parsed.SESSDATA == "" or not normalized then
            log_warn("[bili_auth] login: missing SESSDATA keys=" .. names)
            if cb then cb(false, { reason = "未检测到有效的 SESSDATA" }) end
            return
        end
        local saved, serr = M.save(normalized)
        if saved then
            log_info("[bili_auth] login: saved keys=" .. names)
            if cb then cb(true, { mode = mode }) end
        else
            log_warn("[bili_auth] login: save-failed err=" .. tostring(serr) .. " keys=" .. names)
            if cb then cb(false, { reason = tostring(serr or "save-failed") }) end
        end
        return
    end
    log_info("[bili_auth] login: cancelled mode=" .. mode)
    if cb then cb(false, { reason = "cancelled" }) end
end

M._consume_login_json = consume_login_json

function M.is_logging_in()
    return login_in_flight == true
end

--- 外部登录弹窗：
---   优先调用 tools/lg-bili-login.exe（B 站 App 扫码登录 + 手动粘贴 Cookie 兜底）；
---   若工具缺失则回落 PowerShell 手动粘贴框；无 60s 轮询超时，退出即回调。
function M.login(cb)
    if login_in_flight then
        log_info("[bili_auth] login: already-open")
        if cb then cb(false, { reason = "already-open" }) end
        return false
    end
    login_in_flight = true

    local tmp = os.getenv("TEMP") or "."
    login_seq = login_seq + 1
    local out = tmp .. "\\lg_bili_login_" .. tostring(os.time()) .. "_" .. tostring(login_seq) .. ".json"
    pcall(os.remove, out)

    local settled = false
    local timer = nil
    local function finish_login(ok, info)
        if settled then return end
        settled = true
        if timer then
            pcall(function() timer:kill() end)
            timer = nil
        end
        if cb then cb(ok, info) end
    end

    local function spawn_failed()
        login_in_flight = false
        pcall(os.remove, out)
        log_warn("[bili_auth] login: spawn-failed")
        finish_login(false, { reason = "spawn-failed" })
    end

    local function arm_timeout(handle)
        timer = mp.add_timeout(180, function()
            if settled then return end
            settled = true
            if timer then
                pcall(function() timer:kill() end)
                timer = nil
            end
            login_in_flight = false
            pcall(os.remove, out)
            if handle ~= nil then
                pcall(mp.abort_async_command, handle)
            end
            log_warn("[bili_auth] login: timeout after 180s")
            if cb then cb(false, "timeout") end
        end)
    end

    local login_exe = locate_login_exe()
    if login_exe then
        local pok, handle = pcall(mp.command_native_async, {
            name = "subprocess", playback_only = false,
            capture_stdout = true, capture_stderr = true,
            args = { login_exe, "--out", out },
        }, function(success, res)
            if settled then return end
            -- 无论正常退出/异常退出先复位，避免回调内重入登录被 already-open 挡住
            login_in_flight = false
            local stdout_text = ""
            if type(res) == "table" and res.stdout ~= nil then
                stdout_text = tostring(res.stdout)
            end
            local status = type(res) == "table" and tonumber(res.status or res.exit_code) or nil
            if not success then
                pcall(os.remove, out)
                log_warn("[bili_auth] login: spawn-failed in callback")
                finish_login(false, { reason = "spawn-failed" })
                return
            end
            if status and status ~= 0 then
                log_warn("[bili_auth] login: process exited with status=" .. tostring(status))
            end
            consume_login_json(out, stdout_text, function(ok, info)
                finish_login(ok, info)
            end)
        end)
        if not pok or handle == nil then
            spawn_failed()
            return false
        end
        arm_timeout(handle)
        return true
    end

    -- 兜底：若 lg-bili-login.exe 不存在，提供精简 PowerShell 手动粘贴框
    local script = {
        "Add-Type -AssemblyName System.Windows.Forms;",
        "[System.Windows.Forms.Application]::EnableVisualStyles();",
        "$f = New-Object System.Windows.Forms.Form;",
        "$f.Text = '登录哔哩哔哩（粘贴 Cookie / SESSDATA）';",
        "$f.Width = 520; $f.Height = 260; $f.StartPosition = 'CenterScreen'; $f.TopMost = $true;",
        "$lbl = New-Object System.Windows.Forms.Label;",
        "$lbl.Left = 16; $lbl.Top = 14; $lbl.Width = 470; $lbl.Height = 46;",
        "$lbl.Text = '请粘贴完整 Cookie 串（含 SESSDATA=...）或裸 SESSDATA 值：';",
        "$f.Controls.Add($lbl);",
        "$tb = New-Object System.Windows.Forms.TextBox;",
        "$tb.Left = 16; $tb.Top = 64; $tb.Width = 470; $tb.Height = 80; $tb.Multiline = $true;",
        "$f.Controls.Add($tb);",
        "$btnOk = New-Object System.Windows.Forms.Button;",
        "$btnOk.Text = '保存并登录'; $btnOk.Left = 16; $btnOk.Top = 160; $btnOk.Width = 160;",
        "$f.Controls.Add($btnOk);",
        "$result = @{ mode = 'cancelled'; cookie = '' };",
        "$btnOk.Add_Click({ $result.mode = 'manual'; $result.cookie = $tb.Text; $f.Close() });",
        "$f.Add_FormClosed({ $json = ($result | ConvertTo-Json -Compress);",
        "  [System.IO.File]::WriteAllText('" .. ps_escape_path(out) .. "', $json, (New-Object System.Text.UTF8Encoding($false))) });",
        "[void]$f.ShowDialog();",
    }

    local pok2, handle2 = pcall(mp.command_native_async, {
        name = "subprocess", playback_only = false,
        capture_stdout = false, capture_stderr = false,
        args = { "powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden",
                 "-Command", table.concat(script, " ") },
    }, function(success, res)
        if settled then return end
        login_in_flight = false
        local stdout_text = ""
        if type(res) == "table" and res.stdout ~= nil then
            stdout_text = tostring(res.stdout)
        end
        if not success then
            pcall(os.remove, out)
            log_warn("[bili_auth] login: spawn-failed in callback")
            finish_login(false, { reason = "spawn-failed" })
            return
        end
        consume_login_json(out, stdout_text, function(ok, info)
            finish_login(ok, info)
        end)
    end)
    if not pok2 or handle2 == nil then
        spawn_failed()
        return false
    end
    arm_timeout(handle2)
    return true
end

--- 兼容保留的旧接口：如外部测试调用，透传 --proxy "" 与真实 stderr 错误
function M._import_from_browser(exe, browser, cb)
    if type(browser) ~= "string" or browser == "" then
        if cb then cb(false, nil, "bad-browser") end
        return false
    end
    if not exe then
        if cb then cb(false, nil, "yt-dlp-missing") end
        return false
    end
    local tmp = os.getenv("TEMP") or "."
    local jar = tmp .. "\\lg_bili_import.txt"
    pcall(os.remove, jar)

    local finished = false
    local timer = nil
    local handle = nil
    local function done(_, res)
        if finished then return end
        finished = true
        if timer then
            pcall(function() timer:kill() end)
            timer = nil
        end
        local err_txt = (type(res) == "table") and tostring(res.stderr or "") or ""
        local f = io.open(jar, "rb")
        if not f then
            pcall(os.remove, jar)
            local msg_err = err_txt ~= "" and err_txt:sub(1, 160) or "no-cookie-file"
            if cb then cb(false, nil, msg_err) end
            return
        end
        local text = f:read("*a") or ""
        f:close()
        pcall(os.remove, jar)
        if not text:find("SESSDATA") then
            if cb then cb(false, nil, "no-sessdata") end
            return
        end
        if cb then cb(true, text) end
    end

    local function spawn_failed(err)
        pcall(os.remove, jar)
        if not finished then
            finished = true
            if timer then
                pcall(function() timer:kill() end)
                timer = nil
            end
            if cb then cb(false, nil, err or "spawn-failed") end
        end
    end

    local function arm_timeout()
        timer = mp.add_timeout(30, function()
            if finished then return end
            finished = true
            if handle ~= nil then
                pcall(mp.abort_async_command, handle)
            end
            pcall(os.remove, jar)
            if cb then cb(false, nil, "timeout") end
        end)
    end

    local ytdlp_args = {
        "--proxy", "", "--cookies-from-browser", browser, "--cookies", jar,
        "--skip-download", "--no-warnings", "--no-progress",
        "https://www.bilibili.com/video/BV1GJ411x7h7",
    }

    local ok_mod, ytdlp2 = pcall(require, "services.ytdlp")
    local use_module = ok_mod and type(ytdlp2) == "table" and type(ytdlp2.run) == "function"
    local use_direct = false
    if use_module and type(ytdlp2.locate) == "function" then
        local lok, located = pcall(ytdlp2.locate)
        if lok and type(located) == "string" and located ~= "" and located ~= exe then
            use_direct = true
        end
    end

    if use_module and not use_direct then
        local pok, rok, rh = pcall(ytdlp2.run, ytdlp_args, done)
        if not pok or not rok or rh == nil then
            if not finished then spawn_failed(nil) end
            return false
        end
        if finished then return true end
        handle = rh
        arm_timeout()
        return true
    end

    if type(exe) == "string" and exe ~= "" then
        local spawn_args = { exe }
        for _, a in ipairs(ytdlp_args) do
            spawn_args[#spawn_args + 1] = a
        end
        local pok, rh = pcall(mp.command_native_async, {
            name = "subprocess", playback_only = false,
            capture_stdout = true, capture_stderr = true,
            args = spawn_args,
        }, done)
        if not pok or rh == nil then
            spawn_failed(nil)
            return false
        end
        if finished then return true end
        handle = rh
        arm_timeout()
        return true
    end

    if not finished then
        done(false, { stderr = "ytdlp-module-missing" })
    end
    return false
end

return M
