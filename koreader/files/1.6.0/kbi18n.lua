--[[--
插件界面本地化（中英双语，跟随系统语言）。

实现说明（调研结论见 handoff-koreader.md 本轮小节）：
- KOReader 核心 `gettext` 是全局单例，只从核心 `l10n/<lang>/koreader.mo` 加载译文，
  核心加载器没有插件独立 textdomain / MO 目录的接入路径；bundled 插件也均不自带 locale。
- 因此本插件在模块内隔离实现一个轻量解析器，不改写共享 gettext 单例的状态：
  - 中文系统（语言码以 zh 开头）直接返回源码文案（现状中文质量保持不变）；
  - 英文及其它非中文系统查 `locale/en_US.lua` 英文资源表，未命中回退源码文案。
- 源码 msgid 沿用当前中文原文（避免中文文案在改写中失真）；英文表以中文原文为键。
--]]

local i18n = {}

local EN = require("locale.en_US")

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
    return nil
end

local function currentLang()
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

--- 取译文：中文系统返回原文；非中文系统查英文表，未命中回退原文。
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
