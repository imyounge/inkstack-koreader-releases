--[[--
Kavita 书架页面流程：首页（最近阅读 + 资料库）→ 库内系列网格 → 系列卷册列表 → 下载并打开
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local ButtonDialog = require("ui/widget/buttondialog")
local CenterContainer = require("ui/widget/container/centercontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local Event = require("ui/event")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InfoMessage = require("ui/widget/infomessage")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local LineWidget = require("ui/widget/linewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local NetworkMgr = require("ui/network/manager")
local ProgressWidget = require("ui/widget/progresswidget")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local socket = require("socket")
local util = require("util")
local i18n = require("kbi18n")
local _ = i18n._
local T = i18n.T

local KbGrid = require("kbgrid")
local KBClient = require("kbclient")
local kbcloud = require("kbcloud")
local kbapi = require("kbapi")
local kbcover = require("kbcover")
local kbdownload = require("kbdownload")
local kbfingerprint = require("kbfingerprint")
local kbgopds = require("kbgopds")
local kbopds = require("kbopds")
local kbsettings = require("kbsettings")
local kbstats = require("kbstats")
local kbstatssync = require("kbstatssync")
local kbupdate = require("kbupdate")
local kbwebdav = require("kbwebdav")
local kbwebdavsync = require("kbwebdavsync")
local kboffline = require("kboffline")

local kbpages = {}
kbpages._webdav_dir_cache = {}
kbpages._gopds_feed_cache = {}

local Screen = Device.screen
local function px(n) return Screen:scaleBySize(n) end
local function text_height_px(fs, bold)
    local tw = TextWidget:new{ text = "测Ag", face = Font:getFace("cfont", fs), bold = bold and true or false }
    local sz = tw:getSize()
    local h = sz.h
    if tw.free then tw:free() end
    return h
end
-- 与 kbgrid 相同的 EPDC 串行化保护：修改 Screen.bb 或立即 forceRePaint 前，等上一次墨水屏刷新扫描完成。
local function wait_epdc()
    if Device:hasEinkScreen() and Screen and Screen.refreshWaitForLast then
        Screen:refreshWaitForLast()
    end
end
kbpages.waitEpdc = wait_epdc

-- 记录本模块显示过的窗口，打开书前统一关闭
local open_widgets = {}
-- 首次在线加载首页时的占位根页（让启动首帧就显示墨栈，而不是留白或露出 FileManager/SimpleUI）
local loading_page = nil
-- 记录当前打开过的 Kavita 页面栈（首页 → 资料库 → 卷册），用于退出书籍后恢复原页面/位置
local view_stack = {}
-- 从 Kavita 打开书籍后的返回上下文（仅内存态；重启 KOReader 自动失效）
local return_state = nil
local return_seq = 0
-- 当前从 Kavita 系列打开的阅读上下文（系列、卷册顺序、当前卷册）；用于读完一话后判断下一话
local reading_session = nil
-- 读完一话弹窗（仅内存态，避免重复弹出）
local end_prompt_widget = nil
local end_prompt_actions = nil
-- 打开书籍的过渡状态：ReaderUI 真正显示前保留书架页面，避免露出底层 SimpleUI/FileManager
local pending_open = nil
local pending_open_seq = 0
local persist_reading_session
local restore_reading_session_for_file
local refresh_session_books
local refresh_generic_session_books
local showGenericHome
local showGenericFeed
local showWebdavHome
local showWebdavDir
local showCloudImport
local refresh_webdav_session_books

local ok_sha2, sha2 = pcall(require, "ffi/sha2")

-- 从 series_item 中提取可安全持久化的数字系列 id（绝不保存带 API Key 的 href）
local function extract_series_id(series_item)
    if type(series_item) ~= "table" then return nil end
    local sid = series_item.series_id
    if type(sid) == "number" then return tostring(math.floor(sid)) end
    if type(sid) == "string" and sid:match("^%d+$") then return sid end
    local href = series_item.href
    if type(href) == "string" then
        local tail = href:match("/series/(%d+)") or href:match("[?&]seriesId=(%d+)") or href:match("/(%d+)/?$")
        if tail then return tail end
    end
    local id = series_item.id
    if type(id) == "number" then return tostring(math.floor(id)) end
    if type(id) == "string" then
        if id:match("^%d+$") then return id end
        local tail = id:match("/series/(%d+)") or id:match("/(%d+)$") or id:match("(%d+)$")
        if tail then return tail end
    end
    return nil
end

-- B-04：校验 series_key 合法性（只允许非空 ASCII 字母/数字/_/- 且 ≤64 字节；含空白/点/斜杠等一律拒回 nil）
function kbpages.normalizeSeriesKey(key)
    if type(key) == "number" then
        if key ~= key or math.abs(key) == math.huge or key < 0 or key ~= math.floor(key) then
            return nil
        end
        return tostring(math.floor(key))
    end
    if type(key) ~= "string" or key == "" or #key > 64 then
        return nil
    end
    if not key:match("^[%w_%-]+$") then
        return nil
    end
    return key
end

function kbpages.opdsSeriesKey(id_or_href)
    if type(id_or_href) ~= "string" or id_or_href == "" then return nil end
    local seed = id_or_href
    if kbgopds and kbgopds.normalizeHref and (seed:match("^https?://") or seed:find("/", 1, true)) then
        seed = kbgopds.normalizeHref(seed) or seed
    end
    if kbgopds and kbgopds.seriesKeyForSeed then
        return kbgopds.seriesKeyForSeed(seed)
    end
    if ok_sha2 and sha2 and sha2.sha256 then
        local ok, digest = pcall(sha2.sha256, seed)
        if ok and type(digest) == "string" and #digest >= 12 then
            return "o" .. digest:sub(1, 12):lower()
        end
    end
    return nil
end

function kbpages.seriesKeyFor(item, opts)
    opts = opts or {}
    if type(item) == "string" or type(item) == "number" then
        return kbpages.normalizeSeriesKey(item)
    end
    if type(item) ~= "table" then return nil end
    if item.webdav or opts.webdav then return nil end
    if item.series_key ~= nil and item.series_key ~= "" then
        return kbpages.normalizeSeriesKey(item.series_key)
    end
    if item.generic_opds or opts.generic_opds or item.kind == "nav" then
        if kbgopds and kbgopds.seriesKeyForEntry then
            return kbpages.normalizeSeriesKey(kbgopds.seriesKeyForEntry(item, opts))
        end
        return nil
    end
    return kbpages.normalizeSeriesKey(extract_series_id(item))
end

-- 正在退出 KOReader 标记与序列号：阻止退出后任何在途定时器 / 联网回调重新打开墨栈页面
local exiting = false
local exit_seq = 0

local function is_kavitabooks_widget(w)
    return w and (w._kavitabooks_page == true or w.name == "kavita_scroll_grid") and true or false
end

local function close_widget_safely(w, remove_on_err)
    if not w then return false end
    local ok, err = pcall(UIManager.close, UIManager, w)
    if ok then return true end
    logger.warn("KavitaBooks: UIManager:close failed", tostring(w.name or w.title or w), tostring(err))
    if remove_on_err and type(UIManager._window_stack) == "table" then
        for i = #UIManager._window_stack, 1, -1 do
            if UIManager._window_stack[i] and UIManager._window_stack[i].widget == w then
                table.remove(UIManager._window_stack, i)
            end
        end
        if UIManager._dirty then UIManager._dirty[w] = nil end
    end
    return false
end

local function sweep_plugin_widgets(remove_on_err)
    local stack = UIManager._window_stack
    if type(stack) ~= "table" then return end
    local leftovers = {}
    for i = #stack, 1, -1 do
        local w = stack[i] and stack[i].widget
        if is_kavitabooks_widget(w) then
            leftovers[#leftovers + 1] = w
        end
    end
    for _, w in ipairs(leftovers) do
        logger.warn("KavitaBooks: closing untracked plugin page on stack", tostring(w.name or w.title or w))
        close_widget_safely(w, remove_on_err)
    end
end

function kbpages.isExiting()
    return exiting
end

function kbpages.resetExitFlag()
    exiting = false
end

function kbpages.isOpeningBook()
    return pending_open ~= nil
end

function kbpages.isPluginPageOnTop()
    local stack = UIManager._window_stack
    local top = type(stack) == "table" and stack[#stack] and stack[#stack].widget
    return is_kavitabooks_widget(top)
end

-- 在墨栈页面上方唤出 KOReader 官方菜单栏（仅 FileManager 环境可用；保留当前书架页与滚动位置）
function kbpages.showKOReaderMenu(plugin, ges)
    if exiting then return false end
    local ui = plugin and plugin.ui
    if not ui or ui.document or ui.tearing_down or ui._closing then return false end
    local menu = ui.menu
    if not menu or type(menu.onShowMenu) ~= "function" then return false end
    local tab_index
    if ges and ges.pos and type(menu._getTabIndexFromLocation) == "function" then
        local ok_idx, idx = pcall(menu._getTabIndexFromLocation, menu, ges)
        if ok_idx then tab_index = idx end
    end
    if menu.menu_container and type(menu.onCloseFileManagerMenu) == "function" then
        pcall(menu.onCloseFileManagerMenu, menu)
    end
    menu:onShowMenu(tab_index)
    return true
end

local function pull_down_menu_cb_for(plugin)
    return function(_, ges)
        return kbpages.showKOReaderMenu(plugin, ges)
    end
end

local function koreader_menu_row(plugin, close_dialog)
    return { {
        text = _("KOReader 菜单…"),
        callback = function()
            if close_dialog then close_dialog() end
            kbpages.showKOReaderMenu(plugin)
        end,
    } }
end

local function clear_loading_page(keep)
    local old = loading_page
    if not old or old == keep then return end
    loading_page = nil
    for i = #open_widgets, 1, -1 do
        if open_widgets[i] == old then
            table.remove(open_widgets, i)
            break
        end
    end
    if not old._closing then
        old._closing = true
        close_widget_safely(old, true)
    end
end

-- 首页请求失败 / 空库时收起启动占位页：否则错误提示消失后会停留在「正在加载…」且无菜单可重试。
local function dismiss_loading_page()
    clear_loading_page(nil)
end

local function remember(widget)
    clear_loading_page(widget)
    table.insert(open_widgets, widget)
    return widget
end

local function plugin_page_visible()
    if type(UIManager._window_stack) == "table" then
        for i = #UIManager._window_stack, 1, -1 do
            local w = UIManager._window_stack[i] and UIManager._window_stack[i].widget
            for j = #open_widgets, 1, -1 do
                if w == open_widgets[j] then return true end
            end
        end
        return false
    end
    return #open_widgets > 0
end

local function show_busy(text)
    -- 启动占位页已自带「正在加载…」文案，不再额外弹浮层/toast。
    if loading_page then return nil end
    local info = InfoMessage:new{ text = text, timeout = nil }
    -- 只有墨栈自己的页面已在栈上时才立即重绘加载提示；
    -- 启动首开时栈上还是 FileManager/SimpleUI 主页，提前 forceRePaint 会把它们画到首屏。
    local repaint_now = plugin_page_visible()
    UIManager:show(info)
    if repaint_now then
        wait_epdc()
        UIManager:forceRePaint()
    end
    return info
end

local function close_busy(info)
    if info then UIManager:close(info) end
end

-- 提示时长口径：成功 / 轻提示 2–3s；错误 / 失败（带具体原因）≥6s，便于看清原因
local TIMEOUT_SUCCESS = 3
local TIMEOUT_ERROR = 6

local function show_error(err, prefix)
    UIManager:show(InfoMessage:new{
        text = (prefix or _("操作失败")) .. "\n" .. tostring(err or _("未知错误")),
        timeout = TIMEOUT_ERROR,
    })
end

-- 后台探测序列号：页面离开 / 手动重试后，旧的在途回调静默失效（closeAll 等更早定义的函数也要读写它）
local offline_probe_seq = 0

function kbpages.closeAll()
    -- 离开书架页面：在途的后台联网探测回调立即失效，避免恢复在线时强行关掉当前页重开书架
    offline_probe_seq = offline_probe_seq + 1
    loading_page = nil
    -- 后开的先关
    for i = #open_widgets, 1, -1 do
        local w = open_widgets[i]
        open_widgets[i] = nil
        if w then
            close_widget_safely(w, true)
        end
    end
    -- 兜底扫栈：防止任何未在 open_widgets 跟踪（或关闭抛错）的墨栈页面残留阻止退出
    sweep_plugin_widgets(true)
    view_stack = {}
    kbpages._stats_grid = nil
    kbpages._dev_last_grid = nil
    kbpages._dev_last_menu = nil
end

-- 根页离开选择框：× 与设备返回键共用（返回 KOReader / 退出 KOReader / 取消；点弹窗外部 = 取消）
local leave_dialog = nil

function kbpages.showLeaveDialog()
    if exiting then return true end
    if leave_dialog then return true end
    local dialog
    local function close_dialog()
        if leave_dialog == dialog then leave_dialog = nil end
        if dialog then close_widget_safely(dialog, true) end
    end
    dialog = ButtonDialog:new{
        title = _("离开墨栈"),
        buttons = {
            { { text = _("返回 KOReader"), callback = function()
                close_dialog()
                kbpages.closeAll()
                kbpages.clearReturnState()
            end } },
            { { text = _("退出 KOReader"), callback = function()
                close_dialog()
                kbpages.prepareForExit()
                -- 标准 KOReader 退出事件：确保 flush 与退出钩子执行（Android 上按平台标准行为可能回桌面）
                UIManager:broadcastEvent(Event:new("Exit"))
            end } },
            { { text = _("取消"), callback = function() close_dialog() end } },
        },
        tap_close_callback = function()
            if leave_dialog == dialog then leave_dialog = nil end
        end,
    }
    leave_dialog = dialog
    UIManager:show(dialog)
    return true
end

-- KOReader 退出（Exit 事件/根页退出确认/插件退出钩子）：置位退出守卫并清掉待恢复任务、
-- 离开弹窗、文末弹窗与全部墨栈页面（含栈上兜底扫描），确保退出时窗口栈能真正清空且不再被异步回调拉起。
function kbpages.prepareForExit()
    exiting = true
    exit_seq = exit_seq + 1
    return_state = nil
    return_seq = return_seq + 1
    pending_open = nil
    pending_open_seq = pending_open_seq + 1
    if leave_dialog then
        local d = leave_dialog
        leave_dialog = nil
        if d and not d._closing then close_widget_safely(d, true) end
    end
    if end_prompt_widget then
        local w = end_prompt_widget
        end_prompt_widget = nil
        end_prompt_actions = nil
        if w and not w._closing then close_widget_safely(w, true) end
    end
    kbpages.closeAll()
end

local function forget(widget)
    for i = #open_widgets, 1, -1 do
        if open_widgets[i] == widget then
            table.remove(open_widgets, i)
            break
        end
    end
    for i = #view_stack, 1, -1 do
        if view_stack[i].widget == widget then
            table.remove(view_stack, i)
        end
    end
end

local function show_loading_page(plugin)
    if exiting then return nil end
    if loading_page or plugin_page_visible() then return loading_page end
    local function build_loading_row(grid)
        local text = TextWidget:new{
            text = T(_("正在加载%1…"), kbsettings.getShelfName()),
            face = Font:getFace("cfont", 16),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        }
        return CenterContainer:new{
            dimen = Geom:new{
                x = 0, y = 0,
                w = (grid and grid.layout_w) or Screen:getWidth(),
                h = math.max(px(160), math.floor(Screen:getHeight() / 3)),
            },
            text,
        }
    end
    local page = KbGrid:new{
        title = kbsettings.getShelfName(),
        subtitle = kbsettings.getBookSourceLabel(),
        item_table = { { kind = "custom", build = build_loading_row } },
        view_mode = "grid",
        title_bar_left_icon = false,
        left_button_cb = function() end,
        pull_down_menu_cb = plugin and pull_down_menu_cb_for(plugin) or nil,
        leave_cb = function() return kbpages.showLeaveDialog() end,
        close_cb = function(g)
            if loading_page == g then loading_page = nil end
            forget(g)
        end,
    }
    if page.status_box then
        page:_setStatus("")
    end
    loading_page = page
    remember(page)
    UIManager:show(page)
    wait_epdc()
    UIManager:forceRePaint()
    return page
end

------------------------------------------------------------------------
-- 离线优先（本地优先打开）：非阻塞连接判定 + 本地兜底视图 + 后台探测 + 重试
------------------------------------------------------------------------

-- 非阻塞读取当前是否有网络连接（不弹联网确认框、不等待）。
function kbpages.netIsConnected()
    return kboffline.checkConnectivity()
end

-- 在线专属动作离线拦截：离线时点按给出轻提示，不崩溃、不弹栈、不反复报错。
-- 返回 true 表示放行，false 表示已拦截。
local function guardOnlineAction(action)
    if kboffline.shouldBlockOffline(action) then
        UIManager:show(InfoMessage:new{ text = _("当前离线，联网后可重试"), timeout = 2 })
        return false
    end
    return true
end
kbpages.guardOnlineAction = guardOnlineAction

-- FR-26：云端导入入口（Kavita / 通用 OPDS / WebDAV 三书源首页复用同一函数）。
-- 离线走在线专属门禁；云同步根未配置时给出明确提示并引导去设置，不再要求书源必须是 WebDAV。
local function enterCloudImport(plugin)
    if not guardOnlineAction("cloud_import") then return end
    if not kbsettings.isCloudSyncConfigured() then
        UIManager:show(InfoMessage:new{
            text = _("尚未配置云同步目录：请在 设置 → 编辑连接 → 云同步目录 填写 WebDAV 根地址，或开启「复用 WebDAV 书源」。"),
            timeout = 4,
        })
        return
    end
    showCloudImport(plugin, {})
end
kbpages.enterCloudImport = enterCloudImport

-- 后台探测：延迟约半个探测超时后非阻塞复检；恢复在线则关闭本地兜底页并切到在线视图，
-- 仍离线则静默保持本地视图（不弹错误、不反复提示）。页面已离开时回调直接丢弃。
local function scheduleBackgroundProbe(plugin)
    offline_probe_seq = offline_probe_seq + 1
    local my = offline_probe_seq
    local my_exit = exit_seq
    UIManager:scheduleIn(kboffline.PROBE_TIMEOUT_SEC * 0.5, function()
        if exiting or my_exit ~= exit_seq then return end
        if my ~= offline_probe_seq then return end -- 已离开页面或已手动重试
        if not kboffline.checkConnectivity() then return end -- 仍离线：保持本地视图
        kboffline.markOnline()
        if not plugin then return end
        kbpages.closeAll()
        kbpages.openBookshelf(plugin)
    end)
end

-- 手动「重试连接」：走同一非阻塞检测；成功恢复在线并刷新，失败保持本地视图，仅短暂轻提示。
function kbpages.retryConnectivity(plugin)
    offline_probe_seq = offline_probe_seq + 1
    if kboffline.checkConnectivity() then
        kboffline.markOnline()
        kbpages.closeAll()
        kbpages.openBookshelf(plugin)
    else
        kboffline.markOffline("manual retry still offline")
        UIManager:show(InfoMessage:new{ text = _("仍处于离线状态"), timeout = 2 })
    end
end

-- 离线空态卡片：友好文案 + 说明（不写死 1.35 行高以免窄屏/英文裁切）+ 「重试连接」按钮。
local function offline_empty_widget(menu, plugin)
    local w = (menu and menu.layout_w or Screen:getWidth()) - px(28)
    if w < px(160) then w = px(160) end
    local pad_lr = px(14)
    local inner_w = w - pad_lr * 2 - 2
    local group = VerticalGroup:new{ align = "center" }
    group[#group + 1] = TextWidget:new{
        text = _("当前离线，暂无本地已下载书籍"),
        face = Font:getFace("cfont", 15),
        bold = true,
    }
    group[#group + 1] = VerticalSpan:new{ width = px(5) }
    group[#group + 1] = TextBoxWidget:new{
        text = _("连接网络后可浏览云端书库；已下载的书会保留在本机，可稍后重试连接。"),
        face = Font:getFace("cfont", 12),
        width = inner_w,
        alignment = "center",
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        bgcolor = Blitbuffer.COLOR_GRAY_E,
    }
    group[#group + 1] = VerticalSpan:new{ width = px(10) }
    group[#group + 1] = Button:new{
        text = _("重试连接"),
        text_font_size = 14,
        bordersize = 1,
        radius = px(16),
        padding_h = px(18),
        padding_v = px(8),
        margin = 0,
        callback = function()
            if kbpages.retryConnectivity then kbpages.retryConnectivity(plugin) end
        end,
    }
    group[#group + 1] = HorizontalSpan:new{ width = inner_w }
    local card = FrameContainer:new{
        bordersize = 1, margin = 0, radius = px(8),
        padding_top = px(14), padding_bottom = px(12),
        padding_left = pad_lr, padding_right = pad_lr,
        color = Blitbuffer.COLOR_GRAY_D,
        background = Blitbuffer.COLOR_GRAY_E,
        group,
    }
    return VerticalGroup:new{
        align = "center",
        VerticalSpan:new{ width = px(2) },
        card,
    }
end

-- 在线书源空态卡片：与离线空态同风格，提供「重新加载」与「设置」入口，避免空源只弹瞬时报错后留空白页。
local function remote_empty_entry(plugin, reopen_fn, opts)
    opts = opts or {}
    local message = opts.message or _("当前书源暂无内容")
    local hint = opts.hint or _("书库可能为空，或资料库 / 目录下没有可阅读的书籍；可重新加载，或进入设置检查书源连接。")
    return {
        kind = "custom",
        build = function(menu)
            local w = (menu and menu.layout_w or Screen:getWidth()) - px(28)
            if w < px(160) then w = px(160) end
            local pad_lr = px(14)
            local inner_w = w - pad_lr * 2 - 2
            local group = VerticalGroup:new{ align = "center" }
            group[#group + 1] = TextWidget:new{
                text = message,
                face = Font:getFace("cfont", 15),
                bold = true,
            }
            group[#group + 1] = VerticalSpan:new{ width = px(5) }
            group[#group + 1] = TextBoxWidget:new{
                text = hint,
                face = Font:getFace("cfont", 12),
                width = inner_w,
                alignment = "center",
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                bgcolor = Blitbuffer.COLOR_GRAY_E,
            }
            group[#group + 1] = VerticalSpan:new{ width = px(10) }
            local row = HorizontalGroup:new{ align = "center", gap = px(10) }
            row[#row + 1] = Button:new{
                text = _("重新加载"),
                text_font_size = 14,
                bordersize = 1,
                radius = px(16),
                padding_h = px(18),
                padding_v = px(8),
                margin = 0,
                callback = function() if reopen_fn then reopen_fn() end end,
            }
            row[#row + 1] = Button:new{
                text = _("设置…"),
                text_font_size = 14,
                bordersize = 1,
                radius = px(16),
                padding_h = px(18),
                padding_v = px(8),
                margin = 0,
                callback = function()
                    if plugin and plugin.showSettingsDialog then
                        plugin:showSettingsDialog(function()
                            kbpages.closeAll()
                            kbpages.openBookshelf(plugin)
                        end)
                    end
                end,
            }
            group[#group + 1] = row
            group[#group + 1] = HorizontalSpan:new{ width = inner_w }
            local card = FrameContainer:new{
                bordersize = 1, margin = 0, radius = px(8),
                padding_top = px(14), padding_bottom = px(12),
                padding_left = pad_lr, padding_right = pad_lr,
                color = Blitbuffer.COLOR_GRAY_D,
                background = Blitbuffer.COLOR_GRAY_E,
                group,
            }
            return VerticalGroup:new{
                align = "center",
                VerticalSpan:new{ width = px(2) },
                card,
            }
        end,
    }
end
kbpages.remote_empty_entry = remote_empty_entry

-- 离线书架菜单：仅保留本地安全动作 + 重试连接；在线专属入口不在此列出。
function kbpages.showOfflineMenu(plugin, grid)
    local dialog
    dialog = ButtonDialog:new{
        title = T(_("%1 · 离线"), kbsettings.getShelfName()),
        buttons = {
            {
                {
                    text = _("重试连接"),
                    callback = function()
                        UIManager:close(dialog)
                        kbpages.retryConnectivity(plugin)
                    end,
                },
            },
            {
                {
                    text = _("阅读统计与目标…"),
                    callback = function()
                        UIManager:close(dialog)
                        kbpages.showStats(plugin)
                    end,
                },
            },
            {
                {
                    text = _("设置…"),
                    callback = function()
                        UIManager:close(dialog)
                        plugin:showSettingsDialog(function()
                            kbpages.closeAll()
                            kbpages.openBookshelf(plugin)
                        end)
                    end,
                },
            },
            koreader_menu_row(plugin, function() if dialog then UIManager:close(dialog) end end),
            {
                {
                    text = _("关闭"),
                    callback = function() UIManager:close(dialog) end,
                },
            },
        },
    }
    UIManager:show(dialog)
end

-- 页面栈入栈：必须定义在 showLocalFallback 之前（离线兜底页直接调用；
-- 声明晚于调用会退化成全局访问，离线进书架必崩）
local function push_view(entry)
    table.insert(view_stack, entry)
end

-- 首页级视图（刷新时直接回源首页重建）；其余为子页（刷新只重建当前层，保留浏览栈/筛选/滚动位置）
local HOME_VIEW_KINDS = {
    home = true,
    opds_home = true,
    webdav_home = true,
    cloud_import = true,
    offline_local = true,
}

local function find_view_entry(widget)
    for i = #view_stack, 1, -1 do
        if view_stack[i].widget == widget then return view_stack[i] end
    end
    return nil
end

-- 菜单刷新按钮：子页给「刷新当前页 + 回到首页刷新」；首页级给原「刷新书架」。
-- reload_home：回到源首页重建的回调（各书源清自己的缓存后重进首页）。
local function refresh_rows(plugin, dialog, grid, reload_home)
    local entry = find_view_entry(grid)
    local close_d = function() if dialog then UIManager:close(dialog) end end
    local allowed = function() return guardOnlineAction("remote_refresh") end
    if entry and entry.refresh_cb and not HOME_VIEW_KINDS[entry.kind] then
        return {
            {
                {
                    text = _("刷新当前页"),
                    callback = function() close_d(); if allowed() then entry.refresh_cb() end end,
                },
            },
            {
                {
                    text = _("回到首页刷新"),
                    callback = function() close_d(); if allowed() then reload_home() end end,
                },
            },
        }
    end
    return {
        {
            {
                text = _("刷新书架"),
                callback = function() close_d(); if allowed() then reload_home() end end,
            },
        },
    }
end

local function apply_initial_view_state(grid, opts)
    if not grid or not opts then return end
    if opts.local_filter and opts.local_filter ~= "" and grid.setLocalFilter then
        grid:setLocalFilter(opts.local_filter)
    end
    if opts.initial_scroll and opts.initial_scroll > 0 then
        UIManager:nextTick(function()
            if not grid._closing and grid.scroll then
                grid.scroll:scrollToRatio(nil, opts.initial_scroll)
            end
        end)
    end
end

local LOCAL_SORTS = {
    { value = "default",    label = _("最近阅读") },
    { value = "title_asc",  label = _("书名 A → Z") },
    { value = "title_desc", label = _("书名 Z → A") },
    { value = "mtime_desc", label = _("最近下载") },
}

local function sort_local_books(list, mode)
    local out = {}
    for i, e in ipairs(list or {}) do out[i] = e end
    table.sort(out, function(a, b)
        if mode == "title_asc" then
            return tostring(a.text or ""):lower() < tostring(b.text or ""):lower()
        elseif mode == "title_desc" then
            return tostring(a.text or ""):lower() > tostring(b.text or ""):lower()
        elseif mode == "mtime_desc" then
            if (a.mtime or 0) ~= (b.mtime or 0) then return (a.mtime or 0) > (b.mtime or 0) end
            return tostring(a.text or "") < tostring(b.text or "")
        end
        if (a.read_at or 0) ~= (b.read_at or 0) then return (a.read_at or 0) > (b.read_at or 0) end
        if (a.mtime or 0) ~= (b.mtime or 0) then return (a.mtime or 0) > (b.mtime or 0) end
        return tostring(a.text or "") < tostring(b.text or "")
    end)
    return out
end

-- 离线兜底视图：立即展示本机已下载书籍（保留 series 与阅读进度）；支持本地过滤/排序/长按删除；
-- 无本地书时显示友好空态 + 内联「重试连接」按钮。
function kbpages.showLocalFallback(plugin, opts)
    if exiting then return end
    opts = opts or {}
    local prev_reader = kboffline._progress_reader
    if not prev_reader then
        kboffline._progress_reader = kbpages.localBookProgress
    end
    local ok_view, view = pcall(kboffline.buildLocalView)
    if not prev_reader then
        kboffline._progress_reader = nil
    end
    if not ok_view or type(view) ~= "table" then
        view = { books = {}, subtitle = _("离线 · 仅显示本地已下载书籍") }
    end
    local sort_mode = opts.sort_mode or kbsettings.getSortMode("local") or "default"
    local entries = sort_local_books(view.books, sort_mode)
    for _, e in ipairs(entries) do
        if e.ratio and e.ratio >= 0.005 then
            e._read_ratio = e.ratio
        end
    end
    local items = {}
    if #entries == 0 then
        items[#items + 1] = { kind = "custom", build = function(menu) return offline_empty_widget(menu, plugin) end }
    else
        for _, e in ipairs(entries) do
            items[#items + 1] = e
        end
    end

    local subtitle = view.subtitle

    -- 离线打开本机书：构造与在线路径一致的阅读会话（系列标题 / series_key / 同系列卷册顺序）。
    -- 优先沿用落盘的同路径真实会话（多卷或带 series_key，保留完整卷册与下载地址）；
    -- 否则用 kboffline 返回的 series / series_key 聚合本机同系列卷册；
    -- 两者都拿不到（如直接散落在下载根目录的单本）时返回 nil，
    -- 绝不拿单卷假上下文调用 persist_reading_session() 覆盖落盘的真实多卷会话。
    local function build_local_context(item, book)
        local title = (type(item.series) == "string" and item.series ~= "") and item.series or nil
        local skey = kbpages.normalizeSeriesKey(item.series_key)
        local sess = restore_reading_session_for_file(item.local_path)
        if sess and sess.book and (sess.series_key or #(sess.books or {}) > 1) then
            return {
                series_title = sess.series_title,
                series_item = sess.series_item,
                series_id = sess.series_id,
                series_key = sess.series_key,
                books = sess.books,
                index = sess.index,
                book = sess.book,
                label = sess.label,
                generic_opds = sess.generic_opds,
                feed_url = sess.feed_url,
                feed_title = sess.feed_title,
                webdav = sess.webdav,
                webdav_dir = sess.webdav_dir,
            }
        end
        if not title and not skey then return nil end
        local books, index = {}, nil
        for _, e in ipairs(entries) do
            local same = skey and kbpages.normalizeSeriesKey(e.series_key) == skey
                or (not skey and e.series == title)
            if e.local_path and same then
                local fn = e.local_path:match("([^/]+)$") or e.text
                books[#books + 1] = {
                    text = e.text,
                    filename = fn,
                    format = (e.format or "epub"):upper(),
                }
                if e.local_path == item.local_path then index = #books end
            end
        end
        if not index then return nil end
        table.sort(books, function(a, b) return kbwebdav.naturalCompare(a.filename, b.filename) end)
        for i, b in ipairs(books) do
            if b.filename == book.filename then index = i end
        end
        local series_title = title or item.text
        return {
            series_title = series_title,
            series_item = { id = skey or series_title, series_key = skey, text = series_title },
            series_id = (skey and skey:match("^%d+$")) and skey or nil,
            series_key = skey,
            books = books,
            index = index,
            book = books[index],
            generic_opds = false,
        }
    end

    local function open_local(item)
        if not item.local_path or not kbpages.isValidLocalFile(item.local_path) then
            show_error(_("本地文件不存在或已损坏"))
            return
        end
        local filename = item.local_path:match("([^/]+)$") or item.text
        local book = {
            text = item.text,
            filename = filename,
            format = (item.format or "epub"):upper(),
        }
        local ctx = build_local_context(item, book)
        kbpages.openLocalFile(plugin, item.local_path, ctx and { chapter_context = ctx } or nil)
    end

    local grid
    local function reopen_local(next_sort, keep_scroll)
        local lf = grid and grid.local_filter or opts.local_filter
        local sr = (keep_scroll and grid) and grid_scroll_ratio(grid) or nil
        if grid and not grid._closing then
            forget(grid)
            UIManager:close(grid)
        end
        kbpages.showLocalFallback(plugin, {
            sort_mode = next_sort or sort_mode,
            local_filter = lf,
            initial_scroll = sr,
        })
    end

    grid = KbGrid:new{
        title = kbsettings.getShelfName(),
        subtitle = subtitle,
        item_table = items,
        view_mode = kbsettings.getViewMode(),
        enable_local_filter = #entries > 0,
        sort_text = (#entries > 0) and kbpages.sort_label(LOCAL_SORTS, sort_mode) or nil,
        sort_cb = (#entries > 0) and function()
            kbpages.showSortDialog(_("本机书籍排序"), LOCAL_SORTS, sort_mode, function(v)
                kbsettings.setSortMode("local", v)
                reopen_local(v, false)
            end)
        end or nil,
        view_text = (#entries > 0) and kbpages.view_label() or nil,
        view_cb = (#entries > 0) and function()
            kbsettings.setViewMode(kbsettings.getViewMode() == "list" and "grid" or "list")
            reopen_local(sort_mode, true)
        end or nil,
        meta_text_cb = function(e)
            if e and e.kind == "local_read" then
                local parts = {}
                if e.series and e.series ~= "" then parts[#parts + 1] = e.series end
                local pl = kbpages.progressLabel(e._read_ratio or e.ratio)
                if pl then parts[#parts + 1] = pl end
                parts[#parts + 1] = _("本机下载")
                return table.concat(parts, " · ")
            end
            return ""
        end,
        item_select_cb = function(g, item)
            if item and item.kind == "local_read" then open_local(item) end
        end,
        is_selectable_cb = function(e) return e and e.kind == "local_read" end,
        delete_local_cb = function(g, sel)
            local targets = {}
            for _, e in ipairs(sel or {}) do
                if e and e.kind == "local_read" and e.local_path then targets[#targets + 1] = e end
            end
            if #targets == 0 then return end
            local dlg
            dlg = ConfirmBox:new{
                text = T(_("将删除 %1 个卷册的本地文件（保留阅读进度与书签，不影响远端服务器），确定？"), #targets),
                ok_text = _("删除"),
                ok_callback = function()
                    UIManager:close(dlg)
                    local ok_n, fail_n = 0, 0
                    for _, e in ipairs(targets) do
                        if kbpages.deleteLocalBook(e.local_path) then ok_n = ok_n + 1 else fail_n = fail_n + 1 end
                    end
                    reopen_local(sort_mode)
                    UIManager:show(InfoMessage:new{
                        text = T(_("已删除 %1 个本地文件，%2 个删除失败"), ok_n, fail_n),
                        timeout = fail_n > 0 and TIMEOUT_ERROR or TIMEOUT_SUCCESS,
                    })
                end,
                cancel_text = _("取消"),
                cancel_callback = function() UIManager:close(dlg) end,
            }
            UIManager:show(dlg)
        end,
        item_hold_cb = function(g, item)
            if not (item and item.local_path) then return end
            local dialog
            dialog = ButtonDialog:new{
                title = item.text or _("本机下载"),
                buttons = {
                    { { text = _("打开"), callback = function() UIManager:close(dialog); open_local(item) end } },
                    { { text = _("查看路径"), callback = function()
                        UIManager:close(dialog)
                        UIManager:show(InfoMessage:new{ text = item.local_path, timeout = 3 })
                    end } },
                    { { text = _("删除本地文件"), callback = function()
                        UIManager:close(dialog)
                        local confirm_dlg
                        confirm_dlg = ConfirmBox:new{
                            text = T(_("删除《%1》的本地文件？阅读进度与书签会保留，不影响远端服务器。"), item.text),
                            ok_text = _("删除"),
                            ok_callback = function()
                                UIManager:close(confirm_dlg)
                                local ok_rm = kbpages.deleteLocalBook(item.local_path)
                                reopen_local(sort_mode)
                                UIManager:show(InfoMessage:new{
                                    text = ok_rm and _("已删除本地文件") or _("删除失败"),
                                    timeout = 2,
                                })
                            end,
                            cancel_text = _("取消"),
                            cancel_callback = function() UIManager:close(confirm_dlg) end,
                        }
                        UIManager:show(confirm_dlg)
                    end } },
                    { { text = _("取消"), callback = function() UIManager:close(dialog) end } },
                },
            }
            UIManager:show(dialog)
        end,
        left_button_cb = function(g) kbpages.showOfflineMenu(plugin, g) end,
        pull_down_menu_cb = pull_down_menu_cb_for(plugin),
        leave_cb = function() return kbpages.showLeaveDialog() end,
        close_cb = function(g)
            offline_probe_seq = offline_probe_seq + 1
            forget(g)
        end,
    }
    remember(grid)
    push_view({ kind = "offline_local", widget = grid })
    UIManager:show(grid)
    kbpages._dev_last_grid = grid
    apply_initial_view_state(grid, opts)
    if opts.on_shown then pcall(opts.on_shown, grid) end
end

local function grid_scroll_ratio(widget)
    local sc = widget and widget.scroll
    local max = sc and sc._max_scroll_offset_y or 0
    if max and max > 0 then
        local ratio = (sc._scroll_offset_y or 0) / max
        if ratio < 0 then ratio = 0 elseif ratio > 1 then ratio = 1 end
        return ratio
    end
    return 0
end

local function widget_alive(widget)
    if not widget or widget._closing then return false end
    if UIManager.isWidgetShown then
        local ok, shown = pcall(UIManager.isWidgetShown, UIManager, widget)
        if ok and not shown then return false end
    end
    return true
end

-- 捕获当前 Kavita 页面栈（只保留数据，不保留窗口引用；窗口在打开书前会被 closeAll 关闭）
local function capture_view_snapshot()
    local snapshot = {}
    for _, v in ipairs(view_stack) do
        local w = v.widget
        if widget_alive(w) then
            if v.kind == "home" then
                snapshot[#snapshot + 1] = {
                    kind = "home",
                    scroll = grid_scroll_ratio(w),
                    local_filter = w.local_filter,
                }
            elseif v.kind == "library" and v.library then
                snapshot[#snapshot + 1] = {
                    kind = "library",
                    library = v.library,
                    libraries = v.libraries,
                    scroll = grid_scroll_ratio(w),
                    local_filter = w.local_filter,
                }
            elseif v.kind == "kavita_search" and v.query then
                snapshot[#snapshot + 1] = {
                    kind = "kavita_search",
                    query = v.query,
                    items = v.items,
                    source = v.source,
                    scroll = grid_scroll_ratio(w),
                    local_filter = w.local_filter,
                }
            elseif v.kind == "offline_local" then
                snapshot[#snapshot + 1] = {
                    kind = "offline_local",
                    scroll = grid_scroll_ratio(w),
                    local_filter = w.local_filter,
                }
            elseif v.kind == "series" and v.series_item and v.books then
                local is_menu = w.onGotoPage ~= nil
                snapshot[#snapshot + 1] = {
                    kind = "series",
                    title = v.title,
                    series_item = v.series_item,
                    books = v.books,
                    page = is_menu and w.page or nil,
                    scroll = (not is_menu) and grid_scroll_ratio(w) or 0,
                }
            elseif v.kind == "opds_home" then
                snapshot[#snapshot + 1] = {
                    kind = "opds_home",
                    scroll = grid_scroll_ratio(w),
                    local_filter = w.local_filter,
                }
            elseif v.kind == "opds_feed" and v.url then
                snapshot[#snapshot + 1] = {
                    kind = "opds_feed",
                    url = v.url,
                    title = v.title,
                    nav_item = v.nav_item,
                    scroll = grid_scroll_ratio(w),
                    local_filter = w.local_filter,
                }
            elseif v.kind == "webdav_home" then
                snapshot[#snapshot + 1] = {
                    kind = "webdav_home",
                    scroll = grid_scroll_ratio(w),
                    local_filter = w.local_filter,
                    filter = v.filter,
                }
            elseif v.kind == "webdav_dir" and v.relpath then
                snapshot[#snapshot + 1] = {
                    kind = "webdav_dir",
                    relpath = v.relpath,
                    title = v.title,
                    scroll = grid_scroll_ratio(w),
                    local_filter = w.local_filter,
                    filter = v.filter,
                }
            elseif v.kind == "cloud_import" then
                snapshot[#snapshot + 1] = {
                    kind = "cloud_import",
                    scroll = grid_scroll_ratio(w),
                }
            end
        end
    end
    return snapshot
end
kbpages.captureViewSnapshot = capture_view_snapshot

-- 在 openLocalFile 前调用：记住来源页面与文件，等 CloseDocument 后恢复
local function describe_snapshot(snapshot)
    local parts = {}
    for _, v in ipairs(snapshot or {}) do
        local s = tostring(v.kind)
        if v.scroll and v.scroll > 0 then s = s .. string.format("@%.2f", v.scroll) end
        if v.page and v.page > 1 then s = s .. "#p" .. tostring(v.page) end
        parts[#parts + 1] = s
    end
    return table.concat(parts, ">")
end

function kbpages.beginOpeningBook(plugin, path)
    if not kbsettings.getReturnToBookshelf() then
        return_state = nil
        return
    end
    return_seq = return_seq + 1
    local snapshot = capture_view_snapshot()
    return_state = {
        seq = return_seq,
        file = path,
        snapshot = snapshot,
        opened = false,
        closed_seq = 0,
    }
    logger.info("KavitaBooks: prepared return snapshot", tostring(#snapshot), describe_snapshot(snapshot), tostring(path))
end

function kbpages.clearReturnState()
    return_state = nil
end

function kbpages.getReturnStateDebug()
    if not return_state then return "none" end
    return "file=" .. tostring(return_state.file)
        .. " opened=" .. tostring(return_state.opened)
        .. " views=" .. tostring(#(return_state.snapshot or {}))
        .. " closed=" .. tostring(return_state.closed_seq or 0)
end

-- ReaderUI 插件实例 init 时调用：忽略内部重载（同一文件），但用户在别处换了另一本书则清掉返回状态
function kbpages.noteReaderDocumentOpened(file)
    -- 即使不是从书架直接打开（例如 KOReader 重启后从历史记录进入），也恢复上次的系列上下文
    if file and file ~= "" then
        restore_reading_session_for_file(file)
    end
    local st = return_state
    if not st then return end
    if file and st.file and file ~= st.file then
        logger.info("KavitaBooks: return state cleared (other document opened)")
        return_state = nil
        return
    end
    st.opened = true
end

function kbpages.noteReaderReady(plugin)
    local ui = plugin and plugin.ui
    if not (ui and ui.document) then return end
    local okf, file = pcall(function() return ui.document.file end)
    if not okf or not file then return end
    local sess = restore_reading_session_for_file(file)
    if sess then
        kbstats.startReading(file, {
            series = sess.series_title,
            series_id = sess.series_id,
            title = sess.label or (sess.book and sess.book.text) or "",
        })
    end
end

function kbpages.noteReaderActivity()
    kbstats.touchReading()
end

-- 关闭阅读器时停止计时；如果进度已到 99% 也记入今年读完
function kbpages.noteReaderClosed(closed_file, progress)
    kbstats.stopReading(closed_file)
    if closed_file and progress and tonumber(progress) and tonumber(progress) >= 0.99 then
        local sess = reading_session
        if sess and sess.path == closed_file then
            local ok_h, h = pcall(util.partialMD5, closed_file)
            kbstats.recordFinished(closed_file, {
                title = sess.label or (sess.book and sess.book.text) or "",
                series = sess.series_title,
                series_id = sess.series_id,
                vol_id = sess.vol_id,
                doc_hash = sess.doc_hash or (ok_h and h or nil),
            })
        end
    end
    if kbstatssync.isEnabled() then
        pcall(function() kbstatssync.syncNow(kbstats, { push_self = true }) end)
    end
end

local function run_connected(fn)
    if exiting then return end
    local seq = exit_seq
    NetworkMgr:runWhenConnected(function()
        if exiting or seq ~= exit_seq then return end
        return fn()
    end)
end

-- 联网门禁直通：opts.offline_restore=true 且当前离线时，跳过 NetworkMgr 直接以缓存渲染；
-- 其余路径保持原 runWhenConnected 语义（在线立即回调，离线由其 beforeWifiAction 接管）。
local function gated(opts, fn)
    if exiting then return end
    if opts and opts.offline_restore and not kboffline.checkConnectivity() then
        local seq = exit_seq
        if exiting or seq ~= exit_seq then return end
        return fn()
    end
    return run_connected(fn)
end

-- 断网恢复时，该快照页能否仅凭本地缓存 / 快照自带数据直接渲染（不发起网络请求）。
local function offline_restorable(snap)
    if not snap then return false end
    if snap.kind == "offline_local" then return true end
    -- 搜索结果与系列卷册数据由快照自带，离线可直接重建
    if snap.kind == "kavita_search" then return true end
    if snap.kind == "series" and snap.series_item and snap.books then return true end
    if snap.kind == "home" then return kbpages._home_cache ~= nil end
    if snap.kind == "library" and snap.library then
        local cache_key = "lib_" .. tostring(snap.library.id)
        return kbpages._lib_cache ~= nil and kbpages._lib_cache[cache_key] ~= nil
    end
    if snap.kind == "opds_home" then return kbpages._gopds_home_cache ~= nil end
    if snap.kind == "opds_feed" and snap.url then
        local cache_key = (kbgopds.getRootUrl() or "") .. "|" .. snap.url
        return kbpages._gopds_feed_cache ~= nil and kbpages._gopds_feed_cache[cache_key] ~= nil
    end
    if snap.kind == "webdav_home" then return kbpages._webdav_home_cache ~= nil end
    if snap.kind == "webdav_dir" and snap.relpath then
        local cache_key = kbwebdav.getRootUrl() .. "|" .. snap.relpath
        return kbpages._webdav_dir_cache ~= nil and kbpages._webdav_dir_cache[cache_key] ~= nil
    end
    -- cloud_import 等在线专属页离线无法渲染，退回本地兜底页
    return false
end

-- 按快照依次重建页面栈：首页→资料库→卷册；上层关闭后自然露出下层
local function restore_view_stack(plugin, snapshot, idx, parent_grid)
    if exiting then return end
    snapshot = snapshot or {}
    idx = idx or 1
    local snap = snapshot[idx]
    if not snap then return end
    local function proceed(widget)
        restore_view_stack(plugin, snapshot, idx + 1, widget or parent_grid)
    end
    -- 断网分流：不等 runWhenConnected、不弹「是否打开 Wi-Fi」确认框；可离线缓存渲染的页面直接重建，
    -- 无缓存可渲染的在线专属页退回本地兜底页。
    local offline = not kboffline.checkConnectivity()
    if offline and not offline_restorable(snap) then
        kbpages.showLocalFallback(plugin, {
            initial_scroll = snap.scroll,
            local_filter = snap.local_filter,
            on_shown = proceed,
        })
        return
    end
    local offline_opts = offline and { offline_restore = true } or nil
    local function merge_opts(extra)
        local opts = {}
        if offline_opts then opts.offline_restore = true end
        if type(extra) == "table" then
            for k, v in pairs(extra) do opts[k] = v end
        end
        return opts
    end
    if snap.kind == "home" then
        kbpages.showHome(plugin, merge_opts({
            use_cache = true,
            initial_scroll = snap.scroll,
            local_filter = snap.local_filter,
            on_shown = proceed,
        }))
    elseif snap.kind == "library" and snap.library then
        kbpages.showLibrary(plugin, parent_grid, snap.library, snap.libraries or { snap.library }, snap.scroll, merge_opts({
            use_cache = true,
            local_filter = snap.local_filter,
            on_shown = proceed,
        }))
    elseif snap.kind == "kavita_search" and snap.query then
        kbpages.showKavitaSearchResults(plugin, snap.query, snap.items or {}, {
            source = snap.source,
            initial_scroll = snap.scroll,
            local_filter = snap.local_filter,
            on_shown = proceed,
        })
    elseif snap.kind == "offline_local" then
        kbpages.showLocalFallback(plugin, {
            initial_scroll = snap.scroll,
            local_filter = snap.local_filter,
            on_shown = proceed,
        })
    elseif snap.kind == "series" and snap.series_item and snap.books then
        kbpages.showSeriesMenu(plugin, snap.title or snap.series_item.text or _("系列"), snap.series_item, snap.books, {
            grid = parent_grid,
            initial_page = snap.page,
            initial_scroll = snap.scroll,
            on_shown = proceed,
        })
    elseif snap.kind == "opds_home" then
        kbpages.showGenericHome(plugin, merge_opts({
            use_cache = true,
            initial_scroll = snap.scroll,
            local_filter = snap.local_filter,
            on_shown = proceed,
        }))
    elseif snap.kind == "opds_feed" and snap.url then
        kbpages.showGenericFeed(plugin, snap.url, merge_opts({
            title = snap.title,
            nav_item = snap.nav_item,
            use_cache = true,
            initial_scroll = snap.scroll,
            local_filter = snap.local_filter,
            on_shown = proceed,
        }))
    elseif snap.kind == "webdav_home" then
        showWebdavHome(plugin, merge_opts({
            use_cache = true,
            initial_scroll = snap.scroll,
            local_filter = snap.local_filter,
            filter = snap.filter,
            on_shown = proceed,
        }))
    elseif snap.kind == "webdav_dir" and snap.relpath then
        showWebdavDir(plugin, snap.relpath, merge_opts({
            title = snap.title,
            use_cache = true,
            initial_scroll = snap.scroll,
            local_filter = snap.local_filter,
            filter = snap.filter,
            on_shown = proceed,
        }))
    elseif snap.kind == "cloud_import" then
        showCloudImport(plugin, {
            initial_scroll = snap.scroll,
            on_shown = proceed,
        })
    else
        proceed(parent_grid)
    end
end

local function chapter_display_title(series_title, raw)
    local s = tostring(raw or "")
    local prefix = series_title and (series_title .. " - ") or nil
    if prefix and s:sub(1, #prefix) == prefix then
        s = s:sub(#prefix + 1):gsub("^%s+", "")
    end
    return s
end

local function shorten_chars(text, max_chars)
    local s = tostring(text or "")
    local chars = util.splitToChars(s)
    if #chars <= max_chars then return s end
    return table.concat(chars, "", 1, math.max(1, max_chars - 1)) .. "…"
end

-- 拆分模块（kbdlg.lua 等）共享的内部 helper；下划线前缀，不属于公开 API（仅插件内拆分模块读取）
kbpages._helpers = {
    shorten_chars = shorten_chars,
    show_busy = show_busy,
    close_busy = close_busy,
}

persist_reading_session = function()
    local sess = reading_session
    if not sess or not sess.path or not sess.books or #sess.books == 0 then
        return
    end
    local sid = sess.series_id or extract_series_id(sess.series_item)
    local skey = sess.series_key or kbpages.seriesKeyFor(sess.series_item, sess)
    sess.series_id = sid
    sess.series_key = skey
    kbsettings.setReadingSession({
        path = sess.path,
        series_title = sess.series_title,
        series_id = sid,
        series_key = skey,
        index = sess.index,
        label = sess.label,
        books = sess.books,
        generic_opds = sess.generic_opds and true or nil,
        feed_url = sess.feed_url,
        feed_title = sess.feed_title,
        webdav = sess.webdav and true or nil,
        webdav_dir = sess.webdav_dir,
    })
end

restore_reading_session_for_file = function(file)
    if not file or file == "" then return nil end
    if reading_session and reading_session.path == file then
        return reading_session
    end
    local raw = kbsettings.getReadingSession()
    if not raw or raw.path ~= file then return nil end
    local sid = raw.series_id and tostring(raw.series_id) or nil
    local skey = kbpages.normalizeSeriesKey(raw.series_key)
    if not skey and not raw.webdav and not raw.generic_opds and sid and sid:match("^%d+$") then
        skey = sid
    end
    local books = raw.books or {}
    local idx = tonumber(raw.index) or 1
    if idx < 1 then idx = 1 elseif idx > #books then idx = #books end
    local sess = {
        series_title = raw.series_title or "",
        series_id = sid,
        series_key = skey,
        series_item = { id = sid or skey, series_key = skey, text = raw.series_title or "", generic_opds = raw.generic_opds and true or nil },
        books = books,
        index = idx,
        book = books[idx],
        label = raw.label or "",
        path = file,
        generic_opds = raw.generic_opds and true or nil,
        feed_url = type(raw.feed_url) == "string" and raw.feed_url or nil,
        feed_title = type(raw.feed_title) == "string" and raw.feed_title or nil,
        webdav = raw.webdav and true or nil,
        webdav_dir = type(raw.webdav_dir) == "string" and raw.webdav_dir or nil,
        _restored = true,
    }
    reading_session = sess
    logger.info("KavitaBooks: reading session restored from disk", tostring(raw.series_title), tostring(idx))
    return sess
end

-- 从磁盘恢复的会话不包含 download_url：需要下载下一话时重新拉一次系列 OPDS
refresh_session_books = function(sess, cb)
    if sess and sess.webdav then
        if not refresh_webdav_session_books then
            cb(false, _("当前版本无法刷新 WebDAV 目录"))
            return
        end
        refresh_webdav_session_books(sess, cb)
        return
    end
    if sess and sess.generic_opds then
        if not refresh_generic_session_books then
            cb(false, _("当前版本无法刷新通用 OPDS 会话"))
            return
        end
        refresh_generic_session_books(sess, cb)
        return
    end
    local sid = sess and (sess.series_id or extract_series_id(sess.series_item))
    if not sid then
        cb(false, _("缺少系列信息，无法读取下一话"))
        return
    end
    sess.series_id = tostring(sid)
    run_connected(function()
        local url = kbopds.series_url(tonumber(sid) or sid)
        local feed, err = kbopds.fetchFeed(url)
        if not feed then
            cb(false, err or _("无法读取系列"))
            return
        end
        local list = kbopds.parse_feed(feed, "book")
        local valid = {}
        for _, b in ipairs(list or {}) do
            if b.download_url then valid[#valid + 1] = b end
        end
        if #valid == 0 then
            cb(false, _("系列中没有可下载的卷册"))
            return
        end
        local target = sess.book or {}
        local found_idx
        for i, b in ipairs(valid) do
            if target.filename and b.filename and b.filename == target.filename then
                found_idx = i
                break
            end
        end
        if not found_idx then
            for i, b in ipairs(valid) do
                if target.text and b.text and b.text == target.text then
                    found_idx = i
                    break
                end
            end
        end
        if not found_idx and #valid == #(sess.books or {}) then
            found_idx = math.max(1, math.min(#valid, tonumber(sess.index) or 1))
        end
        if not found_idx then
            cb(false, _("系列内容已变化，无法定位当前卷册"))
            return
        end
        sess.books = valid
        sess.index = found_idx
        sess.book = valid[found_idx]
        sess.series_key = sess.series_key or kbpages.normalizeSeriesKey(sid)
        sess.series_item = sess.series_item or { id = sess.series_id, series_key = sess.series_key, text = sess.series_title }
        persist_reading_session()
        cb(true)
    end)
end

-- 延迟清理阅读上下文：文档内部重载不动，真正关闭阅读器才清
local function schedule_reading_session_cleanup(closed_file)
    if not closed_file or not reading_session or reading_session.path ~= closed_file then return end
    UIManager:scheduleIn(0.4, function()
        local ok_rui, RUI = pcall(require, "apps/reader/readerui")
        local rui = ok_rui and RUI and RUI.instance
        if rui and rui.document then
            local okf, active_file = pcall(function() return rui.document.file end)
            if okf and active_file == closed_file then
                return -- 同一文档内部重载（字号/排版）：保留上下文
            end
        end
        if reading_session and reading_session.path == closed_file then
            reading_session = nil
            logger.info("KavitaBooks: reading session cleared on close")
        end
    end)
end

-- CloseDocument 标准事件回调：延迟确认没有新 ReaderUI（过滤字号/排版重载），等 FileManager 就绪后恢复书架
function kbpages.handleDocumentClosed(closed_file)
    if exiting then
        schedule_reading_session_cleanup(closed_file)
        return
    end
    local st = return_state
    if not st or not st.opened then
        schedule_reading_session_cleanup(closed_file)
        return
    end
    st.closed_seq = (st.closed_seq or 0) + 1
    local token = st.closed_seq
    local my_exit = exit_seq
    logger.info("KavitaBooks: close document seen, schedule return")
    local function check(tries, blocked_waits)
        if exiting or my_exit ~= exit_seq then return end
        if return_state ~= st or st.closed_seq ~= token then return end
        local ok_rui, RUI = pcall(require, "apps/reader/readerui")
        if ok_rui and RUI and RUI.instance then
            -- 文档内部重载/切换文档：新 ReaderUI 已出现，保留返回状态等待真正退出
            logger.dbg("KavitaBooks: return skipped, reader active")
            return
        end
        local ok_fm, FM = pcall(require, "apps/filemanager/filemanager")
        local fm = ok_fm and FM and FM.instance
        local fm_plugin = fm and fm.kavitabooks
        if fm_plugin and fm_plugin.ui and not fm_plugin.ui.tearing_down then
            -- FileManager 上方若有弹窗/菜单（尤其「退出 KOReader?」确认框）先等它处理完：
            -- 此时把书架页插上去会被随后的「退出」留成孤立顶层页，阻止 UIManager 真正退出。
            local stack = UIManager._window_stack
            local top = type(stack) == "table" and stack[#stack] and stack[#stack].widget
            local blocked = top and top ~= fm_plugin.ui
                and top.name ~= "homescreen" and top.name ~= "kavita_scroll_grid"
            if blocked then
                blocked_waits = (blocked_waits or 0) + 1
                if blocked_waits <= 600 then
                    UIManager:scheduleIn(0.15, function() check(tries, blocked_waits) end)
                else
                    logger.dbg("KavitaBooks: return postponed (filemanager covered by another window)")
                    schedule_reading_session_cleanup(closed_file)
                end
                return
            end
            local snap = st.snapshot or {}
            logger.info("KavitaBooks: restoring bookshelf after closing book, views=" .. tostring(#snap), describe_snapshot(snap))
            local ok, err = pcall(function()
                if #snap == 0 then
                    -- 无页面快照：按当前书源重新进书架（可能已切到 OPDS / WebDAV 或清空配置），不强行拉 Kavita 首页
                    kbpages.openBookshelf(fm_plugin)
                else
                    restore_view_stack(fm_plugin, snap, 1)
                end
            end)
            -- 恢复真正开始（首个页面已调度）后再清返回状态：等待联网 / 弹窗期间不能提前清，
            -- 否则取消 Wi-Fi 后就再没有回调把书架恢复出来。
            return_state = nil
            if not closed_file or (reading_session and reading_session.path == closed_file) then
                reading_session = nil
            end
            if not ok then
                logger.warn("KavitaBooks: restore bookshelf failed", tostring(err))
            end
            return
        end
        if tries <= 0 then
            logger.dbg("KavitaBooks: return postponed (no filemanager ready)")
            schedule_reading_session_cleanup(closed_file)
            return
        end
        UIManager:scheduleIn(0.15, function() check(tries - 1) end)
    end
    UIManager:scheduleIn(0.4, function() check(20) end)
end

--[[--
关书后重建的 FileManager 上，在首帧绘制前直接恢复书架快照，避免 0.4s 兜底期间露出底层文件管理器。
与 handleDocumentClosed 的 0.4s 延迟轮询互为兜底：新路径先清 return_state 后，旧回调因 return_state ~= st 自动 no-op。
--]]
local fm_schedule_fallback
local fm_restore_check

-- 当前 plugin 是否仍是有效 FileManager（未转 ReaderUI、未退出/关闭中），口径同 main.lua startup_bookshelf_allowed
local function fm_restore_state_valid(plugin)
    if not plugin or not plugin.ui or plugin.ui.document then return false end
    local ok_fm, FM = pcall(require, "apps/filemanager/filemanager")
    local fm = ok_fm and FM and FM.instance
    if not fm or fm ~= plugin.ui then return false end
    if fm.tearing_down or fm._closing then return false end
    return true
end

-- 是否仍有活动 ReaderUI（文档内部重载/切换中）：此时保留返回状态，不触发恢复
local function fm_reader_active()
    local ok_rui, RUI = pcall(require, "apps/reader/readerui")
    return ok_rui and RUI and RUI.instance and RUI.instance.document and true or false
end

-- FileManager 顶层是否被弹窗/菜单挡住（口径同 handleDocumentClosed：顶层非 plugin.ui / homescreen / 墨栈网格）
local function fm_top_blocked(plugin)
    local stack = UIManager._window_stack
    local top = type(stack) == "table" and stack[#stack] and stack[#stack].widget
    if not top then return false end
    if top == plugin.ui then return false end
    if top.name == "homescreen" or top.name == "kavita_scroll_grid" then return false end
    return true
end

-- 执行恢复：按快照重建页面栈；恢复调度出去后再清返回状态与对应会话
-- （等待联网 / 待弹窗期间保留 return_state，取消 Wi-Fi 后仍有兜底轮询恢复）。
local function fm_do_restore(plugin, st)
    if exiting then return end
    local snap = st.snapshot or {}
    logger.info("KavitaBooks: restoring bookshelf on filemanager init, views=" .. tostring(#snap), describe_snapshot(snap))
    local ok, err = pcall(function()
        if #snap == 0 then
            -- 无页面快照：按当前书源重新进书架，不强行拉 Kavita 首页（口径同 handleDocumentClosed）
            kbpages.openBookshelf(plugin)
        else
            restore_view_stack(plugin, snap, 1)
        end
    end)
    return_state = nil
    if not st.file or (reading_session and reading_session.path == st.file) then
        reading_session = nil
    end
    if not ok then
        logger.warn("KavitaBooks: restore bookshelf failed", tostring(err))
    end
end

-- 兜底调度：handleDocumentClosed 尚未执行（closed_seq == 0）时，自行补一次延迟检查，避免恢复永远丢失
function fm_schedule_fallback(plugin, st)
    if exiting then return end
    if (st.closed_seq or 0) > 0 then return end
    if st.fm_fallback_scheduled then return end
    st.fm_fallback_scheduled = true
    local my_exit = exit_seq
    UIManager:scheduleIn(0.4, function()
        if exiting or my_exit ~= exit_seq then return end
        if return_state ~= st then return end
        fm_restore_check(plugin, st)
    end)
end

-- nextTick 与兜底共用的检查入口：条件不满足时不清状态，交由兜底轮询
function fm_restore_check(plugin, st)
    if exiting then return end
    if return_state ~= st then return end
    if fm_reader_active() then
        -- 文档内部重载/切换：保留返回状态等待真正退出
        fm_schedule_fallback(plugin, st)
        return
    end
    if not fm_restore_state_valid(plugin) then
        fm_schedule_fallback(plugin, st)
        return
    end
    if fm_top_blocked(plugin) then
        -- 顶层有弹窗/菜单（如「退出 KOReader?」确认框）：先不恢复，等其处理完
        fm_schedule_fallback(plugin, st)
        return
    end
    fm_do_restore(plugin, st)
end

-- FileManager 插件 init 时调用：检测到待恢复的返回状态并已安排 nextTick 首帧前恢复则返回 true，否则 false
function kbpages.onFileManagerPluginInit(plugin)
    if exiting then return false end
    if not kbsettings.getReturnToBookshelf() then return false end
    local st = return_state
    if not st or not st.opened then return false end
    if fm_reader_active() then return false end
    if st.fm_restore_scheduled then return false end
    st.fm_restore_scheduled = true
    local captured = st
    local my_exit = exit_seq
    UIManager:nextTick(function()
        if exiting or my_exit ~= exit_seq then return end
        fm_restore_check(plugin, captured)
    end)
    return true
end

local function next_chapter_info(session)
    local books = session and session.books or {}
    local idx = tonumber(session and session.index) or 0
    for i = idx + 1, #books do
        local b = books[i]
        if b and (b.filename or b.text) then
            return i, b
        end
    end
end

local function close_builtin_end_dialog()
    local stack = UIManager._window_stack
    if type(stack) == "table" then
        for i = #stack, 1, -1 do
            local w = stack[i] and stack[i].widget
            if w and w.name == "end_document" and not w._closing then
                pcall(UIManager.close, UIManager, w)
                return true
            end
        end
    end
    if UIManager.getTopmostVisibleWidget then
        local ok, top = pcall(UIManager.getTopmostVisibleWidget, UIManager)
        if ok and top and top.name == "end_document" then
            pcall(UIManager.close, UIManager, top)
            return true
        end
    end
    return false
end

local function dismiss_end_prompt()
    local w = end_prompt_widget
    end_prompt_widget = nil
    end_prompt_actions = nil
    if w and not w._closing then
        pcall(UIManager.close, UIManager, w)
    end
end

function kbpages.getReadingSessionDebug()
    if not reading_session then return "none" end
    local ni, nb = next_chapter_info(reading_session)
    return "series=" .. tostring(reading_session.series_title)
        .. " idx=" .. tostring(reading_session.index)
        .. " book=" .. tostring(reading_session.book and reading_session.book.text)
        .. " next=" .. (ni and (tostring(ni) .. ":" .. tostring(nb.text)) or "none")
        .. " path=" .. tostring(reading_session.path)
end

function kbpages.getEndPromptDebug()
    if not end_prompt_widget or end_prompt_widget._closing then return "none" end
    local names = {}
    for k in pairs(end_prompt_actions or {}) do names[#names + 1] = tostring(k) end
    table.sort(names)
    return "shown actions=" .. table.concat(names, ",")
end

-- EndOfBook 标准事件：仅对从 Kavita 系列打开的书籍生效，弹窗提供「退出 / 接着下一话」
function kbpages.handleEndOfBook(plugin)
    local ui = plugin and plugin.ui
    if not (ui and ui.document) then return false end
    local okf, doc_file = pcall(function() return ui.document.file end)
    if not okf then return false end
    local sess = restore_reading_session_for_file(doc_file) or reading_session
    if not sess or not sess.path or doc_file ~= sess.path then return false end
    if end_prompt_widget and not end_prompt_widget._closing then return true end

    -- 先记录读完（本地统计按年份/路径去重），再弹窗
    pcall(function()
        local ok_h, h = pcall(util.partialMD5, doc_file)
        kbstats.recordFinished(doc_file, {
            title = sess.label or (sess.book and sess.book.text) or "",
            series = sess.series_title,
            series_id = sess.series_id,
            vol_id = sess.vol_id,
            doc_hash = sess.doc_hash or (ok_h and h or nil),
        })
        if kbstatssync.isEnabled() then
            pcall(kbstatssync.syncNow, kbstats, { push_self = true })
        end
    end)

    -- 先移除 KOReader 内置文末弹窗，避免出现两个对话框
    close_builtin_end_dialog()

    local next_idx, next_book = next_chapter_info(sess)
    local sess_skey = sess.series_key or kbpages.seriesKeyFor(sess.series_item, sess)
    local next_title = next_book and chapter_display_title(sess.series_title, next_book.text or _("下一话")) or nil
    local current_title = sess.label or chapter_display_title(sess.series_title, sess.book and sess.book.text)
    local next_path = next_book and kbpages.resolveExistingBookPath(sess.series_title, next_book, sess_skey) or nil
    local next_is_local = next_path and kbpages.isValidLocalFile(next_path) or false
    local title
    if next_book then
        title = T(_("本话已读完\n下一话：%1"), shorten_chars(next_title, 24))
    else
        title = T(_("本话已读完\n已读到《%1》的最后一话"), shorten_chars(sess.series_title or current_title or "", 20))
    end

    local dialog
    local function exit_reader()
        if end_prompt_widget == dialog then
            end_prompt_widget = nil
            end_prompt_actions = nil
        end
        if dialog and not dialog._closing then pcall(UIManager.close, UIManager, dialog) end
        UIManager:nextTick(function()
            local ok_rui, RUI = pcall(require, "apps/reader/readerui")
            local rui = ok_rui and RUI and RUI.instance
            if rui then
                -- onHome 会关闭阅读器并重新打开文件管理器（onClose 会直接退出整个 KOReader）
                rui:onHome()
            end
        end)
    end
    local function open_next()
        if end_prompt_widget == dialog then
            end_prompt_widget = nil
            end_prompt_actions = nil
        end
        if dialog and not dialog._closing then pcall(UIManager.close, UIManager, dialog) end
        local function proceed(book)
            local ctx = {
                series_title = sess.series_title,
                series_item = sess.series_item,
                series_id = sess.series_id,
                series_key = sess_skey,
                books = sess.books,
                index = next_idx,
                book = book,
                label = next_title,
                generic_opds = sess.generic_opds,
                feed_url = sess.feed_url,
                feed_title = sess.feed_title,
                webdav = sess.webdav,
                webdav_dir = sess.webdav_dir,
            }
            UIManager:nextTick(function()
                local ok_rui, RUI = pcall(require, "apps/reader/readerui")
                local rui = ok_rui and RUI and RUI.instance
                local p = (rui and rui.kavitabooks) or plugin
                if not p or not p.ui then return end
                kbpages.downloadAndOpen(p, sess.series_title, book, {
                    preserve_return = true,
                    series_key = sess_skey,
                    chapter_context = ctx,
                })
            end)
        end
        local next_path_local = kbpages.resolveExistingBookPath(sess.series_title, next_book, sess_skey)
        if next_book.download_url or (next_path_local and kbpages.isValidLocalFile(next_path_local)) then
            proceed(next_book)
        else
            -- 重启后恢复的会话没有带下载地址：联网刷新系列列表后再下载下一话。
            -- 先过离线门禁；show_busy / close_busy 全部放进 runWhenConnected 回调：
            -- 用户取消联网弹窗时不会留下永远关不掉的忙碌提示。
            if not guardOnlineAction("download") then return end
            run_connected(function()
                local busy = show_busy(_("正在读取下一话…"))
                local done = false
                local function on_refreshed(ok, err)
                    if done then return end
                    done = true
                    close_busy(busy)
                    if not ok then
                        show_error(err, _("无法打开下一话"))
                        return
                    end
                    -- 采用 next_chapter_info 返回的真实索引（跳过无文件名 / 标题的占位卷册），不再硬编码 sess.index + 1
                    local ni, nb = next_chapter_info(sess)
                    if not ni or not nb then
                        show_error(_("已经没有下一话"), _("无法打开下一话"))
                        return
                    end
                    next_idx = ni
                    next_book = nb
                    next_title = chapter_display_title(sess.series_title, next_book.text or _("下一话"))
                    proceed(next_book)
                end
                local ok_call, err_call = pcall(refresh_session_books, sess, on_refreshed)
                if not ok_call and not done then
                    done = true
                    close_busy(busy)
                    show_error(err_call, _("无法打开下一话"))
                end
            end)
        end
    end

    local buttons
    if next_book then
        buttons = {
            {
                {
                    text = next_is_local and _("接着看下一话") or _("下载并看下一话"),
                    callback = open_next,
                },
                {
                    text = _("留在本书"),
                    callback = dismiss_end_prompt,
                },
                {
                    text = _("返回书架"),
                    callback = exit_reader,
                },
            },
        }
        end_prompt_actions = { next = open_next, exit = exit_reader }
    else
        buttons = {
            {
                {
                    text = _("返回书架"),
                    callback = exit_reader,
                },
                {
                    text = _("留在本书"),
                    callback = dismiss_end_prompt,
                },
            },
        }
        end_prompt_actions = { exit = exit_reader }
    end

    dialog = ButtonDialog:new{
        name = "kavita_chapter_end",
        title = title,
        title_align = "center",
        buttons = buttons,
        tap_close_callback = function()
            if end_prompt_widget == dialog then
                end_prompt_widget = nil
                end_prompt_actions = nil
            end
        end,
    }
    end_prompt_widget = dialog
    logger.info("KavitaBooks: chapter end prompt", "idx=" .. tostring(sess.index),
        "next=" .. tostring(next_title or "none"), "local_next=" .. tostring(next_is_local))
    UIManager:show(dialog)
    return true
end

kbpages.clearEndPrompt = dismiss_end_prompt

------------------------------------------------------------------------
-- 本地下载管理（下载状态徽标 / 批量删除 / 下载进度条）
------------------------------------------------------------------------
-- 文件名/目录名安全化：在 util.getSafeFilename 之上再处理 "." / ".." / 首尾点号，
-- 避免系列名恰好是 ".." 时 seriesDir() 变成下载根目录、批量删除误删整个下载目录。
local function safe_component(text, fallback, limit)
    local root = kbsettings.getDownloadDir()
    local s = util.getSafeFilename(tostring(text or ""), root, limit or 100) or ""
    s = s:gsub("^%s+", ""):gsub("[%s%.]+$", "")
    if s == "" or s == "." or s == ".." then return fallback end
    if s:sub(1, 1) == "." then s = "_" .. s:sub(2) end
    return s
end

local function hasDotSegment(path)
    for seg in tostring(path or ""):gmatch("[^/]+") do
        if seg == "." or seg == ".." then return true end
    end
    return false
end

-- 真正的目录边界校验：拒绝 NUL、"." / ".." 路径段，并要求 path 严格位于 root 之下
local function isPathInside(root, path)
    if type(root) ~= "string" or type(path) ~= "string" then return false end
    if root == "" or path == "" or root:sub(1, 1) ~= "/" or path:sub(1, 1) ~= "/" then return false end
    if root:find("%z") or path:find("%z") then return false end
    if hasDotSegment(root) or hasDotSegment(path) then return false end
    local prefix = root:sub(-1) == "/" and root or (root .. "/")
    return #path > #prefix and path:sub(1, #prefix) == prefix
end

local function truncate_utf8_plain(str, max_bytes)
    if type(str) ~= "string" then return "" end
    if #str <= max_bytes then return str end
    local i, cut = 1, 0
    while i <= #str do
        local b = str:byte(i)
        local len = 1
        if b >= 0xF0 then len = 4
        elseif b >= 0xE0 then len = 3
        elseif b >= 0xC0 then len = 2 end
        if i + len - 1 > max_bytes then break end
        cut = i + len - 1
        i = i + len
    end
    return str:sub(1, cut)
end

local function safe_series_title(title, limit)
    local s = safe_component(title, "Kavita", limit or 100)
    local lim = limit or 100
    if #s > lim then
        s = truncate_utf8_plain(s, lim)
        s = s:gsub("^%s+", ""):gsub("[%s%.]+$", "")
        if s == "" or s == "." or s == ".." then s = "Kavita" end
        if s:sub(1, 1) == "." then s = "_" .. s:sub(2) end
    end
    return s
end

local function legacy_title_key(title)
    if not kbsettings.getDownloadDir then return nil end
    return safe_series_title(title, 100)
end

function kbpages.legacySeriesDir(title)
    local root = kbsettings.getDownloadDir()
    return root .. "/" .. safe_series_title(title, 100)
end

local function series_dir_with_sep(root, title, key, sep)
    local suffix = " [id" .. sep .. key .. "]"
    local title_limit = math.max(16, 100 - #suffix)
    local safe_title = safe_series_title(title, title_limit)
    local full = root .. "/" .. safe_title .. suffix
    if not isPathInside(root, full) then
        return root .. "/Kavita" .. suffix, suffix
    end
    return full, suffix
end

-- 跨平台隔离目录命名统一使用 "-"（[id-<key>]），避免 vfat/fuse.fsp 与 Android 拦截 ":"
function kbpages.seriesDir(title, series_key)
    local root = kbsettings.getDownloadDir()
    local key = kbpages.normalizeSeriesKey(series_key)
    if not key then
        return root .. "/" .. safe_series_title(title, 100)
    end
    local full = series_dir_with_sep(root, title, key, "-")
    return full
end

local compute_ambiguous_titles
do
    local function collect_entries_into(list, buckets, out_ambig)
        for _, e in ipairs(list or {}) do
            if type(e) == "table" and e.kind == "series" and e.text then
                local lk = legacy_title_key(e.text)
                if lk then
                    local lkl = lk:lower()
                    local sk = kbpages.seriesKeyFor(e)
                    if sk then
                        buckets[lkl] = buckets[lkl] or {}
                        buckets[lkl][sk] = true
                        local count = 0
                        for _ in pairs(buckets[lkl]) do
                            count = count + 1
                            if count >= 2 then
                                out_ambig[lkl] = true
                                break
                            end
                        end
                    end
                end
            end
        end
    end
    compute_ambiguous_titles = function(extra_entries)
        local buckets, ambig = {}, {}
        collect_entries_into(extra_entries, buckets, ambig)
        if kbpages._home_cache then
            collect_entries_into(kbpages._home_cache.on_deck, buckets, ambig)
            collect_entries_into(kbpages._home_cache.recent, buckets, ambig)
        end
        for _, cache in pairs(kbpages._lib_cache or {}) do
            if type(cache) == "table" then
                collect_entries_into(cache.items, buckets, ambig)
                collect_entries_into(cache.first, buckets, ambig)
            end
        end
        return ambig, buckets
    end
end

-- 判断旧目录 <系列名>/ 是否存在同名歧义（一旦存在歧义，旧目录不归属任一系列、也不允许被删除）
local function is_title_ambiguous(title, series_key, opts)
    local key = kbpages.normalizeSeriesKey(series_key)
    if not key then return false end
    local lk = legacy_title_key(title)
    if not lk then return false end
    local lkl = lk:lower()
    opts = opts or {}
    if opts.ambiguous_titles and (opts.ambiguous_titles[lkl] or opts.ambiguous_titles[lk]) then
        return true
    end
    local extra = opts.known_entries
    if not extra and opts.get_items then
        local ok, res = pcall(opts.get_items)
        if ok and type(res) == "table" then extra = res end
    end
    local ambig, buckets = compute_ambiguous_titles(extra)
    if ambig[lkl] then return true end
    local seen = buckets[lkl]
    if seen then
        for sk in pairs(seen) do
            if sk ~= key then return true end
        end
    end
    -- 磁盘检查：下载根目录中是否已存在同名但不同 [id-<other_key>] 或历史 [id:<other_key>] 的目录
    local root = kbsettings.getDownloadDir and kbsettings.getDownloadDir()
    if root and root ~= "" and lfs.dir and lfs.attributes(root, "mode") == "directory" then
        local ok, iter, state = pcall(lfs.dir, root)
        if ok then
            for name in iter, state do
                if name ~= "." and name ~= ".." then
                    local dtitle, sep, did = name:match("^(.*) %[id([:%-])([%w_%-]+)%]$")
                    if dtitle and sep and did and did ~= key then
                        local suffix = " [id" .. sep .. did .. "]"
                        local expected = safe_series_title(title, math.max(16, 100 - #suffix))
                        local dl = dtitle:lower()
                        if dl == expected:lower() or dl == lkl then
                            if lfs.attributes(root .. "/" .. name, "mode") == "directory" then
                                return true
                            end
                        end
                    end
                end
            end
        end
    end
    return false
end

local function is_readable_book_name(name)
    return name ~= "." and name ~= ".." and name:sub(1, 1) ~= "."
        and not name:match("%.part$") and not name:match("%.tmp$")
        and not name:match("%.bak$")
end

-- 解析系列用于只读统计的目录列表：新目录优先；仅当无同名歧义时才兼容只读旧目录
local function resolve_readable_series_dirs(title, series_key, opts)
    local key = kbpages.normalizeSeriesKey(series_key)
    if not key then
        local dir = kbpages.seriesDir(title, nil)
        if lfs.attributes(dir, "mode") == "directory" then
            return { { dir = dir, legacy = true } }
        end
        return {}
    end
    local out = {}
    local new_dir = kbpages.seriesDir(title, key)
    if lfs.attributes(new_dir, "mode") == "directory" then
        out[#out + 1] = { dir = new_dir, legacy = false }
    end
    local leg_dir = kbpages.legacySeriesDir(title)
    if leg_dir ~= new_dir and lfs.attributes(leg_dir, "mode") == "directory" then
        if not is_title_ambiguous(title, key, opts) then
            out[#out + 1] = { dir = leg_dir, legacy = true }
        end
    end
    return out
end

-- 只读查找本地已存在且有效的书籍路径（新目录优先；无同名歧义时兼容旧目录）
function kbpages.resolveExistingBookPath(series_title, book, series_key, opts)
    if book and book.webdav then
        local _, p = kbpages.bookPath(series_title, book, nil)
        if p and kbpages.isValidLocalFile(p) then return p, false end
        return nil, false
    end
    local skey = series_key
    if skey == nil and type(opts) == "table" and opts.series_key ~= nil then
        skey = opts.series_key
    end
    local key = kbpages.normalizeSeriesKey(skey)
    local _, new_path = kbpages.bookPath(series_title, book, key)
    if new_path and kbpages.isValidLocalFile(new_path) then
        return new_path, false
    end
    if key and not is_title_ambiguous(series_title, key, opts) then
        local _, leg_path = kbpages.bookPath(series_title, book, nil)
        if leg_path and leg_path ~= new_path and kbpages.isValidLocalFile(leg_path) then
            return leg_path, true
        end
    end
    return nil, false
end

-- 文件完整性缓存：{size, modification, ok}；用于过滤旧版下载 bug 留下的截断/损坏文件
local valid_cache = {}
function kbpages.isValidLocalFile(path)
    if not path or path == "" then return false end
    local mode = lfs.attributes(path, "mode")
    if mode ~= "file" then return false end
    local size = lfs.attributes(path, "size") or -1
    local mtime = lfs.attributes(path, "modification") or 0
    local c = valid_cache[path]
    if c and c.size == size and c.modification == mtime then
        return c.ok
    end
    local ok, why = kbdownload.is_valid_file(path)
    valid_cache[path] = { size = size, modification = mtime, ok = ok }
    if not ok then
        logger.info("KavitaBooks: local file invalid", path, why)
    end
    return ok
end

local function count_valid_in_dir(dir)
    if not dir or lfs.attributes(dir, "mode") ~= "directory" then return 0 end
    local n = 0
    local ok, iter, state = pcall(lfs.dir, dir)
    if not ok then return 0 end
    for name in iter, state do
        -- 忽略隐藏文件（.DS_Store 等）、临时文件（.part/.tmp）与 replaceFile 备份（.bak），只统计真正可读的本地书
        if is_readable_book_name(name) then
            local full = dir .. "/" .. name
            if lfs.attributes(full, "mode") == "file" and kbpages.isValidLocalFile(full) then
                n = n + 1
            end
        end
    end
    return n
end

function kbpages.localCount(title, series_key, opts)
    if type(series_key) == "table" then
        opts = series_key
        series_key = opts.series_key
    end
    local dirs = resolve_readable_series_dirs(title, series_key, opts)
    if #dirs == 0 then return 0 end
    if #dirs == 1 then return count_valid_in_dir(dirs[1].dir) end
    local seen_names = {}
    local n = 0
    for _, item in ipairs(dirs) do
        local ok, iter, state = pcall(lfs.dir, item.dir)
        if ok then
            for name in iter, state do
                if is_readable_book_name(name) and not seen_names[name] then
                    local full = item.dir .. "/" .. name
                    if lfs.attributes(full, "mode") == "file" and kbpages.isValidLocalFile(full) then
                        seen_names[name] = true
                        n = n + 1
                    end
                end
            end
        end
    end
    return n
end

-- 删除指定系列的本地下载：
-- 1) 仅当 series_key 合法时，才允许递归删除该 key 独占的 `[id-<key>]` 新目录（向后兼容历史 `[id:<key>]` 独占目录）；
-- 2) 严禁因为删除某个系列就递归删除旧 `<系列名>/` 目录；
-- 3) 若无同名歧义且传入了明确归属的文件清单（opts.book_filenames / opts.books），
--    仅对旧目录里匹配的具体文件逐一调用 deleteLocalBook 清理，归属不明的文件一律保留。
function kbpages.deleteLocalSeries(title, series_key, opts)
    if type(series_key) == "table" then
        opts = series_key
        series_key = opts.series_key
    end
    opts = opts or {}
    local key = kbpages.normalizeSeriesKey(series_key)
    local root = kbsettings.getDownloadDir()
    local removed = 0

    if key then
        -- 双重边界校验：只允许删除下载根目录下一级且带当前 [id-<key>] 或历史 [id:<key>] 后缀的独占目录
        for _, sep in ipairs({ "-", ":" }) do
            local dir, expected_suffix = series_dir_with_sep(root, title, key, sep)
            if isPathInside(root, dir) then
                local rel = dir:sub(#root + 2)
                if rel ~= "" and not rel:find("/", 1, true)
                    and #rel > #expected_suffix and rel:sub(-#expected_suffix) == expected_suffix
                    and lfs.attributes(dir, "mode") == "directory" then
                    local names = {}
                    local ok, iter, state = pcall(lfs.dir, dir)
                    if ok then
                        for name in iter, state do
                            if name ~= "." and name ~= ".." then
                                names[#names + 1] = name
                            end
                        end
                    end
                    for _, name in ipairs(names) do
                        local p = dir .. "/" .. name
                        local mode = lfs.attributes(p, "mode")
                        if mode == "file" then
                            if os.remove(p) then
                                removed = removed + 1
                                valid_cache[p] = nil
                                kbfingerprint.remove(p)
                            end
                        elseif mode == "directory" and not name:match("%.sdr$") then
                            local sub = {}
                            local sok, siter, sstate = pcall(lfs.dir, p)
                            if sok then
                                for sname in siter, sstate do
                                    if sname ~= "." and sname ~= ".." then sub[#sub + 1] = sname end
                                end
                            end
                            for _, sname in ipairs(sub) do os.remove(p .. "/" .. sname) end
                            lfs.rmdir(p)
                        end
                    end
                    lfs.rmdir(dir)
                end
            end
        end
    end

    -- 旧目录只做逐文件精确清理（仅无歧义且明确给出书单/文件列表时）
    local explicit_names = opts.book_filenames
    if not explicit_names and type(opts.books) == "table" and #opts.books > 0 then
        explicit_names = {}
        for _, b in ipairs(opts.books) do
            local _, leg_p = kbpages.bookPath(title, b, nil)
            local fname = leg_p and leg_p:match("([^/]+)$")
            if fname and fname ~= "" then explicit_names[#explicit_names + 1] = fname end
        end
    end
    if explicit_names and #explicit_names > 0 and (not key or not is_title_ambiguous(title, key, opts)) then
        local leg_dir = kbpages.legacySeriesDir(title)
        if isPathInside(root, leg_dir) and lfs.attributes(leg_dir, "mode") == "directory" then
            for _, fname in ipairs(explicit_names) do
                local safe_f = safe_component(fname, "", 200)
                if safe_f ~= "" then
                    local full = leg_dir .. "/" .. safe_f
                    if kbpages.deleteLocalBook(full) then
                        removed = removed + 1
                    end
                end
            end
        end
    end

    return removed
end

-- 清理下载目录（最多两层：<root>/<系列>/<文件>）与封面缓存里的 .part/.tmp 残留
-- 仅删除临时后缀文件，不碰真正下载完成的书；启动时调用一次。返回删除数量。
function kbpages.cleanupStaleTempFiles()
    local removed = 0
    local root = kbsettings.getDownloadDir()
    local function scan_dir(dir, depth)
        local ok, iter, state = pcall(lfs.dir, dir)
        if not ok then return end
        local names = {}
        for name in iter, state do
            if name ~= "." and name ~= ".." then names[#names + 1] = name end
        end
        for _, name in ipairs(names) do
            local p = dir .. "/" .. name
            local mode = lfs.attributes(p, "mode")
            if mode == "file" then
                if name:match("%.part$") or name:match("%.tmp$") then
                    if os.remove(p) then removed = removed + 1 end
                end
            elseif mode == "directory" and depth < 4 and name:sub(1, 1) ~= "." and not name:match("%.sdr$") then
                scan_dir(p, depth + 1)
            end
        end
    end
    if lfs.attributes(root, "mode") == "directory" then
        scan_dir(root, 0)
    end
    removed = removed + (kbcover.cleanupTemp() or 0)
    if removed > 0 then
        logger.info("KavitaBooks: cleaned stale temp files", removed)
    end
    return removed
end

-- 本机下载统计：下载目录（两层结构）内通过完整性校验的文件数量与总大小
function kbpages.downloadStats()
    local files, bytes = 0, 0
    local root = kbsettings.getDownloadDir()
    local function scan_dir(dir, depth)
        local ok, iter, state = pcall(lfs.dir, dir)
        if not ok then return end
        local names = {}
        for name in iter, state do
            if name ~= "." and name ~= ".." then names[#names + 1] = name end
        end
        for _, name in ipairs(names) do
            local p = dir .. "/" .. name
            local attr = lfs.attributes(p)
            if attr and attr.mode == "file" then
                if name:sub(1, 1) ~= "." and not name:match("%.part$") and not name:match("%.tmp$")
                    and not name:match("%.bak$") and kbpages.isValidLocalFile(p) then
                    files = files + 1
                    bytes = bytes + (attr.size or 0)
                end
            elseif attr and attr.mode == "directory" and depth < 4 and name:sub(1, 1) ~= "." and not name:match("%.sdr$") then
                scan_dir(p, depth + 1)
            end
        end
    end
    if lfs.attributes(root, "mode") == "directory" then scan_dir(root, 0) end
    return { files = files, bytes = bytes, temp = kbpages.countStaleTempFiles(), dir = root }
end

-- 删除单本已下载书籍（保留 KOReader 阅读进度/书签/高亮 sidecar <书名>.sdr，仅清理空系列目录）
-- 只允许删除下载根目录内的普通文件；返回 true/false
function kbpages.deleteLocalBook(path)
    if not path or path == "" then return false end
    local root = kbsettings.getDownloadDir()
    if not isPathInside(root, path) then return false end
    if lfs.attributes(path, "mode") ~= "file" then return false end
    if not os.remove(path) then return false end
    valid_cache[path] = nil
    kbfingerprint.remove(path)
    local parent = util.splitFilePathName(path)
    if parent and parent ~= "" and parent ~= root then pcall(lfs.rmdir, parent) end
    return true
end

-- 清除全部本地下载：只删除下载目录内通过校验的书籍文件（保留 .sdr 阅读进度/书签/高亮，不影响远端服务器），并移除空目录
function kbpages.clearAllLocalDownloads()
    local removed, bytes = 0, 0
    local root = kbsettings.getDownloadDir()
    if lfs.attributes(root, "mode") ~= "directory" then return 0, 0 end
    local targets, dirs = {}, {}
    local function scan_dir(dir, depth)
        local ok, iter, state = pcall(lfs.dir, dir)
        if not ok then return end
        local names = {}
        for name in iter, state do
            if name ~= "." and name ~= ".." then names[#names + 1] = name end
        end
        for _, name in ipairs(names) do
            local p = dir .. "/" .. name
            local attr = lfs.attributes(p)
            if attr and attr.mode == "file" then
                if name:sub(1, 1) ~= "." and not name:match("%.part$") and not name:match("%.tmp$")
                    and kbpages.isValidLocalFile(p) then
                    targets[#targets + 1] = { path = p, size = attr.size or 0 }
                end
            elseif attr and attr.mode == "directory" and depth < 4 and name:sub(1, 1) ~= "." and not name:match("%.sdr$") then
                dirs[#dirs + 1] = p
                scan_dir(p, depth + 1)
            end
        end
    end
    scan_dir(root, 0)
    for _, t in ipairs(targets) do
        if os.remove(t.path) then
            removed = removed + 1
            bytes = bytes + (t.size or 0)
            valid_cache[t.path] = nil
            kbfingerprint.remove(t.path)
        end
    end
    valid_cache = {}
    -- 前序收集时父目录在前；加深扫描后必须倒序删除（先删最深层），否则父目录因非空而删除失败。
    for di = #dirs, 1, -1 do pcall(lfs.rmdir, dirs[di]) end
    if removed > 0 then
        logger.info("KavitaBooks: cleared local downloads", removed)
    end
    return removed, bytes
end

-- 统计下载目录中的临时残留数量（不删除）
function kbpages.countStaleTempFiles()
    local n = 0
    local root = kbsettings.getDownloadDir()
    local function scan_dir(dir, depth)
        local ok, iter, state = pcall(lfs.dir, dir)
        if not ok then return end
        local names = {}
        for name in iter, state do
            if name ~= "." and name ~= ".." then names[#names + 1] = name end
        end
        for _, name in ipairs(names) do
            local p = dir .. "/" .. name
            local mode = lfs.attributes(p, "mode")
            if mode == "file" and (name:match("%.part$") or name:match("%.tmp$")) then
                n = n + 1
            elseif mode == "directory" and depth < 4 and name:sub(1, 1) ~= "." and not name:match("%.sdr$") then
                scan_dir(p, depth + 1)
            end
        end
    end
    if lfs.attributes(root, "mode") == "directory" then scan_dir(root, 0) end
    local cdir = kbcover.cacheDir()
    if lfs.attributes(cdir, "mode") == "directory" then
        local ok, iter, state = pcall(lfs.dir, cdir)
        if ok then
            for name in iter, state do
                if name ~= "." and name ~= ".." and name:match("%.tmp$") then n = n + 1 end
            end
        end
    end
    return n
end

function kbpages.confirmDeleteLocal(grid, entries, opts)
    opts = opts or {}
    -- 只统计实际可安全删除的系列（带 key 的独占新目录 [id-<key>] 或兼容旧 [id:<key>]）；旧版纯标题目录无归属清单不做整系列误删
    local actual, legacy_only = {}, {}
    local root = kbsettings.getDownloadDir()
    for _, e in ipairs(entries or {}) do
        local skey = kbpages.seriesKeyFor(e)
        local new_count = 0
        if skey then
            new_count = count_valid_in_dir(kbpages.seriesDir(e.text, skey))
            if new_count == 0 then
                local leg_key_dir = series_dir_with_sep(root, e.text, skey, ":")
                new_count = count_valid_in_dir(leg_key_dir)
            end
        end
        if new_count > 0 then
            actual[#actual + 1] = e
        elseif kbpages.localCount(e.text, skey, opts) > 0 then
            legacy_only[#legacy_only + 1] = e
        end
    end
    local n = #actual
    if n == 0 then
        if #legacy_only > 0 then
            UIManager:show(InfoMessage:new{
                text = _("旧版目录暂不支持从书架整系列删除，请进入系列逐本删除（或前往 设置 → 本机存储 清理）"),
                timeout = 4,
            })
        else
            UIManager:show(InfoMessage:new{ text = _("所选没有已下载文件"), timeout = 3 })
        end
        return
    end
    local confirm_text = T(_("将删除 %1 个系列的本地文件（保留阅读进度与书签，不影响远端服务器），确定？"), n)
    if #legacy_only > 0 then
        confirm_text = confirm_text .. "\n" .. T(_("另有 %1 个旧版目录将跳过，请进入系列逐本删除。"), #legacy_only)
    end
    local dlg
    dlg = ConfirmBox:new{
        text = confirm_text,
        ok_text = _("删除"),
        ok_callback = function()
            UIManager:close(dlg)
            kbpages._dev_last_confirm = nil
            local total_files, total_series, kept_legacy = 0, 0, 0
            for _, e in ipairs(actual) do
                local skey = kbpages.seriesKeyFor(e)
                local c = kbpages.deleteLocalSeries(e.text, skey, opts)
                if c > 0 then
                    total_series = total_series + 1
                    total_files = total_files + c
                end
                -- 按实际删除后结果回填，避免旧目录仍有保留文件时误清零
                e.local_count = kbpages.localCount(e.text, skey, opts)
                if e.local_count > 0 then kept_legacy = kept_legacy + 1 end
            end
            grid:setSelectionMode(false)
            grid:refreshLocalStatus()
            local msg = T(_("已删除 %1 个系列的本地下载（%2 个文件）"), total_series, total_files)
            if kept_legacy > 0 then
                msg = msg .. "\n" .. T(_("另有 %1 个系列的旧版目录文件保留"), kept_legacy)
            end
            UIManager:show(InfoMessage:new{
                text = msg,
                timeout = kept_legacy > 0 and 4 or 3,
            })
        end,
        cancel_text = _("取消"),
        cancel_callback = function()
            kbpages._dev_last_confirm = nil
            UIManager:close(dlg)
        end,
    }
    kbpages._dev_last_confirm = dlg
    UIManager:show(dlg)
end

-- 卷册列表（多卷系列）的批量删除本地文件：只删本地，不碰服务端；只统计实际已下载的卷册
function kbpages.confirmDeleteVolumes(menu, entries, on_done)
    local actual = {}
    for _, e in ipairs(entries or {}) do
        if e.local_path and kbpages.isValidLocalFile(e.local_path) then
            actual[#actual + 1] = e
        end
    end
    local n = #actual
    if n == 0 then
        UIManager:show(InfoMessage:new{ text = _("所选没有已下载文件"), timeout = 3 })
        return
    end
    local dlg
    dlg = ConfirmBox:new{
        text = T(_("将删除 %1 个卷册的本地文件（保留阅读进度与书签，不影响远端服务器），确定？"), n),
        ok_text = _("删除"),
        ok_callback = function()
            UIManager:close(dlg)
            kbpages._dev_last_confirm = nil
            local removed, failed = 0, 0
            for _, e in ipairs(actual) do
                if e.local_path and kbpages.deleteLocalBook(e.local_path) then
                    removed = removed + 1
                    e.local_count = 0
                else
                    failed = failed + 1
                end
            end
            -- 先刷新行状态（已下载标记），退出选择模式时会重建列表
            if on_done then on_done(removed) end
            menu:setSelectionMode(false)
            local msg = failed > 0
                and T(_("已删除 %1 个本地文件，%2 个删除失败"), removed, failed)
                or T(_("已删除 %1 个本地文件"), removed)
            UIManager:show(InfoMessage:new{
                text = msg,
                timeout = 3,
            })
        end,
        cancel_text = _("取消"),
        cancel_callback = function()
            kbpages._dev_last_confirm = nil
            UIManager:close(dlg)
        end,
    }
    kbpages._dev_last_confirm = dlg
    UIManager:show(dlg)
end

local function parse_size_bytes(s)
    if not s then return nil end
    local num, unit = tostring(s):match("([%d%.]+)%s*(%a+)")
    num = tonumber(num)
    if not num then return nil end
    unit = unit:upper()
    if unit == "KB" then return num * 1024 end
    if unit == "MB" then return num * 1024 * 1024 end
    if unit == "GB" then return num * 1024 * 1024 * 1024 end
    if unit == "B" then return num end
    return nil
end
kbpages.parseSizeBytes = parse_size_bytes

function kbpages.humanSize(bytes)
    bytes = bytes or 0
    if bytes >= 1024 * 1024 * 1024 then
        return string.format("%.2f GB", bytes / 1024 / 1024 / 1024)
    elseif bytes >= 1024 * 1024 then
        return string.format("%.1f MB", bytes / 1024 / 1024)
    elseif bytes >= 1024 then
        return string.format("%d KB", math.floor(bytes / 1024))
    end
    return string.format("%d B", math.floor(bytes))
end

------------------------------------------------------------------------
-- 下载进度弹窗 / 批量下载目标收集 / 串行批量下载 / 下载确认框
-- 实现已拆至 kbdlg.lua（2026-12-20 kbpages 拆分 ①）；以下为同名公开薄包装（名称、签名与行为不变），
-- 均在函数体内按需 require，首参传 kbpages 供模块访问 kbpages.* 与 kbpages._helpers。
------------------------------------------------------------------------
function kbpages.showProgressToast(title_text, expected, initial_text)
    return require("kbdlg").showProgressToast(kbpages, title_text, expected, initial_text)
end

-- 兼容 kbpages 内部调用与 devAuto helpers 既有名字（同一函数引用）
local show_progress_toast = kbpages.showProgressToast

function kbpages.collectVolumeDownloadTargets(entries, series_title, series_key, opts)
    return require("kbdlg").collectVolumeDownloadTargets(kbpages, entries, series_title, series_key, opts)
end

function kbpages.collectSeriesDownloadTargets(series_entries, fetch_feed, opts)
    return require("kbdlg").collectSeriesDownloadTargets(kbpages, series_entries, fetch_feed, opts)
end

function kbpages.runBatchDownload(targets, opts)
    return require("kbdlg").runBatchDownload(kbpages, targets, opts)
end

function kbpages.confirmDownloadVolumes(menu, entries, series_title, on_done, series_key, opts)
    return require("kbdlg").confirmDownloadVolumes(kbpages, menu, entries, series_title, on_done, series_key, opts)
end

function kbpages.confirmDownloadSeries(grid, entries)
    return require("kbdlg").confirmDownloadSeries(kbpages, grid, entries)
end

------------------------------------------------------------------------
-- 资料库选择器（顶部筛选胶囊 → ButtonDialog；默认“全部”）
------------------------------------------------------------------------
-- 资料库稳定 key：优先 "id:<id>"（仅字母数字/_/-），否则 "title:<库名>"；绝不包含 href / apiKey
local function library_key(lib)
    local id = lib and lib.id ~= nil and tostring(lib.id) or ""
    if id ~= "" and #id <= 64 and id:match("^[%w_%-]+$") then
        return "id:" .. id
    end
    local text = tostring((lib and lib.text) or "?")
    if #text > 200 then text = text:sub(1, 200) end
    return "title:" .. text
end

-- 按已保存顺序重排资料库；未记录的新资料库保持原顺序追加在末尾
function kbpages.orderLibraries(libraries)
    local list = {}
    for i, lib in ipairs(libraries or {}) do list[i] = lib end
    local saved = kbsettings.getLibraryOrder()
    if #saved == 0 then return list end
    local rank = {}
    for i, k in ipairs(saved) do rank[k] = i end
    local keyed = {}
    for i, lib in ipairs(list) do
        keyed[i] = { lib = lib, rank = rank[library_key(lib)] or (100000 + i), idx = i }
    end
    table.sort(keyed, function(a, b)
        if a.rank == b.rank then return a.idx < b.idx end
        return a.rank < b.rank
    end)
    local out = {}
    for i, k in ipairs(keyed) do out[i] = k.lib end
    return out
end

function kbpages.saveLibraryOrder(libraries)
    local keys = {}
    for i, lib in ipairs(libraries or {}) do keys[i] = library_key(lib) end
    kbsettings.setLibraryOrder(keys)
end

function kbpages.moveLibraryInOrder(libraries, idx, dir)
    local j = idx + dir
    if not libraries or not libraries[idx] or not libraries[j] then return false end
    libraries[idx], libraries[j] = libraries[j], libraries[idx]
    kbpages.saveLibraryOrder(libraries)
    return true
end

-- 资料库顺序管理（墨水屏友好：每行 ↑ / 库名 / ↓，点按即保存；不依赖手机式长按拖动）
function kbpages.showLibraryOrderDialog(plugin, libraries, on_done)
    local orig = {}
    for i, lib in ipairs(libraries or {}) do orig[i] = lib end
    local ordered = kbpages.orderLibraries(orig)
    kbpages.saveLibraryOrder(ordered)
    local dialog
    local function show()
        local screen_min = math.min(Screen:getWidth(), Screen:getHeight())
        local dialog_w = math.floor(screen_min * 0.9)
        local arrow_w = math.max(px(44), math.floor(dialog_w * 0.16))
        local buttons = {}
        for i, lib in ipairs(ordered) do
            local label = lib.text or "?"
            table.insert(buttons, {
                {
                    text = "↑",
                    width = arrow_w,
                    enabled = i > 1,
                    callback = function()
                        if kbpages.moveLibraryInOrder(ordered, i, -1) then
                            UIManager:close(dialog)
                            show()
                        end
                    end,
                },
                {
                    text = T(_("%1. %2"), i, label),
                    callback = function() end,
                },
                {
                    text = "↓",
                    width = arrow_w,
                    enabled = i < #ordered,
                    callback = function()
                        if kbpages.moveLibraryInOrder(ordered, i, 1) then
                            UIManager:close(dialog)
                            show()
                        end
                    end,
                },
            })
        end
        table.insert(buttons, {
            {
                text = _("重置默认顺序"),
                callback = function()
                    UIManager:close(dialog)
                    ordered = {}
                    for i, lib in ipairs(orig) do ordered[i] = lib end
                    kbpages.saveLibraryOrder(ordered)
                    show()
                end,
            },
            {
                text = _("完成"),
                callback = function()
                    UIManager:close(dialog)
                    kbpages.saveLibraryOrder(ordered)
                    if on_done then on_done(ordered) end
                end,
            },
        })
        dialog = ButtonDialog:new{
            title = _("资料库顺序（点 ↑ ↓ 调整，自动保存）"),
            buttons = buttons,
        }
        kbpages._dev_order_dialog = dialog
        kbpages._dev_order_libs = ordered
        UIManager:show(dialog)
    end
    show()
end

function kbpages.showLibraryPicker(plugin, current_id, libraries, on_select)
    local dialog
    local buttons = {}
    local ordered = kbpages.orderLibraries(libraries or {})
    local function add_choice(text, fn)
        table.insert(buttons, {
            {
                text = text,
                callback = function()
                    UIManager:close(dialog)
                    fn()
                end,
            },
        })
    end
    local all_text = _("全部（最近阅读 + 最近添加）")
    if current_id == nil then all_text = "✓ " .. all_text end
    add_choice(all_text, function() on_select(nil) end)
    for _, lib in ipairs(ordered) do
        if lib.href then
            local text = lib.text or "?"
            if current_id ~= nil and tostring(lib.id) == tostring(current_id) then
                text = "✓ " .. text
            end
            add_choice(text, function() on_select(lib) end)
        end
    end
    if kbsettings.isCloudSyncConfigured() then
        add_choice(_("云同步"), function()
            enterCloudImport(plugin)
        end)
    end
    if #ordered >= 2 then
        add_choice(_("管理资料库顺序…"), function()
            kbpages.showLibraryOrderDialog(plugin, libraries, function()
                kbpages.showLibraryPicker(plugin, current_id, libraries, on_select)
            end)
        end)
    end
    add_choice(_("取消"), function() end)
    dialog = ButtonDialog:new{
        title = _("选择资料库"),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

------------------------------------------------------------------------
-- 首页：最近阅读 + 资料库
------------------------------------------------------------------------
local function has_home_cache(book_type)
    if book_type == "opds" then return kbpages._gopds_home_cache ~= nil end
    if book_type == "webdav" then return kbpages._webdav_home_cache ~= nil end
    return kbpages._home_cache ~= nil
end

function kbpages.openBookshelf(plugin)
    if exiting then return end
    local book_type = kbsettings.getBookSourceType()

    local function openConfiguredHome()
        if book_type == "opds" then
            showGenericHome(plugin)
        elseif book_type == "webdav" then
            showWebdavHome(plugin)
        else
            kbpages.showHome(plugin)
        end
    end

    if not kbsettings.isConfigured() then
        -- OBS-01 / OPT-01：全新首开（三种书源均未完成配置）直接用对应书源表单作为首层弹窗，
        -- 标题即下一步指引；保存成功后进入书架。已有任一有效书源配置（如切换书源后未填完）保持原设置入口。
        if not kbsettings.hasAnyConfiguredSource() then
            plugin:showBookSourceFieldsDialog(book_type, nil, {
                title = _("连接书库"),
                first_setup = true,
                on_saved = function()
                    kbpages.openBookshelf(plugin)
                end,
                on_cancel = function()
                    plugin:showSettingsDialog()
                end,
            })
            return
        end
        local msg = T(_("请先在 设置 → 编辑连接 → 书源与进度源 完成「%1」连接"), kbsettings.getBookSourceLabel())
        UIManager:show(InfoMessage:new{ text = msg, timeout = 3 })
        plugin:showSettingsDialog(function()
            -- 设置页「关闭」也会回调 on_saved：只有当前书源已配置完整才重开书架，
            -- 否则未填完就关闭会再次弹设置页形成死循环（与 openBookshelf 自身的「已配置」判断同一条件）
            if kbsettings.isConfigured() then
                kbpages.openBookshelf(plugin)
            end
        end)
        return
    end

    -- 离线优先：无网络时不等待、不弹联网确认框，立即进入本机已下载书籍兜底视图；
    -- 后台非阻塞探测，恢复在线后自动切到在线书架。
    if not kboffline.checkConnectivity() then
        kboffline.markOffline("open bookshelf offline")
        kbpages.showLocalFallback(plugin)
        scheduleBackgroundProbe(plugin)
        return
    end
    kboffline.markOnline()
    if not plugin_page_visible() and not has_home_cache(book_type) then
        show_loading_page(plugin)
    end
    openConfiguredHome()
end

------------------------------------------------------------------------
-- 排序 / 视图 / 排序弹窗 公共工具
------------------------------------------------------------------------
local HOME_SORTS = {
    { value = "default",          label = _("智能排序") },
    { value = "read_desc",        label = _("最近阅读") },
    { value = "added_desc",       label = _("最近添加") },
    { value = "updated_desc",     label = _("最近更新") },
    { value = "downloaded_first", label = _("已下载优先") },
    { value = "progress_desc",    label = _("阅读进度优先") },
    { value = "title_asc",        label = _("书名 A → Z") },
    { value = "title_desc",       label = _("书名 Z → A") },
}
local LIBRARY_SORTS = {
    { value = "default",          label = _("智能排序") },
    { value = "read_desc",        label = _("最近阅读") },
    { value = "added_desc",       label = _("最近添加") },
    { value = "updated_desc",     label = _("最近更新") },
    { value = "downloaded_first", label = _("已下载优先") },
    { value = "progress_desc",    label = _("阅读进度优先") },
    { value = "title_asc",        label = _("书名 A → Z") },
    { value = "title_desc",       label = _("书名 Z → A") },
    { value = "original",         label = _("原始顺序") },
}
local SERIES_SORTS = {
    { value = "default",          label = _("智能排序") },
    { value = "read_desc",        label = _("最近阅读") },
    { value = "downloaded_first", label = _("已下载优先") },
    { value = "progress_desc",    label = _("阅读进度优先") },
    { value = "title_asc",        label = _("书名 A → Z") },
    { value = "title_desc",       label = _("书名 Z → A") },
    { value = "original",         label = _("原始顺序") },
}
kbpages._SORTS = { home = HOME_SORTS, library = LIBRARY_SORTS, series = SERIES_SORTS }

-- 智能排序 / 阅读进度所需的本地状态与阅读进度读取（只读 DocSettings，不修改书）
-- 与 kbcloud.lua 口径一致：无时区按本地时区解析；结尾 Z / ±HH:MM / ±HHMM 按对应 UTC 偏移换算。
local function parse_iso_time(s)
    if type(s) ~= "string" then return 0 end
    local y, mo, d, h, mi, sec, rest = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt ](%d%d):(%d%d):(%d%d)(.*)$")
    if not y then return 0 end
    y, mo, d, h, mi, sec = tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(sec)
    if not y or y <= 1 or not mo or not d or mo < 1 or mo > 12 or d < 1 or d > 31 then return 0 end
    rest = (rest or ""):gsub("%s+$", "")
    if rest ~= "" and rest:sub(1, 1) == "." then
        local after_frac = rest:match("^%.%d+(.*)$")
        if not after_frac then return 0 end
        rest = after_frac
    end
    local offset = nil
    if rest == "Z" or rest == "z" then
        offset = 0
    elseif rest ~= "" then
        local sign, tz_h, tz_m = rest:match("^([+%-])(%d%d):?(%d%d)$")
        if sign then
            tz_h, tz_m = tonumber(tz_h), tonumber(tz_m)
            if tz_h and tz_m and tz_h <= 23 and tz_m <= 59 then
                offset = (sign == "+" and 1 or -1) * (tz_h * 3600 + tz_m * 60)
            end
        end
    end
    local wall = os.time{ year = y, month = mo, day = d, hour = h or 0, min = mi or 0, sec = sec or 0, isdst = false }
    if not wall then return 0 end
    wall = tonumber(wall) or 0
    if offset == nil then return wall end
    local utc_as_local = os.time(os.date("!*t", wall))
    if utc_as_local then
        wall = wall - (utc_as_local - wall)
    end
    return wall - offset
end
kbpages.parseIsoTime = parse_iso_time

function kbpages.progressLabel(ratio)
    if not ratio or ratio < 0.005 then return nil end
    if ratio >= 0.995 then return _("已读完") end
    return T(_("已读 %1%"), math.floor(ratio * 100 + 0.5))
end

-- 读取本地书籍的 KOReader 阅读进度（sidecar metadata 的 percent_finished / summary.status）
-- 返回 ratio（0..1 或 nil）, read_at（sidecar 文件修改时间）
function kbpages.localBookProgress(path)
    if not path or path == "" then return nil, 0 end
    local ok_ds, DocSettings = pcall(require, "docsettings")
    if not ok_ds or not DocSettings then return nil, 0 end
    local read_at = 0
    local ratio
    local ok, ds = pcall(DocSettings.open, DocSettings, path)
    if not ok or not ds then return nil, 0 end
    local src = ds.source_candidate or ds.sidecar_file
    if src then
        local attr = lfs.attributes(src)
        if attr and attr.modification then read_at = attr.modification end
    end
    local okr, r = pcall(function() return tonumber(ds:readSetting("percent_finished")) end)
    if okr and r then ratio = r end
    local oks, summary = pcall(function() return ds:readSetting("summary") end)
    if oks and type(summary) == "table" and summary.status == "complete" then
        ratio = math.max(ratio or 0, 1)
    end
    if ratio then
        if ratio < 0 then ratio = 0 end
        if ratio > 1 then ratio = 1 end
        if ratio < 0.005 then ratio = nil end
    end
    return ratio, read_at
end

local function normalize_chapter_label(raw)
    if type(raw) ~= "string" then return nil end
    raw = raw:gsub("^%s+", ""):gsub("%s+$", "")
    if raw == "" then return nil end
    if raw:match("^%d+$") then
        return T(_("第 %1 话"), tostring(tonumber(raw)))
    end
    return raw
end

-- 扫描某个系列目录：有效本地书数量 / 大小 / 下载时间 / 最近阅读时间 / 最大阅读进度
function kbpages.localSeriesStats(title, series_key, opts)
    if type(series_key) == "table" then
        opts = series_key
        series_key = opts.series_key
    end
    local st = { count = 0, bytes = 0, downloaded_at = 0, read_at = 0, progress = nil }
    local dirs = resolve_readable_series_dirs(title or "", series_key, opts)
    if #dirs == 0 then return st end
    local seen_names = {}
    local latest_name, latest_ts = nil, 0
    local best_name, best_ratio = nil, nil
    for _, item in ipairs(dirs) do
        local ok, iter, state = pcall(lfs.dir, item.dir)
        if ok then
            for name in iter, state do
                if is_readable_book_name(name) and not seen_names[name] then
                    local full = item.dir .. "/" .. name
                    local attr = lfs.attributes(full)
                    if attr and attr.mode == "file" and kbpages.isValidLocalFile(full) then
                        seen_names[name] = true
                        st.count = st.count + 1
                        st.bytes = st.bytes + (attr.size or 0)
                        if (attr.modification or 0) > st.downloaded_at then st.downloaded_at = attr.modification or 0 end
                        local ratio, read_at = kbpages.localBookProgress(full)
                        if ratio and (not st.progress or ratio > st.progress) then st.progress = ratio end
                        if ratio and (not best_ratio or ratio > best_ratio or (ratio == best_ratio and (read_at or 0) > (latest_ts or 0))) then
                            best_ratio = ratio
                            best_name = name
                        end
                        if (read_at or 0) > st.read_at then st.read_at = read_at end
                        if (read_at or 0) > latest_ts and (ratio or (read_at or 0) > 0) then
                            latest_ts = read_at or 0
                            latest_name = name
                        end
                    end
                end
            end
        end
    end
    -- 卷册列表里没有单独记录“当前卷”时，用最近阅读的本机文件（无阅读记录则用进度最高者）给出读到第几话
    local chapter_name = latest_name or best_name
    if chapter_name and chapter_name ~= "" then
        local base = chapter_name:gsub("%.[^%.]+$", "")
        if base ~= "" then
            local label = chapter_display_title(title, base)
            label = normalize_chapter_label(label)
            if label and label ~= tostring(title or "") then
                st.chapter = label
            end
        end
    end
    return st
end

function kbpages.bookLocalStats(path)
    local st = { count = 0, bytes = 0, downloaded_at = 0, read_at = 0, progress = nil }
    if not path or not kbpages.isValidLocalFile(path) then return st end
    local attr = lfs.attributes(path)
    if not attr then return st end
    st.count = 1
    st.bytes = attr.size or 0
    st.downloaded_at = attr.modification or 0
    st.progress, st.read_at = kbpages.localBookProgress(path)
    return st
end

local function remote_series_ratio(e)
    local pages = tonumber(e and e.pages)
    local read = tonumber(e and e.pages_read)
    if pages and pages > 0 and read and read > 0 then
        return math.min(1, read / pages)
    end
    return nil
end

local function current_reading_chapter_for(e, opts)
    if not e then return nil end
    local candidates = {}
    if reading_session then candidates[#candidates + 1] = reading_session end
    local ok_saved, saved = pcall(kbsettings.getReadingSession)
    if ok_saved and type(saved) == "table" and saved ~= reading_session then
        candidates[#candidates + 1] = saved
    end
    local skey = kbpages.seriesKeyFor(e, opts)
    local eid = extract_series_id(e)
    for _idx, sess in ipairs(candidates) do
        if type(sess) == "table" then
            local sess_key = kbpages.normalizeSeriesKey(sess.series_key)
            local match = false
            if skey and sess_key and skey == sess_key then
                match = true
            elseif eid and sess.series_id and tostring(eid) == tostring(sess.series_id) then
                match = true
            elseif (not skey or not sess_key) and e.text and sess.series_title
                    and tostring(e.text) == tostring(sess.series_title) then
                match = true
            end
            if match then
                local raw = sess.label
                if type(raw) ~= "string" or raw == "" then
                    raw = sess.book and (sess.book.text or sess.book.title) or nil
                end
                if type(raw) == "string" and raw ~= "" then
                    raw = chapter_display_title(sess.series_title, raw)
                    raw = tostring(raw):gsub("^%s+", ""):gsub("%s+$", "")
                else
                    raw = nil
                end
                if (not raw or raw == "") and tonumber(sess.index) then
                    raw = T(_("第 %1 话"), tostring(tonumber(sess.index)))
                end
                raw = normalize_chapter_label(raw)
                if raw then return raw end
            end
        end
    end
    return nil
end

-- 给系列条目补充排序/进度展示所需的派生字段（同时刷新 local_count）
function kbpages.decorateSeriesEntry(e, opts)
    if not e or e.kind ~= "series" then return e end
    local st = kbpages.localSeriesStats(e.text, kbpages.seriesKeyFor(e), opts)
    e.local_count = st.count
    e.local_bytes = st.bytes
    e._downloaded = st.count > 0
    e._downloaded_at = st.downloaded_at or 0
    local p = remote_series_ratio(e)
    if st.progress and (not p or st.progress > p) then p = st.progress end
    e._read_ratio = (p and p >= 0.005) and p or nil
    if e._read_ratio then
        e._read_chapter = current_reading_chapter_for(e, opts) or st.chapter
    else
        e._read_chapter = nil
    end
    e._progress = p or 0
    e._read_ts = math.max(parse_iso_time(e.latest_read), st.read_at or 0)
    e._added_ts = parse_iso_time(e.created)
    if e._added_ts == 0 then e._added_ts = parse_iso_time(e.last_added or e.updated) end
    e._updated_ts = parse_iso_time(e.last_added or e.updated)
    if e._updated_ts == 0 then e._updated_ts = e._added_ts end
    e._has_read = (e._read_ratio ~= nil) or (e._read_ts > 0)
    e._sort_title = tostring(e.text or ""):lower()
    return e
end

function kbpages.decorateBookEntry(e)
    if not e or e.kind ~= "book" then return e end
    local st = kbpages.bookLocalStats(e.local_path)
    e.local_count = st.count
    e._downloaded = st.count > 0
    e._downloaded_at = st.downloaded_at or 0
    local p = st.progress
    local b = e.book or {}
    if b.progress == "done" then
        p = math.max(p or 0, 1)
    end
    e._read_ratio = (p and p >= 0.005) and p or nil
    e._progress = p or 0
    e._has_read = (e._read_ratio ~= nil) or (st.read_at or 0) > 0
        or b.is_continue or b.progress == "reading" or b.progress == "done"
    if not p and (b.is_continue or b.progress == "reading") then e._progress = 0.001 end
    e._read_ts = st.read_at or 0
    e._sort_title = tostring(e.text or ""):lower()
    return e
end

-- 供网格/列表刷新时按需读取最新进度：返回 ratio, 当前读到的话/卷标题（无会话或本地记录时为 nil）
function kbpages.seriesReadInfo(e, opts)
    if not e then return nil, nil end
    local p = remote_series_ratio(e)
    local st = kbpages.localSeriesStats(e.text, kbpages.seriesKeyFor(e), opts)
    if st.progress and (not p or st.progress > p) then p = st.progress end
    local ratio = (p and p >= 0.005) and p or nil
    if not ratio then return nil, nil end
    local chapter = current_reading_chapter_for(e, opts) or st.chapter
    return ratio, chapter
end

function kbpages.seriesReadRatio(e, opts)
    local ratio = kbpages.seriesReadInfo(e, opts)
    return ratio
end

function kbpages.seriesReadChapter(e, opts)
    local _ratio, chapter = kbpages.seriesReadInfo(e, opts)
    return chapter
end

function kbpages.bookReadRatio(e)
    if not e then return nil end
    local p = kbpages.bookLocalStats(e.local_path).progress
    if e.book and e.book.progress == "done" then p = math.max(p or 0, 1) end
    return (p and p >= 0.005) and p or nil
end

local function cmp_num(a, b, desc)
    a, b = a or 0, b or 0
    if a == b then return 0 end
    if desc then return a > b and -1 or 1 end
    return a < b and -1 or 1
end

local function cmp_str(a, b, desc)
    a, b = a or "", b or ""
    if a == b then return 0 end
    if desc then return a > b and -1 or 1 end
    return a < b and -1 or 1
end

local function smart_tier(e)
    if e._downloaded and e._has_read then return 0 end
    if e._downloaded then return 1 end
    if e._has_read then return 2 end
    return 3
end

local function compare_entries(a, b, mode)
    if mode == "original" then return 0 end
    if mode == "title_asc" then return cmp_str(a._sort_title, b._sort_title, false) end
    if mode == "title_desc" then return cmp_str(a._sort_title, b._sort_title, true) end
    if mode == "added_desc" then
        local r = cmp_num(a._added_ts, b._added_ts, true)
        if r ~= 0 then return r end
        return cmp_num(a._updated_ts, b._updated_ts, true)
    end
    if mode == "updated_desc" then
        local r = cmp_num(a._updated_ts, b._updated_ts, true)
        if r ~= 0 then return r end
        return cmp_num(a._added_ts, b._added_ts, true)
    end
    if mode == "downloaded_first" then
        if a._downloaded ~= b._downloaded then
            return a._downloaded and -1 or 1
        end
        return cmp_str(a._sort_title, b._sort_title, false)
    end
    if mode == "progress_desc" then
        local r = cmp_num(a._progress, b._progress, true)
        if r ~= 0 then return r end
        return cmp_num(a._read_ts, b._read_ts, true)
    end
    if mode == "read_desc" then
        local r = cmp_num(a._read_ts, b._read_ts, true)
        if r ~= 0 then return r end
        if a._has_read ~= b._has_read then return a._has_read and -1 or 1 end
        return cmp_num(a._progress, b._progress, true)
    end
    -- 默认：智能排序（已下载 + 最近阅读优先，其次按对应时间/书名）
    -- 系列页「在读/下一话」卷册显式置顶（不依赖下载状态），与排序弹窗说明一致，进入系列页首屏即可见
    local ca = a.book and a.book.is_continue
    local cb = b.book and b.book.is_continue
    if ca ~= cb then return ca and -1 or 1 end
    local ta, tb = smart_tier(a), smart_tier(b)
    if ta ~= tb then return ta < tb and -1 or 1 end
    local r
    if ta == 0 then
        r = cmp_num(a._read_ts, b._read_ts, true); if r ~= 0 then return r end
        r = cmp_num(a._progress, b._progress, true); if r ~= 0 then return r end
        return cmp_num(a._downloaded_at, b._downloaded_at, true)
    elseif ta == 1 then
        r = cmp_num(a._downloaded_at, b._downloaded_at, true); if r ~= 0 then return r end
        return cmp_num(a._progress, b._progress, true)
    elseif ta == 2 then
        r = cmp_num(a._read_ts, b._read_ts, true); if r ~= 0 then return r end
        r = cmp_num(a._progress, b._progress, true); if r ~= 0 then return r end
        return cmp_num(a._added_ts, b._added_ts, true)
    else
        r = cmp_num(a._added_ts, b._added_ts, true); if r ~= 0 then return r end
        return cmp_num(a._updated_ts, b._updated_ts, true)
    end
end

-- 稳定排序已 decorate 的条目；保持同键时原有顺序
function kbpages.sortDecorated(list, mode)
    local keyed = {}
    for i, it in ipairs(list or {}) do
        keyed[i] = { it = it, idx = it._orig_idx or i }
    end
    table.sort(keyed, function(a, b)
        local r = compare_entries(a.it, b.it, mode or "default")
        if r ~= 0 then return r < 0 end
        return a.idx < b.idx
    end)
    local out = {}
    for i, k in ipairs(keyed) do out[i] = k.it end
    return out
end

-- 统一入口：先 decorate 再排序；kind 为 "series" 或 "book"
function kbpages.sortEntries(list, mode, kind, opts)
    local out = {}
    if kind ~= "book" and not (opts and opts.ambiguous_titles) then
        local ambig = compute_ambiguous_titles(list)
        opts = { ambiguous_titles = ambig, known_entries = list }
    end
    for i, it in ipairs(list or {}) do
        it._orig_idx = i
        if kind == "book" or it.kind == "book" then
            kbpages.decorateBookEntry(it)
        else
            kbpages.decorateSeriesEntry(it, opts)
        end
        out[i] = it
    end
    return kbpages.sortDecorated(out, mode)
end

local function find_sort_option(options, value)
    for _, opt in ipairs(options) do
        if opt.value == value then return opt end
    end
    return options[1]
end

function kbpages.sort_label(options, value)
    return find_sort_option(options, value).label
end

function kbpages.view_label()
    -- 文案显示当前视图（网格 / 列表），工具栏图标与之对应
    return kbsettings.getViewMode() == "list" and _("列表") or _("网格")
end

function kbpages.showSortDialog(title, options, current, on_select, note)
    local dialog
    local buttons = {}
    for _, opt in ipairs(options) do
        local text = opt.label
        if opt.value == current then text = "✓ " .. text end
        table.insert(buttons, { {
            text = text,
            callback = function()
                UIManager:close(dialog)
                on_select(opt.value)
            end,
        } })
    end
    table.insert(buttons, { {
        text = _("取消"),
        callback = function() UIManager:close(dialog) end,
    } })
    dialog = ButtonDialog:new{
        title = note and ((title or _("排序方式")) .. "\n" .. note) or (title or _("排序方式")),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

-- 按标题排序（中英文统一用 UTF-8 字节序比较，稳定且与服务端标题排序方向一致）
function kbpages.sortByTitle(list, desc)
    local keyed = {}
    for i, it in ipairs(list) do
        local key = tostring(it.text or ""):gsub("^%s+", ""):lower()
        keyed[i] = { it = it, key = key, idx = i }
    end
    table.sort(keyed, function(a, b)
        if a.key == b.key then
            if a.idx == b.idx then return false end
            return a.idx < b.idx
        end
        if desc then return a.key > b.key end
        return a.key < b.key
    end)
    local out = {}
    for i, k in ipairs(keyed) do out[i] = k.it end
    return out
end

-- 拉取「最近添加」全部（最多 max_items 条）：优先 REST，失败/关闭时回退 OPDS 分页
local function fetch_recently_added(max_items)
    max_items = max_items or 120
    local items, total, source = {}, nil, "OPDS"
    if kbapi.ready() then
        local page, per, ok_all = 1, 100, true
        while #items < max_items do
            local list, t = kbapi.recently_added(page, per)
            if not list then ok_all = false break end
            total = t or total
            for _, it in ipairs(list) do items[#items + 1] = it end
            if not t or #items >= t or #list == 0 then break end
            page = page + 1
        end
        if ok_all and #items > 0 then
            source = "Kavita API"
            if #items > max_items then
                for i = #items, max_items + 1, -1 do items[i] = nil end
            end
            return items, total or #items, source
        end
        items = {}
    end
    -- OPDS 分页
    local page = 1
    while #items < max_items and page <= 6 do
        local feed = kbopds.fetchFeed(kbopds.recently_added_url(page))
        if not feed then break end
        local list, meta = kbopds.parse_feed(feed, "series")
        if not list or #list == 0 then break end
        for _, it in ipairs(list) do
            if it.href then items[#items + 1] = it end
        end
        total = meta and meta.total or total
        if total and #items >= total then break end
        if meta and #list < (meta.perpage or 20) then break end
        page = page + 1
    end
    if #items > max_items then
        for i = #items, max_items + 1, -1 do items[i] = nil end
    end
    return items, total or #items, source
end

-- 拉取「最近阅读」（on-deck）：优先 REST，失败回退 OPDS
local function fetch_on_deck(limit)
    limit = limit or 20
    if kbapi.ready() then
        local list = kbapi.on_deck(limit)
        if list then return list, #list, "Kavita API" end
    end
    local feed = kbopds.fetchFeed(kbopds.ondeck_url(1))
    local list = feed and kbopds.parse_feed(feed, "series") or {}
    local out = {}
    for _, it in ipairs(list) do
        if it.href then out[#out + 1] = it end
    end
    return out, #out, "OPDS"
end

local function build_home_items(base, sort_mode)
    local items = {}
    local on = {}
    for i, it in ipairs(base.on_deck or {}) do on[i] = it end
    local recent = {}
    for i, it in ipairs(base.recent or {}) do recent[i] = it end
    -- 默认智能排序：已下载 + 最近阅读优先（在两个分区内分别按最新本地/REST 状态重排）
    on = kbpages.sortEntries(on, sort_mode, "series")
    recent = kbpages.sortEntries(recent, sort_mode, "series")
    if #on > 0 then
        items[#items + 1] = { kind = "header", text = T(_("最近阅读 · %1 本"), #on) }
        for _, it in ipairs(on) do items[#items + 1] = it end
    end
    if #recent > 0 then
        items[#items + 1] = { kind = "header", text = T(_("最近添加 · %1 本"), #recent) }
        for _, it in ipairs(recent) do items[#items + 1] = it end
    end
    return items, #on, #recent
end

------------------------------------------------------------------------
-- 通用 OPDS 书源（FR-18 / 阶段 2）
-- 只从配置的 OPDS 根 URL 出发，按 feed 的 link/rel 浏览；不调用任何 Kavita REST/路径
------------------------------------------------------------------------
local function gtrim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function generic_entry_key(e)
    if type(e) ~= "table" then return nil end
    return e.key or e.id or e.href or e.download_url or e.text or e.title
end

local function is_recent_nav_entry(e)
    if type(e) ~= "table" then return false end
    local h = tostring(e.href or e.url or ""):lower()
    local t = tostring(e.text or e.title or ""):lower()
    if h:find("/recent", 1, true) or h:find("recent", 1, true) then return true end
    if h:find("最近", 1, true) then return true end
    if t:find("recent", 1, true) or t:find("最近", 1, true) then return true end
    return false
end

local function resolve_generic_search_template(feed, store_root)
    if not (feed and feed.search and feed.search.href) then return nil end
    kbpages._gopds_search_cache = kbpages._gopds_search_cache or {}
    local root_url = kbgopds.getRootUrl() or ""
    local key = root_url .. "|" .. feed.search.href
    local cached = kbpages._gopds_search_cache[key]
    if cached == nil then
        local ok, tmpl = pcall(kbgopds.fetchSearchTemplate, feed)
        -- 仅缓存成功结果，不负缓存失败以免临时网络波动永久禁用搜索
        if ok and type(tmpl) == "string" and tmpl ~= "" then
            cached = tmpl
            kbpages._gopds_search_cache[key] = tmpl
        end
    end
    local tmpl = cached or nil
    if store_root and root_url ~= "" then
        kbpages._gopds_root_search_url = root_url
        kbpages._gopds_root_search_template = tmpl or nil
    end
    return tmpl
end

local function open_generic_search_dialog(plugin, template)
    if not template then return end
    local dlg
    -- 与 Kavita 搜索共用内存记忆的最近一次关键词（不落盘、不写日志）
    local prefill = kbpages._last_search_query or ""
    dlg = MultiInputDialog:new{
        title = _("搜索 OPDS 目录"),
        fields = {
            {
                description = _("关键词"),
                text = prefill,
            },
        },
        buttons = {
            {
                {
                    text = _("取消"),
                    id = "close",
                    callback = function() UIManager:close(dlg) end,
                },
                {
                    text = _("搜索"),
                    callback = function()
                        local fields = dlg:getFields()
                        local q = gtrim(fields[1] or "")
                        if q == "" then
                            UIManager:show(InfoMessage:new{ text = _("请输入搜索关键词"), timeout = 2 })
                            return
                        end
                        kbpages._last_search_query = q
                        UIManager:close(dlg)
                        local surl = kbgopds.searchUrl(template, q)
                        if not surl then
                            UIManager:show(InfoMessage:new{ text = _("无法构造搜索地址"), timeout = 3 })
                            return
                        end
                        showGenericFeed(plugin, surl, { title = T(_("搜索：%1"), q) })
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

------------------------------------------------------------------------
-- B-05：Kavita 在线搜索（首页 / 资料库 / 搜索结果页工具栏入口 + 结果页）
-- 接口沿用 Android 端 OpdsClient.search()：GET {base}/api/opds/{key}/series?query=...
-- 结果只在内存中展示（现有系列网格 / 列表 + 已下载角标 / 进度 / 本地计数），不落盘、不写日志。
------------------------------------------------------------------------
kbpages.openKavitaSearchDialog = function(plugin, initial_query, replace_grid)
    local dlg
    -- 仅内存记忆最近一次关键词（不落盘、不写日志），再次打开对话框时预填
    local prefill = initial_query or kbpages._last_search_query or ""
    dlg = MultiInputDialog:new{
        title = _("搜索 Kavita 系列"),
        fields = {
            {
                description = _("系列名关键词"),
                text = prefill,
                hint = _("输入系列名关键词"),
            },
        },
        buttons = {
            {
                {
                    text = _("取消"),
                    id = "close",
                    callback = function() UIManager:close(dlg) end,
                },
                {
                    text = _("搜索"),
                    callback = function()
                        local fields = dlg:getFields()
                        local q = gtrim((fields and fields[1]) or "")
                        if q == "" then
                            UIManager:show(InfoMessage:new{ text = _("请输入搜索关键词"), timeout = 2 })
                            return
                        end
                        kbpages._last_search_query = q
                        UIManager:close(dlg)
                        kbpages.searchKavita(plugin, q, replace_grid)
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
    if dlg.onShowKeyboard then dlg:onShowKeyboard() end
end

-- 发起 Kavita 搜索：离线拦截 → 加载提示 → kbopds.search_series（同源守卫 / 响应校验 / 日志脱敏）
-- 成功且非空 → 打开结果页（replace_grid 非空时替换栈顶避免无限叠栈）；空结果 / 失败 → 轻提示或错误提示
function kbpages.searchKavita(plugin, query, replace_grid)
    local q = gtrim(query or "")
    if q == "" then
        UIManager:show(InfoMessage:new{ text = _("请输入搜索关键词"), timeout = 2 })
        return
    end
    if exiting then return end
    if not guardOnlineAction("search") then return end
    run_connected(function()
        local busy = show_busy(T(_("正在搜索「%1」…"), q))
        local items, err = kbopds.search_series(q)
        close_busy(busy)
        if not items then
            show_error(err, _("搜索失败"))
            return
        end
        if #items == 0 then
            UIManager:show(InfoMessage:new{ text = T(_("没有匹配「%1」的系列"), q), timeout = 3 })
            return
        end
        if replace_grid and not replace_grid._closing then
            forget(replace_grid)
            UIManager:close(replace_grid)
        end
        kbpages.showKavitaSearchResults(plugin, q, items)
    end)
end

function kbpages.showKavitaSearchResults(plugin, query, items, opts)
    if exiting then return end
    opts = opts or {}
    local q = gtrim(query or "")
    items = items or {}
    local grid
    local subtitle = T(_("共 %1 个系列"), #items)
    if opts.source then subtitle = subtitle .. " · " .. opts.source end
    local function reopen_results()
        local lf = grid and grid.local_filter or nil
        local sr = grid and grid_scroll_ratio(grid) or nil
        if grid and not grid._closing then
            forget(grid)
            UIManager:close(grid)
        end
        kbpages.showKavitaSearchResults(plugin, q, items, {
            source = opts.source,
            local_filter = lf,
            initial_scroll = sr,
        })
    end
    grid = KbGrid:new{
        title = T(_("搜索：%1"), q),
        subtitle = subtitle,
        item_table = items,
        view_mode = kbsettings.getViewMode(),
        search_text = _("搜索"),
        search_cb = function()
            if guardOnlineAction("search") then
                kbpages.openKavitaSearchDialog(plugin, q, grid)
            end
        end,
        enable_local_filter = true,
        view_text = kbpages.view_label(),
        view_cb = function()
            kbsettings.setViewMode(kbsettings.getViewMode() == "list" and "grid" or "list")
            reopen_results()
        end,
        title_bar_left_icon = "appbar.menu",
        title_bar_right_icon = "back.top",
        left_button_cb = function(g) kbpages.openSourceMenu(plugin, g) end,
        pull_down_menu_cb = pull_down_menu_cb_for(plugin),
        close_cb = function(g) forget(g) end,
        meta_text_cb = function(e)
            if e.author and e.author ~= "" then return e.author end
            if e.pages and e.source ~= "rest" then return T(_("%1 页"), tostring(e.pages)) end
            return ""
        end,
        local_count_cb = function(entry)
            return kbpages.localCount(entry.text, kbpages.seriesKeyFor(entry), {
                get_items = function() return grid and grid.items end,
            })
        end,
        read_progress_cb = function(entry)
            return kbpages.seriesReadInfo(entry, {
                get_items = function() return grid and grid.items end,
            })
        end,
        is_selectable_cb = function(entry) return entry and entry.kind == "series" end,
        download_candidate_cb = function(entry) return entry and entry.kind == "series" end,
        download_local_cb = function(g, entries) kbpages.confirmDownloadSeries(g, entries) end,
        delete_local_cb = function(g, entries)
            kbpages.confirmDeleteLocal(g, entries, {
                get_items = function() return g and g.items end,
            })
        end,
        item_select_cb = function(g, item, cell)
            kbpages.openSeries(plugin, item, {
                grid = g,
                cell = cell,
                entry = item,
                get_items = function() return g and g.items end,
            })
        end,
        item_hold_cb = function(g, item)
            kbpages.showSeriesSummary(item, function()
                if g and not g._closing then g:selectEntry(item) end
            end)
        end,
    }
    kbpages._dev_last_grid = grid
    remember(grid)
    push_view({ kind = "kavita_search", widget = grid, query = q, items = items, source = opts.source, refresh_cb = reopen_results })
    UIManager:show(grid)
    apply_initial_view_state(grid, opts)
    if opts.on_shown then pcall(opts.on_shown, grid) end
    return grid
end

-- 本机阅读记录（通用 OPDS 下无 on-deck，用本机下载目录里读过的书兜底「最近阅读」）
local function scan_local_reading_records(limit)
    local list = {}
    local root = kbsettings.getDownloadDir()
    if lfs.attributes(root, "mode") ~= "directory" then return list end
    local function consider(path)
        if not kbpages.isValidLocalFile(path) then return end
        local ratio, read_at = kbpages.localBookProgress(path)
        if (read_at or 0) <= 0 and not ratio then return end
        local name = path:match("([^/]+)$") or path
        local base = name:gsub("%.[^%.]+$", "")
        local ext = (name:match("%.([^%.]+)$") or "epub"):lower()
        list[#list + 1] = {
            kind = "local_read",
            text = base,
            local_path = path,
            format = ext,
            meta_text = _("本机阅读"),
            no_cover = true,
            _read_ts = read_at or 0,
        }
    end
    local function scan_dir(dir, depth)
        local ok, iter, state = pcall(lfs.dir, dir)
        if not ok then return end
        local names = {}
        for name in iter, state do
            if name ~= "." and name ~= ".." then names[#names + 1] = name end
        end
        for _, name in ipairs(names) do
            if name:sub(1, 1) ~= "." and not name:match("%.part$") and not name:match("%.tmp$")
                and not name:match("%.bak$") and not name:match("%.sdr$") then
                local full = dir .. "/" .. name
                local attr = lfs.attributes(full)
                if attr and attr.mode == "file" then
                    consider(full)
                elseif attr and attr.mode == "directory" and depth < 4 then
                    scan_dir(full, depth + 1)
                end
            end
        end
    end
    scan_dir(root, 0)
    table.sort(list, function(a, b)
        if a._read_ts ~= b._read_ts then return a._read_ts > b._read_ts end
        return tostring(a.text) < tostring(b.text)
    end)
    local out = {}
    for i = 1, math.min(limit or 12, #list) do out[i] = list[i] end
    return out
end

local function generic_sort_by_group_position(group)
    for i, e in ipairs(group) do e._gopds_orig = i end
    table.sort(group, function(a, b)
        local pa, pb = a.group_position, b.group_position
        if pa and pb and pa ~= pb then return pa < pb end
        if pa and not pb then return true end
        if not pa and pb then return false end
        return (a._gopds_orig or 0) < (b._gopds_orig or 0)
    end)
end

-- 根据当前已加载条目构造系列/卷序上下文（belongs-to-collection + group-position）
local function build_generic_chapter_context(grid, feed, book, feed_url, nav_item)
    local entries = {}
    if grid and grid.items then
        for _, item in ipairs(grid.items) do
            if item and item.kind == "book" and item.generic_opds then
                if item == book or (item._gopds_feed_url or "") == (book._gopds_feed_url or feed_url or "") then
                    entries[#entries + 1] = item
                end
            end
        end
    end
    local found = false
    for _, e in ipairs(entries) do if e == book then found = true break end end
    if not found then entries[#entries + 1] = book end

    local collection = book.collection
    local group = {}
    if collection and collection ~= "" then
        for _, e in ipairs(entries) do
            if e.collection == collection then group[#group + 1] = e end
        end
    end
    if #group == 0 then group = { book } end
    generic_sort_by_group_position(group)
    local idx = 1
    for i, e in ipairs(group) do
        if e == book then idx = i break end
    end
    local series_title = (collection and collection ~= "") and collection
        or (book.title or book.text or _("OPDS"))
    local skey = kbgopds.seriesKeyForEntry and kbgopds.seriesKeyForEntry(book, {
        feed = feed,
        feed_url = feed_url or (feed and feed.url),
        nav_item = nav_item,
        root_url = kbgopds.getRootUrl and kbgopds.getRootUrl(),
    }) or kbpages.seriesKeyFor(book, { generic_opds = true })
    skey = kbpages.normalizeSeriesKey(skey)
    return {
        series_title = series_title,
        series_item = {
            id = collection or book.id or series_title,
            series_key = skey,
            text = series_title,
            generic_opds = true,
        },
        series_id = nil,
        series_key = skey,
        books = group,
        index = idx,
        book = book,
        label = book.title or book.text or "",
        generic_opds = true,
        feed_url = feed_url or (feed and feed.url),
        feed_title = feed and feed.title or nil,
    }
end

local function show_generic_book_summary(book)
    local lines = {}
    lines[#lines + 1] = _("作者：") .. (book.author or kbgopds.UNKNOWN_AUTHOR)
    if book.collection and book.collection ~= "" then
        local s = _("系列：") .. book.collection
        if book.group_position then
            s = s .. T(_("（第 %1 卷）"), tostring(book.group_position))
        end
        lines[#lines + 1] = s
    end
    local labels = {}
    for fmt_i, fmt in ipairs(book.formats or {}) do
        local label = fmt.label or fmt.ext or "?"
        if not fmt.supported then label = label .. _("（不支持）") end
        labels[#labels + 1] = label
    end
    if #labels > 0 then
        lines[#lines + 1] = _("可用格式：") .. table.concat(labels, " / ")
    end
    if book.summary and book.summary ~= "" then
        lines[#lines + 1] = ""
        lines[#lines + 1] = book.summary
    end
    UIManager:show(TextViewer:new{
        title = book.title or book.text or _("书籍信息"),
        text = table.concat(lines, "\n"),
    })
end

local function show_generic_book_dialog(plugin, grid, book, feed_url, feed, nav_item)
    local formats = book.formats or {}
    if #formats == 0 then
        UIManager:show(InfoMessage:new{ text = _("这本书没有可下载的格式"), timeout = 3 })
        return
    end
    local supported_count = 0
    for _, fmt in ipairs(formats) do
        if fmt.supported then supported_count = supported_count + 1 end
    end
    if supported_count == 0 then
        UIManager:show(InfoMessage:new{
            text = _("没有插件支持的格式（支持 EPUB / PDF / CBZ）"),
            timeout = 4,
        })
        return
    end
    local function choose(fmt)
        if not fmt or not fmt.supported then
            UIManager:show(InfoMessage:new{
                text = T(_("不支持的格式：%1"), (fmt and (fmt.label or fmt.type)) or "?"),
                timeout = 3,
            })
            return
        end
        book.format = fmt.ext:upper()
        book.ext = fmt.ext
        book.mime = fmt.type or ""
        book.download_url = fmt.href
        book.filename = (book.title or book.text or "book") .. "." .. fmt.ext
        local ctx = build_generic_chapter_context(grid, feed, book, feed_url, nav_item)
        kbpages.downloadAndOpen(plugin, ctx.series_title, book, {
            series_key = ctx.series_key,
            chapter_context = ctx,
        })
    end
    if #formats == 1 then
        choose(formats[1])
        return
    end
    local dialog
    local buttons = {}
    for fmt_i, fmt in ipairs(formats) do
        local label = fmt.label or fmt.ext or "?"
        if not fmt.supported then label = label .. _("（不支持）") end
        buttons[#buttons + 1] = {
            {
                text = label,
                callback = function()
                    if not fmt.supported then
                        UIManager:show(InfoMessage:new{
                            text = T(_("不支持的格式：%1"), fmt.label or fmt.type or "?"),
                            timeout = 3,
                        })
                        return
                    end
                    UIManager:close(dialog)
                    choose(fmt)
                end,
            },
        }
    end
    buttons[#buttons + 1] = {
        {
            text = _("取消"),
            callback = function() UIManager:close(dialog) end,
        },
    }
    dialog = ButtonDialog:new{
        title = T(_("选择下载格式：%1"), book.title or book.text or ""),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

local webdav_meta_text

local function prompt_remote_update(on_update, on_open_old)
    local dlg
    dlg = ButtonDialog:new{
        title = _("检测到云端文件有更新"),
        buttons = {
            { {
                text = _("更新并打开"),
                callback = function()
                    UIManager:close(dlg)
                    if on_update then on_update() end
                end,
            } },
            { {
                text = _("打开旧版"),
                callback = function()
                    UIManager:close(dlg)
                    if on_open_old then on_open_old() end
                end,
            } },
            { {
                text = _("取消"),
                callback = function()
                    UIManager:close(dlg)
                end,
            } },
        },
    }
    UIManager:show(dlg)
end

local function notify_hash_changed()
    UIManager:scheduleIn(0.6, function()
        if exiting then return end
        UIManager:show(InfoMessage:new{
            text = _("文件内容已变化，跨端进度将按新版本记录；本地书签与高亮已保留在 .sdr 中。"),
            timeout = 4,
        })
    end)
end

local function refresh_generic_book_update(book, feed, feed_url, nav_item)
    if not (book and book.kind == "book") then return end
    local collection = (type(book.collection) == "string" and book.collection ~= "") and book.collection or nil
    local series_title = collection or book.title or book.text or _("OPDS")
    local skey = kbgopds.seriesKeyForEntry and kbgopds.seriesKeyForEntry(book, {
        feed = feed,
        feed_url = feed_url or (feed and feed.url),
        nav_item = nav_item,
        root_url = kbgopds.getRootUrl and kbgopds.getRootUrl(),
    }) or kbpages.seriesKeyFor(book, { generic_opds = true })
    skey = kbpages.normalizeSeriesKey(skey)
    local has_update = false
    for _, fmt in ipairs(book.formats or {}) do
        if fmt and fmt.supported and fmt.ext then
            local probe = {
                title = book.title,
                text = book.text,
                filename = (book.title or book.text or "book") .. "." .. fmt.ext,
                ext = fmt.ext,
                format = fmt.ext:upper(),
                size = book.size,
                updated = book.updated,
                etag = book.etag,
                mtime = book.mtime,
            }
            local existing = kbpages.resolveExistingBookPath(series_title, probe, skey, { generic_opds = true })
            if existing and kbpages.isValidLocalFile(existing)
                and kbfingerprint.hasRemoteUpdate(existing, probe) then
                has_update = true
                break
            end
        end
    end
    book.has_update = has_update or nil
    local base_meta = book.author or kbgopds.UNKNOWN_AUTHOR
    book.meta_text = has_update and (base_meta .. " · " .. _("有更新")) or base_meta
end

local function generic_download_and_open(plugin, series_title, book, opts)
    opts = opts or {}
    if not book.download_url or book.download_url == "" then
        show_error(_("这本书没有可下载的格式"))
        return
    end
    local skey = nil
    if not (book and book.webdav) then
        skey = opts.series_key
            or (opts.chapter_context and opts.chapter_context.series_key)
            or kbpages.seriesKeyFor(book, opts)
        skey = kbpages.normalizeSeriesKey(skey)
    end
    local dir, path = kbpages.bookPath(series_title, book, skey)
    local existing_path = (not opts.force) and kbpages.resolveExistingBookPath(series_title, book, skey, opts) or nil
    if existing_path and kbpages.isValidLocalFile(existing_path) then
        if not opts.skip_update_prompt and kbfingerprint.hasRemoteUpdate(existing_path, book) then
            prompt_remote_update(
                function()
                    local next_opts = {}
                    for k, v in pairs(opts) do next_opts[k] = v end
                    next_opts.force = true
                    next_opts.skip_update_prompt = true
                    generic_download_and_open(plugin, series_title, book, next_opts)
                end,
                function()
                    kbpages.openLocalFile(plugin, existing_path, opts)
                end
            )
            return
        end
        logger.info("KavitaBooks: generic OPDS already downloaded, open directly", existing_path)
        kbpages.openLocalFile(plugin, existing_path, opts)
        return
    end
    if exiting then return end
    -- 本机可读分支之后、联网下载之前：离线时只给轻提示
    if not guardOnlineAction("download") then return end
    run_connected(function()
        local toast = show_progress_toast(T(_("正在下载：%1"), book.title or book.text or ""), nil)
        local grid = opts.grid
        local cell = opts.book_cell or opts.cell
        if not cell and grid and opts.entry and grid.cell_by_entry then
            cell = grid.cell_by_entry[opts.entry]
        end
        local kbdlg = require("kbdlg")
        local cancel_after = opts.cancel_after
        local started = socket.gettime()
        local last_ui = -1
        local on_poll = function()
            if cancel_after and not toast.cancelled and (socket.gettime() - started) >= cancel_after then
                toast:cancel()
                return false
            end
            if kbdlg.drainInputForCancel(toast) then return false end
        end
        local on_progress = function(written)
            if kbdlg.drainInputForCancel(toast) then return false end
            if cancel_after and not toast.cancelled and (socket.gettime() - started) >= cancel_after then
                toast:cancel()
                return false
            end
            local now = socket.gettime()
            if (last_ui < 0 or now - last_ui >= 0.5) and not toast.cancelled then
                last_ui = now
                toast:setProgress(written, nil)
                if cell then
                    cell:setProgress(nil, kbpages.humanSize(written))
                end
                UIManager:forceRePaint()
            end
            if toast.cancelled then return false end
        end
        local ext = tostring(book.ext or book.format or "epub"):lower():gsub("[^%w]", "")
        if ext == "" then ext = "epub" end
        local fallback_name = book.filename or book.download_name or book.title or book.text or "book"
        local path, filename_or_err, resp_headers = kbdownload.download_book(
            book.download_url, dir, fallback_name, ext, on_progress, on_poll)
        toast:close()
        if cell then cell:clearProgress() end
        if not path then
            local root = kbsettings.getDownloadDir()
            if dir and dir ~= root then pcall(lfs.rmdir, dir) end
            if filename_or_err == "cancelled" or toast.cancelled then
                UIManager:show(InfoMessage:new{ text = _("已取消下载"), timeout = 3 })
                return
            end
            logger.warn("KavitaBooks: generic OPDS download failed")
            show_error(filename_or_err, _("下载失败"))
            return
        end
        -- FR-26 / B-04 docHash 去重：仅限当前系列/目录内，不跨系列目录复用/删除
        local kept, _hash, duplicated = kbdownload.dedupeByHash(path, dir)
        if duplicated then
            logger.info("KavitaBooks: duplicate docHash, reusing existing file", kept)
            path = kept
            filename_or_err = kept:match("([^/]+)$") or filename_or_err
        end
        local filename = filename_or_err
        book.filename = filename
        book.saved_path = path
        book.local_filename = filename
        local _fp_rec, hash_changed = kbfingerprint.record(path, book, resp_headers)
        book.has_update = nil
        if book.webdav then
            book.meta_text = webdav_meta_text(book, false)
        else
            book.meta_text = book.author or kbgopds.UNKNOWN_AUTHOR
        end
        if opts.entry and opts.entry ~= book then
            opts.entry.has_update = nil
            opts.entry.meta_text = book.meta_text
        end
        if grid and grid.refreshLocalStatus then grid:refreshLocalStatus() end
        logger.info("KavitaBooks: generic OPDS downloaded", path)
        if hash_changed then notify_hash_changed() end
        kbpages.openLocalFile(plugin, path, opts)
    end)
end

kbpages.downloadGenericBook = generic_download_and_open

-- 从磁盘恢复的通用 OPDS 会话：按 feed_url 重新拉取目录，定位当前书并恢复卷序
refresh_generic_session_books = function(sess, cb)
    local feed_url = sess and sess.feed_url
    if not feed_url or feed_url == "" then
        cb(false, _("缺少 OPDS 目录地址，无法读取下一话"))
        return
    end
    if not kbgopds.isEnabled() then
        cb(false, _("当前书源不是通用 OPDS"))
        return
    end
    run_connected(function()
        local url = feed_url
        local all_books, seen = {}, {}
        local pages = 0
        while url and pages < 10 do
            local feed, err = kbgopds.fetchFeed(url)
            if not feed then
                if #all_books == 0 then
                    cb(false, err or _("无法读取 OPDS 目录"))
                    return
                end
                break
            end
            pages = pages + 1
            for _, e in ipairs(feed.entries or {}) do
                if e.kind == "book" and e.generic_opds then
                    local k = generic_entry_key(e)
                    if not k or not seen[k] then
                        if k then seen[k] = true end
                        all_books[#all_books + 1] = e
                    end
                end
            end
            url = feed.next_url
        end
        if #all_books == 0 then
            cb(false, _("目录中没有可下载的书籍"))
            return
        end
        local target = sess.book or {}
        local collection = target.collection
        if (not collection or collection == "") and sess.series_title and sess.series_title ~= "" then
            for _, b in ipairs(all_books) do
                if b.collection == sess.series_title then
                    collection = sess.series_title
                    break
                end
            end
        end
        local group = {}
        if collection and collection ~= "" then
            for _, b in ipairs(all_books) do
                if b.collection == collection then group[#group + 1] = b end
            end
        end
        if #group == 0 then group = all_books end
        generic_sort_by_group_position(group)
        local found_idx
        for i, b in ipairs(group) do
            if target.filename and b.filename and b.filename == target.filename then
                found_idx = i
                break
            end
        end
        if not found_idx then
            for i, b in ipairs(group) do
                local bt, tt = b.title or b.text, target.text or target.title
                if bt and tt and bt == tt then
                    found_idx = i
                    break
                end
            end
        end
        if not found_idx then
            cb(false, _("目录内容已变化，无法定位当前书籍"))
            return
        end
        local current = group[found_idx]
        if target.filename and target.filename ~= "" then
            -- 保留当前书已下载的真实文件名，避免下一次 bookPath 对不上
            local p = util.splitFilePathName(sess.path or "")
            if p and p ~= "" and target.filename == (sess.path and sess.path:match("([^/]+)$") or "") then
                current.filename = target.filename
            end
        end
        sess.books = group
        sess.index = found_idx
        sess.book = current
        sess.generic_opds = true
        if collection and collection ~= "" then sess.series_title = collection end
        persist_reading_session()
        cb(true)
    end)
end

showGenericFeed = function(plugin, feed_url, opts)
    if exiting then return end
    opts = opts or {}
    if not feed_url or feed_url == "" then
        show_error(_("缺少 OPDS 目录地址"))
        return
    end
    gated(opts, function()
        local busy
        kbpages._gopds_feed_cache = kbpages._gopds_feed_cache or {}
        local cache_key = (kbgopds.getRootUrl() or "") .. "|" .. feed_url
        local feed = opts.feed or (opts.use_cache and kbpages._gopds_feed_cache[cache_key]) or nil
        if not feed then
            busy = show_busy(T(_("正在加载 OPDS 目录…")))
            local err
            feed, err = kbgopds.fetchFeed(feed_url)
            if not feed then
                close_busy(busy)
                show_error(err, _("无法读取 OPDS 目录"))
                return
            end
            kbpages._gopds_feed_cache[cache_key] = feed
        end
        local search_template = resolve_generic_search_template(feed, false)
        if not search_template and kbpages._gopds_root_search_template
            and kbpages._gopds_root_search_url == kbgopds.getRootUrl() then
            search_template = kbpages._gopds_root_search_template or nil
        end
        if busy then close_busy(busy) end

        local entries = {}
        for entry_i, e in ipairs(opts.entries or feed.entries or {}) do
            if e.kind == "book" then
                e.cover_url = e.cover
                e._gopds_feed_url = feed_url
                refresh_generic_book_update(e, feed, feed_url, opts.nav_item)
                entries[#entries + 1] = e
            elseif e.kind == "nav" then
                e.cover_url = nil
                e.meta_text = _("目录")
                entries[#entries + 1] = e
            end
        end
        local next_url = (opts.next_url ~= nil) and (opts.next_url or nil) or feed.next_url
        local seen = {}
        for _, e in ipairs(entries) do
            local k = generic_entry_key(e)
            if k then seen[k] = true end
        end
        local total = opts.total or feed.total
        local title = opts.title or feed.title or _("OPDS 目录")
        local grid
        local function reopen_feed()
            local loaded = (grid and (grid._filter_source_items or grid.items)) or entries
            local lf = grid and grid.local_filter or nil
            local sr = grid and grid_scroll_ratio(grid) or nil
            if grid and not grid._closing then
                forget(grid)
                UIManager:close(grid)
            end
            showGenericFeed(plugin, feed_url, {
                title = title,
                nav_item = opts.nav_item,
                use_cache = true,
                feed = feed,
                entries = loaded,
                next_url = next_url or false,
                total = total,
                local_filter = lf,
                initial_scroll = sr,
            })
        end
        if #entries == 0 then
            entries[#entries + 1] = remote_empty_entry(plugin, function()
                kbpages._gopds_feed_cache[cache_key] = nil
                reopen_feed()
            end, { message = _("这个目录里没有内容") })
        end

        local filter_text, filter_cb
        if search_template then
            filter_text = _("搜索")
            filter_cb = function()
                if guardOnlineAction("search") then
                    open_generic_search_dialog(plugin, search_template)
                end
            end
        end

        local subtitle
        if feed.total then
            subtitle = T(_("共 %1 项"), feed.total)
        else
            subtitle = T(_("已加载 %1 项"), #entries)
        end

        local function normalize_more_feed(nf)
            local out = {}
            for entry_i, e in ipairs(nf.entries or {}) do
                if e.kind == "book" then
                    e.cover_url = e.cover
                    e._gopds_feed_url = feed_url
                    refresh_generic_book_update(e, nf, feed_url, opts.nav_item)
                    out[#out + 1] = e
                elseif e.kind == "nav" then
                    e.cover_url = nil
                    e.meta_text = _("目录")
                    out[#out + 1] = e
                end
            end
            return out
        end

        grid = KbGrid:new{
            title = title,
            subtitle = subtitle,
            items = entries,
            count = total,
            has_more = next_url ~= nil,
            fetch_more = function()
                if not next_url then return {}, false, total end
                local new_items = {}
                local tries = 0
                while #new_items == 0 and next_url and tries < 3 do
                    tries = tries + 1
                    local nf, nerr = kbgopds.fetchFeed(next_url)
                    if not nf then
                        if #new_items == 0 then
                            UIManager:show(InfoMessage:new{
                                text = T(_("加载失败：%1"), nerr or _("未知错误")),
                                timeout = TIMEOUT_ERROR,
                            })
                            return nil
                        end
                        break
                    end
                    next_url = nf.next_url
                    if nf.total then total = nf.total end
                    for _, e in ipairs(normalize_more_feed(nf)) do
                        local k = generic_entry_key(e)
                        if not k or not seen[k] then
                            if k then seen[k] = true end
                            new_items[#new_items + 1] = e
                        end
                    end
                end
                return new_items, next_url ~= nil, total
            end,
            view_mode = kbsettings.getViewMode(),
            filter_text = filter_text,
            filter_icon = "appbar.search",
            filter_cb = filter_cb,
            enable_local_filter = true,
            view_text = kbpages.view_label(),
            view_cb = function()
                kbsettings.setViewMode(kbsettings.getViewMode() == "list" and "grid" or "list")
                reopen_feed()
            end,
            title_bar_left_icon = "appbar.menu",
            title_bar_right_icon = "back.top",
            left_button_cb = function(g) kbpages.openSourceMenu(plugin, g) end,
            pull_down_menu_cb = pull_down_menu_cb_for(plugin),
            close_cb = function(g) forget(g) end,
            meta_text_cb = function(e)
                if e.kind == "book" then return e.author or kbgopds.UNKNOWN_AUTHOR end
                if e.kind == "nav" then return _("目录") end
                return ""
            end,
            item_select_cb = function(g, item)
                if item.kind == "nav" then
                    if item.href then
                        showGenericFeed(plugin, item.href, { title = item.text or item.title, nav_item = item })
                    else
                        show_error(_("缺少目录地址"))
                    end
                elseif item.kind == "book" then
                    show_generic_book_dialog(plugin, g, item, feed_url, feed, opts.nav_item)
                end
            end,
            item_hold_cb = function(g, item)
                if item.kind == "book" then
                    show_generic_book_summary(item)
                elseif item.kind == "nav" and item.summary and item.summary ~= "" then
                    UIManager:show(TextViewer:new{
                        title = item.text or item.title or _("目录"),
                        text = item.summary,
                    })
                end
            end,
        }
        remember(grid)
        push_view({ kind = "opds_feed", widget = grid, url = feed_url, title = title, nav_item = opts.nav_item, refresh_cb = reopen_feed })
        UIManager:show(grid)
        kbpages._dev_last_grid = grid
        apply_initial_view_state(grid, opts)
        if opts.on_shown then pcall(opts.on_shown, grid) end
    end)
end
kbpages.showGenericFeed = showGenericFeed

-- 书源功能菜单按钮：当前视图不支持本地过滤（如系列卷册列表）时隐藏「过滤当前列表…」，避免点击无响应
local function source_menu_buttons(rows, grid)
    if grid and grid._local_filter_on then return rows end
    for i = #rows, 1, -1 do
        local row = rows[i]
        if row[1] and row[1].text == _("过滤当前列表…") then table.remove(rows, i) end
    end
    return rows
end

function kbpages.showGenericHomeMenu(plugin, grid)
    local dialog
    local reload_home = function()
        kbpages._gopds_home_cache = nil
        kbpages._gopds_feed_cache = {}
        kbpages.closeAll()
        showGenericHome(plugin)
    end
    local rows = {}
    -- 逐项追加：refresh_rows 非末位展开会被截断，不能用 { unpack(...), ... }
    for _, r in ipairs(refresh_rows(plugin, dialog, grid, reload_home)) do
        rows[#rows + 1] = r
    end
    rows[#rows + 1] = { {
        text = _("过滤当前列表…"),
        callback = function()
            UIManager:close(dialog)
            if grid and grid.openLocalFilterDialog then grid:openLocalFilterDialog() end
        end,
    } }
    rows[#rows + 1] = { {
        text = _("云同步目录…"),
        callback = function()
            UIManager:close(dialog)
            enterCloudImport(plugin)
        end,
    } }
    rows[#rows + 1] = { {
        text = _("阅读统计与目标…"),
        callback = function()
            UIManager:close(dialog)
            kbpages.showStats(plugin)
        end,
    } }
    rows[#rows + 1] = { {
        text = _("设置…"),
        callback = function()
            UIManager:close(dialog)
            plugin:showSettingsDialog(function()
                kbpages.closeAll()
                kbpages.openBookshelf(plugin)
            end)
        end,
    } }
    rows[#rows + 1] = { {
        text = _("同步说明…"),
        callback = function()
            UIManager:close(dialog)
            plugin:showKosyncHelp()
        end,
    } }
    rows[#rows + 1] = koreader_menu_row(plugin, function() if dialog then UIManager:close(dialog) end end)
    rows[#rows + 1] = { {
        text = _("关闭"),
        callback = function() UIManager:close(dialog) end,
    } }
    local buttons = source_menu_buttons(rows, grid)
    dialog = ButtonDialog:new{
        title = T(_("%1 · 数据源：通用 OPDS"), kbsettings.getShelfName()),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

showGenericHome = function(plugin, opts)
    if exiting then return end
    opts = opts or {}
    gated(opts, function()
        local root_url = kbgopds.getRootUrl()
        if not root_url or root_url == "" then
            dismiss_loading_page()
            show_error(_("请先在设置中配置 OPDS 根 URL"))
            return
        end
        local base = opts.use_cache and kbpages._gopds_home_cache or nil
        if not base then
            local busy = show_busy(T(_("正在加载%1…"), kbsettings.getShelfName()))
            local root_feed, err = kbgopds.fetchFeed(root_url)
            if not root_feed then
                close_busy(busy)
                dismiss_loading_page()
                show_error(err, _("无法读取 OPDS 根目录"))
                return
            end
            resolve_generic_search_template(root_feed, true)

            local nav_entries, root_books = {}, {}
            for _, e in ipairs(root_feed.entries or {}) do
                if e.kind == "nav" then
                    nav_entries[#nav_entries + 1] = e
                elseif e.kind == "book" then
                    e.generic_opds = true
                    e._gopds_feed_url = root_url
                    root_books[#root_books + 1] = e
                end
            end

            -- 「最近添加」：优先根 feed 里对应的导航项；否则动态发现 <root>/recent
            local recent_entry
            for _, e in ipairs(nav_entries) do
                if is_recent_nav_entry(e) then
                    recent_entry = e
                    break
                end
            end
            local recent_url = recent_entry and recent_entry.href or kbgopds.recentFallbackUrl()
            local recent_feed, recent_nav
            if recent_url then
                local rf = kbgopds.fetchFeed(recent_url)
                if rf and #rf.entries > 0 then
                    recent_feed = rf
                    recent_feed.url = recent_url
                    recent_nav = recent_entry or {
                        kind = "nav",
                        id = "__recent__",
                        key = "__recent__",
                        text = _("最近添加"),
                        title = _("最近添加"),
                        href = recent_url,
                        meta_text = _("目录"),
                    }
                end
            end
            close_busy(busy)
            base = {
                root_feed = root_feed,
                nav_entries = nav_entries,
                root_books = root_books,
                recent_feed = recent_feed,
                recent_nav = recent_nav,
            }
            kbpages._gopds_home_cache = base
        end

        local items = {}
        local local_recent = scan_local_reading_records(12)
        local recent_books = {}
        if base.recent_feed then
            for _, e in ipairs(base.recent_feed.entries or {}) do
                if e.kind == "book" then
                    e.generic_opds = true
                    e.cover_url = e.cover
                    e._gopds_feed_url = base.recent_feed.url
                    refresh_generic_book_update(e, base.recent_feed, base.recent_feed.url, base.recent_nav)
                    recent_books[#recent_books + 1] = e
                    if #recent_books >= 12 then break end
                end
            end
        end

        if #local_recent > 0 then
            items[#items + 1] = { kind = "header", text = T(_("最近阅读 · %1 本"), #local_recent) }
            for _, e in ipairs(local_recent) do
                e.cover_url = nil
                items[#items + 1] = e
            end
        end
        if #recent_books > 0 then
            items[#items + 1] = { kind = "header", text = T(_("最近添加 · %1 本"), #recent_books) }
            for _, e in ipairs(recent_books) do
                items[#items + 1] = e
            end
            local rnav = base.recent_nav
            if rnav and rnav.href then
                items[#items + 1] = {
                    kind = "nav",
                    id = "__recent_more__",
                    text = _("查看全部最近添加"),
                    title = _("查看全部最近添加"),
                    href = rnav.href,
                    meta_text = _("目录"),
                    no_cover = true,
                }
            end
        end
        if #base.nav_entries > 0 then
            items[#items + 1] = { kind = "header", text = T(_("浏览 · %1 个目录"), #base.nav_entries) }
            for nav_i, e in ipairs(base.nav_entries) do
                e.cover_url = nil
                e.meta_text = _("目录")
                items[#items + 1] = e
            end
        elseif #base.root_books > 0 then
            local h = base.root_feed.title ~= "" and base.root_feed.title or _("目录")
            items[#items + 1] = { kind = "header", text = h }
            for _, e in ipairs(base.root_books) do
                e.cover_url = e.cover
                e._gopds_feed_url = root_url
                refresh_generic_book_update(e, base.root_feed, root_url, nil)
                items[#items + 1] = e
            end
        end

        -- 空态判定需在插入阅读概览 widget 之前完成，否则默认开启概览时空态卡片永远不会出现。
        local has_content = #items > 0
        if kbsettings.getShowStatsHome() then
            table.insert(items, 1, {
                kind = "custom",
                build = function(menu) return kbpages.buildStatsHomeWidget(menu) end,
            })
        end

        local subtitle = T(_("通用 OPDS · %1 个目录"), #base.nav_entries)
        if #recent_books > 0 then
            subtitle = subtitle .. T(_(" · 最近添加 %1 本"), #recent_books)
        end
        local grid
        local function reopen_home()
            local lf = grid and grid.local_filter or nil
            local sr = grid and grid_scroll_ratio(grid) or nil
            if grid and not grid._closing then
                forget(grid)
                UIManager:close(grid)
            end
            showGenericHome(plugin, { use_cache = true, local_filter = lf, initial_scroll = sr })
        end
        if not has_content then
            items[#items + 1] = remote_empty_entry(plugin, function()
                kbpages._gopds_home_cache = nil
                reopen_home()
            end)
        end
        local search_template = kbpages._gopds_root_search_url == kbgopds.getRootUrl()
            and kbpages._gopds_root_search_template or nil
        local home_filter_text, home_filter_cb
        if search_template then
            home_filter_text = _("搜索")
            home_filter_cb = function()
                if guardOnlineAction("search") then open_generic_search_dialog(plugin, search_template) end
            end
        end
        grid = KbGrid:new{
            title = kbsettings.getShelfName(),
            subtitle = subtitle,
            item_table = items,
            view_mode = kbsettings.getViewMode(),
            filter_text = home_filter_text,
            filter_icon = "appbar.search",
            filter_cb = home_filter_cb,
            enable_local_filter = true,
            view_text = kbpages.view_label(),
            view_cb = function()
                kbsettings.setViewMode(kbsettings.getViewMode() == "list" and "grid" or "list")
                reopen_home()
            end,
            meta_text_cb = function(e)
                if e.kind == "local_read" then return _("本机阅读") end
                if e.kind == "nav" then return _("目录") end
                if e.kind == "book" then return e.author or kbgopds.UNKNOWN_AUTHOR end
                return ""
            end,
            item_select_cb = function(g, item)
                if item.kind == "nav" then
                    if item.href then
                        showGenericFeed(plugin, item.href, { title = item.text or item.title })
                    else
                        show_error(_("缺少目录地址"))
                    end
                elseif item.kind == "book" then
                    local source_url = item._gopds_feed_url or base.recent_feed and base.recent_feed.url or root_url
                    local source_feed = (base.recent_feed and source_url == base.recent_feed.url) and base.recent_feed or base.root_feed
                    show_generic_book_dialog(plugin, g, item, source_url, source_feed)
                elseif item.kind == "local_read" then
                    if item.local_path and kbpages.isValidLocalFile(item.local_path) then
                        local filename = item.local_path:match("([^/]+)$") or item.text
                        local book = { text = item.text, filename = filename, format = item.format or "epub" }
                        local ctx = {
                            series_title = item.text,
                            series_item = { id = item.text, text = item.text },
                            books = { book },
                            index = 1,
                            book = book,
                            label = item.text,
                            generic_opds = false,
                        }
                        kbpages.openLocalFile(plugin, item.local_path, { chapter_context = ctx })
                    else
                        show_error(_("本地文件不存在或已损坏"))
                    end
                end
            end,
            item_hold_cb = function(g, item)
                if item.kind == "book" then
                    show_generic_book_summary(item)
                elseif item.kind == "local_read" then
                    UIManager:show(InfoMessage:new{ text = item.local_path or "", timeout = 3 })
                end
            end,
            left_button_cb = function(g)
                kbpages.showGenericHomeMenu(plugin, g)
            end,
            pull_down_menu_cb = pull_down_menu_cb_for(plugin),
            leave_cb = function() return kbpages.showLeaveDialog() end,
            close_cb = function(g) forget(g) end,
        }
        remember(grid)
        push_view({ kind = "opds_home", widget = grid, refresh_cb = reopen_home })
        UIManager:show(grid)
        kbpages._dev_last_grid = grid
        apply_initial_view_state(grid, opts)
        if opts.on_shown then pcall(opts.on_shown, grid) end
    end)
end
kbpages.showGenericHome = showGenericHome

------------------------------------------------------------------------
-- WebDAV 书源（FR-19 / 阶段 3）：根/多级目录 → 自然序卷册 → 下载打开
------------------------------------------------------------------------

webdav_meta_text = function(e, is_dir)
    if is_dir then return _("目录") end
    local parts = {}
    if e.format and e.format ~= "" then parts[#parts + 1] = e.format end
    if type(e.size) == "number" then parts[#parts + 1] = kbpages.humanSize(e.size) end
    if type(e.mtime) == "number" then parts[#parts + 1] = os.date("%Y-%m-%d", e.mtime) end
    if e.has_update then parts[#parts + 1] = _("有更新") end
    return table.concat(parts, " · ")
end

local function refresh_webdav_book_update(book, dir_title)
    if not (book and book.webdav) then return end
    local series_title = (dir_title and dir_title ~= "") and dir_title or (book.title or book.text or _("WebDAV"))
    local existing = kbpages.resolveExistingBookPath(series_title, book, nil, { webdav = true })
    local has_update = existing and kbpages.isValidLocalFile(existing)
        and kbfingerprint.hasRemoteUpdate(existing, book) or false
    book.has_update = has_update or nil
    book.meta_text = webdav_meta_text(book, false)
end

local function make_webdav_book(entry, dir_relpath)
    local ext = tostring(entry.ext or ""):lower()
    local title = entry.title or entry.text or (entry.filename or ""):gsub("%.[^%.]+$", "")
    local book = {
        kind = "book",
        id = entry.relpath,
        key = entry.relpath,
        text = title,
        title = title,
        filename = entry.filename or entry.name,
        download_name = entry.filename or entry.name,
        ext = ext,
        format = entry.format or ext:upper(),
        size = entry.size,
        mtime = entry.mtime,
        etag = entry.etag,
        download_url = entry.url,
        webdav = true,
        hide_badge = true,
        hide_read_progress = true,
        no_cover = true,
        cover_url = nil,
        webdav_dir = tostring(dir_relpath or ""),
        webdav_relpath = entry.relpath,
    }
    book.meta_text = webdav_meta_text(book, false)
    return book
end

local function make_webdav_dir_entry(entry)
    return {
        kind = "nav",
        id = entry.relpath,
        key = "dir:" .. tostring(entry.relpath),
        text = entry.name,
        title = entry.name,
        relpath = entry.relpath,
        webdav = true,
        hide_badge = true,
        hide_read_progress = true,
        no_cover = true,
        cover_url = nil,
        meta_text = _("目录"),
    }
end

local function webdav_last_segment(relpath, fallback)
    local seg = tostring(relpath or ""):gsub("/+$", ""):match("([^/]+)$")
    if seg and seg ~= "" then return seg end
    return fallback or _("WebDAV")
end

local function webdav_match_filter(e, q)
    if not q or q == "" then return true end
    local hay = tostring(e.filename or e.title or e.text or e.name or ""):lower()
    return hay:find(q, 1, true) ~= nil
end

local function open_webdav_filter_dialog(plugin, relpath, title, current, grid)
    local dialog
    dialog = MultiInputDialog:new{
        title = T(_("筛选当前目录：%1"), title or _("WebDAV")),
        fields = {
            {
                description = _("按文件名/书名筛选（留空显示全部）"),
                text = current or "",
                hint = _("输入关键词"),
            },
        },
        buttons = {
            {
                {
                    text = _("取消"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("确定"),
                    callback = function()
                        local fields = dialog:getFields()
                        local q = gtrim(fields[1] or "")
                        UIManager:close(dialog)
                        -- 筛选只改变本地过滤条件：先关旧页再开新页，并复用已缓存的目录数据（不重复联网）。
                        if grid and not grid._closing then
                            forget(grid)
                            UIManager:close(grid)
                        end
                        if relpath and relpath ~= "" then
                            showWebdavDir(plugin, relpath, { title = title, filter = q, use_cache = true })
                        else
                            showWebdavHome(plugin, { filter = q, use_cache = true })
                        end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then dialog:onShowKeyboard() end
end

local function show_webdav_book_summary(book)
    local lines = {
        _("文件名：") .. tostring(book.filename or book.text or ""),
    }
    if book.format and book.format ~= "" then
        lines[#lines + 1] = _("格式：") .. tostring(book.format)
    end
    if type(book.size) == "number" then
        lines[#lines + 1] = _("大小：") .. kbpages.humanSize(book.size)
    end
    if type(book.mtime) == "number" then
        lines[#lines + 1] = _("修改时间：") .. os.date("%Y-%m-%d %H:%M", book.mtime)
    end
    local rel = tostring(book.webdav_dir or "")
    lines[#lines + 1] = _("位置：") .. (rel ~= "" and ("/" .. rel) or "/")
    UIManager:show(TextViewer:new{
        title = book.title or book.text or _("书籍信息"),
        text = table.concat(lines, "\n"),
    })
end

-- 构造 WebDAV 阅读上下文：同目录自然序；根下散文件每本独立（不把根目录当系列）
local function build_webdav_chapter_context(grid, dir_relpath, dir_title, book)
    local rel = tostring(dir_relpath or "")
    if rel == "" then
        local title = book.title or book.text or _("WebDAV")
        return {
            series_title = title,
            series_item = { id = title, text = title },
            series_id = nil,
            books = { book },
            index = 1,
            book = book,
            label = title,
            webdav = true,
            webdav_dir = "",
        }
    end
    local group = {}
    if grid and grid.items then
        for item_i, item in ipairs(grid.items) do
            if item and item.kind == "book" and item.webdav and item.webdav_dir == rel then
                group[#group + 1] = item
            end
        end
    end
    local found = false
    for item_i, item in ipairs(group) do
        if item == book then found = true break end
    end
    if not found then group[#group + 1] = book end
    local idx = 1
    for item_i, item in ipairs(group) do
        if item == book then idx = item_i break end
    end
    local title = (dir_title and dir_title ~= "") and dir_title or webdav_last_segment(rel, _("WebDAV"))
    return {
        series_title = title,
        series_item = { id = rel, text = title },
        series_id = nil,
        books = group,
        index = idx,
        book = book,
        label = book.title or book.text or "",
        webdav = true,
        webdav_dir = rel,
        feed_title = title,
    }
end

local function open_webdav_book(plugin, grid, book, dir_relpath, dir_title)
    local ctx = build_webdav_chapter_context(grid, dir_relpath, dir_title, book)
    kbpages.downloadAndOpen(plugin, ctx.series_title, book, {
        chapter_context = ctx,
        grid = grid,
        entry = book,
    })
end

showWebdavDir = function(plugin, relpath, opts)
    if exiting then return end
    opts = opts or {}
    local rel = tostring(relpath or ""):gsub("^/+", ""):gsub("/+$", "")
    if rel == "" then
        showWebdavHome(plugin, opts)
        return
    end
    gated(opts, function()
        local root_url = kbwebdav.getRootUrl()
        if not root_url or root_url == "" then
            show_error(_("请先在设置中配置 WebDAV 根 URL"))
            return
        end
        local cache_key = root_url .. "|" .. rel
        local data = opts.use_cache and kbpages._webdav_dir_cache[cache_key] or nil
        if not data then
            local busy = show_busy(T(_("正在读取 WebDAV 目录…")))
            local err
            data, err = kbwebdav.list(rel)
            close_busy(busy)
            if not data then
                show_error(err, _("无法读取 WebDAV 目录"))
                return
            end
            kbpages._webdav_dir_cache[cache_key] = data
        end
        local filter = gtrim(opts.filter or ""):lower()
        local title = (opts.title and opts.title ~= "") and opts.title or webdav_last_segment(rel, _("WebDAV"))
        local items = {}
        local ndirs, nfiles = 0, 0
        for de_i, de in ipairs(data.dirs or {}) do
            local e = make_webdav_dir_entry(de)
            if webdav_match_filter(e, filter) then
                ndirs = ndirs + 1
                items[#items + 1] = e
            end
        end
        for fe_i, fe in ipairs(data.files or {}) do
            local b = make_webdav_book(fe, rel)
            if webdav_match_filter(b, filter) then
                refresh_webdav_book_update(b, title)
                nfiles = nfiles + 1
                items[#items + 1] = b
            end
        end
        local grid
        local function reopen_dir()
            local lf = grid and grid.local_filter or nil
            local sr = grid and grid_scroll_ratio(grid) or nil
            if grid and not grid._closing then
                forget(grid)
                UIManager:close(grid)
            end
            showWebdavDir(plugin, rel, {
                title = title,
                filter = filter,
                use_cache = true,
                local_filter = lf,
                initial_scroll = sr,
            })
        end
        if #items == 0 then
            items[#items + 1] = remote_empty_entry(plugin, function()
                kbpages._webdav_dir_cache[cache_key] = nil
                reopen_dir()
            end, {
                message = filter ~= "" and _("没有匹配的文件") or _("这个目录里没有可阅读的文件"),
            })
        end
        local subtitle = T(_("WebDAV · %1 个目录 · %2 本书"), ndirs, nfiles)
        if filter ~= "" then
            subtitle = subtitle .. T(_(" · 筛选：%1"), filter)
        end
        grid = KbGrid:new{
            title = title,
            subtitle = subtitle,
            items = items,
            view_mode = kbsettings.getViewMode(),
            filter_text = _("筛选"),
            filter_icon = "appbar.navigation",
            filter_cb = function() open_webdav_filter_dialog(plugin, rel, title, filter, grid) end,
            enable_local_filter = true,
            view_text = kbpages.view_label(),
            view_cb = function()
                kbsettings.setViewMode(kbsettings.getViewMode() == "list" and "grid" or "list")
                reopen_dir()
            end,
            title_bar_left_icon = "appbar.menu",
            title_bar_right_icon = "back.top",
            left_button_cb = function(g) kbpages.openSourceMenu(plugin, g) end,
            pull_down_menu_cb = pull_down_menu_cb_for(plugin),
            close_cb = function(g) forget(g) end,
            meta_text_cb = function(e)
                if e.kind == "nav" then return _("目录") end
                if e.kind == "book" then return e.meta_text or webdav_meta_text(e, false) end
                return ""
            end,
            item_select_cb = function(g, item)
                if item.kind == "nav" then
                    showWebdavDir(plugin, item.relpath, { title = item.title or item.text })
                elseif item.kind == "book" then
                    open_webdav_book(plugin, g, item, rel, title)
                end
            end,
            item_hold_cb = function(g, item)
                if item.kind == "book" then
                    show_webdav_book_summary(item)
                end
            end,
        }
        remember(grid)
        push_view({ kind = "webdav_dir", widget = grid, relpath = rel, title = title, filter = filter, refresh_cb = reopen_dir })
        UIManager:show(grid)
        kbpages._dev_last_grid = grid
        apply_initial_view_state(grid, opts)
        if opts.on_shown then pcall(opts.on_shown, grid) end
    end)
end
kbpages.showWebdavDir = showWebdavDir

-- 从磁盘恢复的 WebDAV 会话：重新列同目录并按自然序定位当前书
refresh_webdav_session_books = function(sess, cb)
    local rel = tostring(sess and sess.webdav_dir or "")
    run_connected(function()
        local data, err = kbwebdav.list(rel)
        if not data then
            cb(false, err or _("无法读取 WebDAV 目录"))
            return
        end
        local books = {}
        for fe_i, fe in ipairs(data.files or {}) do
            books[#books + 1] = make_webdav_book(fe, rel)
        end
        if #books == 0 then
            cb(false, _("目录中没有可阅读的书籍"))
            return
        end
        local target = sess.book or {}
        local found_idx
        for b_i, b in ipairs(books) do
            if target.filename and b.filename == target.filename then
                found_idx = b_i
                break
            end
        end
        if not found_idx and target.webdav_relpath then
            for b_i, b in ipairs(books) do
                if b.webdav_relpath == target.webdav_relpath then
                    found_idx = b_i
                    break
                end
            end
        end
        if not found_idx and target.text then
            for b_i, b in ipairs(books) do
                if b.text == target.text then
                    found_idx = b_i
                    break
                end
            end
        end
        if not found_idx then
            cb(false, _("目录内容已变化，无法定位当前书籍"))
            return
        end
        local current = books[found_idx]
        if target.filename and target.filename ~= "" then
            local cur_name = sess.path and sess.path:match("([^/]+)$") or ""
            if target.filename == cur_name then
                current.filename = target.filename
            end
        end
        sess.books = books
        sess.index = found_idx
        sess.book = current
        sess.webdav = true
        sess.webdav_dir = rel
        sess.webdav_title = sess.webdav_title or webdav_last_segment(rel, _("WebDAV"))
        if not sess.series_title or sess.series_title == "" then
            sess.series_title = sess.webdav_title
        end
        persist_reading_session()
        cb(true)
    end)
end

function kbpages.showWebdavHomeMenu(plugin, grid)
    local dialog
    local reload_home = function()
        kbpages._webdav_home_cache = nil
        kbpages._webdav_dir_cache = {}
        kbpages.closeAll()
        showWebdavHome(plugin)
    end
    local rows = {}
    -- 逐项追加：refresh_rows 非末位展开会被截断，不能用 { unpack(...), ... }
    for _, r in ipairs(refresh_rows(plugin, dialog, grid, reload_home)) do
        rows[#rows + 1] = r
    end
    rows[#rows + 1] = { {
        text = _("过滤当前列表…"),
        callback = function()
            UIManager:close(dialog)
            if grid and grid.openLocalFilterDialog then grid:openLocalFilterDialog() end
        end,
    } }
    rows[#rows + 1] = { {
        text = _("云同步目录…"),
        callback = function()
            UIManager:close(dialog)
            enterCloudImport(plugin)
        end,
    } }
    rows[#rows + 1] = { {
        text = _("阅读统计与目标…"),
        callback = function()
            UIManager:close(dialog)
            kbpages.showStats(plugin)
        end,
    } }
    rows[#rows + 1] = { {
        text = _("设置…"),
        callback = function()
            UIManager:close(dialog)
            plugin:showSettingsDialog(function()
                kbpages.closeAll()
                kbpages.openBookshelf(plugin)
            end)
        end,
    } }
    rows[#rows + 1] = { {
        text = _("同步说明…"),
        callback = function()
            UIManager:close(dialog)
            plugin:showKosyncHelp()
        end,
    } }
    rows[#rows + 1] = koreader_menu_row(plugin, function() if dialog then UIManager:close(dialog) end end)
    rows[#rows + 1] = { {
        text = _("关闭"),
        callback = function() UIManager:close(dialog) end,
    } }
    local buttons = source_menu_buttons(rows, grid)
    dialog = ButtonDialog:new{
        title = T(_("%1 · 数据源：WebDAV"), kbsettings.getShelfName()),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

showWebdavHome = function(plugin, opts)
    if exiting then return end
    opts = opts or {}
    gated(opts, function()
        local root_url = kbwebdav.getRootUrl()
        if not root_url or root_url == "" then
            dismiss_loading_page()
            show_error(_("请先在设置中配置 WebDAV 根 URL"))
            return
        end
        local base = opts.use_cache and kbpages._webdav_home_cache or nil
        if base and base.root_url ~= root_url then base = nil end
        if not base then
            local busy = show_busy(T(_("正在加载%1…"), kbsettings.getShelfName()))
            local data, err = kbwebdav.list("")
            close_busy(busy)
            if not data then
                dismiss_loading_page()
                show_error(err, _("无法读取 WebDAV 根目录"))
                return
            end
            base = { root_url = root_url, data = data }
            kbpages._webdav_home_cache = base
        end
        local filter = gtrim(opts.filter or ""):lower()
        local dirs_f, files_f = {}, {}
        for de_i, de in ipairs(base.data.dirs or {}) do
            local e = make_webdav_dir_entry(de)
            if webdav_match_filter(e, filter) then dirs_f[#dirs_f + 1] = e end
        end
        for fe_i, fe in ipairs(base.data.files or {}) do
            local b = make_webdav_book(fe, "")
            if webdav_match_filter(b, filter) then
                refresh_webdav_book_update(b, "")
                files_f[#files_f + 1] = b
            end
        end
        local local_recent = scan_local_reading_records(12)
        local grid
        local function reopen_home()
            local lf = grid and grid.local_filter or nil
            local sr = grid and grid_scroll_ratio(grid) or nil
            if grid and not grid._closing then
                forget(grid)
                UIManager:close(grid)
            end
            showWebdavHome(plugin, { filter = filter, use_cache = true, local_filter = lf, initial_scroll = sr })
        end
        local items = {}
        if #local_recent > 0 then
            items[#items + 1] = { kind = "header", text = T(_("最近阅读 · %1 本"), #local_recent) }
            for re_i, re in ipairs(local_recent) do
                re.cover_url = nil
                re.webdav = true
                re.hide_read_progress = true
                items[#items + 1] = re
            end
        end
        if #dirs_f > 0 then
            items[#items + 1] = { kind = "header", text = T(_("系列 · %1 个"), #dirs_f) }
            for de_i, de in ipairs(dirs_f) do items[#items + 1] = de end
        end
        if #files_f > 0 then
            items[#items + 1] = { kind = "header", text = T(_("单本 · %1 本"), #files_f) }
            for fb_i, fb in ipairs(files_f) do items[#items + 1] = fb end
        end
        local has_content = #items > 0
        if kbsettings.getShowStatsHome() then
            table.insert(items, 1, {
                kind = "custom",
                build = function(menu) return kbpages.buildStatsHomeWidget(menu) end,
            })
        end
        if not has_content then
            items[#items + 1] = remote_empty_entry(plugin, function()
                kbpages._webdav_home_cache = nil
                reopen_home()
            end, {
                message = filter ~= "" and _("没有匹配的文件") or _("WebDAV 目录为空"),
            })
        end
        local subtitle = T(_("WebDAV · %1 个系列 · %2 本单本"), #dirs_f, #files_f)
        if filter ~= "" then
            subtitle = subtitle .. T(_(" · 筛选：%1"), filter)
        end
        grid = KbGrid:new{
            title = kbsettings.getShelfName(),
            subtitle = subtitle,
            item_table = items,
            view_mode = kbsettings.getViewMode(),
            filter_text = _("筛选"),
            filter_icon = "appbar.navigation",
            filter_cb = function() open_webdav_filter_dialog(plugin, "", kbsettings.getShelfName(), filter, grid) end,
            enable_local_filter = true,
            view_text = kbpages.view_label(),
            view_cb = function()
                kbsettings.setViewMode(kbsettings.getViewMode() == "list" and "grid" or "list")
                reopen_home()
            end,
            meta_text_cb = function(e)
                if e.kind == "local_read" then return _("本机阅读") end
                if e.kind == "nav" then return _("目录") end
                if e.kind == "book" then return e.meta_text or "" end
                return ""
            end,
            item_select_cb = function(g, item)
                if item.kind == "nav" then
                    showWebdavDir(plugin, item.relpath, { title = item.title or item.text })
                elseif item.kind == "book" then
                    open_webdav_book(plugin, g, item, "", "")
                elseif item.kind == "local_read" then
                    if item.local_path and kbpages.isValidLocalFile(item.local_path) then
                        local filename = item.local_path:match("([^/]+)$") or item.text
                        local book = { text = item.text, filename = filename, format = item.format or "epub" }
                        local ctx = {
                            series_title = item.text,
                            series_item = { id = item.text, text = item.text },
                            books = { book },
                            index = 1,
                            book = book,
                            label = item.text,
                        }
                        kbpages.openLocalFile(plugin, item.local_path, { chapter_context = ctx })
                    else
                        show_error(_("本地文件不存在或已损坏"))
                    end
                end
            end,
            item_hold_cb = function(g, item)
                if item.kind == "book" then
                    show_webdav_book_summary(item)
                elseif item.kind == "local_read" then
                    UIManager:show(InfoMessage:new{ text = item.local_path or "", timeout = 3 })
                end
            end,
            left_button_cb = function(g)
                kbpages.showWebdavHomeMenu(plugin, g)
            end,
            pull_down_menu_cb = pull_down_menu_cb_for(plugin),
            leave_cb = function() return kbpages.showLeaveDialog() end,
            close_cb = function(g) forget(g) end,
        }
        remember(grid)
        push_view({ kind = "webdav_home", widget = grid, filter = filter, refresh_cb = reopen_home })
        UIManager:show(grid)
        kbpages._dev_last_grid = grid
        apply_initial_view_state(grid, opts)
        if opts.on_shown then pcall(opts.on_shown, grid) end
    end)
end
kbpages.showWebdavHome = showWebdavHome

-- FR-21：云端导入列表（仅 WebDAV 书源）。浏览 kavita-books-sync/books/，
-- 下载后按 docHash（partialMD5）与 Android 端进度互通；不做本地导入 / 上传。
local function cloud_entry_meta_text(it)
    local parts = {}
    if it.author and it.author ~= "" then parts[#parts + 1] = it.author end
    if it.size and it.size > 0 then parts[#parts + 1] = kbpages.humanSize(it.size) end
    if it.updated_at then
        parts[#parts + 1] = os.date("%Y-%m-%d %H:%M", it.updated_at)
    end
    parts[#parts + 1] = it.is_local and _("已在本机") or _("未下载")
    if it.meta_missing then parts[#parts + 1] = _("元数据缺失") end
    return table.concat(parts, " · ")
end

local function build_cloud_context(entry)
    local book = {
        text = entry.title,
        filename = entry.filename,
        format = entry.ext,
        ext = entry.ext,
    }
    return {
        series_title = entry.title,
        series_item = { id = entry.doc_hash, text = entry.title },
        books = { book },
        index = 1,
        book = book,
        label = entry.title,
        webdav = true,
    }
end

local function open_cloud_book(plugin, grid, entry)
    if entry.local_path and kbpages.isValidLocalFile(entry.local_path) then
        kbpages.openLocalFile(plugin, entry.local_path, { chapter_context = build_cloud_context(entry) })
        return
    end
    if kbcloud.isDownloading(entry.doc_hash) then
        UIManager:show(InfoMessage:new{ text = _("正在下载，请稍候"), timeout = 2 })
        return
    end
    local confirm_dlg
    confirm_dlg = ConfirmBox:new{
        text = T(_("下载这本书？\n%1\n%2"), entry.title, entry.author ~= "" and entry.author or _("未知作者")),
        ok_text = _("下载"),
        cancel_text = _("取消"),
        ok_callback = function()
            UIManager:close(confirm_dlg)
            if not guardOnlineAction("download") then return end
            run_connected(function()
                local toast = show_progress_toast(T(_("正在下载：%1"), entry.title), nil)
                local cell = grid and grid.cell_by_entry and grid.cell_by_entry[entry]
                local kbdlg = require("kbdlg")
                local started = socket.gettime()
                local last_ui = -1
                local on_poll = function()
                    if kbdlg.drainInputForCancel(toast) then return false end
                end
                local on_progress = function(written)
                    if kbdlg.drainInputForCancel(toast) then return false end
                    local now = socket.gettime()
                    if (last_ui < 0 or now - last_ui >= 0.5) and not toast.cancelled then
                        last_ui = now
                        toast:setProgress(written, nil)
                        if cell then cell:setProgress(nil, kbpages.humanSize(written)) end
                        UIManager:forceRePaint()
                    end
                    if toast.cancelled then return false end
                end
                local path, filename = kbcloud.downloadBook(plugin, entry, { on_progress = on_progress, on_poll = on_poll })
                toast:close()
                if cell then cell:clearProgress() end
                if not path then
                    if filename == "cancelled" then
                        UIManager:show(InfoMessage:new{ text = _("已取消下载"), timeout = 3 })
                    else
                        show_error(filename, _("下载失败"))
                    end
                    return
                end
                entry.local_path = path
                entry.filename = filename or entry.filename
                entry.is_local = true
                entry.meta_text = cloud_entry_meta_text(entry)
                if cell then cell:updateMeta() end
                kbpages.openLocalFile(plugin, path, { chapter_context = build_cloud_context(entry) })
            end)
        end,
    }
    kbpages._dev_last_cloud_confirm = confirm_dlg
    UIManager:show(confirm_dlg)
end

local function show_cloud_summary(entry)
    local lines = {}
    lines[#lines + 1] = _("书名：") .. entry.title
    lines[#lines + 1] = _("作者：") .. (entry.author ~= "" and entry.author or _("未知作者"))
    lines[#lines + 1] = _("格式：") .. (entry.ext or "")
    if entry.size and entry.size > 0 then
        lines[#lines + 1] = _("大小：") .. kbpages.humanSize(entry.size)
    end
    if entry.updated_at then
        lines[#lines + 1] = _("更新时间：") .. os.date("%Y-%m-%d %H:%M", entry.updated_at)
    end
    lines[#lines + 1] = _("状态：") .. (entry.is_local and _("已在本机") or _("未下载"))
    if entry.meta_missing then
        lines[#lines + 1] = _("说明：") .. _("元数据缺失，信息以云端文件名为准")
    end
    UIManager:show(TextViewer:new{
        title = _("云同步"),
        text = table.concat(lines, "\n"),
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        title_face = Font:getFace("cfont", 18),
        text_face = Font:getFace("cfont", 15),
    })
end

showCloudImport = function(plugin, opts)
    if exiting then return end
    opts = opts or {}
    if not guardOnlineAction("cloud_import") then return end
    run_connected(function()
        if not kbsettings.isCloudSyncConfigured() then
            show_error(_("请先在设置中配置云同步目录 WebDAV 根 URL"))
            return
        end
        local busy = show_busy(_("正在读取云同步…"))
        local items, err, code = kbcloud.listRemoteBooks()
        close_busy(busy)
        if not items then
            local msg = err or _("无法读取云同步目录")
            if code == 401 or code == 403 then
                msg = _("认证失败：请检查 WebDAV 用户名或密码")
            end
            show_error(msg, _("云同步加载失败"))
            return
        end
        local local_map = kbcloud.scanLocalHashes(false)
        local entries = {}
        for _, it in ipairs(items) do
            local local_path = local_map[it.doc_hash]
            local exists = local_path and kbpages.isValidLocalFile(local_path)
            if not exists then local_path = nil end
            entries[#entries + 1] = {
                kind = "cloud_book",
                text = it.title,
                title = it.title,
                author = it.author,
                filename = it.filename,
                format = it.ext,
                ext = it.ext,
                size = it.size,
                mtime = it.updated_at,
                updated_at = it.updated_at,
                doc_hash = it.doc_hash,
                url = it.url,
                local_path = local_path,
                is_local = exists,
                meta_missing = it.meta_missing and true or false,
                meta_text = cloud_entry_meta_text({
                    author = it.author, size = it.size, updated_at = it.updated_at,
                    is_local = exists, meta_missing = it.meta_missing,
                }),
            }
        end
        if #entries == 0 then
            UIManager:show(InfoMessage:new{
                text = _("云同步里还没有书：先在 Android / Apple 端导入并开启云同步。"),
                timeout = 4,
            })
            return
        end
        local grid
        local function reopen()
            local sr = grid and grid_scroll_ratio(grid) or opts.initial_scroll
            if grid and not grid._closing then
                forget(grid)
                UIManager:close(grid)
            end
            showCloudImport(plugin, { initial_scroll = sr })
        end
        grid = KbGrid:new{
            title = _("云同步"),
            subtitle = T(_("云端 · %1 本"), #entries),
            item_table = entries,
            view_mode = kbsettings.getViewMode(),
            view_text = kbpages.view_label(),
            view_cb = function()
                kbsettings.setViewMode(kbsettings.getViewMode() == "list" and "grid" or "list")
                reopen()
            end,
            meta_text_cb = function(e) return e.meta_text or "" end,
            item_select_cb = function(g, entry) open_cloud_book(plugin, g, entry) end,
            item_hold_cb = function(g, entry) show_cloud_summary(entry) end,
            -- 子页统一：左上 ☰ 打开当前书源功能菜单，右上返回箭头关闭本页回上一级
            title_bar_left_icon = "appbar.menu",
            title_bar_right_icon = "back.top",
            left_button_cb = function(g) kbpages.openSourceMenu(plugin, g) end,
            pull_down_menu_cb = pull_down_menu_cb_for(plugin),
            close_cb = function(g) forget(g) end,
        }
        remember(grid)
        push_view({ kind = "cloud_import", widget = grid, refresh_cb = reopen })
        UIManager:show(grid)
        kbpages._dev_last_grid = grid
        if opts.initial_scroll and opts.initial_scroll > 0 then
            UIManager:nextTick(function()
                if not grid._closing and grid.scroll then
                    grid.scroll:scrollToRatio(nil, opts.initial_scroll)
                end
            end)
        end
        if opts.on_shown then pcall(opts.on_shown, grid) end
    end)
end
kbpages.showCloudImport = showCloudImport

-- 子页左上角目录/菜单按钮（☰）：打开当前书源的功能菜单，与各书源首页左上角菜单一致。
-- 右侧返回箭头（back.top）负责关闭当前页回上一级，两者职责不再重复。
function kbpages.openSourceMenu(plugin, grid)
    local src = kbsettings.getBookSourceType()
    if src == "opds" then
        return kbpages.showGenericHomeMenu(plugin, grid)
    elseif src == "webdav" then
        return kbpages.showWebdavHomeMenu(plugin, grid)
    end
    return kbpages.showHomeMenu(plugin, grid)
end

function kbpages.showHome(plugin, opts)
    if exiting then return end
    opts = opts or {}
    gated(opts, function()
        local base = opts.use_cache and kbpages._home_cache or nil
        if not base then
            kbpages._lib_cache = {}
            local busy = show_busy(T(_("正在加载%1…"), kbsettings.getShelfName()))
            local lib_feed, err = kbopds.fetchFeed(kbopds.libraries_url())
            if not lib_feed then
                close_busy(busy)
                dismiss_loading_page()
                show_error(err, _("无法读取 Kavita 资料库"))
                return
            end
            local lib_items = kbopds.parse_feed(lib_feed, "library")
            local libraries = {}
            for _, it in ipairs(lib_items) do
                if it.href then table.insert(libraries, it) end
            end

            -- 数据源：REST（可用时）/ OPDS 回退
            -- 注意：这里不能用 `_` 作丢弃变量，否则会遮蔽翻译函数 `_()`（空库分支调用时抛错）。
            local on_deck, _on_deck_total, source1 = fetch_on_deck(20)
            local recent, _recent_total, source2 = fetch_recently_added(120)
            close_busy(busy)

            -- 去重：最近添加里排除已在最近阅读中的系列
            local seen = {}
            for _, it in ipairs(on_deck) do
                local key = kbpages.seriesKeyFor(it) or (it.id and tostring(it.id))
                if key then seen[key] = true end
            end
            local dedup = {}
            for _, it in ipairs(recent) do
                local key = kbpages.seriesKeyFor(it) or (it.id and tostring(it.id))
                if not (key and seen[key]) then
                    if key then seen[key] = true end
                    dedup[#dedup + 1] = it
                end
            end
            if #on_deck == 0 and #dedup == 0 then
                base = {
                    on_deck = {},
                    recent = {},
                    libraries = libraries,
                    source = (source1 == "Kavita API" or source2 == "Kavita API") and "Kavita API" or "OPDS",
                    empty = true,
                }
            else
                base = {
                    on_deck = on_deck,
                    recent = dedup,
                    libraries = libraries,
                    source = (source1 == "Kavita API" or source2 == "Kavita API") and "Kavita API" or "OPDS",
                }
            end
            kbpages._home_cache = base
        end

        local sort_context = "home"
        local sort_options = HOME_SORTS
        local sort_mode = kbsettings.getSortMode(sort_context)
        local items, n_on, n_recent = build_home_items(base, sort_mode)
        local has_content = #items > 0
        if kbsettings.getShowStatsHome() then
            table.insert(items, 1, {
                kind = "custom",
                build = function(menu) return kbpages.buildStatsHomeWidget(menu) end,
            })
        end
        local libraries = base.libraries or {}
        local subtitle = T(_("最近阅读 %1 · 最近添加 %2"), n_on, n_recent)
        if base.source then
            subtitle = subtitle .. " · " .. base.source
        end

        local home_ambig = compute_ambiguous_titles(items)
        local grid
        local function home_stat_opts()
            return {
                ambiguous_titles = home_ambig,
                get_items = function() return grid and grid.items or items end,
            }
        end
        local function reopen(keep_scroll)
            local lf = grid and grid.local_filter or nil
            local sr = (keep_scroll and grid) and grid_scroll_ratio(grid) or nil
            if grid and not grid._closing then
                forget(grid)
                UIManager:close(grid)
            end
            kbpages.showHome(plugin, { use_cache = true, local_filter = lf, initial_scroll = sr })
        end
        if not has_content then
            items[#items + 1] = remote_empty_entry(plugin, function()
                kbpages._home_cache = nil
                reopen(false)
            end)
        end
        grid = KbGrid:new{
            title = kbsettings.getShelfName(),
            subtitle = subtitle,
            item_table = items,
            library_list = libraries,
            view_mode = kbsettings.getViewMode(),
            filter_text = _("全部资料库"),
            filter_cb = function()
                kbpages.showLibraryPicker(plugin, nil, libraries, function(lib)
                    if lib then
                        kbpages.showLibrary(plugin, grid, lib, libraries)
                    end
                end)
            end,
            search_text = _("搜索"),
            search_cb = function()
                if guardOnlineAction("search") then
                    kbpages.openKavitaSearchDialog(plugin)
                end
            end,
            enable_local_filter = true,
            sort_text = kbpages.sort_label(sort_options, sort_mode),
            sort_cb = function()
                kbpages.showSortDialog(_("书架排序"), sort_options, sort_mode, function(v)
                    kbsettings.setSortMode(sort_context, v)
                    reopen(false)
                end)
            end,
            view_text = kbpages.view_label(),
            view_cb = function()
                kbsettings.setViewMode(kbsettings.getViewMode() == "list" and "grid" or "list")
                reopen(true)
            end,
            meta_text_cb = function(e)
                if e and e.kind == "series" then
                    if e.author and e.author ~= "" then return e.author end
                    if e.pages and e.source ~= "rest" then return T(_("%1 页"), tostring(e.pages)) end
                end
                return ""
            end,
            local_count_cb = function(entry)
                return kbpages.localCount(entry.text, kbpages.seriesKeyFor(entry), home_stat_opts())
            end,
            read_progress_cb = function(entry)
                return kbpages.seriesReadInfo(entry, home_stat_opts())
            end,
            is_selectable_cb = function(entry) return entry and entry.kind == "series" end,
            download_candidate_cb = function(entry) return entry and entry.kind == "series" end,
            download_local_cb = function(g, entries) kbpages.confirmDownloadSeries(g, entries) end,
            delete_local_cb = function(g, entries) kbpages.confirmDeleteLocal(g, entries, home_stat_opts()) end,
            item_select_cb = function(g, item, cell)
                kbpages.onHomeSelect(plugin, g, item, cell, home_stat_opts())
            end,
            item_hold_cb = function(g, item)
                kbpages.showSeriesSummary(item, function()
                    if g and not g._closing then g:selectEntry(item) end
                end)
            end,
            left_button_cb = function(g)
                kbpages.showHomeMenu(plugin, g)
            end,
            pull_down_menu_cb = pull_down_menu_cb_for(plugin),
            leave_cb = function() return kbpages.showLeaveDialog() end,
            close_cb = function(g) forget(g) end,
        }
        remember(grid)
        push_view({ kind = "home", widget = grid, refresh_cb = function() reopen(false) end })
        UIManager:show(grid)
        kbpages._dev_last_grid = grid
        apply_initial_view_state(grid, opts)
        if opts.on_shown then pcall(opts.on_shown, grid) end
    end)
end

function kbpages.onHomeSelect(plugin, grid, item, cell, stat_opts)
    if item.kind == "library" then
        kbpages.showLibrary(plugin, grid, item, grid.library_list)
    elseif item.kind == "series" then
        local open_opts = { grid = grid, cell = cell, entry = item }
        if type(stat_opts) == "table" then
            open_opts.ambiguous_titles = stat_opts.ambiguous_titles
            open_opts.get_items = stat_opts.get_items
        end
        kbpages.openSeries(plugin, item, open_opts)
    end
end

local function safe_series_cover_url(series_id)
    if kbsettings.getBookSourceType() ~= "kavita" then return nil end
    if not series_id or series_id == "" then return nil end
    local server = kbsettings.getServer()
    if server == "" then return nil end
    return string.format("%s/api/image/series-cover?seriesId=%s", server, tostring(series_id))
end

local function make_divider(w, color)
    return LineWidget:new{
        dimen = Geom:new{ x = 0, y = 0, w = math.max(1, math.floor(w)), h = 1 },
        background = color or Blitbuffer.COLOR_GRAY_D,
    }
end

function kbpages.buildStatsSummaryWidget(menu, summary)
    summary = summary or kbstats.summary()
    local w = (menu and menu.layout_w or Screen:getWidth()) - px(28)
    if w < px(160) then w = px(160) end
    local pad_lr = px(14)
    local inner_w = w - pad_lr * 2 - 2

    local group = VerticalGroup:new{ align = "left" }

    -- 今日阅读
    group[#group + 1] = TextWidget:new{
        text = _("今日阅读"),
        face = Font:getFace("cfont", 13),
        bold = true,
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
    }
    group[#group + 1] = VerticalSpan:new{ width = px(2) }
    local today_row = HorizontalGroup:new{ align = "bottom" }
    today_row[#today_row + 1] = TextWidget:new{
        text = kbstats.formatMinutes(summary.today_seconds),
        face = Font:getFace("cfont", 26),
        bold = true,
    }
    if summary.daily_goal_minutes then
        today_row[#today_row + 1] = HorizontalSpan:new{ width = px(6) }
        today_row[#today_row + 1] = TextWidget:new{
            text = T(_("/ 目标 %1 分钟"), summary.daily_goal_minutes),
            face = Font:getFace("cfont", 12),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        }
    end
    group[#group + 1] = today_row
    if summary.daily_goal_minutes then
        group[#group + 1] = VerticalSpan:new{ width = px(8) }
        group[#group + 1] = ProgressWidget:new{
            width = inner_w, height = px(8),
            margin_h = 1, margin_v = 1, radius = px(4), bordersize = 1,
            bordercolor = Blitbuffer.COLOR_BLACK,
            bgcolor = Blitbuffer.COLOR_GRAY_E,
            fillcolor = Blitbuffer.COLOR_BLACK,
            percentage = (summary.today_pct or 0) / 100,
        }
    end

    -- 分隔线
    group[#group + 1] = VerticalSpan:new{ width = px(11) }
    group[#group + 1] = make_divider(inner_w, Blitbuffer.COLOR_GRAY_D)
    group[#group + 1] = VerticalSpan:new{ width = px(10) }

    -- 三列统计：连续阅读 / 本周打卡 / 今年读完
    local col_w = math.floor(inner_w / 3)
    local col_h = text_height_px(19, true) + px(3) + text_height_px(11)
    local function stat_col(value, label)
        return CenterContainer:new{
            dimen = Geom:new{ w = col_w, h = col_h },
            VerticalGroup:new{
                align = "center",
                TextWidget:new{
                    text = value,
                    face = Font:getFace("cfont", 19),
                    bold = true,
                },
                VerticalSpan:new{ width = px(3) },
                TextWidget:new{
                    text = label,
                    face = Font:getFace("cfont", 11),
                    fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                },
            },
        }
    end
    local year_value
    if summary.yearly_goal then
        year_value = T(_("%1/%2 本"), summary.year_count or 0, summary.yearly_goal)
    else
        year_value = T(_("%1 本"), summary.year_count or 0)
    end
    local stats_row = HorizontalGroup:new{
        align = "center",
        stat_col(T(_("%1 天"), summary.streak or 0), _("连续阅读")),
        stat_col(T(_("%1 天"), summary.week_active or 0), _("本周打卡")),
        stat_col(year_value, _("今年读完")),
    }
    group[#group + 1] = CenterContainer:new{
        dimen = Geom:new{ x = 0, y = 0, w = inner_w, h = col_h },
        stats_row,
    }

    -- 本周打卡圆点：高亮今日（方括号包裹，墨水屏清晰可辨）；不写死固定行高防英文窄屏裁切
    local dots = {}
    for _, d in ipairs(summary.week or {}) do
        local item_text = tostring(d.label or "") .. (d.done and " ●" or " ○")
        dots[#dots + 1] = d.is_today and ("[" .. item_text .. "]") or item_text
    end
    if #dots > 0 then
        group[#group + 1] = VerticalSpan:new{ width = px(8) }
        group[#group + 1] = make_divider(inner_w, Blitbuffer.COLOR_GRAY_E)
        group[#group + 1] = VerticalSpan:new{ width = px(6) }
        group[#group + 1] = TextBoxWidget:new{
            text = table.concat(dots, "   "),
            face = Font:getFace("cfont", 13),
            width = inner_w,
            alignment = "center",
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        }
    end
    group[#group + 1] = HorizontalSpan:new{ width = inner_w }

    local card = FrameContainer:new{
        bordersize = 1, margin = 0, radius = px(8),
        padding_top = px(13), padding_bottom = px(12),
        padding_left = pad_lr, padding_right = pad_lr,
        color = Blitbuffer.COLOR_GRAY_B,
        background = Blitbuffer.COLOR_WHITE,
        group,
    }
    return VerticalGroup:new{
        align = "center",
        VerticalSpan:new{ width = px(10) },
        card,
    }
end

function kbpages.buildStatsHomeWidget(menu)
    local summary = kbstats.summary()
    local w = (menu and menu.layout_w or Screen:getWidth()) - px(24)
    if w < px(160) then w = px(160) end
    local pad_lr = px(12)
    local inner_w = w - pad_lr * 2 - 2

    local today_label = summary.daily_goal_minutes
        and T(_("今日阅读 · 目标 %1 分钟"), summary.daily_goal_minutes)
        or _("今日阅读")
    local year_value
    if summary.yearly_goal then
        year_value = T(_("%1/%2 本"), summary.year_count or 0, summary.yearly_goal)
    else
        year_value = T(_("%1 本"), summary.year_count or 0)
    end

    local col_w = math.floor((inner_w - 2) / 3)
    local col_h = text_height_px(18, true) + px(3) + text_height_px(11)
    local function stat_col(value, label)
        return CenterContainer:new{
            dimen = Geom:new{ w = col_w, h = col_h },
            VerticalGroup:new{
                align = "center",
                TextWidget:new{
                    text = value,
                    face = Font:getFace("cfont", 18),
                    bold = true,
                },
                VerticalSpan:new{ width = px(3) },
                TextWidget:new{
                    text = label,
                    face = Font:getFace("cfont", 11),
                    fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                },
            },
        }
    end
    local function vdiv()
        return LineWidget:new{
            dimen = Geom:new{ x = 0, y = 0, w = 1, h = math.max(1, col_h - px(2)) },
            background = Blitbuffer.COLOR_GRAY_D,
        }
    end
    local row = HorizontalGroup:new{
        align = "center",
        stat_col(kbstats.formatMinutes(summary.today_seconds), today_label),
        vdiv(),
        stat_col(T(_("%1 天"), summary.streak or 0), _("连续阅读")),
        vdiv(),
        stat_col(year_value, _("今年读完")),
    }
    local body = CenterContainer:new{
        dimen = Geom:new{ x = 0, y = 0, w = inner_w, h = col_h },
        row,
    }
    local card = FrameContainer:new{
        bordersize = 1, margin = 0, radius = px(8),
        padding_top = px(10), padding_bottom = px(9),
        padding_left = pad_lr, padding_right = pad_lr,
        color = Blitbuffer.COLOR_GRAY_B,
        background = Blitbuffer.COLOR_WHITE,
        body,
    }
    return VerticalGroup:new{
        align = "center",
        VerticalSpan:new{ width = px(8) },
        card,
        VerticalSpan:new{ width = px(2) },
    }
end

function kbpages.buildStatsEmptyWidget(menu)
    local w = (menu and menu.layout_w or Screen:getWidth()) - px(28)
    if w < px(160) then w = px(160) end
    local pad_lr = px(14)
    local inner_w = w - pad_lr * 2 - 2
    local group = VerticalGroup:new{ align = "center" }
    group[#group + 1] = TextWidget:new{
        text = _("今年还没有读完的书"),
        face = Font:getFace("cfont", 15),
        bold = true,
    }
    group[#group + 1] = VerticalSpan:new{ width = px(5) }
    group[#group + 1] = TextBoxWidget:new{
        text = _("从书架打开一本书读到结尾，就会记录在这里。"),
        face = Font:getFace("cfont", 12),
        width = inner_w,
        height = math.ceil(text_height_px(12) * 1.35),
        alignment = "center",
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        bgcolor = Blitbuffer.COLOR_GRAY_E,
    }
    group[#group + 1] = HorizontalSpan:new{ width = inner_w }
    local card = FrameContainer:new{
        bordersize = 1, margin = 0, radius = px(8),
        padding_top = px(14), padding_bottom = px(12),
        padding_left = pad_lr, padding_right = pad_lr,
        color = Blitbuffer.COLOR_GRAY_D,
        background = Blitbuffer.COLOR_GRAY_E,
        group,
    }
    return VerticalGroup:new{
        align = "center",
        VerticalSpan:new{ width = px(2) },
        card,
    }
end

function kbpages.showStats(plugin, on_back, opts)
    if exiting then return end
    local old = kbpages._stats_grid
    if old and not old._closing then
        old._reopening = true
        forget(old)
        UIManager:close(old)
    end
    local summary = kbstats.summary()
    local entries = {}
    entries[#entries + 1] = {
        kind = "custom",
        build = function(menu) return kbpages.buildStatsSummaryWidget(menu, summary) end,
    }
    entries[#entries + 1] = {
        kind = "header",
        text = summary.yearly_goal
            and T(_("今年读完的图书 · %1/%2 本"), summary.year_count, summary.yearly_goal)
            or T(_("今年读完的图书 · %1 本"), summary.year_count),
    }
    if summary.year_count == 0 then
        entries[#entries + 1] = {
            kind = "custom",
            build = function(menu) return kbpages.buildStatsEmptyWidget(menu) end,
        }
    else
        for i, b in ipairs(summary.year_books) do
            entries[#entries + 1] = {
                kind = "statbook",
                text = b.title or _("未命名"),
                cover = safe_series_cover_url(b.series_id),
                _stat_index = i,
            }
        end
    end
    local grid
    grid = KbGrid:new{
        title = T(_("%1 · 阅读统计"), kbsettings.getShelfName()),
        subtitle = _("仅统计通过本插件打开的书籍"),
        item_table = entries,
        view_mode = "grid",
        hide_bottom_status = true,
        title_bar_right_icon = "back.top",
        left_button_cb = function(g)
            kbpages.showStatsMenu(plugin, g, on_back)
        end,
        pull_down_menu_cb = pull_down_menu_cb_for(plugin),
        close_cb = function(g)
            forget(g)
            if kbpages._stats_grid == g then kbpages._stats_grid = nil end
            if on_back and not g._reopening and not exiting then
                UIManager:nextTick(function()
                    if not exiting then on_back() end
                end)
            end
        end,
    }
    remember(grid)
    kbpages._stats_grid = grid
    kbpages._dev_last_grid = grid
    UIManager:show(grid)
    if not (opts and opts.skip_sync) and kbstatssync.isEnabled() and (os.time() - kbstatssync.getLastSyncAt() >= 60) then
        local my_exit = exit_seq
        UIManager:nextTick(function()
            if exiting or my_exit ~= exit_seq then return end
            local ok = pcall(kbstatssync.syncNow, kbstats, { push_self = false, push_goals = false })
            if not exiting and my_exit == exit_seq and ok and kbpages._stats_grid == grid and not grid._closing then
                kbpages.showStats(plugin, on_back, { skip_sync = true })
            end
        end)
    end
    return grid
end

function kbpages.showStatsMenu(plugin, grid, on_back)
    local summary = kbstats.summary()
    local dialog
    dialog = ButtonDialog:new{
        title = T(_("%1 · 阅读统计与目标"), kbsettings.getShelfName()),
        buttons = {
            {
                {
                    text = summary.daily_goal_minutes
                        and T(_("每日目标：%1 分钟…"), summary.daily_goal_minutes)
                        or _("每日目标：未设置…"),
                    callback = function()
                        UIManager:close(dialog)
                        if plugin and plugin.showStatsGoalDialog then
                            plugin:showStatsGoalDialog("daily", function()
                                kbpages.showStats(plugin, on_back)
                            end)
                        end
                    end,
                },
            },
            {
                {
                    text = summary.yearly_goal
                        and T(_("年度目标：%1 本…"), summary.yearly_goal)
                        or _("年度目标：未设置…"),
                    callback = function()
                        UIManager:close(dialog)
                        if plugin and plugin.showStatsGoalDialog then
                            plugin:showStatsGoalDialog("yearly", function()
                                kbpages.showStats(plugin, on_back)
                            end)
                        end
                    end,
                },
            },
            {
                {
                    text = T(_("首页显示阅读概览：%1"), kbsettings.getShowStatsHome() and _("开") or _("关")),
                    callback = function()
                        kbsettings.setShowStatsHome(not kbsettings.getShowStatsHome())
                        UIManager:close(dialog)
                        UIManager:show(InfoMessage:new{
                            text = kbsettings.getShowStatsHome() and _("首页阅读概览已开启") or _("首页阅读概览已关闭"),
                            timeout = TIMEOUT_SUCCESS,
                        })
                    end,
                },
            },
            {
                {
                    text = (function()
                        local m = kbsettings.getStatsSyncMode()
                        if m == "cloud" then return _("跨设备统计同步：云同步 WebDAV") end
                        if m == "source" then return _("跨设备统计同步：WebDAV 书源") end
                        return _("跨设备统计同步：关闭")
                    end)(),
                    callback = function()
                        UIManager:close(dialog)
                        local m = kbsettings.getStatsSyncMode()
                        local nxt = (m == "off") and "cloud" or ((m == "cloud") and "source" or "off")
                        kbsettings.setStatsSyncMode(nxt)
                        if nxt == "off" then
                            kbstatssync.clearCache()
                            UIManager:show(InfoMessage:new{ text = _("已关闭跨设备统计同步"), timeout = TIMEOUT_SUCCESS })
                        else
                            local ok, err, cnt = kbstatssync.syncNow(kbstats, { push_self = true, push_goals = true })
                            UIManager:show(InfoMessage:new{
                                text = ok and T(_("统计已同步（共 %1 台设备）"), (cnt or 0) + 1)
                                    or T(_("统计同步失败：%1"), tostring(err or "")),
                                timeout = TIMEOUT_SUCCESS,
                            })
                        end
                        kbpages.showStats(plugin, on_back, { skip_sync = true })
                    end,
                },
            },
            {
                {
                    text = _("立即同步统计"),
                    enabled = kbstatssync.isEnabled(),
                    callback = function()
                        UIManager:close(dialog)
                        local ok, err, cnt = kbstatssync.syncNow(kbstats, { push_self = true, push_goals = true })
                        UIManager:show(InfoMessage:new{
                            text = ok and T(_("统计已同步（共 %1 台设备）"), (cnt or 0) + 1)
                                or T(_("统计同步失败：%1"), tostring(err or "")),
                            timeout = TIMEOUT_SUCCESS,
                        })
                        kbpages.showStats(plugin, on_back, { skip_sync = true })
                    end,
                },
            },
            {
                {
                    text = _("已同步设备管理…"),
                    enabled = kbstatssync.isEnabled(),
                    callback = function()
                        UIManager:close(dialog)
                        local shards = kbstatssync.getCachedShards()
                        if #shards == 0 then
                            UIManager:show(InfoMessage:new{
                                text = _("暂无其他已同步设备"),
                                timeout = TIMEOUT_SUCCESS,
                            })
                            return
                        end
                        local dev_dlg
                        local dev_buttons = {}
                        for _, shard in ipairs(shards) do
                            local dev_name = tostring(shard.device or "InkStack")
                            local short_id = tostring(shard.device_id or ""):sub(1, 8)
                            local ts = tonumber(shard.updated_at) or 0
                            local ts_str = ts > 0 and os.date("%Y-%m-%d %H:%M", ts) or "-"
                            dev_buttons[#dev_buttons + 1] = {
                                {
                                    text = dev_name .. " (" .. short_id .. ") · " .. ts_str,
                                    callback = function()
                                        if dev_dlg then UIManager:close(dev_dlg) end
                                        local confirm
                                        confirm = ConfirmBox:new{
                                            text = T(_("移除设备「%1」的远端统计分片？"), dev_name),
                                            ok_text = _("移除"),
                                            ok_callback = function()
                                                UIManager:close(confirm)
                                                local ok, err = kbstatssync.removeRemoteDevice(shard.device_id)
                                                UIManager:show(InfoMessage:new{
                                                    text = ok and T(_("已移除设备：%1"), dev_name)
                                                        or T(_("移除失败：%1"), tostring(err or "")),
                                                    timeout = TIMEOUT_SUCCESS,
                                                })
                                                kbpages.showStats(plugin, on_back, { skip_sync = true })
                                            end,
                                            cancel_text = _("取消"),
                                            cancel_callback = function() UIManager:close(confirm) end,
                                        }
                                        UIManager:show(confirm)
                                    end,
                                },
                            }
                        end
                        dev_buttons[#dev_buttons + 1] = {
                            {
                                text = _("关闭"),
                                callback = function() if dev_dlg then UIManager:close(dev_dlg) end end,
                            },
                        }
                        local dev_dlg_ref
                        dev_dlg_ref = ButtonDialog:new{
                            title = _("已同步的其他设备"),
                            buttons = dev_buttons,
                        }
                        dev_dlg = dev_dlg_ref
                        UIManager:show(dev_dlg_ref)
                    end,
                },
            },
            {
                {
                    text = _("清空阅读统计"),
                    callback = function()
                        UIManager:close(dialog)
                        local confirm
                        confirm = ConfirmBox:new{
                            text = _("将清空阅读时长、连续打卡与「今年读完」记录；不影响书架、下载、进度与目标。"),
                            ok_text = _("清空"),
                            ok_callback = function()
                                UIManager:close(confirm)
                                kbstats.clearAll()
                                kbpages.showStats(plugin, on_back)
                            end,
                            cancel_text = _("取消"),
                            cancel_callback = function() UIManager:close(confirm) end,
                        }
                        UIManager:show(confirm)
                    end,
                },
            },
            {
                {
                    text = _("关闭"),
                    callback = function() UIManager:close(dialog) end,
                },
            },
        },
    }
    UIManager:show(dialog)
end

function kbpages.showHomeMenu(plugin, grid)
    local dialog
    local function reload_home()
        kbpages.closeAll()
        kbpages.showHome(plugin)
    end
    local src = kbpages._home_cache and kbpages._home_cache.source or kbapi.mode_name()
    local rows = {}
    -- 逐项追加：refresh_rows 非末位展开会被截断，不能用 { unpack(...), ... }
    for _, r in ipairs(refresh_rows(plugin, dialog, grid, reload_home)) do
        rows[#rows + 1] = r
    end
    rows[#rows + 1] = { {
        text = _("搜索…"),
        callback = function()
            UIManager:close(dialog)
            if guardOnlineAction("search") then
                kbpages.openKavitaSearchDialog(plugin)
            end
        end,
    } }
    rows[#rows + 1] = { {
        text = _("过滤当前列表…"),
        callback = function()
            UIManager:close(dialog)
            if grid and grid.openLocalFilterDialog then grid:openLocalFilterDialog() end
        end,
    } }
    rows[#rows + 1] = { {
        text = _("云同步目录…"),
        callback = function()
            UIManager:close(dialog)
            enterCloudImport(plugin)
        end,
    } }
    rows[#rows + 1] = { {
        text = _("阅读统计与目标…"),
        callback = function()
            UIManager:close(dialog)
            kbpages.showStats(plugin)
        end,
    } }
    rows[#rows + 1] = { {
        text = _("设置…"),
        callback = function()
            UIManager:close(dialog)
            plugin:showSettingsDialog(function()
                kbpages.closeAll()
                kbpages.openBookshelf(plugin)
            end)
        end,
    } }
    rows[#rows + 1] = { {
        text = _("同步说明…"),
        callback = function()
            UIManager:close(dialog)
            plugin:showKosyncHelp()
        end,
    } }
    rows[#rows + 1] = koreader_menu_row(plugin, function() if dialog then UIManager:close(dialog) end end)
    rows[#rows + 1] = { {
        text = _("关闭"),
        callback = function() UIManager:close(dialog) end,
    } }
    local buttons = source_menu_buttons(rows, grid)
    dialog = ButtonDialog:new{
        title = T(_("%1 · 数据源：%2"), kbsettings.getShelfName(), src),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

------------------------------------------------------------------------
-- 库内系列网格（服务端每页 20 个系列，按需拉取）
------------------------------------------------------------------------
function kbpages.showLibrary(plugin, parent_grid, library_item, libraries, initial_scroll, opts)
    if exiting then return end
    opts = opts or {}
    logger.dbg("KavitaBooks: showLibrary", library_item.text)
    local first_url = library_item.href
    if not first_url then
        show_error(_("缺少资料库地址"))
        return
    end
    local function page_url(sp)
        local base = first_url:gsub("([?&])pageNumber=%d+&?", "%1"):gsub("[?&]$", "")
        if base:find("?", 1, true) then
            return string.format("%s&pageNumber=%d", base, sp)
        end
        return string.format("%s?pageNumber=%d", base, sp)
    end

    local cache_key = "lib_" .. tostring(library_item.id)
    local sort_context = "library"
    local sort_options = LIBRARY_SORTS

    gated(opts, function()
        local sort_mode = kbsettings.getSortMode(sort_context)
        -- 缓存只存原始列表（与排序无关），切换排序时在本地重排，不再重新请求网络
        local cache = (opts.use_cache and kbpages._lib_cache and kbpages._lib_cache[cache_key]) or nil

        if not cache then
            local busy = show_busy(T(_("正在加载「%1」…"), library_item.text or ""))
            local lid = tostring(library_item.id)
            -- 智能排序需要全量数据 + 本地下载/阅读信号；只有 OPDS 且选择「原始顺序」时保留按需分页
            if sort_mode == "original" and not kbapi.ready() then
                local feed, err = kbopds.fetchFeed(page_url(1))
                if not feed then
                    close_busy(busy)
                    show_error(err, _("无法读取资料库"))
                    return
                end
                local list, meta = kbopds.parse_feed(feed, "series")
                local per = (meta and meta.perpage) or 20
                local first = {}
                for i, it in ipairs(list) do
                    if it.href then first[#first + 1] = it end
                end
                cache = {
                    mode = "lazy", first = first,
                    total = (meta and meta.total) or #first,
                    per = per, source = "OPDS",
                }
            else
                local raw, source
                if kbapi.ready() then
                    local all = kbapi.all_series(nil)
                    if all then
                        local filtered = {}
                        for _, it in ipairs(all) do
                            if tostring(it.library_id) == lid then filtered[#filtered + 1] = it end
                        end
                        if #filtered > 0 then
                            raw, source = filtered, "Kavita API"
                        end
                    end
                end
                if not raw then
                    -- OPDS 拉全库（每页 20），随后本地排序（REST 关闭/不可用/全量失败时的回退）
                    local all_items = {}
                    local total = 0
                    for sp = 1, 20 do
                        local feed = kbopds.fetchFeed(page_url(sp))
                        if not feed then break end
                        local list, meta = kbopds.parse_feed(feed, "series")
                        if not list or #list == 0 then break end
                        for _, it in ipairs(list) do
                            if it.href then all_items[#all_items + 1] = it end
                        end
                        total = (meta and meta.total) or total
                        if total > 0 and #all_items >= total then break end
                        if meta and #list < (meta.perpage or 20) then break end
                    end
                    if #all_items == 0 then
                        close_busy(busy)
                        show_error(_("无法读取资料库"))
                        return
                    end
                    raw, source = all_items, "OPDS"
                end
                cache = { mode = "static", items = raw, total = #raw, source = source }
            end
            close_busy(busy)
            kbpages._lib_cache = kbpages._lib_cache or {}
            kbpages._lib_cache[cache_key] = cache
        end
        logger.dbg("KavitaBooks: library feed", cache.mode, cache.source, tostring(cache.total))

        local items, count, fetch_page, api_perpage, loaded_pages
        if cache.mode == "lazy" then
            items = {}
            for i, it in ipairs(cache.first or {}) do items[i] = it end
            count = cache.total
            api_perpage = cache.per
            loaded_pages = { [1] = true }
            fetch_page = function(sp)
                local f, e = kbopds.fetchFeed(page_url(sp))
                if not f then
                    UIManager:show(InfoMessage:new{
                        text = T(_("加载失败：%1"), e or _("未知错误")),
                        timeout = TIMEOUT_ERROR,
                    })
                    return nil
                end
                local l, m = kbopds.parse_feed(f, "series")
                return l, m.total, m.perpage
            end
        else
            items = kbpages.sortEntries(cache.items, sort_mode, "series")
            count = #items
        end

        local subtitle = T(_("共 %1 个系列"), cache.total or count)
        if cache.source then subtitle = subtitle .. " · " .. cache.source end

        local grid
        local function reopen(use_cache)
            local lf = (use_cache and grid) and grid.local_filter or nil
            local sr = (use_cache and grid) and grid_scroll_ratio(grid) or nil
            if grid and not grid._closing then
                forget(grid)
                UIManager:close(grid)
            end
            kbpages.showLibrary(plugin, parent_grid, library_item, libraries, sr, {
                use_cache = use_cache,
                local_filter = lf,
            })
        end
        if #items == 0 then
            items[#items + 1] = remote_empty_entry(plugin, function()
                kbpages._lib_cache[cache_key] = nil
                reopen(false)
            end)
        end
        grid = KbGrid:new{
            title = library_item.text,
            subtitle = subtitle,
            items = items,
            count = count,
            api_perpage = api_perpage,
            loaded_pages = loaded_pages,
            fetch_page = fetch_page,
            view_mode = kbsettings.getViewMode(),
            filter_text = library_item.text or _("资料库"),
            filter_cb = function()
                kbpages.showLibraryPicker(plugin, library_item.id, libraries, function(lib)
                    if lib and tostring(lib.id) == tostring(library_item.id) then
                        return
                    end
                    forget(grid)
                    UIManager:close(grid)
                    if lib then
                        kbpages.showLibrary(plugin, parent_grid, lib, libraries)
                    elseif not parent_grid then
                        kbpages.showHome(plugin)
                    end
                end)
            end,
            search_text = _("搜索"),
            search_cb = function()
                if guardOnlineAction("search") then
                    kbpages.openKavitaSearchDialog(plugin)
                end
            end,
            enable_local_filter = true,
            sort_text = kbpages.sort_label(sort_options, sort_mode),
            sort_cb = function()
                kbpages.showSortDialog(_("资料库排序"), sort_options, sort_mode, function(v)
                    kbsettings.setSortMode(sort_context, v)
                    -- 按需分页（lazy）缓存只含第一页且与排序无关：换排序后必须丢弃缓存并重新拉全量，
                    -- 否则 reopen(true) 继续命中旧缓存，排序会静默失效。
                    if cache and cache.mode == "lazy" then
                        kbpages._lib_cache[cache_key] = nil
                    end
                    reopen(false)
                end)
            end,
            view_text = kbpages.view_label(),
            view_cb = function()
                kbsettings.setViewMode(kbsettings.getViewMode() == "list" and "grid" or "list")
                reopen(true)
            end,
            title_bar_left_icon = "appbar.menu",
            title_bar_right_icon = "back.top",
            left_button_cb = function(g) kbpages.openSourceMenu(plugin, g) end,
            pull_down_menu_cb = pull_down_menu_cb_for(plugin),
            close_cb = function(g) forget(g) end,
            local_count_cb = function(entry)
                return kbpages.localCount(entry.text, kbpages.seriesKeyFor(entry), {
                    get_items = function() return grid and grid.items end,
                })
            end,
            read_progress_cb = function(entry)
                return kbpages.seriesReadInfo(entry, {
                    get_items = function() return grid and grid.items end,
                })
            end,
            meta_text_cb = function(e)
                if e.author and e.author ~= "" then return e.author end
                if e.pages and e.source ~= "rest" then return T(_("%1 页"), tostring(e.pages)) end
                return ""
            end,
            is_selectable_cb = function(entry) return entry and entry.kind == "series" end,
            download_candidate_cb = function(entry) return entry and entry.kind == "series" end,
            download_local_cb = function(g, entries) kbpages.confirmDownloadSeries(g, entries) end,
            delete_local_cb = function(g, entries)
                kbpages.confirmDeleteLocal(g, entries, {
                    get_items = function() return g and g.items end,
                })
            end,
            item_select_cb = function(g, item, cell)
                kbpages.openSeries(plugin, item, {
                    grid = g,
                    cell = cell,
                    entry = item,
                    get_items = function() return g and g.items end,
                })
            end,
            item_hold_cb = function(g, item)
                kbpages.showSeriesSummary(item, function()
                    if g and not g._closing then g:selectEntry(item) end
                end)
            end,
        }
        kbpages._dev_last_grid = grid
        remember(grid)
        push_view({ kind = "library", widget = grid, library = library_item, libraries = libraries, refresh_cb = function() reopen(false) end })
        UIManager:show(grid)
        apply_initial_view_state(grid, { local_filter = opts.local_filter, initial_scroll = initial_scroll })
        if plugin._dev_select_n then
            local n = plugin._dev_select_n
            plugin._dev_select_n = nil
            UIManager:nextTick(function()
                if grid and not grid._closing then
                    grid:setSelectionMode(true)
                    grid:selectFirstN(n)
                end
            end)
        end
        if opts.on_shown then pcall(opts.on_shown, grid) end
    end)
end

function kbpages.showSeriesSummary(item, on_multi_select)
    local lines = {}
    if item.author and item.author ~= "" then
        table.insert(lines, _("作者：") .. item.author)
    end
    if item.labels and #item.labels > 0 then
        table.insert(lines, _("分类：") .. table.concat(item.labels, " / "))
    end
    if item.summary and item.summary ~= "" then
        table.insert(lines, "")
        table.insert(lines, item.summary)
    end
    if #lines == 0 then
        lines = { _("暂无简介") }
    end
    local viewer
    local buttons_table
    if on_multi_select then
        buttons_table = {
            {
                {
                    text = _("多选"),
                    callback = function()
                        viewer:onClose()
                        on_multi_select()
                    end,
                },
                {
                    text = _("关闭"),
                    callback = function()
                        viewer:onClose()
                    end,
                },
            },
        }
    end
    viewer = TextViewer:new{
        title = item.text or _("系列简介"),
        text = table.concat(lines, "\n"),
        buttons_table = buttons_table,
    }
    UIManager:show(viewer)
end

------------------------------------------------------------------------
-- 系列卷册
------------------------------------------------------------------------
function kbpages.openSeries(plugin, series_item, opts)
    if exiting then return end
    local url = series_item.href or kbopds.series_url(series_item.id)
    if not url then
        show_error(_("缺少系列地址"))
        return
    end
    if not guardOnlineAction("remote_browse") then return end
    run_connected(function()
        local busy = show_busy(T(_("正在加载「%1」…"), series_item.text or ""))
        local feed, err = kbopds.fetchFeed(url)
        close_busy(busy)
        if not feed then
            show_error(err, _("无法读取系列"))
            return
        end
        local books = kbopds.parse_feed(feed, "book")
        local valid = {}
        for _, b in ipairs(books) do
            if b.download_url then
                table.insert(valid, b)
            end
        end
        -- 空系列 / 单卷系列都进入卷册页：页内主按钮即可打开，空态卡片提供「重新加载 / 设置」出口
        local title = series_item.text or _("系列")
        local skey = kbpages.seriesKeyFor(series_item, opts)
        kbpages.showSeriesMenu(plugin, title, series_item, valid, opts)
    end)
end

-- 卷册列表/网格副信息。列表模式下信息挤在同一行，过长会把卷号标题挤成省略号：
-- 当「状态 + 格式 + 大小 + 进度 + 已下载」超过 3 段或 28 字符时，列表用精简版（去掉格式/大小），
-- 网格与其它场景仍用完整版（meta_text）。
local function series_entry_meta(e)
    local b = e.book or {}
    local status
    if b.is_continue then
        status = _("继续阅读")
    elseif b.progress == "reading" then
        status = _("阅读中")
    elseif b.progress == "done" then
        status = _("已读完")
    end
    local plabel
    local ratio = e._read_ratio
    if ratio and ratio >= 0.005 then
        plabel = kbpages.progressLabel(ratio)
        if plabel and ratio >= 0.995 and status == _("已读完") then
            plabel = nil
        end
    end
    local downloaded = kbpages.isValidLocalFile(e.local_path)
    local has_update = downloaded and e.has_update
    local function build(with_details)
        local parts = {}
        if status then parts[#parts + 1] = status end
        if with_details then
            if b.format then parts[#parts + 1] = b.format end
            if b.size then parts[#parts + 1] = b.size end
        end
        if plabel then parts[#parts + 1] = plabel end
        if has_update then
            parts[#parts + 1] = _("有更新")
        elseif downloaded then
            parts[#parts + 1] = _("已下载")
        end
        return table.concat(parts, " · ")
    end
    local full = build(true)
    local parts_count = (status and 1 or 0) + (b.format and 1 or 0) + (b.size and 1 or 0)
        + (plabel and 1 or 0) + (downloaded and 1 or 0)
    local compact = full
    if parts_count > 3 or #util.splitToChars(full) > 28 then
        compact = build(false)
    end
    return full, compact
end

function kbpages.showSeriesMenu(plugin, title, series_item, books, opts)
    if exiting then return end
    opts = opts or {}
    local skey = kbpages.seriesKeyFor(series_item, opts)
    local sort_context = "series"
    local sort_options = SERIES_SORTS
    local sort_mode = kbsettings.getSortMode(sort_context)
    local view_mode = kbsettings.getViewMode()

    -- 卷册显示名：去掉与系列名重复的前缀（如 "citrus～柑橘味香气～ - 1 话" → "1 话"），避免网格标题被截断后分不清卷号
    local function display_title(raw)
        local rest = chapter_display_title(title, raw)
        if rest ~= "" then return rest end
        return raw
    end

    -- 先构造条目（含本地路径），再按统一排序器排序（默认智能排序：继续阅读置顶 + 已下载/已读优先）
    local entries = {}
    for i, b in ipairs(books) do
        local _, target_path = kbpages.bookPath(title, b, skey)
        local existing_path = kbpages.resolveExistingBookPath(title, b, skey, opts)
        local bpath = existing_path or target_path
        local entry = {
            kind = "book",
            text = display_title(b.text),
            book = b,
            series_index = i,
            bold = b.is_continue or nil,
            local_path = bpath,
            _target_path = target_path,
            cover = b.cover,
            cover_url = b.cover,
        }
        entries[i] = entry
    end
    entries = kbpages.sortEntries(entries, sort_mode, "book")

    -- 阅读顺序始终按 Kavita 系列返回的卷册顺序，不受当前展示排序影响
    local function chapter_context_for(entry)
        if not (entry and entry.kind == "book" and entry.book) then return nil end
        return {
            series_title = title,
            series_item = series_item,
            series_id = extract_series_id(series_item),
            series_key = skey,
            books = books,
            index = entry.series_index,
            book = entry.book,
            label = entry.text,
        }
    end

    local function refresh_entry(entry)
        if not (entry and entry.kind == "book" and entry.book) then return end
        local existing_path = kbpages.resolveExistingBookPath(title, entry.book, skey, opts)
        if existing_path then
            entry.local_path = existing_path
        elseif entry._target_path then
            entry.local_path = entry._target_path
        end
        local is_local = kbpages.isValidLocalFile(entry.local_path)
        entry.book._is_local = is_local
        entry.local_count = is_local and 1 or 0
        entry.has_update = (is_local and kbfingerprint.hasRemoteUpdate(entry.local_path, entry.book)) or nil
        entry._read_ratio = kbpages.bookReadRatio(entry)
        if entry.kind == "book" and entry.book and entry.book.is_continue then
            entry.bold = true
        else
            entry.bold = nil
        end
        local m, compact_m = series_entry_meta(entry)
        entry.meta_text = m
        entry.mandatory = compact_m
    end

    for _, e in ipairs(entries) do
        refresh_entry(e)
        if e.kind == "book" then
            e.callback = function()
                kbpages.downloadAndOpen(plugin, title, e.book, {
                    grid = opts.grid, cell = opts.cell, entry = opts.entry,
                    series_key = skey, ambiguous_titles = opts.ambiguous_titles, get_items = opts.get_items,
                    book_entry = e,
                    chapter_context = chapter_context_for(e),
                })
            end
        end
    end

    -- 前向声明：空态行回调在控件与 reopen 定义前构造，统一捕获这些 upvalue
    local page
    local reopen

    local list_entries = {}
    if #entries == 0 then
        -- 列表视图不渲染 custom build 卡片：用普通文本行作为空态提示 + 重新加载 / 设置… 出口
        list_entries[#list_entries + 1] = {
            kind = "book",
            text = _("这个系列里没有可下载的文件"),
            _continue_jump = true,
        }
        list_entries[#list_entries + 1] = {
            kind = "book",
            text = _("重新加载"),
            _continue_jump = true,
            callback = function() reopen() end,
        }
        list_entries[#list_entries + 1] = {
            kind = "book",
            text = _("设置…"),
            _continue_jump = true,
            callback = function()
                if plugin and plugin.showSettingsDialog then
                    plugin:showSettingsDialog(function()
                        kbpages.closeAll()
                        kbpages.openBookshelf(plugin)
                    end)
                end
            end,
        }
    else
        for _, e in ipairs(entries) do list_entries[#list_entries + 1] = e end
    end

    local function refresh_parent_grid()
        if opts.grid and opts.grid.refreshLocalStatus then
            opts.grid:refreshLocalStatus()
        end
    end

    function reopen()
        local keep_page = page and page.onGotoPage and page.page or nil
        local keep_scroll = (page and not page.onGotoPage) and grid_scroll_ratio(page) or nil
        if page and not page._closing then
            forget(page)
            UIManager:close(page)
        end
        local next_opts = {}
        for k, v in pairs(opts) do next_opts[k] = v end
        next_opts.initial_page = keep_page
        next_opts.initial_scroll = keep_scroll
        kbpages.showSeriesMenu(plugin, title, series_item, books, next_opts)
    end
    if #entries == 0 then
        -- 空态卡片仅网格视图渲染；列表视图的普通空态行已在 list_entries 中构造
        local empty_entry = remote_empty_entry(plugin, function() reopen() end)
        entries[#entries + 1] = empty_entry
    end
    local function show_volume_hold_menu(holder, item, is_list_menu)
        if holder.selection_mode or not (item and item.book) then
            return true
        end
        local local_path = item.local_path
        local is_local = local_path and util.pathExists(local_path) or false
        local dialog
        local function launch(force)
            UIManager:close(dialog)
            kbpages.downloadAndOpen(plugin, title, item.book, {
                force = force or nil, grid = opts.grid, cell = opts.cell, entry = opts.entry,
                series_key = skey, ambiguous_titles = opts.ambiguous_titles, get_items = opts.get_items,
                book_entry = item, chapter_context = chapter_context_for(item),
            })
        end
        local buttons = {
            {
                {
                    text = _("多选"),
                    callback = function()
                        UIManager:close(dialog)
                        if is_list_menu then
                            holder:setSelectionMode(true, item)
                        else
                            holder:selectEntry(item)
                        end
                    end,
                },
            },
        }
        if is_local then
            -- 已下载：打开 / 重新下载并打开 / 删除本地文件；不再重复出现「下载并打开」
            buttons[#buttons + 1] = {
                { text = _("打开"), callback = function() launch(false) end },
            }
            buttons[#buttons + 1] = {
                { text = _("重新下载并打开"), callback = function() launch(true) end },
            }
            table.insert(buttons, {
                {
                    text = _("删除本地文件"),
                    callback = function()
                        UIManager:close(dialog)
                        -- 删除不可恢复：与多选删除一致，先二次确认，确认后才删
                        local confirm_dlg
                        confirm_dlg = ConfirmBox:new{
                            text = T(_("删除《%1》的本地文件？阅读进度与书签会保留，不影响远端服务器。"), item.text),
                            ok_text = _("删除"),
                            ok_callback = function()
                                UIManager:close(confirm_dlg)
                                local ok_rm = kbpages.deleteLocalBook(local_path)
                                refresh_entry(item)
                                if is_list_menu then
                                    holder:refreshRows()
                                elseif holder.refreshLocalStatus then
                                    holder:refreshLocalStatus()
                                end
                                refresh_parent_grid()
                                UIManager:show(InfoMessage:new{
                                    text = ok_rm and _("已删除本地文件") or _("删除失败"),
                                    timeout = 2,
                                })
                            end,
                            cancel_text = _("取消"),
                            cancel_callback = function()
                                UIManager:close(confirm_dlg)
                            end,
                        }
                        UIManager:show(confirm_dlg)
                    end,
                },
            })
        else
            buttons[#buttons + 1] = {
                { text = _("下载并打开"), callback = function() launch(false) end },
            }
        end
        table.insert(buttons, {
            {
                text = _("取消"),
                callback = function() UIManager:close(dialog) end,
            },
        })
        local title_text = is_local and (item.text .. " · " .. _("已下载")) or item.text
        dialog = ButtonDialog:new{
            title = title_text,
            buttons = buttons,
        }
        UIManager:show(dialog)
        return true
    end
    local function sort_cb()
        kbpages.showSortDialog(_("卷册排序"), sort_options, sort_mode, function(v)
            kbsettings.setSortMode(sort_context, v)
            reopen()
        end, _("智能排序：在读卷册置顶，已下载 / 已读优先"))
    end
    local function view_cb()
        kbsettings.setViewMode(kbsettings.getViewMode() == "list" and "grid" or "list")
        reopen()
    end

    if view_mode == "list" then
        local menu
        menu = KbGrid.KbListMenu:new{
            title = title,
            subtitle = T(_("共 %1 项"), #books),
            item_table = list_entries,
            is_popout = false,
            is_borderless = true,
            title_bar_fm_style = true,
            title_bar_left_icon = "appbar.menu",
            title_bar_right_icon = "back.top",
            cover_mode = true,
            sort_text = kbpages.sort_label(sort_options, sort_mode),
            sort_cb = sort_cb,
            view_text = kbpages.view_label(),
            view_cb = view_cb,
            pull_down_menu_cb = pull_down_menu_cb_for(plugin),
        }
        menu.sel_download_cb = function(m)
            local sel = {}
            for _, e in ipairs(m.item_table) do
                if not e._continue_jump and m.sel_selected and m.sel_selected[e] then
                    sel[#sel + 1] = e
                end
            end
            kbpages.confirmDownloadVolumes(m, sel, title, function()
                if not m._closing then
                    for _, e in ipairs(m.item_table) do refresh_entry(e) end
                    m:refreshRows()
                end
                refresh_parent_grid()
            end, skey, opts)
        end
        menu.sel_delete_cb = function(m)
            local sel = {}
            for _, e in ipairs(m.item_table) do
                if not e._continue_jump and m.sel_selected and m.sel_selected[e] then
                    sel[#sel + 1] = e
                end
            end
            kbpages.confirmDeleteVolumes(m, sel, function(removed)
                for _, e in ipairs(m.item_table) do refresh_entry(e) end
                m:refreshRows()
                refresh_parent_grid()
            end)
        end
        if plugin._dev_list_page then
            local p = plugin._dev_list_page
            plugin._dev_list_page = nil
            UIManager:nextTick(function() menu:onGotoPage(p) end)
        end
        menu.onLeftButtonTap = function()
            if menu.selection_mode then
                menu:setSelectionMode(false)
                return
            end
            kbpages.openSourceMenu(plugin, menu)
        end
        menu.onMenuHold = function(m, item)
            return show_volume_hold_menu(m, item, true)
        end
        menu.close_callback = function() forget(menu) end
        page = menu
        remember(menu)
        push_view({ kind = "series", widget = menu, title = title, series_item = series_item, books = books, refresh_cb = reopen })
        kbpages._dev_last_menu = menu
        UIManager:show(menu)
        if opts.initial_page and tonumber(opts.initial_page) and tonumber(opts.initial_page) > 1 then
            local target_page = tonumber(opts.initial_page)
            UIManager:nextTick(function()
                if not menu._closing and menu.onGotoPage then
                    menu:onGotoPage(target_page)
                end
            end)
        end
        if opts.on_shown then pcall(opts.on_shown, menu) end
        return
    end

    -- 封面网格视图（卷册封面懒加载）
    local grid
    grid = KbGrid:new{
        title = title,
        subtitle = T(_("共 %1 项"), #books),
        item_table = entries,
        view_mode = "grid",
        enable_local_filter = #books >= 20,
        sort_text = kbpages.sort_label(sort_options, sort_mode),
        sort_cb = sort_cb,
        view_text = kbpages.view_label(),
        view_cb = view_cb,
        is_selectable_cb = function(e) return e and e.kind == "book" end,
        download_candidate_cb = function(e)
            return e and e.kind == "book" and not kbpages.isValidLocalFile(e.local_path)
        end,
        download_local_cb = function(g, sel)
            kbpages.confirmDownloadVolumes(g, sel, title, function()
                for _, e in ipairs(entries) do refresh_entry(e) end
                if g and g.refreshLocalStatus then g:refreshLocalStatus() end
                refresh_parent_grid()
            end, skey, opts)
        end,
        local_count_cb = function(e)
            if e.kind == "book" then
                return kbpages.isValidLocalFile(e.local_path) and 1 or 0
            end
            return 0
        end,
        read_progress_cb = function(e)
            if e.kind == "book" then
                return kbpages.bookReadRatio(e)
            end
            return nil
        end,
        meta_text_cb = function(e) return e.meta_text or series_entry_meta(e) end,
        delete_local_cb = function(g, sel)
            kbpages.confirmDeleteVolumes(g, sel, function(removed)
                for _, e in ipairs(entries) do refresh_entry(e) end
                if g and g.refreshLocalStatus then g:refreshLocalStatus() end
                refresh_parent_grid()
            end)
        end,
        item_select_cb = function(g, item, cell)
            kbpages.downloadAndOpen(plugin, title, item.book, {
                grid = opts.grid, cell = opts.cell, entry = opts.entry,
                series_key = skey, ambiguous_titles = opts.ambiguous_titles, get_items = opts.get_items,
                book_entry = item, book_cell = cell, book_grid = g,
                chapter_context = chapter_context_for(item),
            })
        end,
        item_hold_cb = function(g, item)
            show_volume_hold_menu(g, item, false)
        end,
        title_bar_left_icon = "appbar.menu",
        title_bar_right_icon = "back.top",
        left_button_cb = function(g) kbpages.openSourceMenu(plugin, g) end,
        pull_down_menu_cb = pull_down_menu_cb_for(plugin),
        close_cb = function(g) forget(g) end,
    }
    page = grid
    remember(grid)
    push_view({ kind = "series", widget = grid, title = title, series_item = series_item, books = books, refresh_cb = reopen })
    if plugin._dev_list_page then
        plugin._dev_list_page = nil
    end
    kbpages._dev_last_grid = grid
    UIManager:show(grid)
    if opts.initial_scroll and opts.initial_scroll > 0 then
        UIManager:nextTick(function()
            if not grid._closing and grid.scroll then
                grid.scroll:scrollToRatio(nil, opts.initial_scroll)
            end
        end)
    end
    if opts.on_shown then pcall(opts.on_shown, grid) end
end

------------------------------------------------------------------------
-- 下载并打开
------------------------------------------------------------------------
function kbpages.bookPath(series_title, book, series_key)
    local skey = series_key
    if type(skey) == "table" then
        skey = skey.series_key
    elseif skey == nil and type(book) == "table" and book.series_key ~= nil then
        skey = book.series_key
    end
    if book and book.webdav then
        local root = kbsettings.getDownloadDir()
        local dir = root
        local rel = tostring(book.webdav_dir or ""):gsub("^/+", ""):gsub("/+$", "")
        local depth = 0
        for seg in rel:gmatch("[^/]+") do
            depth = depth + 1
            if depth <= 4 then
                dir = dir .. "/" .. safe_component(seg, "WebDAV", 100)
            end
        end
        local ext = tostring(book.ext or book.format or "epub"):lower():gsub("[^%w]", "")
        if ext == "" then ext = "epub" end
        local raw = book.filename
        if not raw or raw == "" then
            raw = (book.title or book.text or "book") .. "." .. ext
        end
        local fname = kbdownload.sanitizeFilename(raw, ext)
        if fname:match("%.part$") or fname:match("%.tmp$") then fname = fname .. "_" end
        return dir, dir .. "/" .. fname
    end
    if book and book.generic_opds then
        local dir = kbpages.seriesDir(series_title, skey)
        local ext = tostring(book.ext or book.format or "epub"):lower():gsub("[^%w]", "")
        if ext == "" then ext = "epub" end
        local raw = book.filename
        if not raw or raw == "" then
            raw = (book.title or book.text or "book") .. "." .. ext
        end
        local fname = kbdownload.sanitizeFilename(raw, ext)
        if fname:match("%.part$") or fname:match("%.tmp$") then fname = fname .. "_" end
        return dir, dir .. "/" .. fname
    end
    local dir = kbpages.seriesDir(series_title, skey)
    local fname = book and book.filename
    if not fname or fname == "" then
        local ext = (book and book.format or "epub"):lower()
        fname = (book and book.text or "book") .. "." .. ext
    end
    local fallback_ext = (book and book.format or "epub"):lower():gsub("[^%w]", "")
    if fallback_ext == "" then fallback_ext = "epub" end
    local safe_fname = safe_component(fname, "book." .. fallback_ext, 200)
    -- 避免书名恰好以 .part/.tmp 结尾时被下载/清理逻辑当成临时文件（localCount 会忽略它们）
    if safe_fname:match("%.part$") or safe_fname:match("%.tmp$") then
        safe_fname = safe_fname .. "_"
    end
    return dir, dir .. "/" .. safe_fname
end

function kbpages.downloadAndOpen(plugin, series_title, book, opts)
    opts = opts or {}
    if book and (book.generic_opds or book.webdav) and kbpages.downloadGenericBook then
        return kbpages.downloadGenericBook(plugin, series_title, book, opts)
    end
    local skey = opts.series_key
        or (opts.chapter_context and opts.chapter_context.series_key)
        or kbpages.seriesKeyFor(opts.entry or book, opts)
    skey = kbpages.normalizeSeriesKey(skey)
    local dir, path = kbpages.bookPath(series_title, book, skey)

    if not opts.force then
        local existing = kbpages.resolveExistingBookPath(series_title, book, skey, opts)
        if existing then
            if not opts.skip_update_prompt and kbfingerprint.hasRemoteUpdate(existing, book) then
                prompt_remote_update(
                    function()
                        local next_opts = {}
                        for k, v in pairs(opts) do next_opts[k] = v end
                        next_opts.force = true
                        next_opts.skip_update_prompt = true
                        kbpages.downloadAndOpen(plugin, series_title, book, next_opts)
                    end,
                    function()
                        kbpages.openLocalFile(plugin, existing, opts)
                    end
                )
                return
            end
            logger.info("KavitaBooks: already downloaded, open directly", existing)
            kbpages.openLocalFile(plugin, existing, opts)
            return
        end
        if util.pathExists(path) then
            -- 旧版本下载收尾 bug 留下的截断文件：删掉重新下载
            logger.warn("KavitaBooks: local file invalid, re-download", path)
            os.remove(path)
        end
    end

    if exiting then return end
    -- 本机可读分支之后、联网下载之前：离线时只给轻提示
    if not guardOnlineAction("download") then return end
    run_connected(function()
        local expected = parse_size_bytes(book.size)
        local toast = show_progress_toast(T(_("正在下载：%1"), book.text or ""), expected)
        local grid = opts.grid
        local cell = opts.book_cell or opts.cell
        if not cell and grid and opts.entry and grid.cell_by_entry then
            cell = grid.cell_by_entry[opts.entry]
        end
        -- 仅测试钩子（devAuto）使用：下载开始若干秒后自动触发同一取消路径
        local kbdlg = require("kbdlg")
        local cancel_after = opts.cancel_after
        local started = socket.gettime()
        local last_ui = -1
        local dev_dumped = false
        local on_poll = function()
            if cancel_after and not toast.cancelled and (socket.gettime() - started) >= cancel_after then
                toast:cancel()
                return false
            end
            if kbdlg.drainInputForCancel(toast) then return false end
        end
        local on_progress = function(written)
            -- 下载是同步阻塞调用：先排空输入队列再刷新进度，避免取消点击被重绘拖延
            if kbdlg.drainInputForCancel(toast) then return false end
            if cancel_after and not toast.cancelled and (socket.gettime() - started) >= cancel_after then
                toast:cancel()
                return false
            end
            -- 进度 UI 最多每 0.5 秒刷新一次：每次刷新都要等 EPDC 扫描完成，回调过频会拖慢下载。
            local now = socket.gettime()
            local need_dump = opts.dev_dump_at and not dev_dumped and expected and expected > 0
                and written / expected >= opts.dev_dump_at
            if (last_ui < 0 or now - last_ui >= 0.5 or need_dump) and not toast.cancelled then
                last_ui = now
                toast:setProgress(written, expected)
                if cell then
                    local ratio, pct_text
                    if expected and expected > 0 then
                        ratio = math.min(0.99, written / expected)
                        pct_text = string.format("%d%%", math.min(99, math.floor(written / expected * 100)))
                    else
                        pct_text = kbpages.humanSize(written)
                    end
                    cell:setProgress(ratio, pct_text)
                end
                UIManager:forceRePaint()
            end
            -- 测试钩子：真实下载到指定进度时截一帧
            if need_dump then
                dev_dumped = true
                wait_epdc()
                UIManager:setDirty("all", "full")
                UIManager:forceRePaint()
                pcall(function() Device.screen.bb:writePNG(opts.dev_dump_path) end)
                logger.info("KavitaBooks: devAuto dldump", opts.dev_dump_path)
            end
            if toast.cancelled then
                return false
            end
        end
        local ok, err_or_headers = kbdownload.to_file(book.download_url, path, dir, on_progress, on_poll)
        local err = (not ok) and err_or_headers or nil
        local resp_headers = ok and err_or_headers or nil
        toast:close()
        if cell then cell:clearProgress() end
        if not ok then
            -- 取消/失败后如系列目录是本次新建且为空则顺手移除，不在下载目录里留空壳
            if dir and dir ~= kbsettings.getDownloadDir() then pcall(lfs.rmdir, dir) end
            if err == "cancelled" or toast.cancelled then
                logger.info("KavitaBooks: download cancelled", path)
                UIManager:show(InfoMessage:new{
                    text = _("已取消下载"),
                    timeout = 3,
                })
                if opts.dev_dump_after then
                    UIManager:scheduleIn(0.4, function()
                        local okpng, perr = pcall(function() Device.screen.bb:writePNG(opts.dev_dump_after) end)
                        logger.info("KavitaBooks: devAuto dump", opts.dev_dump_after, tostring(okpng), tostring(perr))
                    end)
                end
                return
            end
            logger.warn("KavitaBooks: download failed", err)
            show_error(err, _("下载失败"))
            return
        end
        -- FR-26 / B-04 docHash 去重：仅限当前系列目录内，不跨系列目录复用/删除
        local kept, _hash, duplicated = kbdownload.dedupeByHash(path, dir)
        if duplicated then
            logger.info("KavitaBooks: duplicate docHash, reusing existing file", kept)
            path = kept
            if dir and dir ~= kbsettings.getDownloadDir() then pcall(lfs.rmdir, dir) end
        end
        logger.info("KavitaBooks: downloaded", path)
        local _fp_rec, hash_changed = kbfingerprint.record(path, book, resp_headers)
        if opts.book_entry then
            opts.book_entry._is_local = true
            opts.book_entry.local_path = path
            opts.book_entry.local_count = 1
            opts.book_entry.has_update = nil
            local m, cm = series_entry_meta(opts.book_entry)
            opts.book_entry.meta_text = m
            opts.book_entry.mandatory = cm
            if cell then cell:setLocalCount(1, false) end
            if opts.book_grid and opts.book_grid.refreshLocalStatus then
                opts.book_grid:refreshLocalStatus()
            end
            if grid and grid.refreshLocalStatus then
                grid:refreshLocalStatus()
            end
        elseif cell then
            cell:setLocalCount(kbpages.localCount(series_title, skey, opts))
        elseif grid and grid.refreshLocalStatus then
            grid:refreshLocalStatus()
        end
        if hash_changed then notify_hash_changed() end
        kbpages.openLocalFile(plugin, path, opts)
    end)
end

function kbpages.openLocalFile(plugin, path, opts)
    if exiting then return end
    opts = opts or {}
    -- 打开书籍即离开离线书架页：在途的后台联网探测回调失效，避免读者上方被强行重开书架
    offline_probe_seq = offline_probe_seq + 1
    local old_session = reading_session
    local ctx = opts.chapter_context
    if ctx and ctx.book then
        reading_session = {
            series_title = ctx.series_title,
            series_item = ctx.series_item,
            series_id = ctx.series_id or extract_series_id(ctx.series_item),
            series_key = ctx.series_key or kbpages.seriesKeyFor(ctx.series_item, ctx),
            books = ctx.books or {},
            index = tonumber(ctx.index),
            book = ctx.book,
            label = ctx.label or chapter_display_title(ctx.series_title, ctx.book.text),
            path = path,
            generic_opds = ctx.generic_opds and true or nil,
            feed_url = ctx.feed_url,
            feed_title = ctx.feed_title,
            webdav = ctx.webdav and true or nil,
            webdav_dir = ctx.webdav_dir,
        }
        persist_reading_session()
    else
        reading_session = nil
    end
    local ui = plugin and plugin.ui
    if not ui then
        logger.warn("KavitaBooks: no ui to open file")
        kbpages.clearReturnState()
        reading_session = nil
        return
    end
    if opts.preserve_return and return_state then
        -- 同一本书内切换到下一话：沿用最初的书架页面栈，只更新当前文档路径
        local prev_file, prev_opened = return_state.file, return_state.opened
        return_state.file = path
        return_state.opened = false
        logger.info("KavitaBooks: chapter switch keeps return snapshot", tostring(path))
        local ok, err = pcall(function()
            if ui.document then
                ui:switchDocument(path)
            else
                ui:openFile(path)
            end
        end)
        if not ok then
            reading_session = old_session
            -- 切换失败：return_state 一并回滚，关闭旧话仍能按原快照返回书架
            return_state.file = prev_file
            return_state.opened = prev_opened
            logger.warn("KavitaBooks: switch chapter failed", tostring(err))
            show_error(err, _("无法打开下一话"))
        end
        return
    end

    kbpages.beginOpeningBook(plugin, path)

    -- 若上一次打开还在等待结果，作废它的 watcher
    if pending_open then
        pending_open.token = -1
    end
    pending_open_seq = pending_open_seq + 1
    local token = pending_open_seq
    pending_open = { token = token, path = path }

    local function abort_open(reason)
        if pending_open and pending_open.token == token then
            pending_open = nil
        end
        kbpages.clearReturnState()
        if reading_session and reading_session.path == path then
            reading_session = old_session
        end
        logger.warn("KavitaBooks: open failed, stay on bookshelf", tostring(reason))
    end

    local function close_pages_when_reader_ready(tries)
        if exiting then return end
        if not pending_open or pending_open.token ~= token then return end
        local ok_rui, RUI = pcall(require, "apps/reader/readerui")
        local rui = ok_rui and RUI and RUI.instance
        if rui and rui.document then
            local okf, df = pcall(function() return rui.document.file end)
            if okf and df == path then
                pending_open = nil
                -- 此时 ReaderUI 已全屏显示在书架之上，再关闭下面的页面就不会露出 SimpleUI
                logger.info("KavitaBooks: reader ready, closing bookshelf behind reader", tostring(path))
                kbpages.closeAll()
                return
            end
        end
        if tries <= 0 then
            -- 已发出 ShowingReader（FileManager 因打开阅读器而关闭）时，阅读器可能还停在密码/恢复元数据等交互；
            -- 继续等就绪后再关书架，避免放弃后书架页一直压在 ReaderUI 下面、退出时反而冒出来。
            local ok_fm, FM = pcall(require, "apps/filemanager/filemanager")
            local fm = ok_fm and FM and FM.instance
            if not fm and pending_open then
                local extended = pending_open.extended_wait or 0
                if extended < 240 then -- 最多再等约 60 秒
                    pending_open.extended_wait = extended + 1
                    UIManager:scheduleIn(0.25, function() close_pages_when_reader_ready(0) end)
                    return
                end
            end
            abort_open("reader did not appear")
            return
        end
        UIManager:scheduleIn(0.1, function() close_pages_when_reader_ready(tries - 1) end)
    end

    UIManager:nextTick(function()
        if not pending_open or pending_open.token ~= token then return end
        local ok, err = pcall(function()
            if ui.document then
                ui:switchDocument(path)
            else
                ui:openFile(path)
            end
        end)
        if not ok then
            abort_open(err)
            show_error(err, _("无法打开书籍"))
            return
        end
        close_pages_when_reader_ready(150)
    end)
end

-- 开发/自动化测试用：按分号分隔的动作序列直接进入某页 / 截图 / 操作
-- 实现已拆至 kbdevauto.lua（P3-03）；仅 KAVITA_DEV_AUTO/DEV_AUTOSHOW 触发时按需 require，
-- 严禁在顶层 require，保证生产包剔除 kbdevauto.lua 后零运行时报错。
function kbpages.devAuto(plugin, action)
    return require("kbdevauto").run(kbpages, plugin, action, {
        show_error = show_error,
        show_progress_toast = show_progress_toast,
        showWebdavHome = showWebdavHome,
        showCloudImport = showCloudImport,
        wait_epdc = wait_epdc,
        end_prompt_action = function(name)
            if end_prompt_actions and end_prompt_actions[name] then
                end_prompt_actions[name]()
                return true
            end
            return false
        end,
    })
end

return kbpages