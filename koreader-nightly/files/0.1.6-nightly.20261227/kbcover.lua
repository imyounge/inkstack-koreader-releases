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

-- 通用 OPDS 缓存键里要丢掉的 query 参数（认证 / 签名 / 时间戳）：只丢这些；
-- 其余 query（id、t 等可能有语义的参数）必须保留并参与哈希，否则 /cover?id=1 与 /cover?id=2 会互覆同一张图
local OPDS_VOLATILE_QUERY = {
    apikey = true, token = true, access_token = true, auth = true, key = true,
    sig = true, signature = true, expires = true, expire = true, timestamp = true, ts = true, ["_"] = true,
}

-- 去掉 fragment 与上述参数，其余参数按参数名排序后拼回
local function opds_cache_base(url)
    local no_frag = url:match("^[^#]*") or url
    local path, query = no_frag:match("^([^?]*)%?(.*)$")
    if not path then return no_frag end
    local kept = {}
    for pair in query:gmatch("([^&]+)") do
        local name = pair:match("^([^=]*)") or ""
        if not OPDS_VOLATILE_QUERY[name:lower()] then
            kept[#kept + 1] = pair
        end
    end
    if #kept == 0 then return path end
    table.sort(kept, function(a, b)
        local an = a:match("^[^=]*") or a
        local bn = b:match("^[^=]*") or b
        if an ~= bn then return an < bn end
        return a < b
    end)
    return path .. "?" .. table.concat(kept, "&")
end

function kbcover.keyFor(url)
    if type(url) ~= "string" then return nil end
    -- 通用 OPDS：缓存键按「去 fragment + 去认证 / 时间戳参数」的 URL 哈希
    if kbsettings.getBookSourceType and kbsettings.getBookSourceType() == "opds" then
        local base = opds_cache_base(url)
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

-- 封面请求头（同步 download 与异步下载器共用）：Accept-Encoding: identity；
-- 通用 OPDS 走 kbgopds.authHeaders(url)，Kavita 仅同源附带 x-api-key
function kbcover.requestHeaders(url)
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
    return headers
end

-- 成功缓存后累计字节 / 次数：每累计 ≥ 2 MB 或每成功 8 次，就按设置里的上限清理一次（download 与异步下载器共用）
local function accountCoverBytes(written)
    limit_pending_bytes = limit_pending_bytes + written
    limit_pending_count = limit_pending_count + 1
    if limit_pending_bytes >= LIMIT_CHECK_BYTES or limit_pending_count >= LIMIT_CHECK_COUNT then
        limit_pending_bytes = 0
        limit_pending_count = 0
        kbcover.enforceLimit(kbsettings.getCoverCacheLimitMB() * 1024 * 1024)
    end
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
    local headers = kbcover.requestHeaders(url)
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
            -- 同一 key 之前缓存过其它图片格式（例如 jpg → png）时清掉旧扩展名与旧缩小副本，避免读到旧封面
            for _, other in ipairs(COVER_EXTS) do
                if other ~= ext then os.remove(base .. "." .. other) end
            end
            os.remove(base .. ".s.jpg")
            os.remove(dest)
            local renamed, err = os.rename(tmp, dest)
            if renamed then
                logger.dbg("KavitaBooks: cover cached", dest)
                accountCoverBytes(written)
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

-- 清空封面缓存目录里的缓存文件（跳过 .tmp，与 cacheUsage 统计口径一致；.tmp 由 cleanupTemp 清理）；返回删除数量（目录保留）
function kbcover.clearCache()
    local dir = kbcover.cacheDir()
    if lfs.attributes(dir, "mode") ~= "directory" then return 0 end
    local names = {}
    local ok, iter, state = pcall(lfs.dir, dir)
    if not ok then return 0 end
    for name in iter, state do
        if name ~= "." and name ~= ".." and not name:match("%.tmp$") then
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

------------------------------------------------------------------------
-- 非阻塞封面下载器
-- 非阻塞 socket + 协程调度，改编自 KOReader frontend/httpasync.lua（GPLv3；本插件 AGPLv3）。
-- 不直接 require("httpasync")：它跟随重定向时会把原请求头（含 x-api-key）原样发给重定向目标，
-- 违反本插件「凭据只发同源」的红线；这里自己实现 HTTP 读写，并复用 KBClient 的同源 / 重定向策略。
-- 用法：kbcover.asyncFetch(url, on_done) 入队 → 调用方周期性调用 kbcover.asyncStep() 推进
--（每次调用立即返回，不阻塞 UI）→ 回调 on_done(path) 或 on_done(nil, err)。
------------------------------------------------------------------------

-- 同时进行的下载数上限 / 单任务总时长上限（秒）/ 单任务无 socket 活动上限（秒）；测试可临时调小
kbcover.ASYNC_CONCURRENCY = 2
kbcover.ASYNC_TIMEOUT_TOTAL = 45
kbcover.ASYNC_TIMEOUT_IDLE = 15

local ASYNC_MAX_REDIRECTS = 5
local ASYNC_BODY_CHUNK = 8192

local async_socket, async_ssl
local async_available
local async_queue = {}    -- 待启动任务
local async_active = {}   -- 进行中任务
local async_done = {}     -- 已完成、等待派发回调的任务（缓存命中）
local async_by_url = {}   -- url → 任务（待启动 / 进行中），用于去重
local async_stepping = false

-- 异步下载器是否可用（一次性探测并缓存）：socket 与 ssl 都能加载才启用
function kbcover.asyncAvailable()
    if async_available == nil then
        local ok_socket, sock = pcall(require, "socket")
        local ok_ssl, ssl = pcall(require, "ssl")
        async_available = ok_socket and ok_ssl
        if async_available then
            async_socket, async_ssl = sock, ssl
        end
    end
    return async_available
end

-- 非阻塞读：遇 timeout / wantread 时把已读到的部分作为 prefix 传回，yield (sock, "r") 等就绪后续读
local function async_receive(sock, pattern)
    local accumulated = ""
    while true do
        local res, err, partial = sock:receive(pattern, accumulated)
        if err == "timeout" or err == "wantread" then
            accumulated = partial or accumulated
            coroutine.yield(sock, "r")
        elseif err == "wantwrite" then
            coroutine.yield(sock, "w")
        else
            return res, err, partial
        end
    end
end

-- 非阻塞发：遇 timeout / wantwrite 时 yield (sock, "w")，按 LuaSocket 返回的已发送下标续发
local function async_send(sock, data)
    local i = 1
    local n = #data
    while i <= n do
        local res, err, last = sock:send(data, i)
        if err == "timeout" or err == "wantwrite" then
            coroutine.yield(sock, "w")
            if last then i = last + 1 end
        elseif err == "wantread" then
            coroutine.yield(sock, "r")
        elseif err then
            return false, err
        else
            i = res + 1
        end
    end
    return true
end

-- 非阻塞 connect / TLS 握手
local function async_connect(sock, host, port)
    sock:settimeout(0)
    while true do
        local res, err = sock:connect(host, port)
        if res or err == "already connected" then
            return true
        elseif err == "timeout" or err == "Operation already in progress" then
            coroutine.yield(sock, "w")
        else
            return false, err
        end
    end
end

local function async_handshake(sock)
    while true do
        local res, err = sock:dohandshake()
        if res then
            return true
        elseif err == "wantread" then
            coroutine.yield(sock, "r")
        elseif err == "wantwrite" then
            coroutine.yield(sock, "w")
        else
            return false, err
        end
    end
end

-- 单个任务的协程体：手动重定向循环 + 请求头策略 + 读响应体写 <base>.tmp + 落盘改名。
-- yield 约定与 httpasync 相同：要么 yield (sock, "r"/"w")，要么 yield ("DONE", task, path, err)。
local function fetch_one(task)
    local socket = async_socket
    local sock, f
    local tmp = task.base .. ".tmp"
    local written = 0

    local function cleanup()
        if sock then
            pcall(function() sock:close() end)
            sock = nil
        end
        if f then
            f:close()
            f = nil
        end
    end

    -- 调度器在超时 / 协程异常时调用：关 socket、关文件、删 .tmp
    task.abort = function()
        cleanup()
        util.removeFile(tmp)
    end

    -- 任何失败：关闭 socket、删 .tmp、yield DONE(nil, err)。日志只打脱敏地址，不带 query
    local function fail(err)
        cleanup()
        util.removeFile(tmp)
        task.abort = nil
        logger.dbg("KavitaBooks: cover async failed", KBClient.sanitizeUrl(task.original_url), tostring(err))
        coroutine.yield("DONE", task, nil, err)
    end

    local function write_chunk(chunk)
        if not chunk or #chunk == 0 then return true end
        local ok, err = f:write(chunk)
        if not ok then return false, err or "write failed" end
        written = written + #chunk
        if written > kbcover.MAX_COVER_BYTES then return false, "cover response too large" end
        return true
    end

    -- 请求头在入队时算好（task.headers）：入队后切书源 / 改凭据不会让已排队任务带错头；
    -- 每一跳重定向仍按原策略剥凭据
    local original_headers = task.headers or kbcover.requestHeaders(task.original_url)
    local sensitive = KBClient.hasSensitiveKey(task.original_url, original_headers)
    local current_url = task.url

    for _ = 1, ASYNC_MAX_REDIRECTS do
        local parsed = socketurl.parse(current_url)
        local scheme = parsed and parsed.scheme and parsed.scheme:lower()
        if not parsed or not parsed.host or (scheme ~= "http" and scheme ~= "https") then
            fail("bad cover url")
        end
        -- 每一跳重算请求头：与原始 URL 不同源就剥掉 x-api-key / authorization（与 KBClient:request 同口径）
        local same_origin = KBClient.isSameOrigin(task.original_url, current_url)
        local headers = {}
        for name, value in pairs(original_headers) do
            local lname = name:lower()
            if lname ~= "cookie" and (same_origin or (lname ~= "x-api-key" and lname ~= "authorization")) then
                headers[name] = value
            end
        end
        local host = parsed.host
        local default_port = scheme == "https" and 443 or 80
        local port = tonumber(parsed.port) or default_port
        local path = parsed.path
        if not path or path == "" then path = "/" end
        if parsed.query then path = path .. "?" .. parsed.query end

        sock = socket.tcp()
        if not sock then fail("socket create failed") end
        local connected, cerr = async_connect(sock, host, port)
        if not connected then fail("connect error: " .. tostring(cerr)) end
        if scheme == "https" then
            local ssl_sock, wrap_err = async_ssl.wrap(sock, {
                mode = "client",
                protocol = "any",
                verify = "none",
                options = { "all", "no_sslv2", "no_sslv3" },
            })
            if not ssl_sock then fail("ssl wrap error: " .. tostring(wrap_err)) end
            sock = ssl_sock
            sock:settimeout(0)
            if sock.sni then sock:sni(host) end
            local hok, herr = async_handshake(sock)
            if not hok then fail("ssl handshake error: " .. tostring(herr)) end
        end

        local req_lines = {
            string.format("GET %s HTTP/1.1", path),
            string.format("Host: %s", port == default_port and host or (host .. ":" .. tostring(port))),
            string.format("User-Agent: %s", socketutil.USER_AGENT),
        }
        for name, value in pairs(headers) do
            req_lines[#req_lines + 1] = string.format("%s: %s", name, value)
        end
        req_lines[#req_lines + 1] = "Connection: close"
        req_lines[#req_lines + 1] = ""
        req_lines[#req_lines + 1] = ""
        local sent, serr = async_send(sock, table.concat(req_lines, "\r\n"))
        if not sent then fail("send error: " .. tostring(serr)) end

        -- 状态行 + 响应头
        local resp_headers = {}
        local status_line
        while true do
            local line, lerr = async_receive(sock, "*l")
            if not line then fail("read error: " .. tostring(lerr)) end
            if line == "" then break end
            if not status_line then
                status_line = line
            else
                local name, value = line:match("^(.-):%s*(.*)")
                if name and value then resp_headers[name:lower()] = value end
            end
        end
        local code = status_line and tonumber(status_line:match("HTTP/%d%.%d%s+(%d%d%d)"))
        if not code then fail("bad status line") end

        local location = resp_headers["location"]
        if not KBClient.REDIRECT_CODES[code] or not location then
            if code ~= 200 then fail("HTTP " .. tostring(code)) end
            -- 读响应体：边收边写 <base>.tmp 并累计字节，超过 MAX_COVER_BYTES 立即中止
            util.makePath(kbcover.cacheDir())
            local ferr
            f, ferr = io.open(tmp, "wb")
            if not f then fail("open tmp failed: " .. tostring(ferr)) end
            local function store(chunk)
                local ok, werr = write_chunk(chunk)
                if not ok then fail(werr) end
            end
            local function read_exact(n)
                local remaining = n
                while remaining > 0 do
                    local chunk, rerr = async_receive(sock, math.min(remaining, ASYNC_BODY_CHUNK))
                    if not chunk then fail("read error: " .. tostring(rerr)) end
                    store(chunk)
                    remaining = remaining - #chunk
                end
            end
            local content_length = tonumber(resp_headers["content-length"])
            local transfer_encoding = resp_headers["transfer-encoding"]
            if content_length and content_length > kbcover.MAX_COVER_BYTES then
                fail("cover response too large")
            end
            if transfer_encoding and transfer_encoding:lower():find("chunked", 1, true) then
                while true do
                    local size_line, lerr = async_receive(sock, "*l")
                    if not size_line then fail("read error: " .. tostring(lerr)) end
                    local hex = size_line:match("^%x+")
                    local size = hex and tonumber(hex, 16)
                    if not size then fail("bad chunk size") end
                    if size == 0 then break end
                    read_exact(size)
                    local crlf, crerr = async_receive(sock, 2)
                    if not crlf then fail("read error: " .. tostring(crerr)) end
                end
            elseif content_length then
                read_exact(content_length)
            else
                -- 无长度：读到服务器关闭连接
                while true do
                    local chunk, rerr, partial = async_receive(sock, ASYNC_BODY_CHUNK)
                    if chunk then
                        store(chunk)
                    else
                        if partial and #partial > 0 then store(partial) end
                        if rerr ~= "closed" then fail("read error: " .. tostring(rerr)) end
                        break
                    end
                end
            end
            local closed, clerr = f:close()
            f = nil
            if not closed then fail(clerr or "close failed") end
            -- 识别扩展名 → 清掉同 key 的其它扩展名 → 改名 <base>.<ext> → 累计 / enforceLimit（与 download 同口径）
            local ext = image_kind(tmp)
            if not ext then fail("unknown image type") end
            local dest = task.base .. "." .. ext
            for _, other in ipairs(COVER_EXTS) do
                if other ~= ext then os.remove(task.base .. "." .. other) end
            end
            os.remove(task.base .. ".s.jpg")
            os.remove(dest)
            local renamed, rerr = os.rename(tmp, dest)
            if not renamed then fail(rerr or "rename failed") end
            cleanup()
            task.abort = nil
            logger.dbg("KavitaBooks: cover cached", dest)
            accountCoverBytes(written)
            coroutine.yield("DONE", task, dest, nil)
        end

        -- 重定向：先按策略判定，再决定是否跟随（https 不得降级为 http；带凭据只允许安全的同主机重定向）
        cleanup()
        local next_url = socketurl.absolute(current_url, (location:gsub("\r$", "")))
        if KBClient.isHttpsDowngrade(current_url, next_url) then
            fail("https downgrade redirect")
        end
        if sensitive and not KBClient.isSafeSensitiveRedirect(current_url, next_url) then
            fail("unsafe redirect for sensitive request")
        end
        current_url = next_url
    end
    fail("Too many redirects")
end

-- 派发回调：成功 on_done(path)，失败 on_done(nil, err)；单个回调抛错不影响其它任务
local function dispatch(task, path, err)
    local callbacks = task.callbacks
    task.callbacks = {}
    if task.cancelled then return end
    for _, rec in ipairs(callbacks) do
        local ok, cerr = pcall(rec.cb, path, err)
        if not ok then
            logger.dbg("KavitaBooks: cover async callback error", tostring(cerr))
        end
    end
end

-- 任务结束：清理（超时 / 协程异常时关 socket、删 .tmp）→ 去重表摘除 → 回调所有 callbacks
local function finish_task(task, path, err)
    if task.abort then
        task.abort()
        task.abort = nil
    end
    if async_by_url[task.url] == task then
        async_by_url[task.url] = nil
    end
    dispatch(task, path, err)
end

-- 恢复一次协程；返回 true 表示任务已结束（DONE / 异常）
local function resume_task(task)
    local ok, y1, y2, y3, y4 = coroutine.resume(task.co, task)
    if not ok then
        logger.dbg("KavitaBooks: cover async coroutine error", tostring(y1))
        finish_task(task, nil, tostring(y1))
        return true
    end
    if coroutine.status(task.co) == "dead" then
        finish_task(task, nil, "unexpected end")
        return true
    end
    if y1 == "DONE" then
        finish_task(task, y3, y4)
        return true
    end
    if type(y1) ~= "userdata" then
        finish_task(task, nil, "unexpected yield")
        return true
    end
    task.sock = y1
    task.mode = y2 == "w" and "w" or "r"
    return false
end

-- 同一缓存键（不同 URL 但同 seriesId 等）不并发写同一个 .tmp：对应的排队任务等前一个结束
local function base_busy(base)
    for _, task in ipairs(async_active) do
        if task.base == base then return true end
    end
    return false
end

local function step_once()
    local socket = async_socket
    -- 1) 派发完成队列（缓存命中的回调在入队后的第一次 asyncStep 触发）
    local done = async_done
    async_done = {}
    for _, task in ipairs(done) do
        dispatch(task, task.path, task.err)
    end

    -- 2) 启动新任务，直到并发上限
    if #async_queue > 0 and #async_active < kbcover.ASYNC_CONCURRENCY then
        local waiting = async_queue
        async_queue = {}
        local remaining = {}
        for _, task in ipairs(waiting) do
            if #async_active < kbcover.ASYNC_CONCURRENCY and not base_busy(task.base) then
                local now = socket.gettime()
                task.started_at = now
                task.last_progress_at = now
                task.co = coroutine.create(fetch_one)
                async_active[#async_active + 1] = task
                if resume_task(task) then
                    table.remove(async_active)
                end
            else
                remaining[#remaining + 1] = task
            end
        end
        -- 回调里新入队的任务（已写回 async_queue）排在保留任务之后
        for _, task in ipairs(async_queue) do
            remaining[#remaining + 1] = task
        end
        async_queue = remaining
    end

    -- 3) 恢复 socket 就绪的协程（select 超时 0，不阻塞）
    local recvt, sendt = {}, {}
    for _, task in ipairs(async_active) do
        if task.sock then
            if task.mode == "w" then
                sendt[#sendt + 1] = task.sock
            else
                recvt[#recvt + 1] = task.sock
            end
        end
    end
    local ready
    if #recvt > 0 or #sendt > 0 then
        local r, w = socket.select(recvt, sendt, 0)
        ready = {}
        for _, s in ipairs(r or {}) do ready[s] = true end
        for _, s in ipairs(w or {}) do ready[s] = true end
    end
    local now = socket.gettime()
    local next_active = {}
    for _, task in ipairs(async_active) do
        if not task.sock or (ready and ready[task.sock]) then
            task.last_progress_at = now
            if not resume_task(task) then
                next_active[#next_active + 1] = task
            end
        else
            next_active[#next_active + 1] = task
        end
    end
    async_active = next_active

    -- 4) 超时：总时长或空闲超过上限 → 关 socket、丢弃协程、回调 timeout
    now = socket.gettime()
    local alive = {}
    for _, task in ipairs(async_active) do
        if now - task.started_at > kbcover.ASYNC_TIMEOUT_TOTAL
            or now - task.last_progress_at > kbcover.ASYNC_TIMEOUT_IDLE then
            finish_task(task, nil, "timeout")
        else
            alive[#alive + 1] = task
        end
    end
    async_active = alive
end

-- 入队一次封面下载；返回 false 表示本下载器不能处理（模块不可用 / 非 http(s) 地址），调用方应回退同步 download。
-- on_done(path) 成功，on_done(nil, err) 失败；回调不会在 asyncFetch 内同步触发。
-- owner（可选）：发起方标识（页面对象等），kbcover.asyncCancel(owner) 按它取消。
function kbcover.asyncFetch(url, on_done, owner)
    if type(url) ~= "string" or type(on_done) ~= "function" then return false end
    if not kbcover.asyncAvailable() then return false end
    local parsed = socketurl.parse(url)
    local scheme = parsed and parsed.scheme and parsed.scheme:lower()
    local base = basePath(url)
    if not base or (scheme ~= "http" and scheme ~= "https") then return false end
    -- 请求头在入队时算好：之后切书源 / 改凭据不会让已排队任务带着旧头发出去
    local headers = kbcover.requestHeaders(url)
    local cached = kbcover.getCached(url)
    if cached then
        -- 已缓存：不发请求，放进完成队列，下一次 asyncStep 回调 on_done(path)
        async_done[#async_done + 1] = {
            url = url,
            path = cached,
            owner = owner,
            callbacks = { { cb = on_done, owner = owner } },
        }
        return true
    end
    local existing = async_by_url[url]
    if existing then
        -- 同一 URL 已在队列 / 进行中：只挂回调，不重复发请求
        existing.callbacks[#existing.callbacks + 1] = { cb = on_done, owner = owner }
        existing.cancelled = nil
        return true
    end
    local now = async_socket.gettime()
    local task = {
        url = url,
        original_url = url,
        base = base,
        headers = headers,
        callbacks = { { cb = on_done, owner = owner } },
        started_at = now,
        last_progress_at = now,
    }
    async_by_url[url] = task
    async_queue[#async_queue + 1] = task
    return true
end

-- 取消某个 owner 的全部任务（关页 / 切源）：待启动与缓存命中的直接移除、不回调；
-- 进行中的标记 cancelled：继续下载并落盘缓存，但 DONE 时不再回调。
-- 同一 URL 被多个 owner 共用（去重）时只摘掉该 owner 的回调，其余 owner 不受影响。
-- 返回被取消的任务数。
function kbcover.asyncCancel(owner)
    if owner == nil then return 0 end
    local removed = 0
    local function drop_owner(task)
        local kept = {}
        for _, rec in ipairs(task.callbacks or {}) do
            if rec.owner ~= owner then kept[#kept + 1] = rec end
        end
        task.callbacks = kept
        return #kept == 0
    end
    local keep = {}
    for _, task in ipairs(async_queue) do
        if drop_owner(task) then
            if async_by_url[task.url] == task then async_by_url[task.url] = nil end
            removed = removed + 1
        else
            keep[#keep + 1] = task
        end
    end
    async_queue = keep
    keep = {}
    for _, task in ipairs(async_done) do
        if drop_owner(task) then
            removed = removed + 1
        else
            keep[#keep + 1] = task
        end
    end
    async_done = keep
    for _, task in ipairs(async_active) do
        if drop_owner(task) then
            task.cancelled = true
            removed = removed + 1
        end
    end
    return removed
end

-- 推进一次：派发完成队列 → 启动新任务 → 恢复就绪协程 → 超时清理。每次调用立即返回，不阻塞。
-- 返回「队列 + 进行中」任务数。
function kbcover.asyncStep()
    if not kbcover.asyncAvailable() then return 0 end
    if async_stepping then return kbcover.asyncPending() end
    async_stepping = true
    local ok, err = pcall(step_once)
    async_stepping = false
    if not ok then
        logger.dbg("KavitaBooks: cover async step error", tostring(err))
    end
    return #async_queue + #async_active
end

-- 「队列 + 进行中」任务数（不含完成队列：缓存命中的回调要等调用方下一次 asyncStep 才派发，
-- 所以 asyncFetch 之后至少再调用一次 asyncStep）。
function kbcover.asyncPending()
    return #async_queue + #async_active
end

return kbcover