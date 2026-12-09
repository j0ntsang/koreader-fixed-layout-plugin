--[[--
The bottom settings bar for fixed-layout books: the subset of KOReader's
PDF options that make sense for pages drawn as designed (rotation, page
fit and zoom, page or continuous view, contrast and colour). Reflow, font,
crop and OCR options are left out: they need KOReader's PDF engine.

Settings keep the "kopt" prefix, as KOReader's zoom and view modules read
those names directly.

@module koplugin.FixedLayout.Options
--]]

local KoptOptions = require("ui/data/koptoptions")

local KEEP = {
    rotation_mode = true,
    -- page fit / zoom panel
    zoom_overlap_h = true, zoom_overlap_v = true, zoom_mode_type = true, zoom_range_number = true,
    zoom_factor = true, zoom_mode_genus = true, zoom_direction = true,
    -- page view panel
    page_scroll = true, page_gap_height = true,
    -- contrast panel
    contrast = true, saturation = true, hw_dithering = true, sw_dithering = true,
}

-- Picture books read best one page at a time.
local DEFAULTS = {
    page_scroll = 0,
}

local function shallowCopy(t)
    local c = {}
    for k, v in pairs(t) do c[k] = v end
    return c
end

local Options = { prefix = KoptOptions.prefix }
for _, panel in ipairs(KoptOptions) do
    local options = {}
    for _, option in ipairs(panel.options) do
        if KEEP[option.name] then
            if DEFAULTS[option.name] ~= nil then
                option = shallowCopy(option)
                option.default_value = DEFAULTS[option.name]
            end
            table.insert(options, option)
        end
    end
    if #options > 0 then
        local copy = shallowCopy(panel)
        copy.options = options
        table.insert(Options, copy)
    end
end

--- Values KOReader's paged modules read even though they have no option here.
Options.fixed_values = {
    text_wrap = 0,          -- not reflowed (enables the zoom options)
    writing_direction = 0,
    page_margin = 0,
    trim_page = 0,          -- no cropping
}

--- Switch a reader's settings bar to these options (before its settings are read).
-- If anything fails, the reader keeps KOReader's own PDF options.
function Options.apply(config)
    local configurable = config.configurable
    local ok, err = pcall(function()
        configurable:loadDefaults(Options)
        for k, v in pairs(Options.fixed_values) do
            configurable[k] = v
        end
    end)
    if not ok then
        configurable:loadDefaults(config.options) -- back to what ReaderConfig set up
        for k, v in pairs(Options.fixed_values) do configurable[k] = v end
        error(err)
    end
    config.options = Options
end

return Options
