local http = require("socket.http")
local _ = require("kbi18n")._
local socket = require("socket")
local socketutil = require("socketutil")
local url = require("socket.url")

local KBClient = {}
KBClient.__index = KBClient

local redirect_codes = {
    [301] = true,
    [302] = true,
    [303] = true,
    [307] = true,
    [308] = true,
}

local default_ports = {
    http = 80,
    https = 443,
}

local function isIdempotentRequest(method)
    return method == nil or method == "GET" or method == "HEAD"
end

local function schemeOf(parsed)
    return parsed and parsed.scheme and parsed.scheme:lower() or ""
end

local function hostOf(parsed)
    return parsed and parsed.host and parsed.host:lower() or ""
end

local function portOf(parsed)
    local port = parsed and tonumber(parsed.port)
    if port then return port end
    return default_ports[schemeOf(parsed)]
end

local function isSameOrigin(left, right)
    local ls, rs = schemeOf(left), schemeOf(right)
    return ls == rs
        and hostOf(left) ~= "" and hostOf(left) == hostOf(right)
        and portOf(left) == portOf(right)
end

local function isHttpsDowngrade(from_url, to_url)
    local from = url.parse(from_url)
    local to = url.parse(to_url)
    return schemeOf(from) == "https" and schemeOf(to) == "http"
end

-- 携带 API Key 的请求只允许安全的同主机重定向：
-- 同协议同主机同端口，或同主机的 http→https 升级（默认 80→443 或显式同端口）。
local function isSafeSensitiveRedirect(from_url, to_url)
    local from = url.parse(from_url)
    local to = url.parse(to_url)
    if not from or not to then return false end
    local from_scheme, to_scheme = schemeOf(from), schemeOf(to)
    if (from_scheme ~= "http" and from_scheme ~= "https")
        or (to_scheme ~= "http" and to_scheme ~= "https") then
        return false
    end
    if from_scheme == "https" and to_scheme == "http" then return false end
    local from_host, to_host = hostOf(from), hostOf(to)
    if from_host == "" or from_host ~= to_host then return false end
    local from_port, to_port = portOf(from), portOf(to)
    if from_scheme == to_scheme then
        return from_port == to_port
    end
    if from_scheme == "http" and to_scheme == "https" then
        if from.port and to.port and tonumber(from.port) == tonumber(to.port) then
            return true
        end
        return from_port == 80 and to_port == 443
    end
    return false
end

local function hasSensitiveKey(request_url, headers)
    if headers then
        for name in pairs(headers) do
            local lname = name:lower()
            if lname == "x-api-key" or lname == "authorization" then return true end
        end
    end
    return request_url:find("/api/opds/", 1, true) ~= nil
        or request_url:find("apiKey=", 1, true) ~= nil
        or request_url:find("/api/image/", 1, true) ~= nil
end

-- 策略函数导出：异步下载器等调用方复用同一套同源 / 重定向 / 敏感请求判断（KBClient:request 逻辑不变）。
-- 入参一律用 URL 字符串，内部仍走上面的 local 实现。
function KBClient.isSameOrigin(from_url, to_url)
    if type(from_url) ~= "string" or type(to_url) ~= "string" then return false end
    return isSameOrigin(url.parse(from_url), url.parse(to_url))
end

function KBClient.isHttpsDowngrade(from_url, to_url)
    if type(from_url) ~= "string" or type(to_url) ~= "string" then return false end
    return isHttpsDowngrade(from_url, to_url)
end

function KBClient.isSafeSensitiveRedirect(from_url, to_url)
    if type(from_url) ~= "string" or type(to_url) ~= "string" then return false end
    return isSafeSensitiveRedirect(from_url, to_url)
end

function KBClient.hasSensitiveKey(request_url, headers)
    if type(request_url) ~= "string" then return false end
    return hasSensitiveKey(request_url, headers)
end

-- 重定向状态码白名单（301/302/303/307/308），与 KBClient:request 内部使用的是同一张表
KBClient.REDIRECT_CODES = redirect_codes

-- 日志脱敏：只回显 scheme://host[:port] + 路径；去掉 query / fragment / userinfo；
-- Kavita OPDS 路径段 /api/opds/<key>/ 中的 key 掩码为 <API_KEY>。
-- 任何写日志的远端地址都必须走本函数，避免 API Key 落入本地日志。
function KBClient.sanitizeUrl(raw)
    if type(raw) ~= "string" or raw == "" then return "(empty)" end
    local parsed = url.parse(raw)
    if not parsed or not parsed.scheme or not parsed.host then
        local base = raw:gsub("[?#].*$", "")
        if #base > 80 then base = base:sub(1, 80) .. "…" end
        return base
    end
    local scheme = parsed.scheme:lower()
    if scheme ~= "http" and scheme ~= "https" then return "(non-http)" end
    local host = parsed.host:lower()
    if parsed.port then
        local default = scheme == "https" and 443 or 80
        if tonumber(parsed.port) ~= default then
            host = host .. ":" .. tostring(parsed.port)
        end
    end
    local path = parsed.path or ""
    -- 掩码 Kavita OPDS 路径段中的 API Key（支持反代子路径部署）
    path = path:gsub("(/api/opds/)[^/]+", "%1<API_KEY>")
    -- 兜底：路径片段里若残留 apiKey= 形式，整段掩码
    path = path:gsub("([?&]apiKey=)[^&]*", "%1<API_KEY>")
    local out = scheme .. "://" .. host .. path
    if #out > 120 then out = out:sub(1, 120) .. "…" end
    return out
end

function KBClient:new(options)
    return setmetatable(options, self)
end

function KBClient:request(request)
    local request_url = request.url
    local original_headers = request.headers or {}
    local original_origin = url.parse(request_url)

    local sensitive = hasSensitiveKey(request_url, original_headers)
    for _ = 1, 5 do
        local request_origin = url.parse(request_url)
        local same_origin = isSameOrigin(request_origin, original_origin)
        local headers = {}
        for name, value in pairs(original_headers) do
            local lname = name:lower()
            -- Cookie 由 cookie jar 按目标域重新生成；API Key / Authorization 只发给同源请求，避免跨域重定向泄漏
            if lname ~= "cookie"
                and (same_origin or (lname ~= "x-api-key" and lname ~= "authorization")) then
                headers[name] = value
            end
        end
        local cookies = self.cookie_jar:headerFor(request_url)
        if cookies then headers.Cookie = cookies end
        local function makeRequest()
            return socket.skip(1, http.request {
                url = request_url,
                method = request.method,
                headers = headers,
                source = request.source,
                sink = request.sink,
                user = same_origin and request.username or nil,
                password = same_origin and request.password or nil,
                redirect = false,
                response_headers = function(response_code)
                    return redirect_codes[response_code]
                end,
            })
        end

        local code, response_headers, status = makeRequest()
        if code == socketutil.SSL_HANDSHAKE_CODE and isIdempotentRequest(request.method) then
            code, response_headers, status = makeRequest()
        end
        self.cookie_jar:store(request_url, response_headers)

        if not redirect_codes[code] or not response_headers or not response_headers.location then
            return code, response_headers, status
        end

        local redirected_url = url.absolute(request_url, response_headers.location)
        if isHttpsDowngrade(request_url, redirected_url) then
            return code, response_headers, status
        end
        -- 带 API Key 的请求（OPDS / 图片 / x-api-key）只允许安全的同主机重定向
        if sensitive and not isSafeSensitiveRedirect(request_url, redirected_url) then
            return code, response_headers, status
        end
        request_url = redirected_url
    end

    return nil, nil, "Too many redirects"
end

-- 兼容旧版 KOReader（如 Kindle v2026.07.1）：socketutil 没有 describe_error()。
-- 新版 KOReader 直接转调；旧版按同样的语义把 LuaSocket/LuaSec 错误码翻译成中文提示，
-- 未识别的错误码返回 nil（调用方会回退到 HTTP 状态码文案）。
function KBClient.describe_error(code, block_timeout, total_timeout)
    if type(socketutil.describe_error) == "function" then
        return socketutil.describe_error(code, block_timeout, total_timeout)
    end
    if type(code) ~= "string" then return nil end
    local msg
    if code == "timeout" then
        msg = block_timeout and (_("连接超时：") .. tostring(block_timeout) .. _(" 秒内无响应"))
            or _("连接超时：无响应")
    elseif code == "wantread" then
        msg = block_timeout and (_("安全连接超时：") .. tostring(block_timeout) .. _(" 秒内未收到数据"))
            or _("安全连接超时：未收到数据")
    elseif code == "wantwrite" then
        msg = block_timeout and (_("安全连接超时：") .. tostring(block_timeout) .. _(" 秒内无法发送数据"))
            or _("安全连接超时：无法发送数据")
    elseif code == "sink timeout" then
        msg = total_timeout and (_("传输中止：耗时超过 ") .. tostring(total_timeout) .. _(" 秒"))
            or _("传输中止：耗时过长")
    elseif code == "closed" then
        msg = _("服务器已断开连接")
    end
    if msg then return msg .. " (" .. code .. ")" end
    return nil
end

return KBClient
