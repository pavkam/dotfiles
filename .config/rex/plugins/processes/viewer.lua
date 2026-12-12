local ui = ui or dofile(rex.args.ui_path or os.getenv("HOME") .. "/.config/rex/lib/ui.lua")
local terminal = "com.superlogical.terminal"
local source_block = assert(rex.args.source_block, "Open this viewer with Toggle Processes")
local ps = {
  "/bin/ps", "-axww", "-o", "pid=", "-o", "ppid=", "-o", "pcpu=", "-o", "rss=",
  "-o", "stat=", "-o", "etime=", "-o", "lstart=", "-o", "comm=",
}

local function sample()
  local source = rex.block.call(terminal, "process", { block_id = source_block })
  if not source then return nil, "Source terminal unavailable" end
  local foreground = source.foreground or source.child
  if not foreground then return nil, "Waiting for a process in the source terminal" end

  local result = rex.exec(ps, { env = { LC_ALL = "C" }, timeout = 2 })
  if not result or not result.ok then return nil, "Could not read the host's process table" end

  local by_pid, children = {}, {}
  for line in result.stdout:gmatch("[^\n]+") do
    local pid, ppid, cpu, rss, state, age, started, command = line:match(
      "^%s*(%d+)%s+(%d+)%s+([%d.]+)%s+(%d+)%s+(%S+)%s+(%S+)%s+"
        .. "(%a+%s+%a+%s+%d+%s+%d+:%d+:%d+%s+%d+)%s+(.+)$")
    if pid then
      pid, ppid = tonumber(pid), tonumber(ppid)
      local entry = {
        pid = pid, ppid = ppid, cpu = tonumber(cpu), rss = tonumber(rss), state = state, age = age,
        name = command:match("[^/]+$") or command,
        identity = pid .. " " .. started .. " " .. command,
      }
      by_pid[pid] = entry
      children[ppid] = children[ppid] or {}
      children[ppid][#children[ppid] + 1] = entry
    end
  end

  local root = by_pid[foreground.pid]
  if not root then return nil, "Waiting for the foreground process" end

  local reachable = {}
  local function attach(entry)
    reachable[entry.pid] = entry
    entry.children = {}
    for _, child in ipairs(children[entry.pid] or {}) do
      if not reachable[child.pid] then
        entry.children[#entry.children + 1] = child
        attach(child)
      end
    end
    table.sort(entry.children, function(a, b) return a.pid < b.pid end)
  end
  attach(root)
  return { root = root, reachable = reachable }
end

local function memory(kib)
  if kib >= 1024 * 1024 then return ("%.1fG"):format(kib / (1024 * 1024)) end
  if kib >= 1024 then return ("%.1fM"):format(kib / 1024) end
  return kib .. "K"
end

local keys = {
  q = "quit",
  j = "down",
  k = "up",
  h = "left",
  l = "right",
  g = "first",
  G = "last",
  x = "TERM",
  X = "KILL",
  y = "confirm",
  n = "cancel",
  ["?"] = "help",
}

local hints = {
  ui.keys_hint,
  ui.move_hint,
  ui.tree_hint,
  { "x", "TERM", "warning" },
  { "X", "KILL", "danger" },
  ui.close_hint,
}
local shortcuts = {
  title = "Processes",
  { section = "Process tree" },
  { "↑ ↓", "Select a process", alias = "k j" },
  { "←", "Collapse a branch or go to its parent", alias = "h" },
  { "→", "Expand a branch or go to its first child", alias = "l" },
  { "Enter", "Toggle the selected branch" },
  { "PgUp PgDn", "Move one page" },
  { "Home End", "Jump to the first or last process", alias = "g G" },
  { "Click", "Select a process" },
  { "Wheel", "Move three rows" },
  { section = "Signals" },
  { "x", "Request termination of a child process (TERM)", style = "warning" },
  { "Shift+X", "Force a child process to stop (KILL)", style = "danger" },
  { "y", "Confirm the pending signal" },
  { "n", "Cancel the pending signal" },
  { section = "Pane" },
  { "Ctrl+Space → p", "Toggle Processes in this tab" },
  { "F1", "Show or hide shortcuts", alias = "?" },
  { "Esc", "Close Processes", alias = "q Ctrl+Q Ctrl+C" },
}

local function signal_prompt(target, columns)
  local prompt = ("y Send %s to %d  n Cancel"):format(target.signal, target.pid)
  if #prompt <= columns then return prompt end
  return ("y %s %d  n Cancel"):format(target.signal, target.pid)
end

local snapshot, message, pending
local collapsed = {}

local function command(name, entry, size)
  local branch = #entry.children > 0 and (collapsed[entry.identity] and "▸ " or "▾ ") or "  "
  local guide = ui.fit_tail(entry.guide, math.max(0, size - 8))
  return guide .. branch .. name
end

local function style(entry, _, selected)
  if selected then return "selected" end
  if entry == snapshot.root then return "focus" end
end

-- Keep parent/child order intact while the process table refreshes.
local columns = {
  { title = "Command", key = "name", min = 12, format = command, style = style },
  { title = "PID", key = "pid", min_columns = 22, width = 7 },
  { title = "CPU%", key = "cpu", min_columns = 33, width = 6, format = function(n) return ("%.1f"):format(n) end },
  { title = "RSS", key = "rss", min_columns = 41, width = 7, format = memory },
  { title = "State", key = "state", min_columns = 56, width = 5 },
  { title = "Elapsed", key = "age", min_columns = 70, width = 12 },
}
for i, col in ipairs(columns) do
  col.sortable = false
  if i > 1 then col.align = "right" end
end

local tree = ui.table {
  columns = columns,
  wheel_select = true,
  id_of = function(entry) return entry.identity end,
}

local function rebuild()
  local items = {}
  local function walk(entry, guide, rails)
    entry.guide = guide
    items[#items + 1] = entry
    if collapsed[entry.identity] then return end
    for i, child in ipairs(entry.children) do
      local last = i == #entry.children
      walk(child, rails .. (last and "└─" or "├─"), rails .. (last and "  " or "│ "))
    end
  end
  if snapshot then walk(snapshot.root, "", "") end
  local previous = tree:current()
  tree:set_items(items)
  if previous and tree:current() and tree:current().identity ~= previous.identity then tree:select(1) end
end

local function refresh()
  snapshot, tree.empty = sample()
  local retained = {}
  for _, entry in pairs(snapshot and snapshot.reachable or {}) do
    retained[entry.identity] = collapsed[entry.identity]
  end
  collapsed = retained
  rebuild()
  return true
end

local function send_signal(target)
  -- Recheck the foreground tree and process identity immediately before signaling.
  local live = sample()
  local entry = live and live.reachable[target.pid]
  if not entry or entry == live.root or entry.identity ~= target.identity or entry.state:sub(1, 1) == "Z" then
    message = "Process changed or exited"
    return
  end
  local result, err = rex.exec { "/bin/kill", "-" .. target.signal, tostring(entry.pid) }
  if result and result.ok then
    message = ("Sent %s to PID %d"):format(target.signal, entry.pid)
    refresh()
  else
    message = "Signal failed: " .. (err or result.stderr):gsub("%s+$", "")
  end
end

local function navigate(entry, key)
  local closed = collapsed[entry.identity]
  if #entry.children > 0 and (key == "open" or (key == "right" and closed) or (key == "left" and not closed)) then
    collapsed[entry.identity] = not closed or nil
    rebuild()
  elseif key == "left" then
    local parent = snapshot.reachable[entry.ppid]
    if parent then tree:select_id(parent.identity) end
  elseif key == "right" and #entry.children > 0 then
    tree:select(tree.index + 1)
  end
end

local summary = ui.status {}
local notice = ui.label { style = "warning" }
local app = ui.app {
  body = ui.column { tree, summary, notice },
  keys = keys,
  shortcuts = shortcuts,
  hints = hints,
  kitty_keys = false,
  on_tick = refresh,
  fit_message = ui.fit_head,
}

function app:before_frame(w, h)
  local entry = tree:current()
  summary.hidden = not entry or h < 8
  notice.text = pending and pending.name or message
  notice.hidden = not notice.text or h < 8
  if not summary.hidden then
    local pid = (w >= 48 or w < 22) and "PID " .. entry.pid .. "  " or ""
    summary.left = {
      { pid, "muted" },
      { ("%.1f%% CPU"):format(entry.cpu), "accent" },
      { "  " .. memory(entry.rss) .. " RSS", "special" },
      { "  " .. entry.state .. "  " .. entry.age, "muted" },
    }
  end
  self.counter = not pending and tree:counter() or nil
  -- A single-row footer reserves "F1  " before the confirmation.
  self.prompt_width = h >= 4 and w or w - 4
  self.message = pending and signal_prompt(pending, self.prompt_width) or (notice.hidden and message)
end

function app:on_key(key)
  if not key or key == "idle" or key == "quit" then return false end
  if pending then
    local target = pending
    pending = nil
    if key == "confirm" then
      if self.height > 1 and #signal_prompt(target, self.prompt_width) <= self.prompt_width then
        send_signal(target)
      else
        message = "Widen the pane to confirm"
      end
    end
    return true
  end
  message = nil
  local entry = tree:current()
  if entry and (key == "left" or key == "right" or key == "open") then
    navigate(entry, key)
  elseif key == "TERM" or key == "KILL" then
    if
      tree.visible > 0
      and entry
      and entry ~= snapshot.root
      and entry.pid > 1
      and entry.state:sub(1, 1) ~= "Z"
    then
      pending = { pid = entry.pid, name = entry.name, identity = entry.identity, signal = key }
    else
      message = "Select a running descendant to send a signal"
    end
  else
    return false
  end
  return true
end

app:run { id = "process-tree", app = "rex-processes" }
