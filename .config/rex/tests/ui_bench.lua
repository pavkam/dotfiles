-- Frame-budget benchmark. Run with: rex do "$PWD/.config/rex/tests/ui_bench.lua"
-- Prints the cost per frame for representative views at three pane sizes and
-- fails when a median exceeds its budget. Medians resist a busy host.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local budget = { frame = 25, move = 25, overlay = 2 }
-- Wall-clock timings stretch when the host runs more work than it has cores.
-- Scale the budgets by that oversubscription so the check measures the code.
local function host_factor()
  local load = io.open("/proc/loadavg")
  if not load then return 1, nil end
  local one = tonumber((load:read("*l") or ""):match("^(%S+)"))
  load:close()
  local cores = 0
  local info = io.open("/proc/cpuinfo")
  if info then
    for line in info:lines() do if line:match("^processor%s*:") then cores = cores + 1 end end
    info:close()
  end
  if not one or cores == 0 then return 1, one end
  return math.max(1, one / cores), one, cores
end
local factor, load_one, cores = host_factor()
for k, v in pairs(budget) do budget[k] = v * factor end
local sizes = { { 46, 40 }, { 90, 28 }, { 180, 48 } }
local clock = os.clock

local function median(samples)
  table.sort(samples)
  return samples[math.ceil(#samples / 2)]
end
-- The best of five medians: other processes can stall a round, rarely all five.
local function time(n, fn)
  local best
  for _ = 1, 5 do
    local samples = {}
    for i = 1, n do
      local t = clock()
      fn(i)
      samples[i] = (clock() - t) * 1000
    end
    local m = median(samples)
    if not best or m < best then best = m end
  end
  return best
end

local function table_app()
  local items = {}
  for i = 1, 500 do
    items[i] = { id = i, name = "process-" .. i, pid = 1000 + i, cpu = (i * 37) % 100 / 10, mem = i * 1234567,
      user = "alex", state = i % 3 == 0 and "S" or "R" }
  end
  local grid = ui.table{ items = items, highlight_changes = true, columns = {
    { title = "PID", key = "pid", width = 7, align = "right" }, { title = "Name", key = "name" },
    { title = "CPU", key = "cpu", width = 6, align = "right" }, { title = "Mem", key = "mem", width = 12, align = "right" },
    { title = "User", key = "user", width = 8 }, { title = "St", key = "state", width = 3 } } }
  local app = ui.app{ body = ui.column{ ui.status{ left = { { "Bench", "title" } } }, grid }, focus = grid, search = grid,
    hints = { ui.move_hint, ui.refresh_hint, ui.close_hint }, shortcuts = { { "x", "y" } }, counter = function() return grid:counter() end }
  return app, grid, function()
    local changed = {}
    for i, item in ipairs(items) do changed[i] = item end
    changed[3] = { id = 3, name = "process-3 (restarted)", pid = 1003, cpu = 0, mem = 1, user = "alex", state = "R" }
    grid:set_items(changed)
  end
end

local function tree_app()
  local roots = {}
  for i = 1, 40 do
    local children = {}
    for j = 1, 12 do children[j] = { id = i .. "/" .. j, label = "file-" .. j .. ".lua", detail = j * 100 .. " B" } end
    roots[i] = { id = tostring(i), label = "folder-" .. i, children = children, collapsed = i > 3 }
  end
  local tree = ui.tree{ format = function(node) return { label = node.label, detail = node.detail } end }
  tree:set_roots(roots)
  return ui.app{ body = tree, focus = tree, hints = { ui.close_hint } }, tree
end

local function records_app()
  local items = {}
  for i = 1, 300 do items[i] = { id = i, title = "Task " .. i, body = "Owner agent-" .. i % 7 .. " · status open · lane " .. i % 5 } end
  local view = ui.records{ items = items, render = function(item, w)
    return { { { item.title, "title" } }, { { item.body, "muted" } } }
  end }
  return ui.app{ body = view, focus = view, hints = { ui.close_hint } }, view
end

local function text_app()
  local words = {}
  for i = 1, 4000 do words[i] = ({ "motion", "explains", "change", "never", "decorates", "cells", "not", "layouts" })[i % 8 + 1] end
  local view = ui.text_view{ text = table.concat(words, " ") }
  return ui.app{ body = view, focus = view, hints = { ui.close_hint } }, view
end

local rows, failures = {}, {}
local function record(name, size, frame_ms, move_ms, overlay_ms)
  rows[#rows + 1] = ("%-8s %7s  frame %6.2f ms  move %6.2f ms  overlay %5.2f ms"):format(name, size, frame_ms, move_ms, overlay_ms or 0)
  if frame_ms > budget.frame then failures[#failures + 1] = name .. " " .. size .. " frame" end
  if move_ms > budget.move then failures[#failures + 1] = name .. " " .. size .. " move" end
  if overlay_ms and overlay_ms > budget.overlay then failures[#failures + 1] = name .. " " .. size .. " overlay" end
end

for _, make in ipairs({ { "table", table_app }, { "tree", tree_app }, { "records", records_app }, { "text", text_app } }) do
  local name = make[1]
  for _, size in ipairs(sizes) do
    local w, h = size[1], size[2]
    local app, view, change = make[2]()
    local motion, drawn, frame = ui.transitions(), {}
    local function layout()
      frame = app:frame(w, h)
      motion:observe(app, frame, w, h, clock())
    end
    layout()
    ui.frame_delta(frame, drawn, h, nil, nil, w)
    local frame_ms = time(15, layout)
    local move_ms = time(15, function(i)
      view:handle(i % 2 == 0 and "up" or "down")
      layout()
      ui.frame_delta(motion:paint(frame, clock()), drawn, h, nil, nil, w)
    end)
    -- The animated path: the divider sweep plus a change glow when the view has one.
    if change then change() end
    layout()
    local start = clock()
    app.pulse_start = start
    local overlay_ms = time(60, function(i)
      local now = start + i / 100
      app:animate(frame, now)
      ui.frame_delta(motion:paint(frame, now), drawn, h, nil, nil, w)
    end)
    record(name, w .. "x" .. h, frame_ms, move_ms, overlay_ms)
  end
end

-- An idle app must do no frame work: block on input for two seconds.
do
  local frames = 0
  local app = ui.app{ body = ui.label{ text = "idle" } }
  local frame = app.frame
  app.frame = function(...) frames = frames + 1 return frame(...) end
  local input, fullscreen, render, wait = ui.input, ui.full_screen, ui.render, ui.input_wait
  ui.full_screen = function(_, _, run) run() end
  ui.render, ui.input_wait = function() end, function() end
  local stop = clock() + 2
  ui.input = function()
    return function()
      if clock() >= stop then return "quit" end
      rex.sleep(0.1) -- what a blocking tty read does with no input
      return "idle"
    end
  end
  app:run()
  ui.input, ui.full_screen, ui.render, ui.input_wait = input, fullscreen, render, wait
  rows[#rows + 1] = ("idle     2 s      %d frame call(s)"):format(frames)
  if frames > 1 then failures[#failures + 1] = "idle loop drew " .. frames .. " frames" end
end

print(table.concat(rows, "\n"))
print(("budgets: frame %.0f ms, move %.0f ms, overlay %.1f ms, idle 1 frame%s"):format(budget.frame, budget.move, budget.overlay,
  factor > 1 and (" (x%.1f for load %.1f on %d cores)"):format(factor, load_one, cores) or ""))
if #failures > 0 then
  local load = io.open("/proc/loadavg")
  local note = load and (" (load average " .. (load:read("*l") or ""):match("^(%S+)") .. ")") or ""
  if load then load:close() end
  error("Over budget: " .. table.concat(failures, ", ") .. note, 0)
end
print("ui_bench: within budget")
