--[[--
WebDAV 书源适配器（FR-19 / 阶段 3）
- 从用户配置的 WebDAV 根 URL + 可选 Basic 出发：PROPFIND Depth: 1 列目录、GET 下载、PUT/MKCOL 写进度文件
- 只对与根 URL 同源的请求附带 Authorization；跨源重定向不转发敏感头（由 KBClient 保护）
- multistatus 用 kbxml DOM 按 local-name 解析，仅取 status 200 的 propstat
- 不调用 kbapi / Kavita REST；不依赖任何后端品牌路径
--]]--

local logger = require("logger")
local _ = require("kbi18n")._
local socketutil = require("socketutil")
local url = require("socket.url")
local ltn12 = require("ltn12")
local mime = require("mime")

local KBClient = require("kbclient")
local KBCookieJar = require("kbcookie")
local kbxml = require("kbxml")
local kbsettings = require("kbsettings")

local kbwebdav = {}

local MAX_XML_BYTES = 4 * 1024 * 1024
local DEFAULT_MAX_BYTES = 16 * 1024 * 1024
local UNSUPPORTED_JUNK_DIRS = {
    ["@eadir"] = true,
    ["__macosx"] = true,
    ["#recycle"] = true,
    ["@recycle"] = true,
    ["#snapshot"] = true,
    ["@__thumb"] = true,
    ["lost+found"] = true,
    ["kavita-books-sync"] = true,
}
local UNSUPPORTED_JUNK_FILES = {
    ["thumbs.db"] = true,
    ["desktop.ini"] = true,
}
local EBOOK_EXTS = { epub = true, pdf = true, cbz = true }

local client
local function getClient()
    if not client then
        client = KBClient:new{ cookie_jar = KBCookieJar:new() }
    end
    return client
end

function kbwebdav.resetClient()
    client = nil
end

-- FR-26：两套根配置 profile。
--   "books" ：书源 WebDAV（默认，既有书源浏览/下载/进度文件行为 100% 不变）
--   "cloud" ：本地导入云同步根（独立配置，可复用 WebDAV 书源；由 kbsettings.effectiveCloudSyncConfig 解析）
local PROFILE_BOOKS = "books"
local PROFILE_CLOUD = "cloud"

local function optsProfile(opts)
    if type(opts) == "table" and opts.profile == PROFILE_CLOUD then return PROFILE_CLOUD end
    return PROFILE_BOOKS
end

local function rootFor(profile)
    if profile == PROFILE_CLOUD then
        return kbsettings.effectiveCloudSyncConfig().url
    end
    return kbsettings.getWebdavUrl()
end

local function credsFor(profile)
    if profile == PROFILE_CLOUD then
        local cfg = kbsettings.effectiveCloudSyncConfig()
        return cfg.username or "", cfg.password or ""
    end
    return kbsettings.getWebdavUsername() or "", kbsettings.getWebdavPassword() or ""
end

function kbwebdav.getRootUrl(profile)
    local u = rootFor(profile == PROFILE_CLOUD and PROFILE_CLOUD or PROFILE_BOOKS)
    if not u or u == "" then return nil end
    return u
end

-- 暴露 profile 常量与解析函数（测试 / 其它模块引用）
kbwebdav.PROFILE_BOOKS = PROFILE_BOOKS
kbwebdav.PROFILE_CLOUD = PROFILE_CLOUD
kbwebdav.profileOf = optsProfile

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

function kbwebdav.sameOrigin(a_url, b_url)
    if type(a_url) ~= "string" or type(b_url) ~= "string" then return false end
    local a, b = url.parse(a_url), url.parse(b_url)
    if not a or not b then return false end
    local sa, sb = schemeOf(a), schemeOf(b)
    if (sa ~= "http" and sa ~= "https") or sa ~= sb then return false end
    if hostOf(a) == "" or hostOf(a) ~= hostOf(b) then return false end
    return portOf(a) == portOf(b)
end

-- 仅同源附带 Basic；空用户名或空密码组合时按配置决定：空用户名不带 Authorization
-- opts.profile："books"（默认书源）/ "cloud"（云同步根）；凭据与同源判定按所选 profile 的根 URL。
function kbwebdav.authHeaders(target_url, opts)
    local profile = optsProfile(opts)
    local root = rootFor(profile)
    if not root or not kbwebdav.sameOrigin(target_url, root) then return {} end
    local user, password = credsFor(profile)
    if user == "" then return {} end
    local token = mime.b64(user .. ":" .. password)
    return { Authorization = "Basic " .. token }
end

function kbwebdav.headerValue(headers, name)
    if type(headers) ~= "table" or type(name) ~= "string" then return nil end
    local want = name:lower()
    for k, v in pairs(headers) do
        if tostring(k):lower() == want then return v end
    end
    return nil
end

kbwebdav.responseHeader = kbwebdav.headerValue

function kbwebdav.percentEncodeSegment(s)
    s = tostring(s or "")
    return (s:gsub("([^%w%-%._~])", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

function kbwebdav.percentDecode(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end

-- 取根 URL 的 origin + 路径（不带末尾 /）；query/fragment 忽略
local function splitRoot(root)
    local parsed = url.parse(root)
    if not parsed or not parsed.scheme or not parsed.host then return nil end
    local scheme = parsed.scheme:lower()
    local host = parsed.host
    local port = parsed.port and (":" .. tostring(parsed.port)) or ""
    local path = parsed.path or ""
    if path == "" then path = "/" end
    path = path:gsub("/+$", "")
    if path == "" then path = "" end
    local origin = scheme .. "://" .. host .. port
    return origin, path
end

-- 根据相对根目录的路径（解码后的 a/b/c.ext）构造 URL（逐段 URL 编码）
function kbwebdav.urlForPath(relpath, is_dir, opts)
    local profile = optsProfile(opts)
    local root = rootFor(profile)
    if not root then return nil end
    local origin, root_path = splitRoot(root)
    if not origin then return nil end
    relpath = tostring(relpath or ""):gsub("^/+", ""):gsub("/+$", "")
    local base = origin .. root_path
    if relpath == "" then
        if is_dir then return (root_path == "" and (origin .. "/") or (base .. "/")) end
        return base
    end
    local parts = {}
    for seg in relpath:gmatch("[^/]+") do
        parts[#parts + 1] = kbwebdav.percentEncodeSegment(seg)
    end
    local target = base .. "/" .. table.concat(parts, "/")
    if is_dir then target = target .. "/" end
    return target
end

function kbwebdav.fileUrl(relpath, opts)
    return kbwebdav.urlForPath(relpath, false, opts)
end

-- 把服务端 href 归一化成相对于所选 profile 根的相对路径；不合法/越界返回 nil
function kbwebdav.relativePathFromHref(href, base_url, opts)
    local profile = optsProfile(opts)
    if type(href) ~= "string" or href == "" then return nil end
    local base = base_url or rootFor(profile)
    local abs = url.absolute(base, href)
    if not abs then return nil end
    local target = url.parse(abs)
    if not target then return nil end
    local root = rootFor(profile)
    local root_parsed = url.parse(root)
    if not root_parsed then return nil end
    if not kbwebdav.sameOrigin(abs, root) then return nil end
    local root_path = kbwebdav.percentDecode(root_parsed.path or ""):gsub("/+$", "")
    local path = kbwebdav.percentDecode(target.path or "")
    path = path:gsub("/+$", "")
    local rel
    if root_path == "" or root_path == "/" then
        rel = path:gsub("^/+", "")
    else
        if path == root_path then
            rel = ""
        elseif path:sub(1, #root_path + 1) == root_path .. "/" then
            rel = path:sub(#root_path + 2)
        else
            return nil
        end
    end
    rel = rel:gsub("^/+", ""):gsub("/+$", "")
    if rel == "" then return "" end
    local parts = {}
    for seg in rel:gmatch("[^/]+") do
        if seg == "." or seg == ".." then return nil end
        parts[#parts + 1] = seg
    end
    if #parts == 0 then return nil end
    return table.concat(parts, "/")
end

local MONTHS = {
    Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6,
    Jul = 7, Aug = 8, Sep = 9, Oct = 10, Nov = 11, Dec = 12,
}

-- UTC civil date -> Unix 秒（不依赖本地时区/DST）
local function utc_to_unix(y, m, d, hh, mm, ss)
    y = tonumber(y); m = tonumber(m); d = tonumber(d)
    hh = tonumber(hh) or 0; mm = tonumber(mm) or 0; ss = tonumber(ss) or 0
    if not (y and m and d) or m < 1 or m > 12 or d < 1 or d > 31 then return nil end
    local yy = y
    if m <= 2 then yy = yy - 1 end
    local era = math.floor(yy / 400)
    local yoe = yy - era * 400
    local mp = m + (m > 2 and -3 or 9)
    local doy = math.floor((153 * mp + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    local days = era * 146097 + doe - 719468
    return days * 86400 + hh * 3600 + mm * 60 + ss
end

-- 解析 getlastmodified（RFC 1123 / 兼容 ISO 8601）；解析失败返回 nil，不报错
function kbwebdav.parseHttpDate(raw)
    if type(raw) ~= "string" then return nil end
    local s = raw:gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then return nil end
    local d, mon, y, h, mi, sec = s:match("^%a+,%s+(%d+)%s+(%a+)%s+(%d+)%s+(%d+):(%d+):(%d+)%s+GMT$")
    if not d then
        -- 兼容 RFC 850 / asctime 常见变体不强制；仅处理 ISO 8601
        local y2, mo2, d2, h2, mi2, s2 = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt ](%d%d):(%d%d):(%d%d)")
        if y2 then
            return utc_to_unix(tonumber(y2), tonumber(mo2), tonumber(d2), tonumber(h2), tonumber(mi2), tonumber(s2))
        end
        return nil
    end
    local month = MONTHS[mon]
    if not month then return nil end
    return utc_to_unix(tonumber(y), month, tonumber(d), tonumber(h), tonumber(mi), tonumber(sec))
end

local function describe_error(code, status, block_timeout, total_timeout)
    if code == 401 then
        return _("WebDAV 认证失败：请检查用户名和密码（HTTP 401）")
    elseif code == 403 then
        return _("WebDAV 无权限访问：请检查账号权限（HTTP 403）")
    elseif code == 404 then
        return _("WebDAV 路径不存在（HTTP 404）")
    end
    local msg = KBClient.describe_error(code, block_timeout, total_timeout)
        or (type(code) == "number" and ("HTTP " .. tostring(code)))
        or status
        or _("网络不可用")
    if status and code and type(code) == "number" then
        msg = msg .. " " .. tostring(status)
    end
    return msg
end

-- 底层请求：返回 body, headers, code, err, status
-- opts: method, url, headers, body, max_bytes, timeout block/total
local function perform(opts)
    local target_url = opts.url
    if not target_url or target_url == "" then return nil, nil, nil, _("地址为空") end
    local max_bytes = opts.max_bytes or DEFAULT_MAX_BYTES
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
    }
    for k, v in pairs(opts.headers or {}) do headers[k] = v end
    if opts.with_auth ~= false then
        for k, v in pairs(kbwebdav.authHeaders(target_url, { profile = opts.profile })) do headers[k] = v end
    end
    local body = opts.body
    local source
    if body ~= nil then
        headers["Content-Length"] = tostring(#body)
        source = ltn12.source.string(body)
    elseif opts.method == "PUT" then
        headers["Content-Length"] = "0"
        source = ltn12.source.empty()
    end
    local block_timeout, total_timeout = socketutil:set_timeout(opts.block_timeout or 15, opts.total_timeout or 60)
    local c = getClient()
    local ok, code, resp_headers, status = pcall(c.request, c, {
        url = target_url,
        method = opts.method,
        headers = headers,
        source = source,
        sink = sink,
    })
    socketutil:reset_timeout()
    if not ok then
        logger.warn("KavitaBooks: WebDAV request pcall error", opts.method, tostring(code))
        return nil, nil, nil, tostring(code)
    end
    if too_large then
        logger.warn("KavitaBooks: WebDAV response too large", opts.method, total)
        return nil, nil, code, _("服务器响应过大")
    end
    if code == 200 or code == 201 or code == 204 or code == 207 then
        return table.concat(chunks), resp_headers or {}, code, nil, status
    end
    if code == 404 or code == 405 or code == 412 or code == 409 then
        return nil, resp_headers or {}, code, nil, status
    end
    local err = describe_error(code, status, block_timeout, total_timeout)
    logger.warn("KavitaBooks: WebDAV request failed", opts.method, code, status)
    return nil, resp_headers or {}, code, err, status
end

kbwebdav.perform = perform

local PROPFIND_BODY = [[<?xml version="1.0" encoding="utf-8"?>
<d:propfind xmlns:d="DAV:"><d:prop><d:displayname/><d:resourcetype/><d:getcontentlength/><d:getlastmodified/><d:getcontenttype/><d:getetag/></d:prop></d:propfind>]]

-- 解析 multistatus XML；返回 entries or nil, err
function kbwebdav.parseMultistatus(xml_text, request_url, opts)
    local profile = optsProfile(opts)
    if type(xml_text) ~= "string" or xml_text == "" then
        return nil, _("WebDAV 响应为空")
    end
    -- kbxml.parse 对截断/未闭合标签容错较强，这里先确认存在 multistatus 闭合标签，
    -- 避免把截断的 XML 误当成「空目录」。
    if not xml_text:lower():find("</[%w_%-%.%:]*multistatus%s*>") then
        return nil, _("WebDAV 返回了无效的 XML 目录响应")
    end
    local ok, root = pcall(kbxml.parse, xml_text)
    if not ok or type(root) ~= "table" then
        return nil, _("WebDAV 返回了无效的 XML 目录响应")
    end
    if root.name ~= "multistatus" then
        return nil, _("WebDAV 返回的不是 multistatus 响应")
    end
    local base = request_url or rootFor(profile)
    local out = {}
    for _, resp in ipairs(kbxml.children(root, "response")) do
        local href_node = kbxml.child(resp, "href")
        local href = href_node and kbxml.text(href_node) or ""
        if href ~= "" then
            local any200 = false
            local is_collection = false
            local size, mtime_raw, etag, content_type, displayname
            for _, propstat in ipairs(kbxml.children(resp, "propstat")) do
                local status_node = kbxml.child(propstat, "status")
                local status_text = status_node and kbxml.text(status_node) or ""
                -- 只取 status 200 的 propstat；有的服务端省略 status 时按无效跳过
                if status_text:match("^HTTP/%d+%.%d%s+200") or status_text:match("^HTTP/%d+%.%d%s+200") then
                    local prop = kbxml.child(propstat, "prop")
                    if prop then
                        any200 = true
                        local rt = kbxml.child(prop, "resourcetype")
                        if rt and #kbxml.children(rt, "collection") > 0 then
                            is_collection = true
                        end
                        local cl = kbxml.child(prop, "getcontentlength")
                        if cl then
                            local n = tonumber(kbxml.text(cl))
                            if n and n >= 0 then size = n end
                        end
                        local lm = kbxml.child(prop, "getlastmodified")
                        if lm then
                            local t = kbxml.text(lm)
                            if t ~= "" then mtime_raw = t end
                        end
                        local et = kbxml.child(prop, "getetag")
                        if et then
                            local t = kbxml.text(et)
                            if t ~= "" then etag = kbxml.text(et) end
                        end
                        local ct = kbxml.child(prop, "getcontenttype")
                        if ct then
                            local t = kbxml.text(ct)
                            if t ~= "" then content_type = t end
                        end
                        local dn = kbxml.child(prop, "displayname")
                        if dn then
                            local t = kbxml.text(dn)
                            if t ~= "" then displayname = t end
                        end
                    end
                end
            end
            if any200 then
                local relpath = kbwebdav.relativePathFromHref(href, base, opts)
                if relpath and relpath ~= "" then
                    local name = relpath:match("([^/]+)$") or relpath
                    out[#out + 1] = {
                        relpath = relpath,
                        name = name,
                        is_dir = is_collection,
                        size = (not is_collection) and size or size,
                        mtime = kbwebdav.parseHttpDate(mtime_raw),
                        mtime_raw = mtime_raw,
                        etag = etag,
                        content_type = content_type,
                        displayname = displayname,
                        url = kbwebdav.fileUrl(relpath, opts),
                    }
                end
            end
        end
    end
    return out
end

-- PROPFIND Depth 1 列目录原始条目（不含根自身）；返回 entries, err, code
function kbwebdav.propfindPath(relpath, depth, opts)
    local profile = optsProfile(opts)
    relpath = tostring(relpath or ""):gsub("^/+", ""):gsub("/+$", "")
    local target = kbwebdav.urlForPath(relpath, true, { profile = profile })
    if not target then return nil, _("WebDAV 根 URL 未配置"), nil end
    local headers = {
        ["Depth"] = tostring(depth or 1),
        ["Content-Type"] = "application/xml; charset=utf-8",
        ["Accept"] = "application/xml, text/xml, */*;q=0.5",
    }
    local body, resp_headers, code, err = perform({
        method = "PROPFIND",
        url = target,
        headers = headers,
        body = PROPFIND_BODY,
        max_bytes = MAX_XML_BYTES,
        block_timeout = 15,
        total_timeout = 60,
        profile = profile,
    })
    if err then return nil, err, code end
    if code == 404 then return nil, describe_error(404), code end
    local ct = kbwebdav.headerValue(resp_headers, "content-type")
    if type(ct) == "string" and ct:lower():find("text/html", 1, true) then
        return nil, _("WebDAV 返回了网页而不是 XML 目录响应"), code
    end
    if code ~= 207 then
        return nil, _("WebDAV 目录请求失败（HTTP ") .. tostring(code) .. "）", code
    end
    local entries, perr = kbwebdav.parseMultistatus(body, target, { profile = profile })
    if not entries then return nil, perr, code end
    return entries, nil, code, resp_headers
end

-- PROPFIND Depth 0 取单文件 ETag（部分服务端 GET 响应不带 ETag 时兜底）
function kbwebdav.getPathEtag(relpath, opts)
    local profile = optsProfile(opts)
    local entries, err = kbwebdav.propfindPath(relpath, 0, { profile = profile })
    if not entries and err then
        -- propfindPath 对非目录 URL 会补斜杠；对文件改用 Depth 0 无尾斜杠的请求
        local target = kbwebdav.urlForPath(relpath, false, { profile = profile })
        if not target then return nil end
        local body, _, code = perform({
            method = "PROPFIND",
            url = target,
            profile = profile,
            headers = {
                ["Depth"] = "0",
                ["Content-Type"] = "application/xml; charset=utf-8",
                ["Accept"] = "application/xml, text/xml, */*;q=0.5",
            },
            body = PROPFIND_BODY,
            max_bytes = MAX_XML_BYTES,
        })
        if code ~= 207 then return nil end
        local list = kbwebdav.parseMultistatus(body, target, { profile = profile })
        if list and list[1] and list[1].etag then return list[1].etag end
        return nil
    end
    if entries and entries[1] and entries[1].etag then return entries[1].etag end
    return nil
end

function kbwebdav.isJunkName(name, is_dir)
    if type(name) ~= "string" or name == "" then return true end
    if name:sub(1, 1) == "." then return true end
    local lower = name:lower()
    if is_dir then
        if UNSUPPORTED_JUNK_DIRS[lower] then return true end
    else
        if UNSUPPORTED_JUNK_FILES[lower] then return true end
        if lower:match("^~%$") then return true end
        if lower:match("%.part$") or lower:match("%.tmp$") then return true end
    end
    return false
end

function kbwebdav.extensionOf(name)
    local ext = tostring(name or ""):match("%.([^%.]+)$")
    if not ext then return nil end
    ext = ext:lower()
    if EBOOK_EXTS[ext] then return ext end
    return nil
end

local function natural_cmp(a, b)
    a = tostring(a or ""); b = tostring(b or "")
    local ia, ib = 1, 1
    local na, nb = #a, #b
    while ia <= na and ib <= nb do
        local ca, cb = a:sub(ia, ia), b:sub(ib, ib)
        local da, db = ca:match("%d"), cb:match("%d")
        if da and db then
            local ja, jb = ia, ib
            while ja <= na and a:sub(ja, ja):match("%d") do ja = ja + 1 end
            while jb <= nb and b:sub(jb, jb):match("%d") do jb = jb + 1 end
            local sa = a:sub(ia, ja - 1):gsub("^0+", "")
            local sb = b:sub(ib, jb - 1):gsub("^0+", "")
            if sa == "" then sa = "0" end
            if sb == "" then sb = "0" end
            local lena, lenb = #sa, #sb
            if lena ~= lenb then return lena < lenb end
            if sa ~= sb then return sa < sb end
            local raw_a, raw_b = a:sub(ia, ja - 1), b:sub(ib, jb - 1)
            if #raw_a ~= #raw_b then return #raw_a < #raw_b end
            ia, ib = ja, jb
        else
            local la, lb = ca:lower(), cb:lower()
            if la ~= lb then return la < lb end
            ia = ia + 1; ib = ib + 1
        end
    end
    if (na - ia) ~= (nb - ib) then return (na - ia) < (nb - ib) end
    return a < b
end
kbwebdav.naturalCompare = natural_cmp

function kbwebdav.sortNames(list)
    table.sort(list, function(a, b)
        return natural_cmp(a.name or a.text, b.name or b.text)
    end)
    return list
end

-- 列目录并过滤为 {dirs=..., files=...}；返回 data, err, code
-- 只含非隐藏/非系统目录与受支持电子书文件；每个条目带 relpath/name/url/size/mtime
function kbwebdav.list(relpath, opts)
    local profile = optsProfile(opts)
    opts = opts or {}
    relpath = tostring(relpath or ""):gsub("^/+", ""):gsub("/+$", "")
    local entries, err, code = kbwebdav.propfindPath(relpath, 1, { profile = profile })
    if not entries then return nil, err, code end
    local dirs, files = {}, {}
    local prefix = relpath ~= "" and (relpath .. "/") or ""
    local seen = {}
    for _, e in ipairs(entries) do
        -- Depth 1 偶尔会包含自身（已由 relativePathFromHref 过滤空路径），这里再做前缀/去重保护
        local rp = e.relpath
        if rp and rp ~= "" and not seen[rp] then
            seen[rp] = true
            if rp:sub(1, #prefix) == prefix then
                local tail = rp:sub(#prefix + 1)
                if tail ~= "" and not tail:find("/", 1, true) then
                    local name = e.name
                    if not kbwebdav.isJunkName(name, e.is_dir) then
                        if e.is_dir then
                            dirs[#dirs + 1] = {
                                relpath = rp,
                                name = name,
                                text = name,
                                title = name,
                                is_dir = true,
                                url = kbwebdav.urlForPath(rp, true, { profile = profile }),
                                mtime = e.mtime,
                                mtime_raw = e.mtime_raw,
                            }
                        else
                            local ext = kbwebdav.extensionOf(name)
                            if ext then
                                local stem = name:gsub("%.[^%.]+$", "")
                                if stem == "" then stem = name end
                                files[#files + 1] = {
                                    relpath = rp,
                                    name = name,
                                    filename = name,
                                    text = stem,
                                    title = stem,
                                    ext = ext,
                                    format = ext:upper(),
                                    size = e.size,
                                    mtime = e.mtime,
                                    mtime_raw = e.mtime_raw,
                                    etag = e.etag,
                                    content_type = e.content_type,
                                    is_dir = false,
                                    url = kbwebdav.fileUrl(rp, { profile = profile }),
                                }
                            end
                        end
                    end
                end
            end
        end
    end
    -- 有的服务端只返回扁平 href 或顺序随机，这里稳定自然排序
    table.sort(dirs, function(a, b) return natural_cmp(a.name, b.name) end)
    table.sort(files, function(a, b) return natural_cmp(a.filename, b.filename) end)
    return { dir = relpath, dirs = dirs, files = files }, nil, code
end

-- 下载 book GET（以 sink 流式写文件由 kbdownload 负责；此函数为小文件/进度文件读取）
function kbwebdav.getPath(relpath, opts)
    opts = opts or {}
    local profile = optsProfile(opts)
    local target = kbwebdav.urlForPath(relpath, false, { profile = profile })
    return perform({
        method = "GET",
        url = target,
        profile = profile,
        headers = opts.headers,
        max_bytes = opts.max_bytes or DEFAULT_MAX_BYTES,
        block_timeout = opts.block_timeout or 15,
        total_timeout = opts.total_timeout or 60,
    })
end

function kbwebdav.putPath(relpath, body, extra_headers, opts)
    local profile = optsProfile(opts)
    local target = kbwebdav.urlForPath(relpath, false, { profile = profile })
    local headers = {
        ["Content-Type"] = "application/json; charset=utf-8",
    }
    for k, v in pairs(extra_headers or {}) do headers[k] = v end
    local _, resp_headers, code, err, status = perform({
        method = "PUT",
        url = target,
        profile = profile,
        headers = headers,
        body = body or "",
        max_bytes = 256 * 1024,
        block_timeout = 15,
        total_timeout = 30,
    })
    return code, resp_headers, err, status, target
end

function kbwebdav.mkcol(relpath, opts)
    local profile = optsProfile(opts)
    local dir = tostring(relpath or ""):gsub("^/+", ""):gsub("/+$", "")
    local target = kbwebdav.urlForPath(dir, true, { profile = profile })
    local _, resp_headers, code, err, status = perform({
        method = "MKCOL",
        url = target,
        profile = profile,
        headers = {},
        max_bytes = 64 * 1024,
        block_timeout = 15,
        total_timeout = 30,
    })
    if code == 201 or code == 200 or code == 204 or code == 405 then
        return true, nil, code, resp_headers
    end
    if code == 409 then
        return nil, _("WebDAV 进度目录的上级目录不存在（HTTP 409）"), code
    end
    if err then return nil, err, code end
    if code == 404 then return nil, describe_error(404), code end
    return nil, _("WebDAV 创建目录失败（HTTP ") .. tostring(code) .. "）", code
end

function kbwebdav.deletePath(relpath, opts)
    local profile = optsProfile(opts)
    local target = kbwebdav.urlForPath(relpath, false, { profile = profile })
    local _, resp_headers, code, err, status = perform({
        method = "DELETE",
        url = target,
        profile = profile,
        headers = {},
        max_bytes = 64 * 1024,
        block_timeout = 15,
        total_timeout = 30,
    })
    if code == 200 or code == 204 or code == 202 or code == 404 then
        return true, nil, code, resp_headers
    end
    if err then return nil, err, code end
    return nil, _("WebDAV 删除失败（HTTP ") .. tostring(code) .. "）", code
end

-- 创建两段固定进度目录：kavita-books-sync / progress（存在时 405 视为成功）
function kbwebdav.ensureSyncDirs()
    local ok, err, code = kbwebdav.mkcol("kavita-books-sync")
    if not ok then return nil, err, code end
    ok, err, code = kbwebdav.mkcol("kavita-books-sync/progress")
    if not ok then return nil, err, code end
    return true
end

-- 创建统计同步目录：kavita-books-sync / stats / devices（支持指定 profile）
function kbwebdav.ensureStatsDirs(opts)
    for _, dir in ipairs({ "kavita-books-sync", "kavita-books-sync/stats", "kavita-books-sync/stats/devices" }) do
        local ok, err, code = kbwebdav.mkcol(dir, opts)
        if not ok then return nil, err, code end
    end
    return true
end

return kbwebdav
