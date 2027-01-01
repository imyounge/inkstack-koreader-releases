--[[--
Kavita 下载对话框与批量下载流程（自 kbpages.lua 拆出，2026-12-20 kbpages 拆分 ①）
  - 下载进度弹窗：showProgressToast(kbpages, title_text, expected, initial_text)
  - 批量下载目标收集：collectVolumeDownloadTargets / collectSeriesDownloadTargets
  - 串行批量下载：runBatchDownload
  - 下载确认框：confirmDownloadVolumes / confirmDownloadSeries
调用约定：kbpages.lua 保留同名公开薄包装并在调用时按需 require 本模块；
本模块所有函数首参 kbpages 为父模块表（读取 kbpages.* 公有方法与 kbpages._helpers 内部 helper），
不在顶层加载 kbpages（避免循环依赖）；行为与原 kbpages.lua 中实现逐字一致。
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local NetworkMgr = require("ui/network/manager")
local ProgressWidget = require("ui/widget/progresswidget")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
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

local kbopds = require("kbopds")
local kbdownload = require("kbdownload")
local kbsettings = require("kbsettings")

local kbdlg = {}

-- 下载期间排空输入队列（有上限，防事件洪水饿死下载）：
-- UIManager:drainInput() 单次只调用一次 Input:waitEvent，在 macOS SDL / Android / evdev 上
-- 连续的 MouseMotion / TouchMove / Down+Up 会把真正的 Tap 事件堵在队列后好几秒。
function kbdlg.drainInputForCancel(toast, max_iters)
    if toast and toast.cancelled then return true end
    local Input = Device and Device.input
    local time_mod
    if Input and type(Input.waitEvent) == "function" and type(UIManager.handleInputEvent) == "function" then
        local ok_t, mod = pcall(require, "ui/time")
        if ok_t and mod and type(mod.now) == "function" then
            time_mod = mod
        end
    end
    if not time_mod then
        if UIManager.drainInput then
            pcall(UIManager.drainInput, UIManager)
        end
        return (toast and toast.cancelled) == true
    end
    local limit = tonumber(max_iters) or 64
    if limit < 1 then limit = 1 end
    -- macOS/桌面 SDL3 在同步下载期间单次 SDL_WaitEventTimeout(..., 0) 仅推进极小一段 Cocoa 事件循环，
    -- 实测连续 1 次 nil 返回会让点击事件滞后 ~10 个分片（1.5s+）；SDL 下允许最多空轮询 20 次（约 0.5-2ms），
    -- 其它平台（evdev/Android）保持 1 次即停，避免无效轮询。
    -- 注意：macOS 桌面端 Device.model 为 "macOS"（并非 "SDL"），须以 Device:isSDL() 判断。
    local is_sdl = Device and type(Device.isSDL) == "function" and Device:isSDL()
    local max_empty = is_sdl and 20 or 1
    local empty_count = 0
    for _ = 1, limit do
        local now = time_mod.now()
        local ok_w, input_events = pcall(Input.waitEvent, Input, now, now)
        if not ok_w then break end
        if not input_events then
            empty_count = empty_count + 1
            if empty_count >= max_empty then break end
        else
            empty_count = 0
            -- Input:waitEvent 返回空表 {} 表示消费了不产生高层 Event 的底层事件
            -- （如 TouchMove/ABS_MT 中间包），队列可能仍有待处理事件，仅在 nil（队列已空）或 onInputError 时停止。
            if input_events[1] and UIManager.event_hook and UIManager.event_hook.execute then
                UIManager.event_hook:execute("InputEvent")
            end
            local hit_error = false
            for __, ev in ipairs(input_events) do
                if ev and ev.handler == "onInputError" then
                    hit_error = true
                    break
                end
                UIManager:handleInputEvent(ev)
                if toast and toast.cancelled then return true end
            end
            if hit_error or (toast and toast.cancelled) then break end
        end
    end
    return (toast and toast.cancelled) == true
end

-- 下载进度弹窗：圆角卡片 + 标题 + 百分比 + 进度条 + 取消按钮（FR-06）
-- 尺寸用 dp（scaleBySize）换算，Kindle（167ppi / 300ppi）上都不会显得过小或过宽。
-- 下载是同步阻塞调用，回调里通过 kbdlg.drainInputForCancel() 排空输入队列，让取消按钮的点击能及时生效
function kbdlg.showProgressToast(kbpages, title_text, expected, initial_text)
    local Screen = Device.screen
    local function px(dp) return Screen:scaleBySize(dp) end
    local screen_w, screen_h = Screen:getWidth(), Screen:getHeight()
    local screen_dimen = Geom:new{ x = 0, y = 0, w = screen_w, h = screen_h }
    local card_w = math.min(math.floor(screen_w * 0.64), px(270))
    local pad = px(14)
    local inner_w = card_w - pad * 2

    local title_fs = 16
    -- 兼容旧版 KOReader：TextWidget 无静态 getTextHeight，用临时实例实测行高
    local title_lh
    do
        local tw = TextWidget:new{ text = "测Ag", face = Font:getFace("cfont", title_fs), bold = true }
        title_lh = tw:getSize().h
        if tw.free then tw:free() end
    end
    local title = TextBoxWidget:new{
        text = title_text or "",
        face = Font:getFace("cfont", title_fs),
        bold = true,
        width = inner_w,
        height = math.ceil(title_lh * 2),
        alignment = "center",
        height_overflow_show_ellipsis = true,
    }
    local pct = TextWidget:new{
        text = initial_text or _("准备下载…"),
        face = Font:getFace("cfont", 14),
        bold = false,
    }
    local bar_h = math.max(5, px(6))
    local bar = ProgressWidget:new{
        width = inner_w, height = bar_h,
        margin_h = 1, margin_v = 1, radius = math.floor(bar_h / 2), bordersize = 1,
        bordercolor = Blitbuffer.COLOR_BLACK,
        bgcolor = Blitbuffer.COLOR_GRAY_E,
        fillcolor = Blitbuffer.COLOR_BLACK,
        percentage = 0,
    }
    local toast = { cancelled = false }

    local cancel_btn = Button:new{
        text = _("取消"),
        text_font_size = 15,
        text_font_bold = false,
        bordersize = 1,
        radius = px(17),
        padding_h = px(24),
        padding_v = px(9),
        margin = 0,
        callback = function()
            -- flash_ui 开启时 Button:onTapSelectButton() 会在 callback 返回后立即 forceRePaint()，避免重复全刷
            local skip_repaint = G_reader_settings and not G_reader_settings:isFalse("flash_ui")
            toast:cancel(skip_repaint)
        end,
    }

    local vg = VerticalGroup:new{
        align = "center",
        title,
        VerticalSpan:new{ width = px(6) },
        pct,
        VerticalSpan:new{ width = px(8) },
        bar,
        VerticalSpan:new{ width = px(10) },
        cancel_btn,
    }
    local frame = FrameContainer:new{
        bordersize = 2,
        color = Blitbuffer.COLOR_BLACK,
        margin = 0,
        padding_top = pad, padding_bottom = pad,
        padding_left = pad, padding_right = pad,
        background = Blitbuffer.COLOR_WHITE,
        radius = px(10),
        vg,
    }
    local root = InputContainer:new{
        dimen = screen_dimen:copy(),
        ges_events = {
            -- 吞掉弹窗外的点击 / 长按 / 滑动 / 拖拽，避免穿透到底下书架
            TapBlock = { GestureRange:new{ ges = "tap", range = function() return root.dimen end } },
            HoldBlock = { GestureRange:new{ ges = "hold", range = function() return root.dimen end } },
            SwipeBlock = { GestureRange:new{ ges = "swipe", range = function() return root.dimen end } },
            PanBlock = { GestureRange:new{ ges = "pan", range = function() return root.dimen end } },
        },
        key_events = {
            Back = { { "Back" } },
        },
    }
    function root:onTapBlock() return true end
    function root:onHoldBlock() return true end
    function root:onSwipeBlock() return true end
    function root:onPanBlock() return true end
    function root:onBack()
        toast:cancel()
        return true
    end
    cancel_btn.show_parent = root
    root.cancel_btn = cancel_btn
    root[1] = CenterContainer:new{
        dimen = screen_dimen:copy(),
        frame,
    }
    UIManager:show(root)
    kbpages.waitEpdc()
    UIManager:forceRePaint()

    function toast:setTitle(title_text)
        if toast.cancelled then return end
        kbpages.waitEpdc()
        title:setText(title_text or "")
        vg:resetLayout()
        UIManager:setDirty(root, "ui", frame.dimen or screen_dimen)
    end
    function toast:setProgress(written, expected_total)
        if toast.cancelled then return end
        kbpages.waitEpdc()
        local ratio, text
        if expected_total and expected_total > 0 then
            ratio = math.min(0.995, written / expected_total)
            text = string.format("%d%% · %s / %s", math.floor(ratio * 100), kbpages.humanSize(written), kbpages.humanSize(expected_total))
        else
            ratio = 0
            text = T(_("已下载 %1"), kbpages.humanSize(written))
        end
        bar.percentage = ratio
        pct:setText(text)
        vg:resetLayout()
        UIManager:setDirty(root, "ui", frame.dimen or screen_dimen)
    end
    function toast:cancel(skip_repaint)
        if toast.cancelled then return end
        toast.cancelled = true
        kbpages.waitEpdc()
        cancel_btn:setText(_("正在取消…"))
        cancel_btn:disableWithoutDimming()
        vg:resetLayout()
        UIManager:setDirty(root, "ui", frame.dimen or screen_dimen)
        if not skip_repaint then
            UIManager:forceRePaint()
        end
    end
    function toast:close()
        local region = frame.dimen or screen_dimen
        UIManager:close(root, "ui", region)
        if not (kbpages.isExiting and kbpages.isExiting()) then
            kbpages.waitEpdc()
            UIManager:forceRePaint()
        end
    end
    return toast
end


------------------------------------------------------------------------
-- 多选批量下载：系列多选（首页/资料库）或卷册多选（系列列表/网格）
-- 只补齐本机还没有的有效文件；串行下载、逐个校验、哈希去重；不自动打开书。
------------------------------------------------------------------------

-- 卷册多选 → 待下载目标（跳过已有有效本地文件）
function kbdlg.collectVolumeDownloadTargets(kbpages, entries, series_title, series_key, opts)
    if type(series_key) == "table" then
        opts = series_key
        series_key = opts.series_key
    end
    opts = opts or {}
    local skey = kbpages.normalizeSeriesKey(series_key or opts.series_key)
    local targets, seen = {}, {}
    local skipped = 0
    local title = series_title or _("系列")
    for _, e in ipairs(entries or {}) do
        if e and e.kind == "book" and e.book and e.book.download_url then
            local target_dir, computed_path = kbpages.bookPath(title, e.book, skey)
            local existing = (e.local_path and kbpages.isValidLocalFile(e.local_path))
                or (kbpages.resolveExistingBookPath(title, e.book, skey, opts) ~= nil)
            if existing then
                skipped = skipped + 1
            elseif not seen[computed_path] then
                seen[computed_path] = true
                targets[#targets + 1] = {
                    series_title = title,
                    series_key = skey,
                    book = e.book,
                    entry = e,
                    dir = target_dir,
                    path = computed_path,
                }
            end
        end
    end
    return targets, skipped
end

-- 系列多选 → 逐个读取系列 OPDS feed，汇总尚未下载的卷册
-- fetch_feed 可注入（单测用）；opts 支持 should_cancel() / on_progress(idx, total, title)
-- 返回 targets, skipped, failed_series, cancelled
function kbdlg.collectSeriesDownloadTargets(kbpages, series_entries, fetch_feed, opts)
    fetch_feed = fetch_feed or function(url) return kbopds.fetchFeed(url) end
    opts = opts or {}
    local targets, seen_paths = {}, {}
    local skipped, failed_series = 0, 0
    local cancelled = false
    local total = #(series_entries or {})
    local should_cancel = opts.should_cancel
    local on_progress = opts.on_progress
    for idx, e in ipairs(series_entries or {}) do
        if should_cancel and should_cancel() then
            cancelled = true
            break
        end
        if on_progress then
            pcall(on_progress, idx, total, e and e.text or "")
        end
        if e and e.kind == "series" then
            local url = e.href or (e.id and kbopds.series_url(e.id)) or nil
            local feed, err
            if url then feed, err = fetch_feed(url) end
            if should_cancel and should_cancel() then
                cancelled = true
                break
            end
            if not feed then
                failed_series = failed_series + 1
                logger.warn("KavitaBooks: batch series fetch failed", tostring(e.id or ""), tostring(err))
            else
                local books = kbopds.parse_feed(feed, "book")
                local title = e.text or _("系列")
                local skey = kbpages.seriesKeyFor(e)
                for _, b in ipairs(books) do
                    if b and b.download_url then
                        local dir, path = kbpages.bookPath(title, b, skey)
                        if kbpages.resolveExistingBookPath(title, b, skey, opts) then
                            skipped = skipped + 1
                        elseif not seen_paths[path] then
                            seen_paths[path] = true
                            targets[#targets + 1] = {
                                series_title = title,
                                series_key = skey,
                                book = b,
                                dir = dir,
                                path = path,
                            }
                        end
                    end
                end
            end
        end
    end
    return targets, skipped, failed_series, cancelled
end

-- 串行下载 targets；沿用单本下载的 .part 清理、完整性校验、replaceFile 与 docHash 去重。
-- opts.on_finish(result) 在弹窗/汇总前调用（用于刷新列表/退出多选）；result = {done, skipped, failed, cancelled}
function kbdlg.runBatchDownload(kbpages, targets, opts)
    opts = opts or {}
    local total = #targets
    if total == 0 then
        if opts.on_finish then pcall(opts.on_finish, { done = 0, skipped = 0, failed = 0, cancelled = false }) end
        return
    end
    NetworkMgr:runWhenConnected(function()
        if kbpages.isExiting and kbpages.isExiting() then return end
        local started = socket.gettime and socket.gettime() or os.time()
        local cancel_after = tonumber(opts.cancel_after)
        local done, skipped, failed = 0, tonumber(opts.skipped_initial) or 0, 0
        local cancelled = false
        local first_err
        local first_book = targets[1] and targets[1].book or {}
        local toast = kbdlg.showProgressToast(kbpages,
            T(_("正在下载 %1/%2：%3"), 1, total, kbpages._helpers.shorten_chars(first_book.text or "", 16)),
            kbpages.parseSizeBytes(first_book.size))
        local finished = false
        local function finish()
            if finished then return end
            finished = true
            if toast then toast:close() end
            local result = { done = done, skipped = skipped, failed = failed, cancelled = cancelled }
            if opts.on_finish then pcall(opts.on_finish, result) end
            if cancelled then
                if skipped == 0 and failed == 0 then
                    if done > 0 then
                        UIManager:show(InfoMessage:new{ text = T(_("已取消下载（已下载 %1 本）"), done), timeout = 3 })
                    else
                        UIManager:show(InfoMessage:new{ text = _("已取消下载"), timeout = 3 })
                    end
                else
                    local parts = {}
                    if done > 0 then parts[#parts + 1] = T(_("已下载 %1 本"), done) end
                    if skipped > 0 then parts[#parts + 1] = T(_("跳过 %1 本"), skipped) end
                    if failed > 0 then parts[#parts + 1] = T(_("失败 %1 本"), failed) end
                    local cmsg = T(_("已取消下载（%1）"), table.concat(parts, "，"))
                    if first_err and failed >= 1 then
                        cmsg = cmsg .. "\n" .. tostring(first_err)
                    end
                    UIManager:show(InfoMessage:new{ text = cmsg, timeout = 5 })
                end
                return
            end
            local msg
            local extra = tonumber(opts.extra_failed_series) or 0
            if failed == 0 and extra == 0 then
                if skipped > 0 then
                    msg = T(_("已下载 %1 本到本地，跳过已下载 %2 本"), done, skipped)
                else
                    msg = T(_("已下载 %1 本到本地"), done)
                end
            else
                if extra > 0 then
                    msg = T(_("已下载 %1 本，失败 %2 本，%3 个系列读取失败"), done, failed, extra)
                else
                    msg = T(_("已下载 %1 本，失败 %2 本"), done, failed)
                end
                if first_err and failed >= 1 then
                    msg = msg .. "\n" .. tostring(first_err)
                end
            end
            UIManager:show(InfoMessage:new{ text = msg, timeout = 5 })
        end
        for idx, target in ipairs(targets) do
            if toast.cancelled then cancelled = true; break end
            local book = target.book
            local series_title = target.series_title or _("系列")
            local dir, path = kbpages.bookPath(series_title, book or {}, target.series_key)
            if target.dir then dir = target.dir end
            if target.path then path = target.path end
            if kbpages.isValidLocalFile(path) then
                skipped = skipped + 1
                if target.entry then
                    target.entry.local_path = path
                    target.entry._is_local = true
                    target.entry.local_count = 1
                end
            elseif book and book.download_url then
                -- 不再先删旧文件：to_file 写临时文件后由 kbdownload.replaceFile 覆盖（.bak 防丢）
                local expected = kbpages.parseSizeBytes(book.size)
                toast:setTitle(T(_("正在下载 %1/%2：%3"), idx, total, kbpages._helpers.shorten_chars(book.text or "", 16)))
                toast:setProgress(0, expected)
                UIManager:forceRePaint()
                local last_ui = -1
                local on_poll = function()
                    if cancel_after and not toast.cancelled then
                        local now = socket.gettime and socket.gettime() or os.time()
                        if (now - started) >= cancel_after then
                            toast:cancel()
                            return false
                        end
                    end
                    if kbdlg.drainInputForCancel(toast) then return false end
                end
                local on_progress = function(written)
                    -- 下载是同步阻塞调用：先排空输入队列再刷新进度，避免取消点击被重绘拖延
                    if kbdlg.drainInputForCancel(toast) then return false end
                    local now = socket.gettime and socket.gettime() or os.time()
                    if cancel_after and not toast.cancelled and (now - started) >= cancel_after then
                        toast:cancel()
                        return false
                    end
                    if (last_ui < 0 or now - last_ui >= 0.5) and not toast.cancelled then
                        last_ui = now
                        toast:setProgress(written, expected)
                        UIManager:forceRePaint()
                    end
                    if toast.cancelled then return false end
                end
                local ok, err = kbdownload.to_file(book.download_url, path, dir, on_progress, on_poll)
                if ok then
                    local kept, _hash, duplicated = kbdownload.dedupeByHash(path, dir)
                    if duplicated then
                        path = kept or path
                        if dir and dir ~= kbsettings.getDownloadDir() then pcall(lfs.rmdir, dir) end
                        skipped = skipped + 1
                    else
                        done = done + 1
                    end
                    if target.entry then
                        target.entry.local_path = path
                        target.entry._is_local = true
                        target.entry.local_count = 1
                    end
                    if target.on_downloaded then pcall(target.on_downloaded, path) end
                    logger.info("KavitaBooks: batch downloaded", tostring(idx), tostring(total), path)
                else
                    if dir and dir ~= kbsettings.getDownloadDir() then pcall(lfs.rmdir, dir) end
                    if err == "cancelled" or toast.cancelled then
                        cancelled = true
                        break
                    end
                    failed = failed + 1
                    if not first_err then first_err = err or _("未知错误") end
                    logger.warn("KavitaBooks: batch download failed", tostring(idx), tostring(total), tostring(err))
                end
            else
                failed = failed + 1
                if not first_err then first_err = _("下载地址为空") end
            end
        end
        finish()
    end)
end

-- 系列卷册多选：确认后串行下载本机还没有的卷册
function kbdlg.confirmDownloadVolumes(kbpages, menu, entries, series_title, on_done, series_key, opts)
    local targets, skipped = kbpages.collectVolumeDownloadTargets(entries, series_title, series_key, opts)
    local n = #targets
    if n == 0 then
        UIManager:show(InfoMessage:new{ text = _("所选已全部下载"), timeout = 3 })
        return
    end
    if not kbpages.guardOnlineAction("download") then return end
    local dlg
    dlg = ConfirmBox:new{
        text = T(_("将下载 %1 个卷册到本地，确定？"), n),
        ok_text = _("下载"),
        ok_callback = function()
            UIManager:close(dlg)
            kbpages._dev_last_confirm = nil
            local cancel_after = kbpages._dev_batch_cancel_after
            kbpages._dev_batch_cancel_after = nil
            kbpages.runBatchDownload(targets, {
                cancel_after = cancel_after,
                skipped_initial = skipped,
                on_finish = function(result)
                    if on_done then pcall(on_done, result) end
                    if menu and not menu._closing then
                        if result.cancelled then
                            if menu._updateSelBar then pcall(menu._updateSelBar, menu) end
                        else
                            menu:setSelectionMode(false)
                        end
                    end
                end,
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

-- 首页/资料库系列多选：确认后读取各系列 feed，只下载本机还没有的卷册
function kbdlg.confirmDownloadSeries(kbpages, grid, entries)
    local actual, seen = {}, {}
    for _, e in ipairs(entries or {}) do
        if e and e.kind == "series" and (e.href or e.id) then
            local key = kbpages.seriesKeyFor(e) or tostring(e.id or e.href or e.text)
            if not seen[key] then
                seen[key] = true
                actual[#actual + 1] = e
            end
        end
    end
    local n = #actual
    if n == 0 then return end
    if not kbpages.guardOnlineAction("download") then return end
    local dlg
    dlg = ConfirmBox:new{
        text = T(_("将下载所选 %1 个系列中尚未下载的卷册到本地，确定？"), n),
        ok_text = _("下载"),
        ok_callback = function()
            UIManager:close(dlg)
            kbpages._dev_last_confirm = nil
            NetworkMgr:runWhenConnected(function()
                if kbpages.isExiting and kbpages.isExiting() then return end
                local total_series = #actual
                local busy_toast = kbdlg.showProgressToast(kbpages,
                    _("正在读取所选系列的卷册列表…"), total_series,
                    T(_("正在读取系列 0/%1"), total_series))
                local targets, skipped, failed_series, cancelled = kbpages.collectSeriesDownloadTargets(actual, nil, {
                    should_cancel = function()
                        return kbdlg.drainInputForCancel(busy_toast)
                    end,
                    on_progress = function(idx, total, title)
                        if busy_toast.cancelled then return end
                        busy_toast:setTitle(T(_("正在读取系列 %1/%2：%3"), idx, total, kbpages._helpers.shorten_chars(title or "", 16)))
                        busy_toast:setProgress(idx - 1, total)
                        UIManager:forceRePaint()
                    end,
                })
                busy_toast:close()
                if cancelled then
                    UIManager:show(InfoMessage:new{ text = _("已取消下载"), timeout = 3 })
                    return
                end
                if #targets == 0 then
                    if failed_series > 0 then
                        UIManager:show(InfoMessage:new{
                            text = T(_("有 %1 个系列的卷册列表读取失败"), failed_series),
                            timeout = 4,
                        })
                        if grid and not grid._closing then grid:refreshLocalStatus() end
                    else
                        if grid and not grid._closing then
                            grid:refreshLocalStatus()
                            grid:setSelectionMode(false)
                        end
                        UIManager:show(InfoMessage:new{ text = _("所选已全部下载"), timeout = 3 })
                    end
                    return
                end
                local cancel_after = kbpages._dev_batch_cancel_after
                kbpages._dev_batch_cancel_after = nil
                kbpages.runBatchDownload(targets, {
                    cancel_after = cancel_after,
                    skipped_initial = skipped,
                    extra_failed_series = failed_series,
                    on_finish = function(result)
                        if grid and not grid._closing then
                            grid:refreshLocalStatus()
                            if result.cancelled then
                                if grid._updateSelBar then pcall(grid._updateSelBar, grid) end
                            else
                                grid:setSelectionMode(false)
                            end
                        end
                    end,
                })
            end)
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

return kbdlg
