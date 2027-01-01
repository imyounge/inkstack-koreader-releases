--[[--
FR-21 配套「云端导入」入口（WebDAV 书源）
- 浏览 `<WebDAV 根>/kavita-books-sync/books/`：只收 `<docHash>.<epub|pdf|cbz>` 文件
- 元数据：`<docHash>.json`（schema 1：document/title/author/ext/size/added_at/updated_at/device/device_id）
  缺失 / 损坏 / 超限 / document 不匹配时回退展示，不让单个坏 JSON 拖垮整个列表
- 下载后用 KOReader partialMD5 复算本地文件 hash，必须等于条目 docHash；不一致删除并报错
- 不做本地导入 / 上传；非 WebDAV 书源的云同步根属后续设计（本轮不覆盖）
--]]--

local lfs = require("libs/libkoreader-lfs")
local _ = require("kbi18n")._
local logger = require("logger")
local util = require("util")
local dkjson = require("dkjson")

local kbwebdav = require("kbwebdav")
local kbsettings = require("kbsettings")
local kbdownload = require("kbdownload")

local kbcloud = {}

local SYNC_DIR = "kavita-books-sync"
local BOOKS_DIR = SYNC_DIR .. "/books"
local MAX_JSON_BYTES = 64 * 1024
local BOOK_EXTS = { epub = true, pdf = true, cbz = true }

-- FR-26：云端导入走独立「云同步 profile」，不再依赖当前书源是否为 WebDAV。
local CLOUD_OPTS = { profile = kbwebdav.PROFILE_CLOUD }

-- 下载中（防重复点击）；仅内存态
local inflight = {}
-- 测试钩子：暴露 inflight 表供单测预置下载中状态（运行时不写）
kbcloud._inflight = inflight
-- 本地 docHash → 本地路径 缓存；下载/删除后失效
local local_hash_cache = nil

local function safe_component(text, fallback, limit)
    local root = kbsettings.getDownloadDir()
    local s = util.getSafeFilename(tostring(text or ""), root, limit or 100) or ""
    s = s:gsub("^%s+", ""):gsub("[%s%.]+$", "")
    if s == "" or s == "." or s == ".." then return fallback end
    if s:sub(1, 1) == "." then s = "_" .. s:sub(2) end
    return s
end

-- 把 added_at / updated_at 归一化为 unix 秒；不合法返回 nil（排序排最后）
-- 支持无时区（延续旧行为：按本地时区解释）、结尾 Z（UTC+0）与 ±HH:MM / ±HHMM 偏移；
-- 末尾小数秒会被忽略（只保留整秒），无法识别的时间后缀返回 nil。
local function normalize_time(v)
    if type(v) == "number" and v == v and v >= 0 then
        return math.floor(v)
    end
    if type(v) ~= "string" then return nil end
    local s = v:gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then return nil end
    local num = tonumber(s)
    if num and num == num and num >= 0 then return math.floor(num) end
    local y, mo, d, h, mi, sec, rest = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt ](%d%d):(%d%d):(%d%d)(.*)$")
    if not y then return nil end
    y, mo, d, h, mi, sec = tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(sec)
    if not y or not mo or not d or mo < 1 or mo > 12 or d < 1 or d > 31 then return nil end
    rest = rest:gsub("%s+$", "")
    if rest ~= "" and rest:sub(1, 1) == "." then
        local after_fraction = rest:match("^%.%d+(.*)$")
        if not after_fraction then return nil end
        rest = after_fraction
    end
    local offset = 0
    if rest ~= "" then
        if rest == "Z" or rest == "z" then
            offset = 0
        else
            local sign, tz_h, tz_m = rest:match("^([+%-])(%d%d):?(%d%d)$")
            if not sign then return nil end
            tz_h, tz_m = tonumber(tz_h), tonumber(tz_m)
            if not tz_h or not tz_m or tz_h > 23 or tz_m > 59 then return nil end
            offset = (sign == "+" and 1 or -1) * (tz_h * 3600 + tz_m * 60)
        end
    end
    local wall = os.time{ year = y, month = mo, day = d, hour = h or 0, min = mi or 0, sec = sec or 0, isdst = false }
    if not wall then return nil end
    wall = tonumber(wall)
    if rest == "" then
        -- 无时区：保持历史兼容，按本地时区解释墙上时间
        return wall
    end
    -- 带时区：先把本地时区墙钟时间还原为「同一墙钟的 UTC 纪元」，再减去输入偏移
    local utc_as_local = os.time(os.date("!*t", wall))
    if utc_as_local then
        wall = wall - (utc_as_local - wall)
    end
    return wall - offset
end

-- 匹配云端书文件名；返回 docHash（小写）、扩展名（小写）或 nil
-- 文件名：32 位小写十六进制 docHash + 扩展名（epub/pdf/cbz，大小写不敏感）
function kbcloud.bookNameMatch(name)
    if type(name) ~= "string" or name == "" then return nil end
    if kbwebdav.isJunkName(name, false) then return nil end
    local hash, ext = name:match("^([0-9a-f]+)%.([%a]+)$")
    if not hash or #hash ~= 32 then return nil end
    ext = ext:lower()
    if not BOOK_EXTS[ext] then return nil end
    return hash, ext
end

-- 解析并校验元数据 JSON；返回 record 或 nil, reason
-- record: { title, author, ext, size, added_at, updated_at, meta_ok = true }
function kbcloud.parseMetadata(body, expected_doc)
    if type(body) ~= "string" or body == "" then return nil, "empty" end
    if #body > MAX_JSON_BYTES then return nil, "too_large" end
    local ok, obj = pcall(dkjson.decode, body)
    if not ok or type(obj) ~= "table" then return nil, "bad_json" end
    if obj.schema ~= 1 then return nil, "bad_schema" end
    local doc = type(obj.document) == "string" and obj.document:lower() or ""
    if doc ~= tostring(expected_doc or ""):lower() then return nil, "document_mismatch" end
    if #doc ~= 32 or doc:match("^[0-9a-f]+$") == nil then return nil, "bad_document" end
    local title = type(obj.title) == "string" and obj.title:gsub("^%s+", ""):gsub("%s+$", "") or ""
    local author = type(obj.author) == "string" and obj.author:gsub("^%s+", ""):gsub("%s+$", "") or ""
    local ext = type(obj.ext) == "string" and obj.ext:lower():gsub("[^%w]", "") or ""
    local size = type(obj.size) == "number" and obj.size == obj.size and obj.size >= 0 and math.floor(obj.size) or nil
    local added_at = normalize_time(obj.added_at)
    local updated_at = normalize_time(obj.updated_at)
    return {
        title = title,
        author = author,
        ext = ext,
        size = size,
        added_at = added_at,
        updated_at = updated_at,
        meta_ok = true,
    }, nil
end

local function fallback_record(docHash, ext, source_size)
    return {
        title = docHash:sub(1, 8),
        author = _("未知作者"),
        ext = ext,
        size = source_size,
        added_at = nil,
        updated_at = nil,
        meta_ok = false,
        meta_missing = true,
    }
end

-- 读取单个条目对应的 `<docHash>.json`；失败回退（不抛错、不中断列表）
local function load_metadata(docHash, ext, source_size)
    local rel = BOOKS_DIR .. "/" .. docHash .. ".json"
    local body, _headers, code, err = kbwebdav.getPath(rel, {
        profile = kbwebdav.PROFILE_CLOUD,
        max_bytes = MAX_JSON_BYTES,
        block_timeout = 15,
        total_timeout = 30,
    })
    if err then
        logger.warn("KavitaBooks: cloud meta request failed", docHash:sub(1, 8), tostring(err))
        return fallback_record(docHash, ext, source_size)
    end
    if code == 404 then
        return fallback_record(docHash, ext, source_size)
    end
    if code ~= 200 then
        logger.warn("KavitaBooks: cloud meta http", docHash:sub(1, 8), tostring(code))
        return fallback_record(docHash, ext, source_size)
    end
    local record, why = kbcloud.parseMetadata(body, docHash)
    if not record then
        logger.warn("KavitaBooks: cloud meta invalid, ignored", docHash:sub(1, 8), tostring(why))
        return fallback_record(docHash, ext, source_size)
    end
    -- JSON 里的扩展名与文件名不一致时以文件名为准（打开按扩展名识别）
    record.ext = ext
    return record
end

-- 拉取云端 books/ 目录条目；返回 items, err, code, headers
-- 404 视为空列表；401/403 与网络/XML 错误返回 err（中文提示由调用方展示）
function kbcloud.listRemoteBooks(opts)
    opts = opts or {}
    local entries, err, code, headers = kbwebdav.propfindPath(BOOKS_DIR, 1, CLOUD_OPTS)
    if not entries then
        if code == 404 then
            return {}, nil, 404, headers
        end
        return nil, err or _("无法读取云同步目录"), code, headers
    end
    local items = {}
    local seen = {}
    for _, e in ipairs(entries) do
        if e and not e.is_dir and e.relpath and not seen[e.relpath] then
            seen[e.relpath] = true
            local hash, ext = kbcloud.bookNameMatch(e.name)
            if hash and BOOK_EXTS[ext] then
                local meta = load_metadata(hash, ext, e.size)
                items[#items + 1] = {
                    doc_hash = hash,
                    ext = ext,
                    filename = e.name,
                    relpath = e.relpath,
                    url = e.url or kbwebdav.fileUrl(e.relpath, CLOUD_OPTS),
                    source_size = e.size,
                    title = meta.title ~= "" and meta.title or hash:sub(1, 8),
                    author = meta.author ~= "" and meta.author or _("未知作者"),
                    size = meta.size or e.size,
                    added_at = meta.added_at,
                    updated_at = meta.updated_at,
                    meta_ok = meta.meta_ok,
                    meta_missing = meta.meta_missing and true or false,
                    mtime = e.mtime,
                }
            end
        end
    end
    -- 排序：updated_at 降序（缺失排最后），其次书名升序，最后 docHash 稳定兜底
    table.sort(items, function(a, b)
        local ta, tb = a.updated_at, b.updated_at
        if ta and tb then
            if ta ~= tb then return ta > tb end
        elseif ta then
            return true
        elseif tb then
            return false
        end
        local na, nb = a.title or "", b.title or ""
        if na ~= nb then return na < nb end
        return a.doc_hash < b.doc_hash
    end)
    return items, nil, code, headers
end

-- 云端导入书籍在本机的存放目录（下载根目录下的固定子目录）
function kbcloud.cloudLocalDir()
    return kbsettings.getDownloadDir() .. "/" .. safe_component("云端导入", "KavitaCloud", 100)
end

-- 扫描本机云端导入目录，返回 docHash → 本地路径 映射（忽略 .part/.tmp/隐藏/.sdr/.bak）
function kbcloud.scanLocalHashes(force)
    if local_hash_cache and not force then return local_hash_cache end
    local map = {}
    local dir = kbcloud.cloudLocalDir()
    local mode = lfs.attributes(dir, "mode")
    if mode ~= "directory" then
        local_hash_cache = map
        return map
    end
    local ok, iter, state = pcall(lfs.dir, dir)
    if not ok then
        local_hash_cache = map
        return map
    end
    for name in iter, state do
        if name ~= "." and name ~= ".." and name:sub(1, 1) ~= "."
            and not name:match("%.part$") and not name:match("%.tmp$")
            and not name:match("%.sdr$") and not name:match("%.bak$") then
            local full = dir .. "/" .. name
            if lfs.attributes(full, "mode") == "file" then
                local hash
                local ok_h, res = pcall(util.partialMD5, full)
                if ok_h and type(res) == "string" and res ~= "" then
                    hash = res:lower()
                end
                if hash then
                    map[hash] = full
                end
            end
        end
    end
    local_hash_cache = map
    return map
end

function kbcloud.findLocalPath(docHash)
    local map = kbcloud.scanLocalHashes(false)
    return map[tostring(docHash or ""):lower()]
end

-- FR-26：本机已有同 docHash 的有效文件时返回其路径（下载前直接复用，不发下载请求）。
function kbcloud.findLocalValidPath(docHash)
    local path = kbcloud.findLocalPath(docHash)
    if not path then return nil end
    local valid, _why = kbdownload.is_valid_file(path, nil)
    if valid then return path end
    return nil
end

function kbcloud.isDownloading(docHash)
    return inflight[tostring(docHash or ""):lower()] == true
end

-- 下载云端条目到本机；成功返回 path, filename；失败返回 nil, err
-- 下载完成后复算 partialMD5 与 docHash 比对，不一致删除文件并报错
function kbcloud.downloadBook(plugin, entry, opts)
    opts = opts or {}
    local docHash = tostring(entry.doc_hash or ""):lower()
    if docHash == "" then return nil, _("条目缺少文档哈希") end
    if kbcloud.isDownloading(docHash) then return nil, _("正在下载，请稍候") end
    -- FR-26 docHash 去重：本机已有同哈希有效文件时直接复用，不发下载请求、不新增文件。
    local existing = kbcloud.findLocalValidPath(docHash)
    if existing then
        local filename = existing:match("([^/]+)$") or entry.filename
        return existing, filename
    end
    if not entry.url or entry.url == "" then return nil, _("这本书没有可下载的地址") end
    local dir = kbcloud.cloudLocalDir()

    local fallback_title = entry.title or entry.doc_hash:sub(1, 8)
    local ext = entry.ext or "epub"

    inflight[docHash] = true
    -- download_book 成功返回 path, filename, resp_headers；失败返回 nil, err_msg
    local path, filename, resp_headers, err_msg
    local ok_run, run_err = pcall(function()
        local r1, r2, r3 = kbdownload.download_book(
            entry.url, dir, fallback_title, ext, opts.on_progress, opts.on_poll)
        if r1 then
            path, filename, resp_headers = r1, r2, r3
        else
            err_msg = r2
        end
    end)
    inflight[docHash] = nil

    if not ok_run then
        logger.warn("KavitaBooks: cloud download pcall error", tostring(run_err))
        return nil, tostring(run_err)
    end
    if not path then
        return nil, err_msg or _("下载失败")
    end

    -- 完整性 + docHash 一致性校验
    local valid, why = kbdownload.is_valid_file(path, ext)
    if not valid then
        logger.warn("KavitaBooks: cloud downloaded file invalid", why)
        util.removeFile(path)
        kbcloud.scanLocalHashes(true)
        return nil, _("下载文件不完整（") .. tostring(why or "invalid") .. "）"
    end
    local hash
    local ok_h, res = pcall(util.partialMD5, path)
    if ok_h and type(res) == "string" and res ~= "" then
        hash = res:lower()
    end
    if hash ~= docHash then
        logger.warn("KavitaBooks: cloud hash mismatch", docHash:sub(1, 8), hash and hash:sub(1, 8) or "nil")
        util.removeFile(path)
        kbcloud.scanLocalHashes(true)
        return nil, _("文件校验不一致，已取消")
    end
    kbcloud.scanLocalHashes(true)
    return path, filename
end

-- 本地记录失效（删除本机文件后调用）
function kbcloud.invalidateLocalCache()
    local_hash_cache = nil
end

return kbcloud
