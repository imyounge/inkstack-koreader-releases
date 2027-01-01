--[[--
跨设备阅读统计同步（Protocol v1，与 Apple / Android 互通）
- 路径：<WebDAV 根>/kavita-books-sync/stats/devices/<deviceId>.json 与 goals.json
- 每台设备只写自己的分片、只读其余设备分片；合并绝不写回本地原始数据
- 支持两种配置来源：cloud（独立云同步 WebDAV profile）与 source（WebDAV 书源）
--]]--

local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local logger = require("logger")
local dkjson = require("dkjson")

local kbwebdav = require("kbwebdav")
local kbsettings = require("kbsettings")
local kbwebdavsync = require("kbwebdavsync")

local kbstatssync = {}

local STATS_DIR = "kavita-books-sync/stats"
local DEVICES_DIR = STATS_DIR .. "/devices"
local GOALS_PATH = STATS_DIR .. "/goals.json"
local MAX_SHARD_BYTES = 128 * 1024
local MAX_GOALS_BYTES = 8 * 1024
local MAX_DAILY_ENTRIES = 800
local MAX_FINISHED = 500

kbstatssync.STATS_DIR = STATS_DIR
kbstatssync.DEVICES_DIR = DEVICES_DIR
kbstatssync.GOALS_PATH = GOALS_PATH

local cache_store
local function get_cache()
    if not cache_store then
        cache_store = LuaSettings:open(DataStorage:getSettingsDir() .. "/kavitabooks_stats_remote.lua")
    end
    return cache_store
end

local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function kbstatssync.isValidDeviceId(raw)
    if type(raw) ~= "string" then return false end
    local s = raw:lower()
    return s:match("^[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]%-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]%-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]%-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]%-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]$") ~= nil
end

function kbstatssync.isValidDateKey(k)
    return type(k) == "string" and k:match("^%d%d%d%d%-%d%d%-%d%d$") ~= nil
end

function kbstatssync.shardRelPath(deviceId)
    local id = tostring(deviceId or ""):lower()
    if not kbstatssync.isValidDeviceId(id) then return nil end
    return DEVICES_DIR .. "/" .. id .. ".json"
end

function kbstatssync.normalizeFinishedAtSec(raw)
    local n = tonumber(raw) or 0
    if n <= 0 or n ~= n then return 0 end
    if n >= 100000000000 then return math.floor(n / 1000) end
    return math.floor(n)
end

function kbstatssync.normalizedBookKey(bookKey, volId, title)
    local bk = trim(tostring(bookKey or "")):lower()
    if bk ~= "" then return bk end
    local vid = trim(tostring(volId or "")):lower()
    if vid ~= "" then return vid end
    return trim(tostring(title or "")):lower()
end

function kbstatssync.encodeShard(shard)
    if type(shard) ~= "table" then return nil end
    local id = tostring(shard.device_id or ""):lower()
    if not kbstatssync.isValidDeviceId(id) then return nil end
    local daily = {}
    local daily_keys = {}
    for k, v in pairs(shard.daily or {}) do
        local n = math.floor(tonumber(v) or 0)
        if kbstatssync.isValidDateKey(k) and n > 0 then
            daily_keys[#daily_keys + 1] = k
        end
    end
    table.sort(daily_keys, function(a, b) return a > b end)
    for i = 1, math.min(#daily_keys, MAX_DAILY_ENTRIES) do
        local k = daily_keys[i]
        daily[k] = math.floor(tonumber(shard.daily[k]) or 0)
    end
    local finished = {}
    for _, b in ipairs(shard.finished or {}) do
        if type(b) == "table" then
            local fat_sec = kbstatssync.normalizeFinishedAtSec(b.finished_at)
            local yr = tonumber(b.year) or tonumber(os.date("%Y", fat_sec > 0 and fat_sec or os.time()))
            local bk = kbstatssync.normalizedBookKey(b.book_key or b.doc_hash, b.vol_id or b.path, b.title)
            if yr and yr >= 1970 and yr <= 2200 and bk ~= "" then
                finished[#finished + 1] = {
                    year = math.floor(yr),
                    book_key = bk:sub(1, 128),
                    vol_id = tostring(b.vol_id or ""):sub(1, 128),
                    series_title = tostring(b.series_title or b.series or ""):sub(1, 256),
                    title = tostring(b.title or ""):sub(1, 256),
                    finished_at = fat_sec * 1000,
                }
            end
        end
    end
    table.sort(finished, function(a, b) return (a.finished_at or 0) < (b.finished_at or 0) end)
    while #finished > MAX_FINISHED do table.remove(finished, 1) end
    local payload = {
        schema = 1,
        device_id = id,
        device = (trim(tostring(shard.device or "")) ~= "" and trim(tostring(shard.device or "")) or "KOReader"):sub(1, 64),
        updated_at = math.max(0, math.floor(tonumber(shard.updated_at) or os.time())),
        daily = daily,
        finished = finished,
    }
    local ok, json = pcall(dkjson.encode, payload)
    if not ok or type(json) ~= "string" or #json > MAX_SHARD_BYTES then return nil end
    return json
end

function kbstatssync.decodeShard(json, expectedDeviceId)
    if type(json) ~= "string" or json == "" or #json > MAX_SHARD_BYTES then return nil end
    local ok, obj = pcall(dkjson.decode, json)
    if not ok or type(obj) ~= "table" then return nil end
    if obj.schema ~= 1 then return nil end
    local id = type(obj.device_id) == "string" and obj.device_id:lower() or ""
    if not kbstatssync.isValidDeviceId(id) then return nil end
    if expectedDeviceId and id ~= tostring(expectedDeviceId):lower() then return nil end
    local daily = {}
    if type(obj.daily) == "table" then
        for k, v in pairs(obj.daily) do
            local n = math.floor(tonumber(v) or 0)
            if kbstatssync.isValidDateKey(k) and n > 0 then daily[k] = n end
        end
    end
    local finished = {}
    if type(obj.finished) == "table" then
        for _, b in ipairs(obj.finished) do
            if type(b) == "table" then
                local yr = tonumber(b.year)
                local bk = kbstatssync.normalizedBookKey(b.book_key, b.vol_id, b.title)
                if yr and yr >= 1970 and yr <= 2200 and bk ~= "" then
                    local fat_sec = kbstatssync.normalizeFinishedAtSec(b.finished_at)
                    finished[#finished + 1] = {
                        year = math.floor(yr),
                        book_key = bk,
                        vol_id = tostring(b.vol_id or ""),
                        series_title = tostring(b.series_title or ""),
                        title = tostring(b.title or ""),
                        finished_at = fat_sec,
                    }
                end
            end
        end
    end
    while #finished > MAX_FINISHED do table.remove(finished, 1) end
    local dev = type(obj.device) == "string" and trim(obj.device) or "InkStack"
    if dev == "" then dev = "InkStack" end
    return {
        schema = 1,
        device_id = id,
        device = dev:sub(1, 64),
        updated_at = math.max(0, math.floor(tonumber(obj.updated_at) or 0)),
        daily = daily,
        finished = finished,
    }
end

function kbstatssync.encodeGoals(goals)
    if type(goals) ~= "table" then return nil end
    local id = tostring(goals.device_id or ""):lower()
    if not kbstatssync.isValidDeviceId(id) then return nil end
    local payload = {
        schema = 1,
        daily_goal_minutes = math.max(0, math.min(600, math.floor(tonumber(goals.daily_goal_minutes) or 0))),
        yearly_goal_books = math.max(0, math.min(999, math.floor(tonumber(goals.yearly_goal_books) or 0))),
        updated_at = math.max(0, math.floor(tonumber(goals.updated_at) or 0)),
        device_id = id,
    }
    local ok, json = pcall(dkjson.encode, payload)
    if not ok or type(json) ~= "string" or #json > MAX_GOALS_BYTES then return nil end
    return json
end

function kbstatssync.decodeGoals(json)
    if type(json) ~= "string" or json == "" or #json > MAX_GOALS_BYTES then return nil end
    local ok, obj = pcall(dkjson.decode, json)
    if not ok or type(obj) ~= "table" or obj.schema ~= 1 then return nil end
    return {
        schema = 1,
        daily_goal_minutes = math.max(0, math.min(600, math.floor(tonumber(obj.daily_goal_minutes) or 0))),
        yearly_goal_books = math.max(0, math.min(999, math.floor(tonumber(obj.yearly_goal_books) or 0))),
        updated_at = math.max(0, math.floor(tonumber(obj.updated_at) or 0)),
        device_id = type(obj.device_id) == "string" and obj.device_id:lower() or "",
    }
end

function kbstatssync.mergeStats(localDays, localBooks, remoteShards, selfDeviceId)
    local selfId = tostring(selfDeviceId or ""):lower()
    local days = {}
    for k, v in pairs(localDays or {}) do
        local n = math.floor(tonumber(v) or 0)
        if kbstatssync.isValidDateKey(k) and n > 0 then days[k] = n end
    end
    for _, shard in ipairs(remoteShards or {}) do
        if type(shard) == "table" and tostring(shard.device_id or ""):lower() ~= selfId then
            for k, v in pairs(shard.daily or {}) do
                local n = math.floor(tonumber(v) or 0)
                if kbstatssync.isValidDateKey(k) and n > 0 then
                    days[k] = (days[k] or 0) + n
                end
            end
        end
    end
    local fin_map = {}
    local function ingest(b)
        if type(b) ~= "table" then return end
        local fat_sec = kbstatssync.normalizeFinishedAtSec(b.finished_at)
        local yr = tonumber(b.year) or tonumber(os.date("%Y", fat_sec > 0 and fat_sec or os.time()))
        local bk = kbstatssync.normalizedBookKey(b.book_key or b.doc_hash, b.vol_id or b.path, b.title)
        if not yr or bk == "" then return end
        yr = math.floor(yr)
        local comp = yr .. "|" .. bk
        local ex = fin_map[comp]
        if ex then
            if ex.title == "" and b.title and b.title ~= "" then ex.title = b.title end
            if ex.series == "" and (b.series_title or b.series) then ex.series = b.series_title or b.series or "" end
            if ex.finished_at <= 0 or (fat_sec > 0 and fat_sec < ex.finished_at) then ex.finished_at = fat_sec end
        else
            fin_map[comp] = {
                year = yr,
                book_key = bk,
                vol_id = tostring(b.vol_id or ""),
                path = tostring(b.path or ""),
                title = tostring(b.title or ""),
                series = tostring(b.series_title or b.series or ""),
                finished_at = fat_sec,
            }
        end
    end
    for _, b in ipairs(localBooks or {}) do ingest(b) end
    for _, shard in ipairs(remoteShards or {}) do
        if type(shard) == "table" and tostring(shard.device_id or ""):lower() ~= selfId then
            for _, b in ipairs(shard.finished or {}) do ingest(b) end
        end
    end
    local books = {}
    for _, v in pairs(fin_map) do books[#books + 1] = v end
    table.sort(books, function(a, b) return (a.finished_at or 0) < (b.finished_at or 0) end)
    while #books > MAX_FINISHED do table.remove(books, 1) end
    return days, books
end

function kbstatssync.mergeGoals(localDaily, localYearly, localUpdatedAt, remote)
    if type(remote) ~= "table" or (tonumber(remote.updated_at) or 0) <= (tonumber(localUpdatedAt) or 0) then
        return localDaily, localYearly, localUpdatedAt, false
    end
    local d = tonumber(remote.daily_goal_minutes) or 0
    local y = tonumber(remote.yearly_goal_books) or 0
    return (d > 0 and d or nil), (y > 0 and y or nil), tonumber(remote.updated_at) or 0, true
end

function kbstatssync.getCachedShards()
    local shards = get_cache():readSetting("shards")
    if type(shards) ~= "table" then return {} end
    return shards
end

function kbstatssync.saveCachedShards(shards)
    get_cache():saveSetting("shards", shards or {})
    get_cache():saveSetting("last_sync_at", os.time())
    get_cache():flush()
end

function kbstatssync.getLastSyncAt()
    return tonumber(get_cache():readSetting("last_sync_at")) or 0
end

function kbstatssync.getLastError()
    return get_cache():readSetting("last_error")
end

function kbstatssync.clearCache()
    get_cache():saveSetting("shards", {})
    get_cache():saveSetting("last_sync_at", 0)
    get_cache():delSetting("last_error")
    get_cache():flush()
end

local function activeProfile()
    local mode = kbsettings.getStatsSyncMode()
    if mode == "cloud" then return kbwebdav.PROFILE_CLOUD end
    if mode == "source" then return kbwebdav.PROFILE_SOURCE end
    return nil
end

function kbstatssync.isEnabled()
    return activeProfile() ~= nil
end

function kbstatssync.syncNow(kbstatsMod, opts)
    opts = opts or {}
    local profile = opts.profile or activeProfile()
    if not profile then return false, "disabled" end
    local wopts = { profile = profile }
    local okDir, dirErr = kbwebdav.ensureStatsDirs(wopts)
    if not okDir then
        get_cache():saveSetting("last_error", tostring(dirErr or "mkcol_failed"))
        get_cache():flush()
        return false, dirErr
    end
    local selfId = opts.self_device_id or kbwebdavsync.getDeviceId()
    local raw = kbstatsMod.getLocalRaw()
    local nowSec = os.time()
    if opts.push_self ~= false then
        local shard_json = kbstatssync.encodeShard({
            device_id = selfId,
            device = opts.device_name or "KOReader",
            updated_at = nowSec,
            daily = raw.days,
            finished = raw.books,
        })
        if shard_json then
            local code, _, putErr = kbwebdav.putPath(kbstatssync.shardRelPath(selfId), shard_json, nil, wopts)
            if not (code and code >= 200 and code < 300) then
                local msg = tostring(putErr or ("HTTP " .. tostring(code)))
                get_cache():saveSetting("last_error", msg)
                get_cache():flush()
                return false, msg
            end
        end
    end
    if opts.push_goals then
        local g_json = kbstatssync.encodeGoals({
            device_id = selfId,
            daily_goal_minutes = kbstatsMod.getDailyGoalMinutes() or 0,
            yearly_goal_books = kbstatsMod.getYearlyGoalBooks() or 0,
            updated_at = raw.goals_updated_at > 0 and raw.goals_updated_at or nowSec,
        })
        if g_json then
            kbwebdav.putPath(GOALS_PATH, g_json, nil, wopts)
        end
    end
    local items, listErr = kbwebdav.list(DEVICES_DIR, wopts)
    if not items then
        local msg = tostring(listErr or "list_failed")
        get_cache():saveSetting("last_error", msg)
        get_cache():flush()
        return false, msg
    end
    local shards = {}
    local selfLower = tostring(selfId or ""):lower()
    for _, it in ipairs(items) do
        local name = it.name or ""
        if not it.is_dir and name:lower():sub(-5) == ".json" then
            local id = name:sub(1, -6):lower()
            if kbstatssync.isValidDeviceId(id) and id ~= selfLower then
                local body, code = kbwebdav.getPath(DEVICES_DIR .. "/" .. name, wopts)
                if body and code and code >= 200 and code < 300 then
                    local dec = kbstatssync.decodeShard(body, id)
                    if dec then shards[#shards + 1] = dec end
                end
            end
        end
    end
    table.sort(shards, function(a, b) return (a.updated_at or 0) > (b.updated_at or 0) end)
    kbstatssync.saveCachedShards(shards)
    get_cache():delSetting("last_error")
    get_cache():flush()

    local g_body, g_code = kbwebdav.getPath(GOALS_PATH, wopts)
    if g_body and g_code and g_code >= 200 and g_code < 300 then
        local remoteGoals = kbstatssync.decodeGoals(g_body)
        if remoteGoals then
            local d, y, ua, changed = kbstatssync.mergeGoals(
                kbstatsMod.getDailyGoalMinutes(),
                kbstatsMod.getYearlyGoalBooks(),
                raw.goals_updated_at,
                remoteGoals
            )
            if changed then
                kbstatsMod.applyRemoteGoals(d, y, ua)
            end
        end
    end
    logger.info("KavitaBooks: stats synced, remote devices=" .. tostring(#shards))
    return true, nil, #shards
end

function kbstatssync.removeRemoteDevice(deviceId, opts)
    local profile = (opts and opts.profile) or activeProfile()
    if not profile then return false, "disabled" end
    local rel = kbstatssync.shardRelPath(deviceId)
    if not rel then return false, "invalid_device_id" end
    local ok, err = kbwebdav.deletePath(rel, { profile = profile })
    if not ok then return false, err end
    local kept = {}
    local target = tostring(deviceId):lower()
    for _, s in ipairs(kbstatssync.getCachedShards()) do
        if tostring(s.device_id or ""):lower() ~= target then
            kept[#kept + 1] = s
        end
    end
    kbstatssync.saveCachedShards(kept)
    return true
end

return kbstatssync
