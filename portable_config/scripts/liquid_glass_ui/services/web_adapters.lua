--[[
    liquid_glass_ui / services / web_adapters.lua

    网页直连适配：识别 bilibili / YouTube 链接、展开短链、规范化干净链接。

    纯函数模块（不碰 mp，不联网），便于单测：
      M.parse(url)     -> { site, kind, id, p, t, canonical, short, short_host } | nil
      M.normalize(url) -> 干净链接 或 nil
      M.site_of(url)   -> "bilibili" | "youtube" | nil
      M.short_host(url)-> 短链域名 或 nil
      M.with_time(url, sec) / M.with_page(url, p)

    规范形式（与用户要求一致）：
      bilibili: https://www.bilibili.com/video/av881178960/   （av 号统一保留 av 前缀）
                BV 号保留 BV 原样：https://www.bilibili.com/video/BV1xx411c7mD/
      youtube : https://www.youtube.com/watch?v=<11位id>
    分P/时间点作为查询参数保留：?p=2  /  ?t=90
]]

local M = {}

M.SITE_BILI = "bilibili"
M.SITE_YT = "youtube"

-- 短链域名（需要联网 302 才能拿到真实地址，由调用方用 curl -sIL 解析）
local SHORT_HOSTS = {
    ["b23.tv"] = M.SITE_BILI,
    ["bili2233.cn"] = M.SITE_BILI,
    ["youtu.be"] = M.SITE_YT,
}

local function trim(s)
    return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function split_url(u)
    u = tostring(u or ""):gsub("#.*$", "")
    local scheme, rest = u:match("^(%a[%w+.-]*)://(.+)$")
    if not rest then
        scheme, rest = "https", u
    end
    local host, path_query = rest:match("^([^/]+)/?(.*)$")
    if not host then
        return nil
    end
    local path, query = path_query:match("^([^?]*)(.*)$")
    query = query:gsub("^%?", "")
    path = path or ""
    if path:sub(1, 1) ~= "/" then
        path = "/" .. path          -- 统一成绝对路径，后面所有 ^/xxx/ 匹配才成立
    end
    return scheme:lower(), host:lower():gsub(":%d+$", ""):gsub("^www%.", ""), path, query
end

local function query_get(q, key)
    if not q or q == "" then
        return nil
    end
    for k, v in q:gmatch("([%w_%-%.]+)=([^&]*)") do
        if k == key then
            return v
        end
    end
    return nil
end

--- 极简 URL 解码（够用于 ?p= / ?t= 这类纯数字/字母）
local function urldecode(s)
    return (tostring(s or ""):gsub("%%(%x%x)", function(h)
        return string.char(tonumber(h, 16))
    end))
end

local function is_digits(s)
    return type(s) == "string" and s ~= "" and s:match("^%d+$") ~= nil
end

--- bilibili 视频 id 归一：BV... 原样，纯数字或 av 前缀 → av<数字>
local function bili_video_id(seg)
    if not seg or seg == "" then
        return nil
    end
    local bv = seg:match("^([Bb][Vv][%w]+)$")
    if bv then
        return "BV" .. bv:sub(3)
    end
    local av = seg:match("^[Aa][Vv](%d+)$")
    if av then
        return "av" .. av
    end
    if is_digits(seg) then
        return "av" .. seg
    end
    return nil
end

local norm_time

local function bili_canonical(id, p, t)
    local u = "https://www.bilibili.com/video/" .. id .. "/"
    local q = {}
    if p and tonumber(p) and tonumber(p) > 1 then
        q[#q + 1] = "p=" .. tostring(math.floor(tonumber(p)))
    end
    local tsec = norm_time(t)
    if tsec and tonumber(tsec) and tonumber(tsec) > 0 then
        q[#q + 1] = "t=" .. tostring(math.floor(tonumber(tsec)))
    end
    if #q > 0 then
        u = u .. "?" .. table.concat(q, "&")
    end
    return u
end

--- 把 "42" / "42.5" / "42s" / "1h" / "1h30s" / "1m2s" / "1h2m3s" 统一成秒
norm_time = function(v)
    local s = tostring(v or ""):gsub("%s", ""):lower()
    if s == "" then return nil end
    if s:find("[hms]") then
        local h = tonumber(s:match("(%d+)h") or 0) or 0
        local m = tonumber(s:match("(%d+)m") or 0) or 0
        local sec = tonumber(s:match("(%d+)s") or 0) or 0
        local total = h * 3600 + m * 60 + sec
        if total <= 0 and not s:match("^0+[hms]") then return nil end
        return tostring(math.floor(total))
    end
    local num = tonumber(s)
    if num and num >= 0 then
        return tostring(math.floor(num))
    end
    s = s:gsub("[^%d]", "")
    if s == "" then return nil end
    return tostring(tonumber(s))
end

local function yt_canonical(id, t)
    local u = "https://www.youtube.com/watch?v=" .. id
    if t and tonumber(t) and tonumber(t) > 0 then
        u = u .. "&t=" .. tostring(math.floor(tonumber(t)))
    end
    return u
end

local function bili_live_result(room)
    if room and room ~= "" then
        return {
            site = M.SITE_BILI, kind = "live", is_live = true, id = room,
            canonical = "https://live.bilibili.com/" .. room,
        }
    end
    return { site = M.SITE_BILI, kind = "live", is_live = true, canonical = nil }
end

--- bangumi 规范链接：base 末尾按需追加 ?t=<秒>
local function bili_bg_canonical(base, t)
    local ts = norm_time(t)
    if ts and ts ~= "" then
        return base .. "?t=" .. ts
    end
    return base
end

local function parse_bili(host, path, query)
    -- 后缀边界：必须整段相等，或是 ".bilibili.com" 结尾（拦住 evilbilibili.com）
    if host ~= "bilibili.com" and not host:match("%.bilibili%.com$") then
        return nil
    end
    if host:match("^live%.") then
        -- live.bilibili.com/<digits> | /blanc/<digits> | /h5/<digits>
        local room = path:match("^/(%d+)/?$")
            or path:match("^/blanc/(%d+)/?$")
            or path:match("^/h5/(%d+)/?$")
        return bili_live_result(room)
    end
    local seg = path:match("^/video/([^/]+)")
    local kind = "video"
    if not seg then
        -- 直播间 / 番剧 / 稍后再看等：识别站点但标记为其它类型（不接管解析）
        if path:match("^/live/") then
            -- bilibili.com/live/<digits>（www. 前缀已在 split_url 里剥掉）
            local room = path:match("^/live/(%d+)/?$")
            return bili_live_result(room)
        elseif path:match("^/bangumi/") or path:match("^/anime/") then
            local t = query_get(query, "t") or query_get(query, "start")
            local ss = path:match("^/bangumi/play/ss(%d+)")
            local ep = path:match("^/bangumi/play/ep(%d+)")
            local md = path:match("^/bangumi/media/md(%d+)")
            if ss then
                return {
                    site = M.SITE_BILI, kind = "bangumi", is_bangumi = true,
                    id = "ss" .. ss, season_id = ss, t = t,
                    canonical = bili_bg_canonical(
                        "https://www.bilibili.com/bangumi/play/ss" .. ss, t),
                }
            elseif ep then
                return {
                    site = M.SITE_BILI, kind = "bangumi", is_bangumi = true,
                    id = "ep" .. ep, ep_id = ep, t = t,
                    canonical = bili_bg_canonical(
                        "https://www.bilibili.com/bangumi/play/ep" .. ep, t),
                }
            elseif md then
                return {
                    site = M.SITE_BILI, kind = "bangumi", is_bangumi = true,
                    id = "md" .. md, media_id = md,
                    canonical = bili_bg_canonical(
                        "https://www.bilibili.com/bangumi/media/md" .. md, nil),
                }
            end
            return { site = M.SITE_BILI, kind = "bangumi" }
        elseif path:match("^/medialist/") or path:match("^/list/") or path:match("^/festival/") then
            local qbv = query_get(query, "bvid")
            local qav = query_get(query, "aid")
            local qid = bili_video_id(qbv or qav)
            if qid then
                local qp = query_get(query, "p")
                local qt = query_get(query, "t") or query_get(query, "start")
                return {
                    site = M.SITE_BILI, kind = "video", id = qid, p = qp, t = qt,
                    canonical = bili_canonical(qid, qp, qt),
                }
            end
            return { site = M.SITE_BILI, kind = "list" }
        end
        return { site = M.SITE_BILI, kind = "other" }
    end
    local id = bili_video_id(seg)
    if not id then
        return { site = M.SITE_BILI, kind = "other" }
    end
    local p = query_get(query, "p")
    local t = query_get(query, "t") or query_get(query, "start")
    return {
        site = M.SITE_BILI, kind = kind, id = id, p = p, t = t,
        canonical = bili_canonical(id, p, t),
    }
end

local function parse_yt(host, path, query)
    local ok_host = (host == "youtube.com") or (host:match("%.youtube%.com$") ~= nil)
        or (host == "youtube-nocookie.com")
    if not ok_host then
        return nil
    end
    -- 直播：/live/<11位视频id>
    local live_id = path:match("^/live/([%w_%-]+)")
    if live_id and #live_id == 11 then
        local t_live = norm_time(query_get(query, "t") or query_get(query, "start"))
        return {
            site = M.SITE_YT, kind = "live", is_live = true, id = live_id,
            canonical = yt_canonical(live_id, t_live),
        }
    end
    -- 频道直播间：/@<handle>/live、/channel/<id>/live、/c/<name>/live、/user/<name>/live
    local seg = path:match("^/(@[^/]+)/live/?$")
        or path:match("^/(channel/[^/]+)/live/?$")
        or path:match("^/(c/[^/]+)/live/?$")
        or path:match("^/(user/[^/]+)/live/?$")
    if seg then
        return {
            site = M.SITE_YT, kind = "live", is_live = true, id = seg,
            canonical = "https://www.youtube.com/" .. seg .. "/live",
        }
    end

    if path:match("^/playlist/?$") then
        local list_id = query_get(query, "list")
        if list_id and list_id ~= "" then
            return { site = M.SITE_YT, kind = "playlist", id = list_id, canonical = nil }
        end
    end

    local id
    id = query_get(query, "v")
    if not id then
        id = path:match("^/shorts/([%w_%-]+)") or path:match("^/embed/([%w_%-]+)")
            or path:match("^/v/([%w_%-]+)")
    end
    if not id or #id ~= 11 then
        return { site = M.SITE_YT, kind = "other" }
    end
    local t = norm_time(query_get(query, "t") or query_get(query, "start"))
    return {
        site = M.SITE_YT, kind = "video", id = id, t = t,
        canonical = yt_canonical(id, t),
    }
end

--- 解析任意链接。短链返回 short=true（canonical 为 nil，需先展开）。
function M.parse(url)
    local u = trim(url)
    if u == "" or not u:match("^%a[%w+.-]*://") and not u:match("^[%w%-%.]+%.") then
        return nil
    end
    if not u:match("^%a[%w+.-]*://") then
        u = "https://" .. u
    end
    local scheme, host, path, query = split_url(u)
    if not scheme then
        return nil
    end

    local short_site = SHORT_HOSTS[host]
    if short_site == M.SITE_YT then
        -- youtu.be/<id> 的 id 就在路径里，不需要联网展开
        local vid = path:match("^/([%w_%-]+)")
        if vid and #vid == 11 then
            local t2 = norm_time(query_get(query, "t"))
            return {
                site = M.SITE_YT, kind = "video", id = vid, t = t2,
                canonical = yt_canonical(vid, t2),
            }
        end
        return { site = M.SITE_YT, kind = "other", short = true, short_host = host }
    elseif short_site then
        -- b23.tv / bili2233.cn：必须 302 才能拿到 BV 号
        return {
            site = short_site, kind = "short", short = true, short_host = host,
            id = path:match("^/?([%w_%-]+)"),
            canonical = nil,
        }
    end

    local r = parse_bili(host, path, query)
    if r then
        return r
    end
    return parse_yt(host, path, query)
end

--- 规范化：已是干净链接则原样返回；短链返回 nil（调用方先展开再规范化）。
function M.normalize(url)
    local r = M.parse(url)
    if not r then
        return nil
    end
    return r.canonical
end

function M.site_of(url)
    local r = M.parse(url)
    return r and r.site or nil
end

function M.short_host(url)
    local r = M.parse(url)
    return (r and r.short) and r.short_host or nil
end

--- 在干净链接上设置时间点（秒）
function M.with_time(url, sec)
    local r = M.parse(url)
    if not r or not r.canonical then
        return url
    end
    sec = math.floor(tonumber(sec) or 0)
    local base = r.canonical:gsub("[&?]t=%d+", "")
    if sec <= 0 then
        return base
    end
    local sep = base:find("?", 1, true) and "&" or "?"
    return base .. sep .. "t=" .. tostring(sec)
end

--- 在 bilibili 链接上设置分P
function M.with_page(url, page)
    local r = M.parse(url)
    if not r or r.site ~= M.SITE_BILI or not r.canonical then
        return url
    end
    page = math.floor(tonumber(page) or 1)
    if r.kind == "video" and r.id then
        return bili_canonical(r.id, page, r.t)
    end
    local base = r.canonical:gsub("([?&])p=%d+", "%1"):gsub("[?&]+$", ""):gsub("%?&", "?")
    if page <= 1 then
        return base
    end
    local sep = base:find("?", 1, true) and "&" or "?"
    return base .. sep .. "p=" .. tostring(page)
end

--- 目标分P 的干净链接：切换分P 时从头播放，剥掉 t= / start= 时间参数。
--- 非 bilibili 视频链接（YouTube、本地路径、直播间等）原样返回。
function M.bili_page_url(url, page)
    local r = M.parse(url)
    if not r or r.site ~= M.SITE_BILI or r.kind ~= "video" or not r.canonical then
        return url
    end
    local u = M.with_page(url, page)
    if type(u) ~= "string" then
        return url
    end
    local clean = u
        :gsub("([?&])t=%d+", "%1")
        :gsub("([?&])start=%d+", "%1")
        :gsub("[?&]+$", "")
        :gsub("%?&", "?")
    -- with_page 在 canonical 只有 p/t 时剥 p 可能残留 "&" 在 "?" 前，这里一并收口
    clean = clean:gsub("[?&]+$", ""):gsub("%?&", "?"):gsub("&%?", "?")
    return clean
end

--- 解析 B 站 x/web-interface/view 的 data（obj.data）里的 pages 数组。
--- 返回按 page 升序排列的列表；入参非法或无有效项时返回 {}。
function M.parse_bili_pages(view_data)
    local out = {}
    if type(view_data) ~= "table" then
        return out
    end
    local pages = view_data.pages
    if type(pages) ~= "table" or #pages == 0 then
        return out
    end
    for idx = 1, #pages do
        local p = pages[idx]
        if type(p) == "table" then
            out[#out + 1] = {
                page = math.floor(tonumber(p.page) or idx),
                cid = p.cid,
                part = tostring(p.part or ""),
                duration = tonumber(p.duration) or 0,
            }
        end
    end
    if #out == 0 then
        return {}
    end
    table.sort(out, function(a, b)
        if a.page == b.page then
            return false
        end
        return a.page < b.page
    end)
    return out
end

--- 给人看的站点名（用于按钮文案/提示）
function M.site_label(site)
    if site == M.SITE_BILI then return "哔哩哔哩" end
    if site == M.SITE_YT then return "YouTube" end
    return "网页"
end

--- 该站点是否有弹幕 / 章节 / 清晰度 / CC 字幕 / 直播能力（is_live 可省略，向后兼容）
function M.capabilities(site, is_live)
    local live = is_live == true
    if site == M.SITE_BILI then
        if live then
            return { danmaku = false, chapters = false, quality = true, login = true, cc = false, live = true }
        end
        return { danmaku = true, chapters = false, quality = true, login = true, cc = true, live = false }
    elseif site == M.SITE_YT then
        -- YouTube 不需要本项目登录（登录弹窗是 B 站专用的 bili_login）
        if live then
            return { danmaku = false, chapters = false, quality = true, login = false, cc = true, live = true }
        end
        return { danmaku = false, chapters = true, quality = true, login = false, cc = true, live = false }
    end
    return { danmaku = false, chapters = false, quality = false, login = false, cc = false, live = live }
end

--- 补全协议：已是 xxx:// 的原样返回；支持分享文案中提取 http(s):// 链接；像域名的补 https://
function M.ensure_scheme(url)
    local u = trim(url)
    if u == "" then
        return nil
    end
    if not u:match("^%a[%w+.-]*://") then
        local embedded = u:match("(https?://[^%s]+)")
        if embedded then
            embedded = embedded:gsub("[%]%)\"'】）》。，,;!！?？]+$", "")
            if embedded ~= "" then
                return embedded
            end
        end
    end
    if u:match("^%a[%w+.-]*://") then
        return u
    end
    if u:match("^[%w%-%.]+%.") then
        return "https://" .. u
    end
    return u
end

return M
