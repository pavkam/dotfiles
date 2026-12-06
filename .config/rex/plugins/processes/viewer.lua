local ui = ui or dofile(rex.args.ui_path or os.getenv("HOME") .. "/.config/rex/lib/ui.lua")
local color, display, fit = ui.paint, ui.display, ui.fit_head
local terminal = "com.superlogical.terminal"
local source_block = assert(rex.args.source_block, "Open this viewer with Toggle Processes")
local esc = "\27"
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

local function stty(...)
  local result, err = rex.exec{ "/bin/sh", "-c", '/bin/stty "$@" < /dev/tty', "stty", ... }
  if not result or not result.ok then return nil, err or result.stderr end
  return result.stdout
end

local function memory(kib)
  if kib >= 1024 * 1024 then return ("%.1fG"):format(kib / (1024 * 1024)) end
  if kib >= 1024 then return ("%.1fM"):format(kib / 1024) end
  return kib .. "K"
end

local stats = {
  { min = 22, title = "PID", width = 8, value = function(p) return tostring(p.pid) end },
  { min = 33, title = "CPU%", width = 7, value = function(p) return ("%.1f"):format(p.cpu) end },
  { min = 41, title = "RSS", width = 8, value = function(p) return memory(p.rss) end },
  { min = 56, title = "State", width = 6, value = function(p) return p.state end },
  { min = 70, title = "Elapsed", width = 13, value = function(p) return p.age end },
}

local keys = {
  ["\3"] = "quit", q = "quit", ["[99;5u"] = "quit",
  j = "down", ["[B"] = "down", ["OB"] = "down",
  k = "up", ["[A"] = "up", ["OA"] = "up",
  h = "left", ["[D"] = "left", ["OD"] = "left",
  l = "right", ["[C"] = "right", ["OC"] = "right",
  ["\r"] = "fold", ["\n"] = "fold", ["[13u"] = "fold",
  ["[5~"] = "page_up", ["[6~"] = "page_down",
  g = "first", ["[H"] = "first", ["OH"] = "first", ["[1~"] = "first",
  G = "last", ["[F"] = "last", ["OF"] = "last", ["[4~"] = "last",
  x = "TERM", X = "KILL", y = "confirm",
  ["?"] = "help", ["[27u"] = "escape",
  ["OP"] = "help", ["[P"] = "help", ["[11~"] = "help", ["[57364u"] = "help",
}

local pending_byte
local function read_input()
  local first = pending_byte or io.read(1)
  pending_byte = nil
  if first ~= esc then return keys[first] end

  local sequence = io.read(1)
  if sequence ~= "[" and sequence ~= "O" then
    pending_byte = sequence
    return "escape"
  end
  for _ = 1, 32 do
    local byte = io.read(1)
    if not byte then return end
    sequence = sequence .. byte
    if byte:match("[@-~]") then
      local button, row = sequence:match("^%[<(%d+);%d+;(%d+)M$")
      if button == "0" then return "click", tonumber(row) end
      if button == "64" then return "wheel_up" end
      if button == "65" then return "wheel_down" end
      return keys[sequence]
    end
  end
end

local hints = {
  ui.keys_hint, ui.move_hint, ui.tree_hint, { "x", "TERM", 33 }, { "X", "KILL", 31 }, { "q", "Close", 31 },
}
local guide_hints = { { "F1/⎋", "Back", 35 }, { "↑↓", "Scroll", 36 } }
local shortcuts = {
  { "↑ / ↓ · j / k", "Select a process" },
  { "← / → · h / l", "Fold or enter a branch" },
  { "Enter", "Toggle a branch" },
  { "PgUp / PgDn", "Move by a page" },
  { "Home / End · g / G", "Jump to the first or last process" },
  { "Click / Wheel", "Select or scroll" },
  { "x / Shift+X", "Send TERM or KILL to the selected descendant" },
  { "y / Esc", "Confirm or cancel a signal" },
  { "q / Ctrl+C", "Close Processes" },
  { "F1 / ?", "Toggle this shortcut guide" },
}

local function signal_prompt(target, columns)
  local prompt = ("y Send %s to %d  Esc Cancel"):format(target.signal, target.pid)
  if #prompt <= columns then return prompt end
  return ("y %s %d"):format(target.signal, target.pid)
end

local function run()
  local snapshot, unavailable, message, pending
  local collapsed, items, drawn = {}, {}, {}
  local selected, top = 1, 1
  local rows, columns, visible = 24, 80, 1
  local sampled_at
  local help_top, help_count

  local function rebuild(identity)
    items = {}
    selected = 1
    if not snapshot then return end
    local function walk(entry, guide, rails)
      local index = #items + 1
      items[index] = { entry = entry, guide = guide }
      if entry.identity == identity then selected = index end
      if collapsed[entry.identity] then return end
      for i, child in ipairs(entry.children) do
        local last = i == #entry.children
        walk(child, rails .. (last and "└─" or "├─"), rails .. (last and "  " or "│ "))
      end
    end
    walk(snapshot.root, "", "")
  end

  local function refresh()
    local previous = items[selected] and items[selected].entry.identity
    snapshot, unavailable = sample()
    local retained = {}
    for _, entry in pairs(snapshot and snapshot.reachable or {}) do
      retained[entry.identity] = collapsed[entry.identity]
    end
    collapsed = retained
    rebuild(previous)
  end

  local function move(index)
    selected = math.max(1, math.min(index, #items))
  end

  local function draw()
    local frame = {}
    local function line(row, text, style)
      if row >= 1 and row <= rows then frame[row] = style and color(style, text) or text end
    end
    local function text_line(row, text, style)
      line(row, fit(display(text), columns), style)
    end

    local guide = help_top and ui.shortcuts(columns, shortcuts)
    help_count = guide and #guide or 0
    local header_rows = (guide or rows >= 2) and 1 or 0
    local entry = items[selected] and items[selected].entry
    local detail = not guide and entry and rows >= 8
    local note = not guide and rows >= 8 and (pending and pending.name or message)
    local counter_size = guide and help_count or #items
    local status = not guide and pending and signal_prompt(pending, columns)
    local footer = (status or rows >= header_rows + 2) and ui.footer(columns, {
      hints = guide and guide_hints or hints,
      count_width = status and 0 or 2 * #tostring(counter_size) + 1,
      message = status or (not guide and not note and message),
      fit_message = fit,
      wrap = rows >= header_rows + 4,
    }) or {}
    local divider = rows >= header_rows + #footer + 2
    local body_end = rows - #footer - (divider and 1 or 0)
    visible = math.max(0, body_end - header_rows - (detail and 1 or 0) - (note and 1 or 0))
    if selected < top then top = selected end
    if selected >= top + visible then top = selected - visible + 1 end
    top = math.max(1, math.min(top, #items - visible + 1))

    local function render_help()
      text_line(1, "Keyboard shortcuts", "1")
      help_top = math.max(1, math.min(help_top, help_count - math.max(1, visible) + 1))
      for i = help_top, math.min(help_count, help_top + visible - 1) do
        line(i - help_top + 2, guide[i])
      end
    end

    local function render_tree()
      local name_width = columns
      for _, field in ipairs(stats) do
        if columns >= field.min then name_width = name_width - field.width end
      end
      local function stats_line(name, entry)
        local row
        if entry then
          row = fit(name, name_width, true)
        else
          local indent = name_width >= 4 and "  " or ""
          local heading = fit("Command", name_width - #indent)
          row = indent .. color(ui.table_heading_style, heading)
            .. string.rep(" ", name_width - #indent - ui.width(heading))
        end
        for _, field in ipairs(stats) do
          if columns >= field.min then
            local value = entry and field.value(entry) or field.title
            value = value:sub(1, field.width - 1)
            row = row .. string.rep(" ", field.width - #value)
              .. (entry and value or color(ui.table_heading_style, value))
          end
        end
        return row
      end
      if header_rows > 0 then line(1, stats_line()) end
      for offset = 0, visible - 1 do
        local index = top + offset
        local item = items[index]
        if item then
          local entry = item.entry
          local branch = #entry.children > 0 and (collapsed[entry.identity] and "▸ " or "▾ ") or "  "
          local indent = item.guide
          if name_width >= 12 and #indent > (name_width - 10) * 2 then indent = "… " end
          local row = stats_line("  " .. indent .. branch .. display(entry.name), entry)
          if index == selected then
            local selection = ui.selection
            row = color(selection.marker .. ";" .. selection.background, "❯", selection.background)
              .. color(selection.text, row:sub(2), selection.background) .. esc .. "[0m"
          elseif index == 1 then
            row = color("1;36", row)
          end
          line(header_rows + 1 + offset, row)
        end
      end
      if unavailable and visible > 0 then text_line(header_rows + 1, unavailable, "33") end
    end

    if help_top then
      render_help()
    else
      render_tree()
      if detail then
        local summary = ("%.1f%% CPU  %s RSS  %s  %s"):format(entry.cpu, memory(entry.rss), entry.state, entry.age)
        if columns >= 48 or columns < stats[1].min then summary = "PID " .. entry.pid .. "  " .. summary end
        text_line(body_end - (note and 1 or 0), summary, "2")
      end
      if note then text_line(body_end, note, "33") end
    end
    local position = guide and help_top or (#items == 0 and 0 or selected)
    local counter = not status and position .. "/" .. counter_size
    ui.place_footer(frame, rows, columns, footer, counter, divider)
    ui.render(frame, drawn, rows)
    return header_rows
  end

  local function send_signal(target)
    -- Recheck the foreground tree and process identity immediately before signaling.
    local live = sample()
    local entry = live and live.reachable[target.pid]
    if not entry or entry == live.root or entry.identity ~= target.identity or entry.state:sub(1, 1) == "Z" then
      message = "Process changed or exited"
      return
    end
    local result, err = rex.exec{ "/bin/kill", "-" .. target.signal, tostring(entry.pid) }
    if result and result.ok then
      message = ("Sent %s to PID %d"):format(target.signal, entry.pid)
      refresh()
    else
      message = "Signal failed: " .. (err or result.stderr):gsub("%s+$", "")
    end
  end

  local steps = { up = -1, down = 1, wheel_up = -3, wheel_down = 3 }
  local dirty, header_rows = true, 1
  while true do
    local now = os.time()
    if now ~= sampled_at then
      sampled_at = now
      local size = rex.block.call(terminal, "size")
      if size and size.rows > 0 and size.columns > 0 and (rows ~= size.rows or columns ~= size.columns) then
        rows, columns, drawn = size.rows, size.columns, {}
        io.write(esc .. "[2J")
      end
      refresh()
      dirty = true
    end
    if dirty then header_rows = draw() end
    local action, value = read_input()
    if action == "quit" then return end
    dirty = action ~= nil
    if pending and action then
      local target = pending
      pending = nil
      if action == "confirm" then
        if #signal_prompt(target, columns) <= columns then
          send_signal(target)
        else
          message = "Widen the pane to confirm"
        end
      end
    elseif action == "help" or (help_top and action == "escape") then
      help_top = not help_top and 1 or nil
    elseif help_top and action then
      local page = math.max(1, visible)
      local offset = steps[action] or (action == "page_down" and page) or (action == "page_up" and -page) or 0
      help_top = math.max(1, math.min(help_top + offset, help_count - page + 1))
    elseif action then
      message = nil
      local item = items[selected]
      local entry = item and item.entry
      if steps[action] then
        move(selected + steps[action])
      elseif action == "page_up" then
        move(selected - visible)
      elseif action == "page_down" then
        move(selected + visible)
      elseif action == "first" then
        move(1)
      elseif action == "last" then
        move(#items)
      elseif action == "click" and value > header_rows and value <= header_rows + visible then
        local index = top + value - header_rows - 1
        if items[index] then move(index) end
      elseif entry and (action == "left" or action == "right" or action == "fold") then
        local is_closed = collapsed[entry.identity]
        if #entry.children > 0 and (action == "fold" or (action == "right" and is_closed) or (action == "left" and not is_closed)) then
          collapsed[entry.identity] = not is_closed or nil
          rebuild(entry.identity)
        elseif action == "left" then
          for index, parent in ipairs(items) do
            if parent.entry.pid == entry.ppid then
              move(index)
              break
            end
          end
        elseif action == "right" and #entry.children > 0 then
          move(selected + 1)
        end
      elseif action == "TERM" or action == "KILL" then
        if visible > 0 and entry and entry ~= snapshot.root and entry.pid > 1 and entry.state:sub(1, 1) ~= "Z" then
          pending = { pid = entry.pid, name = entry.name, identity = entry.identity, signal = action }
        else
          message = "Select a running descendant to send a signal"
        end
      end
    end
  end
end

local saved = assert(stty("-g")):gsub("%s+$", "")
assert(stty("raw", "-echo", "min", "0", "time", "1"))
io.write(esc .. "[?1049h" .. esc .. "[?25l" .. esc .. "[?7l" .. esc .. "[?1000h" .. esc .. "[?1006h")
io.write(esc .. "]7501;id=process-tree:state=idle:app=rex-processes\7")
local ok, err = pcall(run)
io.write(esc .. "[0m" .. esc .. "[?1006l" .. esc .. "[?1000l" .. esc .. "[?7h" .. esc .. "[?25h" .. esc .. "[?1049l")
io.flush()
stty(saved)
if not ok then error(err, 0) end
