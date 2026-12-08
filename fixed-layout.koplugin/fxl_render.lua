--[[--
Renders the pages of a fixed-layout (pre-paginated) EPUB to bitmaps and
writes them out as a CBZ, which KOReader displays page-for-page.

KOReader's EPUB engines (crengine, MuPDF) are reflow engines: they ignore
CSS `transform` and `position: absolute`, which is how fixed-layout EPUBs
(InDesign, Kobo/Apple picture books, comics) place every word and picture.
This module implements the small subset of HTML/CSS layout those books
rely on: absolutely positioned boxes, 2D transforms, images, backgrounds,
simple inline text flow with embedded fonts, and SVG-wrapped images.

This module has no UI dependencies so it can run headless.
--]]

local Archiver = require("ffi/archiver")
local Blitbuffer = require("ffi/blitbuffer")
local Freetype = require("ffi/freetype")
local FontList = require("fontlist")
local RenderImage = require("ui/renderimage")
local RenderText = require("ui/rendertext")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")

local Css = require("fxl_css")
local Xml = require("fxl_xml")

local Renderer = {}
Renderer.__index = Renderer

---------------------------------------------------------------------------
-- Zip / package helpers
---------------------------------------------------------------------------

local function dirname(path)
    return path:match("^(.*)/[^/]*$") or ""
end

-- Hard limits that keep a hostile or broken EPUB from exhausting memory or
-- storage on an e-reader (Kobo devices have 256-1024 MB of RAM).
Renderer.LIMITS = {
    max_entries = 20000,               -- files in the EPUB
    max_entry_bytes = 64 * 1024 * 1024, -- one file, uncompressed
    max_total_bytes = 768 * 1024 * 1024, -- whole EPUB, uncompressed
    max_meta_bytes = 4 * 1024 * 1024,  -- container.xml / OPF
    max_image_bytes = 48 * 1024 * 1024, -- one decoded image
    max_page_image_bytes = 64 * 1024 * 1024, -- all images decoded for one page
    max_out_side = 4096,               -- rendered page, device px
    max_font_px = 1024,                -- glyph size, device px
    max_depth = 256,                   -- element nesting
}
local LIMITS = Renderer.LIMITS

local function readFile(path)
    if not path then return end
    local f = io.open(path, "rb")
    if not f then return end
    local data = f:read("*a")
    f:close()
    return data
end

--- Is `path` strictly inside directory `root`? Both must be absolute and
-- free of "." / ".." segments. Used before anything is deleted: KOReader
-- runs as root on Kobo, so a wrong path must never reach purgeDir.
function Renderer.isInside(path, root)
    if type(path) ~= "string" or type(root) ~= "string" then return false end
    if path:sub(1, 1) ~= "/" or root:sub(1, 1) ~= "/" or #root < 8 then return false end
    for seg in (path .. "/" .. root):gmatch("[^/]+") do
        if seg == ".." or seg == "." then return false end
    end
    root = root:gsub("/+$", "")
    return path:sub(1, #root + 1) == root .. "/" and #path > #root + 1
end

--- Delete a directory tree, but only inside `root` (see isInside).
function Renderer.safeRemoveTree(path, root)
    if not Renderer.isInside(path, root) then
        logger.err("fixed-layout: refusing to delete outside its cache:", path)
        return false
    end
    if lfs.attributes(path, "mode") == "directory" then
        require("ffi/util").purgeDir(path)
    end
    return true
end

--- Read some entries of a zip into memory. `wanted(path)` -> bool.
local function readZipEntries(zip_path, wanted, max_bytes)
    local reader = Archiver.Reader:new()
    if not reader:open(zip_path) then return nil, reader.err end
    local out = {}
    local count = 0
    for entry in reader:iterate() do
        count = count + 1
        if count > LIMITS.max_entries then break end
        if entry.mode == "file" and wanted(entry.path) and entry.size >= 0 and entry.size <= max_bytes then
            out[entry.path] = reader:extractToMemory(entry.path)
        end
    end
    reader:close()
    return out
end

-- Names that are safe on FAT32 (Kobo user storage) and can't escape a directory.
local function safeSegment(seg)
    seg = seg:gsub("[^%w%-%._]", "_")
    if seg == "" or seg:match("^%.+$") then seg = "_" .. seg end
    return seg:sub(1, 100)
end

local FONT_OBFUSCATION = {
    ["http://www.idpf.org/2008/embedding"] = true,
    ["http://ns.adobe.com/pdf/enc#RC"] = true,
}

local function parseOpf(opf_src, opf_path)
    local doc = Xml.parse(opf_src)
    local opf_dir = dirname(opf_path)
    local info = {
        opf_path = opf_path,
        opf_dir = opf_dir,
        manifest = {},
        spine = {},
        fixed_layout = false,
    }
    local metadata = Xml.find(doc, "metadata")
    if metadata then
        local title = Xml.find(metadata, "title")
        info.title = title and util.trim(Xml.textContent(title))
        local authors = {}
        for _, c in ipairs(Xml.findAll(metadata, "creator")) do
            table.insert(authors, util.trim(Xml.textContent(c)))
        end
        info.authors = table.concat(authors, ", ")
        for _, m in ipairs(Xml.findAll(metadata, "meta")) do
            local prop = m.attr.property or m.attr.name
            local value = util.trim(m.attr.content or Xml.textContent(m))
            if prop == "rendition:layout" and value == "pre-paginated" then
                info.fixed_layout = true
            elseif prop == "fixed-layout" and value == "true" then
                info.fixed_layout = true
            elseif prop == "original-resolution" then
                local w, h = value:match("(%d+)%D+(%d+)")
                if w then info.default_viewport = { w = tonumber(w), h = tonumber(h) } end
            end
        end
    end
    for _, item in ipairs(Xml.findAll(doc, "item")) do
        if item.attr.id and item.attr.href then
            info.manifest[item.attr.id] = {
                href = item.attr.href,
                path = Css.resolvePath(opf_dir, item.attr.href),
                media_type = item.attr["media-type"] or "",
                properties = item.attr.properties or "",
            }
        end
    end
    local fixed_items = 0
    for _, ref in ipairs(Xml.findAll(doc, "itemref")) do
        local item = info.manifest[ref.attr.idref]
        if item and ref.attr.linear ~= "no" then
            local props = ref.attr.properties or ""
            if props:find("rendition:layout%-pre%-paginated") then fixed_items = fixed_items + 1 end
            table.insert(info.spine, {
                path = item.path,
                media_type = item.media_type,
                properties = props,
            })
        end
    end
    if #info.spine > 0 and fixed_items == #info.spine then
        info.fixed_layout = true
    end
    return info
end

--- Cheaply inspect an EPUB: returns package info (with .fixed_layout) or nil.
function Renderer.probe(epub_path)
    local entries = readZipEntries(epub_path, function(p)
        return p == "META-INF/container.xml" or p == "META-INF/com.apple.ibooks.display-options.xml"
            or p == "META-INF/encryption.xml" or p == "META-INF/rights.xml"
    end, LIMITS.max_meta_bytes)
    if not entries or not entries["META-INF/container.xml"] then return end
    local container = Xml.parse(entries["META-INF/container.xml"])
    local rootfile = Xml.find(container, "rootfile")
    local opf_path = rootfile and rootfile.attr["full-path"]
    if not opf_path then return end
    local opf = readZipEntries(epub_path, function(p) return p == opf_path end, LIMITS.max_meta_bytes)
    if not opf or not opf[opf_path] then return end
    local info = parseOpf(opf[opf_path], opf_path)
    local apple = entries["META-INF/com.apple.ibooks.display-options.xml"]
    if apple and apple:find("name=[\"']fixed%-layout[\"'][^>]*>%s*true") then
        info.fixed_layout = true
    end
    -- encryption.xml lists encrypted resources. Font obfuscation (EPUB spec)
    -- is not DRM: those fonts are simply not used. Anything else is DRM.
    info.obfuscated = {}
    local enc = entries["META-INF/encryption.xml"]
    if enc then
        local enc_doc = Xml.parse(enc)
        for _, data in ipairs(Xml.findAll(enc_doc, "encrypteddata")) do
            local method = Xml.find(data, "encryptionmethod")
            local ref = Xml.find(data, "cipherreference")
            local algo = method and method.attr.algorithm
            local uri = ref and ref.attr.uri
            if uri and algo and FONT_OBFUSCATION[algo] then
                info.obfuscated[Css.resolvePath("", uri)] = true
            else
                info.encrypted = true
            end
        end
    end
    if entries["META-INF/rights.xml"] then
        info.encrypted = true -- Adobe ADEPT / Kobo DRM
    end
    return info
end

---------------------------------------------------------------------------
-- Value parsing
---------------------------------------------------------------------------

local named_colors = {
    black = { 0, 0, 0 }, white = { 255, 255, 255 }, red = { 255, 0, 0 }, green = { 0, 128, 0 },
    blue = { 0, 0, 255 }, gray = { 128, 128, 128 }, grey = { 128, 128, 128 }, silver = { 192, 192, 192 },
    yellow = { 255, 255, 0 }, orange = { 255, 165, 0 }, purple = { 128, 0, 128 }, navy = { 0, 0, 128 },
    maroon = { 128, 0, 0 }, teal = { 0, 128, 128 }, olive = { 128, 128, 0 }, lime = { 0, 255, 0 },
    aqua = { 0, 255, 255 }, fuchsia = { 255, 0, 255 },
}

--- Returns r, g, b, a (0..255, a 0..1) or nil (for transparent/unknown).
local function parseColor(v)
    if not v then return end
    v = v:lower():gsub("%s", "")
    if v == "transparent" or v == "none" or v == "" then return end
    local hex = v:match("^#(%x+)$")
    if hex then
        if #hex == 3 or #hex == 4 then
            return tonumber(hex:sub(1, 1):rep(2), 16), tonumber(hex:sub(2, 2):rep(2), 16),
                tonumber(hex:sub(3, 3):rep(2), 16), #hex == 4 and tonumber(hex:sub(4, 4):rep(2), 16) / 255 or 1
        elseif #hex == 6 or #hex == 8 then
            return tonumber(hex:sub(1, 2), 16), tonumber(hex:sub(3, 4), 16), tonumber(hex:sub(5, 6), 16),
                #hex == 8 and tonumber(hex:sub(7, 8), 16) / 255 or 1
        end
        return
    end
    local fn, args = v:match("^(rgba?)%((.-)%)$")
    if fn then
        local n = {}
        for a in args:gmatch("[^,/]+") do
            local pct = a:match("^([%d%.]+)%%$")
            table.insert(n, pct and tonumber(pct) * 2.55 or tonumber(a))
        end
        if #n >= 3 then
            local alpha = n[4] or 1
            if alpha > 1 then alpha = alpha / 255 end
            return math.floor(n[1] + 0.5), math.floor(n[2] + 0.5), math.floor(n[3] + 0.5), alpha
        end
        return
    end
    local c = named_colors[v]
    if c then return c[1], c[2], c[3], 1 end
end

local font_size_keywords = {
    ["xx-small"] = 9, ["x-small"] = 10, small = 13, medium = 16, large = 18,
    ["x-large"] = 24, ["xx-large"] = 32, ["xxx-large"] = 48,
}

--- Resolve a CSS length to px. `pct_base` is what 100% means,
-- `em` the font size to use for em, `vp` the viewport for vw/vh.
-- Returns nil for 'auto' or unparsable values.
local function toPx(v, pct_base, em, vp)
    if v == nil then return end
    if type(v) == "number" then return v end
    v = v:lower()
    if v == "auto" or v == "none" or v == "normal" or v == "" then return end
    local num, unit = v:match("^([%+%-]?[%d]*%.?[%d]+[eE]?[%-%+]?%d*)(%a*%%?)$")
    num = tonumber(num)
    if not num then return end
    if unit == "px" or unit == "" then return num end
    if unit == "%" then return pct_base and num * pct_base / 100 end
    if unit == "em" then return num * (em or 16) end
    if unit == "rem" then return num * 16 end
    if unit == "ex" or unit == "ch" then return num * (em or 16) / 2 end
    if unit == "pt" then return num * 4 / 3 end
    if unit == "pc" then return num * 16 end
    if unit == "in" then return num * 96 end
    if unit == "cm" then return num * 96 / 2.54 end
    if unit == "mm" then return num * 96 / 25.4 end
    if unit == "q" then return num * 96 / 101.6 end
    if unit == "vw" then return vp and num * vp.w / 100 end
    if unit == "vh" then return vp and num * vp.h / 100 end
    if unit == "vmin" then return vp and num * math.min(vp.w, vp.h) / 100 end
    if unit == "vmax" then return vp and num * math.max(vp.w, vp.h) / 100 end
end

local function toAngle(v)
    local num, unit = v:match("^%s*([%+%-]?[%d%.]+[eE]?[%-%+]?%d*)(%a*)%s*$")
    num = tonumber(num)
    if not num then return 0 end
    if unit == "rad" then return num end
    if unit == "turn" then return num * 2 * math.pi end
    if unit == "grad" then return num * math.pi / 200 end
    return num * math.pi / 180
end

---------------------------------------------------------------------------
-- Affine matrices: {a, b, c, d, e, f}: x' = a*x + c*y + e ; y' = b*x + d*y + f
---------------------------------------------------------------------------

local IDENTITY = { 1, 0, 0, 1, 0, 0 }

local function mmul(m, n)
    return {
        m[1] * n[1] + m[3] * n[2], m[2] * n[1] + m[4] * n[2],
        m[1] * n[3] + m[3] * n[4], m[2] * n[3] + m[4] * n[4],
        m[1] * n[5] + m[3] * n[6] + m[5], m[2] * n[5] + m[4] * n[6] + m[6],
    }
end

local function mtranslate(m, x, y)
    if x == 0 and y == 0 then return m end
    return mmul(m, { 1, 0, 0, 1, x, y })
end

local function mapply(m, x, y)
    return m[1] * x + m[3] * y + m[5], m[2] * x + m[4] * y + m[6]
end

local function minvert(m)
    local det = m[1] * m[4] - m[2] * m[3]
    if det == 0 then return IDENTITY end
    local a, b, c, d = m[4] / det, -m[2] / det, -m[3] / det, m[1] / det
    return { a, b, c, d, -(a * m[5] + c * m[6]), -(b * m[5] + d * m[6]) }
end

--- Uniform-ish scale factors of a matrix (x and y axis lengths).
local function mscale(m)
    return math.sqrt(m[1] * m[1] + m[2] * m[2]), math.sqrt(m[3] * m[3] + m[4] * m[4])
end

--- Axis-aligned bounding box of a transformed rectangle.
local function mbbox(m, x, y, w, h)
    local x1, y1 = mapply(m, x, y)
    local x2, y2 = mapply(m, x + w, y)
    local x3, y3 = mapply(m, x, y + h)
    local x4, y4 = mapply(m, x + w, y + h)
    local minx = math.min(x1, x2, x3, x4)
    local miny = math.min(y1, y2, y3, y4)
    return minx, miny, math.max(x1, x2, x3, x4) - minx, math.max(y1, y2, y3, y4) - miny
end

--- Parse a CSS (or SVG) transform list into a matrix, given the box size for %.
local function parseTransform(v, w, h)
    if not v or v == "none" then return end
    local m = IDENTITY
    for fn, args in v:gmatch("([%a%d]+)%s*%(([^)]*)%)") do
        fn = fn:lower()
        local a = {}
        for arg in args:gmatch("[^,%s]+") do table.insert(a, arg) end
        local t
        if fn == "matrix" and #a == 6 then
            t = { tonumber(a[1]) or 1, tonumber(a[2]) or 0, tonumber(a[3]) or 0,
                tonumber(a[4]) or 1, toPx(a[5]) or 0, toPx(a[6]) or 0 }
        elseif fn == "translate" then
            t = { 1, 0, 0, 1, toPx(a[1], w) or 0, toPx(a[2] or "0", h) or 0 }
        elseif fn == "translatex" then
            t = { 1, 0, 0, 1, toPx(a[1], w) or 0, 0 }
        elseif fn == "translatey" then
            t = { 1, 0, 0, 1, 0, toPx(a[1], h) or 0 }
        elseif fn == "scale" then
            local sx = tonumber(a[1]) or 1
            local sy = tonumber(a[2] or a[1]) or sx
            t = { sx, 0, 0, sy, 0, 0 }
        elseif fn == "scalex" then
            t = { tonumber(a[1]) or 1, 0, 0, 1, 0, 0 }
        elseif fn == "scaley" then
            t = { 1, 0, 0, tonumber(a[1]) or 1, 0, 0 }
        elseif fn == "rotate" then
            local r = a[1] and (a[1]:find("%a") and toAngle(a[1]) or (tonumber(a[1]) or 0) * math.pi / 180) or 0
            local cos, sin = math.cos(r), math.sin(r)
            t = { cos, sin, -sin, cos, 0, 0 }
            if #a == 3 then -- SVG rotate(angle cx cy)
                local cx, cy = tonumber(a[2]) or 0, tonumber(a[3]) or 0
                t = mmul(mmul({ 1, 0, 0, 1, cx, cy }, t), { 1, 0, 0, 1, -cx, -cy })
            end
        elseif fn == "skew" then
            t = { 1, math.tan(toAngle(a[2] or "0")), math.tan(toAngle(a[1] or "0")), 1, 0, 0 }
        elseif fn == "skewx" then
            t = { 1, 0, math.tan(toAngle(a[1] or "0")), 1, 0, 0 }
        elseif fn == "skewy" then
            t = { 1, math.tan(toAngle(a[1] or "0")), 0, 1, 0, 0 }
        end
        if t then m = mmul(m, t) end
    end
    return m
end

local function parseOrigin(v, w, h)
    local parts = {}
    for p in (v or "50% 50%"):gmatch("%S+") do table.insert(parts, p:lower()) end
    local kw_x = { left = 0, center = 50, right = 100 }
    local kw_y = { top = 0, center = 50, bottom = 100 }
    local px, py = parts[1] or "50%", parts[2] or "50%"
    if kw_y[px] and px ~= "center" then px, py = py, px end -- "top left"
    local x = kw_x[px] and w * kw_x[px] / 100 or toPx(px, w) or w / 2
    local y = kw_y[py] and h * kw_y[py] / 100 or toPx(py, h) or h / 2
    return x, y
end

---------------------------------------------------------------------------
-- Text helpers
---------------------------------------------------------------------------

local function utf8Codepoints(s)
    local cps = {}
    local i, n = 1, #s
    while i <= n do
        local c = s:byte(i)
        local cp, len
        if c < 0x80 then cp, len = c, 1
        elseif c < 0xE0 then cp, len = (c % 0x20) * 0x40 + ((s:byte(i + 1) or 0x80) % 0x40), 2
        elseif c < 0xF0 then
            cp, len = (c % 0x10) * 0x1000 + ((s:byte(i + 1) or 0x80) % 0x40) * 0x40
                + ((s:byte(i + 2) or 0x80) % 0x40), 3
        else
            cp, len = (c % 0x08) * 0x40000 + ((s:byte(i + 1) or 0x80) % 0x40) * 0x1000
                + ((s:byte(i + 2) or 0x80) % 0x40) * 0x40 + ((s:byte(i + 3) or 0x80) % 0x40), 4
        end
        table.insert(cps, cp)
        i = i + len
    end
    return cps
end

local function upperCp(cp)
    if cp >= 0x61 and cp <= 0x7A then return cp - 0x20 end
    if cp >= 0xE0 and cp <= 0xFE and cp ~= 0xF7 then return cp - 0x20 end
    if cp == 0xFF then return 0x178 end
    if (cp >= 0x100 and cp <= 0x137) or (cp >= 0x14A and cp <= 0x177) then
        return cp % 2 == 1 and cp - 1 or cp
    end
    if (cp >= 0x139 and cp <= 0x148) or (cp >= 0x179 and cp <= 0x17E) then
        return cp % 2 == 0 and cp - 1 or cp
    end
    if cp >= 0x3B1 and cp <= 0x3C9 and cp ~= 0x3C2 then return cp - 0x20 end -- Greek
    if cp >= 0x430 and cp <= 0x44F then return cp - 0x20 end -- Cyrillic
    if cp >= 0x450 and cp <= 0x45F then return cp - 0x50 end
    return cp
end

local function lowerCp(cp)
    if cp >= 0x41 and cp <= 0x5A then return cp + 0x20 end
    if cp >= 0xC0 and cp <= 0xDE and cp ~= 0xD7 then return cp + 0x20 end
    if (cp >= 0x100 and cp <= 0x137) or (cp >= 0x14A and cp <= 0x177) then
        return cp % 2 == 0 and cp + 1 or cp
    end
    if (cp >= 0x139 and cp <= 0x148) or (cp >= 0x179 and cp <= 0x17E) then
        return cp % 2 == 1 and cp + 1 or cp
    end
    if cp >= 0x410 and cp <= 0x42F then return cp + 0x20 end
    return cp
end

local function isSpaceCp(cp)
    return cp == 0x20 or cp == 0x09 or cp == 0x0A or cp == 0x0D
end

---------------------------------------------------------------------------
-- User-agent stylesheet (lowest priority)
---------------------------------------------------------------------------

local UA_CSS = [[
html, body, div, p, h1, h2, h3, h4, h5, h6, ul, ol, li, dl, dt, dd, blockquote, pre,
section, article, header, footer, nav, aside, main, figure, figcaption, address,
hr, center, form, fieldset, table, tr, caption, details, summary, hgroup { display: block }
head, script, style, title, meta, link, template, noscript { display: none }
body { margin: 8px }
p, blockquote, dl, ul, ol, pre, figure { margin-top: 1em; margin-bottom: 1em }
h1 { font-size: 2em; margin-top: 0.67em; margin-bottom: 0.67em; font-weight: bold }
h2 { font-size: 1.5em; margin-top: 0.83em; margin-bottom: 0.83em; font-weight: bold }
h3 { font-size: 1.17em; margin-top: 1em; margin-bottom: 1em; font-weight: bold }
h4 { margin-top: 1.33em; margin-bottom: 1.33em; font-weight: bold }
h5 { font-size: 0.83em; margin-top: 1.67em; margin-bottom: 1.67em; font-weight: bold }
h6 { font-size: 0.67em; margin-top: 2.33em; margin-bottom: 2.33em; font-weight: bold }
b, strong, th { font-weight: bold }
i, em, cite, var, dfn { font-style: italic }
center { text-align: center }
pre { white-space: pre }
sup, sub { font-size: smaller }
ul, ol { padding-left: 40px }
blockquote, figure { margin-left: 40px; margin-right: 40px }
]]

local INHERITED = {
    ["font-family"] = true, ["font-size"] = true, ["font-weight"] = true, ["font-style"] = true,
    color = true, ["letter-spacing"] = true, ["word-spacing"] = true, ["line-height"] = true,
    ["text-align"] = true, ["text-transform"] = true, ["white-space"] = true,
    ["text-indent"] = true, visibility = true,
}

local function expandBox(cs, prop, value)
    local p = {}
    for v in value:gmatch("%S+") do table.insert(p, v) end
    if #p == 0 then return end
    local t, r, b, l = p[1], p[2] or p[1], p[3] or p[1], p[4] or p[2] or p[1]
    cs[prop .. "-top"], cs[prop .. "-right"], cs[prop .. "-bottom"], cs[prop .. "-left"] = t, r, b, l
end

local function expandBackground(cs, value, url)
    cs["background-image"] = url and ("url(" .. url .. ")") or nil
    local rest = value:gsub("url%b()", " ")
    local positions = {}
    for token in rest:gmatch("[^%s]+") do
        local tl = token:lower()
        if tl:find("^#") or tl:find("^rgb") or named_colors[tl] or tl == "transparent" then
            cs["background-color"] = tl
        elseif tl:find("repeat") or tl == "space" or tl == "round" then
            cs["background-repeat"] = tl
        elseif tl == "/" then
            positions.size_next = true
        elseif tl == "cover" or tl == "contain" then
            cs["background-size"] = tl
        elseif tl:find("^[%d%.%-]") or tl == "left" or tl == "right" or tl == "top" or tl == "bottom" or tl == "center" then
            table.insert(positions, tl)
        end
    end
    if #positions > 0 then cs["background-position"] = table.concat(positions, " ") end
end

---------------------------------------------------------------------------
-- Renderer
---------------------------------------------------------------------------

--- Open an EPUB for rendering. Its files are extracted to work_dir, which
-- must be inside cache_root (the only place this module ever writes to,
-- besides the output CBZ).
function Renderer.open(epub_path, work_dir, cache_root)
    if not Renderer.isInside(work_dir, cache_root) then
        return nil, "invalid work directory"
    end
    local info = Renderer.probe(epub_path)
    if not info then return nil, "Not a valid EPUB." end
    if info.encrypted then return nil, "This EPUB is DRM-protected." end
    if #info.spine == 0 then return nil, "This EPUB has no pages." end
    Renderer.safeRemoveTree(work_dir, cache_root)
    util.makePath(work_dir)
    local self = setmetatable({
        epub_path = epub_path,
        dir = work_dir,
        cache_root = cache_root,
        info = info,
        files = {},       -- zip path -> extracted file path
        files_lower = {}, -- lowercased zip path -> extracted file path
        css_text_cache = {},
        sheet_cache = {},
        faces = {},
    }, Renderer)
    -- Extract every file ourselves (no libarchive disk writer): each zip
    -- path is mapped to a sanitized flat name inside work_dir, so nothing
    -- can be written elsewhere whatever the archive contains.
    local reader = Archiver.Reader:new()
    if not reader:open(epub_path) then
        self:close()
        return nil, reader.err
    end
    local count, total = 0, 0
    local err
    for entry in reader:iterate() do
        count = count + 1
        if count > LIMITS.max_entries then
            err = "This EPUB contains too many files to render safely."
            break
        end
        if entry.mode == "file" and entry.path ~= "" and not info.obfuscated[entry.path]
                and entry.size >= 0 and entry.size <= LIMITS.max_entry_bytes then
            total = total + entry.size
            if total > LIMITS.max_total_bytes then
                err = "This EPUB is too large to render safely."
                break
            end
            local data = reader:extractToMemory(entry.path)
            if data then
                local name = string.format("%05d_%s", count, safeSegment(entry.path:match("([^/]*)$")))
                local dest = work_dir .. "/" .. name
                local f = io.open(dest, "wb")
                if not f then
                    err = "Could not write to the cache folder."
                    break
                end
                local ok_write = f:write(data)
                f:close()
                if not ok_write then
                    err = "Not enough free storage space."
                    break
                end
                self.files[entry.path] = dest
                self.files_lower[entry.path:lower()] = dest
            end
        end
    end
    reader:close()
    if err then
        self:close()
        return nil, err
    end
    self.ua_sheet = Css.newStylesheet()
    self.ua_sheet:add(UA_CSS, "")
    return self
end

function Renderer:getPageCount()
    return #self.info.spine
end

function Renderer:close()
    for _, face in pairs(self.faces) do
        if face.ftsize then face.ftsize:done() end
    end
    self.faces = {}
    if self.dir then
        Renderer.safeRemoveTree(self.dir, self.cache_root)
    end
end

--- Extracted file for a zip-internal path, or nil.
function Renderer:filePath(zip_path)
    if not zip_path then return end
    return self.files[zip_path] or self.files_lower[zip_path:lower()]
end

-- Fonts -------------------------------------------------------------------

local GENERIC = {
    serif = { "noto/NotoSerif-Regular.ttf", "noto/NotoSerif-Bold.ttf", "noto/NotoSerif-Italic.ttf", "noto/NotoSerif-BoldItalic.ttf" },
    ["sans-serif"] = { "noto/NotoSans-Regular.ttf", "noto/NotoSans-Bold.ttf", "noto/NotoSans-Italic.ttf", "noto/NotoSans-BoldItalic.ttf" },
    monospace = { "droid/DroidSansMono.ttf", "droid/DroidSansMono.ttf", "droid/DroidSansMono.ttf", "droid/DroidSansMono.ttf" },
}
GENERIC.cursive = GENERIC.serif
GENERIC.fantasy = GENERIC["sans-serif"]
GENERIC["system-ui"] = GENERIC["sans-serif"]

--- Returns font file path and whether synthetic bold is needed.
function Renderer:resolveFont(sheet, families, weight, style)
    for fam in (families or ""):gmatch("[^,]+") do
        fam = util.trim(fam):gsub("[\"']", ""):lower()
        local face = sheet:findFontFace(fam, weight, style)
        if face and self:filePath(face.path) then
            return self:filePath(face.path), weight >= 600 and face.weight < 600
        end
        if GENERIC[fam] then
            local italic = style == "italic" or style == "oblique"
            local idx = (weight >= 600 and 2 or 1) + (italic and 2 or 0)
            return FontList.fontdir .. "/" .. GENERIC[fam][idx], false
        end
    end
    local idx = (weight >= 600 and 2 or 1) + ((style == "italic" or style == "oblique") and 2 or 0)
    return FontList.fontdir .. "/" .. GENERIC.serif[idx], false
end

--- Face object compatible with RenderText:getGlyph(), at a device pixel size.
function Renderer:getFace(path, px)
    px = math.max(1, math.floor(px + 0.5))
    local key = path .. "|" .. px
    local face = self.faces[key]
    if face then return face end
    local ok, ftsize = pcall(Freetype.newFaceSize, path, px)
    if not ok then
        logger.warn("fixed-layout: cannot load font", path, ftsize)
        if path ~= FontList.fontdir .. "/" .. GENERIC.serif[1] then
            return self:getFace(FontList.fontdir .. "/" .. GENERIC.serif[1], px)
        end
        return
    end
    local ftface = ftsize.face
    local y_scale = ftsize.metrics.y_ppem / ftface.units_per_EM
    face = {
        ftsize = ftsize,
        hash = "fixed-layout|" .. key,
        size = px,
        orig_size = px,
        ascender = ftface.ascender * y_scale,
        descender = -ftface.descender * y_scale, -- positive
        line_height = ftface.height * y_scale,
    }
    if face.ascender + face.descender <= 0 then
        face.ascender, face.descender, face.line_height = px * 0.8, px * 0.2, px * 1.2
    end
    self.faces[key] = face
    return face
end

-- Stylesheets --------------------------------------------------------------

function Renderer:getSheet(page_dir, root)
    local sources = {}
    local key_parts = {}
    local head = Xml.find(root, "head") or root
    local function collect(node)
        for _, child in ipairs(node.children or {}) do
            if child.tag == "link" and (child.attr.rel or ""):lower():find("stylesheet")
                    and not (child.attr.rel or ""):lower():find("alternate") and child.attr.href then
                local path = Css.resolvePath(page_dir, child.attr.href)
                table.insert(sources, { path = path })
                table.insert(key_parts, path)
            elseif child.tag == "style" then
                local text = Xml.textContent(child)
                table.insert(sources, { text = text, dir = page_dir })
                table.insert(key_parts, "<" .. #text .. ":" .. text:sub(1, 64))
            elseif child.tag and child.tag ~= "body" then
                collect(child)
            end
        end
    end
    collect(head)
    local key = table.concat(key_parts, "\n")
    local sheet = self.sheet_cache[key]
    if sheet then return sheet end
    sheet = Css.newStylesheet()
    for _, src in ipairs(sources) do
        if src.path then
            local text = self.css_text_cache[src.path]
            if not text then
                text = readFile(self:filePath(src.path)) or ""
                self.css_text_cache[src.path] = text
            end
            sheet:add(text, dirname(src.path))
        else
            sheet:add(src.text, src.dir)
        end
    end
    self.sheet_cache[key] = sheet
    return sheet
end

--- Compute an element's style table, given its parent's.
function Renderer:computeStyle(node, parent_cs, sheet, page_dir)
    local cs = {}
    if parent_cs then
        for k in pairs(INHERITED) do cs[k] = parent_cs[k] end
        cs._font_px = parent_cs._font_px
    else
        cs._font_px = 16
    end
    local function apply(d)
        local name, value = d.name, d.value
        if name:sub(1, 8) == "-webkit-" then
            local std = name:sub(9)
            if std == "transform" or std == "transform-origin" then
                if cs["_std_" .. std] then return end
                name = std
            else
                return
            end
        elseif name == "transform" or name == "transform-origin" then
            cs["_std_" .. name] = true
        end
        if value:lower() == "inherit" then
            cs[name] = parent_cs and parent_cs[name]
            return
        end
        if name == "margin" or name == "padding" then
            expandBox(cs, name, value)
        elseif name == "border-width" then
            expandBox(cs, "border-width", value)
        elseif name == "background" then
            expandBackground(cs, value, d.url)
        elseif name == "background-image" then
            cs[name] = d.url and ("url(" .. d.url .. ")") or value
        elseif name == "font" then
            -- "italic bold 12px/1.2 Family, serif"
            local size_part, fam = value:match("([%d%.]+%a*%%?[/%d%.%a%%]*)%s+(.+)$")
            if size_part then
                local size, lh = size_part:match("^([^/]+)/?(.*)$")
                cs["font-size"] = size
                if lh ~= "" then cs["line-height"] = lh end
                cs["font-family"] = fam
                local pre = value:sub(1, value:find(size_part, 1, true) - 1):lower()
                if pre:find("italic") or pre:find("oblique") then cs["font-style"] = "italic" end
                local w = pre:match("(%d%d%d)") or (pre:find("bold") and "bold")
                if w then cs["font-weight"] = w end
            end
        else
            cs[name] = value
        end
    end
    local ua_normal = self.ua_sheet:matchedDeclarations(node)
    for _, d in ipairs(ua_normal) do apply(d) end
    local normal, important = sheet:matchedDeclarations(node)
    for _, d in ipairs(normal) do apply(d) end
    if node.attr.style then
        local inline = Css.parseDeclarations(node.attr.style)
        for _, d in ipairs(inline) do
            local url = Css.urlOf(d.value)
            if url and not url:find("^data:") then d.url = Css.resolvePath(page_dir, url) end
            apply(d)
        end
    end
    for _, d in ipairs(important) do apply(d) end
    -- Presentational attributes on images / svg
    if (node.tag == "img" or node.tag == "svg") then
        if node.attr.width and not cs.width then cs.width = node.attr.width end
        if node.attr.height and not cs.height then cs.height = node.attr.height end
    end
    -- Resolve font size now (em/% are relative to the parent's)
    local fs = cs["font-size"]
    if parent_cs == nil or fs ~= parent_cs["font-size"] or fs == nil then
        local parent_px = parent_cs and parent_cs._font_px or 16
        if fs == nil then
            cs._font_px = parent_px
        elseif font_size_keywords[fs] then
            cs._font_px = font_size_keywords[fs]
        elseif fs == "smaller" then
            cs._font_px = parent_px / 1.2
        elseif fs == "larger" then
            cs._font_px = parent_px * 1.2
        else
            cs._font_px = toPx(fs, parent_px, parent_px) or parent_px
        end
    end
    cs.display = cs.display or "inline"
    return cs
end

-- Layout ----------------------------------------------------------------------

local function isBlockDisplay(d)
    return d ~= "inline" and d ~= "inline-block" and d ~= "contents"
end

local function isPositioned(cs)
    local p = cs.position
    return p == "absolute" or p == "fixed" or p == "relative"
end

function Renderer:len(cs, prop, base)
    return toPx(cs[prop], base, cs._font_px, self.vp)
end

--- Emit a paint operation (painted later in z order).
function Renderer:emit(op)
    self.seq = self.seq + 1
    op.seq = self.seq
    op.z = self.cur_z
    op.clip = self.cur_clip
    table.insert(self.ops, op)
    return op
end

--- Read image dimensions from the file header, without decoding.
local function imageDimensions(path)
    local f = io.open(path, "rb")
    if not f then return end
    local head = f:read(65536) or ""
    f:close()
    local function be16(i) return head:byte(i) * 256 + head:byte(i + 1) end
    local function le16(i) return head:byte(i) + head:byte(i + 1) * 256 end
    local function be32(i) return be16(i) * 65536 + be16(i + 2) end
    if head:sub(1, 8) == "\137PNG\r\n\26\n" and #head >= 24 then
        return be32(17), be32(21)
    elseif head:sub(1, 3) == "GIF" and #head >= 10 then
        return le16(7), le16(9)
    elseif head:sub(1, 4) == "RIFF" and head:sub(9, 12) == "WEBP" and #head >= 30 then
        local kind = head:sub(13, 16)
        if kind == "VP8 " then
            return le16(27) % 16384, le16(29) % 16384
        elseif kind == "VP8L" then
            local b1, b2, b3, b4 = head:byte(22, 25)
            return 1 + b1 + (b2 % 64) * 256, 1 + math.floor(b2 / 64) + b3 * 4 + (b4 % 16) * 1024
        elseif kind == "VP8X" then
            local w = head:byte(25) + head:byte(26) * 256 + head:byte(27) * 65536
            local h = head:byte(28) + head:byte(29) * 256 + head:byte(30) * 65536
            return w + 1, h + 1
        end
    elseif head:sub(1, 2) == "\255\216" then
        local i = 3
        while i + 9 <= #head do
            if head:byte(i) ~= 0xFF then i = i + 1
            else
                local marker = head:byte(i + 1)
                if marker >= 0xC0 and marker <= 0xCF and marker ~= 0xC4 and marker ~= 0xC8 and marker ~= 0xCC then
                    return be16(i + 7), be16(i + 5)
                elseif marker == 0xD8 or marker == 0x01 or (marker >= 0xD0 and marker <= 0xD7) or marker == 0xFF then
                    i = i + (marker == 0xFF and 1 or 2)
                else
                    i = i + 2 + be16(i + 2)
                end
            end
        end
    end
end

function Renderer:getImage(zip_path)
    local img = self.images[zip_path]
    if img == nil then
        img = false
        local full = self:filePath(zip_path)
        if not full then
            logger.warn("fixed-layout: missing image", zip_path)
        elseif zip_path:lower():match("%.svg$") then
            -- SVG files can declare any size: not rasterized (rare in FXL books)
            logger.warn("fixed-layout: skipping SVG image", zip_path)
        else
            local w, h = imageDimensions(full)
            -- decoded size, counted conservatively at 4 bytes per pixel
            local bytes = w and h and w * h * 4
            if not bytes or bytes <= 0 then
                logger.warn("fixed-layout: unknown image format", zip_path)
            elseif bytes > LIMITS.max_image_bytes then
                logger.warn("fixed-layout: image too large, skipped", zip_path, w, h)
            elseif self.page_bytes + bytes > LIMITS.max_page_image_bytes then
                logger.warn("fixed-layout: page image budget exceeded, skipped", zip_path)
            else
                self.page_bytes = self.page_bytes + bytes
                img = RenderImage:renderImageFile(full, false) or false
                if not img then logger.warn("fixed-layout: cannot decode image", zip_path) end
            end
        end
        self.images[zip_path] = img
    end
    return img or nil
end

--- Paint backgrounds of a box (local coords 0,0,w,h under matrix m).
function Renderer:paintBackground(cs, m, w, h)
    local r, g, b, a = parseColor(cs["background-color"])
    if r and a > 0 then
        self:emit{ kind = "rect", m = m, x = 0, y = 0, w = w, h = h, color = { r, g, b, a } }
    end
    local url = cs["background-image"] and Css.urlOf(cs["background-image"])
    if url and w > 0 and h > 0 then
        local img = self:getImage(url)
        if img then
            local iw, ih = img:getWidth(), img:getHeight()
            local size = (cs["background-size"] or "auto"):lower()
            local bw, bh
            if size == "cover" or size == "contain" then
                local s = size == "cover" and math.max(w / iw, h / ih) or math.min(w / iw, h / ih)
                bw, bh = iw * s, ih * s
            else
                local sw, sh = size:match("^(%S+)%s*(%S*)$")
                bw = toPx(sw, w, cs._font_px, self.vp)
                bh = toPx(sh ~= "" and sh or "auto", h, cs._font_px, self.vp)
                if bw and not bh then bh = bw * ih / iw
                elseif bh and not bw then bw = bh * iw / ih
                elseif not bw then bw, bh = iw, ih end
            end
            local pos = {}
            for p in (cs["background-position"] or "0% 0%"):gmatch("%S+") do table.insert(pos, p:lower()) end
            local kw = { left = "0%", top = "0%", center = "50%", right = "100%", bottom = "100%" }
            local px_, py_ = pos[1] or "0%", pos[2] or "50%"
            if px_ == "top" or px_ == "bottom" then px_, py_ = py_, px_ end
            px_, py_ = kw[px_] or px_, kw[py_] or py_
            local function place(v, avail)
                local pct = v:match("^([%-%d%.]+)%%$")
                if pct then return tonumber(pct) / 100 * avail end
                return toPx(v, avail, cs._font_px, self.vp) or 0
            end
            local x0, y0 = place(px_, w - bw), place(py_, h - bh)
            local rep = (cs["background-repeat"] or "repeat"):lower()
            local rx = rep == "repeat" or rep == "repeat-x"
            local ry = rep == "repeat" or rep == "repeat-y"
            local xs, ys = { x0 }, { y0 }
            if rx and bw > 1 then
                xs = {}
                local x = x0 - math.ceil(x0 / bw) * bw
                while x < w and #xs < 64 do table.insert(xs, x) x = x + bw end
            end
            if ry and bh > 1 then
                ys = {}
                local y = y0 - math.ceil(y0 / bh) * bh
                while y < h and #ys < 64 do table.insert(ys, y) y = y + bh end
            end
            local saved_clip = self.cur_clip
            self:pushClip(m, 0, 0, w, h)
            for _, y in ipairs(ys) do
                for _, x in ipairs(xs) do
                    self:emit{ kind = "image", m = m, x = x, y = y, w = bw, h = bh, path = url }
                end
            end
            self.cur_clip = saved_clip
        end
    end
end

function Renderer:pushClip(m, x, y, w, h)
    local bx, by, bw, bh = mbbox(m, x, y, w, h)
    local c = { bx * self.S, by * self.S, (bx + bw) * self.S, (by + bh) * self.S }
    local p = self.cur_clip
    if p then
        c = { math.max(c[1], p[1]), math.max(c[2], p[2]), math.min(c[3], p[3]), math.min(c[4], p[4]) }
    end
    self.cur_clip = c
end

--- Lay out and paint an element box.
-- m: matrix mapping the parent's local coords to page px
-- x, y: border-box position in the parent's coords
-- w: border-box width (resolved); h: border-box height or nil (auto)
-- cb: containing block for absolutely positioned descendants {m, w, h}
-- Returns the used border-box height.
function Renderer:layoutBox(node, cs, m, x, y, w, h, cb)
    if self.depth >= LIMITS.max_depth then return h or 0 end
    self.depth = self.depth + 1
    local used = self:_layoutBox(node, cs, m, x, y, w, h, cb)
    self.depth = self.depth - 1
    return used
end

function Renderer:_layoutBox(node, cs, m, x, y, w, h, cb)
    local bl, bt = 0, 0 -- borders are not painted; treat as zero width
    local pl = self:len(cs, "padding-left", cb.w) or 0
    local pr = self:len(cs, "padding-right", cb.w) or 0
    local pt = self:len(cs, "padding-top", cb.w) or 0
    local pb = self:len(cs, "padding-bottom", cb.w) or 0

    -- Element matrix (local origin = border-box top-left)
    local em = mtranslate(m, x, y)
    local tf = cs.transform and cs.transform ~= "none"
    local function finalMatrix(bh)
        if not tf then return em end
        local t = parseTransform(cs.transform, w, bh)
        if not t then return em end
        local ox, oy = parseOrigin(cs["transform-origin"], w, bh)
        return mmul(mtranslate(em, ox, oy), mtranslate(t, -ox, -oy))
    end
    -- With an explicit height the matrix is known before laying out children.
    local el_m = finalMatrix(h or 0)

    local saved_z, saved_clip = self.cur_z, self.cur_clip
    if isPositioned(cs) then
        local zi = tonumber(cs["z-index"])
        self.cur_z = zi and (zi * 2) or (self.cur_z % 2 == 0 and self.cur_z + 1 or self.cur_z)
    end

    -- Reserve background slot (painted under children)
    local bg_index = #self.ops

    local content_w = w - 2 * bl - pl - pr
    local child_cb = cb
    if isPositioned(cs) or tf then
        child_cb = { m = el_m, x = bl, y = bt, w = w - 2 * bl, h = h and (h - 2 * bt) }
    end
    local ov = (cs.overflow or cs["overflow-x"] or "visible"):lower()
    if (ov == "hidden" or ov == "clip") and h then
        self:pushClip(el_m, 0, 0, w, h)
    end

    local content_h
    if node.tag == "img" or node.tag == "image" then
        content_h = 0 -- replaced: painted below
    elseif node.tag == "svg" then
        self:layoutSvg(node, cs, el_m, bl + pl, bt + pt, content_w, (h or 0) - 2 * bt - pt - pb)
        content_h = 0
    else
        content_h = self:layoutChildren(node, cs, el_m, bl + pl, bt + pt, content_w,
            h and (h - 2 * bt - pt - pb), child_cb)
    end
    local used_h = h or (content_h + pt + pb + 2 * bt)
    local min_h = self:len(cs, "min-height", cb.h)
    if min_h and used_h < min_h then used_h = min_h end
    local max_h = self:len(cs, "max-height", cb.h)
    if max_h and used_h > max_h and not h then used_h = max_h end

    if not h and tf then
        -- Recompute matrix now the height is known; shift already emitted ops.
        local new_m = finalMatrix(used_h)
        if new_m[5] ~= el_m[5] or new_m[6] ~= el_m[6] or new_m[1] ~= el_m[1] then
            local fix = mmul(new_m, minvert(el_m))
            for i = bg_index + 1, #self.ops do
                self.ops[i].m = mmul(fix, self.ops[i].m)
            end
            el_m = new_m
        end
    end

    -- Insert background ops at the reserved slot
    if cs["background-color"] or cs["background-image"] then
        local tail = {}
        for i = bg_index + 1, #self.ops do table.insert(tail, self.ops[i]) self.ops[i] = nil end
        local inner_clip = self.cur_clip
        self.cur_clip = saved_clip
        self:paintBackground(cs, el_m, w, used_h)
        self.cur_clip = inner_clip
        for _, op in ipairs(tail) do table.insert(self.ops, op) end
    end
    if node.tag == "img" or node.tag == "image" then
        local src = node.attr.src or node.attr["xlink:href"] or node.attr.href
        if src then
            self:paintReplacedImage(Css.resolvePath(self.page_dir, src), cs, el_m, w, used_h)
        end
    end

    self.cur_z, self.cur_clip = saved_z, saved_clip
    return used_h
end

function Renderer:paintReplacedImage(path, cs, m, w, h)
    local img = self:getImage(path)
    if not img or w <= 0 or h <= 0 then return end
    local iw, ih = img:getWidth(), img:getHeight()
    local fit = (cs["object-fit"] or "fill"):lower()
    if fit == "contain" or fit == "cover" or fit == "scale-down" then
        local s = fit == "cover" and math.max(w / iw, h / ih) or math.min(w / iw, h / ih)
        if fit == "scale-down" then s = math.min(s, 1) end
        local dw, dh = iw * s, ih * s
        local saved = self.cur_clip
        self:pushClip(m, 0, 0, w, h)
        self:emit{ kind = "image", m = m, x = (w - dw) / 2, y = (h - dh) / 2, w = dw, h = dh, path = path }
        self.cur_clip = saved
    else
        self:emit{ kind = "image", m = m, x = 0, y = 0, w = w, h = h, path = path }
    end
end

--- Intrinsic size of a replaced element given its style.
function Renderer:replacedSize(node, cs, avail_w, avail_h)
    local w = self:len(cs, "width", avail_w)
    local h = self:len(cs, "height", avail_h)
    local src = node.attr.src or node.attr["xlink:href"] or node.attr.href
    local iw, ih = 300, 150
    if node.tag == "img" and src then
        local img = self:getImage(Css.resolvePath(self.page_dir, src))
        if img then iw, ih = img:getWidth(), img:getHeight() end
    elseif node.tag == "svg" then
        local vb = node.attr.viewbox
        if vb then
            local _, _, vw, vh = vb:match("([%-%d%.]+)[%s,]+([%-%d%.]+)[%s,]+([%d%.]+)[%s,]+([%d%.]+)")
            if vw then iw, ih = tonumber(vw), tonumber(vh) end
        end
        if not w and not h then w, h = avail_w, avail_h end
    end
    if w and not h then h = w * ih / iw
    elseif h and not w then w = h * iw / ih
    elseif not w then w, h = iw, ih end
    local min_w = self:len(cs, "min-width", avail_w)
    if min_w and w < min_w then w = min_w end
    local max_w = self:len(cs, "max-width", avail_w)
    if max_w and w > max_w then
        if not self:len(cs, "height", avail_h) then h = h * max_w / w end
        w = max_w
    end
    local max_h = self:len(cs, "max-height", avail_h)
    if max_h and h > max_h then
        if not self:len(cs, "width", avail_w) then w = w * max_h / h end
        h = max_h
    end
    return w, h
end

--- Lay out an absolutely positioned element against containing block cb.
-- static_x/static_y: static position in page coords (for auto offsets).
function Renderer:layoutAbsolute(node, cs, cb, static_px, static_py)
    local cbw, cbh = cb.w, cb.h or self.vp.h
    local left = self:len(cs, "left", cbw)
    local right = self:len(cs, "right", cbw)
    local top = self:len(cs, "top", cbh)
    local bottom = self:len(cs, "bottom", cbh)
    local ml = self:len(cs, "margin-left", cbw) or 0
    local mr = self:len(cs, "margin-right", cbw) or 0
    local mt = self:len(cs, "margin-top", cbw) or 0
    local mb = self:len(cs, "margin-bottom", cbw) or 0
    local inv = minvert(cb.m)
    local sx, sy = mapply(inv, static_px, static_py)
    sx, sy = sx - (cb.x or 0), sy - (cb.y or 0)

    local is_replaced = node.tag == "img" or node.tag == "svg"
    local w, h
    if is_replaced then
        w, h = self:replacedSize(node, cs, cbw, cbh)
    else
        w = self:len(cs, "width", cbw)
        h = self:len(cs, "height", cbh)
        local bs = (cs["box-sizing"] or ""):lower()
        local pad_w = (self:len(cs, "padding-left", cbw) or 0) + (self:len(cs, "padding-right", cbw) or 0)
        local pad_h = (self:len(cs, "padding-top", cbw) or 0) + (self:len(cs, "padding-bottom", cbw) or 0)
        if w and bs ~= "border-box" then w = w + pad_w end
        if h and bs ~= "border-box" then h = h + pad_h end
        if not w and left and right then w = cbw - left - right - ml - mr end
        if not h and top and bottom then h = cbh - top - bottom - mt - mb end
        local min_w = self:len(cs, "min-width", cbw)
        if w and min_w and w < min_w then w = min_w end
        if not w then
            -- shrink-to-fit
            local avail = cbw - (left or sx) - ml - mr
            if right and not left then avail = cbw - right - ml - mr end
            local content = self:maxContentWidth(node, cs, cb.m)
            w = math.max(0, math.min(content + pad_w, math.max(avail, 0)))
            if (cs["white-space"] or ""):find("nowrap") or (cs["white-space"] or "") == "pre" then
                w = content + pad_w
            end
        end
    end
    local x = left and (left + ml) or (right and (cbw - right - mr - w)) or (sx + ml)
    local y
    if top then
        y = top + mt
    elseif bottom and h then
        y = cbh - bottom - mb - h
    else
        y = sy + mt
    end
    local used_h = self:layoutBox(node, cs, cb.m, (cb.x or 0) + x, (cb.y or 0) + y, w, h, cb)
    return used_h
end

--- Width of the content laid out on one line (for shrink-to-fit).
function Renderer:maxContentWidth(node, cs, m)
    local items = {}
    self:collectInline(node, cs, items, true)
    local tm = m
    if cs.transform and cs.transform ~= "none" then
        tm = mmul(m, parseTransform(cs.transform, 0, 0) or IDENTITY)
    end
    local segs = self:segmentInline(items, cs, tm)
    local total, best = 0, 0
    for _, s in ipairs(segs) do
        if s.br then
            best = math.max(best, total)
            total = 0
        else
            total = total + s.width
        end
    end
    return math.max(best, total)
end

--- Lay out the children of a block container. Returns content height.
function Renderer:layoutChildren(node, cs, m, cx, cy, cw, ch, cb)
    local y = cy
    local inline_items = {}
    local function flush()
        if #inline_items == 0 then return end
        y = y + self:layoutLines(inline_items, cs, m, cx, y, cw)
        inline_items = {}
    end
    for _, child in ipairs(node.children) do
        if child.text then
            table.insert(inline_items, { text = child.text, cs = cs, node = node })
        elseif child.tag then
            local ccs = self:computeStyle(child, cs, self.sheet, self.page_dir)
            local disp = ccs.display
            if disp == "none" then -- luacheck: ignore
            elseif ccs.position == "absolute" or ccs.position == "fixed" then
                local px, py = mapply(m, cx, y)
                local acb = ccs.position == "fixed" and self.icb or cb
                self:layoutAbsolute(child, ccs, acb, px, py)
            elseif child.tag == "br" then
                table.insert(inline_items, { br = true, cs = ccs })
            elseif isBlockDisplay(disp) or child.tag == "svg" or (ccs.float and ccs.float ~= "none") then
                flush()
                local ml = self:len(ccs, "margin-left", cw) or 0
                local mr = self:len(ccs, "margin-right", cw) or 0
                local mt = self:len(ccs, "margin-top", cw) or 0
                local mb = self:len(ccs, "margin-bottom", cw) or 0
                local w, h
                if child.tag == "img" or child.tag == "svg" then
                    w, h = self:replacedSize(child, ccs, cw - ml - mr, ch)
                else
                    w = self:len(ccs, "width", cw)
                    h = self:len(ccs, "height", ch)
                    local bs = (ccs["box-sizing"] or ""):lower()
                    if bs ~= "border-box" then
                        local pw = (self:len(ccs, "padding-left", cw) or 0) + (self:len(ccs, "padding-right", cw) or 0)
                        local ph = (self:len(ccs, "padding-top", cw) or 0) + (self:len(ccs, "padding-bottom", cw) or 0)
                        if w then w = w + pw end
                        if h then h = h + ph end
                    end
                    w = w or (cw - ml - mr)
                end
                local bx = cx + ml
                if (ccs["margin-left"] == "auto") and (ccs["margin-right"] == "auto") then
                    bx = cx + (cw - w) / 2
                end
                local by = y + mt
                local saved_m = m
                local child_m = m
                if ccs.position == "relative" then
                    local dx = self:len(ccs, "left", cw) or -(self:len(ccs, "right", cw) or 0)
                    local dy = self:len(ccs, "top", ch) or -(self:len(ccs, "bottom", ch) or 0)
                    child_m = mtranslate(m, dx, dy)
                end
                local used = self:layoutBox(child, ccs, child_m, bx, by, w, h, cb)
                m = saved_m
                y = by + used + mb
            elseif child.tag == "img" then
                local w, h = self:replacedSize(child, ccs, cw, ch)
                table.insert(inline_items, { img = child, cs = ccs, w = w, h = h })
            else
                -- inline element: descend, collecting its inline content
                -- (absolutely positioned descendants are laid out immediately)
                self:collectInlineInto(child, ccs, inline_items, m, cx, y, cb)
            end
        end
    end
    flush()
    return y - cy
end

--- Gather inline content of an inline element.
function Renderer:collectInlineInto(node, cs, items, m, cx, y, cb)
    for _, child in ipairs(node.children) do
        if child.text then
            table.insert(items, { text = child.text, cs = cs, node = node })
        elseif child.tag then
            local ccs = self:computeStyle(child, cs, self.sheet, self.page_dir)
            if ccs.display == "none" then -- luacheck: ignore
            elseif ccs.position == "absolute" or ccs.position == "fixed" then
                local px, py = mapply(m, cx, y)
                self:layoutAbsolute(child, ccs, ccs.position == "fixed" and self.icb or cb, px, py)
            elseif child.tag == "br" then
                table.insert(items, { br = true, cs = ccs })
            elseif child.tag == "img" then
                local w, h = self:replacedSize(child, ccs, self.vp.w, self.vp.h)
                table.insert(items, { img = child, cs = ccs, w = w, h = h })
            else
                self:collectInlineInto(child, ccs, items, m, cx, y, cb)
            end
        end
    end
end

--- Gather inline content for measurement only (no layout side effects).
function Renderer:collectInline(node, cs, items, skip_abs)
    for _, child in ipairs(node.children) do
        if child.text then
            table.insert(items, { text = child.text, cs = cs })
        elseif child.tag then
            local ccs = self:computeStyle(child, cs, self.sheet, self.page_dir)
            if ccs.display == "none" or (skip_abs and (ccs.position == "absolute" or ccs.position == "fixed")) then -- luacheck: ignore
            elseif child.tag == "br" then
                table.insert(items, { br = true, cs = ccs })
            elseif child.tag == "img" then
                local w, h = self:replacedSize(child, ccs, self.vp.w, self.vp.h)
                table.insert(items, { img = child, cs = ccs, w = w, h = h })
            else
                if isBlockDisplay(ccs.display) then table.insert(items, { br = true, cs = ccs }) end
                self:collectInline(child, ccs, items, skip_abs)
                if isBlockDisplay(ccs.display) then table.insert(items, { br = true, cs = ccs }) end
            end
        end
    end
end

--- Text style data for an inline style: font face at device size, etc.
function Renderer:textStyle(cs, m)
    local key = cs
    local cached = self.text_styles[key]
    if cached and cached.m1 == m[1] and cached.m4 == m[4] and cached.m2 == m[2] then
        return cached
    end
    local _, ky = mscale(m)
    local k = ky * self.S -- device px per local px (vertical)
    local weight = Css.fontWeight(cs["font-weight"])
    local style = (cs["font-style"] or "normal"):lower()
    local path, synth_bold = self:resolveFont(self.sheet, cs["font-family"], weight, style)
    local fs = cs._font_px
    local face
    local px = fs * k
    if px >= 1 and px <= LIMITS.max_font_px and px == px then
        face = self:getFace(path, px)
    elseif px > LIMITS.max_font_px then
        logger.warn("fixed-layout: text too large, skipped", px)
    end
    local r, g, b = parseColor(cs.color or "#000")
    local ts = {
        m1 = m[1], m4 = m[4], m2 = m[2],
        face = face, k = k, bold = synth_bold, font_px = fs,
        ascent = face and face.ascender / k or fs * 0.8,
        descent = face and face.descender / k or fs * 0.2,
        normal_lh = face and face.line_height / k or fs * 1.2,
        color = { r or 0, g or 0, b or 0 },
        letter_spacing = toPx(cs["letter-spacing"], fs, fs, self.vp) or 0,
        word_spacing = toPx(cs["word-spacing"], fs, fs, self.vp) or 0,
        transform = (cs["text-transform"] or "none"):lower(),
    }
    local lh = cs["line-height"]
    if lh == nil or lh == "normal" then
        ts.line_height = ts.normal_lh
    elseif tonumber(lh) then
        ts.line_height = tonumber(lh) * fs
    else
        ts.line_height = toPx(lh, fs, fs, self.vp) or ts.normal_lh
    end
    self.text_styles[key] = ts
    return ts
end

--- Split inline items into measured segments (words, spaces, images, breaks).
function Renderer:segmentInline(items, block_cs, m)
    m = m or IDENTITY
    local segs = {}
    local prev_space = true -- collapse leading whitespace
    for _, it in ipairs(items) do
        if it.br then
            table.insert(segs, { br = true, cs = it.cs })
            prev_space = true
        elseif it.img then
            table.insert(segs, { img = it.img, cs = it.cs, width = it.w, height = it.h })
            prev_space = false
        else
            local cs = it.cs
            local ws = (cs["white-space"] or "normal"):lower()
            local preserve = ws == "pre" or ws == "pre-wrap" or ws == "break-spaces"
            local preserve_nl = preserve or ws == "pre-line"
            local ts = self:textStyle(cs, m)
            local cps = utf8Codepoints(it.text)
            if ts.transform == "uppercase" then
                for i, cp in ipairs(cps) do cps[i] = upperCp(cp) end
            elseif ts.transform == "lowercase" then
                for i, cp in ipairs(cps) do cps[i] = lowerCp(cp) end
            elseif ts.transform == "capitalize" then
                local start = true
                for i, cp in ipairs(cps) do
                    if isSpaceCp(cp) then start = true
                    elseif start then cps[i] = upperCp(cp) start = false end
                end
            end
            local word = {}
            local function pushWord()
                if #word == 0 then return end
                local width, advs = 0, {}
                local prev
                for i, cp in ipairs(word) do
                    local adv = 0
                    if ts.face then
                        local glyph = RenderText:getGlyph(ts.face, cp, ts.bold)
                        adv = glyph and glyph.ax / ts.k or ts.font_px * 0.5
                        if prev then
                            local ok, kern = pcall(ts.face.ftsize.getKerning, ts.face.ftsize, prev, cp)
                            if ok and kern ~= 0 then
                                advs[i - 1] = advs[i - 1] + kern / ts.k
                                width = width + kern / ts.k
                            end
                        end
                    end
                    adv = adv + ts.letter_spacing
                    advs[i] = adv
                    width = width + adv
                    prev = cp
                end
                table.insert(segs, { cps = word, advs = advs, width = width, ts = ts, cs = cs,
                    nowrap = ws == "nowrap" or ws == "pre" })
                word = {}
            end
            for _, cp in ipairs(cps) do
                if cp == 0x0A and preserve_nl then
                    pushWord()
                    table.insert(segs, { br = true, cs = cs })
                    prev_space = true
                elseif isSpaceCp(cp) then
                    pushWord()
                    if preserve or not prev_space then
                        local sp = 0
                        if ts.face then
                            local glyph = RenderText:getGlyph(ts.face, 0x20, ts.bold)
                            sp = glyph and glyph.ax / ts.k or ts.font_px * 0.25
                        end
                        table.insert(segs, { space = true, width = sp + ts.letter_spacing + ts.word_spacing,
                            ts = ts, cs = cs, nowrap = ws == "nowrap" or ws == "pre" })
                    end
                    prev_space = true
                else
                    table.insert(word, cp)
                    prev_space = false
                end
            end
            pushWord()
        end
    end
    return segs
end

--- Lay out inline items into lines and emit text/image ops. Returns height.
function Renderer:layoutLines(items, block_cs, m, x0, y0, width)
    local segs = self:segmentInline(items, block_cs, m)
    -- drop if only whitespace
    local has_content = false
    for _, s in ipairs(segs) do
        if not s.space and not (s.br and false) then has_content = true break end
    end
    if not has_content then return 0 end

    local strut = self:textStyle(block_cs, m)
    local align = (block_cs["text-align"] or "left"):lower()
    local indent = toPx(block_cs["text-indent"], width, block_cs._font_px, self.vp) or 0

    -- Break into lines
    local lines = {}
    local line = { segs = {}, width = 0 }
    local function endLine(forced)
        -- trim trailing spaces
        while #line.segs > 0 and line.segs[#line.segs].space do
            line.width = line.width - line.segs[#line.segs].width
            table.remove(line.segs)
        end
        line.forced = forced
        table.insert(lines, line)
        line = { segs = {}, width = 0 }
    end
    for _, s in ipairs(segs) do
        if s.br then
            line.br_cs = s.cs
            endLine(true)
        else
            local avail = width - (#lines == 0 and indent or 0)
            if s.space and #line.segs == 0 then -- luacheck: ignore
                -- no leading spaces on wrapped lines
            else
                if not s.space and not s.nowrap and #line.segs > 0 and line.width + s.width > avail + 0.5 then
                    endLine(false)
                end
                table.insert(line.segs, s)
                line.width = line.width + s.width
            end
        end
    end
    if #line.segs > 0 then endLine(true) end

    local y = y0
    for li, ln in ipairs(lines) do
        -- vertical metrics, CSS inline formatting model
        local above = strut.ascent + (strut.line_height - strut.ascent - strut.descent) / 2
        local below = strut.line_height - above
        for _, s in ipairs(ln.segs) do
            if s.ts then
                local ts = s.ts
                local a = ts.ascent + (ts.line_height - ts.ascent - ts.descent) / 2
                above = math.max(above, a)
                below = math.max(below, ts.line_height - a)
            elseif s.img then
                above = math.max(above, s.height)
            end
        end
        local baseline = y + above
        local lx = x0 + (li == 1 and indent or 0)
        local extra_per_space = 0
        local slack = width - ln.width - (li == 1 and indent or 0)
        if align == "center" then
            lx = lx + slack / 2
        elseif align == "right" or align == "end" then
            lx = lx + slack
        elseif align == "justify" and not ln.forced and slack > 0 then
            local spaces = 0
            for _, s in ipairs(ln.segs) do if s.space then spaces = spaces + 1 end end
            if spaces > 0 then extra_per_space = slack / spaces end
        end
        local pen = lx
        for _, s in ipairs(ln.segs) do
            if s.space then
                pen = pen + s.width + extra_per_space
            elseif s.img then
                local ccs = s.cs
                local saved = self.cur_z
                self:layoutBox(s.img, ccs, m, pen, baseline - s.height, s.width, s.height,
                    { m = m, w = width, h = nil })
                self.cur_z = saved
                pen = pen + s.width
            else
                local visible = (s.cs.visibility or "visible") ~= "hidden"
                if visible and s.ts.face then
                    self:emit{ kind = "text", m = m, x = pen, y = baseline, cps = s.cps, advs = s.advs,
                        ts = s.ts }
                end
                pen = pen + s.width
            end
        end
        y = y + above + below
    end
    return y - y0
end

-- SVG -------------------------------------------------------------------

local function parsePreserveAspectRatio(v)
    v = (v or "xMidYMid meet"):gsub("^defer%s+", "")
    local align, mode = v:match("^%s*(%S+)%s*(%S*)")
    return align or "xMidYMid", (mode ~= "" and mode or "meet")
end

local function viewBoxMatrix(vb, w, h, par)
    local minx, miny, vw, vh = (vb or ""):match("([%-%d%.]+)[%s,]+([%-%d%.]+)[%s,]+([%d%.]+)[%s,]+([%d%.]+)")
    if not minx then return IDENTITY end
    minx, miny, vw, vh = tonumber(minx), tonumber(miny), tonumber(vw), tonumber(vh)
    if vw == 0 or vh == 0 then return IDENTITY end
    local align, mode = parsePreserveAspectRatio(par)
    local sx, sy = w / vw, h / vh
    if align ~= "none" then
        local s = mode == "slice" and math.max(sx, sy) or math.min(sx, sy)
        sx, sy = s, s
    end
    local tx, ty = -minx * sx, -miny * sy
    if align ~= "none" then
        if align:find("xMid") then tx = tx + (w - vw * sx) / 2 elseif align:find("xMax") then tx = tx + (w - vw * sx) end
        if align:find("YMid") then ty = ty + (h - vh * sy) / 2 elseif align:find("YMax") then ty = ty + (h - vh * sy) end
    end
    return { sx, 0, 0, sy, tx, ty }
end

function Renderer:layoutSvg(node, cs, m, x, y, w, h)
    if h <= 0 then h = self.vp.h end
    local svg_m = mmul(mtranslate(m, x, y), viewBoxMatrix(node.attr.viewbox, w, h, node.attr.preserveaspectratio))
    self:paintSvgChildren(node, svg_m)
end

function Renderer:paintSvgChildren(node, m)
    for _, child in ipairs(node.children) do
        if child.tag then
            local cm = m
            if child.attr.transform then
                cm = mmul(m, parseTransform(child.attr.transform, 0, 0) or IDENTITY)
            end
            if child.tag == "g" or child.tag == "a" or child.tag == "switch" then
                self:paintSvgChildren(child, cm)
            elseif child.tag == "image" then
                local href = child.attr["xlink:href"] or child.attr.href
                if href and not href:find("^data:") then
                    local path = Css.resolvePath(self.page_dir, href)
                    local img = self:getImage(path)
                    if img then
                        local ix = tonumber(child.attr.x) or 0
                        local iy = tonumber(child.attr.y) or 0
                        local iw = toPx(child.attr.width) or img:getWidth()
                        local ih = toPx(child.attr.height) or img:getHeight()
                        local vm = viewBoxMatrix(string.format("0 0 %d %d", img:getWidth(), img:getHeight()),
                            iw, ih, child.attr.preserveaspectratio)
                        local im = mmul(mtranslate(cm, ix, iy), vm)
                        self:emit{ kind = "image", m = im, x = 0, y = 0, w = img:getWidth(), h = img:getHeight(),
                            path = path }
                    end
                end
            elseif child.tag == "rect" then
                local r, g, b, a = parseColor(child.attr.fill or "black")
                if r then
                    self:emit{ kind = "rect", m = cm, x = tonumber(child.attr.x) or 0, y = tonumber(child.attr.y) or 0,
                        w = toPx(child.attr.width) or 0, h = toPx(child.attr.height) or 0, color = { r, g, b, a } }
                end
            end
        end
    end
end

-- Painting ------------------------------------------------------------------

local function clipRect(x, y, w, h, clip, bw, bh)
    local x1, y1, x2, y2 = x, y, x + w, y + h
    x1, y1 = math.max(x1, 0), math.max(y1, 0)
    x2, y2 = math.min(x2, bw), math.min(y2, bh)
    if clip then
        x1, y1 = math.max(x1, math.floor(clip[1])), math.max(y1, math.floor(clip[2]))
        x2, y2 = math.min(x2, math.ceil(clip[3])), math.min(y2, math.ceil(clip[4]))
    end
    if x2 <= x1 or y2 <= y1 then return end
    return x1, y1, x2 - x1, y2 - y1
end

function Renderer:paintOp(bb, op)
    local S = self.S
    local bw, bh = bb:getWidth(), bb:getHeight()
    if op.kind == "rect" then
        local x, y, w, h = mbbox(op.m, op.x, op.y, op.w, op.h)
        local cx, cy, cw, ch = clipRect(math.floor(x * S + 0.5), math.floor(y * S + 0.5),
            math.floor(w * S + 0.5), math.floor(h * S + 0.5), op.clip, bw, bh)
        if cx then
            local c = op.color
            if c[4] >= 0.99 then
                bb:paintRectRGB32(cx, cy, cw, ch, Blitbuffer.ColorRGB32(c[1], c[2], c[3], 0xFF))
            else
                local over = Blitbuffer.new(cw, ch, Blitbuffer.TYPE_BBRGB32)
                over:fill(Blitbuffer.ColorRGB32(c[1], c[2], c[3], math.floor(c[4] * 255)))
                bb:alphablitFrom(over, cx, cy, 0, 0, cw, ch)
                over:free()
            end
        end
    elseif op.kind == "image" then
        local img = self:getImage(op.path)
        if not img then return end
        local x, y, w, h = mbbox(op.m, op.x, op.y, op.w, op.h)
        local dx, dy = math.floor(x * S + 0.5), math.floor(y * S + 0.5)
        local dw, dh = math.floor((x + w) * S + 0.5) - dx, math.floor((y + h) * S + 0.5) - dy
        if dw <= 0 or dh <= 0 then return end
        local cx, cy, cw, ch = clipRect(dx, dy, dw, dh, op.clip, bw, bh)
        if not cx then return end
        -- rotation by multiples of 90deg
        local src = img
        local angle = math.deg(math.atan2(op.m[2], op.m[1]))
        local rot = math.floor((angle % 360) / 90 + 0.5) % 4
        local rotated
        if rot ~= 0 then
            rotated = img:rotatedCopy((4 - rot) * 90)
            src = rotated
        end
        local scaled, ox, oy = src, cx - dx, cy - dy
        local sw, sh = src:getWidth(), src:getHeight()
        if sw ~= dw or sh ~= dh then
            if dw * dh <= 4 * bw * bh then
                scaled = RenderImage:scaleBlitBuffer(src, dw, dh, false)
            else
                -- Hugely magnified image: scale only the visible part, so the
                -- allocation stays within the size of the page.
                local fx, fy = sw / dw, sh / dh
                local sx0 = math.max(0, math.floor((cx - dx) * fx))
                local sy0 = math.max(0, math.floor((cy - dy) * fy))
                local sx1 = math.min(sw, math.ceil((cx + cw - dx) * fx))
                local sy1 = math.min(sh, math.ceil((cy + ch - dy) * fy))
                if sx1 <= sx0 or sy1 <= sy0 then
                    if rotated then rotated:free() end
                    return
                end
                local crop = Blitbuffer.new(sx1 - sx0, sy1 - sy0, src:getType())
                crop:blitFrom(src, 0, 0, sx0, sy0, sx1 - sx0, sy1 - sy0)
                -- destination area covered by the cropped source
                local ex0, ey0 = dx + math.floor(sx0 / fx + 0.5), dy + math.floor(sy0 / fy + 0.5)
                local ew, eh = math.max(1, math.floor(sx1 / fx + 0.5) + dx - ex0), math.max(1, math.floor(sy1 / fy + 0.5) + dy - ey0)
                if ew * eh <= 4 * bw * bh then
                    scaled = RenderImage:scaleBlitBuffer(crop, ew, eh, true)
                    cx, cy, cw, ch = clipRect(ex0, ey0, ew, eh, op.clip, bw, bh)
                    if not cx then
                        scaled:free()
                        if rotated then rotated:free() end
                        return
                    end
                    ox, oy = cx - ex0, cy - ey0
                else
                    -- Each source pixel covers more than the page: stretch the
                    -- few visible source pixels straight onto the visible area.
                    scaled = RenderImage:scaleBlitBuffer(crop, cw, ch, true)
                    ox, oy = 0, 0
                end
            end
        end
        local t = scaled:getType()
        if t == Blitbuffer.TYPE_BBRGB32 or t == Blitbuffer.TYPE_BB8A then
            bb:alphablitFrom(scaled, cx, cy, ox, oy, cw, ch)
        else
            bb:blitFrom(scaled, cx, cy, ox, oy, cw, ch)
        end
        if scaled ~= src then scaled:free() end
        if rotated then rotated:free() end
    elseif op.kind == "text" then
        local ts = op.ts
        local c = ts.color
        local color = Blitbuffer.ColorRGB32(c[1], c[2], c[3], 0xFF)
        local pen = op.x
        for i, cp in ipairs(op.cps) do
            local glyph = RenderText:getGlyph(ts.face, cp, ts.bold)
            if glyph then
                local px, py = mapply(op.m, pen, op.y)
                local gx = math.floor(px * S + 0.5) + glyph.l
                local gy = math.floor(py * S + 0.5) - glyph.t
                local gw, gh = glyph.bb:getWidth(), glyph.bb:getHeight()
                local cx, cy, cw, ch = clipRect(gx, gy, gw, gh, op.clip, bw, bh)
                if cx then
                    bb:colorblitFromRGB32(glyph.bb, cx, cy, cx - gx, cy - gy, cw, ch, color)
                end
            end
            pen = pen + op.advs[i]
        end
    end
end

-- Page rendering ---------------------------------------------------------------

local function parseViewport(content)
    if not content then return end
    local w = tonumber(content:match("width%s*=%s*([%d%.]+)"))
    local h = tonumber(content:match("height%s*=%s*([%d%.]+)"))
    if w and h and w > 0 and h > 0 then return { w = w, h = h } end
end

--- Determine the page viewport (CSS px) of a parsed XHTML page.
function Renderer:pageViewport(root)
    for _, meta in ipairs(Xml.findAll(root, "meta")) do
        if (meta.attr.name or ""):lower() == "viewport" then
            local vp = parseViewport(meta.attr.content)
            if vp then return vp end
        end
    end
    local body = Xml.find(root, "body")
    local svg = Xml.find(body or root, "svg")
    if svg then
        local w, h = toPx(svg.attr.width), toPx(svg.attr.height)
        if w and h then return { w = w, h = h } end
        local _, _, vw, vh = (svg.attr.viewbox or ""):match("([%-%d%.]+)[%s,]+([%-%d%.]+)[%s,]+([%d%.]+)[%s,]+([%d%.]+)")
        if vw then return { w = tonumber(vw), h = tonumber(vh) } end
    end
end

--- Render one spine item. Returns a BlitBuffer (RGB32) or nil, err.
-- max_w/max_h: the output box, in device pixels; the page is scaled to fit.
function Renderer:renderPage(index, max_w, max_h)
    local item = self.info.spine[index]
    if not item then return nil, "no such page" end
    self.images = {}
    self.page_bytes = 0
    self.depth = 0
    self.text_styles = setmetatable({}, { __mode = "k" })
    max_w = math.max(16, math.min(max_w, LIMITS.max_out_side))
    max_h = math.max(16, math.min(max_h, LIMITS.max_out_side))
    local ok, bb_or_err = pcall(self._renderPage, self, item, max_w, max_h)
    for _, img in pairs(self.images) do
        if img then img:free() end
    end
    self.images = {}
    if not ok then
        logger.warn("fixed-layout: page", index, "failed:", bb_or_err)
        return nil, bb_or_err
    end
    return bb_or_err
end

function Renderer:_renderPage(item, max_w, max_h)
    self.page_dir = dirname(item.path)
    if item.media_type:find("^image/") then
        local img = self:getImage(item.path)
        if not img then error("cannot decode image page") end
        local s = math.min(max_w / img:getWidth(), max_h / img:getHeight())
        local w = math.max(1, math.floor(img:getWidth() * s + 0.5))
        local h = math.max(1, math.floor(img:getHeight() * s + 0.5))
        local out = Blitbuffer.new(w, h, Blitbuffer.TYPE_BBRGB32)
        out:fill(Blitbuffer.COLOR_WHITE)
        local scaled = RenderImage:scaleBlitBuffer(img, w, h, false)
        out:alphablitFrom(scaled, 0, 0, 0, 0, w, h)
        scaled:free()
        return out
    end

    local src = readFile(self:filePath(item.path))
    if not src then error("missing page " .. item.path) end
    local root = Xml.parse(src, true)
    local vp = self:pageViewport(root) or self.last_vp or self.info.default_viewport or { w = 600, h = 800 }
    if not (vp.w >= 1 and vp.h >= 1 and vp.w <= 100000 and vp.h <= 100000) then vp = { w = 600, h = 800 } end
    self.last_vp = vp
    self.vp = vp
    self.sheet = self:getSheet(self.page_dir, root)
    local S = math.min(max_w / vp.w, max_h / vp.h)
    self.S = S
    local out_w, out_h = math.floor(vp.w * S + 0.5), math.floor(vp.h * S + 0.5)

    self.ops, self.seq, self.cur_z, self.cur_clip = {}, 0, 0, { 0, 0, out_w, out_h }
    self.icb = { m = IDENTITY, x = 0, y = 0, w = vp.w, h = vp.h }

    local html = Xml.find(root, "html") or root
    local html_cs = self:computeStyle(html, nil, self.sheet, self.page_dir)
    local body = Xml.find(html, "body")
    local bg_r, bg_g, bg_b = 255, 255, 255
    do
        local r, g, b, a = parseColor(html_cs["background-color"])
        if r and a > 0.5 then bg_r, bg_g, bg_b = r, g, b end
    end
    if body then
        local body_cs = self:computeStyle(body, html_cs, self.sheet, self.page_dir)
        if not html_cs["background-color"] then
            local r, g, b, a = parseColor(body_cs["background-color"])
            if r and a > 0.5 then bg_r, bg_g, bg_b = r, g, b end
        end
        local ml = self:len(body_cs, "margin-left", vp.w) or 0
        local mr = self:len(body_cs, "margin-right", vp.w) or 0
        local mt = self:len(body_cs, "margin-top", vp.w) or 0
        local w = self:len(body_cs, "width", vp.w)
        local h = self:len(body_cs, "height", vp.h)
        w = w or (vp.w - ml - mr)
        local cb = self.icb
        if isPositioned(body_cs) then cb = nil end
        if cb then
            self:layoutBox(body, body_cs, IDENTITY, ml, mt, w, h, cb)
        else
            -- positioned body: it is the containing block of its children
            self:layoutBox(body, body_cs, IDENTITY, ml, mt, w, h or vp.h, self.icb)
        end
    end

    local bb = Blitbuffer.new(out_w, out_h, Blitbuffer.TYPE_BBRGB32)
    bb:fill(Blitbuffer.ColorRGB32(bg_r, bg_g, bg_b, 0xFF))
    table.sort(self.ops, function(a, b)
        if a.z ~= b.z then return a.z < b.z end
        return a.seq < b.seq
    end)
    for _, op in ipairs(self.ops) do
        self:paintOp(bb, op)
    end
    self.ops = nil
    return bb
end

---------------------------------------------------------------------------
-- CBZ output
---------------------------------------------------------------------------

local function xmlEscape(s)
    return (s or ""):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")
end

--- Render all pages to a CBZ file.
-- opts: max_w, max_h (device px), grayscale (bool), quality (jpeg),
--       progress(i, n) -> false to abort.
-- Returns true or nil, err.
function Renderer:writeCbz(out_path, opts)
    local tmp_path = out_path .. ".part"
    local writer = Archiver.Writer:new()
    if not writer:open(tmp_path, "zip") then return nil, writer.err end
    writer:setZipCompression("store")
    local n = self:getPageCount()
    local jpg_tmp = self.dir .. "/page.tmp.jpg"
    local written = 0
    local aborted = false
    local failure
    for i = 1, n do
        if opts.progress and opts.progress(i, n) == false then
            aborted = true
            break
        end
        local bb = self:renderPage(i, opts.max_w, opts.max_h)
        if bb then
            local out = bb
            if opts.grayscale then
                out = Blitbuffer.new(bb:getWidth(), bb:getHeight(), Blitbuffer.TYPE_BB8)
                out:blitFrom(bb)
                bb:free()
            end
            local ok_jpg = out:writeToFile(jpg_tmp, "jpg", opts.quality or 90)
            out:free()
            local data = ok_jpg and readFile(jpg_tmp)
            if not data or #data == 0 then
                failure = "Could not write a page image (is the storage full?)"
                break
            end
            if not writer:addFileFromMemory(string.format("%04d.jpg", i), data) then
                failure = "Could not write the rendered book (is the storage full?)"
                break
            end
            written = written + 1
        end
    end
    os.remove(jpg_tmp)
    if not aborted and not failure then
        local info = self.info
        writer:addFileFromMemory("ComicInfo.xml", string.format([[<?xml version="1.0" encoding="utf-8"?>
<ComicInfo xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xmlns:xsd="http://www.w3.org/2001/XMLSchema">
  <Title>%s</Title>
  <Writer>%s</Writer>
  <PageCount>%d</PageCount>
  <Notes>Rendered from fixed-layout EPUB by the KOReader fixed-layout plugin.</Notes>
</ComicInfo>
]], xmlEscape(info.title), xmlEscape(info.authors), written))
    end
    writer:close()
    if aborted or failure or written == 0 then
        os.remove(tmp_path)
        return nil, aborted and "aborted" or failure or "no page could be rendered"
    end
    os.remove(out_path)
    local ok, err = os.rename(tmp_path, out_path)
    if not ok then return nil, err end
    return true
end

return Renderer
