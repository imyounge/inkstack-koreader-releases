--[[--
通用 OPDS 适配器（FR-18 / 阶段 2）
- 只从用户配置的 OPDS 根 URL 出发，完全按 feed 内 link/rel 遍历，不拼任何后端路径
- 不调用 kbapi / Kavita OPDS；认证使用配置的 HTTP Basic（可选），仅同源发送 Authorization
- 解析使用 kbxml（local-name、保留重复 meta/link/author），响应必须为 application/atom+xml
- 分页只认 feed 级 rel="next"；不猜 page 参数
--]]--

local logger = require("logger")
local _ = require("kbi18n")._
local socketutil = require("socketutil")
local url = require("socket.url")
local mime = require("mime")
local ok_sha2, sha2 = pcall(require, "ffi/sha2")

local KBClient = require("kbclient")
local KBCookieJar = require("kbcookie")
local kbxml = require("kbxml")
local kbsettings = require("kbsettings")

local kbgopds = {}

local MAX_FEED_BYTES = 16 * 1024 * 1024
local MAX_SEARCH_BYTES = 1 * 1024 * 1024
local UNKNOWN_AUTHOR = "未知作者"

local client
local function getClient()
    if not client then
        client = KBClient:new{ cookie_jar = KBCookieJar:new() }
    end
    return client
end

function kbgopds.resetClient()
    client = nil
end

function kbgopds.isEnabled()
    return kbsettings.getBookSourceType() == "opds"
end

function kbgopds.getRootUrl()
    local u = kbsettings.getOpdsUrl()
    if not u or u == "" then return nil end
    return u
end

local function schemeOf(parsed)
    return parsed and parsed.scheme and parsed.scheme:lower() or ""
end

local function hostOf(parsed)
    return parsed and parsed.host and parsed.host:lower() or ""
end

local function portOf(parsed)
    local p = parsed and tonumber(parsed.port)
    if p then return p end
    local s = schemeOf(parsed)
    if s == "https" then return 443 end
    if s == "http" then return 80 end
    return nil
end

function kbgopds.sameOrigin(a_url, b_url)
    if type(a_url) ~= "string" or type(b_url) ~= "string" then return false end
    local a, b = url.parse(a_url), url.parse(b_url)
    if not a or not b then return false end
    local sa, sb = schemeOf(a), schemeOf(b)
    if (sa ~= "http" and sa ~= "https") or sa ~= sb then return false end
    if hostOf(a) == "" or hostOf(a) ~= hostOf(b) then return false end
    return portOf(a) == portOf(b)
end

-- 仅同源附带 Basic；跨主机 feed/封面/下载不转发 Authorization
function kbgopds.authHeaders(target_url)
    local user = kbsettings.getOpdsUsername()
    if not kbgopds.sameOrigin(target_url, kbgopds.getRootUrl()) then return {} end
    local password = kbsettings.getOpdsPassword() or ""
    if user == nil or user == "" then return {} end
    local token = mime.b64(user .. ":" .. password)
    return { Authorization = "Basic " .. token }
end

-- 补全相对 URL（base_url 为当前 feed/资源地址；缺省用配置的 OPDS 根 URL）
function kbgopds.absolute(href, base_url)
    if type(href) ~= "string" then return nil end
    href = href:gsub("^%s+", ""):gsub("%s+$", "")
    if href == "" then return nil end
    if href:match("^[%a][%w+.-]*://") then return href end
    local base = base_url and base_url ~= "" and base_url or kbgopds.getRootUrl()
    if not base or base == "" then return nil end
    local resolved = url.absolute(base, href)
    if resolved then return resolved end
    -- 兜底：极少见情况下 url.absolute 失败
    if href:sub(1, 1) == "/" then
        local parsed = url.parse(base)
        if parsed and parsed.scheme and parsed.host then
            local origin = parsed.scheme .. "://" .. parsed.host
            if parsed.port then origin = origin .. ":" .. tostring(parsed.port) end
            return origin .. href
        end
    end
    return href
end

local function headerValue(headers, name)
    if type(headers) ~= "table" then return nil end
    local want = name:lower()
    for k, v in pairs(headers) do
        if tostring(k):lower() == want then return v end
    end
    return nil
end

local function error_for_code(code, headers_text, status, block_timeout, total_timeout)
    if code == 401 then
        return _("OPDS 认证失败：请检查用户名和密码（HTTP 401）")
    elseif code == 403 then
        return _("OPDS 无权限访问：请检查账号权限或服务端是否已开启 OPDS（HTTP 403）")
    end
    local msg = KBClient.describe_error(code, block_timeout, total_timeout)
        or (type(code) == "number" and ("HTTP " .. tostring(code)))
        or headers_text
        or status
        or _("网络不可用")
    if status and code and type(code) == "number" then
        msg = msg .. " " .. tostring(status)
    end
    return msg
end

-- 底层 GET：返回 body, response_headers, code；失败返回 nil, err, code
function kbgopds.httpGet(url_str, opts)
    opts = opts or {}
    if not url_str or url_str == "" then return nil, _("地址为空") end
    local max_bytes = opts.max_bytes or MAX_FEED_BYTES
    local chunks = {}
    local total = 0
    local too_large = false
    local sink = function(chunk)
        if not chunk then return 1 end
        total = total + #chunk
        if total > max_bytes then
            too_large = true
            return nil, "response too large"
        end
        chunks[#chunks + 1] = chunk
        return 1
    end
    local headers = {
        ["Accept-Encoding"] = "identity",
        ["Accept"] = opts.accept or "application/atom+xml, application/xml;q=0.9, */*;q=0.5",
    }
    for k, v in pairs(kbgopds.authHeaders(url_str)) do headers[k] = v end
    local block_timeout, total_timeout = socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
    local c = getClient()
    local ok, code, resp_headers, status = pcall(c.request, c, {
        url = url_str,
        method = "GET",
        headers = headers,
        sink = sink,
    })
    socketutil:reset_timeout()
    if not ok then
        logger.warn("KavitaBooks: generic OPDS fetch pcall error", code)
        return nil, tostring(code)
    end
    if too_large then
        logger.warn("KavitaBooks: generic OPDS response too large", total)
        return nil, _("服务器响应过大")
    end
    if code == 200 then
        return table.concat(chunks), resp_headers or {}, 200
    end
    local err = error_for_code(code, nil, status, block_timeout, total_timeout)
    logger.warn("KavitaBooks: generic OPDS fetch failed", code, status)
    return nil, err, code
end

local function contentTypeOf(headers)
    local v = headerValue(headers, "content-type")
    if type(v) ~= "string" then return "" end
    return v:gsub("^%s+", ""):gsub("%s+$", ""):lower()
end

-- 合法 OPDS feed 的 Content-Type：Atom 首选，但 application/xml / text/xml 同样是常见服务端返回
-- （不少 OPDS 实现直接回 application/xml 或 text/xml），此前只认 atom 前缀会把合法 feed 误拒。
-- 忽略 charset 等参数；结构校验（doc.name == "feed"）不变。
local ATOM_CONTENT_TYPES = {
    ["application/atom+xml"] = true,
    ["application/xml"] = true,
    ["text/xml"] = true,
}

function kbgopds.isAtomContentType(headers)
    local ct = contentTypeOf(headers)
    local main = ct:match("^([^;]+)")
    if not main then return false end
    main = main:gsub("^%s+", ""):gsub("%s+$", "")
    return ATOM_CONTENT_TYPES[main] == true
end

------------------------------------------------------------------------
-- feed 归一化
------------------------------------------------------------------------

local function startsWith(s, prefix)
    return type(s) == "string" and s:sub(1, #prefix) == prefix
end

local function endsWith(s, suffix)
    return type(s) == "string" and #s >= #suffix and s:sub(-#suffix) == suffix
end

local function normalizeRel(rel)
    if type(rel) ~= "string" then return "" end
    return rel:lower():gsub("^%s+", ""):gsub("%s+$", "")
end

local function classifyFormat(mime_type, title)
    local m = tostring(mime_type or ""):lower()
    local t = tostring(title or ""):lower()
    if m:find("epub", 1, true) or t:find("epub", 1, true) then
        return "epub", 1
    end
    if m:find("pdf", 1, true) or t:find("pdf", 1, true) then
        return "pdf", 2
    end
    if m:find("cbz", 1, true) or m:find("comicbook", 1, true)
        or t:find("cbz", 1, true) or t:find("comic", 1, true) then
        -- comicbook-rar / cbr 不是 zip 容器，保守归为不支持
        if m:find("rar", 1, true) or t:find("cbr", 1, true) then
            return nil, 4
        end
        if m:find("zip", 1, true) or m:find("comicbook", 1, true) or t:find("cbz", 1, true) then
            return "cbz", 3
        end
    end
    return nil, 4
end

local function isAcquisitionRel(rel)
    rel = normalizeRel(rel)
    if rel == "" then return false end
    if rel == "http://opds-spec.org/acquisition" or rel:sub(1, #"http://opds-spec.org/acquisition") == "http://opds-spec.org/acquisition" then
        return true
    end
    if rel == "acquisition" or startsWith(rel, "acquisition/") then
        return true
    end
    return false
end

local function isSubsectionRel(rel)
    rel = normalizeRel(rel)
    if rel == "subsection" or rel == "section" then return true end
    if endsWith(rel, "/subsection") or endsWith(rel, "/section") then return true end
    return false
end

local function isCollectionRel(rel)
    rel = normalizeRel(rel)
    if rel == "collection" or rel == "http://opds-spec.org/collection" or endsWith(rel, "/collection") then
        return true
    end
    return false
end

-- 规范化 OPDS href：去 userinfo/fragment、小写 scheme/host、剥离默认端口与尾斜杠
function kbgopds.normalizeHref(raw_url)
    if type(raw_url) ~= "string" then return nil end
    local s = raw_url:gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then return nil end
    s = s:gsub("#.*$", "")
    local parsed = url.parse(s)
    if parsed and parsed.scheme and parsed.host then
        local scheme = parsed.scheme:lower()
        local host = parsed.host:lower()
        local port = tonumber(parsed.port)
        if (scheme == "http" and port == 80) or (scheme == "https" and port == 443) then
            port = nil
        end
        local path = parsed.path or "/"
        path = path:gsub("//+", "/")
        if path == "" then path = "/" end
        if #path > 1 then path = path:gsub("/+$", "") end
        local out = scheme .. "://" .. host
        if port then out = out .. ":" .. tostring(port) end
        out = out .. path
        if parsed.query and parsed.query ~= "" then
            out = out .. "?" .. parsed.query
        end
        return out
    end
    if s == "" then return nil end
    if #s > 1 then s = s:gsub("/+$", "") end
    return s
end

-- 通用 OPDS 系列 key：o + sha256(seed) 前 12 位小写 hex
function kbgopds.seriesKeyForSeed(seed)
    if type(seed) ~= "string" or seed == "" then return nil end
    if not ok_sha2 or not sha2 or not sha2.sha256 then return nil end
    local ok, digest = pcall(sha2.sha256, seed)
    if not ok or type(digest) ~= "string" or #digest < 12 then return nil end
    return "o" .. digest:sub(1, 12):lower()
end

function kbgopds.seriesKeyForEntry(entry, ctx)
    if type(entry) ~= "table" then return nil end
    if type(entry.series_key) == "string" and entry.series_key:match("^o[0-9a-f]+$") then
        return entry.series_key
    end
    ctx = ctx or {}
    -- 1) nav / 系列条目自身：优先稳定条目 id，其次规范化 href
    if entry.kind == "nav" or (entry.kind ~= "book" and (entry.xml_id or entry.href)) then
        local seed = (type(entry.xml_id) == "string" and entry.xml_id ~= "" and entry.xml_id)
            or (type(entry.id) == "string" and entry.id ~= "" and entry.id ~= entry.text and entry.id ~= entry.title and entry.id)
            or kbgopds.normalizeHref(entry.href or entry.url)
        return kbgopds.seriesKeyForSeed(seed)
    end
    -- 2) book 条目：优先 rel="collection" 链接
    if type(entry.collection_href) == "string" and entry.collection_href ~= "" then
        return kbgopds.seriesKeyForSeed(kbgopds.normalizeHref(entry.collection_href))
    end
    -- 3) belongs-to-collection 系列：匹配所在系列 nav/feed 上下文优先，否则以规范化 OPDS 源隔离
    if type(entry.collection) == "string" and entry.collection ~= "" then
        local nav = ctx.nav_item
        local feed = ctx.feed
        local col = entry.collection
        if nav and (nav.text == col or nav.title == col) then
            local k = kbgopds.seriesKeyForEntry(nav)
            if k then return k end
        end
        if feed and feed.title == col then
            local fseed = (type(feed.xml_id) == "string" and feed.xml_id ~= "" and feed.xml_id)
                or kbgopds.normalizeHref(feed.url or ctx.feed_url)
            local k = kbgopds.seriesKeyForSeed(fseed)
            if k then return k end
        end
        local base = kbgopds.normalizeHref(ctx.root_url or kbgopds.getRootUrl()
            or (feed and feed.url) or ctx.feed_url or entry._gopds_feed_url)
        if base then
            return kbgopds.seriesKeyForSeed(base .. "#collection:" .. col)
        end
        return kbgopds.seriesKeyForSeed("collection:" .. col)
    end
    -- 4) 无 collection 单本书：使用条目稳定 id 或规范化下载地址
    local seed = (type(entry.xml_id) == "string" and entry.xml_id ~= "" and entry.xml_id)
        or (type(entry.id) == "string" and entry.id ~= "" and entry.id ~= entry.text and entry.id ~= entry.title and entry.id)
        or kbgopds.normalizeHref(entry.download_url or entry.href)
    return kbgopds.seriesKeyForSeed(seed)
end

local function coverPriority(rel)
    rel = normalizeRel(rel)
    if rel == "http://opds-spec.org/image/thumbnail" or rel == "thumbnail" then return 1 end
    if rel == "http://opds-spec.org/image" then return 2 end
    if rel == "http://opds-spec.org/cover" or rel == "cover" then return 3 end
    return nil
end

local function extractAuthors(entry)
    local names = {}
    for _, a in ipairs(kbxml.children(entry, "author")) do
        local name_node = kbxml.child(a, "name")
        local name = name_node and kbxml.text(name_node) or kbxml.text(a)
        if name and name ~= "" then
            local dup = false
            for _, existing in ipairs(names) do
                if existing == name then dup = true break end
            end
            if not dup then names[#names + 1] = name end
        end
    end
    if #names == 0 then return _(UNKNOWN_AUTHOR), false end
    return table.concat(names, " / "), true
end

local function extractCollection(entry)
    local collection, collection_id, position_raw, position_refines
    for _, meta in ipairs(kbxml.children(entry, "meta")) do
        local prop = normalizeRel(kbxml.attr(meta, "property"))
        local val = kbxml.text(meta)
        if prop == "belongs-to-collection" and collection == nil and val ~= "" then
            collection = val
            collection_id = kbxml.attr(meta, "id")
        elseif prop == "group-position" and val ~= "" then
            local refines = kbxml.attr(meta, "refines")
            if position_raw == nil then
                position_raw, position_refines = val, refines
            elseif collection_id and refines then
                local r = refines:gsub("^#", "")
                if r == collection_id or tostring(collection_id):gsub("^#", "") == r then
                    position_raw, position_refines = val, refines
                end
            end
        end
    end
    if collection_id and position_raw and position_refines then
        local r = tostring(position_refines):gsub("^#", "")
        local cid = tostring(collection_id):gsub("^#", "")
        if r == cid then
            -- 已匹配
        end
    end
    local group_position = tonumber(position_raw)
    return collection, group_position
end

local function normalizeFeed(doc, request_url)
    local title_node = kbxml.child(doc, "title")
    local feed_title = title_node and kbxml.text(title_node) or ""
    local feed_xml_id = kbxml.text(kbxml.child(doc, "id") or {}) or ""
    local feed = {
        url = request_url,
        title = feed_title,
        id = feed_xml_id ~= "" and feed_xml_id or nil,
        xml_id = feed_xml_id ~= "" and feed_xml_id or nil,
        entries = {},
        total = tonumber(kbxml.text(kbxml.child(doc, "totalresults") or {})),
        start_index = tonumber(kbxml.text(kbxml.child(doc, "startindex") or {})),
        items_per_page = tonumber(kbxml.text(kbxml.child(doc, "itemsperpage") or {})),
        next_url = nil,
        search = nil,
    }
    for _, link in ipairs(kbxml.children(doc, "link")) do
        local rel = normalizeRel(kbxml.attr(link, "rel"))
        local href = kbgopds.absolute(kbxml.attr(link, "href"), request_url)
        if rel == "next" or endsWith(rel, "/next") then
            if href then feed.next_url = href end
        elseif rel == "search" and href then
            local typ = kbxml.attr(link, "type") or ""
            local lt = typ:lower()
            if feed.search == nil or lt:find("opensearchdescription", 1, true) then
                feed.search = { href = href, type = typ, title = kbxml.attr(link, "title") or "" }
            end
        end
    end

    for _, entry in ipairs(kbxml.children(doc, "entry")) do
        local id = kbxml.text(kbxml.child(entry, "id") or {}) or ""
        local title = kbxml.text(kbxml.child(entry, "title") or {})
        if title == "" then title = _("未命名") end
        local summary_node = kbxml.child(entry, "summary") or kbxml.child(entry, "content")
        local summary = summary_node and kbxml.text(summary_node) or ""
        local subsection_href
        local collection_href
        local cover_href, cover_priority = nil, 99
        local acq_links = {}
        for _, link in ipairs(kbxml.children(entry, "link")) do
            local href = kbgopds.absolute(kbxml.attr(link, "href"), request_url)
            local rel = normalizeRel(kbxml.attr(link, "rel"))
            if href then
                if isAcquisitionRel(rel) then
                    acq_links[#acq_links + 1] = {
                        href = href,
                        type = kbxml.attr(link, "type") or "",
                        title = kbxml.attr(link, "title") or "",
                    }
                elseif isCollectionRel(rel) and not collection_href then
                    collection_href = href
                elseif isSubsectionRel(rel) and not subsection_href then
                    subsection_href = href
                end
                local cp = coverPriority(rel)
                if cp and cp < cover_priority then
                    cover_href, cover_priority = href, cp
                end
            end
        end

        if #acq_links > 0 then
            local formats = {}
            for idx, link in ipairs(acq_links) do
                local ext, rank = classifyFormat(link.type, link.title)
                local label = link.title:gsub("^%s+", ""):gsub("%s+$", "")
                if label == "" then
                    if ext then label = ext:upper() else label = _("未知格式") end
                end
                formats[#formats + 1] = {
                    href = link.href,
                    type = link.type,
                    title = link.title,
                    label = label,
                    ext = ext,
                    supported = ext ~= nil,
                    rank = rank,
                    order = idx,
                }
            end
            table.sort(formats, function(a, b)
                if a.rank ~= b.rank then return a.rank < b.rank end
                return a.order < b.order
            end)
            local default_fmt
            for _, fmt in ipairs(formats) do
                if fmt.supported then default_fmt = fmt break end
            end
            local author, author_known = extractAuthors(entry)
            local collection, group_position = extractCollection(entry)
            local xml_id = id ~= "" and id or nil
            local key = id ~= "" and id or (default_fmt and default_fmt.href) or cover_href or title
            local book = {
                kind = "book",
                generic_opds = true,
                id = id ~= "" and id or key,
                xml_id = xml_id,
                key = key,
                text = title,
                raw_title = title,
                title = title,
                author = author,
                author_known = author_known,
                summary = summary ~= "" and summary or nil,
                cover = cover_href,
                collection = collection,
                collection_href = collection_href,
                group_position = group_position,
                formats = formats,
                format = default_fmt and default_fmt.ext:upper() or nil,
                ext = default_fmt and default_fmt.ext or nil,
                mime = default_fmt and default_fmt.type or nil,
                download_url = default_fmt and default_fmt.href or nil,
                filename = default_fmt and (title .. "." .. default_fmt.ext) or title,
                updated = kbxml.text(kbxml.child(entry, "updated") or {}) ~= "" and kbxml.text(kbxml.child(entry, "updated")) or nil,
            }
            if collection_href or not (collection and collection ~= "") then
                book.series_key = kbgopds.seriesKeyForEntry(book)
            end
            feed.entries[#feed.entries + 1] = book
        elseif subsection_href then
            local xml_id = id ~= "" and id or nil
            local nav = {
                kind = "nav",
                id = id ~= "" and id or subsection_href,
                xml_id = xml_id,
                key = id ~= "" and id or subsection_href,
                text = title,
                title = title,
                href = subsection_href,
                summary = summary ~= "" and summary or nil,
                cover = cover_href,
                updated = kbxml.text(kbxml.child(entry, "updated") or {}) ~= "" and kbxml.text(kbxml.child(entry, "updated")) or nil,
            }
            nav.series_key = kbgopds.seriesKeyForEntry(nav)
            feed.entries[#feed.entries + 1] = nav
        end
    end
    return feed
end

function kbgopds.fetchFeed(url_str)
    if not url_str or url_str == "" then
        return nil, _("未配置 OPDS 根 URL")
    end
    local body, headers_or_err, code = kbgopds.httpGet(url_str)
    if not body then return nil, headers_or_err end
    if not kbgopds.isAtomContentType(headers_or_err) then
        local ct = contentTypeOf(headers_or_err)
        logger.warn("KavitaBooks: generic OPDS bad content-type", ct)
        return nil, _("响应不是有效的 OPDS feed（Content-Type 不是 application/atom+xml）")
    end
    local ok, doc = pcall(kbxml.parse, body)
    if not ok or type(doc) ~= "table" or doc.name ~= "feed" then
        logger.warn("KavitaBooks: generic OPDS parse error", ok and type(doc) or doc)
        return nil, _("解析 OPDS feed 失败")
    end
    return normalizeFeed(doc, url_str)
end

-- OpenSearch 模板（根 feed 有 search link 时使用；失败返回 nil，UI 隐藏搜索）
function kbgopds.fetchSearchTemplate(feed)
    if type(feed) ~= "table" or not feed.search or not feed.search.href then return nil end
    local body, headers = kbgopds.httpGet(feed.search.href, {
        max_bytes = MAX_SEARCH_BYTES,
        accept = "application/opensearchdescription+xml, application/xml, text/xml;q=0.9, */*;q=0.5",
    })
    if not body then return nil end
    local ct = contentTypeOf(headers)
    if not (ct:find("opensearchdescription", 1, true) or ct:find("xml", 1, true)) then
        logger.warn("KavitaBooks: generic OPDS bad search template content-type", ct)
        return nil
    end
    local ok, doc = pcall(kbxml.parse, body)
    if not ok or type(doc) ~= "table" then return nil end
    if doc.name ~= "opensearchdescription" then return nil end
    local template
    for _, u in ipairs(kbxml.children(doc, "url")) do
        local typ = tostring(kbxml.attr(u, "type") or ""):lower()
        local tmpl = kbxml.attr(u, "template")
        if tmpl and tmpl ~= "" then
            if not template or typ:find("atom+xml", 1, true) then
                template = tmpl
            end
        end
    end
    return template
end

local function percentEncode(s)
    s = tostring(s or "")
    return (s:gsub("([^%w%-_%.~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

function kbgopds.searchUrl(template, query)
    if type(template) ~= "string" or template == "" then return nil end
    local q = percentEncode(query or "")
    local out = template:gsub("{searchTerms}", function() return q end)
    return kbgopds.absolute(out, kbgopds.getRootUrl())
end

-- 根 feed 无最近添加导航项时的动态发现：回退到 <root>/recent（失败静默返回 nil）
function kbgopds.recentFallbackUrl()
    local root = kbgopds.getRootUrl()
    if not root or root == "" then return nil end
    if root:find("?", 1, true) or root:find("#", 1, true) then return nil end
    return root:gsub("/+$", "") .. "/recent"
end

function kbgopds.displayNameForEntry(entry)
    if type(entry) ~= "table" then return _("未命名") end
    if entry.text and entry.text ~= "" then return entry.text end
    return entry.title or _("未命名")
end

kbgopds.UNKNOWN_AUTHOR = UNKNOWN_AUTHOR

return kbgopds