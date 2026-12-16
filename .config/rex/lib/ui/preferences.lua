local ui = ...

-- Keep view preferences on the viewer host. One flag per file lets independent
-- panes change different options without overwriting each other's choices.
local function state_dir()
  local root = os.getenv("XDG_STATE_HOME")
  if not root or root == "" then
    local home = os.getenv("HOME")
    if not home or home == "" then return end
    root = home .. "/.local/state"
  end
  return root .. "/rex/toggles"
end

local function name(key)
  assert(key:match("^[%w_%-]+$"), "Invalid toggle name")
  return key
end

-- Pass false for an in-memory store, or a directory for an isolated store.
function ui.preferences(plugin, root)
  if root == nil and rex then root = state_dir() end
  local dir = root and (root .. "/" .. name(plugin))
  local values, prefs = {}, {}
  function prefs:get(key, default)
    if values[key] == nil and dir then
      local file = io.open(dir .. "/" .. name(key), "rb")
      if file then
        local flag = file:read(2)
        file:close()
        if flag == "1" or flag == "0" then values[key] = flag == "1" end
      end
    end
    if values[key] == nil then values[key] = default end
    return values[key]
  end

  function prefs:set(key, checked)
    values[key] = not not checked
    if not dir then return true end
    local path = dir .. "/" .. name(key)
    local tmp = path .. "." .. (rex and rex.block_id or "local") .. ".tmp"
    local file, err = io.open(tmp, "wb")
    if not file then
      local ok, failure = ui.here():mkdir(dir, { parents = true, mode = "700" })
      if not ok then return nil, failure end
      file, err = io.open(tmp, "wb")
    end
    if not file then return nil, err end
    local ok, failure = file:write(checked and "1" or "0")
    local closed, close_err = file:close()
    if not ok or not closed then os.remove(tmp) return nil, failure or close_err end
    local moved, move_err = os.rename(tmp, path)
    if not moved then os.remove(tmp) end
    return moved, move_err
  end

  -- Restore before the first render without firing an action or a second load.
  function prefs:bind(control, key)
    key = key or control.action
    control.checked = self:get(key, control.checked)
    local change = control.on_change
    function control:on_change(checked)
      prefs:set(key, checked)
      if change then return change(self, checked) end
    end
    return control
  end
  return prefs
end

function ui.details_toggle(prefs, key)
  return prefs:bind(ui.checkbox{ label = "Details", shortcut = "Ctrl+D", action = "toggle_details" }, key)
end
