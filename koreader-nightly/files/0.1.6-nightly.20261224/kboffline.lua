--[[--
离线优先（本地优先打开）协调器。

职责（与 UI 解耦，便于在独立 LuaJIT 桩环境下单测）：
- 维护在线 / 离线 / 未知三态；非阻塞读取当前连接状态，不弹任何联网确认框。
- 后台探测与在线刷新的超时常量；状态变更通知订阅者（页面离开后由调用方丢弃回调）。
- 枚举本机已下载书籍（下载目录两层结构，忽略隐藏 / 临时 / sidecar 文件，做完整性校验）。
- 归类「仅在线可用」的功能：离线时 UI 禁用或点按给出说明；本地功能保持可用。

不做：不发起阻塞式网络请求、不弹 WiFi / 联网确认框、不触碰协议契约与同步格式。
--]]

local logger = require("logger")
local i18n = require("kbi18n")
local _ = i18n._
local T = i18n.T

local kboffline = {}

kboffline.STATUS = {
    ONLINE = "online",
    OFFLINE = "offline",
    UNKNOWN = "unknown",
}

-- 后台网络探测 / 在线刷新的合理超时（秒）。实际 HTTP 超时仍由 kbclient / socketutil 控制；
-- 这里作为协调层判定「后台探测已结束」的参考值，UI 文案与单测引用。
kboffline.PROBE_TIMEOUT_SEC = 3

local status = kboffline.STATUS.UNKNOWN
local listeners = {}
local connectivity_checker = nil

-- 可注入的校验 / 进度钩子（默认懒加载运行时模块；桩环境可替换为假实现）。
kboffline._validator = nil   -- function(path) -> boolean
kboffline._progress_reader = nil -- function(path) -> ratio(0..1)|nil, read_at(number)

------------------------------------------------------------------------
-- 连接状态（非阻塞）
------------------------------------------------------------------------

-- 默认连接判定：读 NetworkMgr 缓存的连接状态；无 WiFi 开关的平台（桌面 SDL 等）视为可达。
-- 注意：这里绝不调用 runWhenConnected / beforeWifiAction（那会弹联网确认框并阻塞等待）。
local function default_checker()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if not ok or type(NetworkMgr) ~= "table" then return true end
    local ok2, connected = pcall(function() return NetworkMgr:isConnected() end)
    if not ok2 then return true end
    return connected ~= false
end

--- 注入连接探测函数（测试用）；传 nil 恢复默认。
function kboffline.setConnectivityChecker(fn)
    connectivity_checker = fn
end

--- 非阻塞读取当前是否有网络连接。不弹窗、不等待。
function kboffline.checkConnectivity()
    local fn = connectivity_checker or default_checker
    local ok, res = pcall(fn)
    if not ok then
        logger.warn("KavitaBooks: offline connectivity check failed, assume offline", res)
        return false
    end
    return res ~= false
end

function kboffline.getStatus() return status end
function kboffline.isOffline() return status == kboffline.STATUS.OFFLINE end
function kboffline.isOnline() return status == kboffline.STATUS.ONLINE end

function kboffline.setState(next)
    if next ~= status then
        status = next
        kboffline.notify()
    end
end

function kboffline.markOnline() kboffline.setState(kboffline.STATUS.ONLINE) end
function kboffline.markOffline(reason)
    if reason then logger.info("KavitaBooks: marked offline:", reason) end
    kboffline.setState(kboffline.STATUS.OFFLINE)
end

--- 重置为未知态并清空订阅（测试 / 重新进入书架时用）。
function kboffline.reset()
    status = kboffline.STATUS.UNKNOWN
    listeners = {}
end

--- 订阅状态变更；返回退订函数。
function kboffline.subscribe(cb)
    if type(cb) ~= "function" then return function() end end
    listeners[#listeners + 1] = cb
    return function()
        for i = #listeners, 1, -1 do
            if listeners[i] == cb then table.remove(listeners, i) end
        end
    end
end

function kboffline.notify()
    for _, cb in ipairs(listeners) do
        pcall(cb, status)
    end
end

------------------------------------------------------------------------
-- 本机已下载书籍枚举
------------------------------------------------------------------------

local function default_validator(path)
    local ok, kbdownload = pcall(require, "kbdownload")
    if not ok or type(kbdownload) ~= "table" then return true end
    local ok2, valid = pcall(kbdownload.is_valid_file, path)
    if not ok2 then return false end
    return valid == true
end

-- 解析一级系列目录名末尾的 B-04 隔离后缀（新格式 " [id-<key>]"，兼容历史 " [id:<key>]"）。
-- 返回：干净标题, series_key, 分隔符（"-" 或 ":"）；无后缀时原样返回标题，后两项为 nil。
-- 用贪婪前缀并锚定末尾，避免标题自身含 "[id-..." 时误截断；只读用于展示，不改真实 local_path。
function kboffline.parseSeriesDirName(name)
    if type(name) ~= "string" or name == "" then return name, nil, nil end
    local clean, sep, key = name:match("^(.*) %[id([:%-])([%w_%-]+)%]$")
    if clean and clean ~= "" and key and #key > 0 and #key <= 64 then
        return clean, key, sep
    end
    return name, nil, nil
end

local function is_temp_or_hidden(name)
    if name == "." or name == ".." then return true end
    if name:sub(1, 1) == "." then return true end
    if name:match("%.part$") or name:match("%.tmp$") then return true end
    if name:match("%.sdr$") then return true end
    if name:match("%.bak$") then return true end -- replaceFile 备份残留：不是一本书，不进本机书列表
    return false
end

--- 枚举下载目录内通过完整性校验的本机书籍。
-- 返回：条目数组, skipped_damaged（非忽略文件但校验失败的损坏文件数；忽略项不计入）。
-- 兼容旧的单返回值调用 `local books = kboffline.scanLocalBooks()`。
-- 条目字段：
--   kind="local_read", text=书名(去扩展名), local_path, format, size, mtime,
--   series=一级目录展示名(可空；已剥离 B-04 隔离后缀，同名多目录歧义时保留原始目录名区分),
--   series_key=隔离目录 key(可空), raw_series=原始一级目录名(可空),
--   ratio, read_at
-- 只走本机文件系统，不发起网络请求。无目录 / 无有效文件时返回空数组, 0。
function kboffline.scanLocalBooks(opts)
    opts = opts or {}
    local list = {}
    local skipped_damaged = 0
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok_lfs then return list, 0 end
    local ok_settings, kbsettings = pcall(require, "kbsettings")
    if not ok_settings then return list, 0 end
    local root = kbsettings.getDownloadDir()
    if type(root) ~= "string" or root == "" then return list, 0 end
    if lfs.attributes(root, "mode") ~= "directory" then return list, 0 end

    local validator = kboffline._validator or default_validator
    local reader = kboffline._progress_reader
    local valid_cache = {}
    local function is_valid(path)
        local cached = valid_cache[path]
        if cached == nil then
            local ok_v, res_v = pcall(validator, path)
            cached = ok_v and res_v == true
            valid_cache[path] = cached
        end
        return cached
    end

    -- 预扫描下载根下一级目录：仅统计至少含 1 个非临时有效候选文件的目录；
    -- 同一干净标题对应 ≥2 个此类目录时，展示名保留原始目录名区分（空目录/仅临时或损坏文件不触发歧义）。
    local ambiguous_dirs = {}
    do
        local ok, iter, state = pcall(lfs.dir, root)
        if ok then
            local buckets = {}
            for name in iter, state do
                if not is_temp_or_hidden(name) then
                    local full = root .. "/" .. name
                    local attr = lfs.attributes(full)
                    if attr and attr.mode == "directory" then
                        local has_valid = false
                        local ok_child, child_iter, child_state = pcall(lfs.dir, full)
                        if ok_child then
                            for child in child_iter, child_state do
                                if not is_temp_or_hidden(child) then
                                    local child_full = full .. "/" .. child
                                    local child_attr = lfs.attributes(child_full)
                                    if child_attr and child_attr.mode == "file" and is_valid(child_full) then
                                        has_valid = true
                                        break
                                    end
                                end
                            end
                        end
                        if has_valid then
                            local clean = kboffline.parseSeriesDirName(name)
                            local bucket_key = tostring(clean):lower()
                            buckets[bucket_key] = buckets[bucket_key] or {}
                            buckets[bucket_key][name] = true
                        end
                    end
                end
            end
            for bucket_key, seen in pairs(buckets) do
                local distinct = 0
                for _ in pairs(seen) do distinct = distinct + 1 end
                if distinct >= 2 then ambiguous_dirs[bucket_key] = true end
            end
        end
    end

    local function consider(path, series)
        if not is_valid(path) then
            skipped_damaged = skipped_damaged + 1
            return
        end
        local name = path:match("([^/]+)$") or path
        local base = name:gsub("%.[^%.]+$", "")
        local ext = (name:match("%.([^%.]+)$") or "epub"):lower():gsub("[^%w]", "")
        if ext == "" then ext = "epub" end
        local attr = lfs.attributes(path) or {}
        local ratio, read_at = nil, 0
        if reader then
            local ok_r, r, a = pcall(reader, path)
            if ok_r then ratio, read_at = r, a or 0 end
        end
        list[#list + 1] = {
            kind = "local_read",
            text = base,
            local_path = path,
            format = ext,
            no_cover = true,
            series = series and series.display or nil,
            series_key = series and series.key or nil,
            raw_series = series and series.raw or nil,
            size = attr.size or 0,
            mtime = attr.modification or 0,
            ratio = ratio,
            read_at = read_at or 0,
        }
    end

    local function scan_dir(dir, depth, series)
        local ok, iter, state = pcall(lfs.dir, dir)
        if not ok then return end
        local names = {}
        for name in iter, state do
            if not is_temp_or_hidden(name) then names[#names + 1] = name end
        end
        for _, name in ipairs(names) do
            local full = dir .. "/" .. name
            local attr = lfs.attributes(full)
            if attr and attr.mode == "file" then
                consider(full, series)
            elseif attr and attr.mode == "directory" and depth < 4 then
                local clean, key = kboffline.parseSeriesDirName(name)
                local display = clean
                if ambiguous_dirs[tostring(clean):lower()] then display = name end
                scan_dir(full, depth + 1, { display = display, key = key, raw = name })
            end
        end
    end

    scan_dir(root, 0, nil)

    table.sort(list, function(a, b)
        if (a.read_at or 0) ~= (b.read_at or 0) then return (a.read_at or 0) > (b.read_at or 0) end
        if a.mtime ~= b.mtime then return a.mtime > b.mtime end
        return tostring(a.text) < tostring(b.text)
    end)

    if opts.limit and opts.limit > 0 and #list > opts.limit then
        local out = {}
        for i = 1, opts.limit do out[i] = list[i] end
        return out, skipped_damaged
    end
    return list, skipped_damaged
end

--- 离线兜底视图模型（纯数据，不含控件）：本机书籍列表 + 离线提示副标题 + 空态 / 重试标记。
-- 供 kbpages 渲染与独立单测共用。
function kboffline.buildLocalView(opts)
    local books, skipped_damaged = kboffline.scanLocalBooks(opts)
    skipped_damaged = tonumber(skipped_damaged) or 0
    local notice = _("离线 · 仅显示本地已下载书籍")
    local subtitle = notice
    if #books > 0 then
        subtitle = subtitle .. T(_(" · 本机 %1 本"), #books)
    end
    local damaged_notice = nil
    if skipped_damaged > 0 then
        subtitle = subtitle .. T(_(" · 跳过 %1 个损坏文件"), skipped_damaged)
        damaged_notice = T(_("已跳过 %1 个损坏文件"), skipped_damaged)
    end
    return {
        books = books,
        count = #books,
        skipped_damaged = skipped_damaged,
        damaged_notice = damaged_notice,
        empty = #books == 0,
        notice = notice,
        subtitle = subtitle,
        has_retry = true,
    }
end

------------------------------------------------------------------------
-- 在线专属功能归类
------------------------------------------------------------------------

-- 仅在线可用的动作键；value 为稳定标识（不翻译，用于分支判断）。
kboffline.ONLINE_ACTIONS = {
    remote_browse = "remote_browse",   -- 远端资料库 / 目录浏览
    search = "search",                  -- 在线搜索
    cloud_import = "cloud_import",     -- 云端导入
    download = "download",             -- 下载队列 / 批量下载
    remote_refresh = "remote_refresh", -- 强制刷新远端书架
    progress_sync = "progress_sync",    -- 云端进度同步 / 上传
    update_check = "update_check",      -- 检查插件更新
}

-- 离线时保持可用的本地功能（仅作归类说明，UI 不据此禁用）：
-- 打开本机已下载书籍、本机阅读进度查看、设置、阅读统计与目标、关于 / 安全说明、
-- 书架重命名、删除本机文件、本机列表视图 / 排序、清除封面缓存 / 临时文件。

function kboffline.isOnlineOnly(action)
    return kboffline.ONLINE_ACTIONS[action] ~= nil
end

--- 离线时某动作是否需要拦截。返回 true 表示离线应禁用 / 提示。
function kboffline.shouldBlockOffline(action)
    return kboffline.isOffline() and kboffline.isOnlineOnly(action)
end

--- 离线拦截在线专属动作时给出的轻提示文案（不弹栈、不反复报错）。
function kboffline.blockNotice()
    return _("当前离线，联网后可重试")
end

return kboffline
