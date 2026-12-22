--[[--
Kavita 书架 UI 组件：
- KbScrollGrid：Kindle 式上下滚动封面网格（官方 ScrollableContainer，带滚动条 / 拖拽 / swipe / 懒加载 / 批量选择）
- KbListMenu：系列卷册列表（分页 Menu + 胶囊页码条）
]]--

local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local IconWidget = require("ui/widget/iconwidget")
local ImageWidget = require("ui/widget/imagewidget")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local LeftContainer = require("ui/widget/container/leftcontainer")
local LineWidget = require("ui/widget/linewidget")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local ProgressWidget = require("ui/widget/progresswidget")
local ScrollableContainer = require("ui/widget/container/scrollablecontainer")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local TitleBar = require("ui/widget/titlebar")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Widget = require("ui/widget/widget")
local logger = require("logger")
local util = require("util")
local i18n = require("kbi18n")
local _ = i18n._
local T = i18n.T

local kbcover = require("kbcover")
local kbsettings = require("kbsettings")

-- 封面大小三档 → 网格列数（medium = 旧的 3/5 列；未知档位回退 medium）
local COVER_COLS = {
    small = { portrait = 4, landscape = 6 },
    medium = { portrait = 3, landscape = 5 },
    large = { portrait = 2, landscape = 3 },
}

local function cover_cols(size, portrait)
    local cols = COVER_COLS[size] or COVER_COLS.medium
    return portrait and cols.portrait or cols.landscape
end

-- 插件自带 SVG 图标（KOReader mdlight 图标集没有 cloud / cloud_check）
local PLUGIN_DIR = debug.getinfo(1, "S").source:match("^@(.*/)") or "./"
local CLOUD_ICON = PLUGIN_DIR .. "icons/cloud.svg"
local CLOUD_CHECK_ICON = PLUGIN_DIR .. "icons/cloud_check.svg"

local Screen = Device.screen
local function px(dp) return Screen:scaleBySize(dp) end
-- Kindle 的 EPDC 异步读取与 KOReader 共享的 framebuffer（Screen.bb 是 /dev/fb0 的 mmap）：
-- 如果上一次刷新还没扫描完就修改 Screen.bb / 再次提交刷新，物理屏会撕裂成“旧画面条带 + 空白/错位”。
-- 在修改界面或提交下一次刷新前等待上一次 EPDC 刷新完成（非墨水屏为 NOP）。
local function wait_epdc()
    if Device:hasEinkScreen() and Screen and Screen.refreshWaitForLast then
        Screen:refreshWaitForLast()
    end
end
local function set_dirty_safe(widget, refresh_type, region)
    wait_epdc()
    if region then
        UIManager:setDirty(widget, refresh_type or "ui", region)
    else
        UIManager:setDirty(widget, refresh_type or "ui")
    end
end
-- 兼容旧版 KOReader（如 v2026.07.1）：TextWidget 没有静态 getTextHeight/getTextWidth，
-- 用临时 TextWidget 实测尺寸（新版静态方法内部也是这样做的）。
local function measure_text(text, face, bold)
    local tw = TextWidget:new{
        text = text or "",
        face = face,
        bold = bold and true or false,
    }
    local sz = tw:getSize()
    local w, h = sz.w, sz.h
    if tw.free then tw:free() end
    return w, h
end
local function text_height(fs, bold)
    return select(2, measure_text("测Ag", Font:getFace("cfont", fs), bold))
end
local function text_width(text, fs, bold)
    return (measure_text(text, Font:getFace("cfont", fs), bold))
end
-- 网格模式：封面下方「阅读 / 下载进度」固定槽位的高度（与 KbCell:buildProgressWidget 的内边距保持一致）。
-- 放在封面下方而不是叠在封面上：不遮挡封面，也不会有封面底边从进度条下方漏出来。
-- 所有单元格都保留同高槽位（没有进度的书为空占位），保证同一行书名对齐、行高一致。
local function grid_progress_slot_height(title_font_size)
    local fs = math.max(11, math.floor((title_font_size or 18) * 0.72))
    local pad = px(5)
    return pad * 2 + text_height(fs, true) + px(2) + math.max(4, px(4))
end
-- 按可用像素宽度截断 utf8 文本（中文按字符截断，末尾加省略号）
local function truncate_to_width(text, fs, max_w, bold)
    if not text or text == "" then return "" end
    local face = Font:getFace("cfont", fs)
    if select(1, measure_text(text, face, bold)) <= max_w then return text end
    local chars = util.splitToChars(text)
    local ell = "…"
    local ell_w = select(1, measure_text(ell, face, bold))
    local out = {}
    local w = 0
    for i = 1, #chars do
        local cw = select(1, measure_text(chars[i], face, bold))
        if w + cw + ell_w > max_w then break end
        out[#out + 1] = chars[i]
        w = w + cw
    end
    if #out == 0 then return ell end
    return table.concat(out) .. ell
end
local function make_line(w, color)
    return LineWidget:new{
        dimen = Geom:new{ x = 0, y = 0, w = math.max(1, math.floor(w)), h = 1 },
        background = color or Blitbuffer.COLOR_GRAY_D,
    }
end

local function read_progress_label(ratio, chapter)
    if not ratio or ratio < 0.005 then return nil end
    local base
    if ratio >= 0.995 then
        base = _("已读完")
    else
        base = string.format(_("已读 %d%%"), math.floor(ratio * 100 + 0.5))
    end
    if chapter and chapter ~= "" then
        return T(_("%1 · 读到 %2"), base, chapter)
    end
    return base
end

------------------------------------------------------------------------
-- Stack：固定尺寸画布，子项按锚点叠放（封面 + 徽标/勾选框/进度条）
------------------------------------------------------------------------
local Stack = Widget:extend{}

function Stack:getSize()
    return self.dimen
end

function Stack:paintTo(bb, x, y)
    self.dimen.x = x
    self.dimen.y = y
    for _, item in ipairs(self.items or {}) do
        local w = item.widget
        if w then
            local sz = w:getSize()
            local ax = item.ax or "center"
            local ay = item.ay or "center"
            local cx, cy = x, y
            if ax == "center" then
                cx = x + math.floor((self.dimen.w - sz.w) / 2)
            elseif ax == "right" then
                cx = x + self.dimen.w - sz.w - (item.dx or 0)
            else
                cx = x + (item.dx or 0)
            end
            if ay == "center" then
                cy = y + math.floor((self.dimen.h - sz.h) / 2)
            elseif ay == "bottom" then
                cy = y + self.dimen.h - sz.h - (item.dy or 0)
            else
                cy = y + (item.dy or 0)
            end
            w:paintTo(bb, cx, cy)
        end
    end
end

------------------------------------------------------------------------
-- 圆形勾选框（网格封面 / 卷册列表共用）：选中 = 黑底白勾，未选 = 白底黑边
------------------------------------------------------------------------
local function make_check_widget(selected, d)
    if selected then
        -- 选中：黑底白勾 + 白色内圈 + 1px 黑色外描边（深色与纯白封面上都清晰可见）
        local outer_b = 1
        local inner_d = math.max(8, d - outer_b * 2)
        local border = math.max(1, math.floor(inner_d * 0.07))
        local inner = math.max(6, inner_d - border * 2)
        local icon_d = math.max(8, math.floor(inner * 0.68))
        local content = CenterContainer:new{
            dimen = Geom:new{ x = 0, y = 0, w = inner, h = inner },
            IconWidget:new{ icon = "check", width = icon_d, height = icon_d, invert = true, alpha = true },
        }
        local core = FrameContainer:new{
            bordersize = border,
            margin = 0, padding = 0,
            background = Blitbuffer.COLOR_BLACK,
            color = Blitbuffer.COLOR_WHITE,
            radius = math.floor(inner_d / 2),
            CenterContainer:new{
                dimen = Geom:new{ x = 0, y = 0, w = inner, h = inner },
                content,
            },
        }
        return FrameContainer:new{
            bordersize = outer_b,
            margin = 0, padding = 0,
            background = Blitbuffer.COLOR_WHITE,
            color = Blitbuffer.COLOR_BLACK,
            radius = math.floor(d / 2),
            core,
        }
    end
    local border = math.max(1, math.floor(d * 0.07))
    local inner = math.max(6, d - border * 2)
    return FrameContainer:new{
        bordersize = border,
        margin = 0, padding = 0,
        background = Blitbuffer.COLOR_WHITE,
        color = Blitbuffer.COLOR_BLACK,
        radius = math.floor(d / 2),
        CenterContainer:new{
            dimen = Geom:new{ x = 0, y = 0, w = inner, h = inner },
            VerticalGroup:new{},
        },
    }
end

------------------------------------------------------------------------
-- 单个封面单元格（封面 + 下载徽标 + 选择勾选框 + 下载进度）
------------------------------------------------------------------------
local KbCell = InputContainer:extend{}

function KbCell:init()
    -- 延迟求值：InputContainer:paintTo 首次绘制时才写入绝对坐标
    self.ges_events = {
        TapSelect = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } },
        HoldSelect = { GestureRange:new{ ges = "hold", range = function() return self.dimen end } },
    }
    local border = 1
    self.inner_cover_w = self.menu.cover_width - border * 2
    self.inner_cover_h = self.menu.cover_height - border * 2
    local inner_dimen = Geom:new{ x = 0, y = 0, w = self.inner_cover_w, h = self.inner_cover_h }

    local ph_fs = self.menu.view_mode == "list" and math.max(12, math.floor(self.menu.title_font_size * 0.9))
        or math.max(14, self.menu.title_font_size)
    self.placeholder = CenterContainer:new{
        dimen = inner_dimen,
        TextBoxWidget:new{
            text = "…",
            face = Font:getFace("cfont", ph_fs),
            width = self.inner_cover_w,
            height = ph_fs + 8,
            alignment = "center",
            fgcolor = Blitbuffer.COLOR_GRAY,
        },
    }
    self.cover_inner = CenterContainer:new{
        dimen = inner_dimen,
        self.placeholder,
    }
    local cover_dimen = Geom:new{ x = 0, y = 0, w = self.menu.cover_width, h = self.menu.cover_height }
    self.cover_box = FrameContainer:new{
        bordersize = border,
        padding = 0,
        margin = 0,
        background = Blitbuffer.COLOR_WHITE,
        color = Blitbuffer.COLOR_GRAY_D,
        self.cover_inner,
    }
    self.base_cover = CenterContainer:new{ dimen = cover_dimen, self.cover_box }
    self.stack = Stack:new{ dimen = cover_dimen, items = {} }

    if self.menu.view_mode == "list" then
        -- 列表模式：小封面 + 标题 + 副信息（作者 / 格式 / ✓ 已下载）
        self.read_row = VerticalGroup:new{
            align = "left",
            VerticalSpan:new{ width = 0 },
        }
        self.text_col = VerticalGroup:new{
            align = "left",
            VerticalSpan:new{ width = 0 }, -- [1] 标题（由 _applyListTextWidth 填充）
            VerticalSpan:new{ width = self.menu.gap_title },
            self.read_row,
            VerticalSpan:new{ width = 0 }, -- [4] 副信息（由 _applyListTextWidth 填充）
        }
        self:_applyListTextWidth(self.menu.list_text_w)
        -- 行首勾选框列：选择模式才放内容，平时为空槽不占宽度
        self.check_holder = HorizontalGroup:new{ align = "center" }
        -- 列表行：小封面与文字块垂直居中对齐
        self.row_group = HorizontalGroup:new{
            align = "center",
            HorizontalSpan:new{ width = self.menu.list_pad_h },
            self.check_holder,
            self.stack,
            HorizontalSpan:new{ width = self.menu.list_gap },
            self.text_col,
        }
        self[1] = CenterContainer:new{
            dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height },
            self.row_group,
        }
    else
        self.title_widget = TextBoxWidget:new{
            text = self.entry.text or "",
            face = Font:getFace("cfont", self.menu.title_font_size),
            width = self.width,
            height = self.menu.title_height,
            alignment = "center",
            height_overflow_show_ellipsis = true,
        }
        -- 进度槽位：封面 → 书名 → 进度（已读 % / 读到… + 进度条，或下载进度）。
        -- 固定高度，空着时不显示内容但保留占位，避免同一行书名高低不齐。
        self.progress_slot_empty = VerticalSpan:new{ width = self.menu.progress_slot_h or 0 }
        self.progress_slot = CenterContainer:new{
            dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.menu.progress_slot_h or 0 },
            self.progress_slot_empty,
        }
        self[1] = VerticalGroup:new{
            align = "center",
            self.stack,
            VerticalSpan:new{ width = self.menu.gap_title },
            self.title_widget,
            self.progress_slot,
        }
    end

    self.cover_loaded = false
    self.cover_url = self.entry.cover
    -- 注意：不在构造时同步加载已缓存的封面图片，否则大库（数百系列）打开时会一次性解码全部封面。
    -- 统一由 KbScrollGrid 的可见区域封面队列按需加载（见 _coverTick），Kindle 上内存占用可控。
    self:updateReadRow()
    if not self.cover_url or self.cover_url == "" then
        -- 无封面（通用 OPDS 导航/本机阅读记录等）直接用标题占位，避免只显示省略号
        self:setCoverFailed()
    end
    self:refreshOverlays()
end

function KbCell:setCoverFile(path)
    -- 超大封面先换成按显示上限生成的缩小副本（.s.jpg），避免每次显示都整图解码原图
    local shown = path
    pcall(function() shown = kbcover.displayCopy(path, kbcover.displayCapPx()) end)
    local ok, image = pcall(function()
        return ImageWidget:new{
            file = shown,
            width = self.inner_cover_w,
            height = self.inner_cover_h,
            scale_factor = 0,
            file_do_cache = false,
        }
    end)
    if not ok or not image then
        logger.warn("KavitaBooks: bad cover image", path)
        return false
    end
    self.cover_inner[1] = image
    self.cover_image = image
    self.cover_failed = false
    self.cover_loaded = true
    return true
end

-- 滚出远处视口后释放已解码的封面，避免大库在 Kindle 上累积占用内存
function KbCell:unloadCover()
    if not self.cover_image then return false end
    -- 显式释放已解码位图：C 内存不交给 Lua GC 终结器（回收时机不可控）
    pcall(function() self.cover_image:free() end)
    self.cover_image = nil
    self.cover_loaded = false
    self.cover_inner[1] = self.placeholder
    return true
end

function KbCell:setCoverFailed()
    self.cover_image = nil
    self.cover_failed = true
    self.cover_loaded = true -- 不再重试
    local fs = self.menu.view_mode == "list" and math.max(9, math.floor(self.menu.title_font_size * 0.72))
        or math.max(12, self.menu.title_font_size - 2)
    self.placeholder[1] = TextBoxWidget:new{
        text = self.entry.text or "",
        face = Font:getFace("cfont", fs),
        width = math.max(8, self.inner_cover_w - px(12)),
        height = math.max(8, self.inner_cover_h - px(12)),
        alignment = "center",
        fgcolor = Blitbuffer.COLOR_GRAY,
    }
end

function KbCell:updateMeta()
    if self.meta_widget then
        self.meta_widget:setText(self.entry.meta_text or "")
    end
end

function KbCell:requestRepaint()
    local menu = self.menu
    if not menu or not self.dimen then return end
    local region = self.dimen
    if menu._visibleCellRegion then
        region = menu:_visibleCellRegion(self)
        if not region then return end
    end
    set_dirty_safe(menu.show_parent or menu, "ui", region)
end

-- 云端状态徽标：未下载 = 白底黑边 + 云端图标；已下载 = 黑底白边 + 云端带勾（多卷显示本数）
local function build_local_badge(count, fs)
    count = count or 0
    local downloaded = count > 0
    fs = fs or 18
    local compact = fs < 12
    local icon_fs = compact and math.max(7, math.floor(fs * 0.8)) or math.max(9, math.floor(fs * 0.85))
    local icon_d = px(icon_fs)
    local row = HorizontalGroup:new{
        align = "center",
        ImageWidget:new{
            file = downloaded and CLOUD_CHECK_ICON or CLOUD_ICON,
            width = icon_d,
            height = icon_d,
            scale_factor = 0,
            is_icon = true,
            invert = downloaded,
            file_do_cache = true,
        },
    }
    if downloaded and count > 1 then
        table.insert(row, HorizontalSpan:new{ width = math.max(1, px(1)) })
        table.insert(row, TextWidget:new{
            text = tostring(count),
            face = Font:getFace("cfont", math.max(8, math.floor(fs * 0.72))),
            bold = true,
            fgcolor = Blitbuffer.COLOR_WHITE,
        })
    end
    local pad_v = compact and math.max(1, px(1)) or math.max(1, px(1.5))
    local pad_h = compact and math.max(2, px(2)) or math.max(2, px(3))
    local row_sz = row:getSize()
    local border = compact and math.max(1, px(0.6)) or math.max(1, px(0.8))
    local h = row_sz.h + pad_v * 2 + border * 2
    return FrameContainer:new{
        bordersize = border, margin = 0,
        padding_top = pad_v, padding_bottom = pad_v,
        padding_left = pad_h, padding_right = pad_h,
        background = downloaded and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_WHITE,
        color = downloaded and Blitbuffer.COLOR_WHITE or Blitbuffer.COLOR_BLACK,
        radius = math.floor(h / 2),
        row,
    }
end

function KbCell:buildBadge(count)
    local fs = self.menu.title_font_size or 18
    if self.menu.view_mode == "list" then
        -- 列表模式小封面较窄，徽标要更紧凑，避免盖住封面主体
        fs = math.max(8, math.floor(fs * 0.5))
    end
    return build_local_badge(count, fs)
end

function KbCell:buildCheckbox(selected)
    local fs = self.menu.title_font_size or 18
    local d = math.max(px(22), px(math.floor(fs * 1.25)))
    -- 列表模式：行首勾选框列宽与文字区收窄量保持一致（menu.check_d）
    if self.menu.view_mode == "list" and self.menu.check_d then
        d = self.menu.check_d
    end
    return make_check_widget(selected, d)
end

function KbCell:buildProgressWidget(info)
    info = info or self.progress_info or {}
    local fs = math.max(11, math.floor((self.menu.title_font_size or 18) * 0.72))
    local bar_w = math.max(20, self.inner_cover_w - px(12))
    local bar_h = math.max(4, px(4))
    local label = TextWidget:new{
        text = truncate_to_width(info.text or "", fs, bar_w, true),
        face = Font:getFace("cfont", fs),
        bold = true,
    }
    local bar = ProgressWidget:new{
        width = bar_w, height = bar_h,
        margin_h = 1, margin_v = 1, radius = math.floor(bar_h / 2), bordersize = 1,
        bordercolor = Blitbuffer.COLOR_BLACK,
        bgcolor = Blitbuffer.COLOR_GRAY_E,
        fillcolor = Blitbuffer.COLOR_BLACK,
        percentage = info.ratio or 0,
    }
    local vg = VerticalGroup:new{ align = "center", label, VerticalSpan:new{ width = px(2) }, bar }
    local pad = px(5)
    return FrameContainer:new{
        bordersize = 0, margin = 0,
        padding_top = pad, padding_bottom = pad, padding_left = pad, padding_right = pad,
        background = Blitbuffer.COLOR_WHITE,
        vg,
    }
end

function KbCell:buildListReadRow(ratio, chapter)
    local fs = math.max(10, math.floor((self.menu.title_font_size or 18) * 0.66))
    local bar_w = math.min(px(110), math.max(px(48), math.floor(self.menu.list_text_w * 0.18)))
    local max_label_w = math.max(px(30), self.menu.list_text_w - bar_w - px(6))
    local label = TextWidget:new{
        text = truncate_to_width(read_progress_label(ratio, chapter) or "", fs, max_label_w, false),
        face = Font:getFace("cfont", fs),
        bold = false,
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
    }
    local bar_h = math.max(3, px(4))
    local bar = ProgressWidget:new{
        width = bar_w, height = bar_h,
        margin_h = 1, margin_v = 1, radius = math.floor(bar_h / 2), bordersize = 1,
        bordercolor = Blitbuffer.COLOR_BLACK,
        bgcolor = Blitbuffer.COLOR_GRAY_E,
        fillcolor = Blitbuffer.COLOR_BLACK,
        percentage = ratio or 0,
    }
    return HorizontalGroup:new{
        align = "center",
        bar,
        HorizontalSpan:new{ width = px(6) },
        label,
    }
end

-- 列表行文字宽度（进入 / 退出选择模式时行首多一列勾选框）：按新宽度重建标题与副信息文本框。
-- TextBoxWidget 宽度在构造时固定，无法直接改宽，因此重建后替换 text_col 的 [1] / [4]。
function KbCell:_applyListTextWidth(w)
    self._list_text_w = w
    local title = TextBoxWidget:new{
        text = self.entry.text or "",
        face = Font:getFace("cfont", self.menu.title_font_size),
        width = w,
        height = self.menu.list_title_h,
        alignment = "left",
        height_overflow_show_ellipsis = true,
    }
    local meta_fs = math.max(11, math.floor(self.menu.title_font_size * 0.72))
    local meta = TextBoxWidget:new{
        text = self.entry.meta_text or "",
        face = Font:getFace("cfont", meta_fs),
        width = w,
        height = self.menu.list_meta_h,
        alignment = "left",
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        height_overflow_show_ellipsis = true,
    }
    self.title_widget = title
    self.meta_widget = meta
    if self.text_col then
        self.text_col[1] = title
        self.text_col[4] = meta
        self.text_col:resetLayout()
    end
    if self.row_group then self.row_group:resetLayout() end
end

-- 列表行文字区内的阅读进度条 + 百分比/当前话（无进度时收起，不占高度）
function KbCell:updateReadRow()
    if not self.read_row then return end
    local ratio = self.entry and self.entry._read_ratio
    local chapter = self.entry and self.entry._read_chapter
    if self.entry and (self.entry.webdav or self.entry.hide_read_progress) then ratio = nil end
    if ratio and ratio < 0.005 then ratio = nil end
    if not ratio then chapter = nil end
    local key = tostring(ratio) .. "|" .. tostring(chapter or "")
    if key == self._read_row_key then return end
    self._read_row_key = key
    self._read_row_ratio = ratio
    if ratio then
        self.read_row[1] = VerticalGroup:new{
            align = "left",
            self:buildListReadRow(ratio, chapter),
            VerticalSpan:new{ width = self.menu.gap_title or px(2) },
        }
    else
        self.read_row[1] = VerticalSpan:new{ width = 0 }
    end
    self.read_row:resetLayout()
    if self.text_col then self.text_col:resetLayout() end
end

function KbCell:updateReadInfo()
    local ratio = self.entry and self.entry._read_ratio
    local chapter = self.entry and self.entry._read_chapter
    if self.entry and (self.entry.webdav or self.entry.hide_read_progress) then ratio = nil end
    if ratio and ratio >= 0.005 then
        if not self.read_info or self.read_info.ratio ~= ratio or self.read_info.chapter ~= (chapter or "") then
            self.read_info = {
                ratio = ratio,
                chapter = chapter or "",
                text = read_progress_label(ratio, chapter) or "",
            }
        end
    else
        self.read_info = nil
    end
end

function KbCell:refreshOverlays()
    if not self.stack then return end
    self:updateReadInfo()
    -- 输入未变化时直接返回：徽标 / 勾选框 / 进度控件只在签名变化时重建
    local menu = self.menu
    local selectable = false
    if menu and menu.selection_mode then
        local ok_sel, res = pcall(menu.isSelectable, menu, self.entry)
        selectable = ok_sel and res and true or false
    end
    local pi, ri = self.progress_info, self.read_info
    local sig = table.concat({
        tostring(self.entry.local_count or 0),
        tostring(pi and pi.ratio or "-"), tostring(pi and pi.text or "-"),
        tostring(ri and ri.ratio or "-"), tostring(ri and ri.text or "-"),
        tostring(menu and menu.selection_mode or false),
        tostring(menu and menu.selected and menu.selected[self.entry] and true or false),
        tostring(selectable),
        tostring(menu and menu.view_mode or "-"),
        tostring(self.check_holder and menu and menu.list_text_w or "-"),
    }, "|")
    if sig == self._ov_sig then return end
    self._ov_sig = sig
    local items = {
        { widget = self.base_cover, ax = "center", ay = "center" },
    }
    -- 下载进度优先显示；空闲时显示阅读进度。
    -- 网格模式统一放进封面下方的 progress_slot（不再叠在封面底部，避免遮挡封面和露出封面底边）；
    -- 白底黑字，墨水屏安全，不用渐变蒙层。列表模式的阅读进度在文字区里，下载进度仍叠在小封面底部。
    if self.progress_slot then
        local prog_widget = nil
        if self.progress_info then
            prog_widget = self:buildProgressWidget(self.progress_info)
        elseif self.read_info then
            prog_widget = self:buildProgressWidget(self.read_info)
        end
        self.progress_slot[1] = prog_widget or self.progress_slot_empty
    elseif self.progress_info then
        items[#items + 1] = { widget = self:buildProgressWidget(self.progress_info), ax = "center", ay = "bottom", dy = px(3) }
    end
    local count = self.entry.local_count or 0
    if (self.entry.kind == "series" or self.entry.kind == "book")
        and not self.entry.hide_badge and not self.entry.generic_opds and not self.entry.webdav then
        -- 所有书都显示云端状态：未下载=云端图标；已下载=云端+勾（多卷显示已下载本数）
        -- 通用 OPDS 不展示 Kavita 风格的云端/进度装饰（D-28）
        items[#items + 1] = { widget = self:buildBadge(count), ax = "right", ay = "top", dx = px(4), dy = px(4) }
    end
    if self.check_holder then
        -- 列表模式：勾选框放行首单独一列（封面之前），不再压在封面上
        self.check_holder[1] = nil
        self.check_holder[2] = nil
        if menu and menu.selection_mode and menu:isSelectable(self.entry) then
            self.check_holder[1] = self:buildCheckbox(menu.selected[self.entry] and true or false)
            self.check_holder[2] = HorizontalSpan:new{ width = menu.check_gap or px(9) }
        end
        self.check_holder:resetLayout()
        if menu and self._list_text_w ~= menu.list_text_w then
            self:_applyListTextWidth(menu.list_text_w)
        end
        if self.row_group then self.row_group:resetLayout() end
    elseif menu and menu.selection_mode and menu:isSelectable(self.entry) then
        -- 网格模式：勾选框放左上角，避免与右上角已下载徽标重叠
        items[#items + 1] = {
            widget = self:buildCheckbox(menu.selected[self.entry] and true or false),
            ax = "left", ay = "top", dx = px(4), dy = px(4),
        }
    end
    self.stack.items = items
end

function KbCell:setProgress(ratio, text)
    self.progress_info = { ratio = ratio, text = text }
    self:refreshOverlays()
    self:requestRepaint()
end

function KbCell:clearProgress()
    if self.progress_info then
        self.progress_info = nil
        self:refreshOverlays()
        self:requestRepaint()
    end
end

function KbCell:setLocalCount(n)
    self.entry.local_count = n or 0
    self:refreshOverlays()
    self:requestRepaint()
end

function KbCell:onTapSelect()
    if self.menu then
        if self.menu.selection_mode then
            self.menu:onCellSelect(self)
        else
            self.menu:onCellTap(self)
        end
    end
    return true
end

function KbCell:onHoldSelect()
    if self.menu and not self.menu.selection_mode then
        self.menu:onCellHold(self)
    end
    return true
end

-- 键盘/方向键焦点（桌面端）：仅做接口兼容
function KbCell:onFocus()
    return true
end

function KbCell:onUnfocus()
    return true
end

------------------------------------------------------------------------
-- 资料库筛选胶囊（点击弹出资料库选择）
------------------------------------------------------------------------
local KbFilterChip = InputContainer:extend{}

function KbFilterChip:init()
    local fs = self.font_size or 15
    local gap = math.max(2, px(fs * 0.32))
    local row = HorizontalGroup:new{ align = "center" }
    if self.file then
        local icon_d = px(math.max(13, fs))
        table.insert(row, ImageWidget:new{
            file = self.file,
            width = icon_d,
            height = icon_d,
            scale_factor = 0,
            is_icon = true,
            file_do_cache = true,
        })
    elseif self.icon then
        local icon_d = px(math.max(13, fs))
        table.insert(row, IconWidget:new{
            icon = self.icon,
            width = icon_d,
            height = icon_d,
            dim = false,
            alpha = true,
        })
    end
    if self.text and self.text ~= "" then
        if #row > 0 then table.insert(row, HorizontalSpan:new{ width = gap }) end
        table.insert(row, TextWidget:new{
            text = self.text,
            face = Font:getFace("cfont", fs),
            bold = self.bold and true or false,
        })
    end
    if self.arrow ~= false then
        if #row > 0 then table.insert(row, HorizontalSpan:new{ width = gap }) end
        local arrow_d = px(math.max(11, math.floor(fs * 0.8)))
        table.insert(row, IconWidget:new{
            icon = "chevron.up",
            rotation_angle = 180,
            width = arrow_d,
            height = arrow_d,
            dim = false,
            alpha = true,
        })
    end
    local pad_v = self.pad_v or px(5)
    local pad_h = self.pad_h or px(10)
    local bordersize = self.bordersize or 0
    local content_h = math.max(row:getSize().h, px(24))
    local chip = FrameContainer:new{
        bordersize = bordersize,
        color = self.border_color or Blitbuffer.COLOR_BLACK,
        margin = 0,
        padding_top = pad_v,
        padding_bottom = pad_v,
        padding_left = pad_h,
        padding_right = pad_h,
        background = self.background or Blitbuffer.COLOR_GRAY_E,
        radius = 999,
        CenterContainer:new{
            dimen = Geom:new{ x = 0, y = 0, w = row:getSize().w, h = content_h },
            row,
        },
    }
    local sz = chip:getSize()
    local min_h = self.min_height or 0
    local min_w = self.min_width or 0
    local h = math.max(sz.h, min_h)
    local w = math.max(sz.w, min_w)
    if h > sz.h or w > sz.w then
        local wrap = CenterContainer:new{
            dimen = Geom:new{ x = 0, y = 0, w = w, h = h },
            chip,
        }
        self.dimen = Geom:new{ x = 0, y = 0, w = w, h = h }
        self[1] = wrap
    else
        self.dimen = Geom:new{ x = 0, y = 0, w = sz.w, h = sz.h }
        self[1] = chip
    end
    self.ges_events = {
        TapSelect = { GestureRange:new{ ges = "tap", range = function() return self.dimen end } },
    }
end

function KbFilterChip:onTapSelect()
    if self.callback then self.callback() end
    return true
end

------------------------------------------------------------------------
-- 滚动容器（滚动时回调刷新封面队列 / 触发懒加载）
------------------------------------------------------------------------
local KbScrollBox = ScrollableContainer:extend{}

function KbScrollBox:_scrollBy(dx, dy, ensure_scroll_steps)
    if (dx and dx ~= 0) or (dy and dy ~= 0) then
        wait_epdc()
    end
    ScrollableContainer._scrollBy(self, dx, dy, ensure_scroll_steps)
    -- 禁止 step-scroll 的越界留白：ScrollableContainer 在 ensure_scroll_steps 模式下允许
    -- offset 超出 [0, max]（内容整体下移/上移显示空白）。这里把偏移钳回边界并刷新滚动条。
    local max_y = self._max_scroll_offset_y or 0
    local off_y = self._scroll_offset_y or 0
    if off_y < 0 or off_y > max_y then
        if off_y < 0 then self._scroll_offset_y = 0 else self._scroll_offset_y = max_y end
        ScrollableContainer._scrollBy(self, 0, 0) -- 普通滚动分支会再次钳制、刷新滚动条并重绘
    end
    local grid = self.grid
    if grid and grid._ready and not grid._relayouting and not grid._closing then
        grid:onScrollChanged()
    end
end

------------------------------------------------------------------------
-- 顶部工具栏（网格 / 卷册列表共用）：图标胶囊 + 自适应宽度
-- 左：资料库筛选 / 排序；右：网格·列表切换 / 选择
-- 小屏（Kindle 6 寸等）自动切换为「图标优先」并截断过长的资料库名，保证不溢出屏幕
------------------------------------------------------------------------
local function build_kavita_toolbar(width, opts)
    local fs = opts.fs or 15
    local pad_l = px(10)
    local pad_r = px(10)
    local pad_v = px(2)
    local gap = px(7)
    -- 透明外扩热区至 40dp（视觉胶囊高度保持紧凑，不挤爆 6" 屏高度）
    local min_h = px(40)
    local line_h = 1
    local function make_chip(text, arrow, cb, icon, extra)
        local cfg = {
            text = text,
            font_size = fs,
            arrow = arrow,
            icon = icon,
            callback = cb,
            min_height = min_h,
        }
        if extra then
            for k, v in pairs(extra) do cfg[k] = v end
        end
        return KbFilterChip:new(cfg)
    end
    if opts.selection_mode then
        local row_h = (opts.row_h or (min_h + pad_v * 2))
        local hint = CenterContainer:new{
            dimen = Geom:new{ x = 0, y = 0, w = width, h = row_h },
            TextWidget:new{
                text = _("点按选择 · 点空白处退出"),
                face = Font:getFace("cfont", 13),
                bold = false,
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            },
        }
        local vg = VerticalGroup:new{ hint, make_line(width, Blitbuffer.COLOR_GRAY_D) }
        return vg, row_h, line_h
    end
    local function build_row(compact, filter_text, sort_text)
        local left, right = {}, {}
        if filter_text and filter_text ~= "" and opts.filter_cb then
            left[#left + 1] = make_chip(filter_text, true, opts.filter_cb, opts.filter_icon or "appbar.filebrowser")
        end
        if sort_text and sort_text ~= "" and opts.sort_cb then
            left[#left + 1] = make_chip(sort_text, true, opts.sort_cb, "align.left")
        end
        -- 在线搜索（仅 Kavita 首页 / 资料库 / 搜索结果页传入）与本地过滤框：小屏紧凑模式退化为图标胶囊
        if opts.search_cb then
            left[#left + 1] = make_chip(compact and "" or (opts.search_text or _("搜索")), false, opts.search_cb, "appbar.search")
        end
        if opts.local_filter_cb then
            local filter_extra
            if opts.local_filter_active then
                filter_extra = {
                    bordersize = math.max(1, px(1.5)),
                    border_color = Blitbuffer.COLOR_BLACK,
                    background = Blitbuffer.COLOR_WHITE,
                    bold = true,
                }
            end
            left[#left + 1] = make_chip(compact and "" or (opts.local_filter_text or _("本地过滤")), false, opts.local_filter_cb, "edit", filter_extra)
        end
        if opts.view_cb then
            -- 图标显示「目标视图」：当前列表时提示切到网格（column.three），当前网格时提示切到列表（column.one）
            local view_icon = (opts.view_mode == "list") and "column.three" or "column.one"
            right[#right + 1] = make_chip(compact and "" or (opts.view_text or ""), false, opts.view_cb, view_icon)
        end
        if opts.select_cb then
            right[#right + 1] = make_chip(compact and "" or _("选择"), false, opts.select_cb, "check")
        end
        local wl, wr = 0, 0
        for _, c in ipairs(left) do wl = wl + c:getSize().w end
        for _, c in ipairs(right) do wr = wr + c:getSize().w end
        local fixed = pad_l + pad_r + wl + wr + gap * (#left > 0 and (#left - 1) or 0) + gap * (#right > 0 and (#right - 1) or 0)
        local row = HorizontalGroup:new{ align = "center" }
        table.insert(row, HorizontalSpan:new{ width = pad_l })
        for i, c in ipairs(left) do
            table.insert(row, c)
            if i < #left then table.insert(row, HorizontalSpan:new{ width = gap }) end
        end
        if #right > 0 then
            local spacer = math.max(gap * 2, width - fixed)
            table.insert(row, HorizontalSpan:new{ width = spacer })
            for i, c in ipairs(right) do
                table.insert(row, c)
                if i < #right then table.insert(row, HorizontalSpan:new{ width = gap }) end
            end
        elseif #left > 0 then
            local spacer = math.max(0, width - fixed)
            table.insert(row, HorizontalSpan:new{ width = spacer })
        end
        table.insert(row, HorizontalSpan:new{ width = pad_r })
        -- 左右两组都非空时中间至少留 gap * 2（与上方 spacer 的最小值一致），否则 total_w 会少算间距
        local between = (#left > 0 and #right > 0) and gap * 2 or 0
        return row, wl + wr + pad_l + pad_r
            + gap * ((#left > 0 and (#left - 1) or 0) + (#right > 0 and (#right - 1) or 0)) + between
    end

    local filter_text = opts.filter_text
    local sort_text = opts.sort_text
    local row, total_w = build_row(false, filter_text, sort_text)
    if total_w > width then
        row, total_w = build_row(true, filter_text, sort_text)
        -- 仍然过宽：按字符截断过长的文案并加「…」，直到装得下（先资料库名，再排序词）
        local function shrink_to_fit(which, text)
            local chars = util.splitToChars(text)
            for n = #chars - 1, 1, -1 do
                local shorter = table.concat(chars, "", 1, n) .. "…"
                if which == "filter" then
                    row, total_w = build_row(true, shorter, sort_text)
                else
                    row, total_w = build_row(true, filter_text, shorter)
                end
                if total_w <= width then break end
            end
        end
        if total_w > width and filter_text and filter_text ~= "" then
            shrink_to_fit("filter", filter_text)
        end
        if total_w > width and sort_text and sort_text ~= "" then
            shrink_to_fit("sort", sort_text)
        end
    end
    local row_h = math.max(row:getSize().h, min_h) + pad_v * 2
    local holder = CenterContainer:new{
        dimen = Geom:new{ x = 0, y = 0, w = width, h = row_h },
        row,
    }
    local vg = VerticalGroup:new{ holder, make_line(width, Blitbuffer.COLOR_GRAY_D) }
    return vg, row_h, line_h
end

------------------------------------------------------------------------
-- 多选底栏（网格 / 卷册列表共用）：已选 N 项 | 全选/取消全选 | 下载本地 | 删除本地 | 完成
-- 窄屏放不下时自动折成两行，避免 Kindle 竖屏/大字号下按钮被截断。
------------------------------------------------------------------------
local function build_selection_bar(width, fs, count, selectable_total, handlers, local_selected, all_partial, download_candidates)
    fs = fs or 15
    local_selected = local_selected or 0
    download_candidates = download_candidates or 0
    local function mkbtn(text, cb, enabled, bold, bordersize)
        return Button:new{
            text = text,
            text_font_size = fs,
            text_font_bold = bold and true or false,
            callback = cb,
            enabled = enabled ~= false,
            bordersize = bordersize or 1,
            radius = px(16),
            padding_h = px(10),
            padding_v = px(8),
            margin = 0,
        }
    end
    local all_selected = selectable_total > 0 and count >= selectable_total
    local label = TextWidget:new{
        text = T(_("已选 %1 项"), count or 0),
        face = Font:getFace("cfont", fs),
        bold = true,
    }
    local all_text
    if all_selected then
        all_text = _("取消全选")
    elseif all_partial then
        -- OPDS 懒加载时只把已拉取的条目纳入全选，按钮文案明确说明避免误解
        all_text = _("全选已加载")
    else
        all_text = _("全选")
    end
    local btn_all = mkbtn(all_text, function()
        if handlers.on_toggle_all then handlers.on_toggle_all(all_selected) end
    end, true, false, 1)
    -- 下载按钮数字只统计「实际还没有下载」的已选项；为 0 时禁用
    local btn_dl = mkbtn(T(_("下载本地 (%1)"), download_candidates), function()
        if handlers.on_download then handlers.on_download() end
    end, download_candidates > 0, false, 1)
    -- 删除按钮括号里的数字只统计「实际有本地文件」的已选项；为 0 时禁用并显示提示
    local btn_del = mkbtn(T(_("删除本地 (%1)"), local_selected), function()
        if handlers.on_delete then handlers.on_delete() end
    end, local_selected > 0, false, 1)
    local btn_done = mkbtn(_("完成"), function()
        if handlers.on_done then handlers.on_done() end
    end, true, true, 2)
    local gap = px(6)
    local pad = px(8)
    local actions = { btn_dl, btn_del, btn_done }
    local actions_w = 0
    for i, w in ipairs(actions) do
        actions_w = actions_w + w:getSize().w + (i > 1 and gap or 0)
    end
    local one_row_w = label:getSize().w + btn_all:getSize().w + actions_w + gap * 4
    local content_rows
    if one_row_w + px(6) <= width - 2 * pad then
        local spacer_w = math.max(px(6), width - 2 * pad - one_row_w)
        local row = HorizontalGroup:new{
            align = "center",
            HorizontalSpan:new{ width = pad },
            label,
            HorizontalSpan:new{ width = spacer_w },
            btn_all,
            HorizontalSpan:new{ width = gap },
            btn_dl,
            HorizontalSpan:new{ width = gap },
            btn_del,
            HorizontalSpan:new{ width = gap },
            btn_done,
            HorizontalSpan:new{ width = pad },
        }
        content_rows = VerticalGroup:new{
            CenterContainer:new{
                dimen = Geom:new{ x = 0, y = 0, w = width, h = row:getSize().h },
                row,
            },
        }
    else
        local row1 = HorizontalGroup:new{
            align = "center",
            HorizontalSpan:new{ width = pad },
            label,
            HorizontalSpan:new{ width = math.max(px(6), width - 2 * pad - label:getSize().w - btn_all:getSize().w) },
            btn_all,
            HorizontalSpan:new{ width = pad },
        }
        local row2 = HorizontalGroup:new{
            align = "center",
            btn_dl,
            HorizontalSpan:new{ width = gap },
            btn_del,
            HorizontalSpan:new{ width = gap },
            btn_done,
        }
        content_rows = VerticalGroup:new{
            CenterContainer:new{
                dimen = Geom:new{ x = 0, y = 0, w = width, h = row1:getSize().h },
                row1,
            },
            VerticalSpan:new{ width = px(4) },
            CenterContainer:new{
                dimen = Geom:new{ x = 0, y = 0, w = width, h = row2:getSize().h },
                row2,
            },
        }
    end
    local bar_pad_v = px(6)
    local content_h = content_rows:getSize().h + bar_pad_v * 2
    local holder = VerticalGroup:new{
        make_line(width, Blitbuffer.COLOR_GRAY_D),
        CenterContainer:new{
            dimen = Geom:new{ x = 0, y = 0, w = width, h = content_h },
            content_rows,
        },
    }
    local h = content_h + 1
    local hint_text
    if (count or 0) > 0 and local_selected == 0 and download_candidates == 0 then
        hint_text = _("所选没有已下载文件")
    elseif download_candidates == 0 then
        hint_text = _("所选已全部下载")
    end
    if hint_text then
        local hint = TextWidget:new{
            text = hint_text,
            face = Font:getFace("cfont", math.max(11, fs - 2)),
            bold = false,
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        }
        local hint_h = hint:getSize().h + px(2)
        table.insert(holder, CenterContainer:new{
            dimen = Geom:new{ x = 0, y = 0, w = width, h = hint_h },
            hint,
        })
        h = h + hint_h
    end
    return holder, h
end

------------------------------------------------------------------------
-- 滚动封面网格
------------------------------------------------------------------------
local KbScrollGrid = InputContainer:extend{
    name = "kavita_scroll_grid",
    -- 左上角默认是功能菜单（☰）；子页可传 title_bar_right_icon 覆盖右上角图标（默认 close ×，子页用 back.top 返回）
    title_bar_left_icon = "appbar.menu",
    title_bar_right_icon = "close",
    nb_cols_portrait = 3,
    nb_cols_landscape = 5,
}

-- 单元格虚拟化默认窗口（单位：屏；省内存档参数，实际值由 kbsettings.getPerfProfile() 按档位给出，
-- 缓存在 self._perf，切档时由 PerfModeChanged 事件刷新）：
-- 只给可见区上下各 cell_mount_screens 屏内的行创建 KbCell 控件树，远离视口的行只保留等高占位符；
-- 离开可见区上下各 cell_unmount_screens 屏才卸载（滞回，避免来回滚动时反复重建）。
-- 大库（数百系列）的单元格内存从 O(条目数) 降为 O(可见行数)，打开 / 重建也只需构造少量单元格。
-- 两档（省内存 / 流畅）都保留虚拟化，只调整窗口、封面预算、预取策略与停稳批量加载速度。
local DEFAULT_PERF = {
    mode = "saving",
    cell_mount_screens = 0.2,
    cell_unmount_screens = 0.3,
    -- 行在视口内露出的高度达到行高的此比例才视为「可见行」，优先占用封面预算
    cover_row_min_visible_ratio = 0.25,
    -- 已解码封面位图预算（KB）：所有已挂载单元格的封面内存不超过此值。
    -- 省内存档 1400KB：KPW4 网格封面每张约 150KB，约等于 3 行（9 张）；列表小封面（约 4KB）可覆盖全部挂载行。
    -- 预算内优先保证可见行，剩余额度预取已挂载相邻行，既避免小幅来回滚动时反复释放/重载封面，
    -- 又让封面内存有确定上界（不会随滚动距离累积）。
    cover_cache_budget_kb = 1400,
    -- directional（省内存：剩余预算优先滚动方向前方一行）/ balanced（流畅：上下对称由近及远预取）
    cover_preload_mode = "directional",
    -- 滚动停稳后延迟多久恢复封面补载（秒）
    scroll_quiet_delay = 0.2,
    -- 每个封面 tick 最多同步取多少张本地缓存命中的封面
    cover_tick_batch = 6,
}

function KbScrollGrid:init()
    self.screen_w = Screen:getWidth()
    self.screen_h = Screen:getHeight()
    self.dimen = Geom:new{
        x = 0, y = 0,
        w = self.width or self.screen_w,
        h = self.height or self.screen_h,
    }
    self.inner_w = self.dimen.w
    self.inner_h = self.dimen.h

    -- 数据源归一化
    if self.fetch_page then
        self.items = self.items or {}
        self.loaded_pages = self.loaded_pages or { [1] = true }
        self.api_perpage = self.api_perpage or 20
    elseif self.fetch_more then
        -- 通用 OPDS：由外部按 rel=next 链式取下一页；条目按 key 去重
        self.items = self.items or {}
        self.has_more = self.has_more and true or false
        self._seen_entries = {}
        for _, item in ipairs(self.items) do
            local k = item.key or item.id or item.download_url or item.href or item.text
            if k then self._seen_entries[k] = true end
        end
    else
        self.items = self.items or self.item_table or {}
        self.count = #self.items
    end

    self.view_mode = (self.view_mode == "list") and "list" or "grid"
    self.portrait_mode = self.screen_w <= self.screen_h

    -- 尺寸统一用 dp（Screen:scaleBySize）换算，保证 Kindle / 手机 / Mac 上物理观感一致
    self.fs_toolbar = 15
    self.fs_btn = 15
    self.fs_status = 13
    self.scroll_bar_width = px(3)
    self.gutter = px(9)
    self.layout_w = self.inner_w - self.gutter
    if self.view_mode == "list" then
        self.nb_cols = 1
        self.item_margin = px(6)
        self.title_font_size = 18
        self.list_pad_h = px(9)
        self.list_gap = px(11)
        self.cover_width = px(46)
        self.cover_height = math.floor(self.cover_width * 1.38)
        self.list_title_h = math.ceil(text_height(self.title_font_size) * 1.12)
        self.list_meta_fs = math.max(11, math.floor(self.title_font_size * 0.72))
        self.list_meta_h = math.ceil(text_height(self.list_meta_fs) * 1.12)
        self.gap_title = px(2)
        -- 行首勾选框列（仅选择模式占位）：宽度与 KbCell:buildCheckbox 一致，文字区相应收窄
        self.check_d = math.max(px(22), px(math.floor(self.title_font_size * 1.25)))
        self.check_gap = px(9)
        self.list_text_w_full = self.layout_w - 2 * self.item_margin - 2 * self.list_pad_h - self.cover_width - self.list_gap
        self.list_text_w = self.list_text_w_full
        self.title_height = self.list_title_h
        self.list_vpad = px(5)
        self.item_width = self.layout_w - 2 * self.item_margin
        self.item_height = self.cover_height + 2 * self.list_vpad
    else
        self.nb_cols = cover_cols(kbsettings.getCoverSize(), self.portrait_mode)
        self.item_margin = px(7)
        self.item_width = math.floor((self.layout_w - (1 + self.nb_cols) * self.item_margin) / self.nb_cols)
        self.title_font_size = 18
        self.title_height = math.ceil(text_height(self.title_font_size) * 2 * 1.05)
        self.gap_title = px(3)
        self.cover_width = self.item_width
        self.cover_height = math.floor(self.item_width * 1.38)
        self.progress_slot_h = grid_progress_slot_height(self.title_font_size)
        self.item_height = self.cover_height + self.gap_title + self.title_height + self.progress_slot_h
    end

    self.cells = {}
    self.cell_by_entry = {}
    self.row_bounds = {}
    self.row_slots = {}
    self._mounted_rows = {}
    -- 当前阅读性能档位参数（省内存 / 流畅），由设置页 PerfModeChanged 事件刷新
    self._perf = kbsettings.getPerfProfile()
    self.built_items = 0
    self.rows_height = 0
    self._open_row = nil
    self._load_failed = false
    self.selection_mode = false
    self.selected = {}
    self.selected_count = 0
    self._orig_subtitle = self.subtitle
    -- B-05：本地过滤框（按名称纯本地筛选当前已加载列表，不联网、不落盘）
    self._local_filter_on = self.enable_local_filter and true or false
    -- 工具栏是否显示「在线搜索 / 本地过滤」胶囊：所有书架页统一遵循设置页开关（默认开），
    -- 不再按页面强制显示，避免首页与资料库 / 搜索等子页按钮不一致。
    self._toolbar_search_on = kbsettings.getToolbarSearch()
    self._toolbar_filter_on = kbsettings.getToolbarSearch()
    self.local_filter = nil
    self._filter_source_items = nil

    -- 标题栏
    local title_bar_opts = {
        width = self.dimen.w,
        fullscreen = "true",
        align = "center",
        with_bottom_line = true,
        title = self.title or "",
        subtitle = self.subtitle,
        subtitle_truncate_left = false,
        title_top_padding = Screen:scaleBySize(6),
        button_padding = Screen:scaleBySize(5),
        left_icon = self.title_bar_left_icon,
        left_icon_size_ratio = 1,
        left_icon_tap_callback = function() self:onLeftButtonTap() end,
        right_icon_size_ratio = 1,
        show_parent = self.show_parent or self,
    }
    if (self.title_bar_right_icon or "close") == "close" then
        title_bar_opts.close_callback = function() self:onClose() end
    else
        title_bar_opts.right_icon = self.title_bar_right_icon
        title_bar_opts.right_icon_tap_callback = function() self:onBack() end
        title_bar_opts.right_icon_allow_flash = false
    end
    self.title_bar = TitleBar:new(title_bar_opts)
    self.tb_h = self.title_bar:getHeight()
    self.has_toolbar = self:_computeHasToolbar()
    if self.has_toolbar then
        self.toolbar_widget, self.toolbar_row_h = self:_buildToolbar()
        self.toolbar_h = self.toolbar_widget:getSize().h or 0
    else
        self.toolbar_widget = VerticalSpan:new{ width = 0 }
        self.toolbar_h = 0
    end
    self.body_h_full = self.inner_h - self.tb_h - self.toolbar_h

    -- 底部状态文字
    self.status_h = text_height(self.fs_status) + px(12)
    self.status_margin = VerticalSpan:new{ width = px(6) }
    self.status_box = CenterContainer:new{
        dimen = Geom:new{ x = 0, y = 0, w = self.layout_w, h = self.status_h },
    }
    self._bottom_attached = false

    -- 滚动区
    self.item_group = VerticalGroup:new{ align = "left" }
    self.scroll = KbScrollBox:new{
        dimen = Geom:new{ x = 0, y = 0, w = self.inner_w, h = self.body_h_full },
        show_parent = self.show_parent or self,
        scroll_bar_width = self.scroll_bar_width,
        swipe_full_view = true,
        step_scroll_grid_func = function() return self.row_bounds end,
        grid = self,
    }
    self.scroll[1] = self.item_group
    -- 选择模式下点滚动区空白处（子控件都没消费）退出选择模式；工具栏 / 底栏不在范围内
    -- 硬件翻页键（LPgFwd / RPgFwd / LPgBack / RPgBack）与物理返回键（优先退出多选）
    self.ges_events = self.ges_events or {}
    self.ges_events.TapBlank = {
        GestureRange:new{ ges = "tap", range = function() return self.scroll and self.scroll.dimen end },
    }
    self.key_events = self.key_events or {}
    self.key_events.PageForward = { { "LPgFwd" }, { "RPgFwd" } }
    self.key_events.PageBack = { { "LPgBack" }, { "RPgBack" } }
    self.key_events.Back = { { "Back" } }
    self.sel_empty = VerticalGroup:new{}

    -- 底部选择操作条（预构建以取得高度）
    local bar, bar_h = self:_buildSelBar()
    self.sel_bar = bar
    self.sel_bar_h = bar_h

    -- 整体内容
    self.content_group = VerticalGroup:new{
        align = "left",
        self.title_bar,
        self.toolbar_widget,
        self.scroll,
        self.sel_empty,
    }
    self[1] = FrameContainer:new{
        bordersize = 0, padding = 0, margin = 0,
        background = Blitbuffer.COLOR_WHITE,
        self.content_group,
    }

    -- 构建首屏条目
    self:_appendItems(#self.items)
    self:_updateStatusLabel(false)
    self:_reflowScroll(false)
    self._ready = true
    self:_refreshCoverQueue()
end

function KbScrollGrid:itemCount()
    if self.fetch_more then
        if self.count then return self.count end
        return #self.items + (self.has_more and 1 or 0)
    end
    if self.count then return self.count end
    return #self.items
end

function KbScrollGrid:loadServerPage(sp)
    if self.loaded_pages[sp] then return true end
    if not self.fetch_page then return false end
    local list, total, per = self.fetch_page(sp)
    if not list then return false end
    if total then self.count = total end
    if per and per > 0 then self.api_perpage = per end
    local base = (sp - 1) * (self.api_perpage or 20)
    for i, item in ipairs(list) do
        self.items[base + i] = item
    end
    self.loaded_pages[sp] = true
    return true
end

function KbScrollGrid:getItem(index)
    if not self.fetch_page then
        return self.items[index]
    end
    if self.items[index] then return self.items[index] end
    local per = self.api_perpage or 20
    local sp = math.floor((index - 1) / per) + 1
    if not self:loadServerPage(sp) then return nil end
    return self.items[index]
end

function KbScrollGrid:isSelectable(entry)
    if not entry then return false end
    if self.is_selectable_cb then
        return self.is_selectable_cb(entry) and true or false
    end
    return entry.kind == "series"
end

-- 没有任何胶囊可画时不算有工具栏（避免画出空工具栏行）
function KbScrollGrid:_computeHasToolbar()
    return ((self.filter_text and self.filter_cb) or (self.sort_text and self.sort_cb)
        or self.view_cb or self.is_selectable_cb
        or (self._toolbar_search_on and self.search_cb)
        or (self._toolbar_filter_on and self._local_filter_on)) and true or false
end

function KbScrollGrid:_buildToolbar()
    -- 选择模式仍要显示「点按选择 · 点空白处退出」提示，其余情况没有胶囊就不画工具栏行
    if not self.has_toolbar and not self.selection_mode then
        return VerticalSpan:new{ width = 0 }, 0
    end
    local tb, row_h = build_kavita_toolbar(self.inner_w, {
        fs = self.fs_toolbar or 15,
        filter_text = self.filter_text,
        filter_icon = self.filter_icon,
        filter_cb = self.filter_cb and function() self.filter_cb(self) end or nil,
        sort_text = self.sort_text,
        sort_cb = self.sort_cb and function() self.sort_cb(self) end or nil,
        search_text = self.search_text,
        search_cb = (self._toolbar_search_on and self.search_cb) and function() self.search_cb(self) end or nil,
        local_filter_text = self._local_filter_on
            and (self.local_filter and T(_("过滤：%1"), self.local_filter) or _("本地过滤")) or nil,
        local_filter_active = (self.local_filter ~= nil and self.local_filter ~= ""),
        local_filter_cb = (self._toolbar_filter_on and self._local_filter_on) and function() self:openLocalFilterDialog() end or nil,
        view_text = self.view_text,
        view_cb = self.view_cb and function() self.view_cb(self) end or nil,
        view_mode = self.view_mode,
        select_cb = self.is_selectable_cb and function() self:setSelectionMode(true) end or nil,
        selection_mode = self.selection_mode,
        row_h = self.toolbar_row_h,
    })
    return tb, row_h
end

-- 兼容旧名
KbScrollGrid._buildFilterRow = KbScrollGrid._buildToolbar

function KbScrollGrid:_syncScrollHeight()
    if not self.scroll then return false end
    self.body_h_full = (self.inner_h or self.dimen.h) - (self.tb_h or 0) - (self.toolbar_h or 0)
    local target_h = math.max(0, self.body_h_full - (self.selection_mode and (self.sel_bar_h or 0) or 0))
    if self.scroll.dimen and self.scroll.dimen.h ~= target_h then
        self.scroll.dimen = Geom:new{ x = 0, y = 0, w = self.inner_w, h = target_h }
        return true
    end
    return false
end

function KbScrollGrid:refreshToolbar(no_repaint)
    if not self.has_toolbar then return end
    local tb, row_h = self:_buildToolbar()
    self.toolbar_row_h = row_h or self.toolbar_row_h
    self.toolbar_widget = tb
    self.toolbar_h = (tb.getSize and tb:getSize().h) or 0
    if self.content_group then
        self.content_group[2] = tb
    end
    local h_changed = self:_syncScrollHeight()
    if self.content_group then
        self.content_group:resetLayout()
    end
    if h_changed and self._ready then
        self:_reflowScroll(true)
    end
    if not no_repaint then set_dirty_safe(self, "ui") end
end

-- 设置页「工具栏显示搜索与过滤」开关变更后，即时刷新已打开页面的工具栏（不重建单元格）
function KbScrollGrid:onToolbarSearchChanged()
    self._toolbar_search_on = kbsettings.getToolbarSearch()
    self._toolbar_filter_on = kbsettings.getToolbarSearch()
    self.has_toolbar = self:_computeHasToolbar()
    if not self.has_toolbar and not self.selection_mode then
        -- 开关关掉后没有任何胶囊可画：撤掉工具栏行，避免空工具栏
        self.toolbar_widget = VerticalSpan:new{ width = 0 }
        self.toolbar_h = 0
        if self.content_group then
            self.content_group[2] = self.toolbar_widget
        end
        local h_changed = self:_syncScrollHeight()
        if self.content_group then
            self.content_group:resetLayout()
        end
        if h_changed and self._ready then
            self:_reflowScroll(true)
        end
        set_dirty_safe(self, "ui")
        return
    end
    self:refreshToolbar()
end

function KbScrollGrid:_buildSelBar()
    local loaded_selectable = 0
    local local_selected = 0
    local download_candidates = 0
    -- 遍历全部条目（而不是仅已挂载的单元格）：虚拟化后窗口外的条目没有 KbCell，但计数必须覆盖全量
    for i = 1, #self.items do
        local entry = self.items[i]
        if entry then
            local cell = self.cell_by_entry[entry]
            -- 已选项先补刷陈旧的本地状态，保证「下载本地 (N)」「删除本地 (N)」计数准确
            if cell and self.selected[entry] and cell._local_stale then
                self:_refreshCellLocalStatus(cell)
            end
            if self:isSelectable(entry) then
                loaded_selectable = loaded_selectable + 1
                if self.selected[entry] then
                    if (entry.local_count or 0) > 0 then
                        local_selected = local_selected + 1
                    end
                    local candidate = (entry.local_count or 0) <= 0
                    if self.download_candidate_cb then
                        local okc, res = pcall(self.download_candidate_cb, entry)
                        candidate = okc and res ~= false
                    end
                    if candidate then
                        download_candidates = download_candidates + 1
                    end
                end
            end
        end
    end
    local all_partial = self.fetch_page ~= nil and loaded_selectable < self:itemCount()
    local bar, bar_h = build_selection_bar(self.inner_w, self.fs_btn or 15, self.selected_count or 0, loaded_selectable, {
        on_toggle_all = function(unselect) self:toggleSelectAll(unselect) end,
        on_download = function() self:downloadSelected() end,
        on_delete = function() self:deleteSelected() end,
        on_done = function() self:setSelectionMode(false) end,
    }, local_selected, all_partial, download_candidates)
    self.sel_bar_h = bar_h
    return bar, bar_h
end

function KbScrollGrid:_updateTitleSubtitle()
    local tb = self.title_bar
    if not tb or not tb.subtitle_widget then return end
    local text
    if self.selection_mode then
        text = T(_("已选 %1 项"), self.selected_count or 0)
    elseif self.local_filter then
        text = T(_("过滤：%1 · 匹配 %2 项"), self.local_filter, self:_contentCount(self.items))
    else
        text = self._orig_subtitle
    end
    if text then
        tb:setSubTitle(text)
    end
end

function KbScrollGrid:_updateSelBar(no_repaint)
    if not self.selection_mode then return end
    local bar, bar_h = self:_buildSelBar()
    self.sel_bar = bar
    self.content_group[4] = bar
    local body_h = self.body_h_full - (bar_h or self.sel_bar_h or 0)
    if self.scroll.dimen.h ~= body_h then
        self.scroll.dimen = Geom:new{ x = 0, y = 0, w = self.inner_w, h = body_h }
        self.content_group:resetLayout()
        self:_reflowScroll(true)
    else
        self.content_group:resetLayout()
    end
    if not no_repaint then set_dirty_safe(self, "ui") end
end

function KbScrollGrid:toggleSelectAll(unselect)
    for i = 1, #self.items do
        local e = self.items[i]
        if e and self:isSelectable(e) then
            if unselect then
                if self.selected[e] then
                    self.selected[e] = nil
                    self.selected_count = self.selected_count - 1
                end
            else
                if not self.selected[e] then
                    self.selected[e] = true
                    self.selected_count = self.selected_count + 1
                end
            end
            local cell = self.cell_by_entry[e]
            if cell then cell:refreshOverlays() end
        end
    end
    self:_updateSelBar(true)
    self:_updateTitleSubtitle()
    set_dirty_safe(self, "ui")
end

function KbScrollGrid:selectFirstN(n)
    local count = 0
    for i = 1, #self.items do
        local e = self.items[i]
        if e and self:isSelectable(e) then
            if count >= n then break end
            if not self.selected[e] then
                self.selected[e] = true
                self.selected_count = self.selected_count + 1
                count = count + 1
            end
            local cell = self.cell_by_entry[e]
            if cell then cell:refreshOverlays() end
        end
    end
    self:_updateSelBar(true)
    self:_updateTitleSubtitle()
    set_dirty_safe(self, "ui")
end

-- 长按简介弹窗里的「多选」入口：进入选择模式并选中该条目（合并刷屏为一次）
function KbScrollGrid:selectEntry(entry)
    if not entry or not self:isSelectable(entry) then return end
    if not self.selection_mode then
        self:setSelectionMode(true, true)
    end
    if not self.selected[entry] then
        self.selected[entry] = true
        self.selected_count = self.selected_count + 1
    end
    local cell = self.cell_by_entry[entry]
    if cell then
        cell:refreshOverlays()
    end
    self:_updateSelBar(true)
    self:_updateTitleSubtitle()
    set_dirty_safe(self, "ui")
end

function KbScrollGrid:deleteSelected()
    local entries = {}
    for i = 1, #self.items do
        local e = self.items[i]
        if e and self.selected[e] then
            entries[#entries + 1] = e
        end
    end
    if #entries == 0 then return end
    if self.delete_local_cb then
        self.delete_local_cb(self, entries)
    end
end

function KbScrollGrid:downloadSelected()
    local entries = {}
    for i = 1, #self.items do
        local e = self.items[i]
        if e and self.selected[e] then
            entries[#entries + 1] = e
        end
    end
    if #entries == 0 then return end
    if self.download_local_cb then
        self.download_local_cb(self, entries)
    end
end

-- 选择模式下点滚动区空白处退出选择模式（单元格 / 工具栏胶囊 / 底栏按钮会先消费点击）
-- 已选中条目时收紧误触：仅点在末行下方大空白区才退出选择模式，避免 7dp 缝隙误点清空全部已选。
function KbScrollGrid:onTapBlank(arg, ges)
    if not self.selection_mode then return false end
    if (self.selected_count or 0) > 0 then
        local pos = ges and ges.pos
        local sc = self.scroll
        if not (pos and pos.y and sc and sc.dimen) then
            return true
        end
        local tap_y = pos.y - (sc.dimen.y or 0) + (sc._scroll_offset_y or 0)
        local content_bottom = self.rows_height or 0
        local last_rb = self.row_bounds and self.row_bounds[#self.row_bounds]
        if last_rb and last_rb.content_bottom then
            content_bottom = last_rb.content_bottom
        end
        if tap_y <= content_bottom + (self.item_margin or px(7)) then
            return true
        end
    end
    self:setSelectionMode(false)
    return true
end

function KbScrollGrid:_scrollByPage(dir)
    local sc = self.scroll
    if not sc or not sc._scrollBy then return false end
    local view_h = (sc.dimen and sc.dimen.h) or self.body_h_full or 0
    if view_h <= 0 then return false end
    local step = math.max(px(40), math.floor(view_h * 0.85))
    sc:_scrollBy(0, dir * step)
    return true
end

function KbScrollGrid:onPageForward()
    return self:_scrollByPage(1)
end

function KbScrollGrid:onPageBack()
    return self:_scrollByPage(-1)
end

function KbScrollGrid:onBack()
    if self.selection_mode then
        self:setSelectionMode(false)
        return true
    end
    self:onClose()
    return true
end

function KbScrollGrid:setSelectionMode(on, no_repaint)
    on = on and true or false
    if self.selection_mode == on then return end
    self.selection_mode = on
    self.selected = {}
    self.selected_count = 0
    local tb, row_h = self:_buildToolbar()
    self.toolbar_row_h = row_h or self.toolbar_row_h
    self.toolbar_widget = tb
    self.toolbar_h = (tb.getSize and tb:getSize().h) or 0
    self.content_group[2] = tb
    if on then
        local bar, bar_h = self:_buildSelBar()
        self.sel_bar = bar
        self.sel_bar_h = bar_h or self.sel_bar_h
        self.content_group[4] = bar
    else
        self.content_group[4] = self.sel_empty
    end
    self:_syncScrollHeight()
    self.content_group:resetLayout()
    -- 列表模式：进入选择模式时行首多一列勾选框，文字区收窄避免行溢出；退出时恢复全宽
    if self.view_mode == "list" and self.list_text_w_full then
        self.list_text_w = on and math.max(px(40), self.list_text_w_full - self.check_d - self.check_gap)
            or self.list_text_w_full
    end
    -- 只刷新已挂载单元格；窗口外条目挂载时 KbCell:init 会按当前选择状态重建覆盖层
    for _, cell in pairs(self.cell_by_entry) do
        if cell and cell.refreshOverlays then
            cell:refreshOverlays()
        end
    end
    self:_updateTitleSubtitle()
    self:_reflowScroll(true)
    if not no_repaint then set_dirty_safe(self, "ui") end
end

-- 刷新单个单元格的本地状态（本地数量 / 阅读进度 / 副标题 + 覆盖层）
function KbScrollGrid:_refreshCellLocalStatus(cell)
    if not cell or cell.is_header then return end
    local e = cell.entry
    if e and (e.kind == "series" or e.kind == "book") then
        if self.local_count_cb then
            e.local_count = self.local_count_cb(e) or 0
        end
        if self.read_progress_cb then
            local r, ch = self.read_progress_cb(e)
            e._read_ratio = r
            e._read_chapter = ch
        end
        if self.meta_text_cb then
            e.meta_text = self.meta_text_cb(e)
            if cell.updateMeta then cell:updateMeta() end
        end
        if cell.updateReadRow then cell:updateReadRow() end
        cell:refreshOverlays()
    end
    cell._local_stale = false
end

-- 本地状态刷新只覆盖视口附近（上下各多一行，与 _refreshCoverQueue 的视口判定一致）的单元格；
-- 窗口外的只标记为陈旧，等进入视口（_refreshCoverQueue）或被选中（_buildSelBar）时再刷新，
-- 避免大列表上每次刷新都全量扫目录 / 读 sidecar。
function KbScrollGrid:refreshLocalStatus()
    if not self.local_count_cb and not self.read_progress_cb then return end
    local sc = self.scroll
    local off = sc and sc._scroll_offset_y or 0
    local view_h = (sc and sc.dimen and sc.dimen.h) or self.body_h_full
    local view_top = off - self.item_height
    local view_bottom = off + view_h + self.item_height
    for _, cell in pairs(self.cell_by_entry) do
        if cell and not cell.is_header then
            local row_idx = cell.row_idx
            local rb = row_idx and self.row_bounds[row_idx]
            if (not rb) or (rb.content_bottom >= view_top and rb.content_top <= view_bottom) then
                self:_refreshCellLocalStatus(cell)
            else
                cell._local_stale = true
            end
        end
    end
    self._local_refreshed = true
    if self.selection_mode then
        self:_updateSelBar()
    else
        set_dirty_safe(self, "ui")
    end
end

-- B-05：本地过滤框入口（按名称筛选当前已加载列表；留空确认即清空并恢复完整列表）
function KbScrollGrid:openLocalFilterDialog()
    if not self._local_filter_on then return end
    local dlg
    dlg = MultiInputDialog:new{
        title = _("过滤当前列表"),
        fields = {
            {
                description = _("按系列名过滤当前列表（留空显示全部）"),
                text = self.local_filter or "",
                hint = _("输入关键词"),
            },
        },
        buttons = {
            {
                {
                    text = _("取消"),
                    id = "close",
                    callback = function()
                        UIManager:close(dlg)
                    end,
                },
                {
                    text = _("确定"),
                    callback = function()
                        local fields = dlg:getFields()
                        local q = tostring((fields and fields[1]) or "")
                        q = q:gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dlg)
                        self:setLocalFilter(q)
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
    if dlg.onShowKeyboard then dlg:onShowKeyboard() end
end

function KbScrollGrid:_matchesLocalFilter(entry, q_lower)
    if type(entry) ~= "table" then return false end
    if entry.kind == "header" or entry.kind == "custom" then return false end
    local name = entry.text
    if name == nil or name == "" then name = entry.title end
    if (name == nil or name == "") and entry.filename then name = entry.filename end
    if name == nil or name == "" then name = entry.name end
    if not name then return false end
    return tostring(name):lower():find(q_lower, 1, true) ~= nil
end

-- 重建网格单元格 / 行索引（仅本地重排，不请求网络）
function KbScrollGrid:_rebuildView(no_repaint)
    -- 丢弃旧单元格前先释放已解码位图（C 内存不交给 Lua GC 终结器）
    if self.cell_by_entry then
        for _, cell in pairs(self.cell_by_entry) do
            if cell and cell.cover_image and type(cell.unloadCover) == "function" then
                cell:unloadCover()
            end
        end
    end
    self.cells = {}
    self.cell_by_entry = {}
    self.row_bounds = {}
    self.row_slots = {}
    self._mounted_rows = {}
    self.built_items = 0
    self.rows_height = 0
    self._open_row = nil
    self._bottom_attached = false
    self.item_group = VerticalGroup:new{ align = "left" }
    if self.scroll then
        self.scroll[1] = self.item_group
        self.scroll._scroll_offset_y = 0
    end
    self._last_scroll_off = nil
    self._scroll_dir = nil
    self:_appendItems(#self.items)
    self:_updateStatusLabel(false)
    self:_reflowScroll(false)
    self:_updateTitleSubtitle()
    self:_refreshCoverQueue()
    if not no_repaint then set_dirty_safe(self, "ui") end
end

-- 封面大小变更（设置页切换后由 CoverSizeChanged 事件触发）：仅网格模式生效，列数变化才重建
function KbScrollGrid:refreshCoverSize()
    if not self._ready or self.view_mode ~= "grid" then return end
    local nb_cols = cover_cols(kbsettings.getCoverSize(), self.portrait_mode)
    if nb_cols == self.nb_cols then return end
    self.nb_cols = nb_cols
    self.item_width = math.floor((self.layout_w - (1 + nb_cols) * self.item_margin) / nb_cols)
    self.cover_width = self.item_width
    self.cover_height = math.floor(self.item_width * 1.38)
    self.progress_slot_h = self.progress_slot_h or grid_progress_slot_height(self.title_font_size)
    self.item_height = self.cover_height + self.gap_title + self.title_height + self.progress_slot_h
    self:_rebuildView()
end

function KbScrollGrid:onCoverSizeChanged()
    self:refreshCoverSize()
end

-- 阅读性能档位切换（设置页切换后由 PerfModeChanged 事件触发）：刷新窗口参数，重算挂载行并按新预算重排封面
function KbScrollGrid:onPerfModeChanged()
    self._perf = kbsettings.getPerfProfile()
    if self._closing or not self._ready then return end
    self:_updateCellWindow()
    self:_refreshCoverQueue()
    if not self._cover_paused then
        set_dirty_safe(self, "ui")
    end
end

-- 应用 / 清空本地过滤：按名称大小写不敏感子串匹配当前已加载条目（纯本地，不联网、不落盘）
function KbScrollGrid:setLocalFilter(query)
    if not self._local_filter_on then return end
    local q = tostring(query or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if self.selection_mode then self:setSelectionMode(false) end
    if q == "" then
        if not self.local_filter then return end
        self.local_filter = nil
        if self._filter_source_items then
            self.items = self._filter_source_items
            self._filter_source_items = nil
        end
    else
        if not self._filter_source_items then
            self._filter_source_items = self.items
        end
        local q_lower = q:lower()
        local filtered = {}
        for _, entry in ipairs(self._filter_source_items) do
            if self:_matchesLocalFilter(entry, q_lower) then
                filtered[#filtered + 1] = entry
            end
        end
        self.local_filter = q
        self.items = filtered
    end
    self:_rebuildView(true)
    if self.has_toolbar then
        self:refreshToolbar(true)
    end
    set_dirty_safe(self, "ui")
    if self.local_filter and self:_contentCount(self.items) == 0 then
        UIManager:show(InfoMessage:new{ text = T(_("没有匹配「%1」的系列"), self.local_filter), timeout = 2 })
    end
end

function KbScrollGrid:onCellSelect(cell)
    if not self:isSelectable(cell.entry) then return end
    local e = cell.entry
    if self.selected[e] then
        self.selected[e] = nil
        self.selected_count = self.selected_count - 1
    else
        self.selected[e] = true
        self.selected_count = self.selected_count + 1
    end
    cell:refreshOverlays()
    self:_updateSelBar(true)
    self:_updateTitleSubtitle()
    set_dirty_safe(self, "ui")
end

function KbScrollGrid:_detachBottom()
    if self._bottom_attached then
        table.remove(self.item_group)
        table.remove(self.item_group)
        self._bottom_attached = false
    end
end

function KbScrollGrid:_attachBottom()
    if self.hide_bottom_status then return end
    if not self._bottom_attached then
        table.insert(self.item_group, self.status_margin)
        table.insert(self.item_group, self.status_box)
        self._bottom_attached = true
    end
end

function KbScrollGrid:_appendHeader(entry)
    local fs = 17
    local label = TextWidget:new{
        text = entry.text or "",
        face = Font:getFace("cfont", fs),
        bold = true,
    }
    local lsz = label:getSize()
    local pad_t = px(12)
    local pad_b = px(5)
    local pad_l = self.item_margin + px(1)
    local header_h = lsz.h + pad_t + pad_b
    local row = HorizontalGroup:new{ align = "center" }
    table.insert(row, HorizontalSpan:new{ width = pad_l })
    table.insert(row, label)
    local line_w = self.layout_w - pad_l * 2 - lsz.w - px(10)
    if line_w > px(16) then
        table.insert(row, HorizontalSpan:new{ width = px(10) })
        table.insert(row, CenterContainer:new{
            dimen = Geom:new{ x = 0, y = 0, w = line_w, h = lsz.h },
            make_line(line_w, Blitbuffer.COLOR_GRAY_D),
        })
    end
    -- 分段标题必须从这个新行开始，关闭上一批懒加载遗留的半满行
    self._open_row = nil
    local row_idx = #self.row_bounds + 1
    local top = self.rows_height
    table.insert(self.item_group, CenterContainer:new{
        dimen = Geom:new{ w = self.layout_w, h = header_h },
        row,
    })
    self.rows_height = self.rows_height + header_h
    self.row_bounds[row_idx] = {
        row_num = row_idx,
        top = top,
        content_top = top,
        content_bottom = self.rows_height - 1,
        bottom = self.rows_height - 1,
    }
end

-- 自定义整行区块（阅读概览卡片等），与分段标题一样强制另起一行、不进入网格列 */
function KbScrollGrid:_appendCustomBlock(entry)
    local widget = entry.widget
    if not widget and entry.build then
        local ok, w = pcall(entry.build, self)
        if ok and w then widget = w end
    end
    self._open_row = nil
    local row_idx = #self.row_bounds + 1
    local top = self.rows_height
    local h = 0
    if widget then
        local ok, sz = pcall(function() return widget:getSize() end)
        if ok and sz and sz.h then h = sz.h end
    end
    h = entry.height or h
    if h <= 0 then h = px(8) end
    if widget then
        table.insert(self.item_group, CenterContainer:new{
            dimen = Geom:new{ w = self.layout_w, h = h },
            widget,
        })
    else
        table.insert(self.item_group, VerticalSpan:new{ width = h })
    end
    self.rows_height = self.rows_height + h
    self.row_bounds[row_idx] = {
        row_num = row_idx,
        top = top,
        content_top = top,
        content_bottom = self.rows_height - 1,
        bottom = self.rows_height - 1,
    }
end

-- 行索引二分：第一条 content_bottom >= y 的行（行按纵向顺序单调递增）
function KbScrollGrid:_firstRowAtOrAfter(y)
    local rb = self.row_bounds
    local lo, hi = 1, #rb
    local ans = #rb + 1
    while lo <= hi do
        local mid = math.floor((lo + hi) / 2)
        if rb[mid].content_bottom >= y then
            ans = mid
            hi = mid - 1
        else
            lo = mid + 1
        end
    end
    return ans
end

-- 行索引二分：最后一条 content_top <= y 的行
function KbScrollGrid:_lastRowAtOrBefore(y)
    local rb = self.row_bounds
    local lo, hi = 1, #rb
    local ans = 0
    while lo <= hi do
        local mid = math.floor((lo + hi) / 2)
        if rb[mid].content_top <= y then
            ans = mid
            lo = mid + 1
        else
            hi = mid - 1
        end
    end
    return ans
end

-- 给行槽位填入真实单元格控件（unmounted 占位符 -> HorizontalGroup）
function KbScrollGrid:_mountRow(slot)
    if slot.mounted then return end
    local row = HorizontalGroup:new{ align = "top" }
    table.insert(row, HorizontalSpan:new{ width = self.item_margin })
    for idx = slot.first, slot.last do
        local entry = self.items[idx]
        if entry then
            local cell = KbCell:new{
                entry = entry,
                menu = self,
                height = self.item_height,
                width = self.item_width,
                show_parent = self.show_parent or self,
                dimen = Geom:new{ x = 0, y = 0, w = self.item_width, h = self.item_height },
            }
            cell.row_idx = slot.row_idx
            -- 网格已做过一次视口刷新后，新挂载的单元格先标记为陈旧，进入视口时再刷新
            if self._local_refreshed then cell._local_stale = true end
            self.cells[idx] = cell
            self.cell_by_entry[entry] = cell
            table.insert(row, cell)
            table.insert(row, HorizontalSpan:new{ width = self.item_margin })
        end
    end
    slot.row = row
    slot.widget[1] = row
    slot.mounted = true
    self._mounted_rows[slot.row_idx] = slot
end

-- 卸载行：释放已解码封面与整个 KbCell 控件树，槽位换回等高占位符（滚动高度不变）
function KbScrollGrid:_unmountRow(slot)
    if not slot.mounted then return end
    for idx = slot.first, slot.last do
        local cell = self.cells[idx]
        if cell then
            if cell.cover_image and type(cell.unloadCover) == "function" then
                cell:unloadCover()
            end
            self.cells[idx] = nil
            local entry = cell.entry
            if entry and self.cell_by_entry[entry] == cell then
                self.cell_by_entry[entry] = nil
            end
        end
    end
    slot.row = nil
    slot.widget[1] = VerticalSpan:new{ width = self.item_height }
    slot.mounted = false
    self._mounted_rows[slot.row_idx] = nil
end

-- 按当前滚动位置更新虚拟化窗口：挂载进入窗口的行、卸载离开滞回区的行
function KbScrollGrid:_updateCellWindow()
    if self._closing then return end
    local sc = self.scroll
    if not sc or not sc.dimen then return end
    local view_h = sc.dimen.h or self.body_h_full or 0
    if view_h <= 0 then return end
    local prof = self._perf or DEFAULT_PERF
    local off = sc._scroll_offset_y or 0
    local mount_top = off - view_h * prof.cell_mount_screens
    local mount_bottom = off + view_h + view_h * prof.cell_mount_screens
    local keep_top = off - view_h * prof.cell_unmount_screens
    local keep_bottom = off + view_h + view_h * prof.cell_unmount_screens
    local changed = false
    for row_idx, slot in pairs(self._mounted_rows) do
        local rb = self.row_bounds[row_idx]
        if (not rb) or rb.content_bottom < keep_top or rb.content_top > keep_bottom then
            self:_unmountRow(slot)
            changed = true
        end
    end
    local first = self:_firstRowAtOrAfter(mount_top)
    local last = self:_lastRowAtOrBefore(mount_bottom)
    for row_idx = first, last do
        local slot = self.row_slots[row_idx]
        if slot and slot.kind == "cells" and not slot.mounted then
            self:_mountRow(slot)
            changed = true
        end
    end
    if changed then
        self.item_group:resetLayout()
    end
end

-- 把第 built_items+1 .. up_to 个条目登记进布局计划（轻量：只算行位置 + 行槽位，不建单元格控件）
-- 真实 KbCell 控件由 _updateCellWindow 按视口窗口挂载（大库不再一次性构造全部单元格）。
-- 懒加载追加时若上一批最后一行未填满（如 20 个系列按 3 列排会余 1 格），
-- 继续往这一行里补条目，避免每加载一页就在网格里留下一个空位。
function KbScrollGrid:_appendItems(up_to)
    if not up_to or up_to <= self.built_items then return end
    self:_detachBottom()
    local i = self.built_items + 1
    while i <= up_to do
        local entry = self.items[i]
        if not entry then break end
        if entry.kind == "header" then
            self:_appendHeader(entry)
            local row_idx = #self.row_bounds
            self.cells[i] = { entry = entry, is_header = true, cover_loaded = true, row_idx = row_idx }
            i = i + 1
            self.built_items = i - 1
        elseif entry.kind == "custom" then
            self:_appendCustomBlock(entry)
            local row_idx = #self.row_bounds
            self.cells[i] = { entry = entry, is_header = true, cover_loaded = true, row_idx = row_idx }
            i = i + 1
            self.built_items = i - 1
        else
            local slot, row_idx, cols
            if self._open_row and self._open_row.cols < self.nb_cols then
                slot = self._open_row.slot
                row_idx = self._open_row.row_idx
                cols = self._open_row.cols
            else
                local row_top = self.rows_height
                table.insert(self.item_group, VerticalSpan:new{ width = self.item_margin })
                self.rows_height = self.rows_height + self.item_margin
                local content_top = self.rows_height
                -- 行槽位：先用等高占位符（不创建单元格），进入视口窗口时由 _mountRow 换成真实控件
                local row_holder = LeftContainer:new{
                    dimen = Geom:new{ w = self.layout_w, h = self.item_height },
                    VerticalSpan:new{ width = self.item_height },
                }
                row_idx = #self.row_bounds + 1
                cols = 0
                table.insert(self.item_group, row_holder)
                self.rows_height = self.rows_height + self.item_height
                local content_bottom = self.rows_height - 1
                self.row_bounds[row_idx] = {
                    row_num = row_idx,
                    top = row_top,
                    content_top = content_top,
                    content_bottom = content_bottom,
                    bottom = content_bottom,
                }
                slot = {
                    kind = "cells", row_idx = row_idx, widget = row_holder,
                    first = i, last = i - 1, cols = 0, mounted = false,
                }
                self.row_slots[row_idx] = slot
            end
            local last_before = slot.last
            while i <= up_to and cols < self.nb_cols do
                entry = self.items[i]
                if not entry or entry.kind == "header" or entry.kind == "custom" then break end
                entry.idx = i
                if (entry.kind == "series" or entry.kind == "book") and self.local_count_cb then
                    entry.local_count = self.local_count_cb(entry) or 0
                end
                if (entry.kind == "series" or entry.kind == "book") and self.read_progress_cb then
                    local r, ch = self.read_progress_cb(entry)
                    entry._read_ratio = r
                    entry._read_chapter = ch
                end
                if self.meta_text_cb then
                    entry.meta_text = self.meta_text_cb(entry)
                end
                slot.last = i
                slot.cols = cols + 1
                cols = cols + 1
                i = i + 1
            end
            -- 已挂载的行被追加上新单元格（懒加载跨页补位）：先卸载，交给本次 _updateCellWindow 重挂整行
            if slot.mounted and slot.last ~= last_before then
                self:_unmountRow(slot)
            end
            if cols < self.nb_cols then
                self._open_row = { slot = slot, row_idx = row_idx, cols = cols }
            else
                self._open_row = nil
            end
            self.built_items = i - 1
        end
    end
    self:_updateCellWindow()
    self:_attachBottom()
end

function KbScrollGrid:_reflowScroll(keep_offset)
    local sc = self.scroll
    if not sc then return end
    local off = keep_offset and (sc._scroll_offset_y or 0) or 0
    self.item_group:resetLayout()
    sc._is_scrollable = nil
    sc._v_scroll_bar = nil
    sc._h_scroll_bar = nil
    sc._max_scroll_offset_x = 0
    sc._max_scroll_offset_y = 0
    sc._scroll_offset_x = 0
    sc._scroll_offset_y = 0
    self._relayouting = true
    sc:initState()
    local max = sc._max_scroll_offset_y or 0
    if off < 0 then off = 0 end
    if off > max then off = max end
    sc._scroll_offset_y = off
    self._relayouting = false
    sc:_scrollBy(0, 0)
end

function KbScrollGrid:_setStatus(text)
    if not self.status_box then return end
    local fs = self.fs_status or 13
    self.status_box[1] = CenterContainer:new{
        dimen = Geom:new{ x = 0, y = 0, w = self.layout_w, h = self.status_h },
        TextWidget:new{
            text = text or "",
            face = Font:getFace("cfont", fs),
            bold = false,
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        },
    }
    self.item_group:resetLayout()
end

function KbScrollGrid:_contentCount(list)
    local n = 0
    for i = 1, #list do
        local it = list[i]
        if it and it.kind ~= "header" and it.kind ~= "custom" then n = n + 1 end
    end
    return n
end

function KbScrollGrid:_updateStatusLabel(repaint)
    if self.local_filter then
        -- 本地过滤期间只展示匹配计数，不展示「加载更多」等联网语义
        local matched = self:_contentCount(self.items)
        self:_setStatus(T(_("— 共 %1 项 —"), matched))
        if repaint then set_dirty_safe(self, "ui") end
        return
    end
    local total = self:itemCount()
    if not self.fetch_page and not self.fetch_more then
        total = self:_contentCount(self.items)
    end
    local loaded = self:_contentCount(self.items)
    local text
    if self.fetch_more and self.has_more then
        if self._loading_more then
            text = _("正在加载更多…")
        elseif self._load_failed then
            text = self.count and T(_("加载更多失败，继续上滑重试（已加载 %1 / %2）"), loaded, self.count)
                or T(_("加载更多失败，继续上滑重试（已加载 %1）"), loaded)
        else
            text = self.count and T(_("已加载 %1 / %2，继续上滑加载更多"), loaded, self.count)
                or T(_("已加载 %1，继续上滑加载更多"), loaded)
        end
    elseif self.fetch_page and loaded < total then
        if self._loading_more then
            text = _("正在加载更多…")
        elseif self._load_failed then
            text = T(_("加载更多失败，继续上滑重试（已加载 %1 / %2）"), loaded, total)
        else
            text = T(_("已加载 %1 / %2，继续上滑加载更多"), loaded, total)
        end
    else
        text = T(_("— 共 %1 项 —"), loaded)
    end
    self:_setStatus(text)
    if repaint then set_dirty_safe(self, "ui") end
end

-- 把单元格脏区裁剪到滚动视口和屏幕范围内。
-- Kindle EPDC 的 mxcfb ioctl 不会替越界矩形兜底：滚动时单元格坐标为负或超出屏幕，
-- 若直接把该区域交给 UIManager:setDirty，局部刷新会错位/丢失，屏幕上残留旧画面或大片空白。
function KbScrollGrid:_visibleCellRegion(cell)
    if not cell or not cell.dimen then return nil end
    local d = cell.dimen
    local sc = self.scroll
    local sx = sc and sc.dimen and sc.dimen.x or 0
    local sy = sc and sc.dimen and sc.dimen.y or 0
    local sw = sc and (sc._crop_w or (sc.dimen and sc.dimen.w)) or Screen:getWidth()
    local sh = sc and (sc._crop_h or (sc.dimen and sc.dimen.h)) or Screen:getHeight()
    local x0 = math.max(0, math.floor(d.x or 0), math.floor(sx))
    local y0 = math.max(0, math.floor(d.y or 0), math.floor(sy))
    local x1 = math.min(Screen:getWidth(), math.floor((d.x or 0) + (d.w or 0)), math.floor(sx + sw))
    local y1 = math.min(Screen:getHeight(), math.floor((d.y or 0) + (d.h or 0)), math.floor(sy + sh))
    if x1 <= x0 or y1 <= y0 then return nil end
    return Geom:new{ x = x0, y = y0, w = x1 - x0, h = y1 - y0 }
end

function KbScrollGrid:onScrollChanged()
    if self._relayouting or self._closing or not self._ready then return end
    -- 记录滚动方向（预取封面时优先滚动前方的一行）
    local sc = self.scroll
    local cur_off = sc and sc._scroll_offset_y or 0
    if self._last_scroll_off and cur_off ~= self._last_scroll_off then
        self._scroll_dir = cur_off > self._last_scroll_off and "down" or "up"
    end
    self._last_scroll_off = cur_off
    -- 同步更新虚拟化窗口：新滚入视口的行立即挂载单元格，避免滚动时露出空白；远行卸载释放内存
    self:_updateCellWindow()
    -- 滚动过程中暂停异步封面局部刷新：滚动时单元格坐标持续变化，
    -- 若封面加载回调在 EPD 刷新队列中按旧坐标局部刷新，Kindle 上会出现错位/残影。
    -- 停稳片刻（档位参数 scroll_quiet_delay）后再补载封面，并整屏重绘一次收尾。
    self._cover_paused = true
    self._cover_dirty = false
    if self.cover_timer then
        UIManager:unschedule(self.cover_timer)
        self.cover_timer = nil
    end
    if self._scroll_quiet_timer then
        UIManager:unschedule(self._scroll_quiet_timer)
        self._scroll_quiet_timer = nil
    end
    self._scroll_epoch = (self._scroll_epoch or 0) + 1
    local epoch = self._scroll_epoch
    self._scroll_quiet_timer = function()
        self._scroll_quiet_timer = nil
        if self._closing or self._scroll_epoch ~= epoch then return end
        self._cover_paused = false
        self:_refreshCoverQueue()
        set_dirty_safe(self, "ui")
    end
    local quiet_delay = (self._perf or DEFAULT_PERF).scroll_quiet_delay or 0.2
    UIManager:scheduleIn(quiet_delay, self._scroll_quiet_timer)
    self:_maybeLoadMore()
end

function KbScrollGrid:_maybeLoadMore()
    if self._loading_more or self._closing or not self._ready then return end
    -- 本地过滤期间只筛选已加载条目，不触发联网加载更多（保证「纯本地、不联网」）
    if self.local_filter then return end
    if not self.fetch_page and not self.fetch_more then return end
    if self.fetch_more then
        if not self.has_more then return end
    elseif self:_contentCount(self.items) >= self:itemCount() then
        return
    end
    if self.fail_cooldown and os.time() < self.fail_cooldown then return end
    local sc = self.scroll
    local off = sc._scroll_offset_y or 0
    local max = sc._max_scroll_offset_y or 0
    local view_h = sc.dimen.h or self.body_h_full
    if max - off > view_h * 0.75 then return end
    local sp = 1
    if self.fetch_page then
        while self.loaded_pages[sp] do sp = sp + 1 end
    end
    self._loading_more = true
    self._load_failed = false
    self:_setStatus(_("正在加载更多…"))
    set_dirty_safe(self, "ui")
    UIManager:forceRePaint()
    UIManager:nextTick(function()
        if self._closing then
            self._loading_more = false
            return
        end
        if self.fetch_more then
            local okc, list, has_more, total = pcall(self.fetch_more, self)
            self._loading_more = false
            if self._closing then return end
            if okc and type(list) == "table" then
                local appended = 0
                for _, item in ipairs(list) do
                    local k = item.key or item.id or item.download_url or item.href or item.text
                    if not k or not self._seen_entries[k] then
                        if k then self._seen_entries[k] = true end
                        self.items[#self.items + 1] = item
                        appended = appended + 1
                    end
                end
                self.has_more = has_more and true or false
                if total then self.count = total end
                self._load_failed = false
                if appended > 0 then
                    self:_appendItems(#self.items)
                    self:_reflowScroll(true)
                end
                self:_updateStatusLabel(true)
                logger.info("KavitaBooks: generic OPDS load more", tostring(appended),
                    "loaded", tostring(#self.items), "has_more", tostring(self.has_more))
                if appended > 0 then
                    self:_maybeLoadMore()
                end
            else
                self._load_failed = true
                self.fail_cooldown = os.time() + 3
                self:_updateStatusLabel(true)
            end
            return
        end
        local ok = self:loadServerPage(sp)
        self._loading_more = false
        if self._closing then return end
        if ok then
            self._load_failed = false
            self:_appendItems(#self.items)
            self:_reflowScroll(true)
            self:_updateStatusLabel(true)
            logger.info("KavitaBooks: load more", tostring(#self.items), "/", tostring(self:itemCount()),
                "offset", tostring(self.scroll and self.scroll._scroll_offset_y),
                "max", tostring(self.scroll and self.scroll._max_scroll_offset_y))
            self:_maybeLoadMore()
        else
            self._load_failed = true
            self.fail_cooldown = os.time() + 3
            self:_updateStatusLabel(true)
        end
    end)
end

-- 按预算保留 / 排队已解码封面（预算、可见阈值与预取策略来自当前性能档位 self._perf）：
-- 1) 视口内露出比例达到 cover_row_min_visible_ratio 的行是可见行，按露出高度从大到小优先占用封面预算；
-- 2) 剩余预算用于预取已挂载的相邻行：省内存档优先滚动方向前方、由近及远的一行；
--    流畅档上下对称、由近及远预取（回翻也能直接复用已解码封面）；
-- 3) 未入选的已挂载单元格立即释放已解码位图，保证已解码封面总量不超过 cover_cache_budget_kb。
-- 相比「只保留视口内、离开视口立刻释放」，小幅来回滚动不会触发释放再重载，翻页也有提前量。
function KbScrollGrid:_refreshCoverQueue()
    if self._closing then return end
    local prof = self._perf or DEFAULT_PERF
    local sc = self.scroll
    local off = sc._scroll_offset_y or 0
    local view_h = sc.dimen.h or self.body_h_full
    local view_top = off
    local view_bottom = off + view_h

    -- 收集所有已挂载的单元格行：与视口重叠量、封面预算成本、位于视口上方还是下方
    local rows = {}
    for row_idx, slot in pairs(self._mounted_rows) do
        if slot and slot.kind == "cells" and slot.mounted then
            local rb = self.row_bounds[row_idx]
            if rb then
                local row_h = rb.content_bottom - rb.content_top
                local overlap = math.min(rb.content_bottom, view_bottom) - math.max(rb.content_top, view_top)
                if overlap < 0 then overlap = 0 end
                local cost_kb = 0
                for idx = slot.first, slot.last do
                    local cell = self.cells[idx]
                    if cell and not cell.is_header and not cell.cover_failed
                        and cell.cover_url and cell.cover_url ~= "" then
                        cost_kb = cost_kb + ((cell.inner_cover_w or 0) * (cell.inner_cover_h or 0)) / 1024
                    end
                end
                local side = "below"
                if rb.content_bottom <= view_top
                    or (rb.content_top < view_top and rb.content_bottom <= view_bottom) then
                    side = "above"
                elseif overlap == 0 and ((rb.content_top + rb.content_bottom) / 2) < view_top then
                    side = "above"
                end
                local dist = 0
                if rb.content_top >= view_bottom then
                    dist = rb.content_top - view_bottom
                elseif rb.content_bottom <= view_top then
                    dist = view_top - rb.content_bottom
                end
                rows[#rows + 1] = {
                    row_idx = row_idx, slot = slot, overlap = overlap,
                    visible = row_h > 0 and overlap >= row_h * prof.cover_row_min_visible_ratio,
                    cost_kb = cost_kb, side = side, dist = dist,
                }
            end
        end
    end
    table.sort(rows, function(a, b)
        if a.overlap ~= b.overlap then return a.overlap > b.overlap end
        return a.row_idx < b.row_idx
    end)

    local selected = {}
    local used_kb = 0
    local function try_select(r)
        if used_kb + r.cost_kb <= prof.cover_cache_budget_kb then
            selected[r.row_idx] = true
            used_kb = used_kb + r.cost_kb
            return true
        end
        return false
    end
    local ordered = {}
    local rest = {}
    for _, r in ipairs(rows) do
        if r.visible then
            if try_select(r) then ordered[#ordered + 1] = r end
        else
            rest[#rest + 1] = r
        end
    end
    local first_side = (self._scroll_dir == "up") and "above" or "below"
    local balanced = prof.cover_preload_mode == "balanced"
    table.sort(rest, function(a, b)
        if balanced then
            if a.dist ~= b.dist then return a.dist < b.dist end
            local sa = (a.side == first_side) and 0 or 1
            local sb = (b.side == first_side) and 0 or 1
            if sa ~= sb then return sa < sb end
        else
            local sa = (a.side == first_side) and 0 or 1
            local sb = (b.side == first_side) and 0 or 1
            if sa ~= sb then return sa < sb end
            if a.dist ~= b.dist then return a.dist < b.dist end
        end
        return a.row_idx < b.row_idx
    end)
    for _, r in ipairs(rest) do
        if try_select(r) then ordered[#ordered + 1] = r end
    end

    -- 标记每个已挂载单元格是否在保留集合内；未入选的立即释放已解码位图
    for _, cell in pairs(self.cell_by_entry) do
        if cell and not cell.is_header then
            local keep = cell.row_idx and selected[cell.row_idx] and true or false
            cell._cover_wanted = keep
            if not keep and cell.cover_image then
                cell:unloadCover()
            end
        end
    end

    local pending = {}
    for _, r in ipairs(ordered) do
        local slot = r.slot
        for idx = slot.first, slot.last do
            local cell = self.cells[idx]
            if cell then
                -- 进入视口的行：本地状态此前只标记为陈旧，这里补刷一次
                if r.overlap > 0 and cell._local_stale then
                    self:_refreshCellLocalStatus(cell)
                end
                if cell._cover_wanted and not cell.cover_loaded
                    and cell.cover_url and cell.cover_url ~= "" then
                    pending[#pending + 1] = cell
                end
            end
        end
    end
    self.pending_covers = pending
    -- 滚动期间 _coverTick 被暂停，停下后仍在下载的任务（asyncPending > 0）也要继续推进
    if #pending > 0 or kbcover.asyncPending() > 0 then
        self:_scheduleCoverTick()
    end
end

function KbScrollGrid:_scheduleCoverTick()
    if self.cover_timer or self._closing then return end
    self.cover_timer = function()
        self:_coverTick()
    end
    UIManager:scheduleIn(0.05, self.cover_timer)
end

-- 启动一个单元格的封面加载：优先走非阻塞下载器（kbcover.asyncFetch），不可用时回退同步 kbcover.get。
-- 回调在 kbcover.asyncStep() 内同步执行；关闭 / 单元格已换封面时丢弃结果（下载完成的文件仍留在缓存）。
function KbScrollGrid:_startCoverLoad(cell)
    local url = cell.cover_url
    local function finish(path)
        if self._closing or cell.cover_loaded or cell.cover_url ~= url then return end
        -- 虚拟化卸载后单元格已不在网格里：丢弃这次回调（文件已在磁盘缓存，重挂时会重新命中）
        local idx = cell.entry and cell.entry.idx
        if not idx or self.cells[idx] ~= cell then return end
        -- 预算调整后该单元格已不再保留封面（仍在网格上但被移出保留集合）：丢弃这次结果，文件已在磁盘缓存
        if cell._cover_wanted == false then return end
        if not path or not cell:setCoverFile(path) then cell:setCoverFailed() end
        -- 只更新内存中的单元格模型，不逐张触发 EPD 刷新：等这一批可见封面全部就绪后只刷新一次，
        -- 避免 50ms 一次的整屏重绘与 Kindle EPDC 异步扫描互相覆盖造成空白/错位。
        if self:_visibleCellRegion(cell) then
            self._cover_dirty = true
        end
    end
    cell._cover_pending = true
    local ok = kbcover.asyncFetch(url, function(path)
        cell._cover_pending = false
        finish(path)
    end, self)
    if not ok then
        -- 下载器不可用（非 http(s) 地址 / 缺少 socket 或 ssl）：回退同步下载
        cell._cover_pending = false
        finish(kbcover.get(url))
    end
end

function KbScrollGrid:_coverTick()
    self.cover_timer = nil
    if self._closing or self._cover_paused then return end
    local prof = self._perf or DEFAULT_PERF
    self._cover_tick_n = (self._cover_tick_n or 0) + 1
    local pending = self.pending_covers
    if pending and #pending > 0 then
        -- 本地缓存命中时每 tick 最多取 cover_tick_batch 张加快首屏呈现；未命中网络最多启动 1 张，避免并发冲击
        local batch = prof.cover_tick_batch or 6
        local cached_taken, net_taken = 0, 0
        while #pending > 0 and cached_taken < batch and net_taken < 1 do
            local cell = table.remove(pending, 1)
            local still_mounted = cell and cell.entry and cell.entry.idx and self.cells[cell.entry.idx] == cell
            if still_mounted and cell.cover_url and not cell.cover_loaded and not cell._cover_pending then
                local hit = kbcover.getCached and kbcover.getCached(cell.cover_url) ~= nil
                self:_startCoverLoad(cell)
                if hit then
                    cached_taken = cached_taken + 1
                else
                    net_taken = net_taken + 1
                end
            end
        end
    end
    -- 每 tick 无条件推进一次下载器：立即返回，封面回调在本调用内同步执行
    kbcover.asyncStep()
    local local_left = self.pending_covers and #self.pending_covers > 0
    -- 本地队列清空后立即刷屏（不再等全局 asyncPending 归零：别的页面 / 慢图不该憋住本页已就绪的封面）；
    -- 本地队列还有待加载项时，每 8 个 tick（约 0.4 秒）刷一次
    if self._cover_dirty and (not local_left or self._cover_tick_n % 8 == 0) then
        self._cover_dirty = false
        local menu = self.show_parent or self
        set_dirty_safe(menu, "ui")
    end
    if local_left or kbcover.asyncPending() > 0 then
        self:_scheduleCoverTick()
    end
end

function KbScrollGrid:onCellTap(cell)
    if self.item_select_cb then
        self.item_select_cb(self, cell.entry, cell)
    end
end

function KbScrollGrid:onCellHold(cell)
    if self.item_hold_cb then
        self.item_hold_cb(self, cell.entry)
    end
end

function KbScrollGrid:onLeftButtonTap()
    -- 多选模式下左上角按钮先退出多选，避免误触直接关掉当前页面丢失已选状态
    if self.selection_mode then
        self:setSelectionMode(false)
        return
    end
    if self.left_button_cb then
        self.left_button_cb(self)
    end
end

function KbScrollGrid:onClose()
    -- 根页离开守卫：× / 设备返回键先弹「离开墨栈」选择框，不直接关页；
    -- 程序内 closeAll 等走 UIManager:close，不触发这里。
    if self.leave_cb and self.leave_cb(self) then
        return true
    end
    UIManager:close(self)
    if self.close_cb then
        self.close_cb(self)
    end
    return true
end

function KbScrollGrid:onCloseWidget()
    self._closing = true
    if self.cover_timer then
        UIManager:unschedule(self.cover_timer)
        self.cover_timer = nil
    end
    if self._scroll_quiet_timer then
        UIManager:unschedule(self._scroll_quiet_timer)
        self._scroll_quiet_timer = nil
    end
    self.pending_covers = nil
    self._cover_dirty = false
    -- 关页即取消本页排队的封面任务：回调不再回来（已下载的文件仍留在缓存）
    kbcover.asyncCancel(self)
    -- 关闭时显式释放所有已解码封面（只需处理已挂载的单元格，未挂载的没有位图）
    if self.cell_by_entry then
        for _, cell in pairs(self.cell_by_entry) do
            if cell and cell.cover_image and type(cell.unloadCover) == "function" then
                cell:unloadCover()
            end
        end
    end
    if self.scroll then
        self.scroll:onCloseWidget()
    end
end

------------------------------------------------------------------------
-- 分页页码条（KbListMenu 用）：单页隐藏；多页显示 ‹ [ 2 / 5 ] ›
------------------------------------------------------------------------
local function update_page_bar(self, fs)
    local pi = self.page_info
    if not pi then return end
    for i = #pi, 1, -1 do
        pi[i] = nil
    end
    local page_num = self.page_num or 1
    local page = self.page or 1
    if page_num <= 1 then
        self.footer_height = 0
        pi:resetLayout()
        return
    end
    fs = fs or 18
    local label = TextWidget:new{
        text = string.format("%d / %d", page, page_num),
        face = Font:getFace("cfont", math.max(13, math.floor(fs * 0.82))),
        bold = true,
    }
    local label_size = label:getSize()
    local pad_v = px(4)
    local pad_h = px(10)
    local pill = FrameContainer:new{
        bordersize = 0,
        margin = 0,
        padding_top = pad_v,
        padding_bottom = pad_v,
        padding_left = pad_h,
        padding_right = pad_h,
        background = Blitbuffer.COLOR_GRAY_E,
        radius = 999,
        CenterContainer:new{
            dimen = Geom:new{ x = 0, y = 0, w = label_size.w, h = label_size.h },
            label,
        },
    }
    local gap_w = px(8)
    self.page_info_left_chev:enableDisable(page > 1)
    self.page_info_right_chev:enableDisable(page < page_num)
    local row = HorizontalGroup:new{
        align = "center",
        self.page_info_left_chev,
        HorizontalSpan:new{ width = gap_w },
        pill,
        HorizontalSpan:new{ width = gap_w },
        self.page_info_right_chev,
    }
    local chev_h = self.page_info_left_chev:getSize().h or 0
    local row_h = math.max(pill:getSize().h, chev_h)
    local bar_h = row_h + px(8)
    self.footer_height = bar_h
    pi[1] = CenterContainer:new{
        dimen = Geom:new{ x = 0, y = 0, w = self.inner_dimen.w, h = bar_h },
        row,
    }
    pi:resetLayout()
end

------------------------------------------------------------------------
-- 列表行小封面（KbListMenu 用）：固定尺寸，懒加载后替换占位符
------------------------------------------------------------------------
local function make_row_cover(w, h, fs)
    local inner_d = Geom:new{ x = 0, y = 0, w = w - 2, h = h - 2 }
    local box
    box = FrameContainer:new{
        bordersize = 1,
        margin = 0, padding = 0,
        background = Blitbuffer.COLOR_WHITE,
        color = Blitbuffer.COLOR_GRAY_D,
        CenterContainer:new{
            dimen = inner_d,
            TextWidget:new{
                text = "…",
                face = Font:getFace("cfont", 13),
                fgcolor = Blitbuffer.COLOR_GRAY,
            },
        },
    }
    -- 释放封面后要换回创建时的占位容器（"…"），建表时先留一份引用
    local placeholder = box[1]
    box.loaded = false
    function box:setCoverFile(path)
        -- 超大封面先换成按显示上限生成的缩小副本（.s.jpg）
        local shown = path
        pcall(function() shown = kbcover.displayCopy(path, kbcover.displayCapPx()) end)
        local ok, image = pcall(function()
            return ImageWidget:new{
                file = shown,
                width = w - 2,
                height = h - 2,
                scale_factor = 0,
                file_do_cache = false,
            }
        end)
        if not ok or not image then return false end
        self[1] = CenterContainer:new{ dimen = inner_d:copy(), image }
        self._image = image
        self.loaded = true
        return true
    end
    function box:freeCover()
        if self._image then
            pcall(function() self._image:free() end)
            self._image = nil
        end
        -- 复位成占位容器：否则翻回旧页会绘制已释放的 ImageWidget
        self[1] = placeholder
        self.loaded = false
    end
    -- 小封面右上角叠加已下载 ✓ 徽标
    local stack = Stack:new{ dimen = Geom:new{ x = 0, y = 0, w = w, h = h }, items = {} }
    local badge_fs = math.max(10, math.floor((fs or 18) * 0.55))
    stack._badge = nil
    function stack:setCoverFile(path)
        local ok = box:setCoverFile(path)
        self.loaded = box.loaded
        return ok
    end
    function stack:freeCover()
        box:freeCover()
        self.loaded = box.loaded
    end
    function stack:setLocalCount(count)
        -- 始终显示云端状态徽标（0 = 云端图标，>0 = 云端+勾+可选数量）
        self._badge = build_local_badge(count or 0, badge_fs)
        local items = {
            { widget = CenterContainer:new{ dimen = Geom:new{ x = 0, y = 0, w = w, h = h }, box }, ax = "center", ay = "center" },
            { widget = self._badge, ax = "right", ay = "top", dx = px(2), dy = px(2) },
        }
        self.items = items
    end
    stack.loaded = false
    stack:setLocalCount(nil)
    return stack
end

------------------------------------------------------------------------
-- 列表型菜单（系列卷册）：底部页码条换成同款胶囊样式
------------------------------------------------------------------------
local KbListMenu = Menu:extend{
    is_enable_shortcut = false,
}

function KbListMenu:init()
    self._orig_subtitle = self.subtitle
    self.selection_mode = false
    self.sel_selected = {}
    self.sel_count = 0
    self._closing = false
    self.cover_queue = {}
    self._cover_timer = nil
    self.is_enable_shortcut = false
    -- 子页列表视图标题栏：需要右侧返回图标时自建 TitleBar（Menu 默认标题栏固定为 × 关闭）
    if self.title_bar_right_icon and not self.no_title then
        if self.subtitle == nil and (self.show_path or self.title_bar_fm_style) then
            self.subtitle = ""
        end
        self.custom_title_bar = TitleBar:new{
            width = self.width or Screen:getWidth(),
            fullscreen = "true",
            align = "center",
            with_bottom_line = self.with_bottom_line,
            bottom_line_color = self.bottom_line_color,
            bottom_line_h_padding = self.bottom_line_h_padding,
            title = self.title,
            title_face = self.title_face,
            title_multilines = self.title_multilines,
            title_shrink_font_to_fit = self.title_shrink_font_to_fit,
            subtitle = self.subtitle,
            subtitle_truncate_left = self.show_path,
            subtitle_fullwidth = self.show_path,
            title_top_padding = self.title_bar_fm_style and Screen:scaleBySize(6),
            button_padding = self.title_bar_fm_style and Screen:scaleBySize(5),
            left_icon = self.title_bar_left_icon or "appbar.menu",
            left_icon_size_ratio = self.title_bar_fm_style and 1,
            left_icon_tap_callback = function() self:onLeftButtonTap() end,
            left_icon_hold_callback = function() self:onLeftButtonHold() end,
            right_icon = self.title_bar_right_icon,
            right_icon_size_ratio = self.title_bar_fm_style and 1,
            right_icon_tap_callback = function() self:onClose() end,
            right_icon_allow_flash = false,
            show_parent = self.show_parent or self,
        }
    end
    Menu.init(self)
    -- 选择模式下点列表区域空白处退出选择模式（行 / 工具栏胶囊 / 底栏按钮会先消费点击）；
    -- 范围限定在列表区域（item_group），工具栏与底栏不在范围内
    self.ges_events = self.ges_events or {}
    self.ges_events.TapBlank = {
        GestureRange:new{ ges = "tap", range = function() return self.item_group and self.item_group.dimen or self.dimen end },
    }
    self.toolbar_enabled = (self.sort_text or self.view_text or self.filter_text) and true or false
    if self.toolbar_enabled then
        self.fs_toolbar = 15
        local tb, row_h = self:_buildListToolbar()
        self.toolbar_row_h = row_h or self.toolbar_row_h
        self.toolbar_h = tb:getSize().h or 0
        table.insert(self.content_group, 2, tb)
    end
    if self.cover_mode then
        self:_applySelectionState()
        self:updateItems(1)
    end
end

function KbListMenu:_buildListToolbar()
    local w = (self.inner_dimen and self.inner_dimen.w) or Screen:getWidth()
    local tb, row_h = build_kavita_toolbar(w, {
        fs = self.fs_toolbar or 15,
        filter_text = self.filter_text,
        filter_icon = self.filter_icon,
        filter_cb = self.filter_cb and function() self.filter_cb(self) end or nil,
        sort_text = self.sort_text,
        sort_cb = self.sort_cb and function() self.sort_cb(self) end or nil,
        view_text = self.view_text,
        view_cb = self.view_cb and function() self.view_cb(self) end or nil,
        view_mode = "list",
        select_cb = function() self:setSelectionMode(true) end,
        selection_mode = self.selection_mode,
        row_h = self.toolbar_row_h,
    })
    self.toolbar_row_h = row_h or self.toolbar_row_h
    return tb, row_h
end

function KbListMenu:_refreshToolbar()
    if not self.toolbar_enabled or not self.content_group then return end
    local tb, row_h = self:_buildListToolbar()
    self.toolbar_row_h = row_h or self.toolbar_row_h
    self.toolbar_h = tb:getSize().h or self.toolbar_h
    self.content_group[2] = tb
    self.content_group:resetLayout()
end

function KbListMenu:isSelectionMode()
    return self.selection_mode and true or false
end

-- 选择模式下点列表区域空白处退出选择模式；非选择模式不消费点击
-- 已选中条目时收紧误触：仅点在末行下方大空白区才退出选择模式
function KbListMenu:onTapBlank(arg, ges)
    if not self.selection_mode then return false end
    if (self.sel_count or 0) > 0 then
        local pos = ges and ges.pos
        if not (pos and pos.y and self.item_group and #self.item_group > 0) then
            return true
        end
        local last = self.item_group[#self.item_group]
        local d = last and last.dimen
        if not (d and d.y and d.h and pos.y > d.y + d.h + px(6)) then
            return true
        end
    end
    self:setSelectionMode(false)
    return true
end

function KbListMenu:onClose()
    if self.selection_mode then
        self:setSelectionMode(false)
        return true
    end
    return Menu.onClose(self)
end

-- 局部更新单个条目的勾选框（避免 200+ 行全量重建控件）
function KbListMenu:_updateItemCheck(item)
    if not item or not item.state or not item._check_slot then return false end
    local d = item._check_d or self._check_d or math.max(px(22), px(math.max(20, math.floor(self.font_size or 18))))
    local selected = self.sel_selected and self.sel_selected[item] and true or false
    if item._check_selected == selected then return true end
    item._check_selected = selected
    item.state[item._check_slot] = make_check_widget(selected, d)
    if item.state.resetLayout then item.state:resetLayout() end
    return true
end

function KbListMenu:_listCoverSize()
    -- 对齐网格列表模式（46×63dp）；若当前屏幕行高偏矮则按可用行高自适应缩减避免溢出
    local target_w = px(46)
    local target_h = math.floor(target_w * 1.38)
    local row_h = self.item_dimen and self.item_dimen.h
    if row_h and row_h > 0 then
        local max_h = math.max(px(30), math.floor(row_h) - px(6))
        if target_h > max_h then
            target_h = max_h
            target_w = math.max(px(22), math.floor(target_h / 1.38))
        end
    end
    return target_w, target_h
end

function KbListMenu:_applySelectionState()
    local fs = self.font_size or 18
    local d = math.max(px(22), px(math.max(20, math.floor(fs))))
    self._check_d = d
    local pad = px(7)
    local gap = px(9)
    if self.cover_mode then
        local cover_w, cover_h = self:_listCoverSize()
        local tail = px(3)
        for _, item in ipairs(self.item_table) do
            if not item._coverbox or item._cover_w ~= cover_w or item._cover_h ~= cover_h then
                if item._coverbox and item._coverbox.freeCover then item._coverbox:freeCover() end
                item._coverbox = make_row_cover(cover_w, cover_h, fs)
                item._cover_w = cover_w
                item._cover_h = cover_h
            end
            item._coverbox:setLocalCount(item.local_count or 0)
            if self.selection_mode then
                local selected = self.sel_selected and self.sel_selected[item] and true or false
                item._check_d = d
                item._check_slot = 2
                item._check_selected = selected
                item.state = HorizontalGroup:new{
                    align = "center",
                    HorizontalSpan:new{ width = pad },
                    make_check_widget(selected, d),
                    HorizontalSpan:new{ width = gap },
                    item._coverbox,
                }
                self._sel_state_w = pad + d + gap + cover_w + tail
            else
                item._check_slot = nil
                item._check_selected = nil
                item.state = HorizontalGroup:new{
                    align = "center",
                    HorizontalSpan:new{ width = pad },
                    item._coverbox,
                }
                self._sel_state_w = pad + cover_w + tail
            end
        end
    elseif self.selection_mode then
        self._sel_state_w = pad + d + gap
        for _, item in ipairs(self.item_table) do
            local selected = self.sel_selected and self.sel_selected[item] and true or false
            item._check_d = d
            item._check_slot = 2
            item._check_selected = selected
            item.state = HorizontalGroup:new{
                HorizontalSpan:new{ width = pad },
                make_check_widget(selected, d),
            }
        end
    else
        self._sel_state_w = nil
        for _, item in ipairs(self.item_table) do
            item._check_slot = nil
            item._check_selected = nil
            item.state = nil
        end
    end
    self.state_w = self._sel_state_w
end

-- 仅为当前页可见行排队加载小封面（视口懒加载：一次一 tick，不阻塞 UI）
function KbListMenu:_queueVisibleCovers()
    if not self.cover_mode or self._closing then return end
    local perpage = self.perpage or self.items_per_page_default or 14
    local start = ((self.page or 1) - 1) * perpage + 1
    local last = math.min(#self.item_table, start + perpage - 1)
    for i = start, last do
        local item = self.item_table[i]
        if item and item.cover_url and item._coverbox and not item._cover_requested
            and not item._cover_pending and not item._cover_failed and not item._coverbox.loaded then
            item._cover_requested = true
            self.cover_queue[#self.cover_queue + 1] = item
        end
    end
    -- 翻页 / 刷新后仍在下载的任务（asyncPending > 0）也要继续推进
    if #self.cover_queue > 0 or kbcover.asyncPending() > 0 then
        self:_scheduleCoverTick()
    end
end

function KbListMenu:_scheduleCoverTick()
    if self._cover_timer or self._closing then return end
    if (not self.cover_queue or #self.cover_queue == 0) and kbcover.asyncPending() == 0 then return end
    self._cover_timer = function() self:_coverTick() end
    UIManager:scheduleIn(0.05, self._cover_timer)
end

-- 条目是否在当前页（回调结束时判断要不要重新排队）
local function item_on_page(self, item)
    if not self.item_table then return false end
    local perpage = self.perpage or self.items_per_page_default or 14
    local first = ((self.page or 1) - 1) * perpage + 1
    local last = math.min(#self.item_table, first + perpage - 1)
    for i = first, last do
        if self.item_table[i] == item then return true end
    end
    return false
end

function KbListMenu:_coverTick()
    self._cover_timer = nil
    if self._closing then return end
    self._cover_tick_n = (self._cover_tick_n or 0) + 1
    local queue = self.cover_queue or {}
    local cached_taken, net_taken = 0, 0
    while #queue > 0 and cached_taken < 6 and net_taken < 1 do
        local item = table.remove(queue, 1)
        if item and item._coverbox and item.cover_url and not item._cover_pending
            and not item._cover_failed and not item._coverbox.loaded then
            local url = item.cover_url
            local hit = kbcover.getCached and kbcover.getCached(url) ~= nil
            local function finish(path)
                -- 回调结束（成功 / 失败 / 因翻页丢弃）先复位在途标记
                item._cover_pending = false
                if path == nil then item._cover_failed = true end
                -- 关闭 / 条目已换封面 / 已翻到别的页（updateItems 已释放封面并复位 _cover_requested）：丢弃结果
                if not self._closing and item.cover_url == url and item._cover_requested
                    and path and item._coverbox and item._coverbox.setCoverFile then
                    if item._coverbox:setCoverFile(path) then
                        self._cover_dirty = true
                    else
                        -- 封面已下载但无法解码：不再重试同一张图
                        item._cover_failed = true
                    end
                end
                -- 翻走时在途、翻回来：重新排队（已失败的条目由 _queueVisibleCovers 跳过，不再无限重试）
                if not self._closing and not item._cover_failed and item.cover_url
                    and item._coverbox and not item._coverbox.loaded and item_on_page(self, item) then
                    self:_queueVisibleCovers()
                end
            end
            item._cover_pending = true
            local ok = kbcover.asyncFetch(url, function(path)
                finish(path)
            end, self)
            if not ok then
                -- 下载器不可用：回退同步下载
                finish(kbcover.get(url))
            end
            if hit then
                cached_taken = cached_taken + 1
            else
                net_taken = net_taken + 1
            end
        end
    end
    -- 每 tick 推进一次下载器：立即返回，封面回调在本调用内同步执行
    kbcover.asyncStep()
    local local_left = self.cover_queue and #self.cover_queue > 0
    -- 本地队列清空后立即刷屏（不再等全局 asyncPending 归零）；本地队列非空时每 8 个 tick（约 0.4 秒）刷一次
    if self._cover_dirty and (not local_left or self._cover_tick_n % 8 == 0) then
        self._cover_dirty = false
        set_dirty_safe(self, "ui")
    end
    if local_left or kbcover.asyncPending() > 0 then
        self:_scheduleCoverTick()
    end
end

function KbListMenu:_updateTitleSubtitle()
    local tb = self.title_bar
    if not tb or not tb.subtitle_widget then return end
    local text
    if self.selection_mode then
        text = T(_("已选 %1 项"), self.sel_count or 0)
        if (self.page_num or 1) > 1 then
            text = T(_("已选 %1 项 · 第 %2 / %3 页"), self.sel_count or 0, self.page or 1, self.page_num)
        end
    else
        text = self._orig_subtitle
    end
    if text then
        tb:setSubTitle(text)
    end
end

function KbListMenu:_updateSelBar()
    local pi = self.page_info
    if not pi then return end
    for i = #pi, 1, -1 do
        pi[i] = nil
    end
    local fs = self.fs_btn or 15
    local width = self.inner_dimen and self.inner_dimen.w or self.dimen.w
    local total = #self.item_table
    local local_selected = 0
    local download_candidates = 0
    for item, selected in pairs(self.sel_selected or {}) do
        if selected then
            if (item.local_count or 0) > 0 then
                local_selected = local_selected + 1
            end
            local candidate = (item.local_count or 0) <= 0
            if self.sel_download_candidate_cb then
                local okc, res = pcall(self.sel_download_candidate_cb, item)
                candidate = okc and res ~= false
            end
            if candidate then
                download_candidates = download_candidates + 1
            end
        end
    end
    local holder, bar_h = build_selection_bar(width, fs, self.sel_count or 0, total, {
        on_toggle_all = function() self:selectAllToggle() end,
        on_download = function()
            if self.sel_download_cb then self.sel_download_cb(self) end
        end,
        on_delete = function()
            if self.sel_delete_cb then self.sel_delete_cb(self) end
        end,
        on_done = function() self:setSelectionMode(false) end,
    }, local_selected, nil, download_candidates)
    self.footer_height = bar_h
    pi[1] = holder
    pi:resetLayout()
end

-- 刷新行内容（已下载标记等）并重绘当前页
function KbListMenu:refreshRows()
    -- 刷新后允许重试：清掉失败标记与已请求标记（在途任务仍由回调复位 _cover_pending）
    for _, item in ipairs(self.item_table or {}) do
        item._cover_failed = nil
        item._cover_requested = nil
    end
    self:_applySelectionState()
    self:updateItems(1)
end

function KbListMenu:setSelectionMode(on, initial_item)
    on = on and true or false
    if (self.selection_mode and true or false) == on then return end
    self.selection_mode = on
    self.sel_selected = {}
    self.sel_count = 0
    if on and initial_item then
        self.sel_selected[initial_item] = true
        self.sel_count = 1
    end
    self:_applySelectionState()
    self:_updateTitleSubtitle()
    self:_refreshToolbar()
    self:updateItems(1)
end

function KbListMenu:toggleSelectItem(item)
    if not item then return end
    if self.sel_selected[item] then
        self.sel_selected[item] = nil
        self.sel_count = self.sel_count - 1
    else
        self.sel_selected[item] = true
        self.sel_count = self.sel_count + 1
    end
    -- 局部更新该行勾选框，避免 200+ 行全量重建控件
    if not self:_updateItemCheck(item) then
        self:_applySelectionState()
        self:_updateTitleSubtitle()
        self:updateItems(1)
        return
    end
    self:_updateTitleSubtitle()
    self:_updateSelBar()
    set_dirty_safe(self, "ui")
end

function KbListMenu:selectAllToggle()
    local total = #self.item_table
    if (self.sel_count or 0) >= total and total > 0 then
        self.sel_selected = {}
        self.sel_count = 0
    else
        self.sel_selected = {}
        for _, item in ipairs(self.item_table) do
            self.sel_selected[item] = true
        end
        self.sel_count = total
    end
    local all_ok = true
    for _, item in ipairs(self.item_table) do
        if not self:_updateItemCheck(item) then
            all_ok = false
            break
        end
    end
    if not all_ok then
        self:_applySelectionState()
        self:_updateTitleSubtitle()
        self:updateItems(1)
        return
    end
    self:_updateTitleSubtitle()
    self:_updateSelBar()
    set_dirty_safe(self, "ui")
end

function KbListMenu:onMenuSelect(item)
    if self.selection_mode then
        self:toggleSelectItem(item)
        return true
    end
    return Menu.onMenuSelect(self, item)
end

function KbListMenu:_recalculateDimen(no_recalculate_dimen)
    local perpage = self.items_per_page or G_reader_settings:readSetting("items_per_page") or self.items_per_page_default
    local font_size = self.items_font_size or G_reader_settings:readSetting("items_font_size") or Menu.getItemFontSize(perpage)
    if self.perpage ~= perpage or self.font_size ~= font_size then
        self.perpage = perpage
        self.font_size = font_size
        no_recalculate_dimen = false
    end
    if no_recalculate_dimen then return end

    local top_height = 0
    if self.title_bar and not self.no_title then
        top_height = self.title_bar:getHeight()
    end
    top_height = top_height + (self.toolbar_h or 0)
    self.page_num = self:getPageNumber(#self.item_table)
    if self.page > self.page_num then
        self.page = self.page_num
    end
    self:_updatePageBar()
    local bottom_height = self.footer_height or 0
    self.available_height = self.inner_dimen.h - top_height - bottom_height
    self.item_dimen = Geom:new{
        x = 0, y = 0,
        w = self.inner_dimen.w,
        h = math.floor(self.available_height / perpage),
    }
    if self.items_max_lines then
        self:setupItemHeights()
    end
end

function KbListMenu:_updatePageBar()
    if self.selection_mode then
        self:_updateSelBar()
    else
        update_page_bar(self, self.font_size or 18)
    end
end

function KbListMenu:updateItems(select_number, no_recalculate_dimen)
    Menu.updateItems(self, select_number, no_recalculate_dimen)
    self:_updatePageBar()
    -- 不在当前页的行释放已解码小封面；回到该页时由 _queueVisibleCovers 重新排队
    if self.item_table then
        local perpage = self.perpage or self.items_per_page_default or 14
        local first = ((self.page or 1) - 1) * perpage + 1
        local last = first + perpage - 1
        for i, item in ipairs(self.item_table) do
            if (i < first or i > last) and item and item._coverbox and item._coverbox.freeCover then
                item._coverbox:freeCover()
                item._cover_requested = false
            end
        end
    end
    -- 多选模式下底部页码条被操作栏替换，把页码写进标题副标题，翻页后也能看到当前位置
    if self.selection_mode then
        self:_updateTitleSubtitle()
    end
    self:_queueVisibleCovers()
end

function KbListMenu:onCloseWidget()
    self._closing = true
    if self._cover_timer then
        UIManager:unschedule(self._cover_timer)
        self._cover_timer = nil
    end
    self.cover_queue = {}
    kbcover.asyncCancel(self)
    -- 关闭时释放所有行的小封面
    if self.item_table then
        for _, item in ipairs(self.item_table) do
            if item and item._coverbox and item._coverbox.freeCover then
                item._coverbox:freeCover()
            end
        end
    end
    if Menu.onCloseWidget then Menu.onCloseWidget(self) end
end

KbScrollGrid.KbListMenu = KbListMenu

return KbScrollGrid
