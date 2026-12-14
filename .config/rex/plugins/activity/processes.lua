local ui, rex, tabs, navigate_tabs, options = ...
local terminal = "com.superlogical.terminal"
local source_block = rex.args.source_block or rex.args.work_block
local icons = rex.args.icons ~= false
local function glyph(icon) return icons and icon .. " " or "" end
local ps = {
  "/bin/ps", "-axww", "-o", "pid=", "-o", "ppid=", "-o", "pcpu=", "-o", "rss=", "-o", "uid=",
  "-o", "stat=", "-o", "etime=", "-o", "lstart=", "-o", "comm=",
}
-- "pane" follows the source terminal's foreground process. "all" lists every
-- process the viewer's user owns as a forest, busiest branches first.
local scope = rex.args.scope == "all" and "all" or "pane"
local own_uid
local function read_uid()
  if own_uid == nil then
    local id = rex.exec({ "id", "-u" }, { timeout = 2 })
    own_uid = id and id.ok and tonumber(id.stdout:match("%d+")) or false
  end
  return own_uid or nil
end

-- The source terminal's foreground process, or nil and the reason the pane
-- scope cannot show a tree.
local function source_foreground()
  local foreground, source
  if source_block then
    source = rex.block.call(terminal, "process", { block_id = source_block })
    foreground = source and (source.foreground or source.child)
  end
  if scope == "pane" then
    if not source_block then return nil, "Open Activity from a terminal to see its process tree" end
    if not source then return nil, "Source terminal unavailable" end
    if not foreground then return nil, "Waiting for a process in the source terminal" end
  end
  return foreground or false
end

-- ps's lstart text for a start time read from /proc as an epoch, so both
-- passes name a process the same way: "Sat Dec 13 19:06:03 2026".
local day_names = { "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" }
local month_names = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }
local function lstart_of(epoch)
  local t = os.date("*t", tonumber(epoch))
  return ("%s %s %2d %02d:%02d:%02d %d"):format(day_names[t.wday], month_names[t.month], t.day, t.hour, t.min, t.sec, t.year)
end

local function build_snapshot(text, foreground, uid)
  uid = uid or own_uid
  local by_pid, children = {}, {}
  for _, line in ipairs(ui.lines(text)) do
    local pid, ppid, cpu, rss, uid, state, age, started, command = line:match(
      "^%s*(%d+)%s+(%d+)%s+([%d.]+)%s+(%d+)%s+(%d+)%s+(%S+)%s+(%S+)%s+"
        .. "(%a+%s+%a+%s+%d+%s+%d+:%d+:%d+%s+%d+)%s+(.+)$")
    local epoch
    if not pid then
      -- The /proc pass gives the start as "@epoch".
      pid, ppid, cpu, rss, uid, state, age, epoch, command = line:match(
        "^%s*(%d+)%s+(%d+)%s+([%d.]+)%s+(%d+)%s+(%d+)%s+(%S+)%s+(%S+)%s+@(%d+)%s+(.+)$")
      started = epoch and lstart_of(epoch)
    end
    if pid then
      local key, parent_key = pid, ppid
      pid, ppid = tonumber(pid), tonumber(ppid)
      local entry = {
        key = key, pid = pid, ppid = ppid, cpu = tonumber(cpu), rss = tonumber(rss), uid = tonumber(uid),
        epoch = epoch and true or nil,
        state = state, age = age,
        started = started, name = command:match("[^/]+$") or command,
        executable = command:sub(1, 1) == "/" and ui.text(command) or nil,
        identity = pid .. " " .. started .. " " .. command,
      }
      -- Key PID maps by string: some Lua hosts grow a table's array part up
      -- to the largest integer key, and PIDs reach the millions.
      by_pid[key] = entry
      children[parent_key] = children[parent_key] or {}
      children[parent_key][#children[parent_key] + 1] = entry
    end
  end

  local root = foreground and by_pid[tostring(foreground.pid)]
  if scope == "pane" and not root then return nil, "Waiting for the foreground process" end

  local reachable = {}
  local function owned(entry) return scope == "pane" or entry.uid == uid end
  local function attach(entry)
    reachable[entry.key] = entry
    local parent = by_pid[tostring(entry.ppid)]
    entry.parent_name = parent and parent.name
    entry.children = {}
    for _, child in ipairs(children[entry.key] or {}) do
      if not reachable[child.key] and owned(child) then
        entry.children[#entry.children + 1] = child
        attach(child)
      end
    end
    table.sort(entry.children, function(a, b) return a.pid < b.pid end)
  end
  local roots = {}
  if scope == "pane" then
    roots[1] = root
  else
    if not uid and not read_uid() then return nil, "Could not determine the current user" end
    uid = uid or own_uid
    for _, entry in pairs(by_pid) do
      local parent = by_pid[tostring(entry.ppid)]
      if owned(entry) and (not parent or not owned(parent) or parent == entry) then roots[#roots + 1] = entry end
    end
    table.sort(roots, function(a, b) return a.pid < b.pid end)
  end
  for _, entry in ipairs(roots) do attach(entry) end
  if #roots == 0 then return nil, "No processes found for this user" end
  local count = 0
  for _ in pairs(reachable) do count = count + 1 end
  -- What runs the pane's process, top first (the multiplexer, its shell, ...),
  -- for the Ancestry section. Eight levels at most.
  local ancestors = {}
  local up = scope == "pane" and root and by_pid[tostring(root.ppid)]
  while up and #ancestors < 8 do
    table.insert(ancestors, 1, { pid = up.pid, name = up.name })
    if up.pid <= 1 then break end
    up = by_pid[tostring(up.ppid)]
  end
  return { root = root, roots = roots, reachable = reachable, count = count, ancestors = ancestors,
    sampled = os.date("%H:%M:%S") }
end


-- Mean of the latest samples for a branch, so the busiest branches rise
-- without reordering the list on every refresh.
local function rank_branches(entries)
  local function load(entry)
    local history, sum, count = entry.history or {}, 0, 0
    for i = math.max(1, #history - 4), #history do sum, count = sum + history[i], count + 1 end
    local total = count > 0 and sum / count or entry.cpu
    for _, child in ipairs(entry.children) do total = total + load(child) end
    entry.load = total
    return total
  end
  local function order(list)
    table.sort(list, function(a, b)
      if math.abs(a.load - b.load) >= 0.5 then return a.load > b.load end
      return a.pid < b.pid
    end)
    for _, entry in ipairs(list) do order(entry.children) end
  end
  for _, entry in ipairs(entries) do load(entry) end
  order(entries)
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
local function parse_files(text)
  local paths, executables, pid, descriptor = {}, {}
  local link
  for _, piece in ipairs(ui.lines(text, "\0")) do
    piece = piece:gsub("^\n", "")
    local field, value = piece:sub(1, 1), piece:sub(2)
    local link_pid, link_kind = piece:match("^q/proc/(%d+)/(%a+)$")
    if link_pid then
      link = { link_pid, link_kind }
    elseif link then
      -- The target after a "q/proc/PID/cwd|exe" record from find.
      local target = piece
      if link[2] == "cwd" then
        if home and (target == home or target:sub(1, #home + 1) == home .. "/") then target = "~" .. target:sub(#home + 1) end
        paths[link[1]] = ui.text(target)
      else
        executables[link[1]] = ui.text(target)
      end
      link = nil
    elseif field == "p" then pid, descriptor = value, nil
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
  return paths, executables
end

-- Every listed process yields a "p" record, including one whose files cannot be read.
local function files_read(text)
  local read = {}
  for _, piece in ipairs(ui.lines(text, "\0")) do
    local pid = piece:match("^\n?p(%d+)$") or piece:match("^q/proc/(%d+)/")
    if pid then read[pid] = true end
  end
  return read
end

-- Apply "pid lstart args" lines to matching entries. Folders and executables
-- replace earlier values only for the processes whose files were read.
local function apply_args(text, entries, paths, executables, read)
  for _, line in ipairs(ui.lines(text)) do
    local id, started, command = line:match("^%s*(%d+)%s+(%a+%s+%a+%s+%d+%s+%d+:%d+:%d+%s+%d+)%s+(.+)$")
    local entry = id and entries[id]
    -- /proc rows carry an exact start; ps prints it in its own time zone.
    if entry and (entry.started == started or entry.epoch) then
      if not read or read[entry.key] then entry.cwd = paths[entry.key] end
      local path = entry.executable or executables[entry.key] or entry.binary
      entry.binary = path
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

local function details(app, entries)
  local ids = {}
  for pid in pairs(entries) do ids[#ids + 1] = tostring(pid) end
  local pids = table.concat(ids, ",")
  local function open_files()
    return app:exec({ "lsof", "-nP", "-a", "-p", pids, "-d", "cwd,txt", "-F0pfn" }, { timeout = 2 })
  end
  local function procfs()
    -- Minimal Linux hosts may have procfs but no lsof.
    local result = app:exec({ "sh", "-c", [[
      [ -d /proc/self ] || exit 1
      IFS=,
      for pid in $1; do
        printf 'p%s\0fcwd\0n' "$pid"
        readlink -z "/proc/$pid/cwd" 2>/dev/null || printf '\0'
        printf 'ftxt\0n'
        readlink -z "/proc/$pid/exe" 2>/dev/null || printf '\0'
      done
    ]], "process-files", pids }, { timeout = 2 })
    return result and result.ok and result or nil
  end
  -- lsof scans every open file of each process (most of a second even for
  -- one), so read procfs wherever it exists.
  local files = procfs() or open_files()
  local paths, executables = parse_files(files and files.stdout or "")
  local args = app:exec({ "/bin/ps", "-ww", "-p", pids, "-o", "pid=", "-o", "lstart=", "-o", "args=" },
    { env = { LC_ALL = "C" }, timeout = 2 })
  apply_args(args and args.stdout or "", entries, paths, executables)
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
local keys = with_signals{ F7 = "toggle_all" }
local confirm_keys = { ["\25"] = "confirm", ["[121;5u"] = "confirm" }
local term_hint = { "⌃X", "TERM", "warning" }
local kill_hint = { "⌃K", "KILL", "danger" }
local signal_help = {
  { section = "Signals" },
  { "Ctrl+X", "Request termination of a child process (TERM)", style = "warning" },
  { "Ctrl+K", "Force a child process to stop (KILL)", style = "danger" },
  { "Ctrl+Y", "Confirm the pending signal" },
  { "Esc", "Cancel the pending signal" },
}

local shortcuts = {
  title = "Processes",
  { section = "Process tree" },
  { "↑ ↓", "Select a process" },
  { "←", "Collapse a branch or go to its parent" },
  { "→", "Expand a branch or go to its first child" },
  { "Enter", "Open live details below the tree" },
  { "PgUp PgDn", "Move one page" },
  { "Home End", "Jump to the first or last process" },
  { "Click", "Select a process or toggle its disclosure arrow" },
  { "Double-click", "Open details from either line of a process" },
  { "Wheel", "Move three rows" },
  { "F3", "Refresh the process tree" },
  { "F7", "Switch between this pane's processes and all of your processes" },
  { section = "Reading the tree" },
  { "Scope", "The badge under the tabs names the scope and counts its processes. All processes lists every process you own, busiest branches first." },
  { "Details", "When the tree leaves room, the selected process's details fill the space below it." },
  { "Command", "The second line shows the executable path and arguments. Enter shows the wrapped command." },
  { "Folder", "The folder beside the command is the working directory." },
  { "CPU", "Up to 24 recent samples. The full chart height is 100% CPU. The number can exceed 100%." },
  { "RSS", "Resident memory in KiB, MiB or GiB" },
  { "Started", "Local start time of the selected process" },
  { "Sampled", "Time of the latest successful refresh" },
  { section = "Pane" },
  { "Tab Shift+Tab", "Switch Activity tabs" },
  { "Ctrl+Space → A", "Toggle Activity in this tab" },
  { "F1", "Show or hide shortcuts" },
  { "Esc", "Close Activity" },
  (table.unpack or unpack)(signal_help),
}

local function signal_prompt(target, columns)
  local prompt = ("⌃Y Send %s to %d  Esc Cancel"):format(target.signal, target.pid)
  if ui.width(prompt) <= columns then return prompt end
  return ("⌃Y %s %d  Esc Cancel"):format(target.signal, target.pid)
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

local history_size = 60

-- Each process is a single selectable record. Text, metrics and chart share
-- two rows, including when a deep tree leaves little space.
local tree
local function record(entry, w, selected, height, searching)
  local count = math.min(height, 2)
  local filtered = searching or tree.query ~= ""
  -- A fixed group follows the name: state chip, CPU meter and value, RSS and
  -- a one-row sparkline (12 cells, 24 samples). Each part drops in narrow panes.
  local chip = w >= 100 and 17 or w >= 70 and 11 or 0
  local meter = w >= 56 and 8 or 0
  local rss = w >= 30 and 7 or 0
  local spark = w >= 44 and 12 or 0
  local group = (chip > 0 and chip + 2 or 0) + (meter > 0 and meter + 1 or 0) + 6 + (rss > 0 and rss + 2 or 0)
    + (spark > 0 and spark + 2 or 0)
  -- The name column is as wide as the longest visible title, so the group
  -- starts right after it rather than at the far edge of a wide pane.
  local left = math.max(8, math.min(w - group, tree.title_width or w))
  local guide = filtered and "" or ui.fit_tail(entry.guide, math.max(0, left - 14))
  local folded = not filtered and collapsed[entry.identity]
  local mark = #entry.children > 0 and (folded and "▸ " or "▾ ") or "  "
  local program = program_for(entry)
  local icon = left >= 9 and glyph(program[1]) or ""
  local prefix = not filtered and left >= 6 and mark or ""
  entry.toggle = not filtered and #entry.children > 0 and prefix ~= "" and ui.width(guide) + 3 or nil
  local title = { { guide, "muted" }, { prefix, "accent" }, { icon, program[2] } }
  local room = left - ui.measure(title)
  local badge = folded and "  +" .. #entry.children or ""
  local pid = "  PID " .. entry.pid
  if w < 48 or room < #pid + #badge + math.min(ui.width(entry.name), 8) then pid = "" end
  local name = ui.fit_head(entry.name, math.max(1, room - #badge - #pid))
  title[#title + 1] = { name, selected and "selected" or "title" }
  title[#title + 1] = { badge, "warning" }
  title[#title + 1] = { pid, "muted" }
  title[#title + 1] = string.rep(" ", math.max(0, left - ui.measure(title)))
  if chip > 0 then
    local status = state(entry.state, chip, selected)
    title[#title + 1] = "  "
    for _, span in ipairs(status) do title[#title + 1] = span end
    title[#title + 1] = string.rep(" ", math.max(0, chip - ui.measure(status)))
  end
  local cpu_style = entry.cpu >= 100 and "danger" or entry.cpu >= 70 and "warning" or "accent"
  if meter > 0 then
    title[#title + 1] = "  "
    for _, span in ipairs(ui.meter_spans(meter, entry.cpu / 100, { ramp = true })) do title[#title + 1] = span end
  end
  local value = ("%.1f%%"):format(entry.cpu)
  title[#title + 1] = { string.rep(" ", math.max(1, 6 - #value)) .. value, cpu_style }
  if rss > 0 then
    local size = memory(entry.rss)
    title[#title + 1] = { "  " .. string.rep(" ", math.max(0, rss - #size)) .. size, "special" }
  end
  if spark > 0 then
    title[#title + 1] = "  "
    for _, span in ipairs(ui.braille_spark(entry.history, spark, { ceiling = 100, style = "focus" })) do
      title[#title + 1] = span
    end
  end
  local rows = { title }
  if count == 2 then
    local rails = filtered and "" or ui.fit_tail(entry.rails, ui.width(guide) + ui.width(prefix))
    rows[2] = command_row(entry, w, rails)
  end
  return rows
end

tree = ui.records {
  search_text = function(entry)
    return table.concat({ entry.name, entry.pid, entry.args or entry.executable or "", entry.cwd or "" }, " ")
  end,
  render = record, whole_records = true, wheel_select = true, center_empty = true,
  id_of = function(entry) return entry.identity end,
  -- Glow when something a row shows changes in kind: its state, a coarse CPU
  -- level, its children or its command and folder. Raw CPU moves every sample.
  highlight_changes = function(entry)
    local cpu = entry.cpu or 0
    local level = cpu >= 50 and "high" or cpu >= 10 and "busy" or cpu >= 1 and "low" or "idle"
    return table.concat({ entry.state:sub(1, 1), level, #entry.children, entry.args or "", entry.cwd or "" }, "\0")
  end,
}

-- quiet: a view-only rebuild (filter, fold) that must not glow.
local function rebuild(quiet)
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
  for _, root in ipairs(snapshot and snapshot.roots or {}) do walk(root, "", "") end
  -- Widest title (guide, arrow, icon, name, PID), at most 40 cells past the guide.
  local widest = 0
  for _, entry in ipairs(items) do
    local guide = tree.query == "" and ui.width(entry.guide) or 0
    widest = math.max(widest, guide + 4 + math.min(40, ui.width(entry.name) + #("  PID " .. entry.pid)) + 2)
  end
  tree.title_width = widest
  local previous = tree:current()
  if quiet then tree:quietly(tree.set_items, items) else tree:set_items(items) end
  if previous and tree:current() and tree:current().identity ~= previous.identity then tree:select(1) end
end

function tree:filter(text)
  self.query, self.follow = text, true
  rebuild(true)
end

-- One background pass reads the process table, every command line, the
-- folders and executables of the processes that need them, and the selected
-- process's metrics, so input never waits on ps, procfs or lsof.
-- Arguments: scope, tree root PID, user ID, PIDs already read, PIDs to
-- reread, metrics PID.
local pass_script = [=[
export LC_ALL=C
# Over SSH ("session"), root the tree at the pane's own session: an
# interactive shell under sshd whose SSH_CONNECTION carries the local
# client's port ($2), else the newest such shell. Our own connection and
# shells without a terminal never qualify. $7 breaks ties by directory, and
# $8, the session chosen last time, wins while it qualifies. In a container
# ($10 = any) the shell's parent may be anything.
if [ "$1" = session ]; then
  matches=
  if [ -n "$2" ] && [ -d /proc/self ]; then
    matches=$(grep -lsz "^SSH_CONNECTION=[^ ]* $2 " /proc/[0-9]*/environ 2>/dev/null | sed 's#^/proc/##; s#/environ$##' | tr '\n' ,)
  fi
  lines=$(ps -eo pid=,ppid=,uid=,tty=,etimes=,comm= 2>/dev/null | awk -v self="$$" -v me="$(id -u)" -v matches=",$matches," -v any="${10}" '
    { parent[$1] = $2; uid[$1] = $3; tty[$1] = $4; age[$1] = $5; name[$1] = $6; order[NR] = $1 }
    END {
      for (p = self; (p in parent) && p > 1; p = parent[p]) mine[p] = 1
      for (i = 1; i <= NR; i++) {
        p = order[i]
        if ((p in mine) || uid[p] != me || tty[p] == "?") continue
        if (name[p] !~ /^-?(sh|bash|zsh|dash|ksh|fish)$/) continue
        if (any == "" && name[parent[p]] !~ /^sshd/) continue
        print (index(matches, "," p ",") > 0 ? 1 : 0), -age[p], p
      }
    }')
  # A shared ControlMaster carries several panes: trust the port only when it
  # matches a single session ($9 = shared).
  if [ "$9" = shared ] && [ "$(printf '%s\n' "$lines" | grep -c '^1 ')" -gt 1 ]; then
    lines=$(printf '%s\n' "$lines" | sed 's/^1 /0 /')
  fi
  candidates=$(printf '%s\n' "$lines" | sort -k1,1nr -k2,2nr | awk 'NF { print $3 }')
  # Keep the session chosen before ($8) while it still qualifies.
  root=
  for p in $candidates; do
    if [ "$p" = "$8" ]; then root=$p; break; fi
  done
  if [ -z "$root" ]; then
    for p in $candidates; do
      [ -z "$root" ] && root=$p
      if [ -n "$7" ] && [ "$(readlink "/proc/$p/cwd" 2>/dev/null)" = "$7" ]; then root=$p; break; fi
    done
  fi
  set -- pane "$root" "$3" "$4" "$5" "${6:-$root}"
elif [ "$1" = all ] && [ -z "$3" ]; then
  set -- all "$2" "$(id -u)" "$4" "$5" "$6"
fi
fields="-o pid= -o ppid= -o pcpu= -o rss= -o uid= -o stat= -o etime= -o lstart= -o comm="
if [ "$1" = pane ] && [ -n "$2" ] && [ -r /proc/self/stat ]; then
  # Linux: one awk reads every /proc/PID/stat (no ps), walks the pane's tree
  # and the chain above it (for Ancestry), and prints rows in ps's column
  # order with the start time as "@epoch". Extra lines: "=" the PIDs shown,
  # "+" the PIDs whose command line and folder still need reading (not in
  # $4, plus $5), "~" the metrics of $6. Clock ticks are 100 a second.
  table=$(awk -v root="$2" -v skip=",$4," -v extra="$5" -v metrics="${6:-$2}" '
    function span(s,   d, h, m) {
      d = int(s / 86400); s -= d * 86400; h = int(s / 3600); s -= h * 3600; m = int(s / 60); s -= m * 60
      return (d > 0 ? d "-" : "") (d > 0 || h > 0 ? sprintf("%02d:", h) : "") sprintf("%02d:%02d", m, s)
    }
    {
      line = $0; first = index(line, "("); last = 0
      while ((k = index(substr(line, last + 1), ")")) > 0) last += k
      p = $1; split(substr(line, last + 2), f, " ")
      name[p] = substr(line, first + 1, last - first - 1)
      parent[p] = f[2]; state[p] = f[1]; group[p] = f[3]; leader[p] = f[4]; tty[p] = f[5]; fore[p] = f[6]
      ticks[p] = f[12] + f[13]; nice[p] = f[17]; threads[p] = f[18]; start[p] = f[20]; vsz[p] = f[21]; pages[p] = f[22]
      order[++n] = p
    }
    END {
      getline up < "/proc/uptime"; split(up, u, " ")
      while ((getline l < "/proc/stat") > 0) if (l ~ /^btime /) { split(l, b, " "); btime = b[2] }
      want[root] = 1
      for (changed = 1; changed; ) {
        changed = 0
        for (i = 1; i <= n; i++) { p = order[i]; if (!(p in want) && (parent[p] in want)) { want[p] = 1; changed = 1 } }
      }
      for (p = parent[root]; p != "" && p > 0 && c < 8; p = parent[p]) { want[p] = 1; c++ }
      shown = ""; fresh = ""
      for (p in want) {
        if (!(p in name)) continue
        age = u[1] - start[p] / 100; if (age < 0) age = 0
        st = state[p] (p == leader[p] ? "s" : "") (threads[p] > 1 ? "l" : "") (tty[p] != 0 && group[p] == fore[p] ? "+" : "")
        uid = 0; kib = pages[p] * 4
        file = "/proc/" p "/status"
        while ((getline s < file) > 0) {
          if (s ~ /^Uid:/) { split(s, x, /[ \t]+/); uid = x[2] }
          if (s ~ /^VmRSS:/) { split(s, x, /[ \t]+/); kib = x[2] }
        }
        close(file)
        owner[p] = uid
        printf "%s %s %.1f %d %s %s %s @%d %s\n", p, parent[p], (age > 0 ? ticks[p] / age : 0), kib, uid, st, span(int(age)), btime + int(start[p] / 100), name[p]
        shown = shown (shown == "" ? "" : ",") p
        if (index(skip, "," p ",") == 0) fresh = fresh (fresh == "" ? "" : ",") p
      }
      if (extra != "") fresh = fresh (fresh == "" ? "" : ",") extra
      print "=" shown
      print "+" fresh
      m = metrics
      if (m in name) {
        user = owner[m]
        while ((getline pw < "/etc/passwd") > 0) { split(pw, e, ":"); if (e[3] == owner[m]) { user = e[1]; break } }
        close("/etc/passwd")
        major = int(tty[m] / 256) % 4096; minor = tty[m] % 256 + int(tty[m] / 1048576) * 256
        term = major >= 136 && major <= 143 ? "pts/" ((major - 136) * 256 + minor) : major == 4 ? "tty" minor : "?"
        printf "~@%d %s %s %s %d %s %s\n", btime + int(start[m] / 100), user, group[m], nice[m], int(vsz[m] / 1024), span(int(ticks[m] / 100)), term
      }
    }' /proc/[0-9]*/stat 2>/dev/null)
  wanted=; fresh=
  while IFS= read -r line; do
    case $line in "="*) wanted=${line#=} ;; "+"*) fresh=${line#+} ;; esac
  done <<EOF
$table
EOF
  printf '%s\n@@args\n' "$table"
  [ -n "$fresh" ] && /bin/ps -ww -o pid= -o lstart= -o args= -p "$fresh" 2>/dev/null
  wanted=$fresh
  proc=1
elif [ "$1" = pane ] && [ -n "$2" ]; then
  # The pane's tree is small: list only PIDs and parents for every process,
  # then read the full fields and command lines for the tree and the chain
  # above it (for Ancestry).
  wanted=$(/bin/ps -axo pid= -o ppid= 2>/dev/null | awk -v root="$2" '
    { parent[$1] = $2; order[NR] = $1 }
    END {
      want[root] = 1
      for (changed = 1; changed; ) {
        changed = 0
        for (i = 1; i <= NR; i++) { p = order[i]; if (!(p in want) && (parent[p] in want)) { want[p] = 1; changed = 1 } }
      }
      for (p = parent[root]; p != "" && p > 0 && n < 8; p = parent[p]) { want[p] = 1; n++ }
      sep = ""
      for (p in want) { printf "%s%s", sep, p; sep = "," }
    }')
  table=$(/bin/ps -ww $fields -p "$wanted" 2>/dev/null)
  printf '%s\n@@args\n' "$table"
  /bin/ps -ww -o pid= -o lstart= -o args= -p "$wanted" 2>/dev/null
else
  table=$(/bin/ps -axww $fields) || exit 1
  printf '%s\n@@args\n' "$table"
  /bin/ps -axww -o pid= -o lstart= -o args=
fi
printf '\n@@files\n'
if [ -n "$wanted" ]; then
  pids=$wanted${5:+,$5}
else
pids=$(printf '%s\n' "$table" | awk -v mode="$1" -v root="$2" -v uid="$3" -v skip=",$4," -v extra="$5" '
  { parent[$1] = $2; owner[$1] = $5; order[NR] = $1 }
  END {
    if (mode == "pane") {
      want[root] = 1
      for (changed = 1; changed; ) {
        changed = 0
        for (i = 1; i <= NR; i++) { p = order[i]; if (!(p in want) && (parent[p] in want)) { want[p] = 1; changed = 1 } }
      }
    } else {
      for (i = 1; i <= NR; i++) { p = order[i]; if (owner[p] == uid && index(skip, "," p ",") == 0) want[p] = 1 }
    }
    n = split(extra, more, ",")
    for (i = 1; i <= n; i++) if (more[i] != "") want[more[i]] = 1
    sep = ""
    for (p in want) if (p != "") { printf "%s%s", sep, p; sep = "," }
  }')
fi
if [ -n "$pids" ]; then
  if [ -d /proc/self ]; then
    # One find reads every folder and executable link: "q/proc/PID/cwd" NUL
    # target NUL. Links of other users' processes are skipped.
    links=
    IFS=,
    for pid in $pids; do links="$links /proc/$pid/cwd /proc/$pid/exe"; done
    unset IFS
    find $links -maxdepth 0 -printf 'q%p\0%l\0' 2>/dev/null
  else
    lsof -nP -a -p "$pids" -d cwd,txt -F0pfn 2>/dev/null
  fi
fi
printf '\n@@metrics\n'
if [ -z "$proc" ] && [ -n "$6" ]; then
  /bin/ps -p "$6" -ww -o lstart= -o user= -o pgid= -o nice= -o vsz= -o time= -o tty=
fi
printf '\n@@root\n%s\n' "$2"
[ -n "$3" ] && printf '@@uid\n%s\n' "$3"
exit 0
]=]

local function pass_sections(text)
  local out, at, name = {}, 1, "table"
  while true do
    local s = text:find("\n@@", at, true)
    local e = s and text:find("\n", s + 3, true)
    if not e then out[name] = text:sub(at) return out end
    out[name] = text:sub(at, s)
    name, at = text:sub(s + 3, e - 1), e + 1
  end
end

local read_metrics, parse_metrics
local last_shape, redraw_due

-- The machine the work pane is on, when that is not this host.
local function remote(where)
  return where and where.kind ~= "local" and where.kind ~= "unreachable" and where or nil
end

-- The local ssh client's TCP port identifies the pane's session on the far side.
-- A container has no ssh client port, and a failed lookup is retried after
-- ten seconds. Returns the port (or "") and whether a ControlMaster shares it.
local ports_of, remote_root = {}, nil
local function client_port(where)
  if not ui.host.client_port or where.kind == "container" then return "", false end
  local key = (where.id or "") .. " " .. tostring(where.fg_pid)
  local known = ports_of[key]
  if not known or (not known.port and os.time() - known.at >= 10) then
    local port, shared = ui.host.client_port(rex, where)
    known = { port = port, shared = shared, at = os.time() }
    ports_of[key] = known
  end
  return known.port and tostring(known.port) or "", known.shared
end

-- Arguments for one pass: on this host rooted at the pane's foreground
-- process, over SSH at the pane's remote session. Returns argv, the local
-- foreground process (false when remote), or nil and a reason.
local function pass_command(where, metrics, known, again)
  local base = { "/bin/sh", "-c", pass_script, "activity-pass" }
  local function add(...) for _, word in ipairs({ ... }) do base[#base + 1] = tostring(word or "") end end
  if where then
    local port, shared = "", false
    if scope ~= "all" then port, shared = client_port(where) end
    add(scope == "all" and "all" or "session", port, "", known, again, metrics, where.cwd,
      remote_root and remote_root.id == where.id and remote_root.pid or "", shared and "shared" or "",
      where.kind == "container" and "any" or "")
    return ui.host.command(where, base), false
  end
  local foreground, problem = source_foreground()
  if foreground == nil then return nil, problem end
  local root = foreground and foreground.pid or ""
  add(scope, root, scope == "all" and read_uid() or "", known, again, metrics or root)
  return base, foreground
end

local function pass_failure(where, result, err)
  if where then
    local _, message = ui.host.classify(result, err)
    if message then return message end
  end
  return "Could not read the host's process table"
end

-- Parse a pass into a snapshot with commands, folders and metrics applied.
local function pass_snapshot(text, foreground, where)
  local parts = pass_sections(text or "")
  -- The /proc pass prints the metrics inside the table as a "~" line.
  if not (parts.metrics or ""):find("%S") then parts.metrics = (parts.table or ""):match("~([^\n]*)") end
  if where then
    local root = tonumber((parts.root or ""):match("%d+"))
    if not root then return nil, "No interactive shell found on " .. (ui.host.label(where) or "that host"), parts end
    if scope ~= "all" then remote_root = { id = where.id, pid = root } end
    foreground = { pid = root }
  end
  local fresh, problem = build_snapshot(parts.table or "", foreground or nil, tonumber((parts.uid or ""):match("%d+")))
  return fresh, problem, parts
end

-- A fresh snapshot read at once, for signals, details and search.
local function sample(app, metrics)
  local where = remote(app.where)
  local argv, foreground = pass_command(where, metrics and tostring(metrics) or nil, "", "")
  if not argv then return nil, foreground end
  local result, err = app:exec(argv, { timeout = where and 8 or 4 })
  if not result or not result.ok then return nil, pass_failure(where, result, err) end
  local fresh, problem, parts = pass_snapshot(result.stdout, foreground, where)
  if fresh then
    local files = parts.files or ""
    local paths, executables = parse_files(files)
    apply_args(parts.args or "", fresh.reachable, paths, executables, files_read(files))
    local entry = metrics and fresh.reachable[tostring(metrics)]
    if entry then parse_metrics(parts.metrics or "", entry) end
  end
  return fresh, problem
end

local function refresh(app, reason)
  -- A scheduled pass never piles up behind a slow one.
  if reason == "auto" and app.pending_read then return false end
  local where = remote(app.where)
  local selected = tree:current()
  local known, again = {}, {}
  -- Processes whose command line and folder were read keep them; the pass
  -- reads only new ones and the selection.
  for pid, entry in pairs(snapshot and snapshot.reachable or {}) do
    if entry.files_read and entry.args then known[#known + 1] = tostring(pid) end
  end
  if selected then again[1] = tostring(selected.pid) end
  local metrics_pid = selected and tostring(selected.pid) or nil
  local argv, foreground = pass_command(where, metrics_pid, table.concat(known, ","), table.concat(again, ","))
  if not argv then
    snapshot, tree.empty = nil, foreground
    rebuild()
    return true
  end
  app:read_async(argv, { timeout = where and 8 or 4, stdin = "" }, function(result, err)
    if not result or not result.ok then
      local problem = pass_failure(where, result, err)
      if where then
        -- Never leave a stale remote tree up: name the machine, the reason and the retry.
        snapshot = nil
        tree.empty = { title = (ui.host.label(where) or "Remote host") .. ": " .. problem,
          short = "Unreachable", key = "F3", hint = "Retry" }
        rebuild()
      elseif not snapshot then
        tree.empty = problem
        rebuild()
      end
      return true
    end
    local previous = snapshot
    local parts
    snapshot, tree.empty, parts = pass_snapshot(result.stdout, foreground, where)
    local files = parts.files or ""
    local read = files_read(files)
    local retained = {}
    for pid, entry in pairs(snapshot and snapshot.reachable or {}) do
      local old = previous and previous.reachable[pid]
      local same = old and old.identity == entry.identity
      entry.history = same and old.history or {}
      if #entry.history == history_size then table.remove(entry.history, 1) end
      entry.history[#entry.history + 1] = entry.cpu
      if #entry.children > 0 then retained[entry.identity] = collapsed[entry.identity] end
      if same then
        entry.cwd, entry.binary, entry.files_read = old.cwd, old.binary, old.files_read
        -- Not read again this pass: keep the command line already shown.
        if not read[pid] then entry.args, entry.executable = old.args, old.executable or entry.executable end
      end
      if read[pid] then entry.files_read = true end
    end
    if snapshot then
      local paths, executables = parse_files(files)
      apply_args(parts.args or "", snapshot.reachable, paths, executables, read)
      if scope == "all" then rank_branches(snapshot.roots) end
    end
    collapsed = retained
    rebuild()
    local current = tree:current()
    local shown = metrics_pid or tostring((parts.root or ""):match("%d+") or (foreground and foreground.pid) or "")
    if current and tostring(current.pid) == shown then parse_metrics(parts.metrics or "", current) end
    -- A routine sample redraws on the next tick without the divider sweep;
    -- the sweep marks a different set of processes or a changed state.
    local shape = {}
    for _, item in ipairs(tree.items or {}) do shape[#shape + 1] = item.identity .. item.state:sub(1, 1) end
    shape = table.concat(shape, "\n")
    if reason == "auto" and shape == last_shape then
      redraw_due = true
      return false
    end
    last_shape = shape
    return true
  end, reason ~= "auto")
end

-- The pane's own foreground process is never a target. The full list also
-- requires the process to belong to the current user.
local function can_signal(entry, root)
  if not entry or not entry.pid or entry == root or entry.pid <= 1 or entry.state:sub(1, 1) == "Z" then return false end
  if scope == "all" then return own_uid and entry.uid == own_uid end
  return root ~= nil
end

local function process_hints(entry, root, details)
  local hints = details and { ui.select_hint } or { ui.views_hint, ui.move_hint }
  if not details and entry then
    hints[#hints + 1] = ui.details_hint
    if #entry.children > 0 or entry ~= root then hints[#hints + 1] = ui.tree_hint end
  end
  if can_signal(entry, root) then
    hints[#hints + 1] = term_hint
    hints[#hints + 1] = kill_hint
  end
  hints[#hints + 1] = ui.refresh_hint
  hints[#hints + 1] = ui.close_hint
  return hints
end

local function send_signal(app, target)
  -- Recheck the foreground tree and process identity immediately before signaling.
  local live = sample(app)
  local entry = live and live.reachable[tostring(target.pid)]
  if not live or not can_signal(entry, live.root) or entry.identity ~= target.identity then
    message = "Process changed or exited"
    return
  end
  local where = remote(app.where)
  local kill = { "/bin/kill", "-" .. target.signal, tostring(entry.pid) }
  -- The remote login shell runs its own kill, wherever the binary lives.
  if where then kill = ui.host.command(where, { "kill", "-" .. target.signal, tostring(entry.pid) }) end
  local result, err = rex.exec(kill, { timeout = where and 8 or 3 })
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
      if self.height > 1 and ui.width(signal_prompt(target, self.prompt_width)) <= self.prompt_width then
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
    rebuild(true)
  elseif key == "left" then
    local parent = snapshot.reachable[tostring(entry.ppid)]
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
-- A short tree leaves room for the selected process's details below it.
local info_title = ui.section { title = "Details", height = 2, hidden = true }
local info = ui.rich_text { word_wrap = true, hidden = true }
local app
local scope_box = tabs and ui.checkbox {
  label = "&All processes", short = "All", shortcut = "F7", action = "toggle_all", checked = scope == "all",
  on_change = function(_, checked)
    scope, collapsed, message = checked and "all" or "pane", {}, nil
    tree.source_search.title = checked and "All processes" or "Foreground processes"
    app:refresh("scope")
  end,
}

local function count_text(n, noun)
  return ("%d %s%s"):format(n, noun, n == 1 and "" or "es")
end
local scope_spans
local function scope_badge(available)
  -- Lead with the shared route badge (Local, SSH → host, Rex → host), then the scope.
  local where = app and (remote(app.where) or ui.host.here(rex))
  if not where then return scope_spans(available) end
  local host = ui.host.badge(where, math.max(0, available - 12), icons) or {}
  -- The badge hides itself in narrow panes; then show the scope alone.
  if ui.measure(host) == 0 then return scope_spans(available) end
  local rest = scope_spans(available - ui.measure(host) - 3)
  if not rest then return host end
  local spans = {}
  for _, span in ipairs(host) do spans[#spans + 1] = span end
  spans[#spans + 1] = { " · ", "muted" }
  for _, span in ipairs(rest) do spans[#spans + 1] = span end
  return spans
end
function scope_spans(available)
  local n = snapshot and snapshot.count or 0
  local name = scope == "all" and "All processes" or "This pane"
  local choices = scope == "all" and {
    { { name, "accent" }, { " · " .. (os.getenv("USER") or "you") .. " · " .. count_text(n, "process"), "text" } },
    { { name, "accent" }, { " · " .. n, "text" } },
    { { "All", "accent" }, { " · " .. n, "text" } },
  } or {
    { { name, "accent" }, { " · " .. (snapshot and snapshot.root and snapshot.root.name .. " · " or "")
      .. count_text(n, "process"), "text" } },
    { { name, "accent" }, { " · " .. count_text(n, "process"), "text" } },
    { { "Pane", "accent" }, { " · " .. n, "text" } },
  }
  if not snapshot then return nil end
  for _, spans in ipairs(choices) do
    if ui.measure(spans) <= available then return spans end
  end
end
if tabs and options.tab_options then
  options.tab_options.processes = { scope_box }
  options.tab_badges.processes = scope_badge
end

app = ui.app {
  body = ui.column { tabs, tree, info_title, info, summary, timing, notice },
  keys = keys,
  option_strip = scope_box and tabs or nil,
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
  -- The pass only starts a read. Its completion redraws and pulses the divider.
  -- Draw a quiet sample at the next tick.
  on_tick = function()
    if redraw_due then
      redraw_due = false
      return true
    end
  end,
  -- Back off after 15 s without input: an idle pane refreshes every 10 s.
  auto_refresh = { every = 2, idle_after = 15, run = function(self)
    local state = self.refresh_state
    if follow_opts then follow_opts.interval = state and state.mode ~= "active" and 10 or 2 end
    refresh(self, "auto")
    return false
  end },
  fit_message = ui.fit_head,
}

-- Follow the work pane onto the machine it is on. Over SSH the tree shows the
-- pane's remote session; entering or leaving ssh starts a fresh tree.
-- Other Activity tabs start from the same answer.
if options.shared then options.shared.where = function() return app.where end end
-- Re-resolving the machine costs a few process calls: every 2 s while
-- someone works in the pane, every 10 s once the refresh has backed off.
local follow_opts
if source_block and ui.host and ui.host.follow then
  follow_opts = { block = source_block, interval = 2 }
  follow_opts.on_change = function(self)
    snapshot, collapsed, message = nil, {}, nil
    tree.empty = "Reading " .. (ui.host.label(self.where) or "the host") .. "…"
    rebuild()
    self:refresh("host")
  end
  ui.host.follow(app, follow_opts)
end

local function start_time(value)
  local month, day, clock, year = value:match("^%a+%s+(%a+)%s+(%d+)%s+(%S+)%s+(%d+)$")
  if not month then return value end
  return ("%02d %s %s  %s"):format(tonumber(day), month, year, clock)
end

function parse_metrics(text, entry)
  local started, user, group, nice, vsz, cpu_time, tty = text:match(
    "^%s*(%a+%s+%a+%s+%d+%s+%d+:%d+:%d+%s+%d+)%s+(%S+)%s+(%d+)%s+(%S+)%s+(%d+)%s+(%S+)%s+(%S+)")
  if not started then
    local epoch
    epoch, user, group, nice, vsz, cpu_time, tty = text:match(
      "^%s*@(%d+)%s+(%S+)%s+(%d+)%s+(%S+)%s+(%d+)%s+(%S+)%s+(%S+)")
    started = epoch and lstart_of(epoch)
  end
  if not started or started ~= entry.started then return end
  entry.owner, entry.group, entry.nice = user, group, nice
  entry.virtual, entry.cpu_time = memory(tonumber(vsz)), cpu_time
  entry.tty = tty:match("^%?+$") and "None" or tty
end

function read_metrics(view, entry)
  local result = view:exec({
    "/bin/ps", "-p", tostring(entry.pid), "-ww", "-o", "lstart=", "-o", "user=", "-o", "pgid=",
    "-o", "nice=", "-o", "vsz=", "-o", "time=", "-o", "tty=",
  }, { env = { LC_ALL = "C" }, timeout = 2 })
  if result and result.ok then parse_metrics(result.stdout, entry) end
end

-- The chain from the top of the pane (multiplexer, shell, ...) down to the
-- entry, then its children: a small tree that says what runs where.
local function ancestry_rows(snap, entry)
  local chain, node = {}, entry
  while node and #chain < 32 do
    table.insert(chain, 1, node)
    if node == (snap and snap.root) then break end
    node = snap and snap.reachable[tostring(node.ppid)]
  end
  if snap and chain[1] == snap.root then
    for i = #(snap.ancestors or {}), 1, -1 do table.insert(chain, 1, snap.ancestors[i]) end
  end
  local rows = {}
  for i, item in ipairs(chain) do
    local indent = i == 1 and "" or string.rep("   ", i - 2) .. "└─ "
    local style = item == entry and "bright" or item == (snap and snap.root) and "accent" or "text"
    rows[#rows + 1] = { { indent, "muted" }, { item.name or "?", style }, { "  " .. item.pid, "muted" } }
  end
  local depth = string.rep("   ", math.max(0, #chain - 1))
  for i, child in ipairs(entry.children or {}) do
    local branch = i == #entry.children and "└─ " or "├─ "
    rows[#rows + 1] = { { depth .. branch, "muted" }, { child.name, "text" }, { "  " .. child.pid, "muted" },
      { ("  %.1f%%"):format(child.cpu), "accent" }, { "  " .. memory(child.rss), "special" } }
  end
  return rows
end

-- Each fact once. opts.timing adds Started and Elapsed (the details pane has
-- no status row); opts.columns = 2 lays sections side by side on wide panes;
-- opts.history (a width) adds a CPU chart.
local function detail_rows(entry, snap, opts)
  opts = opts or {}
  local function heading(icon, label)
    return { { glyph(icon), "accent" }, { label, "heading" } }
  end
  local function field(icon, label, value, style)
    return { icon = icons and icon or "", label = label, value = value or "—", style = style }
  end
  local resources = {
    field("◷", "CPU time", entry.cpu_time), field("▤", "Resident", memory(entry.rss), "special"),
    field("▥", "Virtual", entry.virtual),
  }
  if opts.timing then
    -- The details pane has no process row above it: CPU belongs here too.
    table.insert(resources, 1, field("", "CPU", ("%.1f%%"):format(entry.cpu), "focus"))
    resources[#resources + 1] = field("◴", "Started", start_time(entry.started))
    resources[#resources + 1] = field("◷", "Elapsed", entry.age)
  end
  local status = states[entry.state:sub(1, 1)] or { entry.state }
  local identity = {
    field("", "Process group", entry.group), field("♙", "Owner", entry.owner),
    field("▣", "Terminal", entry.tty), field("↕", "Nice", entry.nice),
  }
  if opts.timing or opts.state then
    table.insert(identity, 1, field("●", "State", status[1] .. "  " .. entry.state, status[2]))
  end
  local sections = {
    { title = heading("", "Command line"), paragraphs = { entry.args or entry.executable or "Unavailable" } },
    { title = heading("", "Working directory"), paragraphs = { { { entry.cwd or "Unavailable", "warning" } } } },
    { title = heading("", "Process"), fields = identity },
    { title = heading("", "Resources"), fields = resources },
    { title = heading("", "Ancestry"), paragraphs = ancestry_rows(snap, entry) },
  }
  if opts.history and #(entry.history or {}) > 1 then
    local rows = {}
    for _, line in ipairs(ui.sparkbars(entry.history, opts.history, opts.chart_rows or 4, 100)) do
      rows[#rows + 1] = { { line, "focus" } }
    end
    rows[#rows + 1] = { { ("last %d samples · full height is 100%% of one core"):format(#entry.history), "muted" } }
    sections[#sections + 1] = { title = heading("", "CPU history"), paragraphs = rows }
  end
  return ui.detail_document{ columns = opts.columns, sections = sections }
end

local function process_details()
  local pid = tonumber(rex.args.detail_pid)
  local header, rule = ui.status{ icons = icons }, ui.rule()
  local body = ui.rich_text{ word_wrap = true }
  local latest, displayed, latest_snapshot, displayed_wide = {}, nil, nil, nil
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
      { "F3", "Refresh the selected process now" },
      (table.unpack or unpack)(signal_help),
    },
    on_refresh = function(self)
      last_poll = os.time()
      local live, err = sample(self, pid)
      local entry = live and live.reachable[tostring(pid)]
      if not entry or entry.identity ~= rex.args.detail_identity then
        root, pending = nil, nil
        unavailable = err or "Process exited or changed"
        return
      end
      entry.sampled = live.sampled
      root, unavailable = live.root, nil
      latest, latest_snapshot = entry, live
    end,
    -- Every 2 s, slower when idle or hidden, and never mid-typing.
    auto_refresh = { every = 2, idle_after = 15, run = function(self) self:refresh("auto") return true end },
    before_frame = function(self, w, h)
      self.message = signal_footer(self, bindings, w, h) or message or unavailable
      -- Keep the displayed snapshot under the pointer stable until copying is finished.
      local wide = w >= 120
      if (latest ~= displayed or wide ~= displayed_wide) and latest.pid and not body:selection() and not self.grab then
        body:set_content(detail_rows(latest, latest_snapshot, { timing = true, columns = wide and 2 or nil,
          history = wide and math.min(60, math.floor(w / 2) - 8) or nil }), true)
        displayed, displayed_wide = latest, wide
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
  if source_block and ui.host and ui.host.follow then ui.host.follow(viewer, { block = source_block, interval = 2 }) end
  viewer:refresh("initial")
  return viewer
end

if rex.args.detail_pid then return process_details() end

local function inspect(entry)
  -- Pass only the identity to the new pane. Read the masked command on its own host.
  local result, err = options.open_process(entry.pid, {
    source_block = source_block, detail_pid = entry.pid, detail_identity = entry.identity, icons = icons,
    scope = scope,
  })
  if not result then
    message = err or "Cannot open process details"
    return nil, message
  end
end

tree.source_search = {
  title = scope == "all" and "All processes" or "Foreground processes",
  label = function(item) return item.pid .. "  " .. item.name end,
  copy = function(item) return tostring(item.pid) end, open = inspect,
  run = function(_, query, _, done)
    local live, err = sample(app)
    if not live then return done(nil, err) end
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

local shown_info
function app:on_layout(w, h)
  local entry = self:current_item(tree)
  local room = h - (tabs.hidden and 0 or tabs.height) - (notice.hidden and 0 or 1)
  -- Records take two rows each. Give leftover space to the selected process.
  local needed = 2 * #tree.rows
  -- Keep the timing row, which shows when the data was sampled.
  local spare = room - needed - 1
  local inline = entry and w >= 30 and spare >= 6
  info.hidden, info_title.hidden = not inline, not inline
  info_title.height = spare >= 12 and 2 or 1
  tree.height = inline and needed or nil
  if inline then
    -- The row above already shows the PID; Started and Elapsed live in the status row.
    info_title.detail = w >= 50 and "↵ live pane" or ""
    local wide = w >= 120
    local key = table.concat({ entry.identity, entry.sampled or snapshot.sampled, entry.owner or "",
      entry.cwd or "", entry.args or "", wide and "wide" or "" }, "\0")
    if key ~= shown_info and not info:selection() and not self.grab then
      -- Two columns of facts take about 16 rows; the chart takes what is left.
      -- The row shows the state from 66 columns; narrower panes keep it here.
      info:set_content(detail_rows(entry, snapshot, { columns = wide and 2 or nil, state = w < 66,
        history = wide and math.min(60, math.floor(w / 2) - 8) or nil,
        chart_rows = math.max(4, math.min(16, room - needed - 22)) }),
        shown_info and shown_info:sub(1, #entry.identity) == entry.identity)
      shown_info = key
    end
  end
  summary.hidden = inline or not entry or w >= 68 or room < 4
  timing.hidden = not entry or w < 24 or room < (summary.hidden and 4 or 5)
  if not entry then return end
  if not summary.hidden then
    summary.left = { { w < 50 and " PID " .. entry.pid or " Parent PID " .. entry.ppid, "muted" } }
    summary.right = state(entry.state, w >= 32 and 17 or 11)
  end
  if not timing.hidden then
    -- Whole segments by priority (Elapsed, Started, Sampled); never cut a value.
    local started = { { glyph(""), "accent" }, { w >= 32 and "Started " or "", "muted" }, { start_time(entry.started), "text" } }
    local elapsed = { { "Elapsed ", "muted" }, { entry.age, "text" } }
    local sampled = { { glyph(""), "accent" }, { "Sampled ", "muted" }, { (entry.sampled or snapshot.sampled) .. " ", "text" } }
    local room = w - 2
    local use_elapsed = ui.measure(elapsed) <= room
    if use_elapsed then room = room - ui.measure(elapsed) - 3 end
    local use_started = ui.measure(started) <= room
    if use_started then room = room - ui.measure(started) - 3 end
    local use_sampled = ui.measure(sampled) <= room
    timing.left = {}
    if use_started then for _, span in ipairs(started) do timing.left[#timing.left + 1] = span end end
    if use_elapsed then
      timing.left[#timing.left + 1] = use_started and "   " or " "
      for _, span in ipairs(elapsed) do timing.left[#timing.left + 1] = span end
    end
    timing.right = use_sampled and sampled or nil
  end
end

function app:on_key(key, y, x)
  local entry = tree:current()
  if signal_key(self, key, (tree.visible or 0) > 0 and entry, snapshot and snapshot.root) then return true end
  if navigate_tabs(key, y, x) then return true end
  if entry and key == "open" then
    inspect(entry)
  elseif entry and (key == "left" or key == "right") then
    navigate(entry, key)
  else
    return false
  end
  return true
end

app:refresh("initial")
return app
