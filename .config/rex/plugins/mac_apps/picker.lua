local ui = ...
local picker = {}

local function key(item) return item.pid .. ":" .. item.id end

-- Only this viewer remembers its two most recent targets. Titles and paths
-- stay in memory, and a new process with a familiar name is a different target.
function picker.items(state, recent)
  local rows, by_id, duplicates = {}, {}, {}
  local bundles, unknown, installed = {}, {}, {}
  for _, window in ipairs(state.windows or {}) do
    local name, title = ui.display(window.name), ui.display(window.title or "")
    local item = { kind = "window", uid = key(window), name = name, title = title,
      id = window.id, pid = window.pid, control = state.control }
    if window.bundle then bundles[window.bundle] = true else unknown[name:lower()] = true end
    local label = title ~= "" and title ~= name and (name .. " · " .. title) or name
    item.label = label
    if duplicates[label] then
      duplicates[label].number = true
      item.number = true
    end
    duplicates[label], by_id[item.uid] = item, item
  end
  for _, id in ipairs(recent) do
    if by_id[id] then
      local item = by_id[id]
      item.recent = true
      rows[#rows + 1], by_id[id] = item, nil
    end
  end
  for _, window in ipairs(state.windows or {}) do
    local item = by_id[key(window)]
    if item then rows[#rows + 1] = item end
  end
  local function setup(id, label)
    rows[#rows + 1] = { uid = id, kind = "access", label = label }
  end
  if not state.screen then setup("screen", "Allow Screen Recording") end
  if not state.control then setup("control", "Enable clicks in Accessibility") end
  if state.screen then
    for _, app in ipairs(state.apps or {}) do
      local name = app.name:lower()
      installed[name] = (installed[name] or 0) + 1
    end
    for _, app in ipairs(state.apps or {}) do
      local name = app.name:lower()
      local multiple = installed[name] > 1
      if not bundles[app.path] and (multiple or not unknown[name]) then
        rows[#rows + 1] = { kind = "launch", uid = "launch:" .. app.path,
          label = ui.display(app.name), path = app.path,
          location = multiple and app.location and ui.display(app.location) or nil }
      end
    end
  end
  return rows
end

function picker.new(host, adapter, recent, note, desktop)
  local app, field
  local state, problem, pending
  local list = ui.grouped_list{
    continuous = true, scrollbar = true, open_on_click = true, hide_empty_groups = true,
    groups = {
      { id = "recent", title = "Recent" }, { id = "window", title = "Open windows" },
      { id = "access", title = "Mac permissions" }, { id = "launch", title = "Launch" },
    },
    group_of = function(item) return item.recent and "recent" or item.kind end,
    id_of = function(item) return item.uid end,
    search_text = function(item) return item.label end,
    draw_item = function(item, width, selected, focused)
      local row = { label = item.label }
      if item.kind == "access" then row.style = "warning"
      elseif item.kind == "launch" then
        row.detail = item.location and ui.fit_middle(item.location, width - 7) or "Launch"
        row.detail_style = "accent"
      else
        if item.number then row.detail, row.detail_style = "#" .. item.id, "text" end
        local room = width - 2 - (row.detail and #row.detail + 1 or 0)
        if ui.width(row.label) > room and item.title ~= "" and item.title ~= item.name then
          local name = ui.fit_head(item.name, math.max(3, math.floor(room / 3)))
          row.label = name .. " · " .. ui.fit_middle(item.title, room - ui.width(name) - 3)
        end
      end
      return ui.list_row(width, row, selected, focused)
    end,
    empty = function(_, query)
      if problem then return { title = problem, key = "Ctrl+R", hint = "Retry" } end
      if not state then return { title = "Preparing Mac Apps…" } end
      if query ~= "" then return { title = "No matching apps or windows", key = "Esc", hint = "Clear search" } end
      return { title = "No windows open", hint = "Open a window on the Mac and refresh" }
    end,
  }
  field = ui.search_field(list, {
    prefix = "  › ", placeholder = "Search apps and windows…", select_first = true,
  })

  local function request(exec, op, arg)
    local result, err = exec({ adapter, op, arg }, { timeout = op == "list" and 120 or 15 })
    if not result or not result.ok then
      local reason = err or (result and result.stderr) or ""
      return nil, ui.display(reason:match("[^\r\n]+") or "Cannot reach Mac Apps")
    end
    if op == "screen" or op == "control" then return true end
    local ok, data = pcall(host.json.decode, result.stdout)
    if ok and type(data) == "table" then return data end
    return nil, "Invalid response from Mac Apps"
  end
  local function choose(item)
    if pending or not item then return end
    if item.kind == "window" then
      -- Resolve history from this picker snapshot. A window may have closed,
      -- changed its title or gained input access since the last visit.
      for _, other in ipairs(list.items) do
        if other.recent and other.uid ~= item.uid then
          other.control = item.control
          app.previous = other
          break
        end
      end
      app.chosen, app.closed = item, true
      return
    end
    app:cancel_named("refresh")
    pending = item.kind == "launch" and "Opening " .. item.label .. "…" or "Check System Settings…"
    app:effect("open", function(exec)
      local data, err = request(exec, item.path and "launch" or item.uid, item.path)
      pending = nil
      if not data then
        app:notify(err, "warning")
      elseif not item.path then
        app:notify("Allow access on the Mac, then refresh", "warning")
        app:refresh()
      elseif not data.windows or #data.windows == 0 then
        app:notify("Open a window on the Mac and refresh", "warning")
      else
        local opened = picker.items(data, {})
        if #data.windows == 1 then choose(opened[1]) return true end
        -- The installed name and the running process name can differ.
        list:set_items(opened)
        field:set(opened[1].name)
        field:on_change(field.value)
        app.focus = field
        app:notify("Choose a window", "info")
        app:refresh()
      end
      return true
    end)
  end
  local function verb(item)
    if item and item.kind == "access" then return "Settings" end
    if item and item.kind == "launch" then return "Launch" end
    return "Open"
  end

  -- Keep Screen Sharing reachable before the first window list arrives,
  -- including on hosts with no Screen Recording grant.
  local function connect()
    if pending then return end
    app:cancel_named("refresh")
    pending, note = "Preparing desktop…", nil
    app:effect("desktop", function(exec)
      local result = exec({ desktop, "prepare" }, { timeout = 900 })
      pending = nil
      if result and result.ok then
        local machine = ui.display((result.stdout or ""):match("[^\r\n]+") or "This Mac")
        app.chosen = { name = "Remote desktop", desktop = true, machine = machine, control = true }
        app.closed = true
      else
        local reason = result and result.stderr or ""
        note = ui.display(reason:match("[^\r\n]+") or "Check Mac Apps on this Mac")
        if not state then app:refresh() end
      end
      return true
    end)
  end
  local remote = ui.button{
    label = function() return (app.width or 40) < 21 and "F5 Remote" or "F5 Remote desktop" end,
    on_press = connect,
  }
  -- Keep recovery instructions readable until the next attempt. A single
  -- footer row would clip the action to take on a phone.
  local recovery = ui.text_view{
    focusable = false, style = "warning", height = 1, hidden = function() return not note or pending end,
  }
  local compact_notice

  app = ui.app{
    host = host, body = ui.column{
      field,
      ui.status{
        hidden = function() return compact_notice end,
        left = function()
          if pending then return { { "  " .. pending, "accent" } } end
          if state and not state.screen then return { { "  Allow recording, then refresh", "warning" } } end
          return { { "  Mac Apps", "title" } }
        end,
        right = function()
          if state and state.screen and not state.control then return { { "View only ", "warning" } } end
          return ui.host.badge(ui.host.here(host), math.max(0, (app.width or 40) - 16), false)
        end,
      },
      remote, recovery, list,
    },
    focus = field, bracketed_paste = true, palette_title = "Mac Apps", transitions = false,
    keys = { F5 = "remote" },
    before_frame = function(self, _, h)
      compact_notice = note and not pending and h < 13
      self.footer_lines = compact_notice and 1 or nil
      self.footer_divider = not compact_notice
    end,
    on_layout = function(_, w, h)
      if note then
        local lines = ui.wrap_words(note, math.max(1, w - 2))
        recovery.text = " " .. table.concat(lines, "\n ")
        recovery.height = math.min(#lines, 4, math.max(1, h - (compact_notice and 3 or 4)))
      end
    end,
    counter = function() return #list.rows > 0 and list:counter() or nil end,
    hints = function()
      local hints = { ui.move_hint }
      if list:current() then
        hints[#hints + 1] = { "Enter", verb(list:current()), "success", action = "open" }
      end
      hints[#hints + 1] = field.value ~= "" and { "Esc", "Clear", action = "quit" } or ui.close_hint
      return hints
    end,
    actions = function()
      local item = list:current()
      local actions = {
        { label = verb(item), key = "Enter", action = "open", section = "Apps", enabled = item ~= nil },
        { label = "Sign in to remote desktop", key = "F5", action = "remote", section = "Apps" },
        { label = "Refresh windows", key = "Ctrl+R", action = "refresh", section = "Apps" },
        ui.zoom_action(host),
      }
      if item and item.kind == "window" then
        actions[#actions + 1] = { label = "Copy window name", action = "copy_name", section = "Apps" }
      end
      return actions
    end,
    on_refresh = function(_, _, exec)
      if pending then return false end
      local data, err = request(exec, "list")
      state, problem = data, err
      list:set_items(state and picker.items(state, recent) or {})
      return true
    end,
    auto_refresh = { every = 4, idle_every = 15, run = function(self)
      if state and not pending then self:refresh("auto") end
      return false
    end },
    on_key = function(self, action, value)
      if action == "remote" or (action == "open" and self.focus == remote) then connect()
      elseif action == "down" and self.focus == remote then self.focus = list
      elseif action == "up" and self.focus == remote then self.focus = field
      elseif action == "open" then choose(list:current())
      elseif action == "copy_name" and list:current() then self:copy_value(list:current().label)
      elseif action == "down" and self.focus == field then
        self.focus = list
        list:handle("down")
      elseif action == "up" and self.focus == list and list.index == 1 then self.focus = field
      elseif (self.focus == list or action == "quit") and ui.search_input(field, action, value) then
        self.focus = field
      else return false end
      return true
    end,
  }
  return app
end

return picker
