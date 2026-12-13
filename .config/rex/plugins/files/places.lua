-- Each bookmark owns one file so two open managers can update independently.
-- Only the Rex viewer host stores bookmarks, including addresses reached by SSH.
local M = {}
local function directory()
  local state = os.getenv("XDG_STATE_HOME")
  if not state or state == "" then state = os.getenv("HOME") .. "/.local/state" end
  return state .. "/rex/files/places"
end

function M.new(fs)
  local here = { path = "/" }
  local places = {}
  function places.read()
    local data, err = fs.run(here, { "sh", "-ec", [[
      [ -d "$1" ] || exit 0
      cd "$1"
      for file in place-*; do
        [ -f "$file" ] || continue
        cat "$file"
      done
    ]], "rex-files", directory() })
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

  function places.set(loc, saved)
    local address, err = fs.format(loc)
    if not address then return nil, err end
    local result, failure = fs.run(here, { "sh", "-ec", [[
      umask 077
      mkdir -p "$1"
      cd "$1"
      if command -v sha256sum >/dev/null 2>&1; then
        key=$(printf %s "$2" | sha256sum)
      else
        key=$(printf %s "$2" | shasum -a 256)
      fi
      name=place-${key%% *}
      if [ "$3" = forget ]; then rm -f "$name"; exit; fi
      tmp=$(mktemp .place.XXXXXXXX)
      trap 'rm -f "$tmp"' EXIT
      printf '%s\n' "$2" > "$tmp"
      mv -f "$tmp" "$name"
    ]], "rex-files", directory(), address, saved and "save" or "forget" })
    return result and true or nil, failure
  end
  return places
end

return M
