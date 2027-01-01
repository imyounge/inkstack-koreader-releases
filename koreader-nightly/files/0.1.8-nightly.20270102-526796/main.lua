--[[--
墨栈 InkStack — KOReader 多后端书架插件（Kavita / 通用 OPDS / WebDAV + kosync 进度 + 云端导入），封面网格，点开自动下载并打开阅读。
路线 A：只用官方插件入口（addToMainMenu / Dispatcher / ReaderUI），不改 KOReader 内核。
--]]--

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local NetworkMgr = require("ui/network/manager")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local socket = require("socket")
local util = require("util")
local i18n = require("kbi18n")
local _ = i18n._
local T = i18n.T

local kbapi = require("kbapi")
local kbcover = require("kbcover")
local kbgopds = require("kbgopds")
local kbopds = require("kbopds")
local kbpages = require("kbpages")
local kbsettings = require("kbsettings")
local kbstats = require("kbstats")
local kbstatssync = require("kbstatssync")
local kbupdate = require("kbupdate")
local kbwebdav = require("kbwebdav")
local kbwebdavsync = require("kbwebdavsync")
local kboffline = require("kboffline")

local PLUGIN_VERSION = "0.1.8-nightly.20270102"
-- 清单 version_code 单调递增，与 0.x 版本号数字无关；比较升级优先看该整数。
local PLUGIN_VERSION_CODE = 526796

-- 提示时长口径：成功 / 轻提示 2–3s；错误 / 失败（带具体原因）≥6s
local TIMEOUT_SUCCESS = 3
local TIMEOUT_ERROR = 6

local TAB_ICON_NAME = "kavita_bookshelf"

-- 将自定义顶栏图标复制到 KOReader 数据目录的 icons/ 下（IconWidget 只从该目录和内置图标目录加载）
local function installTabIcon(plugin_path)
    if not plugin_path or plugin_path == "" then return false end
    local ok, res = pcall(function()
        local icons_dir = DataStorage:getDataDir() .. "/icons"
        local src_path = plugin_path .. "/icons/" .. TAB_ICON_NAME .. ".svg"
        local dst_path = icons_dir .. "/" .. TAB_ICON_NAME .. ".svg"
        local src = io.open(src_path, "rb")
        if not src then return false end
        local content = src:read("*a")
        src:close()
        if not content or #content == 0 then return false end
        local existing = io.open(dst_path, "rb")
        if existing then
            local old = existing:read("*a")
            existing:close()
            if old == content then return true end
        end
        if lfs.attributes(icons_dir, "mode") ~= "directory" then lfs.mkdir(icons_dir) end
        -- 先写临时文件再原子替换，避免更新/断电时留下半截 SVG
        local tmp_path = dst_path .. ".tmp"
        local dst = io.open(tmp_path, "wb")
        if not dst then return false end
        local wok = dst:write(content)
        dst:close()
        if not wok then util.removeFile(tmp_path); return false end
        local renamed = os.rename(tmp_path, dst_path)
        if not renamed then
            os.remove(dst_path)
            renamed = os.rename(tmp_path, dst_path)
        end
        if not renamed then util.removeFile(tmp_path); return false end
        return true
    end)
    return ok and res and true or false
end

local KavitaBooks = WidgetContainer:extend{
    name = "kavitabooks",
    is_doc_only = false,
}

function KavitaBooks:getPluginVersion()
    return PLUGIN_VERSION
end

function KavitaBooks:getPluginVersionCode()
    return PLUGIN_VERSION_CODE
end

function KavitaBooks:onDispatcherRegisterActions()
    Dispatcher:registerAction("kavitabooks_show", {
        category = "none",
        event = "ShowKavitaBookshelf",
        title = _("墨栈 InkStack"),
        filemanager = true,
    })
end

local SIMPLEUI_START_WITH_HOME = "homescreen_simpleui"

-- SimpleUI 首次运行会把 G_reader_settings.start_with 设为 homescreen_simpleui，
-- 并在 FileManager.onShow 后 defer 打开自己的主页；若墨栈也自动打开书架，后入栈的墨栈会被盖住。
local function simpleui_startup_conflict_active()
    if not kbsettings.getAutoOpenOnStartup() then return false end
    local grs = rawget(_G, "G_reader_settings")
    if not grs or type(grs.readSetting) ~= "function" then return false end
    local ok_sw, start_with = pcall(grs.readSetting, grs, "start_with")
    if not ok_sw or start_with ~= SIMPLEUI_START_WITH_HOME then return false end
    -- SimpleUI 未安装 / 被 KOReader 禁用时不会加载 infra/sui_config；插件内关闭时检查 simpleui_enabled。
    if not package.loaded["infra/sui_config"] then return false end
    local store = package.loaded["infra/sui_store"]
    if store and type(store.get) == "function" then
        local ok_en, enabled = pcall(store.get, store, "simpleui_enabled")
        if ok_en and enabled == false then return false end
    end
    return true
end

local function simpleui_homescreen_on_stack()
    local stack = UIManager._window_stack
    if type(stack) ~= "table" then return false end
    for i = 1, #stack do
        local w = stack[i] and stack[i].widget
        if w and w.name == "homescreen" then return true end
    end
    return false
end

local function top_widget_is_kavita_bookshelf()
    local stack = UIManager._window_stack
    local top = type(stack) == "table" and stack[#stack] and stack[#stack].widget
    return top and top.name == "kavita_scroll_grid" or false
end

-- 启动延迟回调执行时确认当前 FileManager 仍是本插件所属且未在退出/关闭中，
-- 避免用户已点退出 KOReader 后，延迟到时又把墨栈书架页打开在空窗口栈上阻止退出。
local function startup_bookshelf_allowed(plugin)
    if kbpages.isExiting and kbpages.isExiting() then return false end
    if not plugin or not plugin.ui or plugin.ui.document then return false end
    local ok_fm, FM = pcall(require, "apps/filemanager/filemanager")
    local fm = ok_fm and FM and FM.instance
    if not fm or fm ~= plugin.ui then return false end
    if fm.tearing_down or fm._closing then return false end
    return true
end

-- 外部以「目录路径」作为启动参数打开 KOReader（如「打开文件夹」意图 / 命令行 koreader /path/to/dir）时，
-- FileManager 停在该目录，此时跳过一次性自动进入墨栈，避免盖住用户指定的目录。
local function startup_launched_with_directory()
    local argv = rawget(_G, "arg")
    if type(argv) ~= "table" then return false end
    for _, a in ipairs(argv) do
        if type(a) == "string" and a ~= "" and a ~= "-" and a:sub(1, 2) ~= "--" then
            local path = a:match("^file://(.*)$") or a
            local ok_attr, mode = pcall(lfs.attributes, path, "mode")
            if ok_attr and mode == "directory" then return true end
        end
    end
    return false
end

function KavitaBooks:init()
    logger.info("KavitaBooks: init", self.ui and self.ui.document and "reader" or "filemanager")
    if self.ui and not self.ui.document and kbpages.resetExitFlag then
        kbpages.resetExitFlag()
    end
    -- 记录 ReaderUI 打开的书文件：用于区分「从 Kavita 打开的书」与用户从别处打开的另一本书
    if self.ui and self.ui.document then
        local ok_file, doc_file = pcall(function() return self.ui.document.file end)
        if ok_file and doc_file then
            pcall(function() kbpages.noteReaderDocumentOpened(doc_file) end)
        end
        self:installEndOfBookHook()
    end
    -- 启动时清理上次中断下载/封面缓存残留的 .part/.tmp（只删临时文件，不影响已下载书籍）
    pcall(function() kbpages.cleanupStaleTempFiles() end)
    -- 清理上次自更新中断留下的 .update 临时目录（只动插件目录内固定隐藏目录）
    pcall(function() kbupdate.cleanup() end)
    if installTabIcon(self.path) then
        self._tab_icon_ready = true
    end
    self:onDispatcherRegisterActions()
    if self.ui.menu and self.ui.menu.registerToMainMenu then
        self.ui.menu:registerToMainMenu(self)
    end
    -- 关书后重建的 FileManager：若有待恢复的书架快照，在首帧前直接恢复（避免闪现 KOReader 文件管理器）。
    -- 返回 true 表示新路径已接管恢复，本次 init 不再走「启动自动进入墨栈书架」分支，防止重复打开/覆盖。
    local fm_restoring = false
    if self.ui and not self.ui.document then
        local ok_rest, rest = pcall(function() return kbpages.onFileManagerPluginInit(self) end)
        fm_restoring = ok_rest and rest or false
    end
    -- 墨栈作为默认首页：KOReader 启动后的首个 FileManager 自动进入墨栈书架（每个进程一次）。
    -- 直接打开文档走 ReaderUI，不会进入此分支；首次启动 QuickStart 走 ReaderUI，不抢层。
    -- 根页选择「返回 KOReader」后本进程标记已置位，不再自动弹回插件；下次启动按设置重新判断。
    if self.ui and not self.ui.document
            and not fm_restoring
            and os.getenv("KAVITA_DEV_AUTOSHOW") ~= "1"
            and not startup_launched_with_directory()
            and not package.loaded["kavitabooks_startup_autoopen_done"]
            and kbsettings.getAutoOpenOnStartup() then
        package.loaded["kavitabooks_startup_autoopen_done"] = true
        local function startup_open_bookshelf()
            if not kbsettings.getAutoOpenOnStartup() then return end
            if not startup_bookshelf_allowed(self) then return end
            local function open_startup_bookshelf()
                if not startup_bookshelf_allowed(self) then return end
                self:showBookshelf()
                if simpleui_startup_conflict_active() then
                    UIManager:nextTick(function()
                        self:showSimpleUIConflictDialog()
                    end)
                end
            end
            if not simpleui_startup_conflict_active() then
                open_startup_bookshelf()
                return
            end
            -- 用户未处理 SimpleUI 启动主页设置时自动协调：
            -- 等 SimpleUI 主页先入栈，再把墨栈书架放上去，避免被覆盖。
            local stack_has_list = type(UIManager._window_stack) == "table"
            local function wait_for_simpleui(waited)
                if not kbsettings.getAutoOpenOnStartup() then return end
                if not startup_bookshelf_allowed(self) then return end
                local homeshown = stack_has_list and simpleui_homescreen_on_stack() or false
                local fallback_ready = (not stack_has_list) and waited >= 0.15 or false
                if homeshown or fallback_ready or waited >= 1.5 then
                    logger.info("KavitaBooks: SimpleUI startup conflict coordinated",
                        "homescreen=" .. tostring(homeshown), "waited=" .. tostring(waited))
                    open_startup_bookshelf()
                    return
                end
                UIManager:scheduleIn(0.05, function()
                    wait_for_simpleui(waited + 0.05)
                end)
            end
            wait_for_simpleui(0)
        end
        -- 下一个 UI tick 执行时所有插件（含排在本插件之后初始化的 SimpleUI）已 init 完，
        -- 此时才能按「是否真的存在启动主页冲突」判断，而不是按 SimpleUI 是否安装：
        -- 无冲突直接在首帧绘制前打开墨栈；有冲突才进入等待 SimpleUI 主页入栈的协调流程。
        UIManager:nextTick(startup_open_bookshelf)
    end
    -- 开发/自动化测试用：设置 KAVITA_DEV_AUTOSHOW=1 启动后自动打开书架（每个进程只触发一次，
    -- 避免打开书籍退出后 FileManager 重新初始化时再次触发测试序列）
    if os.getenv("KAVITA_DEV_AUTOSHOW") == "1" and not self.ui.document
            and not package.loaded["kavitabooks_dev_autoshow_started"] then
        package.loaded["kavitabooks_dev_autoshow_started"] = true
        UIManager:scheduleIn(1.5, function()
            self:showBookshelf()
        end)
        local dev_auto = os.getenv("KAVITA_DEV_AUTO")
        if dev_auto and dev_auto ~= "" then
            UIManager:scheduleIn(4.5, function()
                kbpages.devAuto(self, dev_auto)
            end)
        end
    end
end

-- KOReader 标准退出（菜单/手势/设备退出键广播 Exit）：先撤掉墨栈页面、待恢复任务与离开弹窗，
-- 避免底层 FileManager/ReaderUI 关闭后墨栈窗口仍留在 UIManager 栈里阻止退出。
function KavitaBooks:onExit()
    logger.info("KavitaBooks: exit event, closing plugin pages",
        self.ui and self.ui.document and "reader" or "filemanager")
    if self._simpleui_conflict_dialog and not self._simpleui_conflict_dialog._closing then
        pcall(UIManager.close, UIManager, self._simpleui_conflict_dialog)
    end
    self._simpleui_conflict_dialog = nil
    pcall(function() kbpages.prepareForExit() end)
    return false
end

function KavitaBooks:showSimpleUIConflictDialog()
    if kbpages.isExiting and kbpages.isExiting() then return end
    if package.loaded["kavitabooks_simpleui_conflict_prompted"] then return end
    package.loaded["kavitabooks_simpleui_conflict_prompted"] = true
    local dlg
    dlg = ConfirmBox:new{
        text = _("检测到 SimpleUI 也设置为启动主页。已自动将墨栈置顶显示；建议关闭 SimpleUI 启动主页，避免以后每次启动都需要协调。"),
        ok_text = _("关闭 SimpleUI 启动主页"),
        cancel_text = _("暂不处理"),
        ok_callback = function()
            local grs = rawget(_G, "G_reader_settings")
            if grs and type(grs.saveSetting) == "function" then
                pcall(grs.saveSetting, grs, "start_with", "filemanager")
                if type(grs.flush) == "function" then pcall(grs.flush, grs) end
            end
            logger.info("KavitaBooks: SimpleUI startup home disabled by user")
            UIManager:show(InfoMessage:new{
                text = _("已关闭 SimpleUI 启动主页，下次启动 KOReader 将只进入墨栈"),
                timeout = 3,
            })
        end,
        cancel_callback = function()
            logger.info("KavitaBooks: SimpleUI startup conflict left for coordination")
        end,
    }
    self._simpleui_conflict_dialog = dlg
    UIManager:show(dlg)
end

-- 文末事件优先接管：ReaderStatus 在 ReaderUI 中排在插件之前，
-- 如果不先拦截，当 KOReader 设置为「文末打开下一个文件」时会直接按文件夹相邻文件跳转，
-- 抢在 Kavita 的「下一话」判断之前执行。这里只包装当前 ReaderUI 实例，不改内核文件。
function KavitaBooks:installEndOfBookHook()
    local ui = self.ui
    if not (ui and ui.document) then return end
    local rs = ui.status or (ui.readerstatus)
    if not rs or rs._kavitabooks_end_hooked then return end
    local orig = rs.onEndOfBook
    rs.onEndOfBook = function(rs_self, ...)
        local ok, handled = pcall(function() return kbpages.handleEndOfBook(self) end)
        if ok and handled then return true end
        if orig then return orig(rs_self, ...) end
    end
    rs._kavitabooks_end_hooked = true
    logger.dbg("KavitaBooks: EndOfBook hook installed")
end

-- 在 F1 菜单顶栏注册独立的 Kavita 图标 tab（类似内置的文件/历史/搜索图标）。
-- 只通过官方菜单构建流程（menu_items + 菜单顺序表）注入，不改 KOReader 任何文件；
-- 若当前 KOReader 版本的菜单顺序表结构不符合预期，则回退到旧行为：在「搜索」标签里放一个菜单项。
local function register_kavita_menu_tab(menu_items)
    local ok, order = pcall(require, "ui/elements/filemanager_menu_order")
    if not ok or type(order) ~= "table" then return false end
    local tabs = order["KOMenu:menu_buttons"]
    if type(tabs) ~= "table" then return false end
    -- 防止重复插入（菜单重建时会再次调用 addToMainMenu）
    local already = false
    for _, id in ipairs(tabs) do
        if id == "kavitabooks_tab" then already = true break end
    end
    if not already then
        -- 插在「主菜单」图标之前（文件 / 设置 / 工具 / 搜索 / Kavita / 主菜单）
        local pos = #tabs + 1
        for i, id in ipairs(tabs) do
            if id == "main" then pos = i break end
        end
        table.insert(tabs, pos, "kavitabooks_tab")
    end
    -- 空子菜单表：让菜单构建器把这个 id 视为一级标签页（与内置「最近打开的书」标签同样的结构）
    if type(order["kavitabooks_tab"]) ~= "table" then
        order["kavitabooks_tab"] = {}
    end
    return true
end

function KavitaBooks:addToMainMenu(menu_items)
    logger.dbg("KavitaBooks: addToMainMenu", self.ui.document and "reader" or "filemanager")
    if self.ui.document then return end
    local close_then_show = function()
        if self.ui.menu and self.ui.menu.onCloseFileManagerMenu then
            self.ui.menu:onCloseFileManagerMenu()
        end
        if kbpages.isPluginPageOnTop and kbpages.isPluginPageOnTop() then
            return
        end
        self:showBookshelf()
    end
    if register_kavita_menu_tab(menu_items) then
        -- 独立顶栏图标入口：点击图标直接打开 Kavita 书架（与「最近打开的书」图标同样的行为）
        if not self._tab_icon_ready and installTabIcon(self.path) then
            self._tab_icon_ready = true
        end
        menu_items.kavitabooks_tab = {
            icon = self._tab_icon_ready and TAB_ICON_NAME or "bookmark",
            remember = false,
            callback = close_then_show,
        }
    else
        -- 回退：顶栏注入不可用时，只在「搜索」标签下提供文字入口
        menu_items.kavitabooks = {
            text = kbsettings.getShelfName(),
            sorting_hint = "search",
            callback = close_then_show,
        }
    end
end

function KavitaBooks:onShowKavitaBookshelf()
    self:showBookshelf()
    return true
end

function KavitaBooks:showBookshelf()
    if kbpages.isExiting and kbpages.isExiting() then return end
    logger.info("KavitaBooks: showBookshelf")
    kbpages.openBookshelf(self)
    self:scheduleAutoUpdateCheck()
end

local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- 设置页按钮单行展示用：过长的路径从中间省略，避免把按钮文字挤出屏幕（只影响显示，不改设置值）
local function shorten_middle(text, max_chars)
    text = tostring(text or "")
    local chars = util.splitToChars(text)
    max_chars = max_chars or 44
    if #chars <= max_chars then return text end
    local keep = math.max(4, max_chars - 1)
    local head = math.floor(keep * 0.45)
    local tail = keep - head
    return table.concat(chars, "", 1, head) .. "…" .. table.concat(chars, "", #chars - tail + 1, #chars)
end

local function validate_connection(server, key)
    if server == "" then return _("请填写服务器地址") end
    if #server > 2048 or server:find("[%s\"'<>]") then
        return _("服务器地址格式不正确")
    end
    local scheme = server:match("^(%a[%w+.-]*)://")
    if scheme and scheme:lower() ~= "http" and scheme:lower() ~= "https" then
        return _("服务器地址仅支持 http:// 或 https://")
    end
    if key == "" then return _("请填写 API Key") end
    if #key > 512 or key:find("%s") then return _("API Key 格式不正确（不能包含空格）") end
    return nil
end

-- 二进制分块复制单个文件；失败清理半成品，返回是否成功
local function copy_file(src, dst)
    local rf = io.open(src, "rb")
    if not rf then return false end
    local wf = io.open(dst, "wb")
    if not wf then rf:close(); return false end
    local ok = true
    while true do
        local chunk = rf:read(65536)
        if not chunk then break end
        if not wf:write(chunk) then ok = false; break end
    end
    wf:close()
    rf:close()
    if not ok then pcall(os.remove, dst); return false end
    local rs = lfs.attributes(src, "size")
    local ds = lfs.attributes(dst, "size")
    if rs and ds and rs ~= ds then pcall(os.remove, dst); return false end
    return true
end

-- 递归移动旧下载目录内容到新目录（子目录连同 sidecar .sdr 一并迁移）。
-- 同分区 os.rename；跨分区 rename 失败回退「复制 + 删除源」；目标已存在先比对大小。
-- 返回 moved, failed；失败文件保留在原目录，不静默丢失。
local function move_dir_contents(old_dir, new_dir)
    if not old_dir or not new_dir or old_dir == new_dir then return 0, 0 end
    local moved, failed = 0, 0
    local ok, iter, state = pcall(lfs.dir, old_dir)
    if not ok then return 0, 1 end
    local names = {}
    for name in iter, state do
        if name ~= "." and name ~= ".." then names[#names + 1] = name end
    end
    for _, name in ipairs(names) do
        local src = old_dir .. "/" .. name
        local dst = new_dir .. "/" .. name
        local mode = lfs.attributes(src, "mode")
        if mode == "directory" then
            util.makePath(dst)
            local m, f = move_dir_contents(src, dst)
            moved = moved + m
            failed = failed + f
            pcall(lfs.rmdir, src)
        elseif mode == "file" then
            local dst_mode = lfs.attributes(dst, "mode")
            if dst_mode == "file" then
                -- 目标已存在：大小一致视为已就位并删源；不一致计入 failed，保留源文件
                local rs = lfs.attributes(src, "size")
                local ds = lfs.attributes(dst, "size")
                if rs and ds and rs == ds then
                    pcall(os.remove, src); moved = moved + 1
                else
                    failed = failed + 1
                end
            elseif os.rename(src, dst) then
                moved = moved + 1
            elseif copy_file(src, dst) then
                pcall(os.remove, src); moved = moved + 1
            else
                failed = failed + 1
            end
        end
    end
    return moved, failed
end

local function validate_download_dir(dir)
    if dir ~= "" then
        if #dir > 1024 then return _("下载目录路径过长（最多 1024 字节）") end
        if dir:sub(1, 1) ~= "/" then
            return _("下载目录需为绝对路径（以 / 开头）；留空则使用默认目录")
        end
        if dir == "/" then return _("下载目录不能是根目录 /") end
        if not kbsettings.isValidDownloadDir(dir) then
            return _("下载目录不能包含 . 或 .. 路径段")
        end
    end
    return nil
end

function KavitaBooks:resetDataClients()
    kbopds.resetClient()
    kbgopds.resetClient()
    kbwebdav.resetClient()
    kbwebdavsync.resetClient()
    kbapi.resetClient()
    kbpages._home_cache = nil
    kbpages._lib_cache = {}
    kbpages._gopds_home_cache = nil
    kbpages._gopds_feed_cache = {}
    kbpages._gopds_search_cache = {}
    kbpages._gopds_root_search_url = nil
    kbpages._gopds_root_search_template = nil
    kbpages._webdav_home_cache = nil
    kbpages._webdav_dir_cache = {}
    pcall(function() kboffline.reset() end)
end

function KavitaBooks:clearViewCaches()
    kbpages._home_cache = nil
    kbpages._lib_cache = {}
end

-- 设置页：REST 状态文案（不触发自动探测；未探测时显示“未检测”，由“重新检测”触发）
local function rest_status_text()
    if not kbsettings.getApiEnhanced() then
        return _("仅 OPDS")
    end
    if kbapi._probed == nil then
        return _("未检测")
    end
    local st = kbapi.status_info(false)
    if st.state == "available" then
        return _("可用")
    end
    return T(_("不可用：%1"), (st.err and st.err ~= "") and st.err or _("未知错误"))
end

-- 书源连接字段编辑（Kavita / 通用 OPDS / WebDAV）；保存后回调用参数 msg 返回提示
-- opts（可选）：title 覆盖弹窗标题；on_saved / on_cancel 覆盖默认回跳（用于未配置首开直达表单）
-- B-06：first_setup 只留必填字段 + 「测试并连接」+ 进度默认跟随说明 + 收起的长帮助 + 「▸ 高级设置」入口
function KavitaBooks:showBookSourceFieldsDialog(kind, on_back, opts)
    kind = kbsettings.normalizeBookSourceType(kind)
    opts = opts or {}
    local first_setup = opts.first_setup and true or false
    local dialog
    local function after_cancel()
        UIManager:close(dialog)
        local cb = opts.on_cancel or on_back
        if cb then UIManager:nextTick(function() cb() end) end
    end
    local function after_save(msg)
        UIManager:close(dialog)
        if opts.on_saved then
            UIManager:nextTick(function() opts.on_saved() end)
        elseif on_back then
            UIManager:nextTick(function() on_back(msg) end)
        end
    end
    local function on_success()
        if first_setup then
            UIManager:show(InfoMessage:new{ text = _("连接成功"), timeout = 2 })
            after_save(nil)
        else
            after_save(_("连接成功"))
        end
    end
    -- 真正联网探测一次（沿用各模块现有超时，不新增重试）；成功返回 true，失败返回 false, 错误文案
    local function probe_connection()
        if not kboffline.checkConnectivity() then
            return false, _("当前离线，无法测试连接")
        end
        local ok, err
        if kind == "kavita" then
            ok, err = kbopds.fetchFeed(kbopds.libraries_url())
        elseif kind == "opds" then
            ok, err = kbgopds.fetchFeed(kbgopds.getRootUrl())
        else
            ok, err = kbwebdav.propfindPath("", 0)
        end
        if not ok then
            return false, T(_("连接失败：%1"), err or _("未知错误"))
        end
        return true
    end
    -- 保存后必须真实联网探测一次：成功才提示「连接成功」并继续；失败显示具体错误并留在当前表单。
    -- 探测期间忽略重复点击（probing 守卫），避免重复保存 / 重复探测。
    local probing = false
    local function connect_after_save(on_probe_failed)
        if probing then return end
        probing = true
        local ok, err = probe_connection()
        probing = false
        if not ok then
            -- 探测失败：先回滚快照旧值，再留在表单提示错误；「取消」即放弃本次修改
            if on_probe_failed then on_probe_failed() end
            UIManager:show(InfoMessage:new{ text = err, timeout = TIMEOUT_ERROR })
            return
        end
        on_success()
    end
    local function open_advanced()
        UIManager:close(dialog)
        UIManager:nextTick(function()
            self:showConnectionDialog(function()
                UIManager:nextTick(function()
                    if kbsettings.isConfigured() then
                        if opts.on_saved then
                            opts.on_saved()
                        elseif on_back then
                            on_back(_("连接成功"))
                        end
                    else
                        self:showBookSourceFieldsDialog(kbsettings.getBookSourceType(), on_back, opts)
                    end
                end)
            end)
        end)
    end
    local function show_help(title, text)
        UIManager:show(TextViewer:new{
            title = title,
            text = text,
        })
    end
    local function build_buttons(save_cb)
        local rows = {}
        if first_setup then
            rows[#rows + 1] = { {
                text = _("进度默认跟随书源，可稍后在设置中更改。"),
                enabled = false,
                callback = function() end,
            } }
            local help_btn
            if kind == "kavita" then
                help_btn = {
                    text = _("API Key 在哪") .. "…",
                    callback = function()
                        show_help(_("API Key 在哪"), _("Kavita → 头像 → 用户设置 → 第三方客户端 / OPDS；OPDS 地址中 /api/opds/ 之后即 Auth Key，也可在「认证密钥」新建。"))
                    end,
                }
            else
                help_btn = {
                    text = _("了解更多") .. "…",
                    callback = function() self:showSourceProtocolHelp(nil) end,
                }
            end
            rows[#rows + 1] = {
                help_btn,
                { text = "▸ " .. _("高级设置"), callback = open_advanced },
            }
        end
        rows[#rows + 1] = {
            {
                text = _("取消"),
                id = "close",
                callback = after_cancel,
            },
            {
                text = first_setup and _("测试并连接") or _("保存"),
                callback = save_cb,
            },
        }
        return rows
    end
    if kind == "kavita" then
        local function save()
            local fields = dialog:getFields()
            local server = trim(fields[1] or "")
            local key = trim(fields[2] or "")
            local verr = validate_connection(server, key)
            if verr then
                UIManager:show(InfoMessage:new{ text = verr, timeout = TIMEOUT_ERROR })
                return
            end
            -- 探测前快照旧值：联网探测失败时回滚，避免坏地址落盘后「取消」无法撤销
            local old = {
                server = kbsettings.getServer(),
                api_key = kbsettings.getApiKey(),
                source = kbsettings.getBookSourceType(),
            }
            kbsettings.setServer(server)
            kbsettings.setApiKey(key)
            kbsettings.setBookSourceType("kavita")
            self:resetDataClients()
            connect_after_save(function()
                kbsettings.setServer(old.server)
                kbsettings.setApiKey(old.api_key)
                kbsettings.setBookSourceType(old.source)
                self:resetDataClients()
            end)
        end
        dialog = MultiInputDialog:new{
            title = opts.title or _("Kavita 服务器与 API Key"),
            fields = {
                {
                    description = _("服务器地址"),
                    text = kbsettings.getServer(),
                    hint = "https://kavita.example.com",
                },
                {
                    description = _("API Key（Kavita 个人资料）"),
                    text = kbsettings.getApiKey(),
                    text_type = "password",
                },
            },
            buttons = build_buttons(save),
        }
        UIManager:show(dialog)
        dialog:onShowKeyboard()
        return
    end

    local is_opds = kind == "opds"
    local url = is_opds and kbsettings.getOpdsUrl() or kbsettings.getWebdavUrl()
    local user = is_opds and kbsettings.getOpdsUsername() or kbsettings.getWebdavUsername()
    local pass = is_opds and kbsettings.getOpdsPassword() or kbsettings.getWebdavPassword()
    local function save()
        local fields = dialog:getFields()
        local f = {
            url = trim(fields[1] or ""),
            username = trim(fields[2] or ""),
            password = fields[3] or "",
        }
        local verr = kbsettings.validateBookSourceFields(kind, f)
        if verr then
            UIManager:show(InfoMessage:new{ text = verr, timeout = TIMEOUT_ERROR })
            return
        end
        -- 探测前快照旧值：联网探测失败时回滚，避免坏地址落盘后「取消」无法撤销
        local old = {
            url = is_opds and kbsettings.getOpdsUrl() or kbsettings.getWebdavUrl(),
            username = is_opds and kbsettings.getOpdsUsername() or kbsettings.getWebdavUsername(),
            password = is_opds and kbsettings.getOpdsPassword() or kbsettings.getWebdavPassword(),
            source = kbsettings.getBookSourceType(),
        }
        if is_opds then
            kbsettings.setOpdsUrl(f.url)
            kbsettings.setOpdsUsername(f.username)
            kbsettings.setOpdsPassword(f.password)
        else
            kbsettings.setWebdavUrl(f.url)
            kbsettings.setWebdavUsername(f.username)
            kbsettings.setWebdavPassword(f.password)
        end
        kbsettings.setBookSourceType(kind)
        self:resetDataClients()
        connect_after_save(function()
            if is_opds then
                kbsettings.setOpdsUrl(old.url)
                kbsettings.setOpdsUsername(old.username)
                kbsettings.setOpdsPassword(old.password)
            else
                kbsettings.setWebdavUrl(old.url)
                kbsettings.setWebdavUsername(old.username)
                kbsettings.setWebdavPassword(old.password)
            end
            kbsettings.setBookSourceType(old.source)
            self:resetDataClients()
        end)
    end
    dialog = MultiInputDialog:new{
        title = opts.title or (is_opds and _("通用 OPDS 书源") or _("WebDAV 书源")),
        fields = {
            {
                description = is_opds and _("OPDS 根 URL（例：Grimmory /api/v1/opds）") or _("WebDAV 根 URL"),
                text = url,
                hint = is_opds and "http://host:3012/api/v1/opds" or "http://host:5005/books",
            },
            {
                description = is_opds and _("Basic 用户名（可选，无账号留空）") or _("WebDAV 用户名（可选，无账号留空）"),
                text = user,
            },
            {
                description = is_opds and _("Basic 密码（可选，无账号留空）") or _("WebDAV 密码（可选，无账号留空）"),
                text = pass,
                text_type = "password",
            },
        },
        buttons = build_buttons(save),
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- 标准 kosync 配置（KOReader 端只存配置 + 说明，由自带 Progress sync 实际同步）
function KavitaBooks:showKosyncFieldsDialog(on_back, activate)
    local dialog
    dialog = MultiInputDialog:new{
        title = _("标准 kosync 配置"),
        fields = {
            {
                description = _("kosync base URL（例：Grimmory /api/koreader）"),
                text = kbsettings.getKosyncUrl(),
                hint = "http://host:3012/api/koreader",
            },
            {
                description = _("用户名（x-auth-user）"),
                text = kbsettings.getKosyncUsername(),
            },
            {
                description = _("密码（x-auth-key = md5(密码)，32 位小写）"),
                text = kbsettings.getKosyncPassword(),
                text_type = "password",
            },
        },
        buttons = {
            {
                {
                    text = _("取消"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                        if on_back then UIManager:nextTick(on_back) end
                    end,
                },
                {
                    text = _("保存"),
                    callback = function()
                        local fields = dialog:getFields()
                        local f = {
                            url = trim(fields[1] or ""),
                            username = trim(fields[2] or ""),
                            password = fields[3] or "",
                        }
                        local verr = kbsettings.validateProgressFields("kosync", f)
                        if verr then
                            UIManager:show(InfoMessage:new{ text = verr, timeout = TIMEOUT_ERROR })
                            return
                        end
                        kbsettings.setKosyncUrl(f.url)
                        kbsettings.setKosyncUsername(f.username)
                        kbsettings.setKosyncPassword(f.password)
                        if activate then kbsettings.setProgressSourceType("kosync") end
                        UIManager:close(dialog)
                        UIManager:show(InfoMessage:new{ text = _("已保存"), timeout = 2 })
                        if on_back then UIManager:nextTick(on_back) end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- FR-26：独立云同步根（本地导入）配置；与书源 WebDAV 配置解耦，可快捷复用 WebDAV 书源。
-- 显式填写的云同步地址优先；留空且开启复用时回退书源 WebDAV 的 url/user/password。
function KavitaBooks:showCloudSyncDialog(on_saved, draft)
    -- 复用开关也随 draft 携带：只在点「保存」时统一落盘；「取消」不写任何状态
    -- 显式分支赋值：draft.reuse 为 false 时不能被外层 or 短路成持久化值
    local reuse
    if draft and draft.reuse ~= nil then
        reuse = draft.reuse
    else
        reuse = kbsettings.getCloudSyncReuseWebdav()
    end
    local url_val = draft and draft.url or kbsettings.getCloudSyncUrl()
    local user_val = draft and draft.username or kbsettings.getCloudSyncUsername()
    local pass_val = draft and draft.password or kbsettings.getCloudSyncPassword()
    local dialog
    local function close_dialog()
        UIManager:close(dialog)
        if on_saved then UIManager:nextTick(on_saved) end
    end
    local url_desc = reuse
        and _("云同步 WebDAV 根 URL（留空则复用 WebDAV 书源）")
        or _("云同步 WebDAV 根 URL（留空则停用云同步目录）")
    local cred_desc_user = reuse
        and _("云同步用户名（可选；留空跟随复用配置）")
        or _("云同步用户名（可选，无账号留空）")
    local cred_desc_pass = reuse
        and _("云同步密码（可选；留空跟随复用配置）")
        or _("云同步密码（可选，无账号留空）")
    dialog = MultiInputDialog:new{
        title = reuse and _("云同步目录 · 复用 WebDAV 书源：开") or _("云同步目录 · 复用 WebDAV 书源：关"),
        fields = {
            {
                description = url_desc,
                text = url_val,
                hint = "http://host:5005/sync",
            },
            {
                description = cred_desc_user,
                text = user_val,
            },
            {
                description = cred_desc_pass,
                text = pass_val,
                text_type = "password",
            },
        },
        buttons = {
            {
                {
                    text = reuse and _("复用 WebDAV 书源：开") or _("复用 WebDAV 书源：关"),
                    callback = function()
                        local cur = dialog:getFields() or {}
                        local next_draft = {
                            url = tostring(cur[1] or ""),
                            username = tostring(cur[2] or ""),
                            password = tostring(cur[3] or ""),
                            reuse = not reuse,
                        }
                        -- 不立即写设置：随「保存」统一落盘；「取消」不写任何状态
                        UIManager:close(dialog)
                        UIManager:nextTick(function() self:showCloudSyncDialog(on_saved, next_draft) end)
                    end,
                },
            },
            {
                {
                    text = _("取消"),
                    id = "close",
                    callback = function() close_dialog() end,
                },
                {
                    text = _("保存"),
                    callback = function()
                        local fields = dialog:getFields()
                        local f = {
                            url = trim(fields[1] or ""),
                            username = trim(fields[2] or ""),
                            password = fields[3] or "",
                        }
                        if f.url ~= "" then
                            if #f.url > 2048 or f.url:find("[%s\"'<>]") then
                                UIManager:show(InfoMessage:new{ text = _("云同步地址格式不正确"), timeout = TIMEOUT_ERROR })
                                return
                            end
                            local scheme = f.url:match("^(%a[%w+.-]*)://")
                            if scheme and scheme:lower() ~= "http" and scheme:lower() ~= "https" then
                                UIManager:show(InfoMessage:new{ text = _("云同步地址仅支持 http:// 或 https://"), timeout = TIMEOUT_ERROR })
                                return
                            end
                        end
                        if f.username == "" and f.password ~= "" then
                            UIManager:show(InfoMessage:new{ text = _("填写 WebDAV 密码时请同时填写用户名（无账号时两者留空）"), timeout = TIMEOUT_ERROR })
                            return
                        end
                        if f.username ~= "" and f.password == "" then
                            UIManager:show(InfoMessage:new{ text = _("请同时填写 WebDAV 密码（无账号时两者留空）"), timeout = TIMEOUT_ERROR })
                            return
                        end
                        kbsettings.setCloudSyncReuseWebdav(reuse)
                        kbsettings.setCloudSyncUrl(f.url)
                        kbsettings.setCloudSyncUsername(f.username)
                        kbsettings.setCloudSyncPassword(f.password)
                        self:resetDataClients()
                        UIManager:show(InfoMessage:new{ text = _("已保存"), timeout = 2 })
                        close_dialog()
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- 书源与进度源设置（连接向导）：书源三选一 + 进度源三选一
function KavitaBooks:showConnectionDialog(on_saved)
    local hub
    local function close_hub()
        if hub then
            UIManager:close(hub)
            hub = nil
        end
    end
    local open_hub
    open_hub = function()
        close_hub()
        local function open_book_picker()
            close_hub()
            local picker
            local current_source = kbsettings.getBookSourceType()
            local function choose(kind)
                UIManager:close(picker)
                UIManager:nextTick(function()
                    self:showBookSourceFieldsDialog(kind, function(msg)
                        open_hub()
                        if msg then UIManager:show(InfoMessage:new{ text = msg, timeout = 2 }) end
                    end)
                end)
            end
            local function src_text(value, text)
                return current_source == value and ("✓ " .. text) or text
            end
            picker = ButtonDialog:new{
                title = _("选择书源"),
                buttons = {
                    { { text = src_text("kavita", _("Kavita（OPDS + 可选 REST API）")), callback = function() choose("kavita") end } },
                    { { text = src_text("opds", _("通用 OPDS（OPDS 根 URL + 可选 Basic）")), callback = function() choose("opds") end } },
                    { { text = src_text("webdav", _("WebDAV（根 URL + 可选 Basic）")), callback = function() choose("webdav") end } },
                    { { text = _("关闭"), callback = function() UIManager:close(picker); open_hub() end } },
                },
            }
            UIManager:show(picker)
        end
        local function open_progress_picker()
            close_hub()
            local picker
            local function choose_progress(kind)
                UIManager:close(picker)
                local incomplete = kbsettings.getKosyncUrl() == ""
                    or kbsettings.getKosyncUsername() == ""
                    or kbsettings.getKosyncPassword() == ""
                if kind == "kosync" and incomplete then
                    UIManager:nextTick(function() self:showKosyncFieldsDialog(open_hub, true) end)
                else
                    kbsettings.setProgressSourceType(kind)
                    open_hub()
                end
            end
            local current_progress = kbsettings.getProgressSourceType()
            local function prog_text(value, text)
                return current_progress == value and ("✓ " .. text) or text
            end
            picker = ButtonDialog:new{
                title = _("选择进度源"),
                buttons = {
                    { { text = prog_text("follow", T(_("跟随书源 → %1"), kbsettings.getProgressTargetDescription())), callback = function() choose_progress("follow") end } },
                    { { text = prog_text("kosync", _("标准 kosync（KOReader 自带 Progress sync）")), callback = function() choose_progress("kosync") end } },
                    { { text = prog_text("off", _("关闭（仅本地）")), callback = function() choose_progress("off") end } },
                    { { text = _("关闭"), callback = function() UIManager:close(picker); open_hub() end } },
                },
            }
            UIManager:show(picker)
        end
        local progress_desc = kbsettings.getProgressSourceLabel()
        local buttons = {
            {
                {
                    text = T(_("书源：%1（点按切换）…"), kbsettings.getBookSourceLabel()),
                    callback = function() open_book_picker() end,
                },
            },
            {
                {
                    text = T(_("编辑书源连接（%1）…"), kbsettings.getBookSourceLabel()),
                    callback = function()
                        close_hub()
                        UIManager:nextTick(function()
                            self:showBookSourceFieldsDialog(kbsettings.getBookSourceType(), function(msg)
                                open_hub()
                                if msg then UIManager:show(InfoMessage:new{ text = msg, timeout = 2 }) end
                            end)
                        end)
                    end,
                },
            },
            {
                {
                    text = T(_("进度源：%1（点按切换）…"), progress_desc),
                    callback = function() open_progress_picker() end,
                },
            },
            {
                {
                    text = _("跨设备进度同步（kosync）设置…"),
                    callback = function()
                        close_hub()
                        UIManager:nextTick(function() self:showKosyncFieldsDialog(open_hub, false) end)
                    end,
                },
            },
            {
                {
                    text = T(_("云同步目录：%1…"),
                        kbsettings.isCloudSyncConfigured() and _("已配置") or _("未配置")),
                    callback = function()
                        close_hub()
                        UIManager:nextTick(function() self:showCloudSyncDialog(open_hub) end)
                    end,
                },
            },
            {
                {
                    text = _("不同书源的网址填写方式说明…"),
                    callback = function()
                        close_hub()
                        UIManager:nextTick(function() self:showSourceProtocolHelp(open_hub) end)
                    end,
                },
            },
            {
                {
                    text = _("完成"),
                    callback = function()
                        close_hub()
                        if on_saved then UIManager:nextTick(on_saved) end
                    end,
                },
            },
        }
        hub = ButtonDialog:new{
            title = _("书源与进度源"),
            buttons = buttons,
        }
        UIManager:show(hub)
    end
    open_hub()
end

-- 下载目录编辑
function KavitaBooks:showDownloadDirDialog(on_saved)
    local dialog
    dialog = MultiInputDialog:new{
        title = _("下载目录"),
        fields = {
            {
                description = T(_("下载目录（留空使用默认：%1）"), kbsettings.getDefaultDownloadDir()),
                text = kbsettings.getRawDownloadDir(),
                hint = _("绝对路径，例如 /mnt/us/documents/Kavita"),
            },
        },
        buttons = {
            {
                {
                    text = _("取消"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                        if on_saved then UIManager:nextTick(on_saved) end
                    end,
                },
                {
                    text = _("保存"),
                    callback = function()
                        local fields = dialog:getFields()
                        local dir = trim(fields[1] or "")
                        local verr = validate_download_dir(dir)
                        if verr then
                            UIManager:show(InfoMessage:new{ text = verr, timeout = TIMEOUT_ERROR })
                            return
                        end
                        local new_eff = (dir == "") and kbsettings.getDefaultDownloadDir() or dir
                        if dir ~= "" then
                            util.makePath(dir)
                            if lfs.attributes(dir, "mode") ~= "directory" then
                                UIManager:show(InfoMessage:new{
                                    text = _("无法创建下载目录：") .. dir,
                                    timeout = TIMEOUT_ERROR,
                                })
                                return
                            end
                        end
                        local function proceed_save()
                            kbsettings.setDownloadDir(dir)
                            self:clearViewCaches()
                            UIManager:close(dialog)
                            UIManager:show(InfoMessage:new{ text = _("已保存"), timeout = 2 })
                            if on_saved then UIManager:nextTick(on_saved) end
                        end
                        -- 旧目录仍有已下载文件且目录将变更时，先明确提醒并提供「移动 / 仅修改 / 取消」
                        local old_stats = kbpages.downloadStats()
                        local old_dir = old_stats.dir
                        if old_stats.files > 0 and old_dir ~= new_eff then
                            local confirm
                            confirm = ButtonDialog:new{
                                title = _("下载目录"),
                                buttons = {
                                    { {
                                        text = T(_("移动并修改（%1 个文件）"), old_stats.files),
                                        callback = function()
                                            UIManager:close(confirm)
                                            util.makePath(new_eff)
                                            local moved, failed = move_dir_contents(old_dir, new_eff)
                                            kbsettings.setDownloadDir(dir)
                                            self:clearViewCaches()
                                            UIManager:close(dialog)
                                            if failed > 0 then
                                                UIManager:show(InfoMessage:new{
                                                    text = T(_("有 %1 个文件未能移动到新目录，旧文件仍保留在原目录"), failed),
                                                    timeout = TIMEOUT_ERROR,
                                                })
                                            elseif moved > 0 then
                                                UIManager:show(InfoMessage:new{
                                                    text = T(_("已移动 %1 个文件"), moved),
                                                    timeout = TIMEOUT_SUCCESS,
                                                })
                                            end
                                            if on_saved then UIManager:nextTick(on_saved) end
                                        end,
                                    } },
                                    { {
                                        text = _("仅修改目录（旧文件保留在原目录）"),
                                        callback = function()
                                            UIManager:close(confirm)
                                            proceed_save()
                                        end,
                                    } },
                                    { { text = _("取消"), callback = function() UIManager:close(confirm) end } },
                                },
                            }
                            UIManager:show(confirm)
                            return
                        end
                        proceed_save()
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- 书架显示名称编辑（留空恢复默认）
function KavitaBooks:showShelfNameDialog(on_saved)
    local dialog
    dialog = MultiInputDialog:new{
        title = _("书架名称"),
        fields = {
            {
                description = T(_("显示在顶部，留空恢复默认「%1」"), kbsettings.getDefaultShelfName()),
                text = kbsettings.getRawShelfName(),
                hint = _("例如：我的书架"),
            },
        },
        buttons = {
            {
                {
                    text = _("取消"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                        if on_saved then UIManager:nextTick(on_saved) end
                    end,
                },
                {
                    text = _("保存"),
                    callback = function()
                        local fields = dialog:getFields()
                        local name = trim(fields[1] or "")
                        if #util.splitToChars(name) > 24 then
                            UIManager:show(InfoMessage:new{
                                text = _("书架名称最多 24 个字"),
                                timeout = TIMEOUT_ERROR,
                            })
                            return
                        end
                        kbsettings.setShelfName(name)
                        UIManager:close(dialog)
                        UIManager:show(InfoMessage:new{ text = _("已保存"), timeout = 2 })
                        if on_saved then UIManager:nextTick(on_saved) end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- 阅读目标编辑（daily 分钟 / yearly 本）
function KavitaBooks:showStatsGoalDialog(kind, on_saved)
    local is_daily = kind == "daily"
    local current = is_daily and kbstats.getDailyGoalMinutes() or kbstats.getYearlyGoalBooks()
    local dialog
    dialog = MultiInputDialog:new{
        title = is_daily and _("每日阅读目标") or _("年度阅读目标"),
        fields = {
            {
                description = is_daily and _("每天阅读分钟（1–600，留空或 0 关闭）") or _("今年读完本数（1–999，留空或 0 关闭）"),
                text = current and tostring(current) or "",
                hint = _("留空表示不设目标"),
                input_type = "number",
            },
        },
        buttons = {
            {
                {
                    text = _("取消"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                        if on_saved then UIManager:nextTick(on_saved) end
                    end,
                },
                {
                    text = _("保存"),
                    callback = function()
                        local fields = dialog:getFields()
                        local raw = trim(fields[1] or "")
                        local n = tonumber(raw)
                        if raw == "" or n == 0 then
                            if is_daily then
                                kbstats.setDailyGoalMinutes(nil)
                            else
                                kbstats.setYearlyGoalBooks(nil)
                            end
                        else
                            if not n or n < 1 or n > (is_daily and 600 or 999) or n ~= math.floor(n) then
                                UIManager:show(InfoMessage:new{
                                    text = is_daily and _("请输入 1–600 的整数，或留空不设目标") or _("请输入 1–999 的整数，或留空不设目标"),
                                    timeout = TIMEOUT_ERROR,
                                })
                                return
                            end
                            if is_daily then
                                kbstats.setDailyGoalMinutes(n)
                            else
                                kbstats.setYearlyGoalBooks(n)
                            end
                        end
                        UIManager:close(dialog)
                        if kbstatssync.isEnabled() then
                            UIManager:nextTick(function()
                                pcall(kbstatssync.syncNow, kbstats, { push_self = false, push_goals = true })
                            end)
                        end
                        UIManager:show(InfoMessage:new{ text = _("已保存"), timeout = 2 })
                        if on_saved then UIManager:nextTick(on_saved) end
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- 进度源同步说明（设置页 & 书架菜单共用；精简为摘要 + 3 步，完整协议细节折叠到二级页）
function KavitaBooks:showKosyncHelp(on_back)
    -- on_back 只允许触发一次：按钮回调会先 UIManager:close(viewer)，而 close 又会触发 close_callback。
    local done = false
    local function back_once()
        if done then return end
        done = true
        if on_back then on_back() end
    end
    local mode = kbsettings.getProgressSyncMode()
    local progress_type = kbsettings.getProgressSourceType()
    local function sync_params()
        if mode == "kavita" then
            local server = kbsettings.getServer()
            if server == "" then server = "https://kavita.example.com" end
            return server .. "/api/koreader/<API Key>"
        elseif mode == "kosync" then
            local base = kbsettings.getKosyncUrl()
            if base == "" then base = "http://your-kosync-server/api/koreader" end
            local user = kbsettings.getKosyncUsername()
            if user == "" then user = _("<用户名>") end
            return base, user
        else
            local root = kbsettings.getWebdavUrl()
            if root == "" then root = "http://webdav.example.com/books" end
            return root
        end
    end
    local text
    if mode == "kavita" then
        local sync_url = sync_params()
        text = T(_([[
当前进度源：跟随书源（Kavita），经 Kavita 内置 kosync 接口与 KOReader / Kavita 网页端同步。

1. 打开任意一本书 → 顶部菜单（或 F1）→ 工具 → Progress sync（进度同步）
2. 打开「Custom sync server」并填写：
   %1
3. 用户名、密码填任意非空值即可；之后打开同一本书会自动拉取进度，阅读中会定时推送进度]]), sync_url)
    elseif mode == "kosync" then
        local base, user = sync_params()
        text = T(_([[
当前进度源：标准 kosync（同 KOReader Progress sync 协议）。插件不内置同步客户端，请在 KOReader 自带 Progress sync 中填写相同配置。

1. 打开任意一本书 → 顶部菜单（或 F1）→ 工具 → Progress sync（进度同步）
2. 打开「Custom sync server」并填写：
   %1
3. 用户名：%2；密码：填插件里设置的 kosync 密码（x-auth-key = md5(密码)，界面不回显）]]), base, user)
    elseif mode == "webdav" then
        local root = sync_params()
        text = T(_([[
当前进度源：跟随书源（WebDAV）。插件内置进度文件 v1，无需开启 KOReader Progress sync。
进度写入 %1/kavita-books-sync/progress/<docHash>.json（< 8 KB，不含书名）。

1. 打开同一本书自动拉取远端进度，并与本地按 updated_at 新者胜合并
2. 阅读中防抖推送，退出/挂起时推送，串行队列避免旧进度覆盖新进度
3. 写入带 If-Match / If-None-Match；412 冲突重读合并重试（最多 2 次），写后回读校验]]), root)
    else
        local book_type = kbsettings.getBookSourceType()
        local reason
        if progress_type == "off" then
            reason = _("当前进度源为「关闭（仅本地）」，阅读进度只保存在本机，不会同步到其他设备。")
        elseif progress_type == "kosync" then
            reason = _("当前进度源为「标准 kosync」，但 base URL / 用户名 / 密码尚未填写完整，阅读进度暂存本机；请在 设置 → 编辑连接 → 书源与进度源 补全标准 kosync 配置。")
        elseif book_type == "opds" then
            reason = _("通用 OPDS 未配置标准 kosync，进度仅存本机；改为「标准 kosync」并填写后可跨设备同步。")
        elseif book_type == "webdav" then
            reason = _("当前进度源为「跟随书源」，但 WebDAV 根 URL 尚未填写完整，阅读进度暂存本机。")
        else
            reason = _("当前进度源为「跟随书源」，但 Kavita 服务器地址或 API Key 尚未填写完整，阅读进度暂存本机。")
        end
        text = reason .. "\n\n" .. _("补全进度源后即可继续同步；可在 设置 → 编辑连接 → 书源与进度源 中修改。")
    end
    -- FR-26 ②：界面明确显示解析后的实际进度目标（不只显示源类型名称）
    text = T(_("当前进度同步目标：%1"), kbsettings.getProgressTargetDescription()) .. "\n\n" .. text
    local function show_detail()
        local detail_text
        if mode == "kavita" then
            local sync_url = sync_params()
            detail_text = T(_([[
当前进度源：跟随书源（Kavita）。墨栈书架本身只负责下载与打开文件，阅读进度同步请使用 KOReader 自带的 kosync 插件（Progress sync）：

1. 打开任意一本书 → 顶部菜单（或 F1）→ 工具 → Progress sync（进度同步）
2. 打开「Custom sync server」并填写：
   %1
   （把 <API Key> 换成 Kavita 个人资料里的 API Key）
3. 用户名 / 密码：填任意非空内容即可（Kavita 用地址里的 API Key 识别账号）
4. 之后打开同一本书会自动拉取进度；阅读中会定时推送进度

说明：同一个 Kavita 账号在手机、Kindle、电脑上的 KOReader 都可共用进度。]]), sync_url)
        elseif mode == "kosync" then
            local base, user = sync_params()
            detail_text = T(_([[
当前进度源：标准 kosync（与 KOReader 自带 Progress sync 插件同协议）。插件不内置同步客户端，请在 KOReader 自带 Progress sync 中填写相同配置：

1. 打开任意一本书 → 顶部菜单（或 F1）→ 工具 → Progress sync（进度同步）
2. 打开「Custom sync server」并填写：
   %1
3. 用户名：%2
   密码：填写你在插件里设置的 kosync 密码（界面不回显；请求头 x-auth-key = md5(密码)，32 位小写）
4. 之后打开同一本书会自动拉取进度；阅读中会定时推送进度；404 表示暂无进度，不是错误

说明：Android 端使用同一 base URL + 用户名 + 密码即可互通；服务器示例：Grimmory 的 http://<主机>:3012/api/koreader。]]), base, user)
        else
            local root = sync_params()
            detail_text = T(_([[
当前进度源：跟随书源（WebDAV）。插件已内置 WebDAV 进度文件协议 v1，无需填写或开启 KOReader 自带的 Progress sync：

1. 进度文件位置：%1/kavita-books-sync/progress/<partialMD5>.json（缺少目录时自动 MKCOL 创建）
2. 打开同一本书时会自动拉取远端进度，并与本地按 updated_at 新者胜合并
3. 阅读中会防抖推送；退出/挂起时推送；串行队列避免旧进度覆盖新进度
4. 写入使用 ETag 条件请求（If-Match / If-None-Match）；412 冲突会重读按新者胜重试（最多 2 次），写后回读校验兼容忽略条件头的服务端
5. 进度文件只含 schema / document / progress / percentage / device / device_id / updated_at，不含书名与路径
6. 仅与配置的 WebDAV 根 URL 同源发送 Basic 凭据；空用户名/密码时不发送 Authorization
7. 切换到新的 WebDAV 根后首次同步，若两端时间戳相同但进度内容不同、无法安全判定新旧，会弹窗让你选择「使用本机」或「使用远端」，不会静默覆盖
8. 每条进度记录在本机记录「最后同步端点」（规范化根 URL，不含凭据）；远端 v1 字段不变

说明：Android 端按同一协议读写同一文件即可互通；测试可用 KOReader 本机或脚本模拟对端。
kavita / 标准 kosync 模式下进度同步由 KOReader 自带 Progress sync 负责，插件不做冲突弹窗。]]), root)
        end
        UIManager:show(TextViewer:new{
            title = _("协议细节"),
            text = detail_text,
        })
    end
    local buttons_table
    if mode == "kavita" or mode == "kosync" or mode == "webdav" then
        local viewer
        buttons_table = {
            {
                { text = _("协议细节"), callback = function() show_detail() end },
                { text = _("关闭"), callback = function()
                    UIManager:close(viewer)
                    back_once()
                end },
            },
        }
        viewer = TextViewer:new{
            title = _("同步说明"),
            text = text,
            buttons_table = buttons_table,
            close_callback = function()
                back_once()
            end,
        }
        UIManager:show(viewer)
    else
        UIManager:show(TextViewer:new{
            title = _("同步说明"),
            text = text,
            close_callback = function()
                back_once()
            end,
        })
    end
end

-- FR-26 ⑤：通用协议地址模板与认证差异说明（仅填表辅助；不新增硬编码书源类型，不改动数据模型）。
-- 全部使用示例 host，不含真实地址 / 凭据。
function KavitaBooks:showSourceProtocolHelp(on_back)
    local text = _([[
通用 OPDS 根地址模板（host 为示例主机名，按你的服务器替换）：

- Grimmory：http://host:3012/api/v1/opds（Basic 认证账号）
- Komga：http://host:2560/opds/v1.2/catalog
- Calibre-Web：http://host:8080/opds
- Calibre Content Server：开启 HTTP 登录时使用 Digest 认证，本客户端只支持 Basic；请改用 Basic 认证，或在服务端关闭登录后匿名访问。

标准 kosync base 模板：http://host:3012/api/koreader（与 KOReader 自带 Progress sync 同协议）。

说明：Grimmory / Calibre-Web / Komga 等都走通用 OPDS + 标准 kosync 路线，插件不为它们新增独立书源类型。
]])
    UIManager:show(TextViewer:new{
        title = _("不同书源的网址填写方式"),
        text = text,
        close_callback = function()
            if on_back then on_back() end
        end,
    })
end

function KavitaBooks:showAboutDialog(on_back)
    -- on_back 只允许触发一次：按钮回调会先 UIManager:close(viewer)，而 close 又会触发 close_callback。
    local done = false
    local function back_once()
        if done then return end
        done = true
        if on_back then on_back() end
    end
    local function show_security_notes()
        UIManager:show(TextViewer:new{
            title = _("安全与更新说明"),
            text = T(_([[
墨栈 InkStack · KOReader 插件 v%1

数据源：书源（Kavita / 通用 OPDS / WebDAV）+ 进度源（跟随书源 / 标准 kosync / 关闭仅本地）。
• Kavita 预设支持 OPDS 浏览 + 可选 REST API；通用 OPDS 支持按目录浏览、封面与多格式下载（不依赖 Kavita 接口）；WebDAV 支持目录浏览、过滤与下载打开（同目录自然序、隐藏/系统文件忽略、无封面占位）。
• 进度同步：Kavita / 标准 kosync 使用 KOReader 自带 Progress sync 插件；WebDAV 书源 + 进度源「跟随」时由本插件内置的 WebDAV 进度文件协议 v1（kavita-books-sync/progress/<docHash>.json）自动同步。说明见设置页。

安全说明：
• API Key 与 OPDS / WebDAV / kosync 密码仅保存在本机 KOReader 的 settings/kavitabooks.lua（明文文件，请保护好设备），不会写入日志、封面缓存文件名、公开仓库或插件更新包。
• 请求 API、封面、WebDAV 进度文件时，API Key / Basic Authorization 仅通过请求头发送给配置的同一来源；带凭据的请求不会跟随跨域/跨端口重定向，也不会降级到明文 HTTP；WebDAV 空用户名/密码时不发送 Authorization。
• 封面缓存文件名只使用 library / series / chapter ID 或不含 Key 的哈希，不包含 API Key。
• 删除本地下载只删除本机文件及其阅读 sidecar（进度/书签），不会调用 Kavita 服务端的删除接口。
• 清除封面缓存 / 清理临时文件只影响本机缓存，下次浏览会自动重新下载或生成。

插件更新：
• 设置页可手动「检查更新」；默认打开书架时每 24 小时最多自动检查一次（可在设置页关闭），只提示不自动覆盖。
• 更新包从 HTTPS 更新源下载到插件目录内临时目录，逐文件校验大小与 SHA-256，全部通过后才替换插件文件；取消/失败会清理临时文件且不改动现有插件。
• 更新只替换 kavitabooks.koplugin 自身文件，不发送 API Key，不影响 KOReader 设置、阅读进度与已下载书籍；更新后需要重启 KOReader 生效。

本插件不修改 KOReader 内核，不使用 SimpleUI 式接管，所有界面均通过官方 Widget 与入口实现。]]), PLUGIN_VERSION),
        })
    end
    local viewer
    viewer = TextViewer:new{
        title = _("安全说明 / 关于"),
        text = T(_([[
墨栈 InkStack · KOReader 插件 v%1
书源：Kavita / 通用 OPDS / WebDAV
进度源：跟随书源 / 标准 kosync / 仅本地]]), PLUGIN_VERSION),
        buttons_table = {
            {
                { text = _("安全与更新说明") .. "…", callback = function() show_security_notes() end },
                { text = _("关闭"), callback = function()
                    UIManager:close(viewer)
                    back_once()
                end },
            },
        },
        close_callback = function()
            back_once()
        end,
    }
    UIManager:show(viewer)
end

-- 确认清除全部本地下载
function KavitaBooks:confirmClearLocalDownloads(on_done)
    local stats = kbpages.downloadStats()
    if stats.files == 0 then
        UIManager:show(InfoMessage:new{ text = _("本机没有已下载的文件"), timeout = 3 })
        return
    end
    local dlg
    dlg = ConfirmBox:new{
        text = T(_("将删除本机已下载的 %1 个文件（共 %2，保留阅读进度与书签，不影响远端服务器），确定？"),
            stats.files, kbpages.humanSize(stats.bytes)),
        ok_text = _("删除"),
        ok_callback = function()
            UIManager:close(dlg)
            kbpages._dev_last_confirm = nil
            local removed, freed = kbpages.clearAllLocalDownloads()
            self:clearViewCaches()
            UIManager:show(InfoMessage:new{
                text = T(_("已清除 %1 个本地文件（%2）"), removed, kbpages.humanSize(freed)),
                timeout = 3,
            })
            if on_done then on_done(removed) end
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

-- 本机存储子页：下载统计 / 清除本地下载 / 清除封面缓存 / 清理残留临时文件
function KavitaBooks:showStorageDialog(on_back)
    local dialog
    local function show()
        local stats = kbpages.downloadStats()
        local limit = kbsettings.getCoverCacheLimitMB()
        local count, bytes = kbcover.cacheUsage()
        local buttons = {
            {
                {
                    text = T(_("已下载：%1 个文件 · %2"), stats.files, kbpages.humanSize(stats.bytes)),
                    enabled = false,
                    callback = function() end,
                },
            },
            {
                {
                    text = T(_("当前下载目录：%1"), shorten_middle(stats.dir, 44)),
                    enabled = false,
                    callback = function() end,
                },
            },
            {
                {
                    text = T(_("残留临时文件：%1 个（.part / .tmp）"), stats.temp),
                    enabled = false,
                    callback = function() end,
                },
            },
            {
                {
                    text = _("清除全部本地下载"),
                    enabled = stats.files > 0,
                    callback = function()
                        self:confirmClearLocalDownloads(function()
                            UIManager:close(dialog)
                            show()
                        end)
                    end,
                },
            },
            {
                {
                    text = T(_("封面缓存上限：%1"), limit == 0 and _("不限") or T(_("%1 MB"), limit)),
                    callback = function()
                        local cur = kbsettings.getCoverCacheLimitMB()
                        local next_limit = cur == 50 and 100 or cur == 100 and 200 or cur == 200 and 0 or 50
                        kbsettings.setCoverCacheLimitMB(next_limit)
                        kbcover.enforceLimit(next_limit * 1024 * 1024)
                        UIManager:close(dialog)
                        show()
                    end,
                },
            },
            {
                {
                    text = T(_("清除封面缓存（%1 个文件 · %2）"), count, kbpages.humanSize(bytes)),
                    enabled = count > 0,
                    callback = function()
                        local n = kbcover.clearCache()
                        UIManager:close(dialog)
                        show()
                        UIManager:show(InfoMessage:new{
                            text = T(_("已清除 %1 个封面缓存文件"), n),
                            timeout = 3,
                        })
                    end,
                },
            },
            {
                {
                    text = _("清理残留临时文件"),
                    enabled = stats.temp > 0,
                    callback = function()
                        local n = kbpages.cleanupStaleTempFiles()
                        UIManager:close(dialog)
                        show()
                        UIManager:show(InfoMessage:new{
                            text = T(_("已清理 %1 个残留临时文件"), n),
                            timeout = 3,
                        })
                    end,
                },
            },
            {
                {
                    text = _("返回"),
                    callback = function()
                        UIManager:close(dialog)
                        if on_back then on_back() end
                    end,
                },
            },
        }
        dialog = ButtonDialog:new{
            title = _("本机存储"),
            buttons = buttons,
        }
        UIManager:show(dialog)
    end
    show()
end

-- 插件检查更新 / 自更新（只替换插件自身文件，不修改 KOReader 内核与用户数据）
function KavitaBooks:showUpdateResultDialog(res, on_back)
    local manifest = res.manifest
    -- 展示/跳过标识：优先 version_name（Nightly 形如 0.1.0-nightly.20261219），旧清单回退 version
    local display = kbupdate.displayName(manifest)
    local full_notes = manifest.notes ~= "" and manifest.notes or _("（无更新说明）")
    local notes = full_notes
    local note_chars = util.splitToChars(notes)
    if #note_chars > 220 then
        notes = table.concat(note_chars, "", 1, 220) .. "…"
    end
    local date_text = manifest.published_at ~= "" and manifest.published_at:gsub("T", " "):sub(1, 16) or ""
    local date_block = date_text ~= "" and (T(_("发布时间：%1"), date_text) .. "\n") or ""
    -- 摘要正文不再重复标题里的版本号；长正文交给 TextViewer 稳定渲染，禁用按钮行不放多行文本
    local summary = T(_("更新包：%1 个文件，约 %2\n\n%3更新内容：\n%4\n\n更新完成后需要重启 KOReader 生效；设置与已下载书籍不受影响。"),
        #manifest.files, kbpages.humanSize(manifest.total_size), date_block, notes)
    -- 一次性守卫：立即更新 / 稍后 / 点外部关闭 / 返回 四条路径各自只执行一次，
    -- 避免更新开始后 viewer 关闭又记 skipped 版本并二次 on_back
    local started = false
    local function later()
        if started then return end
        started = true
        -- 记录「稍后」的版本（优先 version_name，Nightly 每个构建都可单独提示），
        -- 自动检查不再对同一版本反复弹窗；手动检查仍会提示
        kbsettings.setUpdateSkippedVersion(display)
        if on_back then UIManager:nextTick(on_back) end
    end
    local viewer
    viewer = TextViewer:new{
        title = T(_("发现新版本 v%1（当前 v%2）"), display, PLUGIN_VERSION),
        text = summary,
        dismissable = false,
        buttons_table = {
            { {
                text = _("查看完整更新说明"),
                callback = function()
                    UIManager:show(TextViewer:new{
                        title = _("完整更新说明"),
                        text = full_notes,
                    })
                end,
            } },
            {
                {
                    text = _("立即更新"),
                    callback = function()
                        if started then return end
                        started = true
                        kbsettings.setUpdateSkippedVersion("")
                        UIManager:close(viewer)
                        UIManager:nextTick(function()
                            self:runUpdate(res, on_back)
                        end)
                    end,
                },
                {
                    text = _("稍后"),
                    callback = function()
                        UIManager:close(viewer)
                        later()
                    end,
                },
            },
        },
        close_callback = later,
    }
    self._dev_update_dialog = viewer
    UIManager:show(viewer)
    if kbpages.waitEpdc then kbpages.waitEpdc() end
    UIManager:forceRePaint()
end

function KavitaBooks:showUpdateDialog(on_back)
    local function back()
        if on_back then UIManager:nextTick(on_back) end
    end
    -- 离线门禁：离线时只给轻提示，不再弹联网确认框
    if kbpages.guardOnlineAction and not kbpages.guardOnlineAction("update_check") then return end
    NetworkMgr:runWhenConnected(function()
        if kbpages.isExiting and kbpages.isExiting() then return end
        local busy = InfoMessage:new{ text = _("正在检查更新…"), timeout = nil }
        UIManager:show(busy)
        if kbpages.waitEpdc then kbpages.waitEpdc() end
        UIManager:forceRePaint()
        local res, err = kbupdate.check(PLUGIN_VERSION, nil, PLUGIN_VERSION_CODE)
        UIManager:close(busy)
        if kbpages.waitEpdc then kbpages.waitEpdc() end
        UIManager:forceRePaint()
        if not res then
            local dlg
            dlg = ConfirmBox:new{
                text = T(_("检查更新失败：%1"), tostring(err or _("未知错误"))),
                ok_text = _("重试"),
                cancel_text = _("关闭"),
                ok_callback = function()
                    UIManager:nextTick(function() self:showUpdateDialog(on_back) end)
                end,
                cancel_callback = back,
            }
            self._dev_update_dialog = dlg
            UIManager:show(dlg)
            return
        end
        kbsettings.setUpdateLastCheck(os.time())
        if not res.newer then
            -- 切回稳定版但当前 Nightly 的 version_code 更高：不降级；下一个稳定版发布后由「检查更新」提示升级
            local text
            if kbsettings.getUpdateChannel() ~= kbupdate.CHANNEL_NIGHTLY
                and tostring(PLUGIN_VERSION):find("%-nightly%.") then
                text = _("当前为 Nightly 版本：插件不会降级安装，下个稳定版发布后「检查更新」会提示升级；想立即回到稳定版，请手动用稳定版 zip 重装插件（设置、进度与已下载书籍不受影响）。")
            else
                text = T(_("已是最新版本（v%1）"), PLUGIN_VERSION)
            end
            local dlg
            dlg = ConfirmBox:new{
                text = text,
                no_ok_button = true,
                cancel_text = _("关闭"),
                cancel_callback = back,
            }
            self._dev_update_dialog = dlg
            UIManager:show(dlg)
            return
        end
        self:showUpdateResultDialog(res, on_back)
    end)
end

-- 打开书架时按 24 小时节流自动检查一次（默认开启；只提示，不自动覆盖）
function KavitaBooks:scheduleAutoUpdateCheck()
    if self._auto_update_check_scheduled then return end
    if not kbsettings.getUpdateAutoCheck() then return end
    if not kbsettings.isConfigured() then return end
    local last = kbsettings.getUpdateLastCheck()
    local now = os.time()
    if last > 0 and now - last < 24 * 3600 then return end
    if not NetworkMgr:isConnected() then return end
    self._auto_update_check_scheduled = true
    UIManager:scheduleIn(1.5, function()
        self._auto_update_check_scheduled = false
        if kbpages.isExiting and kbpages.isExiting() then return end
        if self.ui and self.ui.document then return end
        if not NetworkMgr:isConnected() then return end
        local res, err = kbupdate.check(PLUGIN_VERSION, nil, PLUGIN_VERSION_CODE)
        if kbpages.isExiting and kbpages.isExiting() then return end
        if not res then
            logger.info("KavitaBooks: auto update check failed", tostring(err))
            return
        end
        kbsettings.setUpdateLastCheck(os.time())
        if not res.newer then return end
        if kbsettings.getUpdateSkippedVersion() == kbupdate.displayName(res.manifest) then return end
        self:showUpdateResultDialog(res, nil)
    end)
end

function KavitaBooks:runUpdate(res, on_back)
    if not res or not res.manifest then return end
    local manifest = res.manifest
    local display = kbupdate.displayName(manifest)
    local total = manifest.total_size
    local toast = kbpages.showProgressToast(T(_("正在更新 v%1"), display), total, _("准备更新…"))
    local started = socket.gettime()
    local last_ui = -1
    local dumped = false
    local is_dev = os.getenv("KAVITA_DEV_AUTO") ~= nil
    local cancel_after = is_dev and tonumber(os.getenv("KAVITA_DEV_UPDATE_CANCEL_AFTER") or "") or nil
    local dump_at = is_dev and tonumber(os.getenv("KAVITA_DEV_UPDATE_DUMP_AT") or "") or nil
    local dump_path = is_dev and os.getenv("KAVITA_DEV_UPDATE_DUMP_PATH") or nil
    local kbdlg = require("kbdlg")
    local on_poll = function()
        if cancel_after and not toast.cancelled and (socket.gettime() - started) >= cancel_after then
            toast:cancel()
            return false
        end
        if kbdlg.drainInputForCancel(toast) then return false end
    end
    local on_progress = function(written, expected)
        if kbdlg.drainInputForCancel(toast) then return false end
        if cancel_after and not toast.cancelled and (socket.gettime() - started) >= cancel_after then
            toast:cancel()
            return false
        end
        local now = socket.gettime()
        local need_dump = dump_at and dump_path and not dumped and expected > 0
            and written / expected >= dump_at
        if (last_ui < 0 or now - last_ui >= 0.3 or need_dump) and not toast.cancelled then
            last_ui = now
            toast:setProgress(written, expected)
            UIManager:forceRePaint()
        end
        if need_dump then
            dumped = true
            if kbpages.waitEpdc then kbpages.waitEpdc() end
            UIManager:setDirty("all", "full")
            UIManager:forceRePaint()
            pcall(function() Device.screen.bb:writePNG(dump_path) end)
            logger.info("KavitaBooks: devAuto update dump", dump_path)
        end
        if toast.cancelled then return false end
    end
    local ok, err = kbupdate.install(manifest, res.manifest_url, { on_progress = on_progress, on_poll = on_poll })
    toast:close()
    if not ok then
        if err == "cancelled" or toast.cancelled then
            logger.info("KavitaBooks: plugin update cancelled")
            UIManager:show(InfoMessage:new{ text = _("已取消更新，插件文件未改动"), timeout = 3 })
        else
            logger.warn("KavitaBooks: plugin update failed", err)
            UIManager:show(InfoMessage:new{
                text = T(_("更新失败：%1"), tostring(err or _("未知错误"))),
                timeout = TIMEOUT_ERROR,
            })
        end
        if on_back then UIManager:scheduleIn(3.2, function()
            if kbpages.isExiting and kbpages.isExiting() then return end
            on_back()
        end) end
        return
    end
    logger.info("KavitaBooks: plugin updated", display)
    UIManager:nextTick(function()
        local rok = pcall(function()
            if UIManager.askForRestart then
                UIManager:askForRestart(T(_("已更新到 v%1，重启 KOReader 后生效。"), display))
            else
                UIManager:show(ConfirmBox:new{
                    text = T(_("已更新到 v%1，请手动重启 KOReader 生效。"), display),
                    no_ok_button = true,
                    cancel_text = _("关闭"),
                })
            end
        end)
        if not rok then
            UIManager:show(ConfirmBox:new{
                text = T(_("已更新到 v%1，请手动重启 KOReader 生效。"), display),
                no_ok_button = true,
                cancel_text = _("关闭"),
            })
        end
    end)
end

-- 高级设置子表（B-06）：Kavita REST API（可选）与重新检测 / 图例 / 数据契约（云同步目录统一在「编辑连接」内）
function KavitaBooks:showAdvancedSettingsDialog(on_back)
    local hub
    local function close_hub()
        if hub then
            UIManager:close(hub)
            hub = nil
        end
    end
    local function reopen()
        close_hub()
        self:showAdvancedSettingsDialog(on_back)
    end
    local function back()
        close_hub()
        if on_back then UIManager:nextTick(on_back) end
    end
    local buttons = {}
    if kbsettings.getBookSourceType() == "kavita" then
        local enabled = kbsettings.getApiEnhanced()
        local has_server = kbsettings.getServer() ~= ""
        local rest_text
        if has_server then
            rest_text = T(_("Kavita REST API（可选）：%1 · %2"),
                enabled and _("开") or _("关"), rest_status_text())
        else
            rest_text = _("Kavita REST API（可选）：填好服务器后自动检测")
        end
        buttons[#buttons + 1] = {
            {
                text = rest_text,
                enabled = has_server,
                callback = function()
                    kbsettings.setApiEnhanced(not kbsettings.getApiEnhanced())
                    self:resetDataClients()
                    reopen()
                end,
            },
        }
        buttons[#buttons + 1] = {
            {
                text = _("重新检测 REST API"),
                enabled = enabled and has_server,
                callback = function()
                    if kbpages.guardOnlineAction and not kbpages.guardOnlineAction("remote_browse") then return end
                    close_hub()
                    NetworkMgr:runWhenConnected(function()
                        if kbpages.isExiting and kbpages.isExiting() then return end
                        local busy = InfoMessage:new{ text = _("正在检测 Kavita REST API…"), timeout = nil }
                        UIManager:show(busy)
                        if kbpages.waitEpdc then kbpages.waitEpdc() end
                        UIManager:forceRePaint()
                        local ok, err = kbapi.probe(true)
                        UIManager:close(busy)
                        local msg
                        if ok then
                            msg = _("Kavita REST API 可用")
                        else
                            msg = T(_("Kavita REST API 不可用：%1"), tostring(err or _("未知错误")))
                        end
                        reopen()
                        UIManager:show(InfoMessage:new{ text = msg, timeout = 3 })
                    end)
                end,
            },
        }
    end
    buttons[#buttons + 1] = {
        {
            text = _("图例") .. "…",
            callback = function()
                UIManager:show(TextViewer:new{
                    title = _("图例"),
                    text = _("图例：空心云 = 未下载；云 + 勾 = 已下载（多卷显示已下载本数）。"),
                })
            end,
        },
    }
    buttons[#buttons + 1] = {
        {
            text = _("数据契约") .. "…",
            callback = function()
                UIManager:show(TextViewer:new{
                    title = _("数据契约"),
                    text = _([[数据契约（与 Android / Apple 一致）：
• 文档指纹：partialMD5（KOReader 12 个偏移点 × 1024 字节），小写十六进制。
• 进度文件：schema / document / progress / percentage / device / device_id / updated_at；WebDAV 条件写 If-Match / If-None-Match，412 冲突重读合并重试（最多 2 次）并回读校验。
• 云同步元数据：schema 1（document / title / author / ext / size / added_at / updated_at / device / device_id），按 docHash 存放；仅同步「本地导入」的书，书源只读、不提供上传入口。]]),
                })
            end,
        },
    }
    buttons[#buttons + 1] = {
        { text = _("返回"), callback = back },
    }
    hub = ButtonDialog:new{
        title = _("高级设置"),
        buttons = buttons,
    }
    UIManager:show(hub)
end

-- 计算会影响书架内容的设置签名：未改设置点「关闭」时不重拉远端书架
local function settings_reload_sig()
    return table.concat({
        kbsettings.getBookSourceType(),
        kbsettings.getServer(),
        kbsettings.getApiKey(),
        kbsettings.getOpdsUrl(),
        kbsettings.getOpdsUsername(),
        kbsettings.getOpdsPassword(),
        kbsettings.getWebdavUrl(),
        kbsettings.getWebdavUsername(),
        kbsettings.getWebdavPassword(),
        kbsettings.getDownloadDir(),
        kbsettings.getShelfName(),
        tostring(kbsettings.getShowStatsHome()),
        kbsettings.getCloudSyncUrl(),
        kbsettings.getCloudSyncUsername(),
        kbsettings.getCloudSyncPassword(),
        tostring(kbsettings.getCloudSyncReuseWebdav()),
    }, "\0")
end

-- 设置总览页（B-06：5 组：连接 / 阅读与书架 / 下载与存储 / 更新 / 关于与说明；次要功能收进高级设置）
function KavitaBooks:showSettingsDialog(on_saved, state)
    state = state or {
        orig_sig = settings_reload_sig(),
        orig_configured = kbsettings.isConfigured(),
    }
    local hub
    -- SimpleUI 原生面板会把 ButtonDialog 接管成 SUIWindow 横向分页，滚动偏移始终为 0；
    -- 这里仅在其窗口确为栈顶时读取/恢复页码，未安装或未接管时保持原生 ButtonDialog 滚动逻辑。
    local function current_sui_sheet_window()
        local ok, SUIWindow = pcall(require, "engines/sui_window")
        if not ok or type(SUIWindow) ~= "table" then return nil end
        local instances = SUIWindow._open_instances
        local stack = UIManager._window_stack
        if type(instances) ~= "table" or type(stack) ~= "table" then return nil end
        local top = stack[#stack]
        local top_widget = top and top.widget
        if not top_widget then return nil end
        for i = #instances, 1, -1 do
            local win = instances[i]
            if win and win._wrapper == top_widget then return win end
        end
        return nil
    end
    local function remember_scroll()
        if hub and type(hub.getScrolledOffset) == "function" then
            local off = hub:getScrolledOffset()
            if off and type(off.y) == "number" then
                state.scroll_x = off.x or 0
                state.scroll_y = off.y
            end
        end
        local sheet = current_sui_sheet_window()
        if sheet and type(sheet._current_page) == "number" and sheet._current_page > 1 then
            state.sui_page = sheet._current_page
        else
            state.sui_page = nil
        end
    end
    local function close_hub()
        remember_scroll()
        if hub then UIManager:close(hub) end
    end
    local function reopen_hub()
        close_hub()
        self:showSettingsDialog(on_saved, state)
    end
    local function finish()
        close_hub()
        if on_saved and (not state.orig_configured or settings_reload_sig() ~= state.orig_sig) then
            UIManager:nextTick(on_saved)
        end
    end
    local function back_to_settings()
        self:showSettingsDialog(on_saved, state)
    end
    -- 切换更新通道：写设置 → 清节流/跳过记录（新通道尽快检查、可重新提示）→ 立即检查更新一次
    local function switch_update_channel(target)
        kbsettings.setUpdateChannel(target)
        kbsettings.setUpdateLastCheck(0)
        kbsettings.setUpdateSkippedVersion("")
        close_hub()
        self:showUpdateDialog(back_to_settings)
    end
    local function group_header(text)
        return { { text = text, enabled = false, callback = function() end } }
    end
    local stats = kbpages.downloadStats()
    local buttons = {
        group_header(_("连接")),
        {
            {
                text = T(_("书源：%1"), kbsettings.getBookSourceLabel()),
                enabled = false,
                callback = function() end,
            },
        },
        {
            {
                text = T(_("进度源：%1"), kbsettings.getProgressSourceLabel()),
                enabled = false,
                callback = function() end,
            },
        },
        {
            {
                text = T(_("云同步目录：%1"), kbsettings.isCloudSyncConfigured() and _("已配置") or _("未配置")),
                enabled = false,
                callback = function() end,
            },
        },
        {
            {
                text = _("编辑连接…"),
                callback = function()
                    close_hub()
                    self:showConnectionDialog(back_to_settings)
                end,
            },
        },
        {
            {
                text = _("同步说明…"),
                callback = function()
                    close_hub()
                    self:showKosyncHelp(back_to_settings)
                end,
            },
        },
        {
            {
                text = _("高级设置…"),
                callback = function()
                    close_hub()
                    self:showAdvancedSettingsDialog(back_to_settings)
                end,
            },
        },
        group_header(_("阅读与书架")),
        {
            {
                text = T(_("书架名称：%1…"), kbsettings.getShelfName()),
                callback = function()
                    close_hub()
                    self:showShelfNameDialog(back_to_settings)
                end,
            },
        },
        {
            {
                text = _("阅读统计与目标…"),
                callback = function()
                    close_hub()
                    kbpages.showStats(self, back_to_settings)
                end,
            },
        },
        {
            {
                text = T(_("首页显示阅读概览：%1"), kbsettings.getShowStatsHome() and _("开") or _("关")),
                callback = function()
                    kbsettings.setShowStatsHome(not kbsettings.getShowStatsHome())
                    reopen_hub()
                    UIManager:show(InfoMessage:new{
                        text = kbsettings.getShowStatsHome() and _("首页阅读概览已开启") or _("首页阅读概览已关闭"),
                        timeout = 3,
                    })
                end,
            },
        },
        {
            {
                text = T(_("封面大小：%1（点按切换）"), ({ small = _("小"), medium = _("中"), large = _("大") })[kbsettings.getCoverSize()] or _("中")),
                callback = function()
                    local order = { small = "medium", medium = "large", large = "small" }
                    kbsettings.setCoverSize(order[kbsettings.getCoverSize()] or "medium")
                    UIManager:broadcastEvent(Event:new("CoverSizeChanged"))
                    reopen_hub()
                end,
            },
        },
        {
            {
                text = (function()
                    local label = kbsettings.getPerfMode() == "smooth" and _("流畅") or _("省内存")
                    if kbsettings.getPerfModeSetting() == nil then
                        return T(_("阅读性能：%1（默认 · 点按切换）"), label)
                    end
                    return T(_("阅读性能：%1（点按切换）"), label)
                end)(),
                callback = function()
                    local next_mode = kbsettings.getPerfMode() == "saving" and "smooth" or "saving"
                    kbsettings.setPerfMode(next_mode)
                    UIManager:broadcastEvent(Event:new("PerfModeChanged"))
                    reopen_hub()
                end,
            },
        },
        {
            {
                text = kbsettings.getMemoryInfoLabel(),
                enabled = false,
                callback = function() end,
            },
        },
        {
            {
                text = T(_("工具栏显示搜索与过滤：%1"), kbsettings.getToolbarSearch() and _("开") or _("关")),
                callback = function()
                    kbsettings.setToolbarSearch(not kbsettings.getToolbarSearch())
                    UIManager:broadcastEvent(Event:new("ToolbarSearchChanged"))
                    reopen_hub()
                end,
            },
        },
        {
            {
                text = T(_("启动时进入墨栈书架：%1"), kbsettings.getAutoOpenOnStartup() and _("开") or _("关")),
                callback = function()
                    kbsettings.setAutoOpenOnStartup(not kbsettings.getAutoOpenOnStartup())
                    reopen_hub()
                    UIManager:show(InfoMessage:new{
                        text = _("启动时进入墨栈书架将在下次启动 KOReader 时生效"),
                        timeout = 2.5,
                    })
                end,
            },
        },
        {
            {
                text = T(_("退出书籍后返回书架：%1"), kbsettings.getReturnToBookshelf() and _("开") or _("关")),
                callback = function()
                    kbsettings.setReturnToBookshelf(not kbsettings.getReturnToBookshelf())
                    if not kbsettings.getReturnToBookshelf() then
                        pcall(function() kbpages.clearReturnState() end)
                    end
                    reopen_hub()
                end,
            },
        },
        group_header(_("下载与存储")),
        {
            {
                text = T(_("下载目录：%1…"), shorten_middle(stats.dir, 44)),
                callback = function()
                    close_hub()
                    self:showDownloadDirDialog(back_to_settings)
                end,
            },
        },
        {
            {
                text = T(_("本机存储（已下载 %1 个文件 · %2）…"), stats.files, kbpages.humanSize(stats.bytes)),
                callback = function()
                    close_hub()
                    self:showStorageDialog(back_to_settings)
                end,
            },
        },
        group_header(_("更新")),
        {
            {
                text = T(_("检查更新（当前 v%1）…"), PLUGIN_VERSION),
                callback = function()
                    close_hub()
                    self:showUpdateDialog(back_to_settings)
                end,
            },
        },
    }
    -- 更新通道（仅公开构建支持 Nightly；内部构建 supportsNightly()=false 不显示）
    if kbupdate.supportsNightly() then
        local channel_label = kbsettings.getUpdateChannel() == kbupdate.CHANNEL_NIGHTLY
            and _("Nightly（尝鲜）") or _("稳定版")
        buttons[#buttons + 1] = {
            {
                text = T(_("更新通道：%1"), channel_label),
                callback = function()
                    if kbsettings.getUpdateChannel() == kbupdate.CHANNEL_NIGHTLY then
                        -- 切回稳定版：不降级；若当前 Nightly code 更高，showUpdateDialog 会提示等下一个稳定版
                        UIManager:nextTick(function() switch_update_channel(kbupdate.CHANNEL_STABLE) end)
                    else
                        local dlg
                        dlg = ConfirmBox:new{
                            text = _("Nightly 尝鲜版跟随 main 分支自动构建，可能不稳定或包含未完成改动。\n\n请注意：\n1. 切回稳定通道不会降级：当前 Nightly 版本号高于稳定版，插件不会安装更旧的稳定版，会继续保留当前 Nightly 版本；\n2. 下一个稳定版发布后，检查更新会提示升级到稳定版（只提示，不会自动安装）；\n3. 想立即回到当前稳定版，需要手动用稳定版 zip 重装插件（覆盖插件目录后重启 KOReader）；插件设置、阅读进度与已下载书籍不受影响。\n\n切换到 Nightly 尝鲜通道？"),
                            ok_text = _("切换"),
                            cancel_text = _("取消"),
                            ok_callback = function()
                                UIManager:nextTick(function() switch_update_channel(kbupdate.CHANNEL_NIGHTLY) end)
                            end,
                            cancel_callback = function() end,
                        }
                        self._dev_update_dialog = dlg
                        UIManager:show(dlg)
                    end
                end,
            },
        }
    end
    buttons[#buttons + 1] = {
        {
            text = T(_("自动检查更新：%1"), kbsettings.getUpdateAutoCheck() and _("开") or _("关")),
            callback = function()
                kbsettings.setUpdateAutoCheck(not kbsettings.getUpdateAutoCheck())
                reopen_hub()
            end,
        },
    }
    buttons[#buttons + 1] = group_header(_("关于与说明"))
    -- 界面语言：默认跟随 KOReader（Android 上随系统语言）；也可手动指定简体中文 / English（重启 KOReader 生效）
    local function ui_language_label(v)
        if v == "zh" then return "简体中文" end
        if v == "en" then return "English" end
        return _("跟随 KOReader")
    end
    buttons[#buttons + 1] = {
        {
            text = T(_("界面语言：%1…"), ui_language_label(kbsettings.getUILanguage())),
            callback = function()
                kbpages.showSortDialog(_("界面语言"), {
                    { value = "auto", label = _("跟随 KOReader") },
                    { value = "zh", label = "简体中文" },
                    { value = "en", label = "English" },
                }, kbsettings.getUILanguage(), function(v)
                    if v == kbsettings.getUILanguage() then return end
                    kbsettings.setUILanguage(v)
                    reopen_hub()
                    local msg = _("重启 KOReader 后界面语言生效。")
                    if UIManager.askForRestart then
                        UIManager:askForRestart(msg)
                    else
                        UIManager:show(InfoMessage:new{ text = msg, timeout = 3 })
                    end
                end)
            end,
        },
    }
    buttons[#buttons + 1] = {
        {
            text = _("安全说明 / 关于…"),
            callback = function()
                close_hub()
                self:showAboutDialog(back_to_settings)
            end,
        },
    }
    buttons[#buttons + 1] = {
        {
            text = _("关闭"),
            callback = function() finish() end,
        },
    }
    hub = ButtonDialog:new{
        title = T(_("%1设置"), kbsettings.getShelfName()),
        buttons = buttons,
    }
    if state.scroll_y and state.scroll_y > 0 then
        hub:setScrolledOffset({ x = state.scroll_x or 0, y = state.scroll_y })
    end
    UIManager:show(hub)
    if type(state.sui_page) == "number" and state.sui_page > 1 then
        local sheet = current_sui_sheet_window()
        if sheet and type(sheet._total_pages) == "number" then
            local page = math.max(1, math.min(state.sui_page, sheet._total_pages))
            if sheet._current_page ~= page then
                sheet._current_page = page
                if type(sheet._repaint) == "function" then
                    pcall(function() sheet:_repaint() end)
                end
            end
        end
    end
end

-- 关闭书籍时触发：若这本书是从 Kavita 书架打开的，稍后回到书架并恢复上次页面/位置。
-- 只监听 KOReader 标准事件，不改内核也不依赖 SimpleUI 私有实现；内部重载由 kbpages 侧过滤。
function KavitaBooks:onCloseDocument()
    if self.ui and self.ui.document then
        local file, progress
        local ok_file, doc_file = pcall(function() return self.ui.document.file end)
        if ok_file then file = doc_file end
        pcall(function()
            if self.ui.doc_settings and self.ui.doc_settings.readSetting then
                progress = self.ui.doc_settings:readSetting("percent_finished")
            end
        end)
        pcall(function() kbpages.noteReaderClosed(file, progress) end)
        pcall(function() kbwebdavsync.onCloseDocument(self) end)
        pcall(function() kbpages.handleDocumentClosed(file) end)
    end
end

function KavitaBooks:onReaderReady()
    if self.ui and self.ui.document then
        pcall(function() kbpages.noteReaderReady(self) end)
        pcall(function() kbwebdavsync.onReaderReady(self) end)
    end
end

function KavitaBooks:onPageUpdate()
    pcall(function() kbpages.noteReaderActivity() end)
    if self.ui and self.ui.document then
        pcall(function() kbwebdavsync.onPageUpdate(self) end)
    end
end

function KavitaBooks:onShowingReader()
    if self.ui and not self.ui.document then
        if kbpages.isOpeningBook and kbpages.isOpeningBook() then
            return false
        end
        pcall(function() kbpages.closeAll() end)
    end
    return false
end

function KavitaBooks:onSuspend()
    pcall(function() kbwebdavsync.onSuspend(self) end)
end

function KavitaBooks:onResume()
    if self.ui and self.ui.document then
        pcall(function() kbwebdavsync.onResume(self) end)
    end
end

function KavitaBooks:onNetworkConnected()
    pcall(function() kbwebdavsync.onNetworkConnected(self) end)
    pcall(function() kboffline.markOnline() end)
end

-- 读完一话（翻到文末后再翻页）时触发：从 Kavita 系列打开的书弹出「退出 / 接着下一话」
function KavitaBooks:onEndOfBook()
    if self.ui and self.ui.document then
        local handled = false
        local ok, result = pcall(function() return kbpages.handleEndOfBook(self) end)
        if ok then handled = result and true or false end
        if handled then return true end
    end
end

function KavitaBooks:onFlushSettings()
    kbsettings.flush()
    kbstats.flush()
end

return KavitaBooks