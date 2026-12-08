--[[--
Fixed-layout books for KOReader (fixed-layout.koplugin).

Fixed-layout ("pre-paginated") EPUBs position every word and picture with
CSS absolute positioning and transforms. KOReader's EPUB engines reflow
text and ignore those, so such books come out as huge clipped words,
stacked images and blank pages.

Installing the plugin is the user's choice, so it asks nothing: whenever a
fixed-layout EPUB is opened, KOReader is handed fxl_document.lua instead of
its reflowable engine, which renders each page (see fxl_render.lua) only
when it is displayed. Nothing is converted ahead of time or saved; the
temporary files a page needs are deleted when the book is closed. The
original EPUB file is left untouched.

Books are intercepted in ReaderUI:showReader, before any engine opens them.
The one exception is the book KOReader reopens at startup, which is opened
before plugins load: it is switched over as soon as it is ready.

Safety: every entry point runs under xpcall so a bug can't take KOReader
down; the plugin only ever writes or deletes inside <data>/cache/fixed-layout;
a book that was being shown when KOReader died (e.g. killed for lack of
memory) is remembered and opened reflowed from then on, so it can't cause a
crash loop at startup.

@module koplugin.FixedLayout
--]]

local DocSettings = require("docsettings")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local _ = require("gettext")
local T = ffiutil.template

local FxlDocument = require("fxl_document")
local Renderer = require("fxl_render")

local SETTINGS_KEY = "fixed_layout"
-- Set (and flushed to disk) while a book is shown as designed; still set at
-- next start means KOReader died meanwhile (out of memory, power off...).
local IN_PROGRESS_KEY = "fixed_layout_in_progress"
-- Per-book setting: the user chose the reflowed view for this book.
local SKIP_KEY = "fixed_layout_skip"

local FixedLayout = WidgetContainer:extend{
    name = "fixed-layout",
    is_doc_only = false,
}

-- Books already told why they are shown reflowed, this run.
local notified = {}

local function isEpub(file)
    local lower = type(file) == "string" and file:lower()
    return lower and (lower:match("%.epub$") or lower:match("%.epub3$") or lower:match("%.kepub$")) and true or false
end

local function readSettings()
    local settings = G_reader_settings:readSetting(SETTINGS_KEY, {})
    settings.failed = settings.failed or {}
    return settings
end

local function isEnabled(settings)
    return settings.mode ~= "never"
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

--- Is there room in the cache for the files a book's pages need?
local function hasEnoughSpace(file)
    local size = lfs.attributes(file, "size") or 0
    local needed = size + 16 * 1024 * 1024
    local cache_dir, cache_root = FxlDocument.getCacheDirs()
    local probe_dir = lfs.attributes(cache_dir, "mode") == "directory" and cache_dir or cache_root
    local usage = util.diskUsage(probe_dir)
    if usage and usage.available and usage.available < needed then
        return false, needed
    end
    return true
end

local function isSkipped(file, doc_settings)
    if doc_settings then return doc_settings:isTrue(SKIP_KEY) end
    return DocSettings:hasSidecarFile(file) and DocSettings:open(file):isTrue(SKIP_KEY)
end

--- How a book should be opened: "designed", or "reflowed" plus the reason,
-- one of "not_fxl", "skipped", "failed", "encrypted", "no_space", "disabled".
local function decide(file, doc_settings)
    local settings = readSettings()
    if not isEpub(file) then return "reflowed", "not_fxl" end
    if not isEnabled(settings) then return "reflowed", "disabled" end
    if isSkipped(file, doc_settings) then return "reflowed", "skipped" end
    local ok, info = pcall(Renderer.probe, file)
    if not ok or not info or not info.fixed_layout then
        if not ok then logger.warn("fixed-layout: probe failed:", info) end
        return "reflowed", "not_fxl"
    end
    if info.encrypted then return "reflowed", "encrypted" end
    if settings.failed[file] then return "reflowed", "failed" end
    if not hasEnoughSpace(file) then return "reflowed", "no_space" end
    return "designed"
end

--- Picture books read best one whole page per screen.
local function setPageViewDefaults(doc_settings)
    if not doc_settings:has("zoom_mode") and not doc_settings:has("kopt_zoom_mode_genus") then
        doc_settings:saveSetting("kopt_zoom_mode_genus", 4) -- fit full page
        return true
    end
end

--- Route fixed-layout EPUBs to FxlDocument whenever KOReader opens a book
-- without a specific engine (file browser, history, collections, links...).
local function interceptShowReader()
    local ReaderUI = require("apps/reader/readerui")
    local showReader = ReaderUI.showReader
    ReaderUI.showReader = function(reader_ui, file, provider, seamless, is_provider_forced, after_open_callback)
        if provider == nil then
            local ok, err = xpcall(function()
                if decide(file) == "designed" then
                    local doc_settings = DocSettings:open(file)
                    if setPageViewDefaults(doc_settings) then doc_settings:flush() end
                    provider, is_provider_forced = FxlDocument, true
                end
            end, debug.traceback)
            if not ok then
                logger.err("fixed-layout: choosing how to open a book failed:", err)
                provider, is_provider_forced = nil, nil
            end
        end
        return showReader(reader_ui, file, provider, seamless, is_provider_forced, after_open_callback)
    end
end

function FixedLayout:init()
    self.settings = readSettings()
    self.cache_dir = FxlDocument.getCacheDirs()

    -- Once per KOReader run (plugins are re-instantiated for every book and
    -- for the file manager).
    if not FixedLayout.started then
        FixedLayout.started = true
        -- A book still marked in progress at startup was being shown when
        -- KOReader died (out of memory, power loss...): open it reflowed
        -- from now on, and remove its leftover files.
        local unfinished = G_reader_settings:readSetting(IN_PROGRESS_KEY)
        if unfinished then
            logger.warn("fixed-layout: book was not closed normally:", unfinished)
            self.settings.failed[unfinished] = true
            G_reader_settings:delSetting(IN_PROGRESS_KEY)
            G_reader_settings:saveSetting(SETTINGS_KEY, self.settings)
            G_reader_settings:flush()
        end
        pcall(self.removeLeftovers, self)
        local ok, err = pcall(interceptShowReader)
        if not ok then logger.err("fixed-layout: cannot intercept opening books:", err) end
    end

    if self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
end

--- Delete temporary files left by a previous run, and the page-image (CBZ)
-- copies made by earlier versions of this plugin.
function FixedLayout:removeLeftovers()
    if lfs.attributes(self.cache_dir, "mode") ~= "directory" then return end
    local names = {}
    for name in lfs.dir(self.cache_dir) do
        if name ~= "." and name ~= ".." then table.insert(names, name) end
    end
    for i = 1, #names do
        local path = self.cache_dir .. "/" .. names[i]
        if not FxlDocument.open_work_dirs[path] then
            if lfs.attributes(path, "mode") == "directory" then
                Renderer.safeRemoveTree(path, self.cache_dir)
                os.remove(path)
            elseif Renderer.isInside(path, self.cache_dir) then
                os.remove(path)
            end
        end
    end
end

--- Reopen the current book as designed.
function FixedLayout:openAsDesigned(file)
    local enough, needed = hasEnoughSpace(file)
    if not enough then
        UIManager:show(InfoMessage:new{
            text = T(_("Not enough free storage to show this book as designed (about %1 needed)."), util.getFriendlySize(needed)),
        })
        return
    end
    self.settings.failed[file] = nil
    self.ui.doc_settings:delSetting(SKIP_KEY)
    setPageViewDefaults(self.ui.doc_settings)
    self.ui:switchDocument(file, true, nil, FxlDocument, true)
end

--- Back to KOReader's own (reflowable) view of the book, from now on.
function FixedLayout:openReflowed(file)
    self.ui.doc_settings:makeTrue(SKIP_KEY)
    self.ui.doc_settings:flush() -- read back from disk when the book reopens
    self.ui:switchDocument(file, true)
end

function FixedLayout:isShowingAsDesigned()
    local doc = self.ui.document
    return doc ~= nil and doc.provider == FxlDocument.provider
end

local NOTICES = {
    encrypted = _("This fixed-layout EPUB is encrypted, so its pages cannot be shown as designed."),
    failed = _("This fixed-layout book could not be shown as designed last time (it failed to open, or KOReader ran out of memory or was switched off while showing it), so it is shown reflowed. To try again: Tools → More tools → Fixed-layout books."),
    no_space = _("Not enough free storage to show this fixed-layout book as designed, so it is shown reflowed."),
}

function FixedLayout:onReaderReady()
    if self:isShowingAsDesigned() then
        G_reader_settings:saveSetting(IN_PROGRESS_KEY, self.ui.document.file)
        G_reader_settings:flush() -- on disk now, in case we are killed
        return
    end
    local doc = self.ui.document
    if not doc or not self.ui.rolling or not isEpub(doc.file) then return end
    local file = doc.file
    UIManager:nextTick(guard("open", function()
        if not self.ui.document or self.ui.document.file ~= file then return end
        local how, why = decide(file, self.ui.doc_settings)
        if how == "designed" then
            -- Only the book reopened at startup gets here: it was opened
            -- before this plugin was loaded.
            self:openAsDesigned(file)
        elseif NOTICES[why] and not notified[file] then
            notified[file] = true
            UIManager:show(InfoMessage:new{ text = NOTICES[why], timeout = 5 })
        end
    end))
end

function FixedLayout:onCloseDocument()
    if self:isShowingAsDesigned() then
        G_reader_settings:delSetting(IN_PROGRESS_KEY)
    end
end

function FixedLayout:addToMainMenu(menu_items)
    menu_items.fixed_layout = {
        text = _("Fixed-layout books"),
        sorting_hint = "more_tools",
        sub_item_table = {
            {
                text = _("Show this book as designed"),
                enabled_func = function()
                    return self.ui.document ~= nil and not self:isShowingAsDesigned() and isEpub(self.ui.document.file)
                end,
                callback = guard("menu open", function()
                    local file = self.ui.document.file
                    local ok, info = pcall(Renderer.probe, file)
                    if not ok or not info or not info.fixed_layout then
                        UIManager:show(InfoMessage:new{
                            text = _("This EPUB is not fixed-layout: KOReader can already reflow it normally."),
                        })
                    elseif info.encrypted then
                        UIManager:show(InfoMessage:new{ text = NOTICES.encrypted })
                    else
                        self:openAsDesigned(file)
                    end
                end),
            },
            {
                text = _("Show this book reflowed"),
                enabled_func = function() return self:isShowingAsDesigned() end,
                callback = guard("menu reflow", function() self:openReflowed(self.ui.document.file) end),
                separator = true,
            },
            {
                text = _("Show fixed-layout EPUBs as designed"),
                checked_func = function() return isEnabled(self.settings) end,
                callback = function()
                    self.settings.mode = isEnabled(self.settings) and "never" or nil
                end,
            },
        },
    }
end

function FixedLayout:onFlushSettings()
    G_reader_settings:saveSetting(SETTINGS_KEY, self.settings)
end

return FixedLayout
