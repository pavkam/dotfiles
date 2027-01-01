local ui = ...

-- Glyph: one symbol of the icon registry (lib/ui/theme.lua), and how much room text after it needs.
--
--   local G = ui.glyphs                            -- every registered kind by name: G.codex, G.dirty, G.folder …
--   { G.codex + "Fix the login page", "muted" }    -- the glyph, its room, then the text: a string
--   G.dirty + repo.dirty                           -- "● 3"
--   G.ahead .. repo.ahead                          -- "↑3": .. joins with no room at all
--   tostring(G.codex)                              -- the bare glyph in the current icon set
--   G.codex:lead()                                 -- the glyph and its extra room, for a row that adds one space itself
--
-- Views write Glyph + text where they used to write "<symbol> text", so the symbol comes from the table, follows
-- the icon set, and a glyph that overhangs its cell in a Nerd Font brings the extra space it needs (room in
-- register_icon). Nothing else decides how far text sits from a glyph.
local Glyph = {}
Glyph.__index = Glyph

local function is_glyph(value) return getmetatable(value) == Glyph end

local function set_of(set) return set or ui.icon_set() end

-- A run of blanks, up to three: a glyph never needs more.
local function blanks(n) return ("   "):sub(1, n) end

-- The bare glyph in an icon set, the current one by default.
function Glyph:text(set) return ui.glyph(self.kind, set_of(set)) end

-- Spaces between this glyph and the text after it: one, and the room a Nerd Font glyph needs.
function Glyph:gap(set)
  set = set_of(set)
  return 1 + (set == "nerd" and ui.icon_room[self.kind] or 0)
end

-- The glyph and its room, with no text after it.
function Glyph:pad(set) return self:text(set) .. blanks(self:gap(set)) end

-- For a row that puts one space after its icon itself: the glyph and only the room beyond that.
function Glyph:lead(set) return self:text(set) .. blanks(self:gap(set) - 1) end

-- The glyph, its room and the text, in an icon set other than the current one if given.
function Glyph:join(text, set) return self:pad(set) .. tostring(text) end

local function plus(left, right)
  if is_glyph(left) and is_glyph(right) then return left:join(right:text()) end
  if is_glyph(left) then return left:join(right) end
  return tostring(left) .. " " .. right:text()
end

Glyph.__add = plus
Glyph.__concat = function(left, right)
  return (is_glyph(left) and left:text() or tostring(left)) .. (is_glyph(right) and right:text() or tostring(right))
end
Glyph.__tostring = function(self) return self:text() end

local cache = {}

-- The glyph of a registered kind. It reads the icon set each time it is used, so one made early follows set_icons.
function ui.Glyph(kind)
  assert(ui.icons[kind], "Unknown icon " .. tostring(kind))
  cache[kind] = cache[kind] or setmetatable({ kind = kind }, Glyph)
  return cache[kind]
end
ui.is_glyph = is_glyph

-- Every registered kind by name, also those registered later.
ui.glyphs = setmetatable({}, { __index = function(_, kind) return ui.Glyph(kind) end })
for kind in pairs(ui.icons) do ui.glyphs[kind] = ui.Glyph(kind) end
local register = ui.register_icon
function ui.register_icon(kind, ...)
  register(kind, ...)
  ui.glyphs[kind] = ui.Glyph(kind)
end

-- The glyph and its room, ready for text: what ui.icon always promised.
local padded = ui.padded_icon
function ui.icon(kind, set)
  if kind == "visible" then return padded(kind, set) end
  return ui.Glyph(kind):pad(set)
end
