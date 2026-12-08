--[[--
Minimal, tolerant XML/XHTML parser for fixed-layout EPUB pages.

Produces a tree of element nodes:
    { tag = "div", attr = { id = "x" }, children = { ... }, parent = node }
and text nodes:
    { text = "..." , parent = node }

Namespace prefixes are stripped from tag names ("svg:image" -> "image");
attribute names keep their prefix ("xlink:href").
--]]

local Xml = { MAX_DEPTH = 512 }

local named_entities = {
    amp = "&", lt = "<", gt = ">", quot = '"', apos = "'",
    nbsp = "\194\160", ensp = "\226\128\130", emsp = "\226\128\131",
    thinsp = "\226\128\137", shy = "\194\173", mdash = "\226\128\148",
    ndash = "\226\128\147", hellip = "\226\128\166", rsquo = "\226\128\153",
    lsquo = "\226\128\152", rdquo = "\226\128\157", ldquo = "\226\128\156",
    laquo = "\194\171", raquo = "\194\187", copy = "\194\169", reg = "\194\174",
}

local function utf8_char(cp)
    if cp < 0 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then
        cp = 0xFFFD -- not a valid Unicode scalar value
    end
    if cp < 0x80 then
        return string.char(cp)
    elseif cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    elseif cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 0x1000),
            0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    else
        return string.char(0xF0 + math.floor(cp / 0x40000),
            0x80 + math.floor(cp / 0x1000) % 0x40,
            0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    end
end

function Xml.decodeEntities(s)
    if not s:find("&", 1, true) then return s end
    return (s:gsub("&(#?[xX]?)(%w+);", function(prefix, name)
        if prefix == "#" then
            local cp = tonumber(name)
            return cp and utf8_char(cp)
        elseif prefix == "#x" or prefix == "#X" then
            local cp = tonumber(name, 16)
            return cp and utf8_char(cp)
        end
        return named_entities[name]
    end))
end

local function localName(name)
    return (name:match(":([%w_%-%.]+)$") or name):lower()
end

local void_html = {
    area = true, base = true, br = true, col = true, embed = true, hr = true, img = true,
    input = true, link = true, meta = true, param = true, source = true, track = true, wbr = true,
}

local function parseAttributes(s)
    local attr = {}
    for name, _, value in s:gmatch("([%w_:%-%.]+)%s*=%s*([\"'])(.-)%2") do
        attr[name:lower()] = Xml.decodeEntities(value)
    end
    return attr
end

--- Parse a document. With `html` true, HTML void elements (<br>, <img>,
-- <meta>...) are closed even when not self-closed, for sloppy XHTML.
function Xml.parse(src, html)
    -- Strip UTF-8 BOM
    if src:sub(1, 3) == "\239\187\191" then src = src:sub(4) end
    local root = { tag = "#document", attr = {}, children = {}, depth = 0 }
    local current = root
    local pos = 1
    local len = #src
    while pos <= len do
        local lt = src:find("<", pos, true)
        local text_end = (lt or len + 1) - 1
        if text_end >= pos then
            local text = src:sub(pos, text_end)
            table.insert(current.children, { text = Xml.decodeEntities(text), parent = current })
        end
        if not lt then break end
        if src:sub(lt, lt + 3) == "<!--" then
            local e = src:find("-->", lt + 4, true)
            pos = (e or len) + 3
        elseif src:sub(lt, lt + 8) == "<![CDATA[" then
            local e = src:find("]]>", lt + 9, true) or len + 1
            table.insert(current.children, { text = src:sub(lt + 9, e - 1), parent = current })
            pos = e + 3
        elseif src:sub(lt + 1, lt + 1) == "?" then
            local e = src:find("?>", lt + 2, true)
            pos = (e or len) + 2
        elseif src:sub(lt + 1, lt + 1) == "!" then
            -- DOCTYPE (may contain an internal subset in brackets)
            local e = src:find(">", lt + 2, true) or len
            local bracket = src:find("[", lt + 2, true)
            if bracket and bracket < e then
                local close = src:find("]%s*>", bracket)
                if close then e = src:find(">", close, true) end
            end
            pos = e + 1
        elseif src:sub(lt + 1, lt + 1) == "/" then
            local e = src:find(">", lt + 2, true) or len
            local name = localName(src:sub(lt + 2, e - 1):match("^%s*([^%s>]+)") or "")
            -- Pop up to the matching open element (tolerate mismatches)
            local node = current
            while node and node.tag ~= name and node.parent do
                node = node.parent
            end
            if node and node.tag == name and node.parent then
                current = node.parent
            end
            pos = e + 1
        else
            -- Start tag: find the closing '>' not inside quotes
            local i = lt + 1
            local quote
            while i <= len do
                local c = src:sub(i, i)
                if quote then
                    if c == quote then quote = nil end
                elseif c == '"' or c == "'" then
                    quote = c
                elseif c == ">" then
                    break
                end
                i = i + 1
            end
            local inner = src:sub(lt + 1, i - 1)
            local self_closing = inner:sub(-1) == "/"
            if self_closing then inner = inner:sub(1, -2) end
            local raw_name, rest = inner:match("^([^%s/]+)(.*)$")
            if raw_name then
                local node = {
                    tag = localName(raw_name),
                    attr = parseAttributes(rest or ""),
                    children = {},
                    parent = current,
                    depth = current.depth + 1,
                }
                table.insert(current.children, node)
                -- Elements nested deeper than MAX_DEPTH are kept as empty leaves, so
                -- that recursive walks over the tree stay bounded.
                if not self_closing and not (html and void_html[node.tag]) and node.depth < Xml.MAX_DEPTH then
                    current = node
                    if node.tag == "style" or node.tag == "script" then
                        -- raw text content
                        local close = src:find("</[%w:]*" .. node.tag .. "%s*>", i + 1)
                        if close then
                            table.insert(node.children, { text = src:sub(i + 1, close - 1), parent = node })
                            i = src:find(">", close, true)
                            current = node.parent
                        end
                    end
                end
            end
            pos = i + 1
        end
    end
    return root
end

--- Depth-first search for the first element with the given (local) tag name.
function Xml.find(node, tag)
    if node.tag == tag then return node end
    for _, child in ipairs(node.children or {}) do
        if child.tag then
            local found = Xml.find(child, tag)
            if found then return found end
        end
    end
end

--- All elements with the given tag name, in document order.
function Xml.findAll(node, tag, out)
    out = out or {}
    for _, child in ipairs(node.children or {}) do
        if child.tag then
            if child.tag == tag then table.insert(out, child) end
            Xml.findAll(child, tag, out)
        end
    end
    return out
end

function Xml.textContent(node)
    if node.text then return node.text end
    local parts = {}
    for _, child in ipairs(node.children or {}) do
        table.insert(parts, Xml.textContent(child))
    end
    return table.concat(parts)
end

return Xml
