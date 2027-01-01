-- Each bookmark owns one file so two open managers can update independently.
-- Only the Rex viewer host stores bookmarks, including addresses reached by SSH.
-- The Files backend there reads and writes them ("files places").
local M = {}
local toolkit = ...
-- The toolkit's glyph table, for the one message that carries a symbol.
local function glyphs()
  local ui = type(toolkit) == "table" and toolkit.glyphs and toolkit
  if not ui then
    local here = debug.getinfo(1, "S").source:gsub("^@", "")
    ui = assert(loadfile((here:gsub("plugins/files/places%.lua$", "lib/ui.lua"))))()
  end
  return ui.glyphs
end
local function directory()
  local state = os.getenv("XDG_STATE_HOME")
  if not state or state == "" then state = os.getenv("HOME") .. "/.local/state" end
  return state .. "/rex/files/places"
end

function M.new(fs)
  local here = { path = "/" }
  local places = {}
  -- exec: that of the query, effect or read that asks, to wait in the background.
  function places.read(exec)
    local data, err = fs.backend_run(here, { "places", "read", directory() }, nil, exec)
    if not data then return nil, err end
    local items = {}
    for address in data:gmatch("[^\n]+") do
      local loc, failure = fs.parse(address)
      if not loc then return nil, failure end
      items[#items + 1] = { label = address, loc = loc }
    end
    table.sort(items, function(a, b) return a.label < b.label end)
    return items
  end

  -- exec: that of the mutation. An answer that got lost is not a refusal.
  function places.set(loc, saved, exec)
    local address, err = fs.format(loc)
    if not address then return nil, err end
    local result, failure, unsure = fs.backend_run(here,
      { "places", "set", directory(), address, saved and "save" or "forget" }, nil, exec)
    if result then return true end
    if unsure then failure = "Could not confirm the change of the bookmark" + glyphs().sep + (failure or "No answer") end
    return nil, failure or "Could not change the bookmark"
  end
  return places
end

return M
