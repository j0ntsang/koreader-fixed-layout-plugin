--[[--
A KOReader document type that shows a fixed-layout EPUB page by page,
rendering each page (with fxl_render.lua) only when KOReader asks for it.

Nothing is converted ahead of time and no page-image copy is kept: the few
files a page needs are extracted to a temporary folder in KOReader's cache,
which is deleted when the book is closed. Rendered pages live only in
KOReader's in-memory page cache, like any other book's.

It is not registered as a handler for EPUB files: main.lua passes it
explicitly to ReaderUI when the user chooses to see a book as designed, so
KOReader's normal EPUB engine stays the default.

@module koplugin.FixedLayout.Document
--]]

local Blitbuffer = require("ffi/blitbuffer")
local CanvasContext = require("document/canvascontext")
local DataStorage = require("datastorage")
local Document = require("document/document")
local Geom = require("ui/geometry")
local RenderImage = require("ui/renderimage")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local md5 = require("ffi/sha2").md5
local ffi = require("ffi")

local Renderer = require("fxl_render")
local Split = require("fxl_split")
local Spreads = require("fxl_spreads")
local Text = require("fxl_text")

-- Largest page kept in memory while KOReader draws it in parts (zoomed in).
local MAX_KEPT_PAGE_BYTES = 24 * 1024 * 1024

-- Part of every page cache key: bump when rendering changes.
local RENDER_VERSION = 5

local function cacheRoot()
    -- Absolute and free of "." segments, as Renderer.isInside requires.
    -- (On Kobo the data dir is ".", KOReader's install folder.)
    local data_dir = DataStorage:getFullDataDir() or DataStorage:getDataDir()
    if data_dir:sub(1, 1) ~= "/" then
        data_dir = (lfs.currentdir() or "") .. "/" .. data_dir:gsub("^%./", "")
    end
    return (data_dir:gsub("/%.$", ""):gsub("/+$", "")) .. "/cache"
end

--- Contrast (gamma, the same curve as KOReader's PDF engine) and saturation
-- from the bottom settings bar.
local gamma_luts = {}
local function adjustColors(bb, dc)
    local gamma = dc:getGamma()
    if gamma and gamma > 0 and math.abs(gamma - 1) > 0.001 then
        local lut = gamma_luts[gamma]
        if not lut then
            lut = ffi.new("uint8_t[256]")
            for i = 0, 255 do
                lut[i] = math.min(255, math.floor((i / 255) ^ gamma * 255 + 0.5))
            end
            gamma_luts[gamma] = lut
        end
        local t = bb:getType()
        local bpp = (t == Blitbuffer.TYPE_BBRGB32 and 4) or (t == Blitbuffer.TYPE_BB8 and 1) or nil
        if bpp then
            local w, h, stride = bb:getWidth(), bb:getHeight(), tonumber(bb.stride)
            local data = ffi.cast("uint8_t*", bb.data)
            local channels = bpp == 4 and 3 or 1
            for row = 0, h - 1 do
                local p = data + row * stride
                for i = 0, w * bpp - 1, bpp do
                    for c = 0, channels - 1 do
                        p[i + c] = lut[p[i + c]]
                    end
                end
            end
        end
    end
    local saturation = dc.getSaturation and dc:getSaturation()
    if saturation and saturation ~= 1 and bb:getType() == Blitbuffer.TYPE_BBRGB32 then
        bb:adjustSaturation(saturation)
    end
end

--- What KOReader's Document base class expects in `_document`.
local Engine = {}
Engine.__index = Engine

function Engine:getPages()
    return self.renderer:getPageCount()
end

function Engine:getToc()
    return self.renderer:getToc()
end

function Engine:openPage(pageno)
    return setmetatable({ engine = self, pageno = pageno }, { __index = Engine.Page })
end

function Engine:close()
    self.renderer:close()
end

Engine.Page = {}

function Engine.Page:close() end

--- Draw this page, scaled to dc's zoom, into bb. (x, y) is the top-left
-- corner of bb within the whole zoomed page: bb may cover only part of it.
function Engine.Page:draw(dc, bb, x, y)
    local doc = self.engine.doc
    local full = doc:getPageDimensions(self.pageno, dc:getZoom(), 0)
    x, y = x or 0, y or 0
    local bw, bh = bb:getWidth(), bb:getHeight()
    -- Zoomed in, KOReader asks for the page in parts: draw it once for all,
    -- unless keeping it would take too much memory.
    local keep = (bw < full.w or bh < full.h) and full.w * full.h * 4 <= MAX_KEPT_PAGE_BYTES
    if not keep then doc:freePartsPage() end
    local page = keep and doc:getPartsPage(self.pageno, full.w, full.h)
        or doc:renderFullPage(self.pageno, full.w, full.h)
    if not page then
        bb:fill(Blitbuffer.COLOR_WHITE)
        return
    end
    self:blit(page, full, bb, x, y)
    if not keep then page:free() end
    adjustColors(bb, dc)
end

function Engine.Page:blit(page, full, bb, x, y)
    local bw, bh = bb:getWidth(), bb:getHeight()
    local pw, ph = page:getWidth(), page:getHeight()
    if math.abs(pw - full.w) <= 1 and math.abs(ph - full.h) <= 1 then
        bb:fill(Blitbuffer.COLOR_WHITE)
        bb:blitFrom(page, 0, 0, x, y, math.min(bw, pw - x), math.min(bh, ph - y))
    else
        -- The renderer caps page size: enlarge just the part that bb shows.
        local fx, fy = pw / full.w, ph / full.h
        local sx, sy = math.floor(x * fx), math.floor(y * fy)
        local sw = math.max(1, math.min(pw - sx, math.ceil(bw * fx)))
        local sh = math.max(1, math.min(ph - sy, math.ceil(bh * fy)))
        local crop = Blitbuffer.new(sw, sh, page:getType())
        crop:blitFrom(page, 0, 0, sx, sy, sw, sh)
        local scaled = RenderImage:scaleBlitBuffer(crop, bw, bh, true) -- frees crop
        bb:blitFrom(scaled, 0, 0, 0, 0, bw, bh)
        scaled:free()
    end
end

local FxlDocument = Document:extend{
    provider = "fixedlayout",
    provider_name = "Fixed-layout pages",
    _document = false,
}

-- Work folders of the documents open right now (they must not be swept).
FxlDocument.open_work_dirs = {}

function FxlDocument.getCacheDirs()
    local root = cacheRoot()
    return root .. "/fixed-layout", root
end

function FxlDocument.getWorkDir(file)
    local cache_dir = FxlDocument.getCacheDirs()
    return string.format("%s/work-%s", cache_dir, md5(file):sub(1, 12))
end

--- The book's choice of splitting pages that hold two pages (see
-- fxl_split.lua). Read from its settings file here, as the page count
-- depends on it and KOReader reads that before plugins start.
local function readSplitMode(file)
    local ok, mode = pcall(function()
        local DocSettings = require("docsettings")
        if not DocSettings:hasSidecarFile(file) then return end
        return DocSettings:open(file):readSetting(Split.SETTING)
    end)
    if not ok then logger.warn("fixed-layout: cannot read split setting:", mode) end
    return ok and Split.MODES[mode] and mode or Split.DEFAULT_MODE
end

--- Remember that a book could not be shown as designed, so main.lua opens
-- it reflowed next time instead of failing again.
local function markFailed(file)
    local settings = G_reader_settings:readSetting("fixed_layout", {})
    settings.failed = settings.failed or {}
    settings.failed[file] = true
    G_reader_settings:flush()
end

function FxlDocument:init()
    self:updateColorRendering()
    self.render_mode = 0
    local cache_dir = FxlDocument.getCacheDirs()
    local work_dir = FxlDocument.getWorkDir(self.file)
    local renderer, err = Renderer.open(self.file, work_dir, cache_dir)
    if not renderer then
        markFailed(self.file)
        error("fixed-layout: cannot open " .. tostring(self.file) .. ": " .. tostring(err))
    end
    local ok, init_err = pcall(function()
        self.work_dir = work_dir
        FxlDocument.open_work_dirs[work_dir] = true
        self.split_mode = readSplitMode(self.file)
        renderer = Split.wrap(renderer, self.split_mode, self:isRtl(renderer))
        self._document = setmetatable({ renderer = renderer, doc = self }, Engine)
        self.renderer = renderer
        self.page_dims = {}
        self.is_open = true
        self.info.has_pages = true
        -- The bottom settings bar, with the options in fxl_options.lua.
        self.info.configurable = true
        -- Text selection, search and the settings bar reuse KOReader's
        -- PDF code, fed with this book's own text (see getPageTextBoxes).
        self.koptinterface = FxlDocument.getKoptInterface()
        for k, v in pairs(require("fxl_options").fixed_values) do self.configurable[k] = v end
        self:_readMetadata()
    end)
    if not ok then
        FxlDocument.open_work_dirs[work_dir] = nil
        pcall(renderer.close, renderer)
        markFailed(self.file)
        error(init_err)
    end
end

function FxlDocument:isRtl(renderer)
    return (renderer or self.renderer).info.page_progression == "rtl"
end

--- Saved page numbers and positions (KOReader's last page, highlights,
-- bookmarks) follow the pages shown, which splitting changes: move those
-- saved in mode `from` to the pages shown now.
function FxlDocument:moveSavedPositions(doc_settings, from)
    local source = self.renderer.source or self.renderer
    local rtl = self:isRtl()
    local old = Split.layout(source, from, rtl)
    local new = Split.layout(source, self.split_mode, rtl)
    if Split.isIdentity(old) and Split.isIdentity(new) then return end
    local function movePage(page)
        if type(page) ~= "number" then return page end
        return (Split.fromSource(new, (Split.toSource(old, page))))
    end
    local function movePos(pos)
        if type(pos) ~= "table" or type(pos.page) ~= "number" then return pos end
        local src, x = Split.toSource(old, pos.page, pos.x)
        local moved = {}
        for k, v in pairs(pos) do moved[k] = v end
        moved.page, moved.x = Split.fromSource(new, src, x)
        return moved
    end
    local last_page = doc_settings:readSetting("last_page")
    if last_page then doc_settings:saveSetting("last_page", movePage(last_page)) end
    local annotations = doc_settings:readSetting("annotations")
    for _, item in ipairs(type(annotations) == "table" and annotations or {}) do
        if type(item.pos0) == "table" and type(item.pos1) == "table" then
            item.pos0, item.pos1 = movePos(item.pos0), movePos(item.pos1)
            if (item.pos0.page or 0) > (item.pos1.page or 0) then
                item.pos0, item.pos1 = item.pos1, item.pos0
            end
            item.page = item.pos0.page or movePage(item.page)
        else
            item.page = movePage(item.page)
        end
        if type(item.pageno) == "number" then item.pageno = item.page end
    end
end

--- Has the book pages made of two halves (whether shown split or not)?
function FxlDocument:hasHalvedPages()
    if self.has_halved_pages == nil then
        local source = self.renderer.source or self.renderer
        self.has_halved_pages = not Split.isIdentity(Split.layout(source, "auto", self:isRtl()))
    end
    return self.has_halved_pages
end

function FxlDocument:close()
    self:freePartsPage()
    local work_dir = self.work_dir
    local destroyed = Document.close(self)
    if destroyed and work_dir then
        FxlDocument.open_work_dirs[work_dir] = nil
    end
    return destroyed
end

--- Render a page to fit w x h device pixels: the page alone, or in
-- two-page view its spread. Returns a new BlitBuffer (the caller frees it) or nil.
function FxlDocument:renderFullPage(pageno, w, h, single)
    local spread = not single and self:getSpread(pageno)
    if spread and spread.right then
        return self:renderSpread(spread, w, h)
    end
    local ok, bb = pcall(self.renderer.renderPage, self.renderer, pageno, w, h)
    if not ok then
        logger.warn("fixed-layout: rendering page", pageno, "failed:", bb)
        return
    end
    return bb
end

function FxlDocument:renderSpread(spread, w, h)
    local geo = self:spreadGeometry(spread)
    local z = math.min(w / geo.w, h / geo.h)
    local out = Blitbuffer.new(w, h, Blitbuffer.TYPE_BBRGB32)
    out:fill(Blitbuffer.COLOR_WHITE)
    for page, part in pairs(geo.parts) do
        local x0 = math.floor(part.x * z + 0.5)
        local pw = math.floor((part.x + part.w) * z + 0.5) - x0
        local ok, bb = pcall(self.renderer.renderPage, self.renderer, page, pw, h)
        if ok and bb then
            out:blitFrom(bb, x0, 0, 0, 0, math.min(bb:getWidth(), w - x0), math.min(bb:getHeight(), h))
            bb:free()
        else
            logger.warn("fixed-layout: rendering page", page, "failed:", bb)
        end
    end
    return out
end

--- The whole page at w x h, kept while KOReader draws it part by part.
function FxlDocument:getPartsPage(pageno, w, h)
    local kept = self.parts_page
    local key = self:pageKey(pageno)
    if kept and kept.key == key and kept.w == w and kept.h == h then
        return kept.bb
    end
    self:freePartsPage()
    local bb = self:renderFullPage(pageno, w, h)
    if bb then
        self.parts_page = { key = key, w = w, h = h, bb = bb }
    end
    return bb
end

function FxlDocument:freePartsPage()
    if self.parts_page then
        self.parts_page.bb:free()
        self.parts_page = nil
    end
end

-- Two-page spreads ------------------------------------------------------------

--- Are pages shown in pairs now? In landscape by default ("auto"), or
-- always ("on") or never ("off"), as chosen for the book; never in
-- continuous view, where pages follow each other down the screen.
function FxlDocument:isSpreadView()
    local mode = self.spread_mode or "auto"
    if mode == "off" or self.renderer:getPageCount() < 2 then return false end
    if self.configurable.page_scroll == 1 then return false end
    if mode == "on" then return true end
    local size = CanvasContext:getSize()
    return size.w > size.h
end

--- The spread a page is shown in now, or nil when pages are shown alone.
function FxlDocument:getSpread(pageno)
    if not self:isSpreadView() then return end
    if not self.spreads then
        self.spreads, self.spread_of = Spreads.build(self.renderer.info.spine, self:isRtl())
    end
    return self.spread_of[pageno]
end

function FxlDocument:spreadGeometry(spread)
    spread.geo = spread.geo or Spreads.geometry(spread, function(p) return self.renderer:pageSize(p) end)
    return spread.geo
end

--- What page pageno shows: the same key for both pages of a spread.
function FxlDocument:pageKey(pageno)
    local spread = self:getSpread(pageno)
    if spread and spread.right then return "s" .. spread.first .. "-" .. spread.last end
    return "p" .. pageno
end

--- Page turns go spread by spread: KOReader asks these when a document
-- has "hidden flows".
function FxlDocument:hasHiddenFlows()
    return self:isSpreadView()
end

function FxlDocument:getNextPage(page)
    local spread = self:getSpread(page)
    local next_page = (spread and spread.last or page) + 1
    return next_page <= self.info.number_of_pages and next_page or 0
end

function FxlDocument:getPrevPage(page)
    if page == 0 then return self.info.number_of_pages end
    local spread = self:getSpread(page)
    local prev = (spread and spread.first or page) - 1
    if prev < 1 then return 0 end
    local prev_spread = self:getSpread(prev)
    return prev_spread and prev_spread.first or prev
end

--- First and last pages shown with pageno (the same page when alone).
function FxlDocument:getShownPages(pageno)
    local spread = self:getSpread(pageno)
    if spread then return spread.first, spread.last end
    return pageno, pageno
end

-- Text ---------------------------------------------------------------------
--
-- Positions on a page come in two kinds. Those KOReader takes from the
-- screen are in what the page shows (its spread, in two-page view).
-- Those this document returns, which KOReader saves with highlights, are
-- marked fxl = true and are in their own page's units, so highlights stay
-- in place whether pages are shown alone or in pairs.

--- KOReader's PDF search helpers, reading this book's text.
local kopt_proxy
function FxlDocument.getKoptInterface()
    if not kopt_proxy then
        local KoptInterface = require("document/koptinterface")
        kopt_proxy = setmetatable({}, { __index = KoptInterface })
        function kopt_proxy:getTextBoxes(doc, pageno)
            return doc:getPageTextBoxes(pageno)
        end
        function kopt_proxy:nativeToPageRectTransform(doc, pageno, rect)
            return doc:toShownRect(pageno, rect)
        end
    end
    return kopt_proxy
end

--- Lines of words of one page, in its own units (see Renderer:getPageText).
function FxlDocument:getOwnText(pageno)
    local size = CanvasContext:getSize()
    local ok, lines = pcall(self.renderer.getPageText, self.renderer, pageno, size.w, size.h)
    if not ok then
        logger.warn("fixed-layout: text of page", pageno, "failed:", lines)
        return {}
    end
    return lines or {}
end

--- Lines of words of what pageno shows (both pages of a spread, in
-- reading order), in its units. Each word knows its page.
function FxlDocument:getShownText(pageno)
    local spread = self:getSpread(pageno)
    if not (spread and spread.right) then
        local lines = self:getOwnText(pageno)
        for _, line in ipairs(lines) do
            for _, w in ipairs(line) do w.page = pageno end
        end
        return lines
    end
    local key = spread.first .. "-" .. spread.last
    self.shown_text = self.shown_text or {}
    if self.shown_text[key] then return self.shown_text[key] end
    local geo = self:spreadGeometry(spread)
    local lines = {}
    for page = spread.first, spread.last do
        local part = geo.parts[page]
        for _, line in ipairs(self:getOwnText(page)) do
            local moved = { x0 = part.x + line.x0 * part.s, y0 = line.y0 * part.s,
                x1 = part.x + line.x1 * part.s, y1 = line.y1 * part.s, axis = line.axis }
            for j, w in ipairs(line) do
                moved[j] = { word = w.word, page = page, axis = w.axis,
                    x0 = part.x + w.x0 * part.s, y0 = w.y0 * part.s,
                    x1 = part.x + w.x1 * part.s, y1 = w.y1 * part.s }
            end
            lines[#lines + 1] = moved
        end
    end
    self.shown_text[key] = lines
    return lines
end

--- A rect in page pageno's own units, in what pageno shows.
function FxlDocument:toShownRect(pageno, rect)
    local spread = self:getSpread(pageno)
    if not (spread and spread.right) then return rect end
    local part = self:spreadGeometry(spread).parts[pageno]
    return Geom:new{ x = part.x + rect.x * part.s, y = rect.y * part.s, w = rect.w * part.s, h = rect.h * part.s }
end

--- A position (either kind) as page and point in that page's own units.
function FxlDocument:toOwnPosition(pos, shown_page)
    local page = pos.page or shown_page
    if pos.fxl then return page, pos.x, pos.y end
    local spread = self:getSpread(page)
    if not (spread and spread.right) then return page, pos.x, pos.y end
    local geo = self:spreadGeometry(spread)
    local best, best_d
    for p, part in pairs(geo.parts) do
        local d = 0
        if pos.x < part.x then d = part.x - pos.x elseif pos.x > part.x + part.w then d = pos.x - part.x - part.w end
        if not best_d or d < best_d then best, best_d = p, d end
    end
    local part = geo.parts[best]
    return best, (pos.x - part.x) / part.s, pos.y / part.s
end

--- Where a position falls in shown_page's text: line and word indices.
-- A position on a page before (after) those shown means the start (end).
local function boxDistance(w, x, y)
    local dx = x < w.x0 and w.x0 - x or (x > w.x1 and x - w.x1 or 0)
    local dy = y < w.y0 and w.y0 - y or (y > w.y1 and y - w.y1 or 0)
    return dx * dx + dy * dy
end

function FxlDocument:locate(lines, shown_page, pos)
    if #lines == 0 then return end
    local x, y = pos.x, pos.y
    if pos.fxl then
        local first, last = self:getShownPages(shown_page)
        if pos.page < first then return 1, 1 end
        if pos.page > last then return #lines, #lines[#lines] end
        local spread = self:getSpread(shown_page)
        if spread and spread.right then
            local part = self:spreadGeometry(spread).parts[pos.page]
            x, y = part.x + x * part.s, y * part.s
        end
    end
    local bi, bj, best
    for i, line in ipairs(lines) do
        for j, w in ipairs(line) do
            local d = boxDistance(w, x, y)
            if not best or d < best then best, bi, bj = d, i, j end
        end
    end
    return bi, bj
end

--- A word's box, as thick as its line (highlights look even).
local function wordBox(line, w)
    if w.axis == "ttb" then
        return Geom:new{ x = line.x0, y = w.y0, w = line.x1 - line.x0, h = w.y1 - w.y0 }
    end
    return Geom:new{ x = w.x0, y = line.y0, w = w.x1 - w.x0, h = line.y1 - line.y0 }
end

local function isCJK(cp) return cp and Text.isCJK(cp) end

--- Text and boxes (one per line) from word (i0, j0) to word (i1, j1).
local function selectWords(lines, i0, j0, i1, j1)
    if i1 < i0 or (i1 == i0 and j1 < j0) then
        i0, j0, i1, j1 = i1, j1, i0, j0
    end
    local text, boxes = {}, {}
    local prev
    for i = i0, i1 do
        local line = lines[i]
        local ja, jb = i == i0 and j0 or 1, i == i1 and j1 or #line
        local box
        for j = ja, jb do
            local w = line[j]
            if prev then
                if j == ja and (prev:sub(-1) == "-" or prev:sub(-2) == "\u{00AD}") then
                    -- hyphenated at the end of the line before
                    text[#text] = prev:sub(-1) == "-" and prev:sub(1, -2) or prev:sub(1, -3)
                elseif not (isCJK(Text.lastCp(prev)) and isCJK(Text.firstCp(w.word))) then
                    text[#text + 1] = " "
                end
            end
            text[#text + 1] = w.word
            prev = w.word
            local wb = wordBox(line, w)
            box = box and box:combine(wb) or wb
        end
        if box then boxes[#boxes + 1] = box end
    end
    return table.concat(text), boxes, lines[i0][j0], lines[i1][j1]
end

--- A word as a saved position: its centre, in its page's own units.
function FxlDocument:ownPosition(shown_page, w)
    local x, y = (w.x0 + w.x1) / 2, (w.y0 + w.y1) / 2
    local page = w.page or shown_page
    local spread = self:getSpread(shown_page)
    if spread and spread.right then
        local part = self:spreadGeometry(spread).parts[page]
        x, y = (x - part.x) / part.s, y / part.s
    end
    return { page = page, x = x, y = y, fxl = true }
end

function FxlDocument:getPageTextBoxes(pageno)
    return self:getShownText(pageno)
end

function FxlDocument:getTextBoxes(pageno)
    return self:getShownText(pageno)
end

function FxlDocument:getPageText(pageno)
    return self:getShownText(pageno)
end

function FxlDocument:getWordFromPosition(pos)
    local lines = self:getShownText(pos.page)
    local i, j = self:locate(lines, pos.page, pos)
    if not i then return end
    self.koptinterface.last_text_boxes = lines -- for getSelectedWordContext
    local box = wordBox(lines[i], lines[i][j])
    return { word = lines[i][j].word, pbox = box, sbox = box, pos = pos }
end

function FxlDocument:getTextFromPositions(pos0, pos1)
    pos1 = pos1 or pos0
    local shown_page = pos0.page or pos1.page
    local lines = self:getShownText(shown_page)
    local i0, j0 = self:locate(lines, shown_page, pos0)
    local i1, j1 = self:locate(lines, shown_page, pos1)
    if not (i0 and i1) then return end
    local text, boxes, first, last = selectWords(lines, i0, j0, i1, j1)
    return {
        text = text,
        pboxes = boxes,
        sboxes = boxes,
        pos0 = self:ownPosition(shown_page, first),
        pos1 = self:ownPosition(shown_page, last),
    }
end

function FxlDocument:getPageBoxesFromPositions(pageno, pos0, pos1)
    if not (pos0 and pos1) then return end
    local lines = self:getShownText(pageno)
    local i0, j0 = self:locate(lines, pageno, pos0)
    local i1, j1 = self:locate(lines, pageno, pos1)
    if not (i0 and i1) then return end
    local _, boxes = selectWords(lines, i0, j0, i1, j1)
    return boxes
end

--- 1 if pos1 comes before pos2, -1 if after, 0 if at the same word.
function FxlDocument:comparePositions(pos1, pos2)
    local p1, x1, y1 = self:toOwnPosition(pos1)
    local p2, x2, y2 = self:toOwnPosition(pos2)
    if p1 ~= p2 then return p1 < p2 and 1 or -1 end
    local lines = self:getOwnText(p1)
    local i1, j1 = self:locate(lines, p1, { x = x1, y = y1, page = p1, fxl = true })
    local i2, j2 = self:locate(lines, p1, { x = x2, y = y2, page = p1, fxl = true })
    if not (i1 and i2) or (i1 == i2 and j1 == j2) then return 0 end
    return (i1 < i2 or (i1 == i2 and j1 < j2)) and 1 or -1
end

function FxlDocument:nativeToPageRectTransform(pageno, rect)
    return rect
end

function FxlDocument:getSelectedWordContext(word, nb_words, pos)
    return self.koptinterface:getSelectedWordContext(word, nb_words, pos)
end

--- Search reads each page's own text, so a spread's pages aren't searched
-- twice; matches are given in what their page shows.
function FxlDocument:ownTextView()
    if not self.own_text_view then
        local doc = self
        self.own_text_view = setmetatable({
            getPageTextBoxes = function(_, pageno) return doc:getOwnText(pageno) end,
        }, { __index = self })
    end
    return self.own_text_view
end

function FxlDocument:findText(pattern, origin, reverse, case_insensitive, page)
    return self.koptinterface:findText(self:ownTextView(), pattern, origin, reverse, case_insensitive, page)
end

function FxlDocument:findAllText(pattern, case_insensitive, nb_context_words, max_hits)
    local res = self.koptinterface:findAllText(self:ownTextView(), pattern, case_insensitive, nb_context_words, max_hits)
    for _, item in ipairs(res or {}) do
        for k, box in ipairs(item.boxes) do
            item.boxes[k] = self:toShownRect(item.start, Geom:new(box))
        end
    end
    return res
end

-- Comic panel detection (double-tap zoom on a region) needs the PDF engine.
function FxlDocument:getPageBlock()
    return nil
end

--- Forget what depends on whether pages are shown in pairs (after the
-- screen turns, or the two-page setting changes).
function FxlDocument:resetShownPages()
    self.page_dims = {}
    self.shown_text = nil
    self:freePartsPage()
    self:resetTileCacheValidity()
end

function FxlDocument:getNativePageDimensions(pageno)
    local key = self:pageKey(pageno)
    local dims = self.page_dims[key]
    if not dims then
        local spread = self:getSpread(pageno)
        if spread and spread.right then
            local geo = self:spreadGeometry(spread)
            dims = Geom:new{ w = geo.w, h = geo.h }
        else
            local w, h = self.renderer:pageSize(pageno)
            dims = Geom:new{ w = w, h = h }
        end
        self.page_dims[key] = dims
    end
    return dims:copy()
end

function FxlDocument:getUsedBBox(pageno)
    local dims = self:getNativePageDimensions(pageno)
    return { x0 = 0, y0 = 0, x1 = dims.w, y1 = dims.h }
end

function FxlDocument:getDocumentProps()
    local info = self.renderer.info
    return { title = info.title, authors = info.authors, language = info.language }
end

function FxlDocument:getCoverPageImage()
    local size = CanvasContext:getSize()
    return self:renderFullPage(1, size.w, size.h, true)
end

-- Keep our pages apart from any other engine's rendering of the same file,
-- and both pages of a spread share one rendering.
function FxlDocument:getFullPageHash(pageno, ...)
    local spread = self:getSpread(pageno)
    local shown = spread and spread.right and spread.first or pageno
    return "fxl" .. RENDER_VERSION .. self.split_mode .. "|" .. self:pageKey(pageno) .. "|" .. Document.getFullPageHash(self, shown, ...)
end

function FxlDocument:getPagePartHash(pageno, ...)
    local spread = self:getSpread(pageno)
    local shown = spread and spread.right and spread.first or pageno
    return "fxl" .. RENDER_VERSION .. self.split_mode .. "|" .. self:pageKey(pageno) .. "|" .. Document.getPagePartHash(self, shown, ...)
end

-- Rendered pages stay in memory only: KOReader would otherwise save the
-- last page shown to its disk cache when the book closes.
function FxlDocument:renderPage(...)
    local tile = Document.renderPage(self, ...)
    if tile then tile.persistent = false end
    return tile
end

--- Prepare the next page in advance: in two-page view, the next spread
-- (the page after this one is usually on screen already).
function FxlDocument:hintPage(pageno, ...)
    local spread = self:getSpread(pageno)
    if spread and spread.first < pageno then
        pageno = spread.last + 1
        if pageno > self.info.number_of_pages then return end
    end
    return Document.hintPage(self, pageno, ...)
end

return FxlDocument
