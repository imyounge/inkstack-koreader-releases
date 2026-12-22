--[[--
WebDAV 进度文件协议 v1 客户端（D-27 / FR-19）
- 路径：<WebDAV 根>/kavita-books-sync/progress/<docHash>.json
- docHash = KOReader partialMD5
- JSON：{schema=1, document, progress(xpointer/page), percentage, device="KOReader", device_id, updated_at}
- 读：GET（404=无记录；损坏/schema 校验失败按无记录并记日志）；响应上限 16 MB
- 写：读 ETag → PUT 带 If-Match / 不存在用 If-None-Match:*；412 重读按 updated_at 新者胜（等于不重试）重试≤2；
      写后回读校验（兼容忽略条件头的服务端），不一致按 updated_at 规则重试≤2；MKCOL 自动建目录
- 阅读集成：进度源跟随且书源 WebDAV → 打开拉取合并；阅读中防抖推送 + 退出/挂起推送；串行队列防乱序
--]]--

local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local logger = require("logger")
local i18n = require("kbi18n")
local _ = i18n._
local T = i18n.T
local dkjson = require("dkjson")
local url = require("socket.url")

local kbwebdav = require("kbwebdav")
local kbsettings = require("kbsettings")

local kbwebdavsync = {}

local SYNC_DIR = "kavita-books-sync"
local PROGRESS_DIR = SYNC_DIR .. "/progress"
local MAX_FILE_BYTES = 8 * 1024
local MAX_RESPONSE_BYTES = 16 * 1024 * 1024
local MAX_RETRIES = 2
local PUSH_DEBOUNCE = 10
local PUSH_RETRY_DELAY = 30
local MAX_QUEUE = 100
local MAX_META = 500

local store
local runtime = {
    inflight = false,
    push_task = nil,
    retry_task = nil,
    push_timer_key = nil,
    applying = false,
    applying_timer = nil,
    state = nil, -- 当前阅读会话：{doc_hash, file, baseline, pull_done, plugin}
}

local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_valid_doc_hash(h)
    return type(h) == "string" and #h >= 16 and #h <= 128 and h:match("^[%x]+$") ~= nil
end

local function random_uuid()
    local bytes = {}
    local f = io.open("/dev/urandom", "rb")
    if f then
        for i = 1, 16 do
            local b = f:read(1)
            bytes[i] = b and string.byte(b) or math.random(0, 255)
        end
        f:close()
    else
        math.randomseed(os.time() + math.floor((os.clock() * 1000000) % 1000000))
        for i = 1, 16 do bytes[i] = math.random(0, 255) end
    end
    -- RFC 4122 version 4 / variant 10xx
    bytes[7] = (bytes[7] % 16) + 0x40
    bytes[9] = (bytes[9] % 64) + 0x80
    local hex = {}
    for i = 1, 16 do hex[i] = string.format("%02x", bytes[i]) end
    local s = table.concat(hex)
    return s:sub(1, 8) .. "-" .. s:sub(9, 12) .. "-" .. s:sub(13, 16) .. "-" .. s:sub(17, 20) .. "-" .. s:sub(21, 32)
end

local function getStore()
    if not store then
        store = LuaSettings:open(DataStorage:getSettingsDir() .. "/kavitabooks_webdav_sync.lua")
        local id = store:readSetting("device_id")
        if type(id) ~= "string" or not id:match("^[%x%-]+$") or #id ~= 36 then
            id = random_uuid()
            store:saveSetting("device_id", id)
            store:flush()
        end
    end
    return store
end

function kbwebdavsync.resetClient()
    local UIManager = package.loaded["ui/uimanager"]
    if UIManager then
        if runtime.push_reminder then UIManager:unschedule(runtime.push_reminder) end
        if runtime.retry_reminder then UIManager:unschedule(runtime.retry_reminder) end
        if runtime.apply_reminder then UIManager:unschedule(runtime.apply_reminder) end
    end
    runtime.inflight = false
    runtime.push_reminder = nil
    runtime.retry_reminder = nil
    runtime.apply_reminder = nil
    runtime.applying = false
    runtime.state = nil
end

function kbwebdavsync.getDeviceId()
    return getStore():readSetting("device_id")
end

function kbwebdavsync.isEnabled()
    return kbsettings.getProgressSyncMode() == "webdav"
end

function kbwebdavsync.progressRelPath(docHash)
    docHash = tostring(docHash or ""):lower()
    if not is_valid_doc_hash(docHash) then return nil end
    return PROGRESS_DIR .. "/" .. docHash .. ".json"
end

function kbwebdavsync.roundPercent(p)
    p = tonumber(p)
    if not p or p ~= p then return nil end
    if p < 0 then p = 0 elseif p > 1 then p = 1 end
    return math.floor(p * 10000) / 10000
end

local function copy_progress_fields(r)
    if type(r) ~= "table" then return nil end
    return {
        schema = 1,
        document = tostring(r.document or ""):lower(),
        progress = tostring(r.progress or ""),
        percentage = tonumber(r.percentage) or 0,
        updated_at = tonumber(r.updated_at) or 0,
        device = type(r.device) == "string" and r.device or "",
        device_id = type(r.device_id) == "string" and r.device_id or "",
    }
end

-- 编码为协议 v1 JSON；返回 json, record, err
function kbwebdavsync.encodeRecord(docHash, progress, percentage, updated_at, opts)
    opts = opts or {}
    docHash = tostring(docHash or ""):lower()
    if not is_valid_doc_hash(docHash) then return nil, nil, "invalid document hash" end
    if progress == nil then return nil, nil, "missing progress" end
    local pstr = tostring(progress)
    if pstr == "" or #pstr > 4096 then return nil, nil, "invalid progress" end
    local pct = kbwebdavsync.roundPercent(percentage)
    if pct == nil then return nil, nil, "invalid percentage" end
    local ua = tonumber(updated_at)
    if not ua or ua < 0 then return nil, nil, "invalid updated_at" end
    ua = math.floor(ua)
    local device_id = opts.device_id or kbwebdavsync.getDeviceId()
    if type(device_id) ~= "string" or device_id == "" or #device_id > 128 then
        return nil, nil, "invalid device_id"
    end
    local rec = {
        schema = 1,
        document = docHash,
        progress = pstr,
        percentage = pct,
        device = opts.device or "KOReader",
        device_id = device_id,
        updated_at = ua,
    }
    local ok, json = pcall(dkjson.encode, rec)
    if not ok or type(json) ~= "string" then return nil, nil, "json encode failed" end
    if #json > MAX_FILE_BYTES then return nil, nil, "progress file too large" end
    return json, rec, nil
end

-- 解码并校验协议 v1 JSON；无效返回 nil, reason（不抛错）
function kbwebdavsync.decodeRecord(body, expected_doc)
    if type(body) ~= "string" or body == "" then return nil, "empty" end
    if #body > MAX_FILE_BYTES then return nil, "too_large" end
    local ok, obj = pcall(dkjson.decode, body)
    if not ok or type(obj) ~= "table" then return nil, "bad_json" end
    if obj.schema ~= 1 then return nil, "bad_schema" end
    if type(obj.document) ~= "string" or obj.document:lower() ~= tostring(expected_doc or ""):lower() then
        return nil, "document_mismatch"
    end
    if not is_valid_doc_hash(obj.document) then return nil, "bad_document" end
    if obj.progress == nil or (type(obj.progress) ~= "string" and type(obj.progress) ~= "number") then
        return nil, "bad_progress"
    end
    local pstr = tostring(obj.progress)
    if pstr == "" or #pstr > 4096 then return nil, "bad_progress" end
    if type(obj.percentage) ~= "number" or obj.percentage ~= obj.percentage then
        return nil, "bad_percentage"
    end
    if obj.percentage < 0 or obj.percentage > 1 then return nil, "bad_percentage" end
    if type(obj.updated_at) ~= "number" or obj.updated_at ~= obj.updated_at or obj.updated_at < 0 then
        return nil, "bad_updated_at"
    end
    if type(obj.device) ~= "string" or obj.device == "" or #obj.device > 64 then return nil, "bad_device" end
    if type(obj.device_id) ~= "string" or obj.device_id == "" or #obj.device_id > 128 then
        return nil, "bad_device_id"
    end
    return {
        schema = 1,
        document = obj.document:lower(),
        progress = pstr,
        percentage = obj.percentage,
        device = obj.device,
        device_id = obj.device_id,
        updated_at = obj.updated_at,
    }, nil
end

local function same_content(a, b)
    if not a or not b then return false end
    return tostring(a.document or ""):lower() == tostring(b.document or ""):lower()
        and tostring(a.progress) == tostring(b.progress)
        and math.abs((tonumber(a.percentage) or 0) - (tonumber(b.percentage) or 0)) < 1e-9
end

local function same_record(a, b)
    if not a or not b then return false end
    return same_content(a, b)
        and math.floor(tonumber(a.updated_at) or 0) == math.floor(tonumber(b.updated_at) or 0)
        and tostring(a.device or "") == tostring(b.device or "")
        and tostring(a.device_id or "") == tostring(b.device_id or "")
end
kbwebdavsync.sameRecord = same_record

-- 按 updated_at 新者胜；相等时视为不重试（返回现有远端，调用方不覆盖）
function kbwebdavsync.mergeRecords(local_rec, remote_rec)
    if not local_rec and not remote_rec then return nil, "none" end
    if not local_rec then return remote_rec, "remote" end
    if not remote_rec then return local_rec, "local" end
    if remote_rec.updated_at > local_rec.updated_at then return remote_rec, "remote" end
    if local_rec.updated_at > remote_rec.updated_at then return local_rec, "local" end
    if same_content(local_rec, remote_rec) then return remote_rec, "equal_same" end
    return remote_rec, "equal_no_retry"
end

-- FR-26 ③：端点标识 = 规范化根 URL（scheme/host/port/path 归一），不含用户名/密码。
-- 纯函数，便于单测；空输入返回空串。
function kbwebdavsync.endpointId(root_url)
    if type(root_url) ~= "string" then return "" end
    local s = trim(root_url)
    if s == "" then return "" end
    local p = url.parse(s)
    if not p or not p.host then return "" end
    local scheme = (p.scheme or ""):lower()
    local host = (p.host or ""):lower()
    local port = p.port or ""
    local path = (p.path or ""):gsub("/+$", "")
    local out = scheme .. "://" .. host
    if port ~= "" then out = out .. ":" .. tostring(port) end
    out = out .. path
    return out
end

-- 当前 WebDAV 进度端点（书源 WebDAV 根；不含凭据）
function kbwebdavsync.currentEndpoint()
    return kbwebdavsync.endpointId(kbsettings.getWebdavUrl())
end

-- FR-26 ③：冲突判定纯函数。
-- 返回 { decision = "none" | "same" | "local_newer" | "remote_newer" | "choose" | "equal_no_retry",
--        reason = ..., record = ... }
-- 规则：缺记录 / 内容相同 → 无需处理；时间戳可明确分出新旧 → 取新者；
-- 时间戳相等且内容不同：仅当本地 meta 记录的端点与当前端点不同（含旧数据 endpoint 为空）时
-- 才需要用户选择；同一端点下维持既有 equal_no_retry 行为（不重试、不覆盖）。
function kbwebdavsync.needsConflictChoice(local_meta, local_rec, remote_rec, current_endpoint)
    if not local_rec or not remote_rec then return { decision = "none", reason = "missing" } end
    if same_content(local_rec, remote_rec) then return { decision = "same", reason = "content_same" } end
    local lt = tonumber(local_rec.updated_at) or 0
    local rt = tonumber(remote_rec.updated_at) or 0
    if rt > lt then return { decision = "remote_newer", record = remote_rec, reason = "remote_newer" } end
    if lt > rt then return { decision = "local_newer", record = local_rec, reason = "local_newer" } end
    local prev = (type(local_meta) == "table" and local_meta.endpoint) or ""
    if current_endpoint and prev ~= current_endpoint then
        return { decision = "choose", reason = "endpoint_changed_equal_ts" }
    end
    return { decision = "equal_no_retry", reason = "same_endpoint_equal_ts" }
end

-- 「使用本机」胜出时：把本地记录时间戳抬到安全的新值（两端最大时间戳 + 1），再强制推送。
function kbwebdavsync.conflictLocalWinnerRecord(local_rec, remote_rec)
    local copy = copy_progress_fields(local_rec)
    if not copy then return nil end
    local lt = tonumber(local_rec.updated_at) or 0
    local rt = tonumber(remote_rec and remote_rec.updated_at) or 0
    copy.updated_at = math.max(lt, rt) + 1
    copy.device = local_rec.device or "KOReader"
    copy.device_id = local_rec.device_id or kbwebdavsync.getDeviceId()
    return copy
end

-- 供调用方按当前端点评估一次（封装 needsConflictChoice + currentEndpoint）
function kbwebdavsync.evaluateConflict(local_meta, local_rec, remote_rec)
    return kbwebdavsync.needsConflictChoice(local_meta, local_rec, remote_rec,
        kbwebdavsync.currentEndpoint())
end

local function headers_etag(headers)
    return kbwebdav.headerValue(headers, "etag")
end

-- 读进度原始文件：返回 record, err, code, headers, raw_body
-- err: nil / "not_found" / "invalid" / 网络或认证错误文本（401/403 中文提示）
function kbwebdavsync.readProgressDetailed(docHash)
    local rel = kbwebdavsync.progressRelPath(docHash)
    if not rel then return nil, "invalid document hash", nil end
    local body, headers, code, err = kbwebdav.getPath(rel, {
        max_bytes = MAX_RESPONSE_BYTES,
        block_timeout = 15,
        total_timeout = 30,
    })
    if err then return nil, err, code, headers, nil end
    if code == 404 then return nil, "not_found", 404, headers, nil end
    if code ~= 200 then
        return nil, _("WebDAV 读取进度失败（HTTP ") .. tostring(code) .. "）", code, headers, body
    end
    local rec, why = kbwebdavsync.decodeRecord(body, docHash)
    if not rec then
        logger.warn("KavitaBooks: invalid WebDAV progress file, ignored", tostring(docHash):sub(1, 8), tostring(why))
        return nil, "invalid", 200, headers, body
    end
    return rec, nil, 200, headers, body
end

function kbwebdavsync.readProgress(docHash)
    local rec, err, code, headers = kbwebdavsync.readProgressDetailed(docHash)
    if rec then return rec, nil, code, headers end
    if err == "not_found" then return nil, "not_found", code end
    return nil, err, code
end

local function ensure_sync_dirs()
    return kbwebdav.ensureSyncDirs()
end

local function get_etag_for(docHash, headers)
    local etag = headers_etag(headers)
    if type(etag) == "string" and etag ~= "" then return etag end
    local rel = kbwebdavsync.progressRelPath(docHash)
    if not rel then return nil end
    local ok, res = pcall(kbwebdav.getPathEtag, rel)
    if ok and type(res) == "string" and res ~= "" then return res end
    return nil
end

-- 写入协议 v1 进度（带条件请求 / 412 合并 / 回读校验），返回 result 或 nil, err, code
-- result.status: "ok" | "already_synced" | "remote_newer" | "equal_no_retry"
-- opts（仅测试）: on_before_put(attempt, ctx), on_after_put(attempt, ctx), max_retries
function kbwebdavsync.pushProgress(local_rec, opts)
    opts = opts or {}
    if type(local_rec) ~= "table" then return nil, _("缺少本地进度"), "bad_record" end
    local docHash = tostring(local_rec.document or ""):lower()
    local rel = kbwebdavsync.progressRelPath(docHash)
    if not rel then return nil, _("文档哈希无效"), "bad_doc_hash" end
    local json, clean_local, enc_err = kbwebdavsync.encodeRecord(
        docHash, local_rec.progress, local_rec.percentage, local_rec.updated_at,
        { device = local_rec.device or "KOReader", device_id = local_rec.device_id })
    if not json then return nil, enc_err or _("进度编码失败"), "encode" end
    local max_retries = opts.max_retries or MAX_RETRIES
    max_retries = math.max(0, math.min(2, math.floor(tonumber(max_retries) or MAX_RETRIES)))

    local ok_dirs, derr, dcode = ensure_sync_dirs()
    if not ok_dirs then return nil, derr or _("WebDAV 进度目录创建失败"), dcode end

    local put_attempts = 0
    while true do
        local existing, rerr, rcode, rheaders = kbwebdavsync.readProgressDetailed(docHash)
        if rerr and rerr ~= "not_found" and rerr ~= "invalid" then
            return nil, rerr, rcode
        end
        local exists, etag
        if rcode == 404 or rerr == "not_found" then
            exists = false
        elseif rerr == "invalid" then
            exists = true
            etag = get_etag_for(docHash, rheaders)
        else
            exists = true
            etag = get_etag_for(docHash, rheaders)
            if existing.updated_at > clean_local.updated_at then
                return {
                    status = "remote_newer",
                    record = existing,
                    put_attempts = put_attempts,
                    readback = false,
                }
            elseif existing.updated_at == clean_local.updated_at then
                if same_content(existing, clean_local) then
                    return {
                        status = "already_synced",
                        record = existing,
                        put_attempts = put_attempts,
                        readback = false,
                    }
                end
                return {
                    status = "equal_no_retry",
                    record = existing,
                    put_attempts = put_attempts,
                    readback = false,
                }
            end
        end

        if type(opts.on_before_put) == "function" then
            pcall(opts.on_before_put, put_attempts + 1, {
                doc_hash = docHash,
                relpath = rel,
                exists = exists,
                etag = etag,
                existing = existing,
            })
        end

        local extra = {}
        if not exists then
            extra["If-None-Match"] = "*"
        elseif type(etag) == "string" and etag ~= "" then
            extra["If-Match"] = etag
        end
        local code, _unused_headers, perr = kbwebdav.putPath(rel, json, extra)
        put_attempts = put_attempts + 1

        if type(opts.on_after_put) == "function" then
            pcall(opts.on_after_put, put_attempts, {
                doc_hash = docHash,
                relpath = rel,
                record = clean_local,
                code = code,
            })
        end

        if code == 412 then
            if put_attempts >= 1 + max_retries then
                return nil, T(_("WebDAV 进度写入冲突：重试 %1 次后仍失败（HTTP 412）"), tostring(max_retries)), 412
            end
            -- 重读并按 updated_at 新者胜合并；若现有文件不新于本地则继续重试携带新 ETag
        elseif code == 200 or code == 201 or code == 204 then
            -- 写后回读校验（服务端可能忽略 If-Match / If-None-Match）
            local rb, rb_err, rb_code = kbwebdavsync.readProgressDetailed(docHash)
            if rb and same_record(rb, clean_local) then
                return {
                    status = "ok",
                    record = clean_local,
                    put_attempts = put_attempts,
                    readback = true,
                    readback_record = rb,
                }
            end
            if rb then
                if rb.updated_at > clean_local.updated_at then
                    return {
                        status = "remote_newer",
                        record = rb,
                        put_attempts = put_attempts,
                        readback = true,
                        readback_record = rb,
                    }
                elseif rb.updated_at == clean_local.updated_at then
                    -- 时间戳相同且内容不一致：不重试，避免覆盖
                    return {
                        status = "equal_no_retry",
                        record = rb,
                        put_attempts = put_attempts,
                        readback = true,
                        readback_record = rb,
                    }
                end
            end
            if put_attempts >= 1 + max_retries then
                local why = rb_err == "not_found" and _("文件丢失")
                    or (rb_err == "invalid" and _("文件内容无效"))
                    or (rb_err and tostring(rb_err))
                    or _("内容不一致")
                return nil, T(_("WebDAV 进度回读校验失败：重试 %1 次后仍不一致（%2）"), tostring(max_retries), why), "readback"
            end
        else
            if code == 404 then
                return nil, _("WebDAV 进度目录不存在（HTTP 404）"), 404
            elseif code == 409 then
                return nil, _("WebDAV 进度目录创建失败（HTTP 409）"), 409
            end
            return nil, perr or (_("WebDAV 写入进度失败（HTTP ") .. tostring(code) .. "）"), code
        end
    end
end

-- 拉取并与本地记录合并（按 updated_at 新者胜）
function kbwebdavsync.pullProgress(local_rec, opts)
    opts = opts or {}
    local docHash = tostring((local_rec and local_rec.document) or opts.document or ""):lower()
    if not kbwebdavsync.progressRelPath(docHash) then return nil, _("文档哈希无效"), "bad_doc_hash" end
    local remote, err, code = kbwebdavsync.readProgressDetailed(docHash)
    if err == "not_found" then
        return { status = "no_remote", record = local_rec }
    elseif err == "invalid" then
        return { status = "invalid_remote", record = local_rec }
    elseif err then
        return nil, err, code
    end
    if not local_rec then
        return { status = "remote_only", record = remote, remote = remote }
    end
    local winner, rel = kbwebdavsync.mergeRecords(local_rec, remote)
    if rel == "remote" then
        return { status = "remote_newer", record = remote, remote = remote }
    elseif rel == "local" then
        return { status = "local_newer", record = local_rec, remote = remote }
    elseif rel == "equal_same" then
        return { status = "equal_same", record = remote, remote = remote }
    end
    return { status = "equal_no_retry", record = remote, remote = remote }
end

-- ==================== 本地同步元数据与队列 ====================

local function read_meta_table()
    local m = getStore():readSetting("meta")
    if type(m) ~= "table" then m = {} end
    return m
end

local function write_meta_table(m)
    getStore():saveSetting("meta", m)
    getStore():flush()
end

function kbwebdavsync.getLocalMeta(docHash)
    docHash = tostring(docHash or ""):lower()
    local e = read_meta_table()[docHash]
    if type(e) ~= "table" then return nil end
    return {
        schema = 1,
        document = docHash,
        progress = tostring(e.progress or ""),
        percentage = tonumber(e.percentage) or 0,
        updated_at = tonumber(e.updated_at) or 0,
        synced_updated_at = tonumber(e.synced_updated_at) or 0,
        endpoint = type(e.endpoint) == "string" and e.endpoint or "",
        device = "KOReader",
        device_id = kbwebdavsync.getDeviceId(),
    }
end

function kbwebdavsync.setLocalMeta(rec, synced_updated_at, endpoint)
    if type(rec) ~= "table" or not is_valid_doc_hash(tostring(rec.document or ""):lower()) then return end
    local docHash = tostring(rec.document):lower()
    local m = read_meta_table()
    local prev = type(m[docHash]) == "table" and m[docHash] or {}
    local synced = synced_updated_at
    if synced == nil then
        if prev.synced_updated_at and prev.updated_at and tonumber(prev.synced_updated_at) == tonumber(prev.updated_at) then
            synced = prev.synced_updated_at
        else
            synced = tonumber(prev.synced_updated_at) or 0
        end
    end
    -- endpoint：显式传入优先；其次记录自带；再其次保留既有值（本地进度本身不携带端点）。
    local ep = endpoint
        or (type(rec) == "table" and rec.endpoint)
        or prev.endpoint or ""
    m[docHash] = {
        progress = tostring(rec.progress or ""),
        percentage = kbwebdavsync.roundPercent(rec.percentage) or 0,
        updated_at = math.floor(tonumber(rec.updated_at) or 0),
        synced_updated_at = math.floor(tonumber(synced) or 0),
        endpoint = ep,
    }
    -- 清理过旧条目，避免设置文件无限增长
    local count = 0
    for key_i in pairs(m) do count = count + 1 end
    if count > MAX_META then
        local keys = {}
        for k, v in pairs(m) do
            keys[#keys + 1] = { k = k, ts = type(v) == "table" and tonumber(v.updated_at) or 0 }
        end
        table.sort(keys, function(a, b) return a.ts < b.ts end)
        for i = 1, count - MAX_META do m[keys[i].k] = nil end
    end
    write_meta_table(m)
end

function kbwebdavsync.markSynced(docHash, updated_at)
    docHash = tostring(docHash or ""):lower()
    local m = read_meta_table()
    local e = m[docHash]
    if type(e) ~= "table" then return end
    e.synced_updated_at = math.floor(tonumber(updated_at) or tonumber(e.updated_at) or 0)
    m[docHash] = e
    write_meta_table(m)
end

-- 记录「最后同步端点」（规范化根 URL，不含凭据）；仅写本机 meta，不写远端 v1 记录。
function kbwebdavsync.setMetaEndpoint(docHash, endpoint)
    docHash = tostring(docHash or ""):lower()
    local m = read_meta_table()
    local e = type(m[docHash]) == "table" and m[docHash] or {}
    e.endpoint = type(endpoint) == "string" and endpoint or ""
    m[docHash] = e
    write_meta_table(m)
end

function kbwebdavsync.nextTimestamp(docHash)
    local now = os.time()
    local meta = kbwebdavsync.getLocalMeta(docHash)
    if meta and meta.updated_at >= now then return meta.updated_at + 1 end
    return now
end

local function read_queue()
    local q = getStore():readSetting("sync_queue")
    local out = {}
    if type(q) ~= "table" then return out end
    for q_i, item in ipairs(q) do
        if type(item) == "table" and is_valid_doc_hash(tostring(item.document or ""):lower()) then
            local p = item.progress
            if p ~= nil then
                out[#out + 1] = {
                    schema = 1,
                    document = tostring(item.document):lower(),
                    progress = tostring(p),
                    percentage = kbwebdavsync.roundPercent(item.percentage) or 0,
                    updated_at = math.floor(tonumber(item.updated_at) or 0),
                    device = "KOReader",
                    device_id = kbwebdavsync.getDeviceId(),
                }
            end
        end
    end
    return out
end

local function write_queue(q)
    local clean = {}
    for unused_i, r in ipairs(q or {}) do
        if type(r) == "table" and is_valid_doc_hash(tostring(r.document or "")) then
            clean[#clean + 1] = {
                document = tostring(r.document):lower(),
                progress = tostring(r.progress or ""),
                percentage = kbwebdavsync.roundPercent(r.percentage) or 0,
                updated_at = math.floor(tonumber(r.updated_at) or 0),
            }
        end
    end
    if #clean > MAX_QUEUE then
        local start = #clean - MAX_QUEUE + 1
        local trimmed = {}
        for i = start, #clean do trimmed[#trimmed + 1] = clean[i] end
        clean = trimmed
    end
    getStore():saveSetting("sync_queue", clean)
    getStore():flush()
end

function kbwebdavsync.getQueuedRecords()
    return read_queue()
end

-- 入队：同一文档只保留最新一条（防乱序/旧进度覆盖新进度）
function kbwebdavsync.enqueueRecord(rec)
    if type(rec) ~= "table" or not is_valid_doc_hash(tostring(rec.document or "")) then return false end
    local doc = tostring(rec.document):lower()
    local q = read_queue()
    local new = {}
    for q_i, item in ipairs(q) do
        if item.document ~= doc then new[#new + 1] = item end
    end
    new[#new + 1] = {
        schema = 1,
        document = doc,
        progress = tostring(rec.progress or ""),
        percentage = kbwebdavsync.roundPercent(rec.percentage) or 0,
        updated_at = math.floor(tonumber(rec.updated_at) or 0),
    }
    write_queue(new)
    return true
end

-- ==================== 阅读器集成 ====================

local function get_ui_modules()
    local ok_u, UIManager = pcall(require, "ui/uimanager")
    local ok_e, Event = pcall(require, "ui/event")
    local ok_n, NetworkMgr = pcall(require, "ui/network/manager")
    return ok_u and UIManager or nil, ok_e and Event or nil, ok_n and NetworkMgr or nil
end

local function get_partial_md5(ui)
    local doc = ui and ui.document
    if not doc or not doc.file then return nil end
    local hash
    pcall(function()
        if ui.doc_settings and ui.doc_settings.readSetting then
            hash = ui.doc_settings:readSetting("partial_md5_checksum")
        end
    end)
    if type(hash) ~= "string" or hash == "" then
        local ok_u, util = pcall(require, "util")
        if ok_u and util and util.partialMD5 then
            pcall(function() hash = util.partialMD5(doc.file) end)
        end
    end
    if type(hash) ~= "string" or hash == "" then return nil end
    hash = hash:lower()
    if not is_valid_doc_hash(hash) then return nil end
    return hash
end

local function is_paged_document(ui)
    local has_pages
    pcall(function() has_pages = ui.document and ui.document.info and ui.document.info.has_pages end)
    if has_pages ~= nil then return has_pages and true or false end
    return (ui.paging ~= nil) and (ui.rolling == nil)
end

-- 采集当前阅读进度：progress = EPUB xpointer / PDF/CBZ 页号字符串；percentage 与 kosync 同口径
function kbwebdavsync.collectProgress(ui)
    if not ui then return nil, nil end
    local paged = is_paged_document(ui)
    local progress, pct
    if paged then
        pcall(function()
            if ui.paging and ui.paging.getLastProgress then progress = ui.paging:getLastProgress() end
            if (progress == nil or progress == "") and ui.doc_settings and ui.doc_settings.readSetting then
                local p = ui.doc_settings:readSetting("last_page")
                if p then progress = p end
            end
            if ui.paging and ui.paging.getLastPercent then pct = ui.paging:getLastPercent() end
        end)
    else
        pcall(function()
            if ui.rolling and ui.rolling.getLastProgress then progress = ui.rolling:getLastProgress() end
            if (progress == nil or progress == "") and ui.doc_settings and ui.doc_settings.readSetting then
                progress = ui.doc_settings:readSetting("last_xpointer")
            end
            if ui.rolling and ui.rolling.getLastPercent then pct = ui.rolling:getLastPercent() end
        end)
    end
    if progress == nil or progress == "" then return nil, nil end
    progress = tostring(progress)
    if progress == "" or #progress > 4096 then return nil, nil end
    if pct == nil then
        pcall(function()
            if ui.doc_settings and ui.doc_settings.readSetting then
                pct = ui.doc_settings:readSetting("percent_finished")
            end
        end)
    end
    pct = kbwebdavsync.roundPercent(pct or 0)
    return progress, pct
end

local function collect_reader_snapshot(ui, updated_at)
    local docHash = get_partial_md5(ui)
    if not docHash then return nil end
    local progress, pct = kbwebdavsync.collectProgress(ui)
    if not progress then return nil end
    return {
        schema = 1,
        document = docHash,
        progress = progress,
        percentage = pct or 0,
        updated_at = updated_at or 0,
        device = "KOReader",
        device_id = kbwebdavsync.getDeviceId(),
    }
end
kbwebdavsync.collectReaderSnapshot = collect_reader_snapshot

local function show_status(text, timeout)
    pcall(function()
        local UIManager = require("ui/uimanager")
        local InfoMessage = require("ui/widget/infomessage")
        UIManager:show(InfoMessage:new{ text = text, timeout = timeout or 3 })
    end)
end

-- 将远端进度应用到当前阅读器
function kbwebdavsync.applyToReader(ui, rec, opts)
    opts = opts or {}
    if not (ui and rec) then return false end
    local UIManager, Event = get_ui_modules()
    if not Event then return false end
    runtime.applying = true
    if UIManager and runtime.apply_reminder then UIManager:unschedule(runtime.apply_reminder) end
    local applied = false
    local paged = is_paged_document(ui)
    if paged then
        local page = tonumber(rec.progress)
        if page then
            pcall(function() ui:handleEvent(Event:new("GotoPage", page)) end)
            applied = true
        end
    else
        if type(rec.progress) == "string" and rec.progress ~= "" then
            pcall(function() ui:handleEvent(Event:new("GotoXPointer", rec.progress)) end)
            applied = true
        end
    end
    if UIManager then
        runtime.apply_reminder = function()
            runtime.applying = false
            runtime.apply_reminder = nil
        end
        UIManager:scheduleIn(1.0, runtime.apply_reminder)
    else
        runtime.applying = false
    end
    if not opts.silent then
        show_status(_("已同步 WebDAV 阅读进度"), 2)
    end
    return applied
end

-- FR-26 ④：冲突选择落地。choice = "local" | "remote"。
-- "local"：把本地时间戳抬到安全新值后强制推送；"remote"：采纳远端到本机 meta 并应用到阅读器。
-- 远端 v1 JSON 字段不变；endpoint 只写本机 meta。
function kbwebdavsync.applyConflictChoice(choice, docHash, local_rec, remote_rec, ui)
    local ep = kbwebdavsync.currentEndpoint()
    if choice == "local" then
        local winner = kbwebdavsync.conflictLocalWinnerRecord(local_rec, remote_rec)
        if not winner then return nil, "build_record_failed" end
        local result, err, code = kbwebdavsync.pushProgress(winner, {})
        if result and (result.status == "ok" or result.status == "already_synced") then
            kbwebdavsync.setLocalMeta(winner, winner.updated_at, ep)
            kbwebdavsync.markSynced(docHash, winner.updated_at)
            kbwebdavsync.setMetaEndpoint(docHash, ep)
        end
        return result, err, code
    elseif choice == "remote" then
        local rec = remote_rec
        kbwebdavsync.setLocalMeta(rec, rec.updated_at, ep)
        kbwebdavsync.setMetaEndpoint(docHash, ep)
        if ui then kbwebdavsync.applyToReader(ui, rec, { silent = false }) end
        return { status = "adopted_remote", record = rec }
    end
    return nil, "bad_choice"
end

-- 冲突弹窗：使用本机 / 使用远端。UI 不可用（无头/异常）时安全默认不覆盖，冲突保持待决。
-- cb(choice_or_nil, reason)：choice ∈ "local" / "remote" / nil；nil 表示未决。
function kbwebdavsync.promptConflictChoice(docHash, local_rec, remote_rec, ui, cb, opts)
    opts = opts or {}
    local ok_u, UIManager = pcall(require, "ui/uimanager")
    local has_reader = type(ui) == "table" and ui.document ~= nil
    if not ok_u or not UIManager or not has_reader then
        -- 无 UI 模块或已无阅读器上下文（书已关闭）：不弹任何东西，冲突保持待决（与旧契约一致）
        logger.info("KavitaBooks: progress conflict pending (no UI)", tostring(docHash):sub(1, 8))
        if cb then cb(nil, "no_ui") end
        return
    end
    -- 书名：优先文档标题，其次文件名（不含路径）；都拿不到时给占位。不写日志。
    local book_title
    pcall(function()
        if ui.doc_settings and ui.doc_settings.readSetting then
            local t = ui.doc_settings:readSetting("title")
            if type(t) == "string" and t ~= "" then book_title = t end
        end
    end)
    if not book_title then
        local file
        pcall(function() file = ui.document and ui.document.file end)
        if type(file) == "string" and file ~= "" then book_title = file:match("([^/]+)$") end
    end
    if type(book_title) ~= "string" or book_title == "" then book_title = _("未知书名") end
    local function pct_text(rec)
        local p = tonumber(rec and rec.percentage)
        if not p then return "--" end
        if p < 0 then p = 0 elseif p > 1 then p = 1 end
        return string.format("%d%%", math.floor(p * 100 + 0.5))
    end
    local function time_text(ts)
        ts = tonumber(ts)
        if not ts or ts <= 0 then return "--" end
        return os.date("%Y-%m-%d %H:%M:%S", ts)
    end
    local reason_text
    if opts.reason == "same_endpoint_equal_ts" then
        reason_text = _("同端点时间戳相同但内容不同")
    elseif opts.reason == "endpoint_changed_equal_ts" then
        reason_text = _("换端点后时间戳相同")
    else
        reason_text = _("时间戳相同但内容不同")
    end
    -- 正文：书名 + 本机/远端进度 % + 双方 updated_at + 触发原因
    local body = table.concat({
        _("书名：") .. book_title,
        T(_("本机进度：%1"), pct_text(local_rec)),
        T(_("远端进度：%1"), pct_text(remote_rec)),
        T(_("本机更新时间：%1"), time_text(local_rec and local_rec.updated_at)),
        T(_("远端更新时间：%1"), time_text(remote_rec and remote_rec.updated_at)),
        T(_("原因：%1"), reason_text),
    }, "\n")
    local ButtonDialog = require("ui/widget/buttondialog")
    local dialog
    local function finish(choice, why)
        UIManager:close(dialog)
        if cb then cb(choice, why) end
    end
    dialog = ButtonDialog:new{
        title = _("阅读进度冲突") .. "\n" .. body,
        buttons = {
            { { text = _("使用本机"), callback = function() finish("local", "chosen") end } },
            { { text = _("使用远端"), callback = function() finish("remote", "chosen") end } },
            -- 稍后决定：不写入任何一端、不改状态，冲突保持待决
            { { text = _("稍后决定"), callback = function() finish(nil, "later") end } },
        },
    }
    UIManager:show(dialog)
end

-- FR-26 ④ 共用入口：弹窗 → 用户选择 → 落地并核对结果（pullOnOpen / 队列推送 / 立即推送三处复用）。
-- 「稍后决定」、无 UI、书已关闭：什么都不做，不写入任何一端，冲突保持待决。
-- 落地失败（applyConflictChoice 返回 nil 或非成功状态）：提示错误、保持原状态，绝不当作成功。
function kbwebdavsync.resolveConflict(docHash, local_rec, remote_rec, ui, opts)
    opts = opts or {}
    kbwebdavsync.promptConflictChoice(docHash, local_rec, remote_rec, ui, function(choice)
        if choice ~= "local" and choice ~= "remote" then
            logger.info("KavitaBooks: progress conflict kept pending", tostring(docHash):sub(1, 8))
            return
        end
        local result, err, code = kbwebdavsync.applyConflictChoice(choice, docHash, local_rec, remote_rec, ui)
        local landed = type(result) == "table"
            and (choice == "remote" or result.status == "ok" or result.status == "already_synced")
        if not landed then
            local why = err or (type(result) == "table" and result.status) or _("未知错误")
            logger.warn("KavitaBooks: progress conflict choice failed", tostring(docHash):sub(1, 8),
                tostring(choice), tostring(why), tostring(code))
            show_status(T(_("进度冲突处理失败：%1"), tostring(why)), 3)
        end
    end, { reason = opts.reason })
end

local function schedule_push(plugin, delay)
    local UIManager = get_ui_modules()
    if not UIManager then return end
    if runtime.push_reminder then
        UIManager:unschedule(runtime.push_reminder)
        runtime.push_reminder = nil
    end
    runtime.push_reminder = function()
        runtime.push_reminder = nil
        if not kbwebdavsync.isEnabled() then return end
        if not runtime.state or runtime.state.closing then return end
        local ui = runtime.state and runtime.state.ui
        if not (ui and ui.document) then return end
        local snap, changed = kbwebdavsync.recordLocalChange(plugin, { ui = ui })
        if snap and (changed or (kbwebdavsync.getLocalMeta(snap.document) and
                kbwebdavsync.getLocalMeta(snap.document).updated_at ~= kbwebdavsync.getLocalMeta(snap.document).synced_updated_at)) then
            kbwebdavsync.enqueueRecord(snap)
            kbwebdavsync.drainQueue(plugin, { notify = true })
        end
    end
    UIManager:scheduleIn(delay or PUSH_DEBOUNCE, runtime.push_reminder)
end

local function cancel_push_timer()
    local UIManager = get_ui_modules()
    if UIManager and runtime.push_reminder then
        UIManager:unschedule(runtime.push_reminder)
    end
    runtime.push_reminder = nil
end

-- 记录本地进度变更（节流/去重）：返回 snapshot, changed
function kbwebdavsync.recordLocalChange(plugin, opts)
    opts = opts or {}
    local ui = opts.ui or (plugin and plugin.ui)
    if not kbwebdavsync.isEnabled() or not (ui and ui.document) then return nil, false end
    local snap = collect_reader_snapshot(ui, 0)
    if not snap then return nil, false end
    local meta = kbwebdavsync.getLocalMeta(snap.document)
    if meta and same_content(meta, snap) and not opts.timestamp_override then
        snap.updated_at = meta.updated_at
        return snap, false
    end
    local ts = opts.timestamp_override or kbwebdavsync.nextTimestamp(snap.document)
    snap.updated_at = ts
    kbwebdavsync.setLocalMeta(snap)
    return snap, true
end

-- 打开书：拉远端并与本地按 updated_at 新者胜合并
function kbwebdavsync.pullOnOpen(plugin)
    if not kbwebdavsync.isEnabled() then return nil end
    local ui = plugin and plugin.ui
    if not (ui and ui.document) then return nil end
    local snap = collect_reader_snapshot(ui, 0)
    if not snap then return nil end
    local docHash = snap.document
    local meta = kbwebdavsync.getLocalMeta(docHash)
    local local_rec = snap
    local_rec.updated_at = meta and meta.updated_at or 0
    local res, err, code = kbwebdavsync.pullProgress(local_rec, { document = docHash })
    if not res then
        logger.warn("KavitaBooks: WebDAV pull failed", tostring(docHash):sub(1, 8), tostring(err))
        show_status(T(_("WebDAV 进度同步失败：%1"), tostring(err or _("未知错误"))), 3)
        return nil, err, code
    end
    if res.status == "remote_newer" or res.status == "remote_only" then
        local rec = res.remote or res.record
        kbwebdavsync.setLocalMeta(rec, rec.updated_at, kbwebdavsync.currentEndpoint())
        kbwebdavsync.setMetaEndpoint(docHash, kbwebdavsync.currentEndpoint())
        if runtime.state and runtime.state.doc_hash == docHash then
            runtime.state.baseline = { progress = rec.progress, percentage = rec.percentage }
        end
        kbwebdavsync.applyToReader(ui, rec, { silent = false })
        logger.info("KavitaBooks: WebDAV progress applied from remote", tostring(docHash):sub(1, 8), rec.updated_at)
        return res
    elseif res.status == "local_newer" then
        -- 本地较新：保持本地位置，排队推送
        kbwebdavsync.setLocalMeta(local_rec, nil, kbwebdavsync.currentEndpoint())
        if runtime.state and runtime.state.doc_hash == docHash then
            runtime.state.baseline = { progress = snap.progress, percentage = snap.percentage }
        end
        kbwebdavsync.enqueueRecord(local_rec)
        kbwebdavsync.drainQueue(plugin, { notify = false })
        return res
    elseif res.status == "equal_same" then
        local rec = res.remote or local_rec
        kbwebdavsync.setLocalMeta(rec, rec.updated_at, kbwebdavsync.currentEndpoint())
        kbwebdavsync.setMetaEndpoint(docHash, kbwebdavsync.currentEndpoint())
        if runtime.state and runtime.state.doc_hash == docHash then
            runtime.state.baseline = { progress = snap.progress, percentage = snap.percentage }
        end
        return res
    elseif res.status == "equal_no_retry" then
        -- 时间戳相同但内容不一致：先判定端点是否切换；切换且无法判定新旧时弹窗让用户选择，
        -- 不得静默覆盖/丢弃；同一端点或 UI 不可用时维持本地、冲突待决。
        local remote = res.remote or res.record
        local decision = kbwebdavsync.evaluateConflict(meta, local_rec, remote)
        if decision.decision == "choose" then
            kbwebdavsync.resolveConflict(docHash, local_rec, remote, ui, { reason = decision.reason })
        end
        if runtime.state and runtime.state.doc_hash == docHash then
            runtime.state.baseline = { progress = snap.progress, percentage = snap.percentage }
        end
        return res
    else
        -- no_remote / invalid_remote
        if runtime.state and runtime.state.doc_hash == docHash then
            runtime.state.baseline = { progress = snap.progress, percentage = snap.percentage }
        end
        local dirty = meta and (meta.updated_at ~= meta.synced_updated_at or not same_content(meta, snap))
        if dirty then
            local ts = kbwebdavsync.nextTimestamp(docHash)
            local rec = copy_progress_fields(snap)
            rec.updated_at = ts
            kbwebdavsync.setLocalMeta(rec)
            kbwebdavsync.enqueueRecord(rec)
            kbwebdavsync.drainQueue(plugin, { notify = false })
        end
        return res
    end
end

function kbwebdavsync.onReaderReady(plugin)
    if not kbwebdavsync.isEnabled() then return end
    local ui = plugin and plugin.ui
    if not (ui and ui.document) then return end
    local docHash = get_partial_md5(ui)
    if not docHash then return end
    local file
    pcall(function() file = ui.document.file end)
    runtime.state = {
        doc_hash = docHash,
        file = file,
        ui = ui,
        plugin = plugin,
        baseline = nil,
        pull_done = false,
        closing = false,
    }
    local UIManager, _unused_event, NetworkMgr = get_ui_modules()
    local function do_pull()
        if not kbwebdavsync.isEnabled() then return end
        local st = runtime.state
        if not st or st.doc_hash ~= docHash then return end
        local cur_ui = plugin.ui
        if not (cur_ui and cur_ui.document) then return end
        local function pull_now()
            local ok, res, err = pcall(kbwebdavsync.pullOnOpen, plugin)
            if runtime.state == st then st.pull_done = true end
            if not ok then
                logger.warn("KavitaBooks: WebDAV pull pcall error", tostring(res))
            elseif err then
                logger.warn("KavitaBooks: WebDAV pull error", tostring(err))
            else
                logger.info("KavitaBooks: WebDAV pull done", res and tostring(res.status) or "nil")
            end
        end
        if NetworkMgr and NetworkMgr.runWhenConnected then
            NetworkMgr:runWhenConnected(pull_now)
        else
            pull_now()
        end
    end
    if UIManager then
        UIManager:scheduleIn(0.2, do_pull)
    else
        do_pull()
    end
end

function kbwebdavsync.onPageUpdate(plugin)
    if not kbwebdavsync.isEnabled() then return end
    if runtime.applying then return end
    local st = runtime.state
    if not st or not st.pull_done or st.closing then return end
    local ui = plugin and plugin.ui
    if not (ui and ui.document) then return end
    local snap = collect_reader_snapshot(ui, 0)
    if not snap or snap.document ~= st.doc_hash then return end
    if st.baseline and same_content(st.baseline, snap) then return end
    local ts = kbwebdavsync.nextTimestamp(snap.document)
    snap.updated_at = ts
    kbwebdavsync.setLocalMeta(snap)
    st.baseline = { progress = snap.progress, percentage = snap.percentage }
    schedule_push(plugin, PUSH_DEBOUNCE)
end

-- 捕获并排队当前进度（退出/挂起/立即推送）
function kbwebdavsync.captureAndQueue(plugin, opts)
    opts = opts or {}
    if not kbwebdavsync.isEnabled() then return nil end
    local ui = opts.ui or (plugin and plugin.ui)
    if not (ui and ui.document) then return nil end
    local snap = collect_reader_snapshot(ui, 0)
    if not snap then return nil end
    local meta = kbwebdavsync.getLocalMeta(snap.document)
    if meta and same_content(meta, snap) then
        snap.updated_at = meta.updated_at
    else
        snap.updated_at = kbwebdavsync.nextTimestamp(snap.document)
        kbwebdavsync.setLocalMeta(snap)
    end
    local current = kbwebdavsync.getLocalMeta(snap.document)
    if not opts.force and current and current.updated_at == current.synced_updated_at then
        return snap
    end
    kbwebdavsync.enqueueRecord(snap)
    if opts.drain_now then
        kbwebdavsync.drainQueue(plugin, opts)
    end
    return snap
end

function kbwebdavsync.onCloseDocument(plugin)
    if not kbwebdavsync.isEnabled() then return end
    cancel_push_timer()
    local st = runtime.state
    if st then st.closing = true end
    local snap = kbwebdavsync.captureAndQueue(plugin, { notify = false })
    if snap then
        logger.info("KavitaBooks: WebDAV progress queued on close", st and tostring(st.doc_hash):sub(1, 8) or "")
    end
    runtime.state = nil
    local UIManager, _unused_event, NetworkMgr = get_ui_modules()
    local function drain_later()
        if kbwebdavsync.isEnabled() then
            kbwebdavsync.drainQueue(plugin, { notify = false })
        end
    end
    if UIManager then
        UIManager:scheduleIn(0.05, drain_later)
    elseif not NetworkMgr or NetworkMgr.isOnline == nil or NetworkMgr:isOnline() then
        drain_later()
    end
end

function kbwebdavsync.onSuspend(plugin)
    if not kbwebdavsync.isEnabled() then return end
    kbwebdavsync.captureAndQueue(plugin, { notify = false })
    -- 挂起前必须把队列推完：设备休眠后网络不可用，分片异步来不及执行；挂起路径没有界面交互，
    -- 短暂阻塞可接受，因此显式 sync（不走 drainQueue 默认的分片异步）。
    kbwebdavsync.drainQueue(plugin, { notify = false, sync = true })
end

function kbwebdavsync.onResume(plugin)
    if not kbwebdavsync.isEnabled() then return end
    kbwebdavsync.onReaderReady(plugin)
end

function kbwebdavsync.onNetworkConnected(plugin)
    if not kbwebdavsync.isEnabled() then return end
    local UIManager = get_ui_modules()
    if UIManager then
        UIManager:scheduleIn(0.1, function()
            kbwebdavsync.drainQueue(plugin, { notify = false })
        end)
    else
        kbwebdavsync.drainQueue(plugin, { notify = false })
    end
end

-- 终态失败：客户端再重试也不会成功，不入队（避免无限回队首重试）。
-- 412 已在 pushProgress 内按「重读 + 新者胜」重试过（上限 2 次）；400/404/405/409/410/413/414/415/422/451
-- 属请求本身不合法或资源不存在；401/403 认证/权限问题沿用既有「不重试」。
-- 本地编码/记录类错误（encode / bad_record / bad_doc_hash）同样不入队。
-- 网络不可用、5xx、回读校验失败（readback）等瞬时失败仍放回队首延迟重试。
local TERMINAL_PUSH_CODES = {
    [400] = true, [404] = true, [405] = true, [409] = true, [410] = true,
    [412] = true, [413] = true, [414] = true, [415] = true, [422] = true, [451] = true,
}
local TERMINAL_PUSH_TAGS = { encode = true, bad_record = true, bad_doc_hash = true }

local function is_terminal_push_failure(code, err)
    if code == 401 or code == 403 then return true end
    local n = tonumber(code)
    if n and TERMINAL_PUSH_CODES[n] then return true end
    if type(code) == "string" and TERMINAL_PUSH_TAGS[code] then return true end
    local msg = tostring(err or "")
    if msg:find("认证失败", 1, true) or msg:find("无权限", 1, true) then return true end
    return false
end
kbwebdavsync.isTerminalPushFailure = is_terminal_push_failure

-- 处理队首一条记录：返回 true 表示继续处理下一条，false 表示本轮停止（队列已空 / 停用 / 遇到失败）
local function drain_one(plugin, opts)
    if not kbwebdavsync.isEnabled() then return false end
    local queue = read_queue()
    if #queue == 0 then return false end
    local item = table.remove(queue, 1)
    write_queue(queue)
    local result, err, code = kbwebdavsync.pushProgress(item, opts)
    if result then
        if result.status == "ok" or result.status == "already_synced" then
            kbwebdavsync.markSynced(item.document, item.updated_at)
            kbwebdavsync.setMetaEndpoint(item.document, kbwebdavsync.currentEndpoint())
            if result.status == "ok" then
                logger.info("KavitaBooks: WebDAV progress pushed", tostring(item.document):sub(1, 8), item.updated_at)
            end
        elseif result.status == "remote_newer" then
            local rec = result.record
            kbwebdavsync.setLocalMeta(rec, rec.updated_at, kbwebdavsync.currentEndpoint())
            kbwebdavsync.setMetaEndpoint(item.document, kbwebdavsync.currentEndpoint())
            logger.info("KavitaBooks: WebDAV push adopted newer remote", tostring(item.document):sub(1, 8), rec.updated_at)
        elseif result.status == "equal_no_retry" then
            local rec = result.record
            local meta = kbwebdavsync.getLocalMeta(item.document)
            local decision = kbwebdavsync.evaluateConflict(meta, item, rec)
            if decision.decision == "choose" then
                -- 端点切换后的未决冲突：弹窗选择；UI 不可用则保持待决，不静默采纳远端。
                kbwebdavsync.resolveConflict(item.document, item, rec,
                    runtime.state and runtime.state.ui, { reason = decision.reason })
            end
            -- 同端点 equal_no_retry：**保持本机、不覆盖、不重试**（与拉取路径 pullOnOpen 一致），
            -- 不再把远端记录写进本机 meta；冲突保持待决，等本机进度变化、时间戳分出新旧后再推。
            logger.info("KavitaBooks: WebDAV push equal_no_retry kept local", tostring(item.document):sub(1, 8))
        end
        return true
    end
    logger.warn("KavitaBooks: WebDAV progress push failed", tostring(item.document):sub(1, 8), tostring(err), tostring(code))
    if is_terminal_push_failure(code, err) then
        -- 终态失败：直接丢弃，不入队（重试也不会成功）；记录保持未同步，等下次进度变化再推
        logger.info("KavitaBooks: WebDAV push dropped (terminal failure)", tostring(item.document):sub(1, 8), tostring(code))
    else
        -- 网络/服务端瞬时错误：放回队首稍后重试
        local q = read_queue()
        table.insert(q, 1, item)
        write_queue(q)
    end
    if opts.notify ~= false then
        show_status(T(_("进度同步失败：%1"), tostring(err or _("未知错误"))), 3)
    end
    return false
end

local function finish_drain(plugin, opts)
    runtime.inflight = false
    -- 若仍有失败队列，延迟重试一次（不阻塞阅读）
    local remain = read_queue()
    local UIManager = get_ui_modules()
    if #remain > 0 and UIManager and kbwebdavsync.isEnabled() then
        if runtime.retry_reminder then UIManager:unschedule(runtime.retry_reminder) end
        runtime.retry_reminder = function()
            runtime.retry_reminder = nil
            kbwebdavsync.drainQueue(plugin, { notify = true })
        end
        UIManager:scheduleIn(PUSH_RETRY_DELAY, runtime.retry_reminder)
    end
end

-- 串行队列：同一时间只发一个 PUT，队列里同文档只保留最新记录。
-- 执行方式：有 UI 时**移出调用方（UI 回调）线程**——下一轮事件循环才开始，且每处理完一条就把控制权
-- 交还事件循环（分片），避免弱网下多段阻塞 HTTP 串行卡住界面；无 UI 或 opts.sync=true 时同步跑完
-- （挂起前必须推完队列，测试也需要确定性）。
function kbwebdavsync.drainQueue(plugin, opts)
    opts = opts or {}
    if runtime.inflight then return end
    if not kbwebdavsync.isEnabled() then return end
    if #read_queue() == 0 then return end
    runtime.inflight = true
    local UIManager = get_ui_modules()
    local can_defer = UIManager and type(UIManager.scheduleIn) == "function" and not opts.sync
    if can_defer then
        local function step()
            if drain_one(plugin, opts) and kbwebdavsync.isEnabled() and #read_queue() > 0 then
                UIManager:scheduleIn(0, step)
            else
                finish_drain(plugin, opts)
            end
        end
        UIManager:scheduleIn(0, step)
        return
    end
    while drain_one(plugin, opts) do end
    finish_drain(plugin, opts)
end

local function drop_queued_upto(doc, upto_ts)
    local q = read_queue()
    local kept = {}
    for i, item in ipairs(q) do
        if not (item.document == doc and item.updated_at <= upto_ts) then
            kept[#kept + 1] = item
        end
    end
    write_queue(kept)
end

-- 立即同步当前阅读进度（测试钩子/退出重试可用）
function kbwebdavsync.pushCurrent(plugin, opts)
    opts = opts or {}
    local snap = kbwebdavsync.captureAndQueue(plugin, opts)
    if not snap then return nil, _("无当前阅读进度") end
    local result, err = kbwebdavsync.pushProgress(snap, opts)
    if result then
        drop_queued_upto(snap.document, snap.updated_at)
        if result.status == "ok" or result.status == "already_synced" then
            kbwebdavsync.markSynced(snap.document, snap.updated_at)
            kbwebdavsync.setMetaEndpoint(snap.document, kbwebdavsync.currentEndpoint())
        elseif result.status == "remote_newer" then
            if result.record then
                kbwebdavsync.setLocalMeta(result.record, result.record.updated_at, kbwebdavsync.currentEndpoint())
                kbwebdavsync.setMetaEndpoint(snap.document, kbwebdavsync.currentEndpoint())
            end
        elseif result.status == "equal_no_retry" then
            local rec = result.record
            local meta = kbwebdavsync.getLocalMeta(snap.document)
            local decision = kbwebdavsync.evaluateConflict(meta, snap, rec)
            if decision.decision == "choose" then
                kbwebdavsync.resolveConflict(snap.document, snap, rec,
                    runtime.state and runtime.state.ui, { reason = decision.reason })
            end
            -- 同端点 equal_no_retry：**保持本机、不覆盖、不重试**（与拉取路径 pullOnOpen 一致），
            -- 不再把远端记录写进本机 meta；冲突保持待决，等本机进度变化、时间戳分出新旧后再推。
            logger.info("KavitaBooks: WebDAV push equal_no_retry kept local", tostring(snap.document):sub(1, 8))
        end
        return result, nil
    end
    return nil, err
end

-- 供测试/调试读取运行态（不含凭据）
function kbwebdavsync.debugState()
    local st = runtime.state
    return {
        enabled = kbwebdavsync.isEnabled(),
        device_id = kbwebdavsync.getDeviceId(),
        inflight = runtime.inflight,
        applying = runtime.applying,
        doc_hash = st and st.doc_hash or nil,
        pull_done = st and st.pull_done or false,
        queued = #read_queue(),
    }
end

return kbwebdavsync
