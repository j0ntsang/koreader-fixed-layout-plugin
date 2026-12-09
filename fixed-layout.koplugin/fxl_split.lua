--[[--
Pages that hold two pages: some books (InDesign "export spreads", scanned
double pages) put both pages of a spread in one landscape page, so a
reading app can only show them side by side. This module shows each half
as a page of its own.

It sits between the document and the renderer (fxl_render.lua) and offers
the same calls, numbered by the pages now shown: a halved page becomes
two pages (left then right, or right then left in right-to-left books), a
half with nothing in it is left out. In two-page view the halves are
paired again, as each is marked page-spread-left or -right.

Modes, chosen per book:
  "auto": split the landscape pages that are made of a left and a right
          half (their top-level boxes are each half the page wide, and
          placed at its left or its middle). The default.
  "off":  never split.

@module koplugin.FixedLayout.Split
--]]

local Blitbuffer = require("ffi/blitbuffer")
local logger = require("logger")

local Split = {
    MODES = { auto = true, off = true },
    DEFAULT_MODE = "auto",
    -- Per-book settings: the mode chosen, and the mode in which the book's
    -- saved page numbers and positions are (see FxlDocument:moveSavedPositions).
    SETTING = "fixed_layout_split",
    SAVED_SETTING = "fixed_layout_split_saved",
}

-- How far (CSS px) a half may be from exactly half the page.
local TOLERANCE = 1

local VOID = { img = true, br = true, hr = true, meta = true, link = true, input = true,
    source = true, wbr = true, col = true, area = true, base = true, embed = true }

local function styleOf(attrs)
    return attrs:match('%sstyle%s*=%s*"([^"]*)"') or attrs:match("%sstyle%s*=%s*'([^']*)'") or ""
end

local function px(v)
    if not v then return end
    v = v:match("^%s*(.-)%s*$")
    if v == "0" then return 0 end
    return tonumber(v:match("^(%-?[%d%.]+)px$"))
end

local function prop(style, name)
    -- The last declaration wins; "-webkit-transform" must not match "transform".
    local value
    for decl in (";" .. style):gmatch(";([^;]*)") do
        local k, v = decl:match("^%s*([%w%-]+)%s*:(.*)$")
        if k and k:lower() == name then value = v end
    end
    return value
end

--- The x offset of a translate() in a transform, or nil if the transform
-- does anything else.
local function translateX(transform)
    if not transform or transform:match("^%s*none%s*$") then return 0 end
    local fn, args = transform:match("^%s*([%w]+)%s*%(([^)]*)%)%s*$")
    if not fn then return end
    fn = fn:lower()
    local x, y = args:match("^%s*([^,%s]+)%s*,?%s*([^,%s]*)%s*$")
    if fn == "translatex" then return px(x) end
    if fn == "translate" then
        if y ~= "" and px(y) == nil then return end
        return px(x)
    end
end

--- The top-level elements of a page's body, as { tag, style } (tags only:
-- this is a quick look, not a full parse).
local function topLevelBoxes(src)
    src = src:gsub("<!%-%-.-%-%->", ""):gsub("<!%[CDATA%[.-%]%]>", "")
    local _, body_end = src:find("<[%w:]*body[%s>][^>]*>")
    if not body_end then
        _, body_end = src:find("<[%w:]*body>")
        if not body_end then return end
    end
    local boxes, depth = {}, 0
    for close, tag, attrs in src:sub(body_end + 1):gmatch("<(/?)([%w:_%-]+)([^>]*)>") do
        tag = tag:lower():gsub("^.*:", "")
        if close == "/" then
            if depth == 0 then break end -- </body>
            depth = depth - 1
        else
            if depth == 0 then boxes[#boxes + 1] = { tag = tag, style = styleOf(attrs) } end
            if not (attrs:match("/%s*$") or VOID[tag]) then depth = depth + 1 end
        end
        if #boxes > 64 then return end
    end
    return boxes
end

local function viewportOf(src)
    for meta in src:gmatch("<[%w:]*meta%s[^>]*>") do
        if (meta:match('name%s*=%s*["\']([^"\']*)') or ""):lower() == "viewport" then
            local content = meta:match('content%s*=%s*"([^"]*)"') or meta:match("content%s*=%s*'([^']*)'") or ""
            local w = tonumber(content:match("width%s*=%s*([%d%.]+)"))
            local h = tonumber(content:match("height%s*=%s*([%d%.]+)"))
            if w and h and w > 0 and h > 0 then return w, h end
        end
    end
end

--- Which halves of a W-wide page its top-level boxes fill: { left, right }
-- (true for each half with a box), or nil if the page isn't made of halves.
function Split.halvesOf(src, W)
    local boxes = topLevelBoxes(src)
    if not boxes or #boxes == 0 then return end
    local half = W / 2
    local found = {}
    for _, box in ipairs(boxes) do
        local style = box.style
        local position = (prop(style, "position") or ""):lower()
        if not position:find("absolute") and not position:find("fixed") then return end
        local w = px(prop(style, "width"))
        local left = px(prop(style, "left") or "0")
        local tx = translateX(prop(style, "transform"))
        if not (w and left and tx) or math.abs(w - half) > TOLERANCE then return end
        local x = left + tx
        if math.abs(x) <= TOLERANCE then
            found.left = true
        elseif math.abs(x - half) <= TOLERANCE then
            found.right = true
        else
            return
        end
    end
    return found
end

--- Size and halves of a spine page: w, h, halves (nil if not made of halves).
local function inspect(renderer, index)
    local item = renderer.info.spine[index]
    if item and not item.media_type:find("^image/") then
        local f = io.open(renderer:filePath(item.path) or "", "rb")
        local src = f and f:read("*a")
        if f then f:close() end
        if src then
            local w, h = viewportOf(src)
            if not w then w, h = renderer:pageSize(index) end
            if w > h then return w, h, Split.halvesOf(src, w) end
            return w, h
        end
    end
    return renderer:pageSize(index)
end

--- How the book's pages are shown in a mode: a list of pages in reading
-- order, each { src = spine index, x, w, h (the part of src shown, in its
-- units), split = true for a half, index = its page number }, and by_src: spine index -> its pages.
function Split.layout(renderer, mode, rtl)
    renderer.split_inspected = renderer.split_inspected or {}
    local seen = renderer.split_inspected
    local pages, by_src = {}, {}
    for i = 1, #renderer.info.spine do
        local parts = {}
        if mode ~= "off" then
            if seen[i] == nil then
                local ok, w, h, halves = pcall(inspect, renderer, i)
                if not ok then
                    logger.warn("fixed-layout: cannot inspect page", i, ":", w)
                    seen[i] = false
                else
                    seen[i] = { w = w, h = h, halves = halves }
                end
            end
            local s = seen[i]
            local halves = s and s.halves
            if halves and (halves.left or halves.right) then
                local half = s.w / 2
                local order = rtl and { "right", "left" } or { "left", "right" }
                for _, side in ipairs(order) do
                    if halves[side] then
                        parts[#parts + 1] = { src = i, x = side == "left" and 0 or half, w = half, h = s.h,
                            split = true, side = side }
                    end
                end
            end
        end
        if #parts == 0 then parts[1] = { src = i, x = 0 } end
        by_src[i] = parts
        for _, p in ipairs(parts) do
            pages[#pages + 1] = p
            p.index = #pages
        end
    end
    return { pages = pages, by_src = by_src, mode = mode }
end

function Split.isIdentity(layout)
    for _, p in ipairs(layout.pages) do
        if p.split then return false end
    end
    return true
end

--- A position on a shown page, as spine index and x in that page's units.
function Split.toSource(layout, page, x)
    local p = layout.pages[page]
    if not p then return page, x end
    return p.src, x and x + p.x
end

--- A position on a spine page (x nil: its start), as shown page and x.
function Split.fromSource(layout, src, x)
    local parts = layout.by_src[src]
    if not parts then return src, x end
    local best = parts[1]
    if x then
        for _, p in ipairs(parts) do
            if p.split and x >= p.x and x < p.x + p.w then best = p end
        end
    end
    return best.index, x and x - best.x
end

-- The renderer, as seen through a layout ---------------------------------------

local View = {}
View.__index = View

--- The renderer itself when no page is split in this mode, or a view of it.
function Split.wrap(renderer, mode, rtl)
    if mode == "off" then return renderer end
    local layout = Split.layout(renderer, mode, rtl)
    if Split.isIdentity(layout) then return renderer end
    local spine = {}
    for i, p in ipairs(layout.pages) do
        local item = renderer.info.spine[p.src]
        spine[i] = p.split and setmetatable({ properties = "page-spread-" .. p.side }, { __index = item }) or item
    end
    return setmetatable({
        source = renderer,
        layout = layout,
        info = setmetatable({ spine = spine }, { __index = renderer.info }),
        text = {},
    }, View)
end

function View:getPageCount()
    return #self.layout.pages
end

function View:pageSize(page)
    local p = self.layout.pages[page]
    if not p then return self.source:pageSize(page) end
    if not p.split then return self.source:pageSize(p.src) end
    return p.w, p.h
end

function View:getToc()
    if not self.toc then
        self.toc = {}
        for _, entry in ipairs(self.source:getToc()) do
            local page = Split.fromSource(self.layout, entry.page)
            self.toc[#self.toc + 1] = { title = entry.title, depth = entry.depth, page = page }
        end
    end
    return self.toc
end

function View:freeKept()
    if self.kept then
        self.kept.bb:free()
        self.kept = nil
    end
end

function View:close()
    self:freeKept()
    self.source:close()
end

local function cropX(bb, x0, x1)
    local w, h = math.max(1, x1 - x0), bb:getHeight()
    local out = Blitbuffer.new(w, h, bb:getType())
    out:blitFrom(bb, 0, 0, x0, 0, w, h)
    return out
end

--- Render a shown page to fit max_w x max_h. A half is cut from its whole
-- page, drawn as large as the half needs; the other half is kept, as it
-- is usually asked for next.
function View:renderPage(page, max_w, max_h)
    local p = self.layout.pages[page]
    if not p then return nil, "no such page" end
    if not p.split then return self.source:renderPage(p.src, max_w, max_h) end
    local kept = self.kept
    if kept and kept.page == page and math.abs(kept.max_w - max_w) <= 2 and math.abs(kept.max_h - max_h) <= 2 then
        self.kept = nil
        return kept.bb
    end
    self:freeKept()
    local W = p.w * 2
    local s = math.min(max_w / p.w, max_h / p.h)
    local full, err = self.source:renderPage(p.src, math.floor(W * s + 0.5), math.floor(p.h * s + 0.5))
    if not full then return nil, err end
    local bw = full:getWidth()
    local function edges(q)
        return math.floor(q.x / W * bw + 0.5), math.floor((q.x + q.w) / W * bw + 0.5)
    end
    local out = cropX(full, edges(p))
    for _, q in ipairs(self.layout.by_src[p.src]) do
        if q ~= p and q.split then
            self.kept = { page = q.index, max_w = max_w, max_h = max_h, bb = cropX(full, edges(q)) }
            break
        end
    end
    full:free()
    return out
end

--- The words of a shown page (see Renderer:getPageText), in its units:
-- a half has the words whose middle is in it.
function View:getPageText(page, max_w, max_h)
    local p = self.layout.pages[page]
    if not p then return end
    if not p.split then return self.source:getPageText(p.src, max_w, max_h) end
    if self.text[page] then return self.text[page] end
    local lines = self.source:getPageText(p.src, max_w * 2, max_h)
    if not lines then return end
    local out = {}
    for _, line in ipairs(lines) do
        local kept = {}
        for _, w in ipairs(line) do
            local mid = (w.x0 + w.x1) / 2
            if mid >= p.x and mid < p.x + p.w then
                local c = {}
                for k, v in pairs(w) do c[k] = v end
                c.x0, c.x1 = w.x0 - p.x, w.x1 - p.x
                kept[#kept + 1] = c
            end
        end
        if #kept > 0 then
            for k, v in pairs(line) do
                if type(k) ~= "number" then kept[k] = v end
            end
            local x0, x1 = math.huge, -math.huge
            for _, w in ipairs(kept) do
                x0, x1 = math.min(x0, w.x0), math.max(x1, w.x1)
            end
            kept.x0, kept.x1 = x0, x1
            out[#out + 1] = kept
        end
    end
    -- Only remembered once the whole page's text is (it may fail for now).
    if self.source.page_text[p.src] ~= nil then self.text[page] = out end
    return out
end

return Split
