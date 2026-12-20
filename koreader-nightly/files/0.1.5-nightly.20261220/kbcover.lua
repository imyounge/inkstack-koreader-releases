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

-- 封面缓存上限检查的累计量：每累计写入 ≥ 2 MB 或每成功 8 次下载，就按设置里的上限清理一次
local LIMIT_CHECK_BYTES = 2 * 1024 * 1024
local LIMIT_CHECK_COUNT = 8
local limit_pending_bytes = 0
local limit_pending_count = 0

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
                limit_pending_bytes = limit_pending_bytes + written
                limit_pending_count = limit_pending_count + 1
                if limit_pending_bytes >= LIMIT_CHECK_BYTES or limit_pending_count >= LIMIT_CHECK_COUNT then
                    limit_pending_bytes = 0
                    limit_pending_count = 0
                    kbcover.enforceLimit(kbsettings.getCoverCacheLimitMB() * 1024 * 1024)
                end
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

-- 统计封面缓存目录里的普通文件（跳过 .tmp 临时文件）：返回 文件数, 总字节
function kbcover.cacheUsage()
    local dir = kbcover.cacheDir()
    if lfs.attributes(dir, "mode") ~= "directory" then return 0, 0 end
    local count, bytes = 0, 0
    local ok, iter, state = pcall(lfs.dir, dir)
    if not ok then return 0, 0 end
    for name in iter, state do
        if name ~= "." and name ~= ".." and not name:match("%.tmp$") then
            local attr = lfs.attributes(dir .. "/" .. name)
            if attr and attr.mode == "file" then
                count = count + 1
                bytes = bytes + (attr.size or 0)
            end
        end
    end
    return count, bytes
end

-- 封面缓存上限：总字节超过 limit_bytes 时按修改时间从旧到新删除（相同时间按文件名），
-- 直到总字节 ≤ math.floor(limit_bytes * 0.8)；limit_bytes <= 0 表示不限，直接返回 0。
-- 删除 <base>.<ext> 时顺带删除同名的 <base>.s.jpg 显示副本（不计入返回的删除数）。
-- 返回删除的文件数；内部 pcall 保护，失败只记日志。
function kbcover.enforceLimit(limit_bytes)
    if type(limit_bytes) ~= "number" or limit_bytes <= 0 then return 0 end
    local ok, removed = pcall(function()
        local dir = kbcover.cacheDir()
        if lfs.attributes(dir, "mode") ~= "directory" then return 0 end
        local names = {}
        local ok_iter, iter, state = pcall(lfs.dir, dir)
        if not ok_iter then return 0 end
        for name in iter, state do
            if name ~= "." and name ~= ".." and not name:match("%.tmp$") then
                names[#names + 1] = name
            end
        end
        local files, total = {}, 0
        for _, name in ipairs(names) do
            local attr = lfs.attributes(dir .. "/" .. name)
            if attr and attr.mode == "file" then
                local size = attr.size or 0
                files[#files + 1] = {
                    path = dir .. "/" .. name,
                    name = name,
                    size = size,
                    mtime = attr.modification or 0,
                }
                total = total + size
            end
        end
        local target = math.floor(limit_bytes * 0.8)
        if total <= target then return 0 end
        table.sort(files, function(a, b)
            if a.mtime ~= b.mtime then return a.mtime < b.mtime end
            return a.name < b.name
        end)
        local removed = 0
        for _, f in ipairs(files) do
            if total <= target then break end
            if os.remove(f.path) then
                removed = removed + 1
                total = total - f.size
                local base = f.name:match("^(.+)%.[%w]+$")
                local side = base and (dir .. "/" .. base .. ".s.jpg")
                if side and side ~= f.path then
                    local side_attr = lfs.attributes(side)
                    if side_attr and side_attr.mode == "file" and os.remove(side) then
                        total = total - (side_attr.size or 0)
                    end
                end
            end
        end
        return removed
    end)
    if not ok then
        logger.dbg("KavitaBooks: cover cache enforceLimit failed", tostring(removed))
        return 0
    end
    return removed or 0
end

------------------------------------------------------------------------
-- 显示用缩小副本：超大封面第一次显示时按显示上限生成一份缩小副本（.s.jpg），之后复用。
-- 目的：Kindle 内存小，避免每次显示都把原始大图整图解码后再缩到单元格大小。
------------------------------------------------------------------------
local HEADER_BYTES = 64 * 1024

local function be16(s, i)
    local a, b = s:byte(i, i + 1)
    if not a or not b then return nil end
    return a * 256 + b
end

local function le16(s, i)
    local a, b = s:byte(i, i + 1)
    if not a or not b then return nil end
    return b * 256 + a
end

local function be32(s, i)
    local a, b, c, d = s:byte(i, i + 3)
    if not a or not b or not c or not d then return nil end
    return ((a * 256 + b) * 256 + c) * 256 + d
end

local function png_size(head)
    if head:sub(1, 8) ~= "\137PNG\r\n\26\n" then return nil end
    if head:sub(13, 16) ~= "IHDR" then return nil end
    local w, h = be32(head, 17), be32(head, 21)
    if not w or not h or w < 1 or h < 1 then return nil end
    return w, h
end

local function gif_size(head)
    if head:sub(1, 3) ~= "GIF" then return nil end
    local w, h = le16(head, 7), le16(head, 9)
    if not w or not h or w < 1 or h < 1 then return nil end
    return w, h
end

-- JPEG：SOI 之后逐段走标记；SOF0–SOF3 / SOF5–SOF7 / SOF9–SOF11 / SOF13–SOF15 携带宽高
local function jpeg_size(head)
    if head:sub(1, 2) ~= "\255\216" then return nil end
    local n = #head
    local i = 3
    while i + 1 <= n do
        if head:byte(i) ~= 0xFF then
            i = i + 1
        else
            local marker = head:byte(i + 1)
            if marker == 0xFF then
                i = i + 1 -- 填充字节
            elseif marker == 0x00 or marker == 0x01 or marker == 0xD8 or (marker >= 0xD0 and marker <= 0xD7) then
                i = i + 2 -- 无长度字段的标记
            else
                local len = be16(head, i + 2)
                if not len or len < 2 then return nil end
                if (marker >= 0xC0 and marker <= 0xC3) or (marker >= 0xC5 and marker <= 0xC7)
                    or (marker >= 0xC9 and marker <= 0xCB) or (marker >= 0xCD and marker <= 0xCF) then
                    local h = be16(head, i + 5)
                    local w = be16(head, i + 7)
                    if not w or not h or w < 1 or h < 1 then return nil end
                    return w, h
                end
                if marker == 0xDA then return nil end -- 已到扫描数据，仍无 SOF
                i = i + 2 + len
            end
        end
    end
    return nil
end

-- 纯 Lua 读文件头得到原始像素宽高（不解码）；读不到 / 不支持的格式（WebP 等）返回 nil
function kbcover.imageSize(path)
    if type(path) ~= "string" or path == "" then return nil end
    local f = io.open(path, "rb")
    if not f then return nil end
    local head = f:read(HEADER_BYTES) or ""
    f:close()
    if #head < 10 then return nil end
    local w, h = png_size(head)
    if w then return w, h end
    w, h = jpeg_size(head)
    if w then return w, h end
    w, h = gif_size(head)
    if w then return w, h end
    return nil
end

-- 显示副本长边上限（像素）：大屏放宽到 1200，小屏保底 720
function kbcover.displayCapPx()
    local Screen = require("device").screen
    return math.min(1200, math.max(720, math.floor(math.max(Screen:getWidth(), Screen:getHeight()) * 0.5)))
end

-- 默认缩小实现（测试可整体替换 kbcover._shrink）：按给定尺寸渲染后另存为 JPEG
-- 注意：KOReader 的 Blitbuffer:writeJPG 成功时不返回值（编码失败会抛错），
-- 所以是否成功以目标文件是否存在且非空为准；失败时删掉可能残留的半成品。
function kbcover._shrink(src, dst, fw, fh)
    local ok, res = pcall(function()
        local RenderImage = require("ui/renderimage")
        local bb = RenderImage:renderImageFile(src, false, fw, fh)
        if not bb then return false end
        local wok = pcall(bb.writeJPG, bb, dst, 85)
        bb:free()
        local attr = wok and lfs.attributes(dst)
        if not attr or attr.mode ~= "file" or (attr.size or 0) <= 0 then
            os.remove(dst)
            return false
        end
        return true
    end)
    return ok and res == true
end

-- 返回用于显示的封面路径：超大图首次显示时生成 <base>.s.jpg 缩小副本并复用；其余情况原样返回
function kbcover.displayCopy(path, cap)
    if type(path) ~= "string" or path == "" then return path end
    if type(cap) ~= "number" or cap < 1 then return path end
    local ext = path:match("%.([%w]+)$")
    if not ext then return path end
    ext = ext:lower()
    if ext ~= "jpg" and ext ~= "jpeg" and ext ~= "png" then return path end
    local w, h = kbcover.imageSize(path)
    if not w or not h then return path end
    local long = math.max(w, h)
    if long <= cap then return path end
    local long_out = math.floor(cap)
    local s = long_out / long
    local fw, fh
    if w >= h then
        fw = long_out
        fh = math.max(1, math.floor(h * s + 0.5))
    else
        fh = long_out
        fw = math.max(1, math.floor(w * s + 0.5))
    end
    local dst = path:gsub("%.[%w]+$", "") .. ".s.jpg"
    local attr = lfs.attributes(dst)
    if attr and attr.mode == "file" and (attr.size or 0) > 0 then
        -- 副本比原图旧（原图重新下载过）：先删掉旧副本再重新生成，避免继续显示旧封面
        local src_attr = lfs.attributes(path)
        local src_mtime = src_attr and src_attr.modification
        if not (src_mtime and attr.modification and attr.modification < src_mtime) then
            return dst
        end
        os.remove(dst)
    end
    if kbcover._shrink(path, dst, fw, fh) then return dst end
    return path
end

return kbcover