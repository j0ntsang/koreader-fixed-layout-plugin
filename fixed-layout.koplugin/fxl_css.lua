--[[--
Minimal CSS support for fixed-layout EPUB pages: parsing of rules and
@font-face, selector matching (type, class, id, attribute presence,
descendant and child combinators) and cascade with specificity.
--]]

local Css = {}

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

--- Split on a separator, ignoring separators inside quotes or parentheses.
local function splitTopLevel(s, sep)
    local parts, depth, quote, start = {}, 0, nil, 1
    for i = 1, #s do
        local c = s:sub(i, i)
        if quote then
            if c == quote then quote = nil end
        elseif c == '"' or c == "'" then
            quote = c
        elseif c == "(" then
            depth = depth + 1
        elseif c == ")" then
            depth = depth - 1
        elseif c == sep and depth == 0 then
            table.insert(parts, s:sub(start, i - 1))
            start = i + 1
        end
    end
    table.insert(parts, s:sub(start))
    return parts
end

function Css.parseDeclarations(s)
    local decls = {}
    for _, d in ipairs(splitTopLevel(s or "", ";")) do
        local name, value = d:match("^%s*([%w%-]+)%s*:(.*)$")
        if name then
            value = trim(value)
            local important = false
            if value:find("!%s*important%s*$") then
                important = true
                value = trim(value:gsub("!%s*important%s*$", ""))
            end
            table.insert(decls, { name = name:lower(), value = value, important = important })
        end
    end
    return decls
end

-- Parse one compound selector ("div.a#b[c]") into a matcher description.
local function parseCompound(s)
    local c = { classes = {}, attrs = {} }
    local tag = s:match("^([%w%-_%*|]+)")
    if tag then
        tag = tag:gsub("^.*|", "")
        if tag ~= "*" then c.tag = tag:lower() end
        s = s:sub(#tag + 1)
    end
    while #s > 0 do
        local kind = s:sub(1, 1)
        if kind == "." then
            local name = s:match("^%.([%w%-_]+)")
            if not name then return nil end
            table.insert(c.classes, name)
            s = s:sub(#name + 2)
        elseif kind == "#" then
            local name = s:match("^#([%w%-_]+)")
            if not name then return nil end
            c.id = name
            s = s:sub(#name + 2)
        elseif kind == "[" then
            local inner = s:match("^%[([^%]]*)%]")
            if not inner then return nil end
            local name, op, value = inner:match("^%s*([%w%-_:|]+)%s*([~|%^%$%*]?=)%s*[\"']?(.-)[\"']?%s*$")
            if not name then name = trim(inner) end
            table.insert(c.attrs, { name = name:gsub("^.*|", ""):lower(), op = op, value = value })
            s = s:sub(#inner + 3)
        else
            -- pseudo-classes / pseudo-elements: unsupported, never match
            return nil
        end
    end
    return c
end

local function parseSelector(sel)
    sel = trim(sel)
    if sel == "" then return nil end
    -- Normalize combinators
    sel = sel:gsub("%s*>%s*", " > "):gsub("%s*%+%s*", " + "):gsub("%s*~%s*", " ~ ")
    local parts = {}
    local combinator = " "
    for token in sel:gmatch("%S+") do
        if token == ">" or token == "+" or token == "~" then
            combinator = token
        else
            local compound = parseCompound(token)
            if not compound then return nil end
            if combinator == "+" or combinator == "~" then return nil end -- unsupported
            compound.combinator = combinator
            table.insert(parts, compound)
            combinator = " "
        end
    end
    if #parts == 0 then return nil end
    local a, b, c = 0, 0, 0
    for _, p in ipairs(parts) do
        if p.id then a = a + 1 end
        b = b + #p.classes + #p.attrs
        if p.tag then c = c + 1 end
    end
    return { parts = parts, specificity = a * 10000 + b * 100 + c }
end

local function hasClass(node, name)
    local cls = node.attr and node.attr.class
    if not cls then return false end
    for c in cls:gmatch("%S+") do
        if c == name then return true end
    end
    return false
end

local function matchCompound(node, c)
    if not node.tag or node.tag == "#document" then return false end
    if c.tag and node.tag ~= c.tag then return false end
    if c.id and (node.attr.id ~= c.id) then return false end
    for _, name in ipairs(c.classes) do
        if not hasClass(node, name) then return false end
    end
    for _, a in ipairs(c.attrs) do
        local v = node.attr[a.name]
        if v == nil then return false end
        if a.op == "=" and v ~= a.value then return false end
        if a.op == "~=" then
            local found = false
            for w in v:gmatch("%S+") do if w == a.value then found = true end end
            if not found then return false end
        end
        if a.op == "^=" and v:sub(1, #a.value) ~= a.value then return false end
        if a.op == "$=" and v:sub(-#a.value) ~= a.value then return false end
        if a.op == "*=" and not v:find(a.value, 1, true) then return false end
    end
    return true
end

local function matchSelector(node, parts, idx)
    if not matchCompound(node, parts[idx]) then return false end
    if idx == 1 then return true end
    local combinator = parts[idx].combinator
    local anc = node.parent
    if combinator == ">" then
        return anc ~= nil and matchSelector(anc, parts, idx - 1)
    end
    while anc do
        if matchSelector(anc, parts, idx - 1) then return true end
        anc = anc.parent
    end
    return false
end

local Stylesheet = {}
Stylesheet.__index = Stylesheet

function Css.newStylesheet()
    return setmetatable({ rules = {}, font_faces = {}, order = 0, by_key = {} }, Stylesheet)
end

--- Resolve a url() relative to a base path (both zip-internal paths).
function Css.resolvePath(base_dir, href)
    href = href:gsub("^%s*[\"']?", ""):gsub("[\"']?%s*$", "")
    href = href:gsub("#.*$", ""):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
    if href:sub(1, 1) == "/" then href = href:sub(2) base_dir = "" end
    local path = (base_dir ~= "" and (base_dir .. "/") or "") .. href
    local out = {}
    for seg in path:gmatch("[^/]+") do
        if seg == ".." then
            table.remove(out)
        elseif seg ~= "." then
            table.insert(out, seg)
        end
    end
    return table.concat(out, "/")
end

function Css.urlOf(value)
    return value and value:match("url%(%s*[\"']?([^\"')]+)[\"']?%s*%)")
end

--- Add CSS text. base_dir is the zip-internal directory of the stylesheet,
-- used to resolve url() references.
function Stylesheet:add(text, base_dir)
    text = text:gsub("/%*.-%*/", "")
    local pos = 1
    local len = #text
    while pos <= len do
        local brace = text:find("[{;]", pos)
        if not brace then break end
        local prelude = trim(text:sub(pos, brace - 1))
        if text:sub(brace, brace) == ";" then
            -- @import / @charset / @namespace: skip
            pos = brace + 1
        else
            -- find matching closing brace
            local depth, i = 1, brace + 1
            while i <= len and depth > 0 do
                local c = text:sub(i, i)
                if c == "{" then depth = depth + 1 elseif c == "}" then depth = depth - 1 end
                i = i + 1
            end
            local body = text:sub(brace + 1, i - 2)
            pos = i
            if prelude:lower() == "@font-face" then
                local face = {}
                for _, d in ipairs(Css.parseDeclarations(body)) do
                    face[d.name] = d.value
                end
                local url = Css.urlOf(face.src)
                if face["font-family"] and url then
                    table.insert(self.font_faces, {
                        family = face["font-family"]:gsub("[\"']", ""):lower(),
                        weight = Css.fontWeight(face["font-weight"]),
                        style = (face["font-style"] or "normal"):lower(),
                        path = Css.resolvePath(base_dir, url),
                    })
                end
            elseif prelude:sub(1, 1) == "@" then
                local media = prelude:lower():match("^@media%s+(.*)$")
                -- Keep rules for media queries a screen would apply.
                if media and (media:find("screen") or media:find("all")) and not media:find("not ")
                        and not media:find("amzn") then
                    self:add(body, base_dir)
                end
            else
                local decls = Css.parseDeclarations(body)
                for url_decl_idx, d in ipairs(decls) do
                    local url = Css.urlOf(d.value)
                    if url and not url:find("^data:") then
                        decls[url_decl_idx].url = Css.resolvePath(base_dir, url)
                    end
                end
                for _, sel in ipairs(splitTopLevel(prelude, ",")) do
                    local parsed = parseSelector(sel)
                    if parsed then
                        self.order = self.order + 1
                        parsed.order = self.order
                        parsed.decls = decls
                        table.insert(self.rules, parsed)
                        -- index by rightmost key for faster matching
                        local last = parsed.parts[#parsed.parts]
                        local key = last.id and ("#" .. last.id)
                            or (last.classes[1] and ("." .. last.classes[1]))
                            or (last.tag or "*")
                        self.by_key[key] = self.by_key[key] or {}
                        table.insert(self.by_key[key], parsed)
                    end
                end
            end
        end
    end
end

--- Matching declarations for a node, in cascade order (lowest priority first).
function Stylesheet:matchedDeclarations(node)
    local candidates = {}
    local function consider(list)
        if not list then return end
        for _, rule in ipairs(list) do
            if matchSelector(node, rule.parts, #rule.parts) then
                table.insert(candidates, rule)
            end
        end
    end
    consider(self.by_key["*"])
    consider(self.by_key[node.tag])
    if node.attr.id then consider(self.by_key["#" .. node.attr.id]) end
    if node.attr.class then
        local seen = {}
        for c in node.attr.class:gmatch("%S+") do
            if not seen[c] then
                seen[c] = true
                consider(self.by_key["." .. c])
            end
        end
    end
    table.sort(candidates, function(r1, r2)
        if r1.specificity ~= r2.specificity then return r1.specificity < r2.specificity end
        return r1.order < r2.order
    end)
    local normal, important = {}, {}
    for _, rule in ipairs(candidates) do
        for _, d in ipairs(rule.decls) do
            table.insert(d.important and important or normal, d)
        end
    end
    return normal, important
end

function Css.fontWeight(v)
    v = (v or "normal"):lower()
    if v == "normal" then return 400 end
    if v == "bold" then return 700 end
    if v == "bolder" then return 700 end
    if v == "lighter" then return 300 end
    return tonumber(v) or 400
end

--- Pick the best @font-face for a family/weight/style, per CSS font matching.
function Stylesheet:findFontFace(family, weight, style)
    local best, best_score
    for _, f in ipairs(self.font_faces) do
        if f.family == family then
            local score = 0
            local italic_wanted = style == "italic" or style == "oblique"
            local italic_have = f.style == "italic" or f.style == "oblique"
            if italic_wanted ~= italic_have then score = score + 10000 end
            score = score + math.abs(f.weight - weight)
            if not best_score or score < best_score then
                best, best_score = f, score
            end
        end
    end
    return best
end

return Css
