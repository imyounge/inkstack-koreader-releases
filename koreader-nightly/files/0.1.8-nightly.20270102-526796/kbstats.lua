--[[--
Kavita Books 本地阅读统计（settings/kavitabooks_stats.lua）
- 只记录通过本插件打开的 Kavita 书籍的阅读时长与读完记录
- 数据只保存在本机，不上传服务器；文件里不保存 API Key / 下载地址 / 封面地址
--]]--

local DataStorage = require("datastorage")
local LuaSettings = require("luasettings")
local logger = require("logger")
local i18n = require("kbi18n")
local _ = i18n._
local T = i18n.T

local kbstats = {}

local store
local function get()
    if not store then
        store = LuaSettings:open(DataStorage:getSettingsDir() .. "/kavitabooks_stats.lua")
    end
    return store
end

local function date_key(ts)
    return os.date("%Y-%m-%d", ts or os.time())
end

local function clamp(n, lo, hi, default)
    n = tonumber(n)
    if not n then return default end
    if n < lo then return lo end
    if n > hi then return hi end
    return math.floor(n)
end

-- 空闲上限：超过 5 分钟没有翻页的时间不计入阅读时长，避免开着书睡着把时间算爆
local IDLE_CAP = 300
local current = nil

-- 阅读目标均为可选：未设置返回 nil，不展示目标进度；传入 nil/0 可清除目标
function kbstats.getDailyGoalMinutes()
    local v = tonumber(get():readSetting("daily_goal_minutes"))
    if not v or v < 1 or v > 600 or v ~= math.floor(v) then return nil end
    return v
end

function kbstats.setDailyGoalMinutes(min, skipTimestamp)
    min = tonumber(min)
    if not min or min <= 0 then
        get():delSetting("daily_goal_minutes")
    else
        get():saveSetting("daily_goal_minutes", clamp(min, 1, 600, 15))
    end
    if not skipTimestamp then
        get():saveSetting("goals_updated_at", os.time())
    end
    get():flush()
end

function kbstats.getYearlyGoalBooks()
    local v = tonumber(get():readSetting("yearly_goal_books"))
    if not v or v < 1 or v > 999 or v ~= math.floor(v) then return nil end
    return v
end

function kbstats.setYearlyGoalBooks(n, skipTimestamp)
    n = tonumber(n)
    if not n or n <= 0 then
        get():delSetting("yearly_goal_books")
    else
        get():saveSetting("yearly_goal_books", clamp(n, 1, 999, 12))
    end
    if not skipTimestamp then
        get():saveSetting("goals_updated_at", os.time())
    end
    get():flush()
end

function kbstats.getGoalsUpdatedAt()
    return math.max(0, math.floor(tonumber(get():readSetting("goals_updated_at")) or 0))
end

function kbstats.applyRemoteGoals(daily, yearly, updatedAt)
    kbstats.setDailyGoalMinutes(daily, true)
    kbstats.setYearlyGoalBooks(yearly, true)
    get():saveSetting("goals_updated_at", math.max(0, math.floor(tonumber(updatedAt) or 0)))
    get():flush()
end

local function read_days()
    local days = get():readSetting("days")
    if type(days) ~= "table" then days = {} end
    return days
end

function kbstats.getLocalRaw()
    local books = get():readSetting("books")
    if type(books) ~= "table" then books = {} end
    return {
        days = read_days(),
        books = books,
        goals_updated_at = kbstats.getGoalsUpdatedAt(),
    }
end

local function add_seconds_to_day(day, delta)
    if not day or not delta or delta <= 0 then return end
    local days = read_days()
    days[day] = (tonumber(days[day]) or 0) + math.floor(delta)
    get():saveSetting("days", days)
end

function kbstats.startReading(file, info)
    if current then kbstats.stopReading(current.file) end
    if not file or file == "" then return end
    info = info or {}
    current = {
        file = file,
        last_ts = os.time(),
        series = type(info.series) == "string" and info.series or "",
        series_id = (type(info.series_id) == "string" or type(info.series_id) == "number")
            and tostring(info.series_id) or nil,
        title = type(info.title) == "string" and info.title or "",
    }
end

-- 翻页等阅读活动时调用：把上一段活动时间计入当天
-- 超过 IDLE_CAP（5 分钟）视为合盖/离开，丢弃该空闲段不计入，仅重置基准时间
function kbstats.touchReading()
    if not current then return end
    local now = os.time()
    local dt = now - (current.last_ts or now)
    if dt <= 0 then return end
    if dt > IDLE_CAP then
        current.last_ts = now
        return
    end
    add_seconds_to_day(date_key(current.last_ts or now), dt)
    current.last_ts = now
end

function kbstats.stopReading(file)
    if not current then return end
    if file and current.file and file ~= current.file then return end
    kbstats.touchReading()
    current = nil
    get():flush()
end

-- isCurrent 用于判断当前正在读的是否为本书（可选）
function kbstats.isReading(file)
    return current ~= nil and (not file or current.file == file)
end

-- 记录一本书读完（按 (年份, 文件路径) 去重：同年重读不重复计数，跨年重读保留历年记录）
function kbstats.recordFinished(file, info)
    if not file or file == "" then return false end
    info = info or {}
    local books = get():readSetting("books")
    if type(books) ~= "table" then books = {} end
    local now = os.time()
    local title = info.title
    if (not title or title == "") and current and current.file == file then
        title = current.title
    end
    if not title or title == "" then
        title = info.filename or _("未命名")
    end
    local series = info.series
    if (not series or series == "") and current and current.file == file then
        series = current.series
    end
    local series_id = info.series_id
    if (not series_id or series_id == "") and current and current.file == file then
        series_id = current.series_id
    end
    local entry = {
        path = tostring(file):sub(1, 1024),
        title = tostring(title):sub(1, 512),
        series = series and tostring(series):sub(1, 512) or "",
        series_id = series_id and tostring(series_id):sub(1, 64) or "",
        doc_hash = type(info.doc_hash) == "string" and info.doc_hash:lower():sub(1, 128) or "",
        vol_id = (type(info.vol_id) == "string" or type(info.vol_id) == "number") and tostring(info.vol_id):sub(1, 128) or "",
        finished_at = now,
    }
    local new_year = os.date("%Y", now)
    for i, b in ipairs(books) do
        if b and b.path == entry.path
            and os.date("%Y", tonumber(b.finished_at) or 0) == new_year then
            -- 同一年重复读完不重复计数，保留首次完成时间
            entry.finished_at = tonumber(b.finished_at) or now
            books[i] = entry
            get():saveSetting("books", books)
            get():flush()
            return true
        end
    end
    books[#books + 1] = entry
    -- 只保留最近 500 本，避免设置文件无限增长
    while #books > 500 do table.remove(books, 1) end
    get():saveSetting("books", books)
    get():flush()
    return true
end

function kbstats.getBooksThisYear(year)
    year = tostring(year or os.date("%Y"))
    local books = get():readSetting("books")
    local out = {}
    if type(books) ~= "table" then return out end
    for _, b in ipairs(books) do
        if type(b) == "table" and os.date("%Y", tonumber(b.finished_at) or 0) == year then
            out[#out + 1] = b
        end
    end
    table.sort(out, function(a, b)
        return (tonumber(a.finished_at) or 0) > (tonumber(b.finished_at) or 0)
    end)
    return out
end

function kbstats.clearAll()
    get():saveSetting("days", {})
    get():saveSetting("books", {})
    get():flush()
    current = nil
end

local function merged_source()
    local local_days = read_days()
    local local_books = get():readSetting("books")
    if type(local_books) ~= "table" then local_books = {} end
    local ok, kbstatssync = pcall(require, "kbstatssync")
    if ok and kbstatssync then
        local okw, kbwebdavsync = pcall(require, "kbwebdavsync")
        local self_id = (okw and kbwebdavsync and kbwebdavsync.getDeviceId) and kbwebdavsync.getDeviceId() or ""
        local cached = kbstatssync.getCachedShards()
        if type(cached) == "table" and #cached > 0 then
            return kbstatssync.mergeStats(local_days, local_books, cached, self_id)
        end
    end
    return local_days, local_books
end

function kbstats.summary(now)
    now = now or os.time()
    local days, all_books = merged_source()
    local today_key = date_key(now)
    local today_seconds = tonumber(days[today_key]) or 0
    local daily_goal_minutes = kbstats.getDailyGoalMinutes()
    local daily_goal_seconds = daily_goal_minutes and (daily_goal_minutes * 60) or nil

    -- 本周（周一开始，周一..周日，对齐 Android / Apple 与中文习惯）
    local t = os.date("*t", now)
    local today_noon = os.time{ year = t.year, month = t.month, day = t.day, hour = 12 }
    local offset = (t.wday == 1) and 6 or (t.wday - 2)
    local monday_noon = today_noon - offset * 86400
    local labels = { _("一"), _("二"), _("三"), _("四"), _("五"), _("六"), _("日") }
    local week = {}
    local week_active = 0
    for i = 0, 6 do
        local d = os.date("*t", monday_noon + i * 86400)
        local key = string.format("%04d-%02d-%02d", d.year, d.month, d.day)
        local sec = tonumber(days[key]) or 0
        if sec >= 60 then week_active = week_active + 1 end
        week[#week + 1] = {
            date = key,
            label = labels[i + 1] or "",
            seconds = sec,
            is_today = key == today_key,
            done = sec >= 60,
        }
    end

    -- 连续阅读天数：当天累计 ≥ 1 分钟（60 秒）计为打卡，与 Apple / Android 一致
    local streak = 0
    local cursor = today_noon
    if today_seconds < 60 then cursor = cursor - 86400 end
    for _ = 1, 3650 do
        local key = date_key(cursor)
        if (tonumber(days[key]) or 0) >= 60 then
            streak = streak + 1
            cursor = cursor - 86400
        else
            break
        end
    end

    local year_str = os.date("%Y", now)
    local year_books = {}
    for _, b in ipairs(all_books) do
        if type(b) == "table" and os.date("%Y", tonumber(b.finished_at) or 0) == year_str then
            year_books[#year_books + 1] = b
        end
    end
    table.sort(year_books, function(a, b)
        return (tonumber(a.finished_at) or 0) > (tonumber(b.finished_at) or 0)
    end)
    local pct = nil
    if daily_goal_seconds and daily_goal_seconds > 0 then
        pct = math.floor(today_seconds / daily_goal_seconds * 100)
        if pct > 100 then pct = 100 end
    end

    return {
        today_seconds = today_seconds,
        daily_goal_minutes = daily_goal_minutes,
        daily_goal_seconds = daily_goal_seconds,
        today_pct = pct,
        week = week,
        week_active = week_active,
        streak = streak,
        year = os.date("%Y", now),
        year_books = year_books,
        year_count = #year_books,
        yearly_goal = kbstats.getYearlyGoalBooks(),
    }
end

function kbstats.formatMinutes(seconds)
    seconds = tonumber(seconds) or 0
    if seconds <= 0 then return _("0 分钟") end
    local mins = math.floor(seconds / 60)
    if mins < 1 then return _("不足 1 分钟") end
    if mins < 60 then return T(_("%1 分钟"), mins) end
    local h = math.floor(mins / 60)
    local m = mins % 60
    if m == 0 then return T(_("%1 小时"), h) end
    return T(_("%1 小时 %2 分钟"), h, m)
end

function kbstats.flush()
    if store then store:flush() end
end

logger.info("KavitaBooks: stats module loaded")
return kbstats