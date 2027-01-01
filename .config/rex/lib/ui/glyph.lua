local ui = ...

-- Glyph: one symbol of the registry in lib/ui/theme.lua, and the room it needs around it.
--
--   local G = ui.glyphs                            -- every registered kind by name: G.codex, G.dirty, G.sep, G.clipboard …
--   G.codex + "Fix the login page"                 -- glyph, its room, text
--   "Title" + G.sep + "Detail"                     -- text, room, glyph, room, text: "Title · Detail"
--   G.dirty + repo.dirty                           -- "● 3"
--   G.key_ctrl + "R"                               -- "⌃R": a key cap sits tight against its key (after = 0)
--   G.ahead .. repo.ahead                          -- "↑3": .. joins with no room at all
--   tostring(G.codex)                              -- the bare glyph in the current icon set
--   G.codex:lead()                                 -- glyph and the room beyond the one space a list row adds itself
--
-- Views write Glyph and text where they used to write symbols into strings. The glyph follows the icon set, and
-- how far text sits from it is the glyph's own property, set where it is registered: a small glyph with air of its
-- own needs one space, a big one (a bullet, an overhanging Nerd Font icon) more, a key cap none. Glyphs may be any
-- width: an emoji is two cells wide and ui.width knows it. Nothing else decides how far text sits from a glyph.
--
-- Arithmetic on strings is otherwise an error, so `+` between two strings, when the left one is the result of
-- `text + glyph`, continues that join: `"a" + G.sep + "b"` is ("a" + G.sep) + "b".
local Glyph = {}
Glyph.__index = Glyph

local function is_glyph(value) return getmetatable(value) == Glyph end

local function set_of(set) return set or ui.icon_set() end

-- A run of blanks, up to three: a glyph never needs more.
local function blanks(n) return ("   "):sub(1, n) end

-- The bare glyph in an icon set, the current one by default.
function Glyph:text(set) return ui.glyph(self.kind, set_of(set)) end

-- How many cells wide it is drawn.
function Glyph:width(set) return ui.width(self:text(set)) end

-- Spaces it wants before and after, as registered for the icon set.
function Glyph:before(set) return ui.icon_space[self.kind][set_of(set)][1] end
function Glyph:after(set) return ui.icon_space[self.kind][set_of(set)][2] end

-- The glyph and the room it wants after it, with nothing after.
function Glyph:pad(set) return self:text(set) .. blanks(self:after(set)) end

-- For a row that puts one space after its icon itself: the glyph and only the room beyond that.
function Glyph:lead(set) return self:text(set) .. blanks(math.max(0, self:after(set) - 1)) end

-- The glyph, its room and the text, in an icon set other than the current one if given.
function Glyph:join(text, set) return self:pad(set) .. tostring(text) end

-- The latest results of "text + glyph", by text, so that a second + can carry on from one. Evaluating the
-- right side of that second + can make joins of its own, so it keeps a few.
local pending, latest, order, oldest, serial = {}, {}, {}, 1, 0
local function remember(text, after)
  serial = serial + 1
  pending[text], latest[text] = after, serial
  order[#order + 1] = { text = text, serial = serial }
  if #order - oldest >= 32 then
    local gone = order[oldest]
    -- The same text joined again later stays: only its latest join may be forgotten.
    if latest[gone.text] == gone.serial then pending[gone.text], latest[gone.text] = nil, nil end
    order[oldest] = false
    oldest = oldest + 1
  end
end

local function plus(left, right)
  if is_glyph(left) and is_glyph(right) then
    local result = left:text() .. blanks(math.max(left:after(), right:before())) .. right:text()
    remember(result, right:after())
    return result
  end
  if is_glyph(left) then return left:join(right) end
  left = tostring(left)
  if left == "" then return right:text() end
  local result = left .. blanks(right:before()) .. right:text()
  remember(result, right:after())
  return result
end

Glyph.__add = plus
Glyph.__concat = function(left, right)
  return (is_glyph(left) and left:text() or tostring(left)) .. (is_glyph(right) and right:text() or tostring(right))
end
Glyph.__tostring = function(self) return self:text() end

-- Strings have no + of their own but for numbers. Hook it for glyphs and for the continuation of a join.
local strings = getmetatable("")
local arithmetic = strings.__add
strings.__add = function(left, right)
  if is_glyph(left) or is_glyph(right) then return plus(left, right) end
  if type(left) == "string" and type(right) == "string" and pending[left] and not (tonumber(left) and tonumber(right)) then
    return left .. blanks(pending[left]) .. right
  end
  local x, y = tonumber(left), tonumber(right)
  if x and y then return x + y end
  if arithmetic then return arithmetic(left, right) end
  error("attempt to perform arithmetic on a string value", 2)
end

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
