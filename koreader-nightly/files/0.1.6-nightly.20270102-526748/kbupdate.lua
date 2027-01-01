--[[--
插件检查更新 / 自更新（仅替换 kavitabooks.koplugin 自身文件，不碰 KOReader 内核与用户数据）

更新源：静态 HTTPS 托管目录
  <base>/latest.json       版本与文件清单（含每个文件 size / sha256）
  <base>/files/<path>      清单中的插件文件

流程：获取清单 → 版本比较 → 逐文件下载到 .update/stage 并校验 SHA-256 →
全部通过后原子替换插件文件（失败回滚）→ 清理临时目录 → 提示重启 KOReader。
不发送 API Key / Cookie；仅允许 HTTPS（127.0.0.1/localhost 仅用于本机测试）。
--]]--

local DataStorage = require("datastorage")
local JSON = require("json")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local socketutil = require("socketutil")
local url = require("socket.url")
local util = require("util")
local sha2 = require("ffi/sha2")
local i18n = require("kbi18n")
local _ = i18n._

local KBClient = require("kbclient")
local KBCookieJar = require("kbcookie")
local kbdownload = require("kbdownload")
local kbsettings = require("kbsettings")

local kbupdate = {}

kbupdate.DEFAULT_MANIFEST_URL = "https://imyounge.github.io/inkstack-koreader-releases/koreader/latest.json"

-- 更新通道（Nightly 尝鲜）：
-- 稳定清单 <base>/koreader/latest.json；Nightly 清单 <base>/koreader-nightly/latest.json（与稳定目录互不覆盖）。
-- 内部仓库留空（不提供 Nightly，设置页不显示通道开关，请求 nightly 一律回退稳定清单）；
-- 公开分发仓（inkstack-koreader-releases）快照填其 Pages 的 koreader-nightly/latest.json。
kbupdate.CHANNEL_STABLE = "stable"
kbupdate.CHANNEL_NIGHTLY = "nightly"
kbupdate.NIGHTLY_MANIFEST_URL = "https://imyounge.github.io/inkstack-koreader-releases/koreader-nightly/latest.json"

local MAX_MANIFEST_BYTES = 512 * 1024
local MAX_FILES = 100
local MAX_SINGLE_FILE_BYTES = 2 * 1024 * 1024
local MAX_TOTAL_BYTES = 8 * 1024 * 1024
local UPDATE_DIR_NAME = ".update"

local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_loopback(host)
    return host == "localhost" or host == "127.0.0.1" or host == "::1" or host == "[::1]"
end

local function is_allowed_url(u)
    if type(u) ~= "string" or u == "" or #u > 2048 then return false end
    local parsed = url.parse(u)
    if not parsed or not parsed.scheme or not parsed.host then return false end
    local scheme = parsed.scheme:lower()
    if scheme == "https" then return true end
    if scheme == "http" and is_loopback(parsed.host) then return true end
    return false
end

function kbupdate.isAllowedUrl(u)
    return is_allowed_url(u)
end

-- 清单文件路径白名单：根目录 lua 或 icons/*.svg，禁止 .. / 绝对路径 / 隐藏文件
local function valid_plugin_file_path(p)
    if type(p) ~= "string" or p == "" or #p > 120 then return false end
    if p:match("^[%w_%-]+%.lua$") then return true end
    if p:match("^icons/[%w_%-]+%.svg$") then return true end
    return false
end

function kbupdate.isValidPluginFilePath(p)
    return valid_plugin_file_path(p)
end

local function parse_version(v)
    if type(v) ~= "string" then return nil end
    local a, b, c = v:match("^(%d+)%.(%d+)%.(%d+)$")
    if not a then return nil end
    return tonumber(a), tonumber(b), tonumber(c)
end

-- version_code 合法值：正整数（≥1）。非法（非数字、非整数、0、负数、布尔/字符串等）
-- 一律视为「缺失」，比较时回退三段版本号比较，不会误判为更新或降级。
local function valid_version_code(code)
    return type(code) == "number" and code == math.floor(code) and code >= 1
end

-- 双方都带合法 version_code 时优先按整数数值比较；任一方缺失/非法则回退
-- 原 major.minor.patch 三段数值比较（兼容无 version_code 的旧清单与旧调用）。
function kbupdate.isNewer(candidate, current, candidate_code, current_code)
    if valid_version_code(candidate_code) and valid_version_code(current_code) then
        return candidate_code > current_code
    end
    local a1, b1, c1 = parse_version(candidate)
    local a2, b2, c2 = parse_version(current)
    if not a1 or not a2 then return false end
    if a1 ~= a2 then return a1 > a2 end
    if b1 ~= b2 then return b1 > b2 end
    return c1 > c2
end

-- 当前插件目录（由本模块自身路径推导；KOReader 以磁盘路径加载插件）
function kbupdate.pluginDir()
    local src = debug.getinfo(1, "S").source or ""
    if src:sub(1, 1) == "@" then src = src:sub(2) end
    if src == "" or src:find("^%[") then return nil end
    local dir = util.splitFilePathName(src)
    dir = dir:gsub("/+", "/"):gsub("/$", "")
    if dir == "" or dir == "/" then return nil end
    return dir
end

function kbupdate.updateDir(plugin_dir)
    plugin_dir = plugin_dir or kbupdate.pluginDir()
    if not plugin_dir then return nil end
    return plugin_dir .. "/" .. UPDATE_DIR_NAME
end

local function remove_tree(path)
    local mode = lfs.attributes(path, "mode")
    if not mode then return true end
    if mode == "directory" then
        local ok, iter, state, ctrl = pcall(lfs.dir, path)
        if not ok then return true end
        for entry in iter, state, ctrl do
            if entry ~= "." and entry ~= ".." then
                remove_tree(path .. "/" .. entry)
            end
        end
        lfs.rmdir(path)
    else
        os.remove(path)
    end
    return true
end

kbupdate.removeTree = remove_tree

-- 清理上次中断更新留下的 .update 目录（只动插件目录下固定隐藏目录）
function kbupdate.cleanup(plugin_dir)
    local dir = kbupdate.updateDir(plugin_dir)
    if dir and lfs.attributes(dir, "mode") then
        logger.info("KavitaBooks: cleanup stale update dir", dir)
        remove_tree(dir)
    end
end

-- 是否提供 Nightly 尝鲜通道（仅公开构建的 NIGHTLY_MANIFEST_URL 非空时为真）
function kbupdate.supportsNightly()
    return type(kbupdate.NIGHTLY_MANIFEST_URL) == "string" and kbupdate.NIGHTLY_MANIFEST_URL ~= ""
end

-- 规范化通道：仅当支持 Nightly 且传入 nightly 时生效，其余一律稳回退稳定版
function kbupdate.normalizeChannel(channel)
    if channel == kbupdate.CHANNEL_NIGHTLY and kbupdate.supportsNightly() then
        return kbupdate.CHANNEL_NIGHTLY
    end
    return kbupdate.CHANNEL_STABLE
end

-- 按通道取清单 URL（nightly 不可用时回退稳定清单）
function kbupdate.manifestUrlFor(channel)
    if kbupdate.normalizeChannel(channel) == kbupdate.CHANNEL_NIGHTLY then
        return kbupdate.NIGHTLY_MANIFEST_URL
    end
    return kbupdate.DEFAULT_MANIFEST_URL
end

-- 当前应使用的清单 URL：手动覆盖 update_url 优先 > 所选通道
function kbupdate.manifestUrl()
    local configured = trim(kbsettings.getUpdateUrl())
    if configured ~= "" then return configured end
    return kbupdate.manifestUrlFor(kbsettings.getUpdateChannel())
end

-- 展示/跳过标识：优先 version_name（Nightly 形如 0.1.0-nightly.20261219），旧清单回退 version
function kbupdate.displayName(manifest)
    if type(manifest) ~= "table" then return "" end
    if type(manifest.version_name) == "string" and manifest.version_name ~= "" then
        return manifest.version_name
    end
    return manifest.version or ""
end

local function valid_files_base(base)
    if base == nil then return true end
    if type(base) ~= "string" or base == "" or #base > 120 then return false end
    if base:sub(1, 1) == "/" or base:sub(-1) == "/" or base:find("//", 1, true) then return false end
    for seg in base:gmatch("[^/]+") do
        if seg == "." or seg == ".." or not seg:match("^[%w_%.%-]+$") then return false end
    end
    return true
end

local function file_url(manifest_url, path, files_base)
    local base = manifest_url:match("^(.*/)") or ""
    return base .. (files_base ~= nil and files_base or "files") .. "/" .. path
end

function kbupdate.fileUrl(manifest_url, path, files_base)
    return file_url(manifest_url, path, files_base)
end

local function fetch_text(target_url)
    if not is_allowed_url(target_url) then
        return nil, _("更新地址必须使用 HTTPS")
    end
    local chunks = {}
    local total = 0
    local too_large = false
    local sink = function(chunk)
        if not chunk then return 1 end
        total = total + #chunk
        if total > MAX_MANIFEST_BYTES then
            too_large = true
            return nil, "too large"
        end
        chunks[#chunks + 1] = chunk
        return 1
    end
    local client = KBClient:new{ cookie_jar = KBCookieJar:new() }
    local block_timeout, total_timeout = socketutil:set_timeout(8, 20)
    local ok, code, headers, status = pcall(client.request, client, {
        url = target_url,
        method = "GET",
        headers = {
            ["Accept"] = "application/json",
            ["Accept-Encoding"] = "identity",
        },
        sink = sink,
    })
    socketutil:reset_timeout()
    if not ok then
        logger.warn("KavitaBooks: update manifest request error", tostring(code))
        return nil, _("网络请求失败")
    end
    if too_large then
        return nil, _("更新清单过大")
    end
    if code ~= 200 then
        local msg
        if type(code) == "number" then
            msg = "HTTP " .. tostring(code) .. (status and (" " .. tostring(status)) or "")
        else
            msg = KBClient.describe_error(code, block_timeout, total_timeout)
                or tostring(status or code)
        end
        logger.info("KavitaBooks: update manifest HTTP error", code)
        return nil, msg
    end
    return table.concat(chunks)
end

local function validate_manifest(data)
    if type(data) ~= "table" then return nil, _("更新清单格式错误") end
    if data.schema ~= 1 then return nil, _("不支持的更新清单格式") end
    if type(data.version) ~= "string" or not parse_version(data.version) then
        return nil, _("更新清单版本号无效")
    end
    if data.notes ~= nil and type(data.notes) ~= "string" then
        return nil, _("更新清单说明无效")
    end
    if data.published_at ~= nil and type(data.published_at) ~= "string" then
        return nil, _("更新清单日期无效")
    end
    -- 可选整数字段 version_code：缺失时兼容旧清单、不报错；一旦存在必须是正整数
    -- （≥1 的整数；0、负数、小数、字符串、布尔等非法值直接拒绝本清单）。
    local version_code
    if data.version_code ~= nil then
        if not valid_version_code(data.version_code) then
            return nil, _("更新清单版本代码无效")
        end
        version_code = data.version_code
    end
    -- 可选展示名 version_name（Nightly：如 0.1.0-nightly.20261219）；缺失时展示/跳过回退 version
    local version_name
    if data.version_name ~= nil then
        if type(data.version_name) ~= "string" then
            return nil, _("更新清单版本名称无效")
        end
        version_name = trim(data.version_name)
        if version_name == "" or #version_name > 80 or version_name:find("[%c%s]") then
            return nil, _("更新清单版本名称无效")
        end
    end
    -- 可选信息字段 channel（"stable" / "nightly"）：仅用于诊断/测试，不参与比较；类型不符直接拒绝
    local channel
    if data.channel ~= nil then
        if type(data.channel) ~= "string" then
            return nil, _("更新清单通道无效")
        end
        channel = data.channel
    end
    if not valid_files_base(data.files_base) then
        return nil, _("更新清单文件目录无效")
    end
    if type(data.files) ~= "table" or #data.files == 0 then
        return nil, _("更新清单缺少文件列表")
    end
    if #data.files > MAX_FILES then
        return nil, _("更新清单文件数量过多")
    end
    local seen = {}
    local files = {}
    local total_size = 0
    for _i, f in ipairs(data.files) do
        if type(f) ~= "table" or not valid_plugin_file_path(f.path) then
            return nil, _("更新清单包含非法文件路径")
        end
        if seen[f.path] then
            return nil, _("更新清单包含重复文件")
        end
        seen[f.path] = true
        if type(f.size) ~= "number" or f.size < 0 or f.size > MAX_SINGLE_FILE_BYTES
            or f.size ~= math.floor(f.size) then
            return nil, _("更新清单文件大小无效")
        end
        if type(f.sha256) ~= "string" or #f.sha256 ~= 64 or not f.sha256:match("^[0-9a-f]+$") then
            return nil, _("更新清单文件校验值无效")
        end
        total_size = total_size + f.size
        if total_size > MAX_TOTAL_BYTES then
            return nil, _("更新包过大")
        end
        files[#files + 1] = {
            path = f.path,
            size = f.size,
            sha256 = f.sha256,
        }
    end
    if not seen["main.lua"] then
        return nil, _("更新清单缺少主程序")
    end
    local notes = data.notes or ""
    local note_chars = util.splitToChars(notes)
    if #note_chars > 2000 then
        notes = table.concat(note_chars, "", 1, 2000)
    end
    return {
        schema = 1,
        version = data.version,
        version_code = version_code,
        version_name = version_name,
        channel = channel,
        notes = notes,
        published_at = data.published_at or "",
        files_base = data.files_base or "files",
        files = files,
        total_size = total_size,
    }
end

function kbupdate.validateManifest(data)
    return validate_manifest(data)
end

function kbupdate.sha256File(path)
    local f = io.open(path, "rb")
    if not f then return nil, _("无法读取文件") end
    local data = f:read("*a")
    f:close()
    if type(data) ~= "string" then return nil, _("无法读取文件") end
    local ok, digest = pcall(sha2.sha256, data)
    if not ok or type(digest) ~= "string" then return nil, _("校验计算失败") end
    return digest
end

-- 获取并校验清单；返回 check result 或 nil, err。
-- 第 3 参 current_version_code 可选：旧的两参调用（含 devAuto updatefetch）继续可用，
-- 此时按三段版本号比较；传入当前客户端 version_code 后，双方都有数值则按数值比较。
function kbupdate.check(current_version, manifest_url_override, current_version_code)
    local target = trim(manifest_url_override) ~= "" and trim(manifest_url_override) or kbupdate.manifestUrl()
    if not is_allowed_url(target) then
        return nil, _("更新地址必须使用 HTTPS")
    end
    local text, err = fetch_text(target)
    if not text then return nil, err end
    local ok, decoded = pcall(JSON.decode, text)
    if not ok or type(decoded) ~= "table" then
        return nil, _("更新清单解析失败")
    end
    local manifest, verr = validate_manifest(decoded)
    if not manifest then return nil, verr end
    return {
        manifest = manifest,
        manifest_url = target,
        current = current_version or "",
        newer = kbupdate.isNewer(manifest.version, current_version or "", manifest.version_code, current_version_code),
    }
end

local function ensure_parent(file_path)
    local dir = util.splitFilePathName(file_path)
    if dir ~= "" then
        local ok, err = util.makePath(dir)
        if not ok then return nil, err or "mkdir failed" end
    end
    return true
end

local function apply_staged(plugin_dir, work_dir, files)
    local stage_dir = work_dir .. "/stage"
    local backup_dir = work_dir .. "/backup"
    util.makePath(backup_dir)
    local applied = {}
    local function rollback()
        for i = #applied, 1, -1 do
            local item = applied[i]
            os.remove(item.dest)
            if item.had_old and lfs.attributes(item.backup, "mode") then
                ensure_parent(item.dest)
                os.rename(item.backup, item.dest)
            end
        end
    end

    for _i, f in ipairs(files) do
        local staged = stage_dir .. "/" .. f.path
        local dest = plugin_dir .. "/" .. f.path
        local backup = backup_dir .. "/" .. f.path
        local okp, perr = ensure_parent(dest)
        if not okp then
            rollback()
            return nil, perr or "mkdir failed"
        end
        local had_old = lfs.attributes(dest, "mode") ~= nil
        if had_old then
            if lfs.attributes(backup, "mode") then os.remove(backup) end
            local okb, berr = ensure_parent(backup)
            if not okb then
                rollback()
                return nil, berr or "backup mkdir failed"
            end
            local rok, rerr = os.rename(dest, backup)
            if not rok then
                rollback()
                return nil, rerr or "backup failed"
            end
        end
        local mok, merr = os.rename(staged, dest)
        if not mok then
            -- 当前文件尚未替换成功：先恢复当前文件再回滚已替换项
            if had_old then os.rename(backup, dest) end
            rollback()
            return nil, merr or "replace failed"
        end
        applied[#applied + 1] = { dest = dest, backup = backup, had_old = had_old }
    end
    -- 预先把自定义顶栏图标同步到数据目录：IconWidget 启动时只扫描已有的 icons/ 目录，
    -- 更新后首次重启前就位可避免顶栏短暂显示「图标缺失」。
    pcall(function()
        local src = plugin_dir .. "/icons/kavita_bookshelf.svg"
        local f = io.open(src, "rb")
        if not f then return end
        local content = f:read("*a")
        f:close()
        if not content or #content == 0 then return end
        local icons_dir = DataStorage:getDataDir() .. "/icons"
        if lfs.attributes(icons_dir, "mode") ~= "directory" then lfs.mkdir(icons_dir) end
        local dst_path = icons_dir .. "/kavita_bookshelf.svg"
        local tmp_path = dst_path .. ".tmp"
        local dst = io.open(tmp_path, "wb")
        if dst then
            local wok = dst:write(content)
            dst:close()
            if wok then
                local renamed = os.rename(tmp_path, dst_path)
                if not renamed then
                    os.remove(dst_path)
                    renamed = os.rename(tmp_path, dst_path)
                end
                if not renamed then util.removeFile(tmp_path) end
            else
                util.removeFile(tmp_path)
            end
        end
    end)
    return true
end

-- 下载并安装更新。opts.on_progress(written, total) 返回 false 取消。
-- 返回 true 或 nil, err（取消为 "cancelled"）；失败/取消都会清理 .update。
function kbupdate.install(manifest, manifest_url, opts)
    opts = opts or {}
    if type(manifest) ~= "table" or type(manifest.files) ~= "table" then
        return nil, _("更新清单无效")
    end
    -- 防御性再校验：即使调用方传入未经 check() 处理的清单，也拒绝非法路径/大小/哈希
    local clean, verr = validate_manifest(manifest)
    if not clean then
        return nil, verr or _("更新清单无效")
    end
    manifest = clean
    if not is_allowed_url(manifest_url) then
        return nil, _("更新地址必须使用 HTTPS")
    end
    local plugin_dir = kbupdate.pluginDir()
    if not plugin_dir then
        return nil, _("无法定位插件目录")
    end
    local work_dir = kbupdate.updateDir(plugin_dir)
    remove_tree(work_dir)
    local stage_dir = work_dir .. "/stage"
    local ok, err = util.makePath(stage_dir)
    if not ok then
        remove_tree(work_dir)
        return nil, _("无法写入插件目录") .. (err and ("：" .. tostring(err)) or "")
    end

    local total = 0
    for _i, f in ipairs(manifest.files) do total = total + (f.size or 0) end
    local completed = 0
    local cancelled = false
    local function report(written)
        if cancelled then return false end
        if opts.on_progress then
            local w = completed + math.max(0, written or 0)
            if w > total then w = total end
            local pok, res = pcall(opts.on_progress, w, total)
            if not pok then
                logger.warn("KavitaBooks: update progress callback error", res)
            elseif res == false then
                cancelled = true
            end
        end
        return not cancelled
    end

    for _i, f in ipairs(manifest.files) do
        if cancelled then break end
        local staged = stage_dir .. "/" .. f.path
        local parent = util.splitFilePathName(staged)
        local mok = util.makePath(parent)
        if not mok then
            remove_tree(work_dir)
            return nil, _("无法创建更新临时目录")
        end
        local remote_url = file_url(manifest_url, f.path, manifest.files_base)
        if not is_allowed_url(remote_url) then
            remove_tree(work_dir)
            return nil, _("更新文件地址无效")
        end
        local file_written = 0
        local oversize = false
        local cb = function(written)
            file_written = written or 0
            if file_written > f.size then
                oversize = true
                return false
            end
            return report(file_written)
        end
        local poll_cb
        if opts.on_poll then
            poll_cb = function()
                if cancelled or oversize then return false end
                local pok, res = pcall(opts.on_poll)
                if not pok then
                    logger.warn("KavitaBooks: update poll callback error", res)
                elseif res == false then
                    cancelled = true
                    return false
                end
            end
        end
        local dok, derr = kbdownload.to_file(remote_url, staged, parent, cb, poll_cb)
        if not dok then
            remove_tree(work_dir)
            if oversize then
                return nil, _("更新文件大小超出预期：") .. f.path
            end
            if cancelled or derr == "cancelled" then cancelled = true end
            if cancelled then return nil, "cancelled" end
            return nil, derr or _("下载更新文件失败")
        end
        local attrs = lfs.attributes(staged)
        local actual_size = attrs and attrs.size or -1
        if actual_size ~= f.size then
            remove_tree(work_dir)
            return nil, _("更新文件大小校验失败：") .. f.path
        end
        local digest, herr = kbupdate.sha256File(staged)
        if not digest then
            remove_tree(work_dir)
            return nil, herr or _("无法校验更新文件")
        end
        if digest ~= f.sha256 then
            remove_tree(work_dir)
            return nil, _("更新文件校验失败：") .. f.path
        end
        completed = completed + f.size
        if not report(0) then
            remove_tree(work_dir)
            return nil, "cancelled"
        end
    end

    if cancelled then
        remove_tree(work_dir)
        return nil, "cancelled"
    end

    local aok, aerr = apply_staged(plugin_dir, work_dir, manifest.files)
    if not aok then
        remove_tree(work_dir)
        return nil, aerr or _("写入更新失败")
    end
    remove_tree(work_dir)
    logger.info("KavitaBooks: plugin updated to", manifest.version)
    return true
end

return kbupdate