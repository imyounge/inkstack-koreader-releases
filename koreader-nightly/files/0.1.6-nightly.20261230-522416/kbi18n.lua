--[[--
插件界面本地化（中英双语，默认跟随 KOReader 界面语言，可在插件设置中手动指定）。

语言判定优先级：
1. 插件设置 `ui_language`（settings/kavitabooks.lua）：`zh` = 简体中文，`en` = English；
   `auto`（默认）= 跟随 KOReader。
2. KOReader 设置里的显式 `language` 项（设置 → 语言，如 "zh_CN"）。
3. KOReader 实际界面语言 `gettext.current_lang`：Android 上 KOReader 本体未把系统语言写进
   language 设置时直接跟随系统语言（来自 AConfiguration），这里同样能读到；桌面端反映 env。
4. 进程环境变量 LANGUAGE / LC_ALL / LC_MESSAGES / LANG，最后回退 "C"（英文）。

实现说明（调研结论见 handoff-koreader.md 本轮小节）：
- KOReader 核心 `gettext` 是全局单例，只从核心 `l10n/<lang>/koreader.mo` 加载译文，
  核心加载器没有插件独立 textdomain / MO 目录的接入路径；bundled 插件也均不自带 locale。
- 因此本插件在模块内隔离实现一个轻量解析器，不改写共享 gettext 单例的状态：
  - 中文（语言码以 zh 开头）直接返回源码文案（现状中文质量保持不变）；
  - 英文及其它非中文查 `kblocale.lua` 英文资源表，未命中回退源码文案。
- 源码 msgid 沿用当前中文原文（避免中文文案在改写中失真）；英文表以中文原文为键。
- 语言在模块加载时确定；在插件设置里切换后需重启 KOReader 生效（与 KOReader 本体切换语言一致）。
--]]

local i18n = {}

local EN = require("kblocale")

-- 读取插件自己的界面语言设置（settings/kavitabooks.lua 的 ui_language）。
-- 直接读设置文件而不是 require("kbsettings")：kbsettings 依赖本模块，反向 require 会循环依赖。
local function readPluginLang()
    local ok, v = pcall(function()
        local LuaSettings = require("luasettings")
        local DataStorage = require("datastorage")
        local s = LuaSettings:open(DataStorage:getSettingsDir() .. "/kavitabooks.lua")
        return s:readSetting("ui_language")
    end)
    if ok and (v == "zh" or v == "en") then
        return v
    end
    return nil
end

local function readKoreaderLang()
    -- G_reader_settings 由 KOReader 主程序在插件加载前注入；独立测试环境可能不存在。
    local ok, lang = pcall(function()
        if type(G_reader_settings) == "table" and G_reader_settings.readSetting then
            return G_reader_settings:readSetting("language")
        end
    end)
    if ok and type(lang) == "string" and lang ~= "" then
        return lang
    end
    -- KOReader 实际生效的界面语言（含 Android 系统语言跟随；老版本无此字段时为 nil）
    local ok2, cur = pcall(function()
        local gettext = require("gettext")
        return type(gettext) == "table" and gettext.current_lang or nil
    end)
    if ok2 and type(cur) == "string" and cur ~= "" then
        return cur
    end
    return nil
end

local function currentLang()
    local forced = readPluginLang()
    if forced then
        return forced
    end
    return readKoreaderLang()
        or os.getenv("LANGUAGE")
        or os.getenv("LC_ALL")
        or os.getenv("LC_MESSAGES")
        or os.getenv("LANG")
        or "C"
end

local function isZh(lang)
    return (lang or ""):lower():match("^zh") ~= nil
end

i18n.zh = isZh(currentLang())

--- 取译文：中文界面返回原文；非中文界面查英文表，未命中回退原文。
function i18n._(s)
    if type(s) ~= "string" then
        return s
    end
    if i18n.zh then
        return s
    end
    return EN[s] or s
end

--- 模板填充，沿用 KOReader `ffi/util` 的 `template`（占位符 %1/%2 …）。
i18n.T = require("ffi/util").template

return i18n