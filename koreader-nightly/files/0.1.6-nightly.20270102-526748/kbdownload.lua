--[[--
文件下载：流式写入 .part 临时文件，成功后再改名，避免半截文件
--]]--

local ltn12 = require("ltn12")
local _ = require("kbi18n")._
local socket = require("socket")
local socketutil = require("socketutil")
local util = require("util")
local logger = require("logger")
local lfs = require("libs/libkoreader-lfs")

local KBClient = require("kbclient")
local KBCookieJar = require("kbcookie")
local kbgopds = require("kbgopds")
local kbwebdav = require("kbwebdav")
local kbsettings = require("kbsettings")

local kbdownload = {}

-- 书籍下载宽松响应上限：2 GB（异常/恶意服务端无限流式回包时中止并清理 .part）
local MAX_BOOK_BYTES = 2 * 1024 * 1024 * 1024
-- 测试钩子：暴露上限常量，单测可临时调小验证超限中止
kbdownload.MAX_BOOK_BYTES = MAX_BOOK_BYTES

local client
local function getClient()
    if not client then
        client = KBClient:new{ cookie_jar = KBCookieJar:new() }
    end
    return client
end

-- 校验本地书籍文件是否完整（只做廉价的尾部/头部结构检查，防截断文件）
--   PDF：末尾须有 %%EOF；EPUB/CBZ/ZIP：末尾须有 zip 目录结束符（或 RAR 头）
--   未知格式：只要非空即视为有效
-- 返回 true/false（可选第二返回值：原因）
function kbdownload.is_valid_file(path, ext)
    local f = io.open(path, "rb")
    if not f then return false, "cannot open" end
    local size = f:seek("end") or 0
    if size <= 0 then
        f:close()
        return false, "empty"
    end
    if not ext or ext == "" then
        ext = path:match("%.([^./]+)$") or ""
    end
    ext = ext:lower()
    local ok, why = true, nil
    if ext == "pdf" then
        local n = math.min(size, 2048)
        f:seek("set", size - n)
        local tail = f:read(n) or ""
        if not tail:find("%%EOF", 1, true) then
            ok, why = false, "missing %%EOF"
        end
    elseif ext == "epub" or ext == "cbz" or ext == "zip" then
        f:seek("set", 0)
        local head = f:read(4) or ""
        if ext ~= "zip" and head == "Rar!" then
            ok = true -- 少数 .cbz 实为 RAR 包，交由阅读器识别
        else
            local n = math.min(size, 65557)
            f:seek("set", size - n)
            local tail = f:read(n) or ""
            if not tail:find("PK" .. string.char(5, 6), 1, true) then
                ok, why = false, "missing zip EOCD"
            end
        end
    end
    f:close()
    return ok, why
end

-- 扫描下载目录内有效书籍的 docHash（partialMD5）→ 路径映射；忽略临时 / 隐藏 / sidecar / .bak 备份文件。
-- opts（可选）：{ max_depth = 0|1, exclude_path = "..." }；默认扫描下载根目录两层（与本机书籍枚举口径一致）。
function kbdownload.scanDirHashes(dir, opts)
    local map = {}
    local root = dir or kbsettings.getDownloadDir()
    if type(root) ~= "string" or root == "" then return map end
    if lfs.attributes(root, "mode") ~= "directory" then return map end
    opts = opts or {}
    local max_depth = opts.max_depth
    if max_depth == nil then max_depth = 1 end
    local exclude_path = opts.exclude_path
    local function consider(path)
        if exclude_path and path == exclude_path then return end
        local ok, valid = pcall(kbdownload.is_valid_file, path)
        if not ok or not valid then return end
        local ok_h, hash = pcall(util.partialMD5, path)
        if ok_h and type(hash) == "string" and hash ~= "" then
            hash = hash:lower()
            -- 按排序后的路径序遍历，首次命中的路径保持稳定（确定性优先，避免后覆盖前导致 donor 漂移）
            if not map[hash] then map[hash] = path end
        end
    end
    local function walk(d, depth)
        local ok, iter, state = pcall(lfs.dir, d)
        if not ok then return end
        local names = {}
        for name in iter, state do
            if name ~= "." and name ~= ".." and name:sub(1, 1) ~= "."
                and not name:match("%.part$") and not name:match("%.tmp$")
                and not name:match("%.sdr$") and not name:match("%.bak$") then
                names[#names + 1] = name
            end
        end
        -- 按名称排序遍历，保证同哈希多文件时无 scope_dir 全局去重结果确定（D-79）
        table.sort(names)
        for _, name in ipairs(names) do
            local full = d .. "/" .. name
            local attr = lfs.attributes(full)
            if attr then
                if attr.mode == "file" then
                    consider(full)
                elseif attr.mode == "directory" and depth < max_depth then
                    walk(full, depth + 1)
                end
            end
        end
    end
    walk(root, 0)
    return map
end

-- FR-26 / B-04 docHash 去重：下载完成后若本机已有其它同哈希的有效文件，删除刚下载的重复文件，
-- 复用既有路径打开/共用进度。返回 kept_path, hash, duplicated(bool)；无法计算哈希时原样返回。
-- scope_dir（可选）：传入时仅在该系列目录内去重，不跨系列目录复用或删除；不传维持扫描下载根旧行为。
function kbdownload.dedupeByHash(new_path, scope_dir)
    local ok, hash = pcall(util.partialMD5, new_path)
    if not ok or type(hash) ~= "string" or hash == "" then return new_path, nil, false end
    hash = hash:lower()
    if scope_dir ~= nil then
        if type(scope_dir) ~= "string" or scope_dir == "" then
            return new_path, hash, false
        end
        local map = kbdownload.scanDirHashes(scope_dir, { max_depth = 0, exclude_path = new_path })
        local existing = map[hash]
        if existing and existing ~= new_path then
            util.removeFile(new_path)
            return existing, hash, true
        end
        return new_path, hash, false
    end
    local map = kbdownload.scanDirHashes(nil, { exclude_path = new_path })
    local existing = map[hash]
    if existing and existing ~= new_path then
        util.removeFile(new_path)
        return existing, hash, true
    end
    return new_path, hash, false
end

local function close_file(f)
    if not f then return true end
    local fok, ferr = f:flush()
    local cok, cerr = f:close()
    if not fok then return nil, ferr or "flush failed" end
    if not cok then return nil, cerr or "close failed" end
    return true
end

-- 把已写完的临时文件 tmp 落到 dest_path，覆盖同名旧文件时**不先删旧文件**：
--   1) 直接 os.rename（POSIX 上原子覆盖，最常见路径）；
--   2) 平台不支持覆盖已存在文件时，先把旧文件改名为 <dest>.bak 备份，再 rename 临时文件；
--      rename 成功 → 删除 .bak；rename 仍失败 → 把 .bak 改回原名，保证旧书不丢。
-- 返回 true 或 nil, err（失败时 dest_path 保持旧内容或已被还原；调用方负责清理 tmp）
function kbdownload.replaceFile(tmp, dest_path)
    local renamed, rerr = os.rename(tmp, dest_path)
    if renamed then return true end
    if not util.pathExists(dest_path) then
        return nil, rerr
    end
    local bak = dest_path .. ".bak"
    local backed = os.rename(dest_path, bak)
    if not backed then
        -- 上次异常中断残留的 .bak 会挡住改名；它不是当前有效文件，清掉后重试一次
        if util.pathExists(bak) then
            util.removeFile(bak)
            backed = os.rename(dest_path, bak)
        end
    end
    if not backed then
        logger.warn("KavitaBooks: backup old file failed", dest_path, rerr)
        return nil, rerr
    end
    local ok2, rerr2 = os.rename(tmp, dest_path)
    if ok2 then
        util.removeFile(bak)
        return true
    end
    local restored = os.rename(bak, dest_path)
    if not restored then
        logger.warn("KavitaBooks: restore backup failed", bak, dest_path)
    end
    return nil, rerr2 or rerr
end

-- 书籍下载输入轮询最小间隔（秒）：与进度节流（128 KB / 0.2s）解耦，保证慢速下载也能迅速响应取消
local POLL_INTERVAL_SEC = 0.03

-- 下载 remote_url 到 dest_path（dir_path 可省略，用于确保目录存在）
-- on_progress（可选）：节流回调 on_progress(written_bytes)；
-- on_poll（可选）：高频轻量轮询回调 on_poll()（约每 30ms 调用一次，用于排空输入队列）；
--   任一回调返回 false 表示用户取消 → 中断传输、删除 .part、返回 nil, "cancelled"
-- 返回 true, response_headers 或 nil, err（失败/取消都会清理 .part 临时文件）
function kbdownload.to_file(remote_url, dest_path, dir_path, on_progress, on_poll)
    if not remote_url or remote_url == "" then
        return nil, _("下载地址为空")
    end
    local dir = dir_path or util.splitFilePathName(dest_path)
    util.makePath(dir)
    local tmp = dest_path .. ".part"
    local f, ferr = io.open(tmp, "wb")
    if not f then
        return nil, _("无法写入文件：") .. tostring(ferr)
    end

    -- 漫画 PDF 常有几百 MB，总超时放宽到 6 小时；单次阻塞 30 秒
    local block_timeout, total_timeout = socketutil:set_timeout(30, 6 * 3600)
    logger.info("KavitaBooks: download start", dest_path, KBClient.sanitizeUrl(remote_url))
    local written = 0
    local last_report = 0
    local last_time = 0
    local last_poll = 0
    local cancelled = false
    local too_large = false
    local sink = function(chunk, err)
        if cancelled then
            return nil, "cancelled"
        end
        if chunk then
            local wok, werr = f:write(chunk)
            if not wok then
                return nil, werr or "write failed"
            end
            written = written + #chunk
            if written > kbdownload.MAX_BOOK_BYTES then
                too_large = true
                return nil, "response too large"
            end
            if on_poll or on_progress then
                local now = socket.gettime and socket.gettime() or os.time()
                if on_poll and (now - last_poll) >= POLL_INTERVAL_SEC then
                    last_poll = now
                    local okp, res = pcall(on_poll)
                    if not okp then
                        logger.warn("KavitaBooks: poll callback error", res)
                    elseif res == false then
                        cancelled = true
                    end
                end
                if not cancelled and on_progress and (written - last_report >= 131072 or (now - last_time) >= 0.2) then
                    last_report = written
                    last_time = now
                    local okp, res = pcall(on_progress, written)
                    if not okp then
                        logger.warn("KavitaBooks: progress callback error", res)
                    elseif res == false then
                        cancelled = true
                    end
                end
            end
            if cancelled then
                return nil, "cancelled"
            end
            return 1
        end
        return 1
    end
    local ok, code, headers, status = pcall(getClient().request, getClient(), {
        url = remote_url,
        method = "GET",
        headers = { ["Accept-Encoding"] = "identity" },
        sink = sink,
    })
    socketutil:reset_timeout()
    if ok and on_progress and written > 0 and not cancelled then
        local okp, res = pcall(on_progress, written)
        if okp and res == false then
            cancelled = true
        end
    end

    -- 关键：先 flush + close 把文件缓冲落盘，再 rename / 校验。
    -- 否则末尾的缓冲（约几 KB）没写入磁盘，刚下载的 PDF 会缺 startxref、
    -- CBZ/EPUB 会缺 zip 目录结尾，KOReader 打开时直接报格式错误。
    local closed, close_err = close_file(f)
    f = nil
    if not closed then
        logger.warn("KavitaBooks: download close failed", dest_path, close_err)
        ok = false
        code = close_err
        status = nil
    end

    if ok and code == 200 and not cancelled and not too_large then
        local ext = dest_path:match("%.([^./]+)$")
        local valid, why = kbdownload.is_valid_file(tmp, ext)
        if not valid then
            logger.warn("KavitaBooks: download invalid after transfer", dest_path, why, written)
            util.removeFile(tmp)
            return nil, _("下载文件不完整（") .. tostring(why or "invalid") .. "）"
        end
        -- 覆盖旧文件走 kbdownload.replaceFile：平台不支持 rename 覆盖时先备份成 .bak，
        -- 二次失败会把 .bak 改回原名，旧书不会丢（不再「先删旧文件再重试」）。
        local renamed, rerr = kbdownload.replaceFile(tmp, dest_path)
        if renamed then
            return true, headers
        end
        util.removeFile(tmp)
        return nil, _("保存文件失败：") .. tostring(rerr)
    end

    util.removeFile(tmp)
    if too_large then
        logger.warn("KavitaBooks: download too large", dest_path, written)
        return nil, _("下载文件过大（超过 2 GB）")
    end
    if cancelled then
        logger.info("KavitaBooks: download cancelled", dest_path)
        return nil, "cancelled"
    end
    if ok then
        local err = KBClient.describe_error(code, block_timeout, total_timeout)
            or (type(code) == "number" and ("HTTP " .. tostring(code)))
            or tostring(code)
        if status then
            err = tostring(err) .. " " .. tostring(status)
        end
        logger.warn("KavitaBooks: download failed", code, status)
        return nil, err
    else
        logger.warn("KavitaBooks: download pcall error", code)
        return nil, tostring(code)
    end
end

------------------------------------------------------------------------
-- 通用 OPDS：Content-Disposition 文件名解析 + 流式下载后命名（FR-18）
-- 优先级：filename*（RFC 5987 UTF-8）→ filename= → 回退 title + 按 link type 推断扩展名
------------------------------------------------------------------------

local function percent_decode(s)
    return (s:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end))
end

local function latin1_to_utf8(s)
    return (s:gsub("[\128-\255]", function(c)
        local b = string.byte(c)
        return string.char(0xC0 + math.floor(b / 64), 0x80 + b % 64)
    end))
end

local function decode_ext_value(raw)
    if type(raw) ~= "string" then return nil end
    local q1 = raw:find("'", 1, true)
    local q2 = q1 and raw:find("'", q1 + 1, true)
    if not q1 or not q2 then return nil end
    local charset = raw:sub(1, q1 - 1):lower():gsub("^%s+", ""):gsub("%s+$", "")
    local encoded = raw:sub(q2 + 1)
    local decoded = percent_decode(encoded)
    if charset == "" or charset == "utf-8" or charset == "utf8" then
        return decoded
    elseif charset == "iso-8859-1" or charset == "latin1" or charset == "iso8859-1" then
        return latin1_to_utf8(decoded)
    end
    return nil
end

-- 解析 Content-Disposition，返回文件名或 nil
function kbdownload.parseContentDisposition(header)
    if type(header) ~= "string" or header == "" then return nil end
    local semi = header:find(";", 1, true)
    if not semi then return nil end
    local params = header:sub(semi + 1)
    local plain, star
    local pos = 1
    while pos <= #params do
        local ks, ke, key = params:find("([%w_%-%*]+)%s*=", pos)
        if not ks then break end
        local vstart = ke + 1
        while params:sub(vstart, vstart) == " " or params:sub(vstart, vstart) == "\t" do
            vstart = vstart + 1
        end
        local value
        local c = params:sub(vstart, vstart)
        if c == '"' then
            local i = vstart + 1
            local buf = {}
            while i <= #params do
                local ch = params:sub(i, i)
                if ch == "\\" and i < #params then
                    buf[#buf + 1] = params:sub(i + 1, i + 1)
                    i = i + 2
                elseif ch == '"' then
                    break
                else
                    buf[#buf + 1] = ch
                    i = i + 1
                end
            end
            value = table.concat(buf)
            pos = i + 1
        else
            local next_semi = params:find(";", vstart, true) or (#params + 1)
            value = params:sub(vstart, next_semi - 1):gsub("%s+$", "")
            pos = next_semi + 1
        end
        local lkey = key:lower()
        if lkey == "filename*" then
            local decoded = decode_ext_value(value)
            if decoded and decoded ~= "" then star = decoded end
        elseif lkey == "filename" and plain == nil then
            local v = value:gsub("^%s+", ""):gsub("%s+$", "")
            if v ~= "" then plain = v end
        end
    end
    if star and star ~= "" then return star end
    if plain and plain ~= "" then return plain end
    return nil
end

local function truncate_utf8(name, max_bytes)
    if #name <= max_bytes then return name end
    local ext = name:match("(%.[^.]*)$") or ""
    if #ext > 10 or ext:find("[^%w%+%-%.]") then ext = "" end
    local base = ext ~= "" and name:sub(1, #name - #ext) or name
    local limit = max_bytes - #ext
    local i, cut = 1, 0
    while i <= #base do
        local b = base:byte(i)
        local len = 1
        if b >= 0xF0 then len = 4
        elseif b >= 0xE0 then len = 3
        elseif b >= 0xC0 then len = 2 end
        if i + len - 1 > limit then break end
        cut = i + len - 1
        i = i + len
    end
    return base:sub(1, cut) .. ext
end

-- 清洗文件名：去掉路径分隔符与控制字符，保留中文/空格/特殊字符，确保带正确扩展名
function kbdownload.sanitizeFilename(raw, fallback_ext)
    local name = tostring(raw or "")
    name = name:gsub("[%z\1-\31\127]", "")
    name = name:gsub("[/\\]", "_")
    name = name:gsub("^%s+", ""):gsub("%s+$", "")
    name = name:gsub("^%.+", "")
    name = name:gsub("^%s+", ""):gsub("%s+$", "")
    if name == "" or name == "." or name == ".." then name = "book" end
    local ext = tostring(fallback_ext or ""):lower():gsub("[^%w]", "")
    if ext ~= "" then
        local lower = name:lower()
        if not lower:match("%." .. ext .. "$") then
            local base, suf = name:match("^(.*)(%.[^%.]+)$")
            if base and suf and #suf <= 8 and not suf:find("[^%w%+%-%._]") then
                name = base .. "." .. ext
            else
                name = name .. "." .. ext
            end
        end
    end
    return truncate_utf8(name, 180)
end

local function responseHeader(headers, name)
    if type(headers) ~= "table" then return nil end
    local want = name:lower()
    for k, v in pairs(headers) do
        if tostring(k):lower() == want then return v end
    end
    return nil
end

-- 通用 OPDS 下载：先流式写入临时 .part，再按 Content-Disposition / fallback_title 命名
-- on_poll（可选）：高频轻量轮询回调（约每 30ms 调用一次），返回 false 中断下载
-- 返回 dest_path, filename, response_headers；失败返回 nil, err
function kbdownload.download_book(remote_url, dir_path, fallback_title, ext, on_progress, on_poll)
    if not remote_url or remote_url == "" then
        return nil, _("下载地址为空")
    end
    if not dir_path or dir_path == "" then
        return nil, _("下载目录为空")
    end
    ext = tostring(ext or ""):lower()
    util.makePath(dir_path)
    local rand = tostring(math.random(100000, 999999))
    local tmp = dir_path .. "/.kbdl_" .. tostring(os.time()) .. "_" .. rand .. ".part"
    local f, ferr = io.open(tmp, "wb")
    if not f then
        return nil, _("无法写入文件：") .. tostring(ferr)
    end
    local block_timeout, total_timeout = socketutil:set_timeout(30, 6 * 3600)
    local source_type = kbsettings.getBookSourceType and kbsettings.getBookSourceType() or "kavita"
    logger.info("KavitaBooks: remote download start", source_type, KBClient.sanitizeUrl(remote_url))
    local written = 0
    local last_report = 0
    local last_time = 0
    local last_poll = 0
    local cancelled = false
    local too_large = false
    local write_err
    local sink = function(chunk, err)
        if cancelled then return nil, "cancelled" end
        if chunk then
            local wok, werr = f:write(chunk)
            if not wok then
                write_err = werr or "write failed"
                return nil, write_err
            end
            written = written + #chunk
            if written > kbdownload.MAX_BOOK_BYTES then
                too_large = true
                return nil, "response too large"
            end
            if on_poll or on_progress then
                local now = socket.gettime and socket.gettime() or os.time()
                if on_poll and (now - last_poll) >= POLL_INTERVAL_SEC then
                    last_poll = now
                    local okp, res = pcall(on_poll)
                    if not okp then
                        logger.warn("KavitaBooks: poll callback error", res)
                    elseif res == false then
                        cancelled = true
                    end
                end
                if not cancelled and on_progress and (written - last_report >= 131072 or (now - last_time) >= 0.2) then
                    last_report = written
                    last_time = now
                    local okp, res = pcall(on_progress, written)
                    if not okp then
                        logger.warn("KavitaBooks: progress callback error", res)
                    elseif res == false then
                        cancelled = true
                    end
                end
            end
            if cancelled then return nil, "cancelled" end
            return 1
        end
        return 1
    end
    local headers = { ["Accept-Encoding"] = "identity" }
    if source_type == "opds" then
        for k, v in pairs(kbgopds.authHeaders(remote_url)) do headers[k] = v end
    elseif source_type == "webdav" then
        for k, v in pairs(kbwebdav.authHeaders(remote_url)) do headers[k] = v end
    end
    local ok, code, resp_headers, status = pcall(getClient().request, getClient(), {
        url = remote_url,
        method = "GET",
        headers = headers,
        sink = sink,
    })
    socketutil:reset_timeout()
    if ok and on_progress and written > 0 and not cancelled then
        local okp, res = pcall(on_progress, written)
        if okp and res == false then cancelled = true end
    end
    if f then
        local fok, ferr2 = f:flush()
        local cok, cerr = f:close()
        f = nil
        if not fok or not cok then
            write_err = write_err or ferr2 or cerr or "close failed"
            ok = false
            code = write_err
            status = nil
        end
    end
    if write_err then
        util.removeFile(tmp)
        return nil, _("写入文件失败：") .. tostring(write_err)
    end
    if too_large then
        util.removeFile(tmp)
        logger.warn("KavitaBooks: remote download too large", source_type, written)
        return nil, _("下载文件过大（超过 2 GB）")
    end
    if ok and code == 200 and not cancelled then
        local valid, why = kbdownload.is_valid_file(tmp, ext)
        if not valid then
            logger.warn("KavitaBooks: download invalid after transfer", why, written)
            util.removeFile(tmp)
            return nil, _("下载文件不完整（") .. tostring(why or "invalid") .. "）"
        end
        local header_name = kbdownload.parseContentDisposition(responseHeader(resp_headers, "content-disposition"))
        local fallback = fallback_title
        if not fallback or fallback == "" then fallback = "book" end
        local filename = kbdownload.sanitizeFilename(header_name or fallback, ext)
        local dest_path = dir_path .. "/" .. filename
        local renamed, rerr = kbdownload.replaceFile(tmp, dest_path)
        if renamed then
            logger.info("KavitaBooks: remote download saved", filename)
            return dest_path, filename, resp_headers
        end
        util.removeFile(tmp)
        return nil, _("保存文件失败：") .. tostring(rerr)
    end
    util.removeFile(tmp)
    if cancelled then
        logger.info("KavitaBooks: remote download cancelled")
        return nil, "cancelled"
    end
    if ok then
        if code == 401 then
            local label = source_type == "webdav" and "WebDAV" or "OPDS"
            return nil, label .. _(" 认证失败：请检查用户名和密码（HTTP 401）")
        elseif code == 403 then
            local label = source_type == "webdav" and "WebDAV" or "OPDS"
            return nil, label .. _(" 无权限下载：请检查账号权限（HTTP 403）")
        end
        local err = KBClient.describe_error(code, block_timeout, total_timeout)
            or (type(code) == "number" and ("HTTP " .. tostring(code)))
            or tostring(code)
        if status then err = tostring(err) .. " " .. tostring(status) end
        logger.warn("KavitaBooks: remote download failed", source_type, code, status)
        return nil, err
    else
        logger.warn("KavitaBooks: remote download pcall error", code)
        return nil, tostring(code)
    end
end

return kbdownload