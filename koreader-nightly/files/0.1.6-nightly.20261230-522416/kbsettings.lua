--[[--
Kavita Books 设置存储（settings/kavitabooks.lua）
--]]--

local DataStorage = require("datastorage")
local i18n = require("kbi18n")
local _ = i18n._
local T = i18n.T
local LuaSettings = require("luasettings")
local logger = require("logger")

local kbsettings = {}

-- 不内置任何服务器地址：首次使用由用户在设置页填写（示例见 README）

local settings
local function get()
    if not settings then
        settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/kavitabooks.lua")
        -- 旧配置自动迁移：只有 server + api_key 时 → 书源 Kavita 预设 + 进度源跟随书源（不改动旧字段）
        local changed = false
        if settings:readSetting("book_source_type") == nil then
            settings:saveSetting("book_source_type", "kavita")
            changed = true
        end
        if settings:readSetting("progress_source_type") == nil then
            settings:saveSetting("progress_source_type", "follow")
            changed = true
        end
        if changed then settings:flush() end
    end
    return settings
end

-- 读取密码类字段：保留原样，不 trim（仅用于比较/帮助文案，不写日志）
local function readRaw(key)
    local v = get():readSetting(key)
    return type(v) == "string" and v or ""
end


local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function kbsettings.normalizeUrl(url)
    local s = trim(url)
    if s == "" then return "" end
    s = s:gsub("/+$", "")
    if not s:match("^[Hh][Tt][Tt][Pp][Ss]?://") then
        s = "https://" .. s
    else
        s = s:gsub("^(%a+)://", function(scheme) return scheme:lower() .. "://" end, 1)
    end
    return s
end

function kbsettings.getServer()
    return kbsettings.normalizeUrl(get():readSetting("server"))
end

function kbsettings.setServer(url)
    get():saveSetting("server", trim(url))
    get():flush()
end

function kbsettings.getApiKey()
    return trim(get():readSetting("api_key"))
end

function kbsettings.setApiKey(key)
    get():saveSetting("api_key", trim(key))
    get():flush()
end

-- ================= 多后端连接模型（FR-17）：书源槽 + 进度源槽 =================

function kbsettings.normalizeBookSourceType(v)
    local s = trim(v):lower()
    if s == "opds" or s == "webdav" then return s end
    return "kavita"
end

function kbsettings.normalizeProgressSourceType(v)
    local s = trim(v):lower()
    if s == "kosync" or s == "off" then return s end
    return "follow"
end

function kbsettings.getBookSourceType()
    local saved = get():readSetting("book_source_type")
    if saved == nil or trim(saved) == "" then return "kavita" end
    return kbsettings.normalizeBookSourceType(saved)
end

function kbsettings.setBookSourceType(v)
    get():saveSetting("book_source_type", kbsettings.normalizeBookSourceType(v))
    get():flush()
end

function kbsettings.getBookSourceLabel()
    local t = kbsettings.getBookSourceType()
    if t == "opds" then return _("通用 OPDS") end
    if t == "webdav" then return "WebDAV" end
    return "Kavita"
end

function kbsettings.getProgressSourceType()
    local saved = get():readSetting("progress_source_type")
    if saved == nil or trim(saved) == "" then return "follow" end
    return kbsettings.normalizeProgressSourceType(saved)
end

function kbsettings.setProgressSourceType(v)
    get():saveSetting("progress_source_type", kbsettings.normalizeProgressSourceType(v))
    get():flush()
end

function kbsettings.getProgressSourceLabel()
    local t = kbsettings.getProgressSourceType()
    if t == "kosync" then return _("标准 kosync") end
    if t == "off" then return _("关闭（仅本地）") end
    return _("跟随书源")
end

-- 通用 OPDS 书源（阶段 1 只保存配置与校验）
function kbsettings.getOpdsUrl()
    return kbsettings.normalizeUrl(get():readSetting("opds_url"))
end
function kbsettings.setOpdsUrl(url)
    get():saveSetting("opds_url", trim(url))
    get():flush()
end
function kbsettings.getOpdsUsername()
    return trim(get():readSetting("opds_username"))
end
function kbsettings.setOpdsUsername(v)
    get():saveSetting("opds_username", trim(v))
    get():flush()
end
function kbsettings.getOpdsPassword()
    return readRaw("opds_password")
end
function kbsettings.setOpdsPassword(v)
    get():saveSetting("opds_password", type(v) == "string" and v or "")
    get():flush()
end

-- WebDAV 书源（阶段 1 只保存配置与校验）
function kbsettings.getWebdavUrl()
    return kbsettings.normalizeUrl(get():readSetting("webdav_url"))
end
function kbsettings.setWebdavUrl(url)
    get():saveSetting("webdav_url", trim(url))
    get():flush()
end
function kbsettings.getWebdavUsername()
    return trim(get():readSetting("webdav_username"))
end
function kbsettings.setWebdavUsername(v)
    get():saveSetting("webdav_username", trim(v))
    get():flush()
end
function kbsettings.getWebdavPassword()
    return readRaw("webdav_password")
end
function kbsettings.setWebdavPassword(v)
    get():saveSetting("webdav_password", type(v) == "string" and v or "")
    get():flush()
end

-- ================= FR-26：本地导入云同步根（与书源解耦；当前仅 WebDAV） =================
-- 独立 raw keys：不复用书源 webdav_*，避免书源与云同步目标耦合。
-- 解析语义与 Android SettingsStore.effectiveCloudConfig() 对齐：
--   显式 cloud_sync_url 优先；否则开启复用且 WebDAV 书源已配置时回退书源 WebDAV 的 url/user/password。

function kbsettings.getCloudSyncUrl()
    return kbsettings.normalizeUrl(get():readSetting("cloud_sync_url"))
end
function kbsettings.setCloudSyncUrl(url)
    get():saveSetting("cloud_sync_url", trim(url))
    get():flush()
end
function kbsettings.getCloudSyncUsername()
    return trim(get():readSetting("cloud_sync_username"))
end
function kbsettings.setCloudSyncUsername(v)
    get():saveSetting("cloud_sync_username", trim(v))
    get():flush()
end
function kbsettings.getCloudSyncPassword()
    return readRaw("cloud_sync_password")
end
function kbsettings.setCloudSyncPassword(v)
    get():saveSetting("cloud_sync_password", type(v) == "string" and v or "")
    get():flush()
end
-- 「复用 WebDAV 书源」快捷开关：默认开；未单独填写云同步地址时回退书源 WebDAV 配置。
function kbsettings.getCloudSyncReuseWebdav()
    local v = get():readSetting("cloud_sync_reuse_webdav")
    if v == nil then return true end
    return v and true or false
end
function kbsettings.setCloudSyncReuseWebdav(on)
    get():saveSetting("cloud_sync_reuse_webdav", on and true or false)
    get():flush()
end

-- 有效云同步配置。返回 { url, username, password, source="explicit"|"reuse_webdav"|"none", reuse=bool }
-- 不含 force 等额外字段；协议契约（远端目录 / v1 JSON 字段）不在此层变更。
function kbsettings.effectiveCloudSyncConfig()
    local reuse = kbsettings.getCloudSyncReuseWebdav()
    local explicit_url = kbsettings.getCloudSyncUrl()
    if explicit_url ~= "" then
        return {
            url = explicit_url,
            username = kbsettings.getCloudSyncUsername(),
            password = kbsettings.getCloudSyncPassword(),
            source = "explicit",
            reuse = reuse,
        }
    end
    if reuse and kbsettings.getWebdavUrl() ~= "" then
        return {
            url = kbsettings.getWebdavUrl(),
            username = kbsettings.getWebdavUsername(),
            password = kbsettings.getWebdavPassword(),
            source = "reuse_webdav",
            reuse = true,
        }
    end
    return { url = "", username = "", password = "", source = "none", reuse = reuse }
end

function kbsettings.isCloudSyncConfigured()
    return kbsettings.effectiveCloudSyncConfig().url ~= ""
end

-- 界面展示「解析后的实际进度目标」（FR-26 ②），不只显示源类型名称。
-- 仅用于文案；host/地址来自本机配置，不写入日志或远端记录。
function kbsettings.getProgressTargetDescription()
    local mode = kbsettings.getProgressSyncMode()
    local function host_of(url)
        local s = trim(url)
        if s == "" then return _("未配置") end
        return s
    end
    if mode == "kavita" then
        return T(_("Kavita 内置 kosync：%1"), host_of(kbsettings.getServer()))
    elseif mode == "kosync" then
        return T(_("标准 kosync：%1"), host_of(kbsettings.getKosyncUrl()))
    elseif mode == "webdav" then
        return T(_("WebDAV 进度文件：%1"), host_of(kbsettings.getWebdavUrl()))
    end
    return _("仅本机")
end

-- 标准 kosync（KOReader 端不内置客户端，仅存配置并切换说明文案；由自带 Progress sync 使用）
function kbsettings.getKosyncUrl()
    return kbsettings.normalizeUrl(get():readSetting("kosync_url"))
end
function kbsettings.setKosyncUrl(url)
    get():saveSetting("kosync_url", trim(url))
    get():flush()
end
function kbsettings.getKosyncUsername()
    return trim(get():readSetting("kosync_username"))
end
function kbsettings.setKosyncUsername(v)
    get():saveSetting("kosync_username", trim(v))
    get():flush()
end
function kbsettings.getKosyncPassword()
    return readRaw("kosync_password")
end
function kbsettings.setKosyncPassword(v)
    get():saveSetting("kosync_password", type(v) == "string" and v or "")
    get():flush()
end

-- 有效进度同步模式：kavita / kosync / local
function kbsettings.getProgressSyncMode()
    local progress_type = kbsettings.getProgressSourceType()
    if progress_type == "off" then return "local" end
    local function kosync_complete()
        return kbsettings.getKosyncUrl() ~= ""
            and kbsettings.getKosyncUsername() ~= ""
            and kbsettings.getKosyncPassword() ~= ""
    end
    if progress_type == "kosync" then
        return kosync_complete() and "kosync" or "local"
    end
    -- follow
    local book_type = kbsettings.getBookSourceType()
    if book_type == "kavita" then
        if kbsettings.getServer() ~= "" and kbsettings.getApiKey() ~= "" then return "kavita" end
        return "local"
    elseif book_type == "opds" then
        -- 通用 OPDS：未单独配置标准 kosync 时仅本地
        return kosync_complete() and "kosync" or "local"
    elseif book_type == "webdav" then
        -- WebDAV 书源 + 进度源跟随：使用插件内置的 WebDAV 进度文件协议 v1（D-27）
        if kbsettings.isConfigured() then return "webdav" end
        return "local"
    end
    return "local"
end

-- URL 校验（允许省略协议并自动补 https；有协议时必须是 http/https）
function kbsettings.validateUrl(url, label)
    local raw = trim(url)
    label = label or _("地址")
    if raw == "" then return _("请填写") .. label end
    if #raw > 2048 or raw:find("[%s\"'<>]") then
        return label .. _("格式不正确")
    end
    local scheme = raw:match("^(%a[%w+.-]*)://")
    if scheme and scheme:lower() ~= "http" and scheme:lower() ~= "https" then
        return label .. _("仅支持 http:// 或 https://")
    end
    local norm = kbsettings.normalizeUrl(raw)
    local norm_scheme = norm:match("^(%a+)://")
    if norm_scheme ~= "http" and norm_scheme ~= "https" then
        return label .. _("仅支持 http:// 或 https://")
    end
    return nil
end

function kbsettings.validateBookSourceFields(kind, fields)
    fields = fields or {}
    kind = kbsettings.normalizeBookSourceType(kind or kbsettings.getBookSourceType())
    if kind == "kavita" then
        local e = kbsettings.validateUrl(fields.server or "", _("服务器地址"))
        if e then return e end
        local key = trim(fields.api_key or "")
        if key == "" then return _("请填写 API Key") end
        if #key > 512 or key:find("%s") then return _("API Key 格式不正确（不能包含空格）") end
        return nil
    elseif kind == "opds" then
        local e = kbsettings.validateUrl(fields.url or "", _("OPDS 根 URL"))
        if e then return e end
        local u = trim(fields.username or "")
        local p = type(fields.password) == "string" and fields.password or ""
        if u == "" and p ~= "" then return _("填写 OPDS 密码时请同时填写用户名（无账号时两者留空）") end
        if u ~= "" and p == "" then return _("请同时填写 OPDS 密码（无账号时两者留空）") end
        return nil
    elseif kind == "webdav" then
        local e = kbsettings.validateUrl(fields.url or "", _("WebDAV 根 URL"))
        if e then return e end
        local u = trim(fields.username or "")
        local p = type(fields.password) == "string" and fields.password or ""
        -- 匿名 WebDAV 允许两者都留空；填写其中一个时必须成对填写
        if u == "" and p ~= "" then return _("填写 WebDAV 密码时请同时填写用户名（无账号时两者留空）") end
        if u ~= "" and p == "" then return _("请同时填写 WebDAV 密码（无账号时两者留空）") end
        return nil
    end
    return _("未知书源类型")
end

function kbsettings.validateProgressFields(kind, fields)
    fields = fields or {}
    kind = kbsettings.normalizeProgressSourceType(kind or kbsettings.getProgressSourceType())
    if kind ~= "kosync" then return nil end
    local e = kbsettings.validateUrl(fields.url or "", _("kosync 地址"))
    if e then return e end
    if trim(fields.username or "") == "" then return _("请填写 kosync 用户名") end
    if (type(fields.password) == "string" and fields.password or "") == "" then return _("请填写 kosync 密码") end
    return nil
end

-- 下载目录合法性：绝对路径、不能是根目录、不能包含 NUL 或 "." / ".." 路径段
function kbsettings.isValidDownloadDir(dir)
    if type(dir) ~= "string" or dir == "" then return false end
    if dir:sub(1, 1) ~= "/" or dir == "/" then return false end
    if dir:find("%z") then return false end
    for seg in dir:gmatch("[^/]+") do
        if seg == "." or seg == ".." then return false end
    end
    return true
end

function kbsettings.getDefaultDownloadDir()
    return DataStorage:getDataDir() .. "/kavita"
end

function kbsettings.getRawDownloadDir()
    return trim(get():readSetting("download_dir"))
end

function kbsettings.getDownloadDir()
    local default_dir = kbsettings.getDefaultDownloadDir()
    local d = trim(get():readSetting("download_dir"))
    if d == "" then return default_dir end
    d = d:gsub("/+$", "")
    -- 空串、相对路径、根目录或含 .. 的路径都回退默认目录，避免删除/清理越界
    if not kbsettings.isValidDownloadDir(d) then return default_dir end
    return d
end

function kbsettings.setDownloadDir(dir)
    get():saveSetting("download_dir", trim(dir))
    get():flush()
end

function kbsettings.isConfigured()
    local t = kbsettings.getBookSourceType()
    if t == "opds" then
        return kbsettings.getOpdsUrl() ~= ""
    elseif t == "webdav" then
        return kbsettings.getWebdavUrl() ~= ""
    end
    return kbsettings.getServer() ~= "" and kbsettings.getApiKey() ~= ""
end

-- 是否已存在任一有效书源配置（三种书源任一完成）；用于区分「全新首开」与「切换书源后未填完」
function kbsettings.hasAnyConfiguredSource()
    if kbsettings.getServer() ~= "" and kbsettings.getApiKey() ~= "" then return true end
    if kbsettings.getOpdsUrl() ~= "" then return true end
    if kbsettings.getWebdavUrl() ~= "" then return true end
    return false
end

-- 可选 Kavita REST API 增强（默认开启：自动探测，失败静默回退 OPDS）
function kbsettings.getApiEnhanced()
    local v = get():readSetting("api_enhanced")
    if v == nil then return true end
    return v and true or false
end

function kbsettings.setApiEnhanced(on)
    get():saveSetting("api_enhanced", on and true or false)
    get():flush()
end

-- 视图模式：grid（封面网格）/ list（列表）
function kbsettings.getViewMode()
    local v = trim(get():readSetting("view_mode"))
    if v == "list" then return "list" end
    return "grid"
end

function kbsettings.setViewMode(v)
    get():saveSetting("view_mode", v == "list" and "list" or "grid")
    get():flush()
end

-- 封面大小：small / medium / large（默认 medium）；其余值一律回退 medium
function kbsettings.getCoverSize()
    local v = get():readSetting("cover_size")
    if v == "small" or v == "large" then return v end
    return "medium"
end

function kbsettings.setCoverSize(v)
    get():saveSetting("cover_size", (v == "small" or v == "large") and v or "medium")
    get():flush()
end

-- 阅读性能档位：saving（省内存，默认档位之一）/ smooth（流畅）；未手动选择过时返回 nil，表示按设备自动判定
local PERF_MODE_SAVING = "saving"
local PERF_MODE_SMOOTH = "smooth"

-- 读取设备内存信息（Linux 系 /proc）：
-- avail/total 为字节，avail 与 KOReader util.calcFreeMem 一致（MemAvailable 的 85% 保守值）；
-- rss 为当前 KOReader 进程常驻内存字节；无 /proc 的平台（macOS/Windows）对应字段为 nil。
function kbsettings.getMemoryInfo()
    local info = { avail = nil, total = nil, rss = nil }
    local ok, util = pcall(require, "util")
    if ok and util and type(util.calcFreeMem) == "function" then
        local ok2, avail, total = pcall(util.calcFreeMem)
        if ok2 then
            info.avail = avail
            info.total = total
        end
    end
    local status = io.open("/proc/self/status", "r")
    if status then
        for line in status:lines() do
            local kb = line:match("^VmRSS:%s*(%d+)%s*kB")
            if kb then
                info.rss = tonumber(kb) * 1024
                break
            end
        end
        status:close()
    end
    if not info.rss then
        local statm = io.open("/proc/self/statm", "r")
        if statm then
            local _, pages = statm:read("*number", "*number")
            statm:close()
            if pages then info.rss = pages * 4096 end
        end
    end
    return info
end

-- 首次运行/未手动选择时的默认档位：
-- 墨水屏真机（内存通常较小）默认省内存；桌面等非墨水屏设备默认流畅；
-- 非墨水屏但总内存不足 700MB 的小内存设备也回退省内存。
function kbsettings.autoPerfMode()
    local dev
    pcall(function() dev = require("device") end)
    local eink = false
    if dev then
        local ok, v = pcall(function()
            if type(dev.hasEinkScreen) == "function" then return dev:hasEinkScreen() end
            return dev.hasEinkScreen
        end)
        eink = (ok and v) and true or false
    end
    if eink then return PERF_MODE_SAVING end
    local info = kbsettings.getMemoryInfo()
    if info.total and info.total > 0 and info.total < 700 * 1024 * 1024 then
        return PERF_MODE_SAVING
    end
    return PERF_MODE_SMOOTH
end

-- 用户手动选择并持久化的档位；从未手动选过返回 nil（走自动默认）
function kbsettings.getPerfModeSetting()
    local v = get():readSetting("perf_mode")
    if v == PERF_MODE_SAVING or v == PERF_MODE_SMOOTH then return v end
    return nil
end

function kbsettings.getPerfMode()
    return kbsettings.getPerfModeSetting() or kbsettings.autoPerfMode()
end

function kbsettings.setPerfMode(v)
    if v ~= PERF_MODE_SAVING and v ~= PERF_MODE_SMOOTH then return end
    get():saveSetting("perf_mode", v)
    get():flush()
end

-- 当前生效的阅读性能参数表（KbScrollGrid 在初始化与 PerfModeChanged 时读取并缓存）：
-- 两档都保留单元格虚拟化，只调整挂载/保留窗口、封面缓存预算、预取策略与停稳批量加载。
function kbsettings.getPerfProfile()
    if kbsettings.getPerfMode() == PERF_MODE_SMOOTH then
        return {
            mode = PERF_MODE_SMOOTH,
            cell_mount_screens = 0.5,
            cell_unmount_screens = 0.75,
            cover_cache_budget_kb = 2400,
            cover_row_min_visible_ratio = 0.10,
            cover_preload_mode = "balanced",
            scroll_quiet_delay = 0.12,
            cover_tick_batch = 9,
        }
    end
    return {
        mode = PERF_MODE_SAVING,
        cell_mount_screens = 0.2,
        cell_unmount_screens = 0.3,
        cover_cache_budget_kb = 1400,
        cover_row_min_visible_ratio = 0.25,
        cover_preload_mode = "directional",
        scroll_quiet_delay = 0.2,
        cover_tick_batch = 6,
    }
end

-- 设置页只读信息行：设备可用/总内存 + KOReader 进程占用；无 /proc 的平台明确提示不可读
function kbsettings.getMemoryInfoLabel()
    local info = kbsettings.getMemoryInfo()
    if not info.total or not info.avail then
        return _("设备内存：当前平台不可读取")
    end
    local function mb(bytes)
        return string.format("%.0f", bytes / (1024 * 1024))
    end
    if info.rss then
        return T(_("设备内存：可用 %1 MB / 共 %2 MB · KOReader 进程 %3 MB"),
            mb(info.avail), mb(info.total), mb(info.rss))
    end
    return T(_("设备内存：可用 %1 MB / 共 %2 MB"), mb(info.avail), mb(info.total))
end

-- 插件界面语言：auto（跟随 KOReader，默认）/ zh（简体中文）/ en（English）；其余值一律回退 auto
-- 由 kbi18n.lua 在模块加载时读取（重启 KOReader 后生效）
function kbsettings.getUILanguage()
    local v = get():readSetting("ui_language")
    if v == "zh" or v == "en" then return v end
    return "auto"
end

function kbsettings.setUILanguage(v)
    get():saveSetting("ui_language", (v == "zh" or v == "en") and v or "auto")
    get():flush()
end

-- 排序模式：按界面上下文分别保存（home / library / series），默认 "default"
function kbsettings.getSortMode(context)
    local v = trim(get():readSetting("sort_" .. tostring(context or "home")))
    if v == "" then return "default" end
    return v
end

function kbsettings.setSortMode(context, v)
    get():saveSetting("sort_" .. tostring(context or "home"), trim(v) ~= "" and trim(v) or "default")
    get():flush()
end

-- 资料库自定义顺序：只保存稳定 key（"id:<id>" 或 "title:<库名>"），不保存 href / api key
function kbsettings.getLibraryOrder()
    local v = get():readSetting("library_order")
    local out = {}
    if type(v) == "table" then
        for _, k in ipairs(v) do
            if type(k) == "string" and k ~= "" and #k <= 256 then
                out[#out + 1] = k
            end
        end
    end
    return out
end

function kbsettings.setLibraryOrder(list)
    local clean = {}
    for _, k in ipairs(list or {}) do
        if type(k) == "string" and k ~= "" and #k <= 256 then
            clean[#clean + 1] = k
        end
    end
    get():saveSetting("library_order", clean)
    get():flush()
end

-- 退出书籍后自动返回 Kavita 书架（默认开；关闭后恢复 KOReader/SimpleUI 原有返回行为）
function kbsettings.getReturnToBookshelf()
    local v = get():readSetting("return_to_bookshelf")
    if v == nil then return true end
    return v and true or false
end

function kbsettings.setReturnToBookshelf(on)
    get():saveSetting("return_to_bookshelf", on and true or false)
    get():flush()
end

-- 启动 KOReader 时自动进入墨栈书架（默认开；仅进程首次启动的 FileManager 生效，可在根页返回 KOReader）
function kbsettings.getAutoOpenOnStartup()
    local v = get():readSetting("auto_open_bookshelf_on_start")
    if v == nil then return true end
    return v and true or false
end

function kbsettings.setAutoOpenOnStartup(on)
    get():saveSetting("auto_open_bookshelf_on_start", on and true or false)
    get():flush()
end

-- 插件更新：打开书架时自动检查（默认开；仅提示，不自动覆盖文件）
function kbsettings.getUpdateAutoCheck()
    local v = get():readSetting("update_auto_check")
    if v == nil then return true end
    return v and true or false
end

function kbsettings.setUpdateAutoCheck(on)
    get():saveSetting("update_auto_check", on and true or false)
    get():flush()
end

-- 更新通道：stable（默认）/ nightly（尝鲜）。
-- 是否真正提供 Nightly 由 kbupdate.supportsNightly()（NIGHTLY_MANIFEST_URL 非空）决定；不支持时 kbupdate 一律回退稳定清单。
function kbsettings.getUpdateChannel()
    local v = trim(get():readSetting("update_channel"))
    if v == "nightly" then return "nightly" end
    return "stable"
end

function kbsettings.setUpdateChannel(v)
    get():saveSetting("update_channel", v == "nightly" and "nightly" or "stable")
    get():flush()
end

function kbsettings.getUpdateLastCheck()
    local v = tonumber(get():readSetting("update_last_check"))
    if not v or v < 0 then return 0 end
    return v
end

function kbsettings.setUpdateLastCheck(ts)
    get():saveSetting("update_last_check", tonumber(ts) or 0)
    get():flush()
end

-- 用户选择「稍后」的版本号：同一版本不重复弹提示（手动检查仍会显示）
function kbsettings.getUpdateSkippedVersion()
    return trim(get():readSetting("update_skipped_version"))
end

function kbsettings.setUpdateSkippedVersion(v)
    get():saveSetting("update_skipped_version", trim(v))
    get():flush()
end

-- 更新源清单地址覆盖（默认使用插件内置 HTTPS 地址；测试/自托管时可覆盖）
function kbsettings.getUpdateUrl()
    return trim(get():readSetting("update_url"))
end

function kbsettings.setUpdateUrl(url)
    get():saveSetting("update_url", trim(url))
    get():flush()
end

-- OPDS 根地址（含 api key）
function kbsettings.getOpdsBase()
    -- Kavita 专属路径；其他书源在阶段 2/3 单独实现浏览，不复用 Kavita OPDS 地址
    if kbsettings.getBookSourceType() ~= "kavita" then return nil end
    local key = kbsettings.getApiKey()
    if key == "" then return nil end
    return kbsettings.getServer() .. "/api/opds/" .. key
end

-- 书架显示名称（空或超长时回退默认；仅用于界面显示）
local DEFAULT_SHELF_NAME = _("我的书架")
function kbsettings.getDefaultShelfName()
    return DEFAULT_SHELF_NAME
end

-- 与 main.lua 校验一致：最多 24 个字符（按 UTF-8 字符计，不是字节）
local MAX_SHELF_NAME_CHARS = 24
-- 按 UTF-8 字符截断：只保留完整的多字节序列，绝不产生残缺 UTF-8（LuaJIT 无 utf8 库）
local function clamp_shelf_name(s)
    local chars = {}
    for ch in tostring(s or ""):gmatch("[\1-\127\194-\244][\128-\191]*") do
        chars[#chars + 1] = ch
    end
    if #chars <= MAX_SHELF_NAME_CHARS then return table.concat(chars) end
    return table.concat(chars, "", 1, MAX_SHELF_NAME_CHARS)
end

function kbsettings.getRawShelfName()
    return trim(get():readSetting("shelf_name"))
end

function kbsettings.getShelfName()
    local s = trim(get():readSetting("shelf_name"))
    if s == "" then return DEFAULT_SHELF_NAME end
    -- 历史超长值同样按字符安全截断
    return clamp_shelf_name(s)
end

function kbsettings.setShelfName(name)
    local s = clamp_shelf_name(trim(name))
    get():saveSetting("shelf_name", s)
    get():flush()
end

-- 首页顶部是否显示阅读概览（默认开）
function kbsettings.getShowStatsHome()
    local v = get():readSetting("show_stats_home")
    if v == nil then return true end
    return v and true or false
end

function kbsettings.setShowStatsHome(on)
    get():saveSetting("show_stats_home", on and true or false)
    get():flush()
end

-- 跨设备阅读统计同步模式："off" | "cloud" | "source"
function kbsettings.getStatsSyncMode()
    local v = get():readSetting("stats_sync_mode")
    if v == "cloud" or v == "source" then return v end
    return "off"
end

function kbsettings.setStatsSyncMode(mode)
    if mode ~= "cloud" and mode ~= "source" then mode = "off" end
    get():saveSetting("stats_sync_mode", mode)
    get():flush()
end

-- 工具栏是否显示「在线搜索 / 本地过滤」胶囊（默认开；所有书架页统一遵循此开关）
function kbsettings.getToolbarSearch()
    local v = get():readSetting("toolbar_search")
    if v == nil then return true end
    return v == true
end

function kbsettings.setToolbarSearch(on)
    get():saveSetting("toolbar_search", on and true or false)
    get():flush()
end

-- 封面缓存上限（MB）：50 / 100（默认）/ 200 / 0（不限）；其余值（含 nil）一律回退 100
function kbsettings.getCoverCacheLimitMB()
    local v = get():readSetting("cover_cache_limit_mb")
    if v == 50 or v == 200 or v == 0 then return v end
    return 100
end

function kbsettings.setCoverCacheLimitMB(v)
    get():saveSetting("cover_cache_limit_mb", (v == 50 or v == 200 or v == 0) and v or 100)
    get():flush()
end

-- 从 Kavita 系列打开的阅读上下文，用于 KOReader 重启后仍能识别「下一话」。
-- 只持久化安全字段：绝不保存 download_url / cover / href / api key。
local function clean_book_for_disk(b)
    if type(b) ~= "table" then return nil end
    local out = {}
    if type(b.text) == "string" then out.text = b.text:sub(1, 512) end
    if type(b.filename) == "string" then out.filename = b.filename:sub(1, 512) end
    if type(b.format) == "string" then out.format = b.format:sub(1, 16) end
    if type(b.mime) == "string" then out.mime = b.mime:sub(1, 128) end
    if type(b.size) == "number" then out.size = b.size end
    if type(b.pages) == "number" then out.pages = b.pages end
    if type(b.progress) == "number" then out.progress = b.progress end
    if type(b.is_continue) == "boolean" then out.is_continue = b.is_continue end
    if type(b.collection) == "string" then out.collection = b.collection:sub(1, 512) end
    if type(b.group_position) == "number" then out.group_position = b.group_position end
    return out
end

local function clean_session_url(u)
    if type(u) ~= "string" or u == "" or #u > 2048 then return nil end
    if u:find("[%s%z]") then return nil end
    local rest = u:match("^https?://(.+)$")
    if not rest then return nil end
    local authority = rest:match("^([^/?#]+)") or ""
    if authority:find("@", 1, true) then return nil end
    return u
end

function kbsettings.setReadingSession(sess)
    if type(sess) ~= "table" or type(sess.path) ~= "string" or sess.path == "" then
        get():saveSetting("reading_session", nil)
        get():flush()
        return
    end
    local books = {}
    for _, b in ipairs(sess.books or {}) do
        local cb = clean_book_for_disk(b)
        if cb and (cb.filename or cb.text) then
            books[#books + 1] = cb
        end
    end
    if #books == 0 then
        get():saveSetting("reading_session", nil)
        get():flush()
        return
    end
    local skey
    if type(sess.series_key) == "string" or type(sess.series_key) == "number" then
        local s = tostring(sess.series_key)
        if #s <= 64 and s:match("^[%w_%-]+$") then
            skey = s
        end
    end
    local clean = {
        path = sess.path:sub(1, 1024),
        series_title = type(sess.series_title) == "string" and sess.series_title:sub(1, 512) or "",
        series_id = (type(sess.series_id) == "string" or type(sess.series_id) == "number")
            and tostring(sess.series_id):sub(1, 64) or nil,
        series_key = skey,
        index = tonumber(sess.index) or 1,
        label = type(sess.label) == "string" and sess.label:sub(1, 512) or "",
        books = books,
        generic_opds = sess.generic_opds and true or nil,
        feed_url = clean_session_url(sess.feed_url),
        feed_title = type(sess.feed_title) == "string" and sess.feed_title:sub(1, 512) or nil,
        webdav = sess.webdav and true or nil,
        webdav_dir = type(sess.webdav_dir) == "string" and sess.webdav_dir:gsub("%z", ""):sub(1, 1024) or nil,
    }
    get():saveSetting("reading_session", clean)
    get():flush()
end

function kbsettings.getReadingSession()
    local v = get():readSetting("reading_session")
    if type(v) ~= "table" then return nil end
    if type(v.path) ~= "string" or v.path == "" then return nil end
    if type(v.books) ~= "table" or #v.books == 0 then return nil end
    return v
end

function kbsettings.clearReadingSession()
    get():saveSetting("reading_session", nil)
    get():flush()
end

-- 重置缓存（设置改变后调用）
function kbsettings.reload()
    settings = nil
end

function kbsettings.flush()
    if settings then settings:flush() end
end

logger.info("KavitaBooks: settings module loaded")
return kbsettings