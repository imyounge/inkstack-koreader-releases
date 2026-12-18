--[[--
封面缓存：按 URL 里的 libraryId / seriesId / chapterId 命名（不把 apiKey 写进文件名）
缓存文件带真实图片扩展名（ImageWidget 依赖扩展名选择解码器）
--]]--

local DataStorage = require("datastorage")
local _ = require("kbi18n")._
local lfs = require("libs/libkoreader-lfs")
local ltn12 = require("ltn12")
local socketurl = require("socket.url")
local socketutil = require("socketutil")
local util = require("util")
local logger = require("logger")

local KBClient = require("kbclient")
local KBCookieJar = require("kbcookie")
local kbgopds = require("kbgopds")
local kbsettings = require("kbsettings")

local kbcover = {}

local client
local function getClient()
    if not client then
        client = KBClient:new{ cookie_jar = KBCookieJar:new() }
    end
    return client
end

local cache_dir
function kbcover.cacheDir()
    if not cache_dir then
        cache_dir = DataStorage:getDataDir() .. "/cache/kavitabooks"
    end
    return cache_dir
end

function kbcover.keyFor(url)
    if type(url) ~= "string" then return nil end
    -- 通用 OPDS：缓存键按去 query 的 URL 哈希，不含认证参数与时间戳 query
    if kbsettings.getBookSourceType and kbsettings.getBookSourceType() == "opds" then
        local base = url:gsub("[?#].*$", "")
        local h = 5381
        for i = 1, #base do
            h = (h * 33 + base:byte(i)) % 2147483647
        end
        return "gopds_url_" .. h
    end
    local id = url:match("[?&]seriesId=(%d+)")
    if id then return "series_" .. id end
    id = url:match("[?&]chapterId=(%d+)")
    if id then return "chapter_" .. id end
    id = url:match("[?&]libraryId=(%d+)")
    if id then return "library_" .. id end
    -- 兜底：对去掉 apiKey 的地址做简单散列
    local base = url:gsub("[?&]apiKey=[^&]*", "")
    local h = 5381
    for i = 1, #base do
        h = (h * 33 + base:byte(i)) % 2147483647
    end
    return "url_" .. h
end

local COVER_EXTS = { "jpg", "png", "gif", "webp" }
-- 封面响应硬上限：20 MB（图片应远小于此；异常/恶意服务端无限回包时中断并清理 .tmp）
local MAX_COVER_BYTES = 20 * 1024 * 1024
-- 测试钩子：暴露上限常量，单测可临时调小验证超限中止
kbcover.MAX_COVER_BYTES = MAX_COVER_BYTES

-- 严格同源判断（scheme + host + port 全等），用于决定是否附带 x-api-key 请求头；
-- 不能用字符串前缀匹配：https://server.evil.com/... 也会以 https://server 开头。
local function is_same_origin(a_url, b_url)
    if type(a_url) ~= "string" or type(b_url) ~= "string" then return false end
    local a = socketurl.parse(a_url)
    local b = socketurl.parse(b_url)
    if not a or not b or not a.scheme or not b.scheme or not a.host or not b.host then return false end
    local as, bs = a.scheme:lower(), b.scheme:lower()
    if (as ~= "http" and as ~= "https") or as ~= bs then return false end
    if a.host:lower() ~= b.host:lower() then return false end
    local function port(u, scheme)
        return tonumber(u.port) or (scheme == "https" and 443 or 80)
    end
    return port(a, as) == port(b, bs)
end

local function basePath(url)
    local key = kbcover.keyFor(url)
    if not key then return nil end
    return kbcover.cacheDir() .. "/" .. key
end

-- 缓存命中则返回文件路径
function kbcover.getCached(url)
    local base = basePath(url)
    if not base then return nil end
    for _, ext in ipairs(COVER_EXTS) do
        local path = base .. "." .. ext
        local attr = lfs.attributes(path)
        if attr and attr.mode == "file" and attr.size > 0 then
            return path
        end
    end
end

local function image_kind(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local head = f:read(12) or ""
    f:close()
    if head:sub(1, 2) == "\255\216" then return "jpg" end
    if head:sub(1, 8) == "\137PNG\r\n\26\n" then return "png" end
    if head:sub(1, 3) == "GIF" then return "gif" end
    if head:sub(1, 4) == "RIFF" and head:sub(9, 12) == "WEBP" then return "webp" end
    return nil
end

-- 同步下载封面到缓存；成功返回本地路径
function kbcover.download(url)
    local parsed = socketurl.parse(url)
    local scheme = parsed and parsed.scheme
    if scheme ~= "http" and scheme ~= "https" then
        return nil, "bad cover url"
    end
    local base = basePath(url)
    if not base then return nil, "bad cover url" end
    util.makePath(kbcover.cacheDir())
    local tmp = base .. ".tmp"
    local f, ferr = io.open(tmp, "wb")
    if not f then return nil, _("无法写入封面缓存目录：") .. tostring(ferr) end
    local write_err
    local written = 0
    local too_large = false
    local sink = function(chunk)
        if chunk then
            if not f then return nil, "closed" end
            local wok, werr = f:write(chunk)
            if not wok then
                write_err = werr or "write failed"
                return nil, write_err
            end
            written = written + #chunk
            if written > kbcover.MAX_COVER_BYTES then
                too_large = true
                return nil, "cover response too large"
            end
            return 1
        end
        if f then
            local cok, cerr = f:close()
            f = nil
            if not cok then
                write_err = cerr or "close failed"
                return nil, write_err
            end
        end
        return 1
    end
    local headers = { ["Accept-Encoding"] = "identity" }
    if kbsettings.getBookSourceType and kbsettings.getBookSourceType() == "opds" then
        -- 通用 OPDS：仅同源附带 Basic；绝不附带旧 Kavita API Key
        for k, v in pairs(kbgopds.authHeaders(url)) do headers[k] = v end
    else
        local server = kbsettings.getServer()
        local key = kbsettings.getApiKey()
        if key ~= "" and server ~= "" and is_same_origin(url, server) then
            -- 同源图片请求走请求头鉴权，不在 URL 里拼 apiKey；跨域链接绝不附带 Key
            headers["x-api-key"] = key
        end
    end
    local block_timeout, total_timeout = socketutil:set_timeout(10, 30)
    local ok, code, resp_headers, status = pcall(getClient().request, getClient(), {
        url = url,
        method = "GET",
        headers = headers,
        sink = sink,
    })
    socketutil:reset_timeout()
    if f then f:close(); f = nil end
    if ok and write_err then
        util.removeFile(tmp)
        logger.dbg("KavitaBooks: cover write failed", write_err)
        return nil, write_err
    end
    if too_large then
        util.removeFile(tmp)
        logger.dbg("KavitaBooks: cover too large", written)
        return nil, _("封面响应过大（超过 20 MB）")
    end
    if ok and code == 200 then
        local ext = image_kind(tmp)
        if ext then
            local dest = base .. "." .. ext
            -- 同一 key 之前缓存过其它图片格式（例如 jpg → png）时清掉旧扩展名，避免读到旧封面
            for _, other in ipairs(COVER_EXTS) do
                if other ~= ext then os.remove(base .. "." .. other) end
            end
            os.remove(dest)
            local renamed, err = os.rename(tmp, dest)
            if renamed then
                logger.dbg("KavitaBooks: cover cached", dest)
                return dest
            end
            util.removeFile(tmp)
            return nil, err or "rename failed"
        end
    end
    util.removeFile(tmp)
    local err
    if ok then
        err = KBClient.describe_error(code, block_timeout, total_timeout) or status or tostring(code)
    else
        err = tostring(code)
    end
    logger.dbg("KavitaBooks: cover download failed", err)
    return nil, err
end

-- 取封面：有缓存直接返回，否则下载
function kbcover.get(url)
    local cached = kbcover.getCached(url)
    if cached then return cached end
    return kbcover.download(url)
end

-- 清理封面缓存目录里的 .tmp 临时文件（中断的封面下载残留）；返回删除数量
function kbcover.cleanupTemp()
    local dir = kbcover.cacheDir()
    if lfs.attributes(dir, "mode") ~= "directory" then return 0 end
    local names = {}
    local ok, iter, state = pcall(lfs.dir, dir)
    if not ok then return 0 end
    for name in iter, state do
        if name ~= "." and name ~= ".." and name:match("%.tmp$") then
            names[#names + 1] = name
        end
    end
    local removed = 0
    for _, name in ipairs(names) do
        local p = dir .. "/" .. name
        if lfs.attributes(p, "mode") == "file" and os.remove(p) then
            removed = removed + 1
        end
    end
    return removed
end

-- 清空封面缓存目录里的所有缓存文件；返回删除数量（目录保留）
function kbcover.clearCache()
    local dir = kbcover.cacheDir()
    if lfs.attributes(dir, "mode") ~= "directory" then return 0 end
    local names = {}
    local ok, iter, state = pcall(lfs.dir, dir)
    if not ok then return 0 end
    for name in iter, state do
        if name ~= "." and name ~= ".." then
            names[#names + 1] = name
        end
    end
    local removed = 0
    for _, name in ipairs(names) do
        local p = dir .. "/" .. name
        if lfs.attributes(p, "mode") == "file" and os.remove(p) then
            removed = removed + 1
        end
    end
    return removed
end

return kbcover