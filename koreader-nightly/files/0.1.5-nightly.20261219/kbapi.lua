--[[--
Kavita REST API 可选增强层（自动探测，失败静默回退 OPDS）
只用于列表/排序/最近阅读等“锦上添花”的数据；下载地址/卷册/封面仍走 OPDS 与图片接口。
接口（实测 Kavita 0.8.x）：
  POST /api/series/on-deck?pageNumber=1&pageSize=N          （body {}）
  POST /api/series/recently-added-v2?pageNumber=1&pageSize=N （body {}）
  POST /api/series/all-v2?pageNumber=1&pageSize=N           （body {sortOptions={sortField=1,isAscending=bool}}）
分页信息在响应头 Pagination（JSON 字符串）。
--]]--

local JSON = require("json")
local _ = require("kbi18n")._
local ltn12 = require("ltn12")
local logger = require("logger")
local socketutil = require("socketutil")

local KBClient = require("kbclient")
local KBCookieJar = require("kbcookie")
local kbopds = require("kbopds")
local kbsettings = require("kbsettings")

local kbapi = {}

local MAX_JSON_BYTES = 8 * 1024 * 1024

local client
local function getClient()
    if not client then
        client = KBClient:new{ cookie_jar = KBCookieJar:new() }
    end
    return client
end

function kbapi.resetClient()
    client = nil
    kbapi._probed = nil
    kbapi._probe_err = nil
end

-- 底层 JSON 请求。成功返回 data；失败返回 nil, err。
-- 注意：apiKey 只放请求头（kbcover 请求图片时也用 x-api-key），不写日志、不拼 URL。
local function request(method, path, body)
    local server = kbsettings.getServer()
    local key = kbsettings.getApiKey()
    if not key or key == "" then
        return nil, _("未配置 API Key")
    end
    local headers = {
        ["Accept"] = "application/json",
        ["Accept-Encoding"] = "identity",
        ["x-api-key"] = key,
    }
    local chunks = {}
    local total = 0
    local too_large = false
    local sink = function(chunk)
        if not chunk then return 1 end
        total = total + #chunk
        if total > MAX_JSON_BYTES then
            too_large = true
            return nil, "response too large"
        end
        chunks[#chunks + 1] = chunk
        return 1
    end
    local req = {
        url = server .. path,
        method = method,
        headers = headers,
        sink = sink,
    }
    if body ~= nil then
        headers["Content-Type"] = "application/json"
        req.source = ltn12.source.string(JSON.encode(body))
    end
    local block_timeout, total_timeout = socketutil:set_timeout(
        socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
    local ok, code, resp_headers, status = pcall(getClient().request, getClient(), req)
    socketutil:reset_timeout()
    if not ok then
        logger.warn("KavitaBooks: api request pcall error", method, path, tostring(code))
        return nil, tostring(code)
    end
    if too_large then
        logger.warn("KavitaBooks: api response too large", path, total)
        return nil, _("服务器响应过大")
    end
    if code ~= 200 then
        local msg = KBClient.describe_error(code, block_timeout, total_timeout)
            or (type(code) == "number" and ("HTTP " .. tostring(code)))
            or tostring(status or code)
        if type(code) == "number" and status then
            msg = "HTTP " .. tostring(code) .. " " .. tostring(status)
        end
        logger.info("KavitaBooks: api request failed", method, path, code)
        return nil, msg, resp_headers
    end
    local text = table.concat(chunks)
    local dok, data = pcall(JSON.decode, text)
    if not dok or type(data) ~= "table" then
        logger.warn("KavitaBooks: api json decode failed", path)
        return nil, _("JSON 解析失败"), resp_headers
    end
    return data, nil, resp_headers
end

local function parse_total(resp_headers, fallback)
    local ph = resp_headers and (resp_headers["pagination"] or resp_headers["Pagination"])
    if type(ph) == "string" and ph ~= "" then
        local ok, t = pcall(JSON.decode, ph)
        if ok and type(t) == "table" and tonumber(t.totalItems) then
            return tonumber(t.totalItems)
        end
    end
    return fallback
end

-- 是否开启 API 增强（用户可在设置里关闭；仅 Kavita 书源启用 REST 探测）
function kbapi.enabled()
    if kbsettings.getBookSourceType and kbsettings.getBookSourceType() ~= "kavita" then
        return false
    end
    if kbsettings.getApiEnhanced and not kbsettings.getApiEnhanced() then
        return false
    end
    return true
end

-- 自动探测：同一次启动内只探测一次（除非 force）
function kbapi.probe(force)
    if not kbapi.enabled() then
        kbapi._probed = false
        kbapi._probe_err = "disabled"
        return false, "disabled"
    end
    if force or kbapi._probed == nil then
        local data, err = request("POST", "/api/series/on-deck?pageNumber=1&pageSize=1", {})
        kbapi._probed = (data ~= nil)
        kbapi._probe_err = err
        logger.info("KavitaBooks: api probe", kbapi._probed and "available" or "unavailable",
            err and tostring(err) or "")
    end
    return kbapi._probed, kbapi._probe_err
end

function kbapi.mode_name()
    if kbapi.probe() then return "Kavita API" end
    return "OPDS"
end

-- 设置页状态：state = disabled / available / unavailable；err 为不含敏感信息的错误文案
function kbapi.status_info(force)
    if kbapi.enabled and not kbapi.enabled() then
        return { state = "disabled" }
    end
    local ok, err = kbapi.probe(force)
    if ok then
        return { state = "available" }
    end
    return { state = "unavailable", err = err and tostring(err) or "" }
end

-- 判断当前这次调用是否应该走 REST（探测失败返回 false，调用方自行回退 OPDS）
function kbapi.ready()
    return kbapi.probe() and true or false
end

-- 封面地址不带 apiKey：kbcover 下载时通过 x-api-key 请求头鉴权（缓存文件名也不含 key）
-- id 必须为数值，非数值拒绝拼进 URL 路径，避免异常服务端返回的字符串注入路径段
local function series_cover_url(id)
    local num = tonumber(id)
    if not num or kbsettings.getApiKey() == "" then return nil end
    return string.format("%s/api/image/series-cover?seriesId=%d",
        kbsettings.getServer(), num)
end

local function to_series_item(dto)
    if type(dto) ~= "table" then return nil end
    local num_id = tonumber(dto.id)
    if not num_id then return nil end
    local num_lib = dto.libraryId ~= nil and tonumber(dto.libraryId) or nil
    local name = dto.name or dto.localizedName or dto.sortName or ("#" .. tostring(num_id))
    local item = {
        kind = "series",
        source = "rest",
        id = tostring(num_id),
        series_key = tostring(num_id),
        text = tostring(name),
        raw_title = tostring(name),
        href = kbopds.series_url(num_id),
        cover = series_cover_url(num_id),
        library_id = num_lib and tostring(num_lib) or nil,
        created = dto.created,
        last_added = dto.lastChapterAdded,
        latest_read = dto.latestReadDate,
        pages = dto.pages,
        pages_read = dto.pagesRead,
        library_name = dto.libraryName and tostring(dto.libraryName) or nil,
    }
    return item
end

local function to_series_list(data)
    local out = {}
    for _, dto in ipairs(data or {}) do
        local it = to_series_item(dto)
        if it then out[#out + 1] = it end
    end
    return out
end

-- 最近阅读（on-deck），REST 版
function kbapi.on_deck(per)
    per = per or 20
    local data, err, headers = request("POST",
        string.format("/api/series/on-deck?pageNumber=1&pageSize=%d", per), {})
    if not data then return nil, err end
    return to_series_list(data), parse_total(headers, #data)
end

-- 最近添加（recently-added-v2），REST 版；返回 items, total
function kbapi.recently_added(page, per)
    page = page or 1
    per = per or 20
    local data, err, headers = request("POST",
        string.format("/api/series/recently-added-v2?pageNumber=%d&pageSize=%d", page, per), {})
    if not data then return nil, err end
    return to_series_list(data), parse_total(headers, #data)
end

-- 全部系列（all-v2，自动翻页拉全；asc 指定按标题升/降序，nil 为服务端默认）
function kbapi.all_series(asc, page_size)
    page_size = page_size or 500
    local body = {}
    if asc ~= nil then
        body.sortOptions = { sortField = 1, isAscending = asc and true or false }
    end
    local out = {}
    local total
    local page = 1
    while page <= 100 do
        local data, err, headers = request("POST",
            string.format("/api/series/all-v2?pageNumber=%d&pageSize=%d", page, page_size), body)
        if not data then return nil, err end
        local list = to_series_list(data)
        total = parse_total(headers, total or (#out + #list))
        for _, it in ipairs(list) do out[#out + 1] = it end
        if #list == 0 or #out >= (total or #out) or #list < page_size then break end
        page = page + 1
    end
    return out, total or #out
end

-- 测试钩子：暴露条目归一化函数（运行时不另用）
kbapi._normalizeSeriesItem = to_series_item

return kbapi