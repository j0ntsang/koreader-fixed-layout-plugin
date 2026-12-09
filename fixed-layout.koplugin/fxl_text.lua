--[[--
Script support for the fixed-layout renderer: which characters need
shaping (Arabic, Hebrew, Indic...), their direction, where lines may break
in Chinese and Japanese, which characters stay upright in vertical text,
fallback fonts for characters a book's font lacks, and shaping through
KOReader's HarfBuzz/FriBiDi module (libkoreader-xtext).

No UI dependencies, so it can run headless.

@module koplugin.FixedLayout.Text
--]]

local FontList = require("fontlist")
local logger = require("logger")

local Text = {}

local function inRanges(cp, ranges)
    for i = 1, #ranges, 2 do
        if cp < ranges[i] then return false end
        if cp <= ranges[i + 1] then return true end
    end
    return false
end

-- Sorted { first, last, first, last... } code point ranges.
local RTL = {
    0x0590, 0x08FF,   -- Hebrew, Arabic, Syriac, Thaana, NKo, Samaritan, Mandaic...
    0xFB1D, 0xFDFF,   -- Hebrew and Arabic presentation forms
    0xFE70, 0xFEFF,
    0x10800, 0x10FFF,
    0x1E800, 0x1EFFF,
}

-- Scripts whose glyphs depend on their neighbours, or that combine marks:
-- drawn through HarfBuzz rather than one glyph per character.
local SHAPED = {
    0x0300, 0x036F,   -- combining diacritics
    0x0483, 0x0489,
    0x0590, 0x08FF,
    0x0900, 0x0DFF,   -- Indic scripts
    0x0E00, 0x0FFF,   -- Thai, Lao, Tibetan
    0x1000, 0x109F,   -- Myanmar
    0x1100, 0x11FF,   -- Hangul jamo
    0x1700, 0x18AF,   -- Philippine scripts, Khmer, Mongolian
    0x1900, 0x1CFF,   -- Limbu, Tai, Buginese, Balinese, Sundanese, Vedic...
    0x1DC0, 0x1DFF,
    0x200C, 0x200F,   -- joiners, direction marks
    0x20D0, 0x20FF,
    0xA800, 0xABFF,   -- Syloti Nagri ... Meetei Mayek
    0xFB1D, 0xFDFF,
    0xFE00, 0xFE0F,   -- variation selectors
    0xFE20, 0xFE2F,
    0xFE70, 0xFEFF,
    0x10800, 0x10FFF,
    0x11000, 0x11FFF, -- Brahmi and other historic Indic
    0x1E800, 0x1EFFF,
    0xE0100, 0xE01EF,
}

-- Chinese, Japanese and Korean: lines may break between any two
-- characters, and they stay upright in vertical text.
local CJK = {
    0x1100, 0x11FF,
    0x2E80, 0x2FDF,   -- radicals
    0x2FF0, 0x303F,   -- ideographic description, CJK symbols and punctuation
    0x3040, 0x33FF,   -- kana, bopomofo, hangul compatibility, enclosed, compatibility
    0x3400, 0x4DBF,
    0x4E00, 0x9FFF,
    0xA960, 0xA97F,
    0xAC00, 0xD7FF,   -- hangul syllables
    0xF900, 0xFAFF,
    0xFE10, 0xFE1F,   -- vertical forms
    0xFE30, 0xFE4F,
    0xFF00, 0xFFEF,   -- fullwidth and halfwidth forms
    0x1F200, 0x1F2FF,
    0x20000, 0x3FFFF,
}

-- Japanese/Chinese line-breaking rules (kinsoku): never at the start of a line...
local NO_BREAK_BEFORE = {}
for _, cp in ipairs({
    0x21, 0x29, 0x2C, 0x2E, 0x3A, 0x3B, 0x3F, 0x5D, 0x7D, 0xBB,
    0x2019, 0x201D, 0x2026, 0x2025, 0x203A, 0x2030,
    0x3001, 0x3002, 0x3005, 0x3009, 0x300B, 0x300D, 0x300F, 0x3011, 0x3015, 0x3017, 0x3019, 0x301B,
    0x301C, 0x301E, 0x301F, 0x303B,
    0x3041, 0x3043, 0x3045, 0x3047, 0x3049, 0x3063, 0x3083, 0x3085, 0x3087, 0x308E, 0x3095, 0x3096,
    0x309B, 0x309C, 0x309D, 0x309E,
    0x30A1, 0x30A3, 0x30A5, 0x30A7, 0x30A9, 0x30C3, 0x30E3, 0x30E5, 0x30E7, 0x30EE, 0x30F5, 0x30F6,
    0x30FB, 0x30FC, 0x30FD, 0x30FE,
    0xFF01, 0xFF09, 0xFF0C, 0xFF0E, 0xFF1A, 0xFF1B, 0xFF1F, 0xFF3D, 0xFF5D, 0xFF60, 0xFF61, 0xFF63, 0xFF64,
}) do NO_BREAK_BEFORE[cp] = true end
-- ...and never at the end of one.
local NO_BREAK_AFTER = {}
for _, cp in ipairs({
    0x28, 0x5B, 0x7B, 0xAB, 0x2018, 0x201C, 0x2039,
    0x3008, 0x300A, 0x300C, 0x300E, 0x3010, 0x3014, 0x3016, 0x3018, 0x301A, 0x301D,
    0xFF08, 0xFF3B, 0xFF5B, 0xFF5F, 0xFF62,
}) do NO_BREAK_AFTER[cp] = true end

-- Punctuation that has a different glyph in vertical text (OpenType 'vert').
local VERTICAL_FORMS = {
    0x2014, 0x2015, 0x2025, 0x2026,
    0x3001, 0x3002, 0x3008, 0x3011, 0x3014, 0x301F, 0x30A0, 0x30A0, 0x30FC, 0x30FC,
    0xFE30, 0xFE4F,
    0xFF01, 0xFF65,
}

local function isLatinLetter(cp)
    return (cp >= 0x41 and cp <= 0x5A) or (cp >= 0x61 and cp <= 0x7A)
end

--- "rtl", "ltr", "num" (digits: left-to-right, but they don't set a
-- paragraph's direction) or nil (neutral: punctuation, symbols, spaces).
function Text.direction(cp)
    if cp < 0x80 then
        if isLatinLetter(cp) then return "ltr" end
        if cp >= 0x30 and cp <= 0x39 then return "num" end
        return nil
    end
    if inRanges(cp, RTL) then
        if cp >= 0x0660 and cp <= 0x0669 then return "num" end -- Arabic-Indic digits
        if cp >= 0x06F0 and cp <= 0x06F9 then return "num" end
        return "rtl"
    end
    if cp == 0xD7 or cp == 0xF7 or (cp >= 0x2000 and cp <= 0x2BFF) or (cp >= 0x3000 and cp <= 0x303F)
            or (cp >= 0xFE10 and cp <= 0xFE6F) or (cp >= 0xFF01 and cp <= 0xFF20) then
        return nil
    end
    if cp >= 0xFF10 and cp <= 0xFF19 then return "num" end
    if cp < 0xC0 then return nil end
    return "ltr"
end

--- First strong direction of a list of code points ("rtl", "ltr"), or nil.
function Text.wordDirection(cps)
    local has_num = false
    for _, cp in ipairs(cps) do
        local d = Text.direction(cp)
        if d == "rtl" or d == "ltr" then return d end
        if d == "num" then has_num = true end
    end
    return has_num and "num" or nil
end

function Text.needsShaping(cp)
    return cp >= 0x0300 and inRanges(cp, SHAPED)
end

function Text.isCJK(cp)
    return cp >= 0x1100 and inRanges(cp, CJK)
end

function Text.noBreakBefore(cp) return NO_BREAK_BEFORE[cp] == true end
function Text.noBreakAfter(cp) return NO_BREAK_AFTER[cp] == true end

function Text.hasVerticalForm(cp)
    return cp >= 0x2014 and inRanges(cp, VERTICAL_FORMS)
end

--- UTF-8 string of a list of code points.
function Text.encode(cps, i, j)
    local out = {}
    for n = i or 1, j or #cps do
        local cp = cps[n]
        if cp < 0x80 then
            out[#out + 1] = string.char(cp)
        elseif cp < 0x800 then
            out[#out + 1] = string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
        elseif cp < 0x10000 then
            out[#out + 1] = string.char(0xE0 + math.floor(cp / 0x1000), 0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
        else
            out[#out + 1] = string.char(0xF0 + math.floor(cp / 0x40000), 0x80 + math.floor(cp / 0x1000) % 0x40,
                0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
        end
    end
    return table.concat(out)
end

local function decode(ch)
    if not ch or ch == "" then return end
    local b1 = ch:byte(1)
    if b1 < 0x80 then return b1 end
    if b1 < 0xE0 then return (b1 % 0x20) * 0x40 + (ch:byte(2) or 0x80) % 0x40 end
    if b1 < 0xF0 then
        return (b1 % 0x10) * 0x1000 + ((ch:byte(2) or 0x80) % 0x40) * 0x40 + (ch:byte(3) or 0x80) % 0x40
    end
    return (b1 % 0x08) * 0x40000 + ((ch:byte(2) or 0x80) % 0x40) * 0x1000
        + ((ch:byte(3) or 0x80) % 0x40) * 0x40 + (ch:byte(4) or 0x80) % 0x40
end

--- First and last code points of a UTF-8 string.
function Text.firstCp(s)
    return decode(s:match("^[%z\1-\127\194-\244][\128-\191]*"))
end

function Text.lastCp(s)
    return decode(s:match("[%z\1-\127\194-\244][\128-\191]*$"))
end

-- Fallback fonts ---------------------------------------------------------------

local fallback_paths
--- Paths of KOReader's fallback fonts (the same list as its own UI uses,
-- including any the user added), in order.
function Text.fallbackPaths()
    if fallback_paths then return fallback_paths end
    fallback_paths = {}
    local ok, Font = pcall(require, "ui/font")
    local names = ok and Font.fallbacks or {
        "NotoSans-Regular.ttf", "NotoSansCJKsc-Regular.otf", "NotoSansArabicUI-Regular.ttf",
        "NotoSansDevanagariUI-Regular.ttf", "NotoSansBengaliUI-Regular.ttf",
        "freefont/FreeSans.ttf", "freefont/FreeSerif.ttf",
    }
    local by_name = {}
    local ok_list, list = pcall(FontList.getFontList, FontList)
    if ok_list and list then
        for _, path in ipairs(list) do
            by_name[path:match("([^/]+)$")] = by_name[path:match("([^/]+)$")] or path
        end
    end
    for _, name in ipairs(names) do
        local path = by_name[name:match("([^/]+)$")]
        if path then table.insert(fallback_paths, path) end
    end
    return fallback_paths
end

-- Shaping -------------------------------------------------------------------------

local xtext
local function getXText()
    if xtext == nil then
        local ok, mod = pcall(require, "libs/libkoreader-xtext")
        xtext = ok and mod or false
        if not ok then logger.warn("fixed-layout: no text shaping available:", mod) end
    end
    return xtext or nil
end

--- Shape one word with HarfBuzz (through xtext). face must offer
-- getFallbackFont(num), as Renderer:getFace's faces do. Returns a list of
-- glyphs in visual order { face, index, adv, xo, yo } (device px) and the
-- total advance, or nil if shaping isn't available.
function Text.shape(face, utf8, rtl, lang)
    local xt_mod = getXText()
    if not xt_mod or not face then return end
    local ok, xt = pcall(xt_mod.new, utf8, face, false, rtl and true or false, lang)
    if not ok or not xt then return end
    xt:measure()
    local n = #xt
    if n == 0 then return {}, 0 end
    local shaped = xt:shapeLine(1, n)
    local glyphs, width = {}, 0
    for i, g in ipairs(shaped) do
        local gface = face.getFallbackFont(g.font_num) or face
        glyphs[i] = { face = gface, index = g.glyph, adv = g.x_advance, xo = g.x_offset, yo = g.y_offset }
        width = width + g.x_advance
    end
    return glyphs, width
end

--- Glyph index of the vertical form of cp in face (OpenType 'vert'), or nil.
function Text.verticalGlyph(face, cp)
    face.vert_cache = face.vert_cache or {}
    local cached = face.vert_cache[cp]
    if cached ~= nil then return cached or nil end
    local result = false
    local xt_mod = getXText()
    if xt_mod and face.ftsize:hasGlyph(cp) then
        local vface = setmetatable({ hb_features = { "+vert", "+vrt2" }, hash = face.hash .. "|vert" }, { __index = face })
        vface.getFallbackFont = function(num) return (not num or num == 0) and vface or false end
        local ok, xt = pcall(xt_mod.new, Text.encode({ cp }), vface, false, false, "ja")
        if ok and xt then
            xt:measure()
            -- (the same glyph as usual when there is no vertical form)
            local shaped = xt:shapeLine(1, #xt)
            if shaped[1] and shaped[1].glyph ~= 0 then
                result = shaped[1].glyph
            end
        end
    end
    face.vert_cache[cp] = result
    return result or nil
end

return Text
