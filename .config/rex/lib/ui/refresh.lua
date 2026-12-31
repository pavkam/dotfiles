local ui = ...

-- Declarative auto-refresh: ui.app{ auto_refresh = { every = 2, run = fn } }.
-- The run loop calls ui.auto_refresh(app, clock) on every pass (about ten
-- times a second when idle), so fractional cadences work without on_tick.
ui.refresh_defaults = { every = 2, idle_after = 60, idle_factor = 5, hidden_every = 30, hidden_check = 5, defer = 0.5 }

local function option(config, key)
  local value = config[key]
  if value == nil then value = ui.refresh_defaults[key] end
  return value
end

-- A pane counts as hidden when its window is not the one its session shows.
-- Remote or unknown panes count as visible.
function ui.pane_hidden()
  if type(rex) ~= "table" or not rex.call or not rex.session_id or not rex.block_id then return false end
  local ok, view = pcall(rex.call, "session.view", { session_id = rex.session_id })
  if not ok or type(view) ~= "table" or not view.active_window_id then return false end
  for _, window in ipairs(view.windows or {}) do
    for _, layer in ipairs(window.layers or {}) do
      for _, block in ipairs(layer.blocks or {}) do
        if block.block_id == rex.block_id then return window.window_id ~= view.active_window_id end
      end
    end
  end
  return false
end

-- When the page last had input and whether its pane is on screen. Shared by
-- auto_refresh and the page's queries.
function ui.refresh_presence(app, clock)
  local config, state = app.auto_refresh or {}, app.refresh_state
  if not state then
    state = { last = clock, input = clock, checked = -math.huge, mode = "active" }
    app.refresh_state = state
  end
  -- Check often while hidden so returning to the pane refreshes promptly.
  if clock - state.checked >= (state.hidden and 1 or option(config, "hidden_check")) then
    state.checked = clock
    local hidden = not not (config.hidden or ui.pane_hidden)(app)
    if state.hidden and not hidden then state.resume = true end
    state.hidden = hidden
  end
  return state
end

-- The interval in force now, and why: "active", "idle" or "hidden".
function ui.refresh_interval(app, clock, config)
  local state = app.refresh_state
  config = config or app.auto_refresh
  local every = option(config, "every")
  if state.hidden then return option(config, "hidden_every"), "hidden" end
  if clock - state.input >= option(config, "idle_after") then
    return config.idle_every or every * option(config, "idle_factor"), "idle"
  end
  return every, "active"
end

-- Record input; a key after a backoff makes the next pass refresh at once.
function ui.refresh_input(app, clock)
  local state = app.refresh_state
  if not state then return end
  if state.mode ~= "active" then state.resume = true end
  state.input = clock
end

-- Run the refresh when it is due. Never overlaps a pending read or a running
-- refresh. Returns true when run reported changed data; the divider pulses.
function ui.auto_refresh(app, clock)
  local config = app.auto_refresh
  if not config then return false end
  local state = ui.refresh_presence(app, clock)
  local interval, mode = ui.refresh_interval(app, clock)
  if mode == "hidden" then state.resume = nil end
  state.mode = mode
  if app.pending_read or app.refreshing or (app.readers and app.readers.refresh) then return false end
  -- Let a burst of typing finish first, so input never waits on a refresh.
  if clock - state.input < option(config, "defer") then return false end
  if not state.resume and clock - state.last < interval then return false end
  state.last, state.resume = clock, nil
  if not config.run then return app:refresh("auto") end
  local changed = config.run(app, "auto")
  if changed and app.pulse then app:pulse() end
  return not not changed
end
