--[[--
Fixed-layout books for KOReader (fixed-layout.koplugin).

Fixed-layout ("pre-paginated") EPUBs position every word and picture with
CSS absolute positioning and transforms. KOReader's EPUB engines reflow
text and ignore those, so such books come out as huge clipped words,
stacked images and blank pages.

When one is opened, this plugin offers to render its pages once (see
fxl_render.lua) into a CBZ kept in KOReader's cache folder, and opens that
instead. The original EPUB file is left untouched.

Safety: every entry point runs under xpcall so a bug can't take KOReader
down; the plugin only ever writes or deletes inside <data>/cache/fixed-layout;
a render that never finished (e.g. KOReader killed for lack of memory) is
remembered and never retried automatically, so it can't cause a crash loop
at startup.

@module koplugin.FixedLayout
--]]

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local InfoMessage = require("ui/widget/infomessage")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local md5 = require("ffi/sha2").md5
local util = require("util")
local _ = require("gettext")
local T = ffiutil.template

local Renderer = require("fxl_render")

-- Bump when rendering changes, so stale cached copies are re-rendered.
local RENDER_VERSION = 2
local SETTINGS_KEY = "fixed_layout"
-- Set (and flushed to disk) while a render runs; still set at next start
-- means the render died (out of memory, power off...).
local IN_PROGRESS_KEY = "fixed_layout_in_progress"

local FixedLayout = WidgetContainer:extend{
    name = "fixed-layout",
    is_doc_only = false,
}

local function isEpub(file)
    local lower = type(file) == "string" and file:lower()
    return lower and (lower:match("%.epub$") or lower:match("%.epub3$") or lower:match("%.kepub$")) and true or false
end

--- Wrap a callback so that any error is logged and reported, instead of
-- reaching KOReader's main loop (where it would crash KOReader).
local function guard(name, fn)
    return function(...)
        local ok, err = xpcall(fn, debug.traceback, ...)
        if not ok then
            logger.err("fixed-layout:", name, "failed:", err)
            pcall(function()
                UIManager:show(InfoMessage:new{
                    text = _("Fixed-layout books: an unexpected error occurred. Nothing was changed."),
                })
            end)
        end
    end
end

function FixedLayout:init()
    self.settings = G_reader_settings:readSetting(SETTINGS_KEY, { mode = "ask", failed = {} })
    self.settings.failed = self.settings.failed or {}
    local data_dir = DataStorage:getDataDir()
    if data_dir:sub(1, 1) ~= "/" then
        data_dir = (lfs.currentdir() or "") .. "/" .. data_dir:gsub("^%./", "")
    end
    self.cache_root = data_dir .. "/cache"
    self.cache_dir = self.cache_root .. "/fixed-layout"

    -- Once per KOReader run (plugins are re-instantiated for every book and
    -- for the file manager, while a render may be going on): a render still
    -- marked in progress at startup did not finish in a previous run (killed
    -- for lack of memory, power loss...). Never retry it automatically, and
    -- remove its leftovers.
    if not FixedLayout.startup_checked then
        FixedLayout.startup_checked = true
        local unfinished = G_reader_settings:readSetting(IN_PROGRESS_KEY)
        if unfinished then
            logger.warn("fixed-layout: previous rendering did not finish:", unfinished)
            self.settings.failed[unfinished] = true
            G_reader_settings:delSetting(IN_PROGRESS_KEY)
            G_reader_settings:saveSetting(SETTINGS_KEY, self.settings)
            G_reader_settings:flush()
        end
        pcall(self.removeLeftovers, self)
    end

    if self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    if self.ui.addFileDialogButtons then -- File manager
        self.ui:addFileDialogButtons("fixed-layout", function(file, is_file)
            if is_file and isEpub(file) then
                return {{
                    text = _("Render fixed-layout pages"),
                    callback = guard("file dialog", function()
                        local fc = self.ui.file_chooser
                        if fc and fc.file_dialog then UIManager:close(fc.file_dialog) end
                        self:offer(file, true)
                    end),
                }}
            end
        end)
    end
end

function FixedLayout:removeLeftovers()
    if lfs.attributes(self.cache_dir, "mode") ~= "directory" then return end
    for name in lfs.dir(self.cache_dir) do
        local path = self.cache_dir .. "/" .. name
        if name:match("^work%-%x+$") then
            Renderer.safeRemoveTree(path, self.cache_dir)
        elseif name:match("^%x+$") and lfs.attributes(path, "mode") == "directory" then
            for sub in lfs.dir(path) do
                if sub:match("%.part$") then os.remove(path .. "/" .. sub) end
            end
        end
    end
end

--- Where the rendered copy of an EPUB lives (inside KOReader's cache).
function FixedLayout:getOutputPath(file)
    local key = md5(file .. "|" .. RENDER_VERSION):sub(1, 12)
    local name = (file:match("([^/]+)$") or "book"):gsub("%.kepub%.epub$", ""):gsub("%.[^.]+$", "")
    name = name:gsub("[%c/\\:%*%?\"<>|]", "_")
    if name == "" or name:match("^%.") then name = "book" .. name end
    return string.format("%s/%s/%s.cbz", self.cache_dir, key, name:sub(1, 150)),
        string.format("%s/work-%s", self.cache_dir, key)
end

function FixedLayout:isFresh(file, cbz)
    local cbz_mtime = lfs.attributes(cbz, "modification")
    local src_mtime = lfs.attributes(file, "modification")
    return cbz_mtime and src_mtime and cbz_mtime >= src_mtime
end

--- Open the rendered copy, unless the user has moved on meanwhile.
-- from_reader: the request was made while reading the book.
function FixedLayout:openRendered(cbz, from_reader)
    local ReaderUI = require("apps/reader/readerui")
    if from_reader == nil then from_reader = self.ui.document ~= nil end
    if from_reader then
        -- The book may have been closed while we were rendering.
        if ReaderUI.instance ~= self.ui or self.ui.tearing_down or not self.ui.document then
            UIManager:show(InfoMessage:new{ text = _("Fixed-layout pages rendered."), timeout = 3 })
            return
        end
        self.ui:switchDocument(cbz)
    else
        if ReaderUI.instance then return end -- a book was opened meanwhile
        ReaderUI:showReader(cbz)
    end
end

function FixedLayout:onReaderReady()
    local doc = self.ui.document
    if not doc or not self.ui.rolling or not isEpub(doc.file) then return end
    if self.settings.mode == "never" or self.ui.doc_settings:isTrue("fixed_layout_skip") then return end
    local file = doc.file
    UIManager:nextTick(guard("open", function()
        if self.ui.document and self.ui.document.file == file then
            self:offer(file, false)
        end
    end))
end

function FixedLayout:skipButton()
    return { text = _("Don't ask for this book"), enabled = self.ui.doc_settings ~= nil,
        callback = guard("skip", function()
            UIManager:close(self.dialog)
            self.ui.doc_settings:makeTrue("fixed_layout_skip")
        end) }
end

--- Check a book and, if fixed-layout, offer (or perform) rendering.
-- explicit: requested by the user (always prompt / explain).
function FixedLayout:offer(file, explicit)
    local ok, info = pcall(Renderer.probe, file)
    if not ok or not info then
        if not ok then logger.warn("fixed-layout: probe failed:", info) end
        if explicit then UIManager:show(InfoMessage:new{ text = _("Could not read this EPUB.") }) end
        return
    end
    if not info.fixed_layout then
        if explicit then
            UIManager:show(InfoMessage:new{
                text = _("This EPUB is not fixed-layout: KOReader can already reflow it normally."),
            })
        end
        return
    end
    if info.encrypted then
        UIManager:show(InfoMessage:new{
            text = _("This fixed-layout EPUB is DRM-protected, so its pages cannot be rendered."),
        })
        return
    end
    local cbz = self:getOutputPath(file)
    if self:isFresh(file, cbz) then
        if self.settings.mode == "always" and not explicit then
            self:openRendered(cbz)
            return
        end
        self.dialog = ButtonDialog:new{
            title = _("This is a fixed-layout book. A page-image copy, laid out as designed, is ready."),
            buttons = {
                {{ text = _("Open page-image copy"), callback = guard("open copy", function()
                    UIManager:close(self.dialog)
                    self:openRendered(cbz)
                end) }},
                {{ text = _("Render again"), callback = guard("render again", function()
                    UIManager:close(self.dialog)
                    self:render(file, true)
                end) }},
                {
                    { text = _("Keep reflowed view"), callback = function() UIManager:close(self.dialog) end },
                    self:skipButton(),
                },
            },
        }
        UIManager:show(self.dialog)
        return
    end
    if self.settings.failed[file] and not explicit then
        self.dialog = ButtonDialog:new{
            title = _([[This is a fixed-layout book, but rendering it did not finish last time (KOReader may have run out of memory or been closed). It will not be retried automatically.]]),
            buttons = {
                {{ text = _("Try again"), callback = guard("retry", function()
                    UIManager:close(self.dialog)
                    self:render(file, true)
                end) }},
                {
                    { text = _("Close"), callback = function() UIManager:close(self.dialog) end },
                    self:skipButton(),
                },
            },
        }
        UIManager:show(self.dialog)
        return
    end
    if self.settings.mode == "always" and not explicit then
        self:render(file, true)
        return
    end
    self.dialog = ButtonDialog:new{
        title = T(_([[This is a fixed-layout book (%1 pages): every word and picture has a set position, which KOReader's reflowable view cannot show.

Render its pages as they were designed? This takes a moment and saves a page-image copy in KOReader's cache. The original EPUB is not changed.]]), #info.spine),
        buttons = {
            {{ text = _("Render and open"), callback = guard("render", function()
                UIManager:close(self.dialog)
                self:render(file, true)
            end) }},
            {
                { text = _("Not now"), callback = function() UIManager:close(self.dialog) end },
                self:skipButton(),
            },
        },
    }
    UIManager:show(self.dialog)
end

--- Is there room in the cache for rendering this book?
function FixedLayout:hasEnoughSpace(file)
    local size = lfs.attributes(file, "size") or 0
    -- extracted files (~ book size) + the CBZ (~ book size) + margin
    local needed = 3 * size + 32 * 1024 * 1024
    local probe_dir = lfs.attributes(self.cache_dir, "mode") == "directory" and self.cache_dir or self.cache_root
    local usage = util.diskUsage(probe_dir)
    if usage and usage.available and usage.available < needed then
        return false, needed
    end
    return true
end

--- Render all pages of a fixed-layout EPUB to a CBZ in the cache.
function FixedLayout:render(file, open_after)
    if FixedLayout.rendering then
        UIManager:show(InfoMessage:new{ text = _("A fixed-layout book is already being rendered."), timeout = 3 })
        return
    end
    local cbz, work_dir = self:getOutputPath(file)
    if not Renderer.isInside(cbz, self.cache_dir) or not Renderer.isInside(work_dir, self.cache_dir) then
        logger.err("fixed-layout: unexpected cache path", cbz, work_dir)
        return
    end
    local enough, needed = self:hasEnoughSpace(file)
    if not enough then
        UIManager:show(InfoMessage:new{
            text = T(_("Not enough free storage to render this book (about %1 needed)."), util.getFriendlySize(needed)),
        })
        return
    end
    -- Render for the screen in portrait orientation.
    local sw, sh = Device.screen:getWidth(), Device.screen:getHeight()
    local max_w, max_h = math.min(sw, sh), math.max(sw, sh)
    local grayscale = not Device:hasColorScreen()
    local from_reader = self.ui.document ~= nil

    FixedLayout.rendering = true
    self.settings.failed[file] = nil
    G_reader_settings:saveSetting(SETTINGS_KEY, self.settings)
    G_reader_settings:saveSetting(IN_PROGRESS_KEY, file)
    G_reader_settings:flush() -- on disk now, in case we are killed

    Trapper:wrap(function()
        local renderer
        local ok, result, err = xpcall(function()
            Trapper:setPausedText(_("Stop rendering this book?"), _("Stop"), _("Continue"))
            Trapper:info(_("Preparing fixed-layout book…"))
            util.makePath(cbz:match("^(.*)/"))
            local r, open_err = Renderer.open(file, work_dir, self.cache_dir)
            if not r then return nil, open_err end
            renderer = r
            return renderer:writeCbz(cbz, {
                max_w = max_w,
                max_h = max_h,
                grayscale = grayscale,
                quality = 90,
                progress = function(i, n)
                    return Trapper:info(T(_("Rendering page %1 of %2…"), i, n))
                end,
            })
        end, debug.traceback)
        if renderer then pcall(renderer.close, renderer) end
        Renderer.safeRemoveTree(work_dir, self.cache_dir)
        os.remove(cbz .. ".part")
        pcall(Trapper.setPausedText, Trapper)
        pcall(Trapper.clear, Trapper)
        FixedLayout.rendering = false
        G_reader_settings:delSetting(IN_PROGRESS_KEY)
        if not ok then
            logger.err("fixed-layout: rendering crashed:", result)
            self.settings.failed[file] = true
        end
        G_reader_settings:saveSetting(SETTINGS_KEY, self.settings)
        G_reader_settings:flush()
        if not ok or not result then
            local msg = ok and err or "internal error"
            if msg ~= "aborted" then
                logger.warn("fixed-layout: rendering failed:", msg)
                UIManager:show(InfoMessage:new{ text = T(_("Could not render this book: %1"), tostring(msg)) })
            end
            return
        end
        self:setPageViewDefaults(cbz)
        if open_after then
            self:openRendered(cbz, from_reader)
        else
            UIManager:show(InfoMessage:new{ text = _("Fixed-layout pages rendered."), timeout = 2 })
        end
    end)
end

--- Picture books read best one whole page per screen: make that the
-- default for the rendered copy (only if it has no settings yet).
function FixedLayout:setPageViewDefaults(cbz)
    pcall(function()
        local DocSettings = require("docsettings")
        if DocSettings:hasSidecarFile(cbz) then return end
        local doc_settings = DocSettings:open(cbz)
        doc_settings:saveSetting("kopt_page_scroll", 0) -- page mode, not continuous
        doc_settings:saveSetting("kopt_zoom_mode_genus", 4) -- fit full page
        doc_settings:flush()
    end)
end

function FixedLayout:getCacheSize()
    local count, bytes = 0, 0
    if lfs.attributes(self.cache_dir, "mode") ~= "directory" then return 0, 0 end
    util.findFiles(self.cache_dir, function(path, _f, attr)
        if path:match("%.cbz$") then
            count = count + 1
            bytes = bytes + (attr and attr.size or 0)
        end
    end)
    return count, bytes
end

function FixedLayout:addToMainMenu(menu_items)
    local function modeItem(text, mode)
        return {
            text = text,
            radio = true,
            checked_func = function() return self.settings.mode == mode end,
            callback = function() self.settings.mode = mode end,
        }
    end
    menu_items.fixed_layout = {
        text = _("Fixed-layout books"),
        sorting_hint = "more_tools",
        sub_item_table = {
            {
                text = _("Render this book's pages"),
                enabled_func = function()
                    return self.ui.document ~= nil and isEpub(self.ui.document.file)
                end,
                callback = guard("menu render", function() self:offer(self.ui.document.file, true) end),
                separator = true,
            },
            {
                text = _("When opening a fixed-layout EPUB"),
                sub_item_table = {
                    modeItem(_("Ask"), "ask"),
                    modeItem(_("Open the page-image copy automatically"), "always"),
                    modeItem(_("Do nothing"), "never"),
                },
            },
            {
                text_func = function()
                    local ok, count, bytes = pcall(self.getCacheSize, self)
                    if not ok then count, bytes = 0, 0 end
                    return T(_("Delete rendered copies (%1, %2)"), count, util.getFriendlySize(bytes))
                end,
                keep_menu_open = true,
                callback = guard("menu delete", function(touchmenu_instance)
                    UIManager:show(ConfirmBox:new{
                        text = _("Delete all page-image copies of fixed-layout books? They will be rendered again when needed. Your EPUB files are not affected."),
                        ok_text = _("Delete"),
                        ok_callback = guard("delete", function()
                            if FixedLayout.rendering then return end
                            Renderer.safeRemoveTree(self.cache_dir, self.cache_root)
                            touchmenu_instance:updateItems()
                        end),
                    })
                end),
            },
        },
    }
end

function FixedLayout:onFlushSettings()
    G_reader_settings:saveSetting(SETTINGS_KEY, self.settings)
end

return FixedLayout
