--[[--
Kavita OPDS 访问层：HTTP 抓取 + feed 归一化（库 / 系列 / 卷册）
Kavita 的 OPDS 字段是动态 XML（部分元素单值/数组不定），这里统一成简单结构供 UI 使用。
--]]--

local logger = require("logger")
local _ = require("kbi18n")._
local socketutil = require("socketutil")
local util = require("util")

local KBClient = require("kbclient")
local KBCookieJar = require("kbcookie")
local KBParser = require("kbparser")
local kbsettings = require("kbsettings")

local kbopds = {}

local MAX_FEED_BYTES = 16 * 1024 * 1024

local client
local function getClient()
    if not client then
        client = KBClient:new{
            cookie_jar = KBCookieJar:new(),
        }
    end
    return client
end

function kbopds.resetClient()
    client = nil
end

-- 把 OPDS 里的相对 href 补成完整 URL
function kbopds.absolute(href)
    if not href or href == "" then return nil end
    if href:match("^https?://") then return href end
    local server = kbsettings.getServer()
    if href:sub(1, 1) ~= "/" then href = "/" .. href end
    return server .. href
end

-- 同步 GET 底层：成功返回 body 字符串与响应头（供需要校验 Content-Type 的调用方使用），失败返回 nil, err_text
local function fetch_raw(url_str)
    if not url_str or url_str == "" then
        return nil, _("地址为空")
    end
    local chunks = {}
    local total = 0
    local too_large = false
    local sink = function(chunk)
        if not chunk then return 1 end
        total = total + #chunk
        if total > MAX_FEED_BYTES then
            too_large = true
            return nil, "response too large"
        end
        chunks[#chunks + 1] = chunk
        return 1
    end
    local block_timeout, total_timeout = socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
    local ok, code, headers, status = pcall(getClient().request, getClient(), {
        url = url_str,
        method = "GET",
        headers = { ["Accept-Encoding"] = "identity" },
        sink = sink,
    })
    socketutil:reset_timeout()
    if not ok then
        logger.warn("KavitaBooks: fetch pcall error:", code)
        return nil, tostring(code)
    end
    if too_large then
        logger.warn("KavitaBooks: feed response too large", total)
        return nil, _("服务器响应过大")
    end
    if code == 200 then
        return table.concat(chunks), headers or {}
    end
    local msg = KBClient.describe_error(code, block_timeout, total_timeout)
        or (code and ("HTTP " .. tostring(code)))
        or status
        or _("网络不可用")
    if status and code and type(code) == "number" then
        msg = msg .. " " .. tostring(status)
    end
    logger.warn("KavitaBooks: fetch failed", code, status)
    return nil, msg
end

-- 同步 GET，成功返回 body 字符串，失败返回 nil, err_text（保持既有两返回值契约）
function kbopds.fetch(url_str)
    local body, err = fetch_raw(url_str)
    if not body then return nil, err end
    return body
end

-- 抓取并解析 feed；返回 feed table 或 nil, err
function kbopds.fetchFeed(url_str)
    local body, err = kbopds.fetch(url_str)
    if not body then return nil, err end
    local ok, feed = pcall(function() return KBParser:parse(body) end)
    if not ok or type(feed) ~= "table" then
        logger.warn("KavitaBooks: feed parse error", feed)
        return nil, _("解析服务器响应失败")
    end
    return feed
end

------------------------------------------------------------------------
-- 归一化工具
------------------------------------------------------------------------

-- parser 对重复元素给数组、单元素给 table；统一成列表
function kbopds.as_list(v)
    if v == nil then return {} end
    if type(v) ~= "table" then return { v } end
    if v[1] ~= nil then return v end
    -- 空 table 或单个带属性元素
    return { v }
end

local function find_link(entry, rels)
    for _, l in ipairs(kbopds.as_list(entry.link)) do
        local rel = l.rel
        if rel and rels[rel] then
            return l
        end
    end
end

local IMAGE_RELS = {
    ["http://opds-spec.org/image/thumbnail"] = true,
    ["http://opds-spec.org/image"] = true,
}

local function get_cover(entry)
    -- 缩略图优先
    for _, l in ipairs(kbopds.as_list(entry.link)) do
        if l.rel == "http://opds-spec.org/image/thumbnail" and l.href then
            return kbopds.absolute(l.href)
        end
    end
    for _, l in ipairs(kbopds.as_list(entry.link)) do
        if l.rel == "http://opds-spec.org/image" and l.href then
            return kbopds.absolute(l.href)
        end
    end
end

local function get_subsection(entry)
    local l = find_link(entry, { subsection = true })
    if l and l.href then return kbopds.absolute(l.href) end
end

local ACQ_REL_PREFIX = "http://opds-spec.org/acquisition"
local function get_acquisition(entry)
    for _, l in ipairs(kbopds.as_list(entry.link)) do
        if l.rel and l.rel:sub(1, #ACQ_REL_PREFIX) == ACQ_REL_PREFIX and l.href then
            return l
        end
    end
end

-- 进度符号：Kavita 在卷册标题前加字符表示阅读状态
local MARK_STATES = {
    ["⭘"] = "unread",
    ["○"] = "unread",
    ["◔"] = "reading",
    ["◑"] = "reading",
    ["◕"] = "reading",
    ["◐"] = "reading",
    ["⬤"] = "done",
    ["●"] = "done",
    ["✓"] = "done",
}

-- 拆出「继续阅读：」前缀、进度符号与干净标题
-- 返回 clean_title, progress_state, is_continue
function kbopds.strip_progress(raw)
    local s = raw or ""
    local is_continue = false
    local function strip_colon()
        if s:sub(1, 1) == ":" then
            s = s:sub(2)
        elseif s:sub(1, #"：") == "：" then
            s = s:sub(1 + #"：")
        end
    end
    s = s:gsub("^%s+", "")
    -- 去掉「继续阅读：」/「Continue Reading:」前缀（中文冒号是多字节，不能放进 [...] 字符集）
    if s:sub(1, #"继续阅读") == "继续阅读" then
        is_continue = true
        s = s:sub(1 + #"继续阅读")
        strip_colon()
    elseif s:sub(1, #"Continue Reading") == "Continue Reading" then
        is_continue = true
        s = s:sub(1 + #"Continue Reading")
        strip_colon()
    elseif s:sub(1, #"Continue reading") == "Continue reading" then
        is_continue = true
        s = s:sub(1 + #"Continue reading")
        strip_colon()
    end
    s = s:gsub("^%s+", "")
    local progress = nil
    while true do
        local matched = false
        for ch, state in pairs(MARK_STATES) do
            if s:sub(1, #ch) == ch then
                progress = state
                s = s:sub(#ch + 1)
                matched = true
                break
            end
        end
        if not matched then break end
    end
    s = s:gsub("^%s+", "")
    return s, progress, is_continue
end

local function clean_text(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function get_author(entry)
    local a = kbopds.as_list(entry.author)[1]
    if a and a.name then return clean_text(a.name) end
end

local function get_labels(entry)
    local labels = {}
    for _, c in ipairs(kbopds.as_list(entry.category)) do
        if c.label and c.label ~= "" then
            table.insert(labels, c.label)
        end
    end
    return labels
end

-- 解析 library feed 的 summary: "Format: Epub     Summary: xxx"
function kbopds.parse_summary(summary)
    if type(summary) ~= "string" then return nil, "" end
    local fmt, desc = summary:match("^Format:%s*([^%s]+)%s+Summary:%s*(.*)$")
    if fmt then return fmt, desc end
    if summary:match("^Format:%s*[^%s]+%s*$") then
        return summary:match("^Format:%s*([^%s]+)"), ""
    end
    return nil, summary
end

-- 从 Kavita OPDS 条目提取稳定数字系列 ID（用于本地目录隔离）
local function extract_kavita_series_key(id, href)
    if type(href) == "string" then
        local k = href:match("/series/(%d+)") or href:match("[?&]seriesId=(%d+)") or href:match("/(%d+)/?$")
        if k then return k end
    end
    if type(id) == "number" then return tostring(id) end
    if type(id) == "string" then
        if id:match("^%d+$") then return id end
        local k = id:match("/series/(%d+)") or id:match("/(%d+)$") or id:match("(%d+)$")
        if k then return k end
    end
    return nil
end

local function normalize_entry(entry, kind)
    local item = {
        kind = kind,
        id = entry.id and tostring(entry.id),
        cover = get_cover(entry),
        href = get_subsection(entry),
        updated = type(entry.updated) == "string" and clean_text(entry.updated) or nil,
    }
    local raw_title = type(entry.title) == "string" and entry.title or ""
    if kind == "library" then
        item.text = clean_text(raw_title)
        item.raw_title = item.text
    elseif kind == "series" then
        item.text = clean_text(raw_title)
        item.raw_title = item.text
        item.series_key = extract_kavita_series_key(item.id, item.href)
        item.author = get_author(entry)
        item.labels = get_labels(entry)
        local _, desc = kbopds.parse_summary(entry.summary)
        item.summary = desc ~= "" and desc or nil
    elseif kind == "book" then
        local clean, progress, is_continue = kbopds.strip_progress(raw_title)
        item.text = clean ~= "" and clean or clean_text(raw_title)
        item.raw_title = raw_title
        item.progress = progress
        item.is_continue = is_continue
        item.format = entry.format and tostring(entry.format) or nil
        item.size = entry.extent and tostring(entry.extent) or nil
        item.mime = type(entry.content) == "string" and entry.content or nil
        local acq = get_acquisition(entry)
        if acq then
            item.download_url = kbopds.absolute(acq.href)
            item.mime = acq.type or item.mime
            -- 文件名优先从 href 末段取（luxl 解析属性值时会吞掉开头的一个 %，不能依赖 title 属性）
            local tail = acq.href and acq.href:match("([^/]+)$")
            if tail and tail ~= "" then
                item.filename = util.urlDecode(tail) or tail
            elseif acq.title and acq.title ~= "" then
                item.filename = util.urlDecode(acq.title) or acq.title
            end
            local pages = acq["p5:count"]
            if pages then item.pages = tonumber(pages) end
        end
        if not item.format and item.mime then
            item.format = kbopds.format_from_mime(item.mime)
        end
        -- summary 形如 "File Type: epub+zip - 1.59 MB"
        if not item.size and type(entry.summary) == "string" then
            item.size = entry.summary:match("^File Type:.-%-%s*([%d%.]+%s*%a+)$")
        end
    end
    return item
end

function kbopds.format_from_mime(mime)
    if not mime then return nil end
    mime = tostring(mime):lower()
    if mime:find("epub", 1, true) then return "Epub" end
    if mime:find("pdf", 1, true) then return "Pdf" end
    if mime:find("cbz", 1, true) or mime:find("comic", 1, true) then return "CBZ" end
    return nil
end

-- 解析 feed → items, meta
-- kind: "library" | "series" | "book"
function kbopds.parse_feed(feed, kind)
    -- parser 返回的根表把 <feed> 放在 .feed 下（同时带 version/encoding）
    feed = feed.feed or feed
    local items = {}
    for _, entry in ipairs(kbopds.as_list(feed.entry)) do
        local ok, item = pcall(normalize_entry, entry, kind)
        if ok and item then
            table.insert(items, item)
        else
            -- 不打印 item 内容：OPDS 条目里的链接可能带 API Key
            logger.warn("KavitaBooks: skip bad entry")
        end
    end
    -- 卷册列表去重：Kavita 会把「继续阅读」的章节额外列一条，与普通条目指向同一文件
    if kind == "book" then
        local seen = {}
        local deduped = {}
        for _, it in ipairs(items) do
            local key = it.download_url or it.id
            local prev_idx = key and seen[key]
            if prev_idx then
                local prev = deduped[prev_idx]
                if it.is_continue and not prev.is_continue then
                    if not it.progress then it.progress = prev.progress end
                    deduped[prev_idx] = it
                else
                    if not prev.progress and it.progress then prev.progress = it.progress end
                    if it.is_continue then prev.is_continue = true end
                end
            else
                table.insert(deduped, it)
                if key then seen[key] = #deduped end
            end
        end
        items = deduped
    end
    local meta = {
        title = type(feed.title) == "string" and clean_text(feed.title) or nil,
        total = tonumber(feed.totalResults),
        perpage = tonumber(feed.itemsPerPage) or 20,
    }
    meta.title = meta.title and meta.title:gsub("%s*%-%s*Storyline$", "") or nil
    return items, meta
end

------------------------------------------------------------------------
-- B-05：Kavita 搜索（GET {opdsBase}/series?query=<urlencoded>）
-- 与 Android 端 OpdsClient.search() 同一契约；复用现有 OPDS 解析（local-name / 条目 id / href）。
-- 结果只在内存中交给页面展示：不落盘、不缓存；日志只打 sanitizeUrl（不含 API Key）。
------------------------------------------------------------------------

local SEARCH_FEED_CONTENT_TYPES = {
    ["application/atom+xml"] = true,
    ["application/xml"] = true,
    ["text/xml"] = true,
}

local function search_content_type(headers)
    if type(headers) ~= "table" then return "" end
    local v = headers["content-type"] or headers["Content-Type"]
    if type(v) ~= "string" then
        for k, val in pairs(headers) do
            if type(k) == "string" and k:lower() == "content-type" then
                v = val
                break
            end
        end
    end
    if type(v) ~= "string" then return "" end
    return (v:gsub("^%s+", ""):gsub("%s+$", ""):lower())
end

local function is_search_feed_content_type(headers)
    local ct = search_content_type(headers)
    local main = ct:match("^([^;]+)")
    if not main then return false end
    main = main:gsub("^%s+", ""):gsub("%s+$", "")
    return SEARCH_FEED_CONTENT_TYPES[main] == true
end

-- 构造搜索 URL：query 全量 RFC3986 百分号编码（空格→%20，& / # / 中文等均编码）
function kbopds.search_url(query)
    local base = kbsettings.getOpdsBase()
    if not base or base == "" then return nil end
    return base .. "/series?query=" .. util.urlEncode(tostring(query or ""))
end

-- 搜索系列：返回 series 列表, meta；失败返回 nil, err（不弹窗，由页面给出反馈）
function kbopds.search_series(query)
    local q = tostring(query or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if q == "" then
        return nil, _("请输入搜索关键词")
    end
    local url = kbopds.search_url(q)
    if not url then
        return nil, _("请先在设置中填写 Kavita 服务器地址和 API Key")
    end
    logger.dbg("KavitaBooks: Kavita search", KBClient.sanitizeUrl(url))
    local body, headers_or_err = fetch_raw(url)
    if not body then
        return nil, headers_or_err
    end
    if not is_search_feed_content_type(headers_or_err) then
        logger.warn("KavitaBooks: Kavita search bad content-type", search_content_type(headers_or_err))
        return nil, _("响应不是有效的 OPDS feed（Content-Type 需为 application/atom+xml、application/xml 或 text/xml）")
    end
    local ok, feed = pcall(function() return KBParser:parse(body) end)
    if not ok or type(feed) ~= "table" or type(feed.feed) ~= "table" then
        logger.warn("KavitaBooks: Kavita search parse error")
        return nil, _("解析服务器响应失败")
    end
    local items, meta = kbopds.parse_feed(feed, "series")
    local out = {}
    for _, it in ipairs(items) do
        if it.href or it.id then
            out[#out + 1] = it
        end
    end
    logger.dbg("KavitaBooks: Kavita search results", #out)
    return out, meta
end

------------------------------------------------------------------------
-- 常用地址
------------------------------------------------------------------------

function kbopds.libraries_url()
    local base = kbsettings.getOpdsBase()
    if not base then return nil end
    return base .. "/libraries"
end

function kbopds.ondeck_url(page)
    local base = kbsettings.getOpdsBase()
    if not base then return nil end
    return string.format("%s/on-deck?pageNumber=%d", base, page or 1)
end

function kbopds.recently_added_url(page)
    local base = kbsettings.getOpdsBase()
    if not base then return nil end
    return string.format("%s/recently-added?pageNumber=%d", base, page or 1)
end

function kbopds.series_url(series_id)
    local base = kbsettings.getOpdsBase()
    if not base then return nil end
    return string.format("%s/series/%s", base, tostring(series_id))
end

return kbopds