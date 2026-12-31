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

  -- The choice holds at once and is written in the background, in the order it
  -- was made. The page on screen says when that fails, and a viewer that is
  -- closing waits for it.
  local writer
  local function write(exec, input)
    local tmp = input.path .. "." .. (rex and rex.block_id or "local") .. ".tmp"
    local file, err = io.open(tmp, "wb")
    if not file then
      local made, problem = exec({ "mkdir", "-p", "-m", "700", dir }, { timeout = 5 })
      if not made or not made.ok then
        return nil, (made and made.stderr or problem or ""):match("[^\r\n]+") or "Cannot create " .. dir
      end
      file, err = io.open(tmp, "wb")
    end
    if not file then return nil, err end
    local ok, failure = file:write(input.checked and "1" or "0")
    local closed, close_err = file:close()
    if ok and closed then ok, failure = os.rename(tmp, input.path) end
    if ok and closed then return true end
    os.remove(tmp)
    return nil, failure or close_err or "Cannot write the file"
  end
  function prefs.set(_, key, checked)
    values[key] = not not checked
    if not dir then return end
    writer = writer or ui.mutation({ host = rex }, { scope = "preferences " .. dir, run = function(exec, input)
      local ok, err = write(exec, input)
      -- The system names a long path first. The reason is what counts here.
      if not ok then return nil, "Setting not saved: " .. (err:match(": ([^:]+)$") or err) end
      return true
    end })
    writer:run{ path = dir .. "/" .. name(key), checked = values[key] }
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
