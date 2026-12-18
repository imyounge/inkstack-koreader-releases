--[[--
轻量 XML DOM 解析，供通用 OPDS 适配器使用（不依赖 luxl 的属性词法缺陷）。
- 按 local-name 匹配元素（忽略命名空间前缀）
- 保留重复子元素（meta / category / link / author 等）
- 元素同时保留 attributes 与文本
- 与旧 KBParser 并行存在，避免影响 Kavita OPDS 路径
--]]--

local kbxml = {}

-- 嵌套深度上限（含 #document 根节点）；超限拒绝解析，防病态深嵌套造成递归压力
local MAX_DEPTH = 64

local unescape_map = {
    lt = "<", gt = ">", amp = "&", quot = '"', apos = "'",
}

local function utf8_from_codepoint(cp)
    if not cp or cp < 0 or cp > 0x10FFFF then return nil end
    if cp < 0x80 then return string.char(cp) end
    if cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    end
    if cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 0x1000), 0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    end
    return string.char(0xF0 + math.floor(cp / 0x40000), 0x80 + math.floor(cp / 0x1000) % 0x40, 0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
end

local function unescape(str)
    if type(str) ~= "string" then return "" end
    return (str:gsub("(&(#?)([%d%a]+);)", function(orig, n, s)
        if unescape_map[s] then
            return unescape_map[s]
        elseif n == "#" then
            local codepoint
            if s:sub(1, 1):lower() == "x" then
                codepoint = tonumber(s:sub(2), 16)
            else
                codepoint = tonumber(s)
            end
            local ch = utf8_from_codepoint(codepoint)
            if ch then return ch end
            return orig
        end
        return orig
    end))
end

function kbxml.localName(name)
    if type(name) ~= "string" then return "" end
    local local_name = name:match("([^:]+)$") or name
    return local_name:lower()
end

local function collapse_ws(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function strip_raw_markup(text, tag)
    -- 仅在标签内包含 HTML/XHTML 时转义尖括号，保留文字；避免把 content 里的 <p> 当成 DOM 节点
    text = text:gsub("<" .. tag .. "([^>]*)>(.-)</" .. tag .. ">", function(attrs, inner)
        if inner:find("<") or inner:find(">") then
            inner = inner:gsub("<", "&lt;"):gsub(">", "&gt;")
        end
        return "<" .. tag .. attrs .. ">" .. inner .. "</" .. tag .. ">"
    end)
    return text
end

local function preprocess(text)
    if type(text) ~= "string" then return "" end
    text = text:gsub("^\239\187\191", "")
    text = text:gsub("<!%-%-.-%-%->", "")
    -- CDATA → 纯文本（先转义，后面统一 unescape 一次）
    text = text:gsub("<!%[CDATA%[(.-)%]%]>", function(s)
        return s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")
    end)
    text = strip_raw_markup(text, "content")
    text = strip_raw_markup(text, "summary")
    return text
end

local function new_node(raw_name)
    return {
        raw_name = raw_name,
        name = kbxml.localName(raw_name),
        attrs = {},
        attr_local = {},
        children = {},
        text_parts = {},
    }
end

-- 从 lt 位置的 '<' 找到标签结束的 '>'（跳过属性引号内的 >）
local function find_tag_end(text, lt)
    local i = lt + 1
    local n = #text
    while i <= n do
        local c = text:sub(i, i)
        if c == '"' or c == "'" then
            local qend = text:find(c, i + 1, true)
            if not qend then return nil end
            i = qend + 1
        elseif c == ">" then
            return i
        else
            i = i + 1
        end
    end
    return nil
end

local function is_space(c)
    return c == " " or c == "\t" or c == "\n" or c == "\r"
end

local function parse_open_tag(content)
    -- content 不含 <>，已去掉末尾自闭合标记
    local n = #content
    local i = 1
    while i <= n and is_space(content:sub(i, i)) do i = i + 1 end
    local name_start = i
    while i <= n and not is_space(content:sub(i, i)) do i = i + 1 end
    local raw_name = content:sub(name_start, i - 1)
    local node = new_node(raw_name)
    while i <= n do
        while i <= n and is_space(content:sub(i, i)) do i = i + 1 end
        if i > n then break end
        local attr_start = i
        while i <= n do
            local c = content:sub(i, i)
            if c == "=" or is_space(c) then break end
            i = i + 1
        end
        local attr_name = content:sub(attr_start, i - 1)
        while i <= n and is_space(content:sub(i, i)) do i = i + 1 end
        local val = ""
        if content:sub(i, i) == "=" then
            i = i + 1
            while i <= n and is_space(content:sub(i, i)) do i = i + 1 end
            local q = content:sub(i, i)
            if q == '"' or q == "'" then
                local qend = content:find(q, i + 1, true)
                if not qend then qend = n + 1 end
                val = content:sub(i + 1, qend - 1)
                i = qend + 1
            else
                local vstart = i
                while i <= n and not is_space(content:sub(i, i)) do i = i + 1 end
                val = content:sub(vstart, i - 1)
            end
        end
        if attr_name ~= "" then
            local lower = attr_name:lower()
            local decoded = unescape(val)
            node.attrs[lower] = decoded
            local ln = kbxml.localName(lower)
            if node.attr_local[ln] == nil then node.attr_local[ln] = decoded end
        end
    end
    return node
end

function kbxml.parse(text)
    text = preprocess(text or "")
    local doc = new_node("#document")
    local stack = { doc }
    local pos = 1
    local n = #text
    while pos <= n do
        local lt = text:find("<", pos, true)
        if not lt then
            local chunk = text:sub(pos)
            if chunk ~= "" then
                stack[#stack].text_parts[#stack[#stack].text_parts + 1] = chunk
            end
            break
        end
        if lt > pos then
            stack[#stack].text_parts[#stack[#stack].text_parts + 1] = text:sub(pos, lt - 1)
        end
        local gt = find_tag_end(text, lt)
        if not gt then break end
        local content = text:sub(lt + 1, gt - 1)
        local first = content:sub(1, 1)
        if first == "?" or first == "!" then
            -- XML 声明 / DOCTYPE / 残留注释：跳过
        elseif first == "/" then
            if #stack > 1 then table.remove(stack) end
        else
            local self_close = false
            local trimmed = content:match("^(.-)%s*$")
            if trimmed:sub(-1) == "/" then
                self_close = true
                content = trimmed:sub(1, -2)
            else
                content = trimmed
            end
            local node = parse_open_tag(content)
            local parent = stack[#stack]
            parent.children[#parent.children + 1] = node
            if not self_close then
                if #stack >= MAX_DEPTH then
                    return nil, "xml nested too deep"
                end
                stack[#stack + 1] = node
            end
        end
        pos = gt + 1
    end
    -- 解码文本节点
    local function decode_text(node)
        if node.text_parts and #node.text_parts > 0 then
            for i = 1, #node.text_parts do
                node.text_parts[i] = unescape(node.text_parts[i])
            end
        end
        for _, child in ipairs(node.children or {}) do
            decode_text(child)
        end
    end
    decode_text(doc)
    return doc.children[1]
end

-- 取属性（按 local-name，忽略大小写）
function kbxml.attr(node, name)
    if type(node) ~= "table" or type(name) ~= "string" then return nil end
    local val = node.attr_local and node.attr_local[name:lower()]
    if val ~= nil then return val end
    if node.attrs then
        for k, v in pairs(node.attrs) do
            if kbxml.localName(k) == name:lower() then return v end
        end
    end
end

function kbxml.children(node, local_name)
    local out = {}
    if type(node) ~= "table" or type(node.children) ~= "table" then return out end
    local want = local_name:lower()
    for _, child in ipairs(node.children) do
        if child.name == want then out[#out + 1] = child end
    end
    return out
end

function kbxml.child(node, local_name)
    if type(node) ~= "table" or type(node.children) ~= "table" then return nil end
    local want = local_name:lower()
    for _, child in ipairs(node.children) do
        if child.name == want then return child end
    end
end

function kbxml.text(node)
    if type(node) == "string" then return collapse_ws(node) end
    if type(node) ~= "table" then return "" end
    if node.text_parts and #node.text_parts > 0 then
        return collapse_ws(table.concat(node.text_parts))
    end
    local parts = {}
    for _, child in ipairs(node.children or {}) do
        local t = kbxml.text(child)
        if t ~= "" then parts[#parts + 1] = t end
    end
    return collapse_ws(table.concat(parts, " "))
end

return kbxml