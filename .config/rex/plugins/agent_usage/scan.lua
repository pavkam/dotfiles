-- Publish detection first. Each subsequent read can repaint independently.
local rex, agents = ...
local backend = require("dot.backend")
local unpack = table.unpack or unpack

local function read(exec, args, timeout)
  local result = exec(backend.command({}, "agent_usage", args), { timeout = timeout, stdin = "" })
  if not result or not result.ok then return end
  local ok, report = pcall(rex.json.decode, result.stdout)
  if ok and type(report) == "table" then return report end
end

-- A fresh row also invalidates the detail view's rendered chart cache.
local function row(id, state)
  local info = agents[id]
  local history, quota = state.history or {}, state.allowance or {}
  local item = {
    id = id, label = info.label, icon = info.icon, style = info.style,
    checked_at = history.checked_at, unit = history.unit or "",
    history_pending = not state.history, allowance_pending = not state.allowance,
    history_note = history.history_note or "", quota_note = quota.quota_note or "",
    windows = quota.windows or {}, billing = quota.billing,
  }
  local totals = history.totals
  if type(totals) == "table" then
    item.totals, item.daily = totals, totals.daily
    item.today, item.week, item.month = totals.today, totals.week, totals.month
    item.peak = math.max(unpack(item.daily))
    item.history_dates, item.dates = history.history_dates, {}
    for i = #item.history_dates - 6, #item.history_dates do
      item.dates[#item.dates + 1] = item.history_dates[i]
    end
  end
  for _, window in ipairs(item.windows) do
    item.lowest = math.min(item.lowest or 100, window.remaining)
  end
  return item
end

local scan = {}
function scan.attach(page, receive, only)
  local states = {}
  function page:on_refresh(_, exec)
    for id in pairs(states) do
      self:cancel_named("history/" .. id)
      self:cancel_named("allowance/" .. id)
    end
    local found = only and { agents = { only }, checked_at = os.time() } or read(exec, { "detect" }, 10)
    if not found or type(found.agents) ~= "table" then
      if not scan.checked_at then receive(nil) end
      self:notify("Could not detect agents · Ctrl+R to retry", "error")
      return true
    end
    local previous = states
    states = {}
    local ids = found.agents
    local pending = #ids * 2
    self:notify(nil)
    local function publish()
      if pending == 0 then scan.checked_at = found.checked_at end
      local rows = {}
      for _, id in ipairs(ids) do rows[#rows + 1] = row(id, states[id]) end
      receive(rows)
    end
    local function schedule(id, kind, args, timeout, fallback)
      self:effect(kind .. "/" .. id, function(worker)
        states[id][kind] = read(worker, args, timeout) or fallback
        pending = pending - 1
        publish()
        return true
      end, { delay = 0, quiet = true })
    end
    for _, id in ipairs(ids) do
      -- Keep the last snapshot visible while a manual refresh is in flight.
      states[id] = previous[id] or {}
      schedule(id, "history", { only and "detail" or "history", id, found.checked_at }, 90,
        { history_note = "Usage history unavailable" })
      schedule(id, "allowance", { "allowance", id }, 30,
        { quota_note = "Allowance unavailable" })
    end
    publish()
    return true
  end
  function page:on_paint()
    self.on_paint = nil
    self:refresh("initial")
  end
end
return scan
