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

local Renderer = require("fxl_render")

-- Part of every page cache key: bump when rendering changes.
local RENDER_VERSION = 3

local function cacheRoot()
    -- Absolute and free of "." segments, as Renderer.isInside requires.
    -- (On Kobo the data dir is ".", KOReader's install folder.)
    local data_dir = DataStorage:getFullDataDir() or DataStorage:getDataDir()
    if data_dir:sub(1, 1) ~= "/" then
        data_dir = (lfs.currentdir() or "") .. "/" .. data_dir:gsub("^%./", "")
    end
    return (data_dir:gsub("/%.$", ""):gsub("/+$", "")) .. "/cache"
end

--- What KOReader's Document base class expects in `_document`.
local Engine = {}
Engine.__index = Engine

function Engine:getPages()
    return self.renderer:getPageCount()
end

function Engine:getToc()
    return {}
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
    local page = doc:renderFullPage(self.pageno, full.w, full.h)
    if not page then
        bb:fill(Blitbuffer.COLOR_WHITE)
        return
    end
    x, y = x or 0, y or 0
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
        local scaled = RenderImage:scaleBlitBuffer(crop, bw, bh, true)
        bb:blitFrom(scaled, 0, 0, 0, 0, bw, bh)
        scaled:free()
    end
    page:free()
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
        self._document = setmetatable({ renderer = renderer, doc = self }, Engine)
        self.renderer = renderer
        self.page_dims = {}
        self.is_open = true
        self.info.has_pages = true
        -- No reflow, contrast or cropping options: those need a PDF engine.
        self.info.configurable = false
        -- One whole page per screen, unless the book's settings say otherwise.
        self.configurable.page_scroll = 0
        self:_readMetadata()
    end)
    if not ok then
        FxlDocument.open_work_dirs[work_dir] = nil
        pcall(renderer.close, renderer)
        markFailed(self.file)
        error(init_err)
    end
end

function FxlDocument:close()
    local work_dir = self.work_dir
    local destroyed = Document.close(self)
    if destroyed and work_dir then
        FxlDocument.open_work_dirs[work_dir] = nil
    end
    return destroyed
end

--- Render a page to fit w x h device pixels. Returns a new BlitBuffer
-- (the caller frees it) or nil.
function FxlDocument:renderFullPage(pageno, w, h)
    local ok, bb = pcall(self.renderer.renderPage, self.renderer, pageno, w, h)
    if not ok then
        logger.warn("fixed-layout: rendering page", pageno, "failed:", bb)
        return
    end
    return bb
end

function FxlDocument:getNativePageDimensions(pageno)
    local dims = self.page_dims[pageno]
    if not dims then
        local w, h = self.renderer:pageSize(pageno)
        dims = Geom:new{ w = w, h = h }
        self.page_dims[pageno] = dims
    end
    return dims:copy()
end

function FxlDocument:getUsedBBox(pageno)
    local dims = self:getNativePageDimensions(pageno)
    return { x0 = 0, y0 = 0, x1 = dims.w, y1 = dims.h }
end

function FxlDocument:getDocumentProps()
    local info = self.renderer.info
    return { title = info.title, authors = info.authors }
end

function FxlDocument:getCoverPageImage()
    local size = CanvasContext:getSize()
    return self:renderFullPage(1, size.w, size.h)
end

-- Keep our pages apart from any other engine's rendering of the same file.
function FxlDocument:getFullPageHash(...)
    return "fxl" .. RENDER_VERSION .. "|" .. Document.getFullPageHash(self, ...)
end

function FxlDocument:getPagePartHash(...)
    return "fxl" .. RENDER_VERSION .. "|" .. Document.getPagePartHash(self, ...)
end

-- Rendered pages stay in memory only: KOReader would otherwise save the
-- last page shown to its disk cache when the book closes.
function FxlDocument:renderPage(...)
    local tile = Document.renderPage(self, ...)
    if tile then tile.persistent = false end
    return tile
end

return FxlDocument
