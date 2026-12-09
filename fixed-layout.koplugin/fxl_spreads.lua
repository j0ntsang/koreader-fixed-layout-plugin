--[[--
Two-page spreads for fixed-layout books: which pages are shown side by
side, and where each sits in the spread.

Pages pair up as the book says (page-spread-left / page-spread-right, and
the spine's page-progression-direction for right-to-left books). Without
those hints the first page (the cover) is shown alone and the following
pages in pairs, as reading apps do.

@module koplugin.FixedLayout.Spreads
--]]

local Spreads = {}

local function sideOf(item)
    local p = (item.properties or ""):lower()
    if p:find("spread%-center") or p:find("spread%-none") then return "center" end
    if p:find("page%-spread%-left") then return "left" end
    if p:find("page%-spread%-right") then return "right" end
end

--- Pair up the pages of a spine. Returns a list of spreads and a table
-- page -> spread. A spread is { first, last, left, right } (first/last in
-- reading order, left/right on screen); a page shown alone has first == last.
function Spreads.build(spine, rtl)
    local first_side = rtl and "right" or "left"   -- the side read first
    local second_side = rtl and "left" or "right"
    local list, of = {}, {}
    local n = #spine
    local i = 1
    while i <= n do
        local s1 = sideOf(spine[i])
        local pair = false
        if i < n and s1 ~= "center" and s1 ~= second_side and (s1 == first_side or i > 1) then
            local s2 = sideOf(spine[i + 1])
            pair = s2 ~= "center" and s2 ~= first_side
        end
        local spread
        if pair then
            spread = { first = i, last = i + 1 }
            if rtl then
                spread.left, spread.right = i + 1, i
            else
                spread.left, spread.right = i, i + 1
            end
        else
            spread = { first = i, last = i, left = i }
        end
        list[#list + 1] = spread
        for p = spread.first, spread.last do of[p] = spread end
        i = spread.last + 1
    end
    return list, of
end

--- Where the pages of a spread sit: { w, h, parts = { [page] = { x, s } } },
-- in the left page's units; the right page is scaled to the same height.
-- size(page) returns a page's width and height.
function Spreads.geometry(spread, size)
    local lw, lh = size(spread.left)
    local geo = { w = lw, h = lh, parts = { [spread.left] = { x = 0, s = 1, w = lw, h = lh } } }
    if spread.right then
        local rw, rh = size(spread.right)
        local s = rh > 0 and lh / rh or 1
        geo.parts[spread.right] = { x = lw, s = s, w = rw * s, h = lh }
        geo.w = lw + rw * s
    end
    return geo
end

return Spreads
