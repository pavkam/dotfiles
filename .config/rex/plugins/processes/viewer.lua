local ui = ui or dofile(rex.args.ui_path or os.getenv("HOME") .. "/.config/rex/lib/ui.lua")
local terminal = "com.superlogical.terminal"
local source_block = assert(rex.args.source_block, "Open this viewer with Toggle Processes")
local icons = rex.args.icons ~= false
local function glyph(icon) return icons and icon .. " " or "" end
local ps = {
  "/bin/ps", "-axww", "-o", "pid=", "-o", "ppid=", "-o", "pcpu=", "-o", "rss=",
  "-o", "stat=", "-o", "etime=", "-o", "lstart=", "-o", "comm=",
}

local function sample(app)
  local source = rex.block.call(terminal, "process", { block_id = source_block })
  if not source then return nil, "Source terminal unavailable" end
  local foreground = source.foreground or source.child
  if not foreground then return nil, "Waiting for a process in the source terminal" end

  local result = app:exec(ps, { env = { LC_ALL = "C" }, timeout = 2 })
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
        started = started, name = command:match("[^/]+$") or command,
        executable = command:sub(1, 1) == "/" and ui.text(command) or nil,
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
    entry.parent_name = by_pid[entry.ppid] and by_pid[entry.ppid].name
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
  return { root = root, reachable = reachable, sampled = os.date("%H:%M:%S") }
end

-- ps flattens argv. Once a sensitive option appears, omit the remainder
-- instead of guessing where a quoted or multi-word value ends.
local function display_command(line)
  line = line:gsub("(://)[^/%s]+@", "%1…@")
  for pos, word in line:lower():gmatch("()([%w_%-]+)") do
    local key = word:gsub("[-_]", "")
    if key:match("password$") or key:match("passwd$") or key:match("secret$")
      or key:match("token$") or key:match("apikey$") or key:match("authorization$")
      or key:match("cookie$") or key == "bearer" or key == "auth" or key == "key" then
      line = line:sub(1, pos + #word - 1) .. " …"
      break
    end
  end
  return ui.text(line)
end

-- Batch lookups for this tree only. No arguments or directories are needed
-- for the separate process-identity check before a signal.
local home = os.getenv("HOME")
local function details(app, entries)
  local ids = {}
  for pid in pairs(entries) do ids[#ids + 1] = tostring(pid) end
  local pids = table.concat(ids, ",")
  local files = app:exec({ "lsof", "-nP", "-a", "-p", pids, "-d", "cwd,txt", "-F0pfn" }, { timeout = 2 })
  if not files then
    -- Minimal Linux hosts may have procfs but no lsof.
    files = app:exec({ "sh", "-c", [[
      [ -d /proc/self ] || exit 1
      IFS=,
      for pid in $1; do
        printf 'p%s\0fcwd\0n' "$pid"
        readlink -z "/proc/$pid/cwd" 2>/dev/null || printf '\0'
        printf 'ftxt\0n'
        readlink -z "/proc/$pid/exe" 2>/dev/null || printf '\0'
      done
    ]], "process-files", pids }, { timeout = 2 })
  end
  local paths, executables, pid, descriptor = {}, {}
  for field, value in (files and files.stdout or ""):gmatch("([pfn])([^%z]*)%z") do
    if field == "p" then pid, descriptor = tonumber(value), nil
    elseif field == "f" then descriptor = value
    elseif pid and field == "n" and value:sub(1, 1) == "/" then
      if descriptor == "cwd" then
        if home and (value == home or value:sub(1, #home + 1) == home .. "/") then
          value = "~" .. value:sub(#home + 1)
        end
        paths[pid] = ui.text(value)
      elseif descriptor == "txt" and not executables[pid] then
        -- macOS also reports loaded libraries as subsequent txt records.
        executables[pid] = ui.text(value)
      end
    end
  end
  local args = app:exec({ "/bin/ps", "-ww", "-p", pids, "-o", "pid=", "-o", "lstart=", "-o", "args=" },
    { env = { LC_ALL = "C" }, timeout = 2 })
  for line in (args and args.stdout or ""):gmatch("[^\n]+") do
    local id, started, command = line:match("^%s*(%d+)%s+(%a+%s+%a+%s+%d+%s+%d+:%d+:%d+%s+%d+)%s+(.+)$")
    local entry = entries[tonumber(id)]
    if entry and entry.started == started then
      entry.cwd = paths[entry.pid]
      local path = entry.executable or executables[entry.pid]
      -- Keep an absolute invocation intact. For short names use the executable
      -- from the host, even if argv[0] was replaced with a process title.
      local first = command:match("^%S+")
      if path and command:sub(1, 1) ~= "/" then
        local name = first:gsub("^%-", ""):match("[^/]+$")
        local suffix = name == entry.name and command:sub(#first + 1) or " " .. command
        entry.args = path .. display_command(suffix)
      else
        entry.args = display_command(command)
      end
      entry.executable = path and entry.args:sub(1, #path) == path and path or entry.args:match("^%S+")
    end
  end
end

local function memory(kib)
  if kib >= 1024 * 1024 then return ("%.1fG"):format(kib / (1024 * 1024)) end
  if kib >= 1024 then return ("%.1fM"):format(kib / 1024) end
  return kib .. "K"
end

local function with_signals(bindings)
  bindings["\24"], bindings["[120;5u"] = "TERM", "TERM"
  bindings["\11"], bindings["[107;5u"] = "KILL", "KILL"
  return bindings
end
local keys = with_signals{ [" "] = "open" }
local confirm_keys = { y = "confirm", n = "cancel" }
local term_hint = { "⌃X", "TERM", "warning" }
local kill_hint = { "⌃K", "KILL", "danger" }
local signal_help = {
  { section = "Signals" },
  { "Ctrl+X", "Request termination of a child process (TERM)", style = "warning" },
  { "Ctrl+K", "Force a child process to stop (KILL)", style = "danger" },
  { "y", "Confirm the pending signal" },
  { "n", "Cancel the pending signal" },
}

local shortcuts = {
  title = "Processes",
  { section = "Process tree" },
  { "↑ ↓", "Select a process" },
  { "←", "Collapse a branch or go to its parent" },
  { "→", "Expand a branch or go to its first child" },
  { "Enter", "Open live details below the tree", alias = "Space when unfiltered" },
  { "PgUp PgDn", "Move one page" },
  { "Home End", "Jump to the first or last process" },
  { "Click", "Select a process or toggle its disclosure arrow" },
  { "Double-click", "Open details from either line of a process" },
  { "Wheel", "Move three rows" },
  { "Ctrl+R", "Refresh the process tree" },
  { section = "Reading the tree" },
  { "Command", "The second line shows the executable path and arguments. Enter shows the wrapped command." },
  { "Folder", "The folder beside the command is the working directory." },
  { "CPU", "Up to 24 recent samples. The full chart height is 100% CPU. The number can exceed 100%." },
  { "RSS", "Resident memory in KiB, MiB or GiB" },
  { "Started", "Local start time of the selected process" },
  { "Sampled", "Time of the latest successful refresh" },
  { section = "Pane" },
  { "Ctrl+Space → p", "Toggle Processes in this tab" },
  { "F1", "Show or hide shortcuts" },
  { "Esc", "Close Processes" },
  (table.unpack or unpack)(signal_help),
}

local function signal_prompt(target, columns)
  local prompt = ("y Send %s to %d  n Cancel"):format(target.signal, target.pid)
  if #prompt <= columns then return prompt end
  return ("y %s %d  n Cancel"):format(target.signal, target.pid)
end

local snapshot, message, pending
local collapsed = {}

local programs = {
  zsh = { "", "accent" }, bash = { "", "accent" }, sh = { "", "accent" }, fish = { "", "accent" },
  codex = { "", "focus" }, claude = { "", "special" }, rex = { "", "special" },
  python = { "", "warning" }, node = { "", "success" }, npm = { "", "danger" },
  git = { "", "danger" }, ruby = { "", "danger" }, java = { "", "warning" },
  docker = { "", "info" }, vim = { "", "success" }, nvim = { "", "success" },
}
local generic = { "", "accent" }
local function program_for(entry)
  return programs[entry.name:lower():gsub("^%-", ""):gsub("[%d.]+$", "")] or generic
end
local states = {
  R = { "Running", "success" }, S = { "Sleeping", "accent" }, I = { "Idle", "muted" },
  T = { "Stopped", "warning" }, t = { "Stopped", "warning" }, Z = { "Zombie", "danger" },
  D = { "Waiting", "warning" }, U = { "Waiting", "warning" }, X = { "Exited", "danger" },
}
local function state(code, size, selected)
  local status = states[code:sub(1, 1)]
  local name, style = status and status[1] or code, status and status[2] or "muted"
  if selected and style == "muted" then style = "text" end
  local flags = status and #code > 1 and size >= 13 + #code and "  " .. code or ""
  return { { "● ", style }, { name, selected and "selected" or style }, { flags, selected and "text" or "muted" } }
end

local function command_row(entry, left, rails)
  local prompt = icons and glyph("") or "> "
  local folder = icons and glyph("") or "/ "
  local path = entry.executable or "Command unavailable"
  local cwd = entry.cwd or "Directory unavailable"
  local space = math.max(0, left - ui.width(rails) - ui.width(prompt))
  local gap = 2 + ui.width(folder)
  local budget = space - gap
  local path_width = ui.width(path)
  -- Preserve the executable before spending spare cells on the folder and arguments.
  local dir_width = 0
  if budget >= 10 then
    dir_width = math.min(ui.width(cwd), math.max(5, budget - path_width))
    if not entry.cwd and dir_width < ui.width(cwd) then cwd, dir_width = "—", 1 end
  end
  local width = dir_width > 0 and budget - dir_width or space
  local text = width <= path_width + 1 and ui.fit_tail(path, width) or ui.fit_head(entry.args or path, width)
  local row = { { rails, "muted" }, { prompt, "accent" }, { text, "muted" } }
  if dir_width > 0 then
    row[#row + 1] = "  "
    row[#row + 1] = { folder, "warning" }
    row[#row + 1] = { ui.fit_tail(cwd, dir_width), "muted" }
  end
  return row
end

local history_size = 24

-- Each process is a single selectable record. Text, metrics and chart share
-- two rows, including when a deep tree leaves little space.
local tree
local function record(entry, w, selected, height, searching)
  local count = math.min(height, 2)
  local graph_width = w >= 40 and math.min(history_size, math.floor(w / 5)) or 0
  local metrics = w >= 62 and 12 or w >= 24 and 8 or 0
  local left = w - metrics - (graph_width > 0 and graph_width + 3 or 0)
  local filtered = searching or tree.query ~= ""
  local guide = filtered and "" or ui.fit_tail(entry.guide, math.max(0, left - 14))
  local folded = not filtered and collapsed[entry.identity]
  local mark = #entry.children > 0 and (folded and "▸ " or "▾ ") or "  "
  local program = program_for(entry)
  local icon = left >= 9 and glyph(program[1]) or ""
  local prefix = not filtered and left >= 6 and mark or ""
  entry.toggle = not filtered and #entry.children > 0 and prefix ~= "" and ui.width(guide) + 3 or nil
  local title = {
    { guide, "muted" }, { prefix, "accent" }, { icon, program[2] },
  }
  local room = left - ui.measure(title)
  local badge = folded and "  +" .. #entry.children or ""
  local pid = "  PID " .. entry.pid
  if w < 48 or room < #pid + #badge + 7 then pid = "" end
  local status = state(entry.state, room >= 40 and 17 or 11, selected)
  local available = room - #badge - #pid
  if w < 66 or available < ui.measure(status) + 8 then status = {} end
  local gap = #status > 0 and 2 or 0
  local name = ui.fit_head(entry.name, math.max(1, available - ui.measure(status) - gap))
  title[#title + 1] = { name, selected and "selected" or "title" }
  title[#title + 1] = { badge, "warning" }
  title[#title + 1] = { pid, "muted" }
  title[#title + 1] = string.rep(" ", math.max(0, left - ui.measure(title) - ui.measure(status)))
  for _, span in ipairs(status) do title[#title + 1] = span end

  local rows = { title }
  if count == 2 then
    local rails = filtered and "" or ui.fit_tail(entry.rails, ui.width(guide) + ui.width(prefix))
    rows[2] = command_row(entry, left, rails)
  end
  local chart = ui.sparkbars(entry.history, graph_width, count, 100)
  local values = { ("%.1f%%"):format(entry.cpu), memory(entry.rss) }
  local labels = { "CPU", "RSS" }
  local styles = { entry.cpu >= 100 and "danger" or entry.cpu >= 70 and "warning" or "accent", "special" }
  for i, row in ipairs(rows) do
    if metrics > 0 then
      local pad = math.max(0, left - ui.measure(row))
      local value = ui.fit_tail(values[i], metrics - 1)
      local label = #labels[i] + #value + 2 <= metrics and labels[i] .. " " or ""
      row[#row + 1] = string.rep(" ", pad + metrics - ui.width(label) - ui.width(value))
      row[#row + 1] = { label, "muted" }
      row[#row + 1] = { value, styles[i] }
    end
    if graph_width > 0 then
      row[#row + 1] = { "  │", "muted" }
      row[#row + 1] = { chart[i], i == 1 and "focus" or "accent" }
    end
  end
  return rows
end

tree = ui.records {
  search_text = function(entry)
    return table.concat({ entry.name, entry.pid, entry.args or entry.executable or "", entry.cwd or "" }, " ")
  end,
  render = record, whole_records = true, wheel_select = true, center_empty = true,
  id_of = function(entry) return entry.identity end,
}

local function rebuild()
  local items = {}
  local function walk(entry, guide, rails)
    entry.guide = guide
    entry.rails = rails .. (#entry.children > 0 and not collapsed[entry.identity] and "│ " or "  ")
    items[#items + 1] = entry
    if tree.query == "" and collapsed[entry.identity] then return end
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

function tree:filter(text)
  self.query, self.follow = text, true
  rebuild()
end

local function refresh(app)
  local previous = snapshot
  snapshot, tree.empty = sample(app)
  if snapshot then details(app, snapshot.reachable) end
  local retained = {}
  for pid, entry in pairs(snapshot and snapshot.reachable or {}) do
    local old = previous and previous.reachable[pid]
    local same = old and old.identity == entry.identity
    entry.history = same and old.history or {}
    if #entry.history == history_size then table.remove(entry.history, 1) end
    entry.history[#entry.history + 1] = entry.cpu
    if #entry.children > 0 then retained[entry.identity] = collapsed[entry.identity] end
  end
  collapsed = retained
  rebuild()
  return true
end

local function can_signal(entry, root)
  return root and entry and entry ~= root and entry.pid > 1 and entry.state:sub(1, 1) ~= "Z"
end

local function process_hints(entry, root, details)
  local hints = { details and ui.select_hint or ui.move_hint }
  if details then
    hints[#hints + 1] = { "⌃R", "Refresh", "accent" }
  elseif entry then
    hints[#hints + 1] = { "↵", "Details", "accent" }
    if #entry.children > 0 or entry ~= root then hints[#hints + 1] = ui.tree_hint end
  end
  if can_signal(entry, root) then
    hints[#hints + 1] = term_hint
    hints[#hints + 1] = kill_hint
  end
  hints[#hints + 1] = ui.close_hint
  return hints
end

local function send_signal(app, target)
  -- Recheck the foreground tree and process identity immediately before signaling.
  local live = sample(app)
  local entry = live and live.reachable[target.pid]
  if not live or not can_signal(entry, live.root) or entry.identity ~= target.identity then
    message = "Process changed or exited"
    return
  end
  local result, err = rex.exec { "/bin/kill", "-" .. target.signal, tostring(entry.pid) }
  if result and result.ok then
    message = ("Sent %s to PID %d"):format(target.signal, entry.pid)
    app:refresh("signal")
  else
    message = "Signal failed: " .. (err or result.stderr):gsub("%s+$", "")
  end
end

local function signal_footer(view, bindings, w, h)
  view.keys = pending and confirm_keys or bindings
  -- A single-row footer reserves "F1  " before the confirmation.
  view.prompt_width = h >= 4 and w or w - 4
  return pending and signal_prompt(pending, view.prompt_width)
end

local function signal_key(self, key, entry, root)
  if not key or key == "idle" or key == "close" then return false end
  if pending then
    local target = pending
    pending = nil
    if key == "confirm" then
      if self.height > 1 and #signal_prompt(target, self.prompt_width) <= self.prompt_width then
        send_signal(self, target)
      else
        message = "Widen the pane to confirm"
      end
    end
    return true
  end
  message = nil
  if key ~= "TERM" and key ~= "KILL" then return false end
  if can_signal(entry, root) then
    pending = { pid = entry.pid, name = entry.name, identity = entry.identity, signal = key }
  else
    message = "Select a running descendant to send a signal"
  end
  return true
end

local function navigate(entry, key)
  local closed = collapsed[entry.identity]
  if #entry.children > 0 and (key == "toggle" or (key == "right" and closed) or (key == "left" and not closed)) then
    collapsed[entry.identity] = not closed or nil
    rebuild()
  elseif key == "left" then
    local parent = snapshot.reachable[entry.ppid]
    if parent then tree:select_id(parent.identity) end
  elseif key == "right" and #entry.children > 0 then
    tree:select(tree.index + 1)
  end
end

function tree:on_row_click(entry, y, x)
  if entry.toggle and entry.toggle == x and self.preview_hits[y - 1] ~= self.index then
    navigate(entry, "toggle")
    return true
  end
end

local summary, timing = ui.status {}, ui.status {}
local notice = ui.label { style = "warning" }
local app = ui.app {
  body = ui.column { tree, summary, timing, notice },
  keys = keys,
  shortcuts = shortcuts,
  icons = icons,
  search = function() if not pending then return tree end end,
  selection_value = function()
    local item = tree:current()
    if item and not pending then return item.pid end
  end,
  hints = function() return process_hints(tree:current(), snapshot and snapshot.root) end,
  kitty_keys = false,
  on_refresh = refresh,
  on_tick = function(self) return self:refresh("auto") end,
  fit_message = ui.fit_head,
}

local function start_time(value)
  local month, day, clock, year = value:match("^%a+%s+(%a+)%s+(%d+)%s+(%S+)%s+(%d+)$")
  if not month then return value end
  return ("%02d %s %s  %s"):format(tonumber(day), month, year, clock)
end

local function read_metrics(view, entry)
  local result = view:exec({
    "/bin/ps", "-p", tostring(entry.pid), "-ww", "-o", "lstart=", "-o", "user=", "-o", "pgid=",
    "-o", "nice=", "-o", "vsz=", "-o", "time=", "-o", "tty=",
  }, { env = { LC_ALL = "C" }, timeout = 2 })
  if not result or not result.ok then return end
  local started, user, group, nice, vsz, cpu_time, tty = result.stdout:match(
    "^%s*(%a+%s+%a+%s+%d+%s+%d+:%d+:%d+%s+%d+)%s+(%S+)%s+(%d+)%s+(%S+)%s+(%d+)%s+(%S+)%s+(%S+)")
  if started ~= entry.started then return end
  entry.owner, entry.group, entry.nice = user, group, nice
  entry.virtual, entry.cpu_time = memory(tonumber(vsz)), cpu_time
  entry.tty = tty:match("^%?+$") and "None" or tty
end

local function detail_rows(entry)
  local function heading(icon, label)
    return { { glyph(icon), "accent" }, { label, "heading" } }
  end
  local function field(icon, label, value, style)
    return { icon = icons and icon or "", label = label, value = value or "—", style = style }
  end
  local parent = tostring(entry.ppid) .. (entry.parent_name and "  " .. entry.parent_name or "")
  local children = {}
  for i, child in ipairs(entry.children) do
    local branch = i == #entry.children and "└─ " or "├─ "
    children[i] = { { branch, "muted" }, { child.name, "bright" }, { "  PID " .. child.pid, "muted" },
      { ("  %.1f%%"):format(child.cpu), "accent" }, { "  " .. memory(child.rss), "special" } }
  end
  return ui.detail_document{ sections = {
    { title = heading("", "Command line"), paragraphs = { entry.args or entry.executable or "Unavailable" } },
    { title = heading("", "Working directory"), paragraphs = { { { entry.cwd or "Unavailable", "warning" } } } },
    { title = heading("", "Resources"), fields = {
      field("", "CPU", ("%.1f%%"):format(entry.cpu), "focus"), field("◷", "CPU time", entry.cpu_time),
      field("▤", "Resident", memory(entry.rss), "special"), field("▥", "Virtual", entry.virtual),
      field("◴", "Started", start_time(entry.started)), field("◷", "Elapsed", entry.age),
    } },
    { title = heading("", "Process tree"), fields = {
      field("↑", "Parent PID", parent), field("⑂", "Process group", entry.group),
      field("♙", "Owner", entry.owner), field("▣", "Terminal", entry.tty),
      field("↕", "Nice", entry.nice), field("⑂", "Children", #entry.children),
    }, paragraphs = children },
  } }
end

local function run_details()
  local pid = tonumber(rex.args.detail_pid)
  local header, rule = ui.status{ icons = icons }, ui.rule()
  local body = ui.rich_text{ word_wrap = true }
  local latest, displayed = {}, nil
  local last_poll = 0
  local root, unavailable
  local bindings = with_signals{}
  local viewer = ui.app{
    body = ui.column{ header, rule, body },
    keys = bindings,
    selection_value = function() if not pending then return latest.pid end end,
    hints = function() return process_hints(latest, root, true) end,
    on_key = function(self, key) return signal_key(self, key, latest, root) end,
    shortcuts = ui.reader_shortcuts{
      title = "Process details",
      { "Ctrl+R", "Refresh the selected process now" },
      (table.unpack or unpack)(signal_help),
    },
    on_refresh = function(self)
      last_poll = os.time()
      local live, err = sample(self)
      local entry = live and live.reachable[pid]
      if not entry or entry.identity ~= rex.args.detail_identity then
        root, pending = nil, nil
        unavailable = err or "Process exited or changed"
        return
      end
      details(self, { [pid] = entry })
      read_metrics(self, entry)
      entry.sampled = live.sampled
      root, unavailable = live.root, nil
      latest = entry
    end,
    on_tick = function(self, now)
      if now - last_poll >= 2 then return self:refresh("auto") end
    end,
    before_frame = function(self, w, h)
      self.message = signal_footer(self, bindings, w, h) or message or unavailable
      -- Keep the displayed snapshot under the pointer stable until copying is finished.
      if latest ~= displayed and latest.pid and not body:selection() and not self.grab then
        body:set_content(detail_rows(latest), true)
        displayed = latest
      end
      local entry = displayed or latest
      local program = entry.pid and program_for(entry) or generic
      header.segments = { { text = entry.name or "Process", icon = program[1] }, { text = "PID " .. pid } }
      header.right = {}
      if entry.pid and w >= 36 then
        header.right = unavailable and { { "Last sample", "warning" } } or state(entry.state, 17)
        if w >= 62 then
          header.right[#header.right + 1] = { "   " .. glyph("") .. entry.sampled, "muted" }
        end
      end
      rule.hidden = h < 7
    end,
  }
  viewer:run{ id = "process-details", app = "rex-processes" }
end

if rex.args.detail_pid then return run_details() end

local function inspect(entry)
  -- Pass only the identity to the new pane. Read the masked command on its own host.
  local command = ui.relaunch{
    source_block = source_block, detail_pid = entry.pid, detail_identity = entry.identity, icons = icons,
  }
  local result, err = rex.session.new_split{
    anchor_id = rex.block_id, direction = "vertical", side = "after", ratio = 0.45, focus = true,
    layout = { block = {
      flavor = terminal .. ".shell", label = "Process details · " .. entry.pid,
      options = { command = command },
    } },
  }
  if not result then
    message = err or "Cannot open process details"
    return nil, message
  end
end

tree.source_search = {
  title = "Foreground processes",
  label = function(item) return item.pid .. "  " .. item.name end,
  copy = function(item) return tostring(item.pid) end, open = inspect,
  run = function(_, query, _, done)
    local live, err = sample(app)
    if not live then return done(nil, err) end
    details(app, live.reachable)
    local rows = {}
    for pid, entry in pairs(live.reachable) do
      local prior = snapshot and snapshot.reachable[pid]
      entry.history = prior and prior.identity == entry.identity and prior.history or { entry.cpu }
      entry.sampled = live.sampled
      rows[#rows + 1] = entry
    end
    table.sort(rows, function(a, b) return a.pid < b.pid end)
    return done(ui.match_items(rows, query, tree.search_text))
  end,
}

function app:before_frame(w, h)
  notice.text = pending and pending.name or message
  notice.hidden = not notice.text or h < 8
  self.counter = not pending and tree:counter() or nil
  self.message = signal_footer(self, keys, w, h) or (notice.hidden and message)
end

function app:on_layout(w, h)
  local entry = self:current_item(tree)
  local room = h - (notice.hidden and 0 or 1)
  summary.hidden = not entry or w >= 68 or room < 4
  timing.hidden = not entry or w < 24 or room < (summary.hidden and 4 or 5)
  if not entry then return end
  if not summary.hidden then
    summary.left = { { w < 50 and " PID " .. entry.pid or " Parent PID " .. entry.ppid, "muted" } }
    summary.right = state(entry.state, w >= 32 and 17 or 11)
  end
  if not timing.hidden then
    timing.left = { { glyph(""), "accent" }, { w >= 32 and "Started " or "", "muted" },
      { start_time(entry.started), "text" } }
    if w >= 48 then
      timing.left[#timing.left + 1] = { "   Elapsed ", "muted" }
      timing.left[#timing.left + 1] = { entry.age, "text" }
    end
    timing.right = w >= 70 and {
      { glyph(""), "accent" }, { "Sampled ", "muted" }, { (entry.sampled or snapshot.sampled) .. " ", "text" },
    } or nil
  end
end

function app:on_key(key)
  local entry = tree:current()
  if signal_key(self, key, (tree.visible or 0) > 0 and entry, snapshot and snapshot.root) then return true end
  if entry and key == "open" then
    inspect(entry)
  elseif entry and (key == "left" or key == "right") then
    navigate(entry, key)
  else
    return false
  end
  return true
end

app:run { id = "process-tree", app = "rex-processes" }
