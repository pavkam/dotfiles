local ui, rex, tabs, navigate_tabs, options = ...
local terminal = "com.superlogical.terminal"
local source_block = rex.args.source_block or rex.args.work_block
local icons = rex.args.icons ~= false
local function glyph(icon) return icons and icon .. " " or "" end
-- "pane" follows the source terminal's foreground process. "all" lists every
-- process the viewer's user owns as a forest, busiest branches first.
local scope = rex.args.scope == "all" and "all" or "pane"
local own_uid
local function read_uid(exec)
  if own_uid == nil then
    local id = exec({ "id", "-u" }, { timeout = 2 })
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

-- Match the backend's UTC ps lstart for process identity. Only convert it
-- to the viewer's zone when rendering the selected process.
local day_names = { "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" }
local month_names = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }
local function lstart_of(epoch)
  local t = os.date("!*t", tonumber(epoch))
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
  if scope == "pane" and not root then
    return nil, rex.args.detail_pid and "Process exited or changed" or "Waiting for the foreground process"
  end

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
    if not uid then return nil, "Could not determine the current user" end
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
    sampled = ui.local_time(os.time(), "%H:%M:%S") }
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

-- Options whose value is a secret: whole words, and endings by their last four letters.
local secret_words = { bearer = true, auth = true, key = true }
local secret_endings = { word = "password", sswd = "passwd", cret = "secret", oken = "token", ikey = "apikey",
  tion = "authorization", okie = "cookie" }
local function sensitive(word)
  local key = word:find("[-_]") and word:gsub("[-_]", "") or word
  local ending = secret_endings[key:sub(-4)]
  return secret_words[key] or ending and key:sub(-#ending) == ending
end

-- ps flattens argv. Once a sensitive option appears, omit the remainder
-- instead of guessing where a quoted or multi-word value ends. A command line
-- can be 128 KiB long, so before and after hold the lines of the previous and
-- of this pass that hide nothing, with their text. A line with a secret is
-- never kept.
local function display_command(line, before, after)
  local text = before[line]
  if not text then
    local shown, hidden = line:gsub("(://)[^/%s]+@", "%1…@")
    for pos, word in shown:lower():gmatch("()([%w_%-]+)") do
      if sensitive(word) then
        shown, hidden = shown:sub(1, pos + #word - 1) .. " …", 1
        break
      end
    end
    text = ui.text(shown)
    if hidden > 0 then return text end
  end
  after[line] = text
  return text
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
-- replace earlier values only for the processes whose files were read. Returns
-- the command lines to pass as before the next time.
local function apply_args(text, entries, paths, executables, read, before)
  local after = {}
  for _, line in ipairs(ui.lines(text)) do
    local id, started, at = line:match("^%s*(%d+)%s+(%a+%s+%a+%s+%d+%s+%d+:%d+:%d+%s+%d+)%s+()%S")
    local entry = id and entries[id]
    if entry and entry.started == started then
      local command = line:sub(at)
      if not read or read[entry.key] then entry.cwd = paths[entry.key] end
      local path = entry.executable or executables[entry.key] or entry.binary
      entry.binary = path
      -- Keep an absolute invocation intact. For short names use the executable
      -- from the host, even if argv[0] was replaced with a process title.
      local first = command:match("^%S+")
      if path and command:sub(1, 1) ~= "/" then
        local name = first:gsub("^%-", ""):match("[^/]+$")
        local suffix = name == entry.name and command:sub(#first + 1) or " " .. command
        entry.args = path .. display_command(suffix, before, after)
      else
        entry.args = display_command(command, before, after)
      end
      entry.executable = path and entry.args:sub(1, #path) == path and path or entry.args:match("^%S+")
    end
  end
  return after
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
local confirm_keys = { ["\25"] = "confirm", ["[121;5u"] = "confirm",
  ["\22"] = "cancel", ["[118;5u"] = "cancel", ["\3"] = "cancel", ["[99;5u"] = "cancel" }
local signal_help = {
  { section = "Signals" },
  { "Ctrl+X", "Request termination of a child process (TERM)", short = "Stop child (TERM)", style = "warning" },
  { "Ctrl+K", "Force a child process to stop (KILL)", short = "Force stop (KILL)", style = "danger" },
  { "Ctrl+Y", "Confirm the pending signal", short = "Confirm signal" },
  { "Esc", "Cancel the pending signal", short = "Cancel signal" },
}

local shortcuts = {
  title = "Processes",
  { section = "Process tree" },
  { "↑ ↓", "Select a process" },
  { "←", "Collapse a branch or go to its parent", short = "Fold / parent" },
  { "→", "Expand a branch or go to its first child", short = "Expand / child" },
  { "Enter", "Open live details below the tree", short = "Open details" },
  { "PgUp PgDn", "Move one page" },
  { "Home End", "Jump to the first or last process", short = "First / last" },
  { "Click", "Select a process or toggle its disclosure arrow", short = "Select / fold" },
  { "Double-click", "Open details from either line of a process", short = "Open details" },
  { "Wheel", "Move three rows" },
  { "Ctrl+R", "Refresh the process tree", short = "Refresh tree" },
  { "Ctrl+D", "Toggle process preview", short = "Toggle preview" },
  { "F7", "Show all your processes", short = "All processes" },
  { section = "Reading the tree" },
  { "Scope", "The badge under the tabs names the scope and counts its processes. All processes lists every process you own, busiest branches first.", short = "Process scope" },
  { "Details", "When the tree leaves room, the selected process's details fill the space below it.", short = "Process preview" },
  { "Command", "The second line shows the executable path and arguments. Enter shows the wrapped command.", short = "Path and arguments" },
  { "Folder", "The folder beside the command is the working directory.", short = "Working directory" },
  { "CPU", "Up to 24 recent samples. The full chart height is 100% CPU. The number can exceed 100%.", short = "CPU history" },
  { "RSS", "Resident memory in KiB, MiB or GiB", short = "Resident memory" },
  { "Started", "Local start time of the selected process", short = "Local start time" },
  { "Sampled", "Time of the latest successful refresh", short = "Last refresh" },
  { section = "Pane" },
  { "Tab Shift+Tab", "Switch tabs" },
  { "Ctrl+Space → A", "Toggle Activity" },
  { "Esc", "Close Activity" },
  (table.unpack or unpack)(signal_help),
}

local snapshot, message, read_problem
local collapsed = {}

local programs = {
  rex = { "", "special" },
  python = { "", "warning" }, node = { "", "success" }, npm = { "", "danger" },
  git = { "", "danger" }, ruby = { "", "danger" }, java = { "", "warning" },
  docker = { "", "info" }, vim = { "", "success" }, nvim = { "", "success" },
}
local generic = { "", "accent" }
local function program_for(entry)
  local name = entry.name:lower():gsub("^%-", ""):gsub("[%d.]+$", "")
  local kind = ui.program_kind(name)
  if kind then return { ui.identity_glyph(kind, icons), kind == "shell" and "accent" or "special", true } end
  return programs[name] or generic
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
  local icon = program[3] and program[1] .. " " or left >= 9 and glyph(program[1]) or ""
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
  title[#title + 1] = { "", width = math.max(0, left - ui.measure(title)) }
  if chip > 0 then
    local status = state(entry.state, chip, selected)
    title[#title + 1] = "  "
    for _, span in ipairs(status) do title[#title + 1] = span end
    title[#title + 1] = { "", width = math.max(0, chip - ui.measure(status)) }
  end
  local cpu_style = entry.cpu >= 100 and "danger" or entry.cpu >= 70 and "warning" or "accent"
  if meter > 0 then
    title[#title + 1] = "  "
    for _, span in ipairs(ui.meter_spans(meter, entry.cpu / 100, { ramp = true })) do title[#title + 1] = span end
  end
  local value = ("%.1f%%"):format(entry.cpu)
  title[#title + 1] = { value, cpu_style, width = math.max(6, #value + 1), align = "right" }
  if rss > 0 then
    local size = memory(entry.rss)
    title[#title + 1] = { size, "special", width = 2 + math.max(rss, #size), align = "right" }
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
-- process's metrics, so input never waits on ps, procfs or lsof. It is the
-- backend's "activity pass" (backend/rexbackend/activity.py), with arguments:
-- scope, tree root PID, user ID, PIDs already read, PIDs to reread, metrics
-- PID and, over SSH, the pane's folder, the session chosen last time,
-- "shared" when a ControlMaster carries several panes and "any" in a container.
local backend = require("dot.backend")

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

local parse_metrics

-- The machine the work pane is on, when that is not this host. A place that is
-- pending or lost counts too: it gets no command, never this host's.
local function remote(where)
  return where and where.kind ~= "local" and where or nil
end

-- The local ssh client's TCP port identifies the pane's session on the far side.
-- A container has no ssh client port, and a failed lookup is retried after
-- ten seconds. Returns the port (or "") and whether a ControlMaster shares it.
local ports_of, remote_root = {}, nil
local function client_port(where, exec)
  if not ui.host.client_port or where.kind == "container" then return "", false end
  local key = (where.id or "") .. " " .. tostring(where.fg_pid)
  local known = ports_of[key]
  if not known or (not known.port and os.time() - known.at >= 10) then
    local port, shared = ui.host.client_port({ exec = exec }, where)
    known = { port = port, shared = shared, at = os.time() }
    ports_of[key] = known
  end
  return known.port and tostring(known.port) or "", known.shared
end

-- Runs one pass: on this host rooted at the pane's foreground process, over
-- SSH at the pane's remote session. Returns the result and its error, then the
-- local foreground process (false when remote) and why nothing was asked, if
-- so. exec is the one of a background read or a mutation, since the look for
-- the session, the SSH master and the backend each run commands of their own.
local function run_pass(exec, where, metrics, known, again)
  local args = { "pass" }
  if where and not ui.host.known(where) then
    local _, reason = ui.host.command(where, { "true" })
    return nil, reason, false, reason
  end
  local function run()
    return backend.run(backend.through({ host = ui.host, where = where }, exec), "activity", args,
      { timeout = where and 8 or 4, stdin = "" })
  end
  local function add(...) for _, word in ipairs({ ... }) do args[#args + 1] = tostring(word or "") end end
  -- Dashboard PIDs need not belong to the work pane. Inspect their own
  -- tree, making the selection its root (never a signal target).
  if rex.args.detail_pid and not rex.args.detail_identity then
    local pid = tonumber(rex.args.detail_pid)
    add("pane", pid, "", known, again, pid)
    local result, err = run()
    return result, err, { pid = pid }
  end
  if where then
    local port, shared = "", false
    if scope ~= "all" then port, shared = client_port(where, exec) end
    add(scope == "all" and "all" or "session", port, "", known, again, metrics, where.cwd,
      remote_root and remote_root.id == where.id and remote_root.pid or "", shared and "shared" or "",
      where.kind == "container" and "any" or "")
    local result, err = run()
    return result, err, false
  end
  local foreground, problem = source_foreground()
  if foreground == nil then return nil, problem, false, problem end
  local root = foreground and foreground.pid or ""
  add(scope, root, scope == "all" and read_uid(exec) or "", known, again, metrics or root)
  local result, err = run()
  return result, err, foreground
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

-- One pass as a snapshot. Command lines, folders and CPU history carry over from
-- the previous snapshot, so only new processes and the selected one are read in
-- full. Returns nil and an error when nothing could be read, and nil, nil and a
-- reason when the answer is that there is no tree.
local function read_snapshot(exec, where, previous, selected)
  local known, again = {}, previous and selected or ""
  for pid, entry in pairs(previous and previous.reachable or {}) do
    if entry.files_read and entry.args then known[#known + 1] = tostring(pid) end
  end
  local result, err, foreground, refused = run_pass(exec, where, selected, table.concat(known, ","), again)
  if refused then return nil, nil, refused end
  if not result or not result.ok then return nil, pass_failure(where, result, err) end
  local fresh, problem, parts = pass_snapshot(result.stdout, foreground, where)
  if not fresh then return nil, nil, problem end
  local files = parts.files or ""
  local read = files_read(files)
  for pid, entry in pairs(fresh.reachable) do
    local old = previous and previous.reachable[pid]
    local same = old and old.identity == entry.identity
    entry.history = {}
    for i = math.max(1, #(same and old.history or {}) - history_size + 2), #(same and old.history or {}) do
      entry.history[#entry.history + 1] = old.history[i]
    end
    entry.history[#entry.history + 1] = entry.cpu
    if same then
      entry.cwd, entry.binary, entry.files_read = old.cwd, old.binary, old.files_read
      -- Not read again this pass: keep the command line already shown.
      if not read[pid] then entry.args, entry.executable = old.args, old.executable or entry.executable end
    end
    if read[pid] then entry.files_read = true end
  end
  local paths, executables = parse_files(files)
  fresh.commands = apply_args(parts.args or "", fresh.reachable, paths, executables, read,
    previous and previous.commands or {})
  if scope == "all" then rank_branches(fresh.roots) end
  local shown = selected or (parts.root or ""):match("%d+") or foreground and tostring(foreground.pid)
  local entry = shown and fresh.reachable[shown]
  if entry then parse_metrics(parts.metrics or "", entry) end
  return fresh
end

-- A fresh snapshot of place for signals, details and search, or nil and a
-- reason. exec belongs to the read or mutation that asks.
local function sample(exec, place, metrics)
  local fresh, err, reason = read_snapshot(exec, remote(place), nil, metrics and tostring(metrics))
  return fresh, err or reason
end

-- The recurring pass of a page's machine as a query. selected returns the PID
-- whose details to read again. The answer holds its snapshot behind a function,
-- so that comparing two answers never walks the process trees.
local function pass_query(page, selected, every)
  local where = remote(page.where)
  local query = { every = every, idle_after = 15, pulse = false }
  query.key = { "activity", "processes", source_block or "", where and where.id or "local",
    rex.args.detail_pid and "details " .. rex.args.detail_pid or scope }
  function query.fetch(exec, context)
    local previous = context.data and context.data.snapshot
    local pid = selected()
    -- The same machine can be reached by a new ssh process since then.
    local fresh, err, reason = read_snapshot(exec, remote(page.where), previous and previous(), pid and tostring(pid))
    if fresh then return { snapshot = function() return fresh end } end
    if reason then return { reason = reason } end
    return nil, err
  end
  return query
end

-- The pane's own foreground process is never a target. The full list also
-- requires the process to belong to the current user.
local function can_signal(entry, root)
  if not entry or not entry.pid or entry == root or entry.pid <= 1 or entry.state:sub(1, 1) == "Z" then return false end
  if scope == "all" then return own_uid and entry.uid == own_uid end
  return root ~= nil
end

local function process_hints(entry, root, details)
  local hints = details and {} or { ui.views_hint, ui.move_hint }
  if not details and entry then
    hints[#hints + 1] = { "↵", "Inspect", action = "open" }
    if #entry.children > 0 or entry ~= root then hints[#hints + 1] = ui.tree_hint end
  end
  if can_signal(entry, root) then
    hints[#hints + 1] = { "⌃X", "TERM", "warning", menu_only = true }
    hints[#hints + 1] = { "⌃K", "KILL", "danger", menu_only = true }
  end
  hints[#hints + 1] = ui.refresh_hint
  hints[#hints + 1] = ui.close_hint
  return hints
end

-- Look up the host, the foreground tree and the process again right before
-- signaling. Anything that changed since the question stops it.
local function run_signal(app, exec, target)
  local where, moved = ui.host.verify(exec, app, target.host_id)
  if not where then return nil, "Not sent: " .. moved end
  local live, unread = sample(exec, where)
  if not live then return nil, "Not sent: " .. (unread or "Could not read the processes") end
  local entry = live.reachable[tostring(target.pid)]
  if not can_signal(entry, live.root) or entry.identity ~= target.identity then
    target.outdated = true
    return nil, "Process changed or exited"
  end
  local far, kill = remote(where), { "/bin/kill", "-" .. target.signal, tostring(entry.pid) }
  -- The remote login shell runs its own kill, wherever the binary lives.
  if far then
    local problem
    kill, problem = ui.host.command(far, { "kill", "-" .. target.signal, tostring(entry.pid) }, { exec = exec })
    if not kill then return nil, "Not sent: " .. problem end
  end
  -- The lookups took a moment. If this page closed meanwhile, send nothing.
  if app.closed then return false end
  if not target.selected() then return nil, "Not sent: Another process is selected" end
  target.outdated = true
  local result, err = exec(kill, { timeout = far and 8 or 3 })
  if result and result.ok then return true end
  local reason = (result and result.stderr or ""):gsub("%s+$", "")
  if reason == "" then reason = (err or ""):gsub("%s+$", "") end
  -- ssh ends with 255 when the connection broke, maybe after the kill ran.
  if not result or far and result.code == 255 or reason == "" then
    return nil, "No answer, the signal may have arrived" .. (reason ~= "" and ": " .. reason or "")
  end
  return nil, "Signal failed: " .. reason
end

local function send_signal(app, target)
  app.signals = app.signals or app:mutation{
    scope = "signal", run = function(exec, input) return run_signal(app, exec, input) end,
    -- The tree on screen is outdated once a signal went out, whatever came back.
    invalidates = function(_, sent) return sent.outdated and { { "activity", "processes" } } or {} end,
    on_success = function(done, sent)
      if done then message = ("Sent %s to PID %d"):format(sent.signal, sent.pid) end
    end,
    on_error = function(err) message = err end,
  }
  message = ("Sending %s to PID %d…"):format(target.signal, target.pid)
  app.signals:run(target)
end

local function signal_key(self, key, entry, root)
  if not key or key == "idle" or key == "close" then return false end
  message = nil
  if key ~= "TERM" and key ~= "KILL" then return false end
  if can_signal(entry, root) then
    if not ui.host.ready(self) then
      message = "The host of the work pane is not known"
      return true
    end
    local where = remote(self.where) or ui.host.here(rex)
    local host = ui.host.label(where) or where.label or "Local"
    local target = { pid = entry.pid, identity = entry.identity, signal = key, host_id = where.id }
    -- Until the command starts, another selection takes the answer back.
    function target.selected()
      local now = rex.args.detail_pid and entry or tree:current()
      return now ~= nil and now.identity == target.identity
    end
    self:confirm({ ("⌃Y Send %s to %d?"):format(key, entry.pid), host .. " · " .. ui.process_name(ui.display(entry.name), icons) },
      function()
        send_signal(self, target)
      end, { verb = "Send", danger = true, keys = confirm_keys, cancel_on_input = true,
        on_too_small = function() message = "Widen the pane to confirm" end })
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
local info_title = ui.section { title = "Details" }
local info = ui.rich_text { word_wrap = true }
local details = tabs and ui.details_toggle(options.shared.prefs)
local browse = ui.split{ master = tree, detail = ui.column{ info_title, info }, toggle = details,
  ratio = 0.52, min_side_height = 10, collapse = "below", min_height = 12 }
local app

local last_shape
local function show_pass(where, found, result)
  local problem = result.error
  if problem and where then
    -- Never leave a stale remote tree up: name the machine, the reason and the retry.
    snapshot = nil
    tree.empty = { title = (ui.host.label(where) or "Remote host") .. ": " .. problem,
      short = "Unreachable", key = "Ctrl+R", hint = "Retry" }
  elseif problem then
    -- The last tree of this machine stays, with the reason under it.
    tree.empty = problem
  else
    snapshot, tree.empty = found.snapshot and found.snapshot(), found.reason
  end
  read_problem = problem and snapshot and problem
  if snapshot then
    local retained = {}
    for _, entry in pairs(snapshot.reachable) do
      if #entry.children > 0 then retained[entry.identity] = collapsed[entry.identity] end
    end
    collapsed = retained
  end
  rebuild()
  -- A routine sample only redraws. The divider sweeps for a different set of
  -- processes or a changed state.
  local shape = { tostring(tree.empty) }
  for _, item in ipairs(tree.items or {}) do shape[#shape + 1] = item.identity .. item.state:sub(1, 1) end
  shape = table.concat(shape, "\n")
  if shape ~= last_shape then app:pulse() end
  last_shape = shape
end

-- Reads nothing until the first lookup of the host has answered.
local function follow_pass()
  if app.where and app.where.kind == "pending" then
    tree.empty = "Finding the host…"
    return
  end
  local where = remote(app.where)
  if not snapshot then tree.empty = "Reading " .. (where and ui.host.label(where) or "processes") .. "…" end
  -- Every 2 s while in use, every 10 s once idle.
  app:observe("pass", pass_query(app, function()
    local entry = tree:current()
    return entry and entry.pid
  end, 2), function(found, result) show_pass(where, found, result) end)
end
local scope_box = tabs and ui.checkbox {
  label = "All processes", short = "All", shortcut = "F7", action = "toggle_all", checked = scope == "all",
  on_change = function(_, checked)
    scope, collapsed, message = checked and "all" or "pane", {}, nil
    tree.source_search.title = checked and "All processes" or "Foreground processes"
    snapshot = nil
    rebuild(true)
    follow_pass()
    if app.source then app.source:schedule() end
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
    { { name, "accent" }, { " · " .. (snapshot and snapshot.root and ui.process_name(snapshot.root.name, icons) .. " · " or "")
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
  options.shared.prefs:bind(scope_box)
  if rex.args.scope then scope_box.checked = scope == "all" end
  scope = scope_box.checked and "all" or "pane"
  options.tab_options.processes = { details, scope_box }
  options.tab_badges.processes = scope_badge
end

app = ui.app {
  body = ui.column { tabs, browse, summary, timing, notice },
  keys = keys,
  option_strip = scope_box and tabs or nil,
  footer_order = options.shared.footer_order, copy_label = "Copy PID",
  shortcuts = shortcuts,
  icons = icons,
  search = function() return tree end,
  selection_value = function()
    local item = tree:current()
    if item then return item.pid end
  end,
  hints = function() return process_hints(tree:current(), snapshot and snapshot.root) end,
  kitty_keys = false,
  fit_message = ui.fit_head,
}

-- Follow the work pane onto the machine it is on. Over SSH the tree shows the
-- pane's remote session; entering or leaving ssh starts a fresh tree.
-- Other Activity tabs start from the same answer.
if options.shared then options.shared.where = function() return app.where end end
-- Re-resolving the machine costs a few process calls: every 2 s while
-- someone works in the pane, every 10 s once the refresh has backed off.
if tabs and source_block and ui.host and ui.host.follow then
  ui.host.follow(app, { rex = rex, block = source_block, pending = true, interval = 2, idle_every = 10,
    hidden_every = 10, idle_after = 15, on_change = function(self, _, before)
      snapshot, collapsed, message, read_problem = nil, {}, nil, nil
      options.shared.leave_search(self, before)
      rebuild()
      follow_pass()
    end })
end

local function start_time(value)
  local month, day, clock, year = value:match("^%a+%s+(%a+)%s+(%d+)%s+(%S+)%s+(%d+)$")
  for i, name in ipairs(month_names) do
    if month == name then
      local utc = ("%s-%02d-%02dT%sZ"):format(year, i, tonumber(day), clock)
      return ui.local_time(utc, "%d %b %Y  %H:%M:%S") or value
    end
  end
  return value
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

-- The chain from the top of the pane (multiplexer, shell, ...) down to the
-- entry, then its children: a small tree that says what runs where.
local function ancestry_rows(snap, entry)
  local function name_span(name, style)
    if ui.program_kind(name) then return ui.identity_span(ui.identity(name, name, icons), style) end
    return { name or "?", style }
  end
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
    rows[#rows + 1] = { { indent, "muted" }, name_span(item.name, style), { "  " .. item.pid, "muted" } }
  end
  local depth = string.rep("   ", math.max(0, #chain - 1))
  for i, child in ipairs(entry.children or {}) do
    local branch = i == #entry.children and "└─ " or "├─ "
    rows[#rows + 1] = { { depth .. branch, "muted" }, name_span(child.name, "text"), { "  " .. child.pid, "muted" },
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
  local live, metrics = opts.live, opts.metrics
  if opts.timing then
    -- The details pane has no process row above it: CPU belongs here too.
    table.insert(resources, 1, field("", "CPU", ("%.1f%%"):format(live and live.cpu or entry.cpu), "focus"))
    resources[#resources + 1] = field("◴", "Started", start_time(entry.started))
    resources[#resources + 1] = field("◷", "Elapsed", entry.age)
  end
  if live then
    if not opts.linux then
      resources[#resources + 1] = field("▤", "Footprint", metrics.size(live.footprint, 1024))
    end
    if live.cycles > 0 then
      resources[#resources + 1] = field("◷", "Cycles/s", metrics.count(live.cycles))
      resources[#resources + 1] = field("", "IPC", ("%.2f"):format(live.ipc))
    end
    if live.has_net then
      resources[#resources + 1] = field("↕", "Network", "↓ " .. metrics.size(live.net_in) .. "/s  ↑ " .. metrics.size(live.net_out) .. "/s")
    end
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
  if metrics then
    sections[#sections + 1] = { title = heading("↔", "Connections"), paragraphs = metrics.connections() }
  end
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
  local metrics = options.shared.metrics
  local identity, displayed_rates = rex.args.detail_identity, nil
  local root, unavailable
  local function received(found, result)
    local live = not result.error and found.snapshot and found.snapshot()
    local entry = live and live.reachable[tostring(pid)]
    if not entry or (identity and entry.identity ~= identity) then
      root = nil
      unavailable = result.error or found.reason or "Process exited or changed"
    else
      identity = entry.identity
      entry.sampled = live.sampled
      root, unavailable = live.root, nil
      latest, latest_snapshot = entry, live
    end
  end
  local viewer = ui.app{
    body = ui.column{ header, rule, metrics.charts, body }, focus = body,
    keys = with_signals{ F5 = "pause" },
    footer_order = options.shared.footer_order, copy_label = "Copy PID",
    selection_value = function() return pid end,
    hints = function()
      local hints = process_hints(latest, root, true)
      hints[#hints + 1] = metrics.pause_hint()
      return hints
    end,
    on_key = function(self, key)
      if key == "pause" then
        metrics.toggle()
        return true
      end
      return signal_key(self, key, latest, root)
    end,
    shortcuts = ui.reader_shortcuts{
      title = "Process details",
      { "F5", "Pause or resume sampling", short = "Toggle sampling" },
      { "Ctrl+R", "Refresh process" },
      (table.unpack or unpack)(signal_help),
    },
    on_refresh = metrics.refresh,
    before_frame = function(self, w, h)
      self.message = message or unavailable or metrics.problem()
      local rates, live = metrics.snapshot()
      metrics.charts.hidden = metrics.host_changed() or unavailable ~= nil or h < 17 or w < 38
      -- Keep the displayed snapshot under the pointer stable until copying is finished.
      local wide = w >= 100
      if (latest ~= displayed or wide ~= displayed_wide or rates ~= displayed_rates)
        and latest.pid and not unavailable and not body:selection() and not self.grab then
        body:set_content(detail_rows(latest, latest_snapshot, { timing = true, columns = wide and 2 or nil,
          live = live, linux = rates and rates.linux, metrics = metrics }), true)
        displayed, displayed_wide, displayed_rates = latest, wide, rates
      elseif not displayed then
        body:set_content(self.message and {} or { { { "Loading…", "muted" } } })
      end
      local entry = displayed or latest
      local program = entry.pid and program_for(entry) or generic
      local name = entry.name or "Process"
      local label = program[3] and { text = ui.process_name(name, icons) } or { text = name, icon = program[1] }
      header.segments = { label, { text = "PID " .. pid } }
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
  -- Keep the charts and the process pass on the same host for the lifetime of this pane.
  viewer.where = { kind = "pending", id = "pending", label = "Finding host" }
  local followed
  metrics.follow(viewer, function()
    if viewer.where.kind == "pending" then viewer.where = metrics.place() or viewer.where end
    if viewer.where.kind == "pending" then return end
    -- On another machine than its process the page never gets a place. A paused
    -- one reads only when asked.
    local mode = metrics.paused() and "paused" or "live"
    if mode == followed then return end
    followed = mode
    viewer:observe("pass", pass_query(viewer, function() return pid end, mode == "live" and 2 or nil), received)
  end)
  return viewer
end

if rex.args.detail_pid then return process_details() end

local function inspect(entry)
  if not ui.host.ready(app) then
    message = "The host of the work pane is not known"
    return nil, message
  end
  -- Pass identity and recent CPU samples. Read the masked command on its own host.
  local result, err = options.open_process(entry.pid, {
    source_block = source_block, detail_pid = entry.pid, detail_identity = entry.identity, icons = icons,
    scope = scope, host_id = remote(app.where) and app.where.id or "local",
    interval = rex.args.interval, network = rex.args.network,
    history = { cpu = entry.history or {}, memory = {}, network = {} },
  }, entry.name)
  if not result then
    message = err or "Cannot open process details"
    return nil, message
  end
end

tree.source_search = {
  open_label = function() return "Inspect" end,
  title = scope == "all" and "All processes" or "Foreground processes",
  label = function(item) return item.pid .. "  " .. ui.process_name(item.name, icons) end,
  copy = function(item) return tostring(item.pid) end, open = inspect,
  run = function(page, query, _, done)
    return page:read_async(function(exec) return sample(exec, app.where) end, nil, function(live, err)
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
    end, true)
  end,
}

function app:before_frame(w, h)
  notice.text = message or read_problem
  notice.hidden = not notice.text or h < 8
  self.counter = tree:counter()
  self.message = notice.hidden and notice.text
end

local shown_info
function app:on_layout(w, h)
  local entry = self:current_item(tree)
  local room = h - (tabs.hidden and 0 or tabs.height) - (notice.hidden and 0 or 1)
  browse.collapse = entry and w >= 30 and "below" or "hidden"
  local mode, master = ui.split_mode(browse, w, room - 1, self)
  local inline = entry and mode ~= "hidden"
  if not inline and self.focus == info then self.focus = tree end
  if inline then
    local width = master and w - master - 2 or w
    info_title.detail = width >= 50 and "↵ live pane" or ""
    local key = table.concat({ entry.identity, entry.sampled or snapshot.sampled, entry.owner or "",
      entry.cwd or "", entry.args or "", width, room }, "\0")
    if key ~= shown_info and not info:selection() and not self.grab then
      info:set_content(detail_rows(entry, snapshot, { state = (master or w) < 66,
        history = width >= 60 and math.min(60, width - 8) or nil,
        chart_rows = math.max(4, math.min(16, room - 22)) }),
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

follow_pass()
return app
