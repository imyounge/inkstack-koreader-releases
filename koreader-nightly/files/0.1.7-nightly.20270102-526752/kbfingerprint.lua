--[[--
远端书籍下载指纹索引：记录下载完成时刻的服务端元数据快照与本地 partialMD5，
用于浏览在线列表时零额外请求比对云端文件是否发生变化（避免拿本地 mtime 和服务端时间直接比较导致误报）。
存储于 KOReader settings 目录（kavitabooks_fingerprints.lua），不向下载目录写入额外文件。
--]]--

local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")

local kbfingerprint = {}

local STORE_KEY = "entries"
local store
local entries_cache

local function norm_path(path)
    if type(path) ~= "string" then return nil end
    local s = path:gsub("//+", "/"):gsub("/+$", "")
    if s == "" then return nil end
    return s
end

local function trim(s)
    if type(s) ~= "string" then return nil end
    local v = s:gsub("^%s+", ""):gsub("%s+$", "")
    if v == "" then return nil end
    return v
end

local function get_store()
    if not store then
        store = LuaSettings:open(DataStorage:getSettingsDir() .. "/kavitabooks_fingerprints.lua")
    end
    return store
end

local function load_entries()
    if entries_cache ~= nil then return entries_cache end
    local raw = get_store():readSetting(STORE_KEY)
    if type(raw) == "table" then
        entries_cache = raw
    else
        entries_cache = {}
    end
    return entries_cache
end

local function flush_entries()
    local s = get_store()
    s:saveSetting(STORE_KEY, entries_cache or {})
    local ok, err = pcall(function() s:flush() end)
    if not ok then
        logger.warn("KavitaBooks: fingerprint flush failed", tostring(err))
    end
end

-- 仅用于单测重置内存缓存
function kbfingerprint.resetCache()
    store = nil
    entries_cache = nil
end

-- 大小写无关读取响应头
local function header_value(headers, name)
    if type(headers) ~= "table" or type(name) ~= "string" then return nil end
    local target = name:lower()
    for k, v in pairs(headers) do
        if type(k) == "string" and k:lower() == target then
            if type(v) == "table" then return v[1] end
            return v
        end
    end
    return nil
end

-- 归一化 ETag：去首尾空白；比较时保留弱校验标志语义一致（统一小写 W/ 前缀）
local function norm_etag(v)
    local s = trim(v)
    if not s then return nil end
    if s:sub(1, 2) == "w/" then
        s = "W/" .. s:sub(3)
    end
    return s
end

-- 解析 HTTP 日期（复用 kbwebdav.parseHttpDate，避免重复实现）
local function parse_http_date(raw)
    local s = trim(raw)
    if not s then return nil end
    local ok, kbwebdav = pcall(require, "kbwebdav")
    if ok and kbwebdav and type(kbwebdav.parseHttpDate) == "function" then
        return kbwebdav.parseHttpDate(s)
    end
    return nil
end

-- 区分「精确字节数」与「人类可读大小标签」（如 Kavita OPDS 的 "12.3 MB"）：
-- 绝不拿四舍五入的字符串大小和 Content-Length 精确字节数做相等比较，避免误报。
local function split_size(val)
    if type(val) == "number" then
        if val >= 0 and val == val then
            return math.floor(val), nil
        end
        return nil, nil
    end
    if type(val) == "string" then
        local s = trim(val)
        if not s then return nil, nil end
        if s:match("^%d+$") then
            return math.floor(tonumber(s)), nil
        end
        return nil, s
    end
    return nil, nil
end

local function extract_remote(book)
    if type(book) ~= "table" then return {} end
    local size_bytes, size_label = split_size(book.size)
    local mtime = tonumber(book.mtime)
    if mtime and (mtime ~= mtime or mtime <= 0) then
        mtime = nil
    elseif mtime then
        mtime = math.floor(mtime)
    end
    return {
        etag = norm_etag(book.etag),
        size_bytes = size_bytes,
        size_label = size_label,
        mtime = mtime,
        updated = trim(book.updated),
    }
end

local function compute_doc_hash(local_path)
    if not local_path or lfs.attributes(local_path, "mode") ~= "file" then return nil end
    local ok, h = pcall(util.partialMD5, local_path)
    if ok and type(h) == "string" and h ~= "" then
        return h:lower()
    end
    return nil
end

function kbfingerprint.get(local_path)
    local key = norm_path(local_path)
    if not key then return nil end
    local map = load_entries()
    local rec = map[key]
    return type(rec) == "table" and rec or nil
end

-- 下载完成后记录服务端指纹与本地 doc_hash。
-- 返回 record, hash_changed(bool), prev_doc_hash
function kbfingerprint.record(local_path, book, resp_headers)
    local key = norm_path(local_path)
    if not key then return nil, false, nil end
    local map = load_entries()
    local prev = type(map[key]) == "table" and map[key] or nil
    local prev_hash = prev and type(prev.doc_hash) == "string" and prev.doc_hash:lower() or nil

    local remote = extract_remote(book)
    local h_etag = norm_etag(header_value(resp_headers, "etag"))
    local h_len = header_value(resp_headers, "content-length")
    local h_size_bytes = select(1, split_size(h_len))
    local h_mtime = parse_http_date(header_value(resp_headers, "last-modified"))
    if h_mtime then h_mtime = math.floor(h_mtime) end

    local new_hash = compute_doc_hash(key)
    local rec = {
        etag = h_etag or remote.etag,
        remote_size_bytes = h_size_bytes or remote.size_bytes,
        remote_size_label = remote.size_label,
        remote_mtime = h_mtime or remote.mtime,
        remote_updated = remote.updated,
        doc_hash = new_hash,
        downloaded_at = os.time(),
    }
    -- 仅当确实有至少一项可比对字段或哈希时落盘
    if rec.etag or rec.remote_size_bytes or rec.remote_size_label or rec.remote_mtime or rec.remote_updated or rec.doc_hash then
        map[key] = rec
        flush_entries()
    end
    local hash_changed = (prev_hash ~= nil and new_hash ~= nil and prev_hash ~= new_hash)
    return rec, hash_changed, prev_hash
end

-- 比对在线条目与本地下载时记录的服务端指纹。
-- 返回 has_update(bool), reason(string)
-- 规则：
--   - 没有历史指纹（老版本已下载）→ false, "no_record"（绝不误报）
--   - ETag 同时存在时以 ETag 为权威
--   - 否则依次比对精确字节数、服务端 mtime、OPDS updated、OPDS 大小标签
function kbfingerprint.hasRemoteUpdate(local_path, remote_book)
    local rec = kbfingerprint.get(local_path)
    if not rec then return false, "no_record" end
    local remote = extract_remote(remote_book)

    if rec.etag and remote.etag then
        if rec.etag ~= remote.etag then
            return true, "etag"
        end
        return false, "etag_match"
    end
    if rec.remote_size_bytes ~= nil and remote.size_bytes ~= nil then
        if rec.remote_size_bytes ~= remote.size_bytes then
            return true, "size"
        end
    end
    if rec.remote_mtime ~= nil and remote.mtime ~= nil then
        if rec.remote_mtime ~= remote.mtime then
            return true, "mtime"
        end
    end
    if rec.remote_updated and remote.updated then
        if rec.remote_updated ~= remote.updated then
            return true, "updated"
        end
    end
    if rec.remote_size_label and remote.size_label then
        if rec.remote_size_label ~= remote.size_label then
            return true, "size_label"
        end
    end
    return false, "unchanged"
end

function kbfingerprint.remove(local_path)
    local key = norm_path(local_path)
    if not key then return false end
    local map = load_entries()
    if map[key] == nil then return false end
    map[key] = nil
    flush_entries()
    return true
end

function kbfingerprint.clear()
    entries_cache = {}
    flush_entries()
end

return kbfingerprint
