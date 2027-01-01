-- Names first, then the history and the allowance of each agent. Every read is a query of its own,
-- so a slow or failed one changes only its part of one row.
local rex, agents, clock_time, G = ...
local backend = require("dot.backend")
local unpack = table.unpack or unpack
local fresh = 300 -- seconds before a view that comes back reads again

local function read(exec, args, timeout, failure)
  local result = exec(backend.command({}, "agent_usage", args), { timeout = timeout, stdin = "" })
  if not result or not result.ok then return nil, failure end
  local ok, report = pcall(rex.json.decode, result.stdout)
  if ok and type(report) == "table" then return report end
  return nil, failure
end

local parts = {
  history = { timeout = 90, failure = "Usage history unavailable" },
  allowance = { timeout = 30, failure = "Allowance unavailable" },
}
-- Only a few reads run together, so the quick ones of all agents go first.
local order = { "allowance", "history" }
-- The backend reports a store or an account that it could not read as an answer without numbers.
function parts.history.failed(report) return report.history_note == parts.history.failure and report.history_note end
function parts.allowance.failed(report)
  return report.billing == "unavailable" and (report.quota_note or parts.allowance.failure)
end

-- What to say below an answer that a failed refresh left on screen.
local function kept(result)
  return result.data and result.error and result.error + G.sep + ("Showing " .. clock_time(result.updated, "%H:%M")) or ""
end

local function row(id, page)
  local info = agents[id]
  local past, account = page:observed("history/" .. id), page:observed("allowance/" .. id)
  local history = past.data or { history_note = past.error }
  local quota = account.data or { quota_note = account.error }
  local item = {
    id = id, label = info.label, icon = info.icon, style = info.style,
    checked_at = history.checked_at, unit = history.unit or "",
    history_pending = past.status == "loading", allowance_pending = account.status == "loading",
    history_note = history.history_note or "", quota_note = quota.quota_note or "",
    history_kept = kept(past), allowance_kept = kept(account),
    failed = (past.error or account.error) ~= nil,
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
-- receive(rows, error) gets the rows after every change. only names the one agent of a detail view.
function scan.attach(page, receive, only)
  local ids, problem
  -- The time of the oldest answer on screen, once every part has answered or failed.
  function scan.updated()
    local oldest
    for _, id in ipairs(ids or {}) do
      for _, name in ipairs(order) do
        local result = page:observed(name .. "/" .. id)
        -- Reading fetching redraws the time when a refresh brings nothing new.
        if result.fetching and result.status == "loading" then return end
        if result.updated then oldest = math.min(oldest or math.huge, result.updated) end
      end
    end
    return oldest
  end
  local function publish()
    if not ids then return receive(nil, problem) end
    local rows = {}
    for i, id in ipairs(ids) do rows[i] = row(id, page) end
    receive(rows, problem)
  end
  local function follow(found)
    local listed = {}
    for _, id in ipairs(found) do listed[id] = true end
    for _, id in ipairs(ids or {}) do
      if not listed[id] then for _, name in ipairs(order) do page:unobserve(name .. "/" .. id) end end
    end
    -- A row reads both parts, so none reports before all are registered.
    local ready = false
    for _, name in ipairs(order) do
      local part, operation = parts[name], only and name == "history" and "detail" or name
      for _, id in ipairs(found) do
        page:observe(name .. "/" .. id, { key = { "usage", operation, id }, stale = fresh, fetch = function(exec)
          local report, err = read(exec, { operation, id }, part.timeout, part.failure)
          local failed = report and part.failed(report)
          if failed then return nil, failed end
          return report, err
        end }, function() if ready then publish() end end)
      end
    end
    ids, ready = found, true
  end
  if only then
    follow({ only })
    return publish()
  end
  page:observe("agents", { key = { "usage", "agents" }, stale = fresh, fetch = function(exec)
    local found, err = read(exec, { "detect" }, 10, "Could not detect agents")
    if found and type(found.agents) == "table" then return found.agents end
    return nil, err or "Could not detect agents"
  end }, function(found, result)
    problem = result.error
    if found and not problem then follow(found) end
    publish()
  end)
end
return scan
