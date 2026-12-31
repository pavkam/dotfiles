-- Motion primitives. Run under Rex, Lua 5.1+ or LuaJIT, without a terminal.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local checks = 0
local function eq(actual, expected, context)
  checks = checks + 1
  assert(actual == expected, (context or "check") .. " expected " .. tostring(expected) .. ", got " .. tostring(actual))
end
local function near(actual, expected, context)
  eq(math.abs(actual - expected) < 1e-9, true, (context or "near") .. " " .. tostring(actual) .. " vs " .. tostring(expected))
end
local function plain(line) return (line:gsub("\27%[[%d;]*m", "")) end
ui.set_motion(true)

for name, ease in pairs(ui.ease) do
  near(ease(0), 0, name .. "(0)")
  near(ease(1), 1, name .. "(1)")
  near(ease(-1), 0, name .. " clamps below")
  near(ease(2), 1, name .. " clamps above")
end
eq(ui.ease.out_cubic(0.5) > 0.5, true, "Ease-out moves fast first")
eq(ui.ease.out_back(0.8) > 1, true, "Back easing overshoots")

do
  local done = 0
  local t = ui.tween{ from = 0, to = 10, duration = 1, ease = "linear", start = 0, on_done = function() done = done + 1 end }
  near(t:value(0), 0)
  near(t:value(0.5), 5)
  eq(t:settled(0.5), false)
  eq(done, 0)
  t:retarget(20, 0.5)
  near(t:value(0.5), 5, "Retarget continues from the current value")
  near(t:value(1.5), 20)
  eq(t:settled(1.5), true)
  eq(t:settled(2), true)
  eq(done, 1, "on_done runs once")
  t:retarget(20, 3)
  eq(t:settled(3), true, "Retargeting to the same settled value stays settled")
end

do
  local s = ui.spring(0, 0.1)
  s:set(100, 0)
  near(s:value(0.1), 50, "Half the distance per half-life")
  near(s:value(0.2), 75)
  eq(s:settled(0.3), false)
  eq(s:settled(5), true, "A spring snaps to its target once close")
  eq(s:value(5), 100)
end

do
  local ramp = ui.ramp()
  eq(#ramp, 5)
  eq(ramp[1], ui.theme.focus)
  eq(ui.ramp(), ramp, "Ramps are cached")
  local long = ui.ramp({ "focus", "muted" }, 4)
  eq(long[1], ui.theme.focus)
  eq(long[2], ui.theme.focus)
  eq(long[4], ui.theme.muted)
  ui.set_theme(ui.theme_overrides)
  eq(ui.ramp() ~= ramp, true, "A theme change rebuilds ramps")
  local depth = ui.color_depth()
  ui.set_color_depth(24)
  local blend = ui.ramp({ "#000000", "#ff8000" }, 3)
  eq(blend[1], "38;2;0;0;0")
  eq(blend[2], "38;2;128;64;0")
  eq(blend[3], "38;2;255;128;0")
  ui.set_color_depth(depth)
end

do
  local spin = ui.spinner("braille", 0.1)
  eq(spin:frame(0), "⠋")
  eq(spin:frame(0.15), "⠙")
  eq(spin:frame(1.05), "⠋", "Spinners follow the clock")
  eq(ui.width(ui.spinner("line"):frame(0)), 1)
end

do
  ui.set_motion(false)
  local t = ui.tween{ from = 0, to = 10, duration = 1, start = 0 }
  eq(t:value(0), 10, "Reduced motion jumps to the end")
  eq(t:settled(0), true)
  local s = ui.spring(0, 1)
  s:set(5, 0)
  eq(s:value(0), 5)
  eq(ui.spinner("braille"):frame(0.3), "⠿", "Reduced motion holds spinners still")
  ui.set_motion(true)
end

do
  -- A played tween keeps the page animating until it settles.
  local page = ui.app{ body = ui.label{ text = "x" }, hints = { ui.close_hint } }
  local frame = page:frame(20, 6)
  eq(page:animating(), false)
  local t = page:play(ui.tween{ from = 0, to = 1, duration = 1, start = 0 })
  eq(page:play(t), t, "Playing twice registers once")
  page:animate(frame, 0.5)
  eq(page:animating(), true)
  eq(page.needs_frame, nil, "Overlay-driven tweens need no relayout")
  page:animate(frame, 2)
  eq(page:animating(), false)
  eq(#page.playing, 0)
  local r = page:play(ui.tween{ from = 0, to = 1, duration = 1, start = 0 })
  r.redraw = true
  page:animate(frame, 0.5)
  eq(page.needs_frame, true, "A redraw tween asks the loop for a frame")
  page.needs_frame = nil
  page:animate(frame, 2)
  eq(page.needs_frame, true, "and one last frame at its end value")
  eq(plain(frame[1]):sub(1, 1), "x")
end

do
  -- Auto-refresh cadence on a fake clock.
  local runs, hidden, changed = {}, false, true
  local page = ui.app{ body = ui.label{ text = "x" }, auto_refresh = {
    every = 2, idle_after = 60, idle_every = 10, hidden_every = 30,
    hidden = function() return hidden end,
    run = function(_, reason) runs[#runs + 1] = reason return changed end,
  } }
  local function at(t) return ui.auto_refresh(page, t) end
  eq(at(0), false, "No refresh on the first pass")
  eq(at(1.9), false)
  eq(at(2), true, "Refresh every 2 s while active")
  eq(runs[1], "auto")
  eq(page.pulse_start ~= nil, true, "Changed data pulses the divider")
  page.pulse_start = nil
  changed = false
  eq(at(4), false, "Unchanged data reports no change")
  eq(page.pulse_start, nil, "and does not pulse")
  eq(#runs, 2)
  page.pending_read = { job = {} }
  at(6.5)
  eq(#runs, 2, "Never overlap a pending read")
  page.pending_read = nil
  at(6.6)
  eq(#runs, 3, "Run once the read finishes")
  page.refreshing = true
  at(9)
  eq(#runs, 3, "Never overlap a running refresh")
  page.refreshing = nil
  -- No input since 0: idle after 60 s stretches the cadence to 10 s.
  at(61)
  local n = #runs
  eq(select(2, ui.refresh_interval(page, 62)), "idle")
  at(65)
  eq(#runs, n, "Idle backoff")
  at(71)
  eq(#runs, n + 1)
  ui.refresh_input(page, 72)
  at(72.1)
  eq(#runs, n + 1, "Wait for typing to pause")
  at(72.6)
  eq(#runs, n + 2, "A key after backoff refreshes once typing pauses")
  at(73)
  eq(#runs, n + 2)
  at(74.7)
  eq(#runs, n + 3, "and restores the active cadence")
  hidden = true
  at(80)
  eq(select(2, ui.refresh_interval(page, 80)), "hidden")
  n = #runs
  at(100)
  eq(#runs, n, "Hidden backoff")
  at(110.5)
  eq(#runs, n + 1)
  hidden = false
  at(112)
  eq(#runs, n + 2, "Becoming visible refreshes at once")
  eq(ui.refresh_input(ui.app{ body = ui.label{ text = "" } }, 1), nil, "Input on a page without a schedule is harmless")
end

do
  -- The run loop drives the schedule and records input.
  local page = ui.app{ body = ui.label{ text = "x" }, auto_refresh = { every = 0.2, run = function() return false end } }
  local passes, seen = 0, {}
  local input, fullscreen, render, host = ui.input, ui.full_screen, ui.render, rex
  rex = { block = { call = function() return { rows = 8, columns = 40 } end } }
  ui.full_screen = function(_, _, run) run() end
  ui.render = function() end
  local real = ui.auto_refresh
  ui.auto_refresh = function(app, clock) seen[#seen + 1] = clock return real(app, clock) end
  ui.input = function()
    return function()
      passes = passes + 1
      if passes == 2 then return "down" end
      if passes > 3 then return "quit" end
      return "idle"
    end
  end
  page:run()
  ui.input, ui.full_screen, ui.render, rex, ui.auto_refresh = input, fullscreen, render, host, real
  eq(#seen >= 3, true, "The loop checks the schedule every pass")
  eq(page.refresh_state.input >= seen[1], true, "Keys reset the idle timer")
end

do
  -- Input never loses a key: a sequence split across reads waits for its tail.
  local queue
  local real_read = io.read
  io.read = function() return table.remove(queue, 1) or nil end
  local keys = { ["[18~"] = "toggle", ["[B"] = "down", ["\9"] = "tab" }
  local function feed(...)
    queue = {}
    for _, part in ipairs({ ... }) do
      if part == false then queue[#queue + 1] = false else
        for c in part:gmatch(".") do queue[#queue + 1] = c end
      end
    end
  end
  local function read_all(next_key, n)
    local got = {}
    for i = 1, n do
      if queue[1] == false then table.remove(queue, 1) end
      got[i] = tostring((next_key()))
    end
    return table.concat(got, ",")
  end
  local ok, err = pcall(function()
    local next_key = ui.input(keys, { idle = "idle" })
    -- false marks a read that returns nothing: the tail is still in flight.
    feed("\27[1", false, "8~", "\9")
    eq(read_all(next_key, 3), "idle,toggle,tab", "Resume a split F7 on the next read")
    feed("\27[", false, "\27[B")
    eq(read_all(next_key, 3), "idle,nil,down", "A new escape abandons an unfinished one")
    feed("\27[B\27[B\9")
    eq(read_all(next_key, 3), "down,down,tab", "Several keys in one read")
  end)
  io.read = real_read
  assert(ok, err)
end

do
  -- A viewer whose terminal is gone stops instead of spinning on instant reads.
  local page = ui.app{ body = ui.label{ text = "x" } }
  local reads = 0
  local input, fullscreen, render, host = ui.input, ui.full_screen, ui.render, rex
  rex = { block = { call = function() return { rows = 8, columns = 40 } end } }
  ui.full_screen = function(_, _, run) run() end
  ui.render = function() end
  ui.input = function() return function() reads = reads + 1 assert(reads < 1000, "spinning") return "idle" end end
  page:run()
  ui.input, ui.full_screen, ui.render, rex = input, fullscreen, render, host
  eq(reads, 200, "Stop after 200 instant idle reads")
end

do
  -- Input is drawn before the next pass does any other work.
  local events = {}
  local page = ui.app{ body = ui.label{ text = "x" },
    on_paint = function() events[#events + 1] = "after" end,
    on_key = function(_, key) if key == "down" then events[#events + 1] = "key" return true end end }
  function page:expire_notice() events[#events + 1] = "work" return false end
  local n = 0
  local input, fullscreen, render, host = ui.input, ui.full_screen, ui.render, rex
  rex = { block = { call = function() return { rows = 8, columns = 40 } end }, sleep = function() end }
  ui.full_screen = function(_, _, run) run() end
  ui.render = function() events[#events + 1] = "render" end
  ui.input = function()
    return function()
      n = n + 1
      if n == 1 then return "down" end
      return "quit"
    end
  end
  page:run()
  ui.input, ui.full_screen, ui.render, rex = input, fullscreen, render, host
  local order = table.concat(events, " ")
  eq(order:find("key render", 1, true) ~= nil, true, "Render right after the key: " .. order)
  eq(order:find("key render after work", 1, true) ~= nil, true, "Post-paint work runs after the input frame: " .. order)
end

do
  -- Change highlight: changed and new rows glow, view changes never do.
  local function rows(n) local t = {} for i = 1, n do t[i] = { id = i, name = "row " .. i, n = i } end return t end
  local items = rows(4)
  local grid = ui.table{ items = items, highlight_changes = true,
    columns = { { title = "Name", key = "name" }, { title = "N", key = "n", width = 4 } } }
  eq(#grid:changed_rows(), 0, "The first load marks nothing")
  local page = ui.app{ body = grid, focus = grid }
  local base = page:frame(30, 8)
  eq(page:animating(), false)
  local fresh = rows(5)
  fresh[3].name = "row three"
  grid:set_items(fresh)
  local ids = grid:changed_rows()
  table.sort(ids)
  eq(table.concat(ids, ","), "3,5", "A changed and a new row glow")
  local frame = page:frame(30, 8)
  eq(page:animating(), true)
  local tinted = frame[4]
  eq(tinted ~= base[4], true, "The changed row is tinted")
  eq(plain(tinted), plain(page:frame(30, 8)[4]), "Tinting changes colour, not text")
  eq(frame[2] == base[2], true, "The selected first row keeps its selection colours")
  page:animate(frame, os.clock() + ui.motion.glow + 0.1)
  eq(page:animating(), false, "The glow settles")
  eq(#grid:changed_rows(), 0, "and the marks expire")
  grid:filter("row")
  grid:filter("")
  grid:sort(2, true)
  eq(#grid:changed_rows(), 0, "Filter and sort changes do not glow")
  ui.set_motion(false)
  local again = rows(5)
  again[1].name = "first"
  grid:set_items(again)
  eq(#grid:changed_rows(), 0, "No highlight with reduced motion")
  ui.set_motion(true)
  local plain_list = ui.list{ items = { "a" } }
  eq(plain_list.overlay, false, "Views without highlight_changes stay out of the animation layer")
  -- Trees: unfolding reveals rows without marking them.
  local tree = ui.tree{ format = function(n) return { label = n.label } end, highlight_changes = function(n) return n.label end }
  tree:set_roots({ { id = "a", label = "A", collapsed = true, children = { { id = "a1", label = "A1" } } } })
  tree:on_open(tree:current())
  eq(#tree:changed_rows(), 0, "Unfolding is not a change")
  tree:set_roots({ { id = "a", label = "A", children = { { id = "a1", label = "A1 edited" } } } })
  eq(tree:changed_rows()[1], "a1", "A refreshed leaf glows")
end

do
  -- Loading states: one still "Loading…" line, a full-width sweep and a spinner.
  local line = ui.loading_label():draw(40, 1)[1]
  eq(ui.width(plain(line)), 40, "The loading line fills its width")
  eq(plain(line):match("^  Loading…%s*$") ~= nil, true)
  local loader = ui.loader{}
  local page = ui.app{ body = loader, hints = { ui.close_hint } }
  local frame = page:frame(40, 10)
  eq(plain(frame[1]):find("Loading…", 1, true) ~= nil, true, "A loader shows one line")
  eq(plain(frame[2]):match("^%s*$") ~= nil, true, "and leaves the rest blank")
  eq(page:animating(), false, "A loader is still")
  eq(plain(ui.loader{ label = "Sampling…" }:draw(40, 2)[1]):find("Sampling…", 1, true) ~= nil, true, "Loaders take a label")

  local grid = ui.table{ items = {}, columns = { { title = "Name", key = "name" }, { title = "Size", key = "size", width = 8 } } }
  local list_page = ui.app{ body = grid, focus = grid, hints = { ui.close_hint } }
  list_page.loading = true
  local lines = list_page:frame(40, 10)
  eq(plain(lines[2]):find("Loading…", 1, true) ~= nil, true, "An empty view shows Loading… during its page's first read")
  eq(plain(lines[3]):match("^%s*$") ~= nil, true, "on one line")
  local shown = ui.table{ items = {}, columns = { { title = "Name", key = "name" } }, empty = "Nothing here" }
  shown:set_items({})
  local refresh_page = ui.app{ body = shown, focus = shown, hints = { ui.close_hint } }
  refresh_page.loading = true
  eq(table.concat(refresh_page:frame(40, 10), "\n"):find("Loading…", 1, true), nil, "A refresh keeps an empty result instead of Loading…")
  eq(plain(lines[1]):find("Name", 1, true) ~= nil, true, "under its real column headings")
  list_page.loading = nil
  grid:set_items({ { id = 1, name = "a", size = 1 } })
  lines = list_page:frame(40, 10)
  eq(plain(lines[2]):find("Loading…", 1, true), nil, "Content replaces Loading… in place")
  eq(grid.overlay, false, "and the view leaves the animation layer")

  local function divider(w, phase, spinner) return ui.compose(ui.divider_row(phase, spinner), w, 1)[1] end
  local wide = plain(divider(90, 0.7))
  local head = wide:find("━", 1, true)
  eq(head ~= nil and ui.width(wide:sub(1, head)) > 40, true, "The sweep crosses the whole divider")
  eq(ui.width(plain(divider(90, 0.5, "⠋"))), 90)
  eq(plain(divider(90, nil, "⠋")):sub(-#"─ ⠋ "), "─ ⠋ ", "A running read shows a spinner at the right end")
  eq(plain(divider(4, nil, "⠋")):find("⠋", 1, true), nil, "Narrow dividers skip the spinner")
  local busy = ui.app{ body = ui.label{ text = "x" }, hints = { ui.close_hint }, busy = true }
  local f = busy:frame(40, 8)
  eq(plain(f[busy.divider_row]):find("[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]") ~= nil, true, "Busy pages spin")
  ui.set_motion(false)
  f = busy:frame(40, 8)
  eq(plain(f[busy.divider_row]):find("⠿", 1, true) ~= nil and plain(f[busy.divider_row]):find("━", 1, true) == nil, true,
    "Reduced motion: a still spinner and no sweep")
  eq(busy:animating(), false)
  ui.set_motion(true)
end

do
  -- PID-sized IDs: per-row state must not use huge integer keys (Rex sizes the
  -- array part to the largest one).
  local function procs(gen)
    local t = {}
    for i = 1, 300 do t[i] = { id = 3000000 + i * 997, name = "proc " .. i, cpu = gen == 2 and i == 5 and 9 or 0 } end
    return t
  end
  local started = os.clock()
  local grid = ui.list{ items = procs(1), multiple = true, highlight_changes = function(p) return p.name .. p.cpu end,
    format = function(p) return { label = p.name } end }
  grid:select(5)
  grid:toggle()
  grid:set_items(procs(2))
  local elapsed = os.clock() - started
  for k in pairs(grid.signatures) do eq(type(k), "string", "Signatures are keyed by string") break end
  for k in pairs(grid.marked) do eq(type(k), "string", "Marks are keyed by string") break end
  eq(grid:changed_rows()[1], 3000000 + 5 * 997, "changed_rows returns the original numeric ID")
  eq(grid:is_marked(3000000 + 5 * 997), true, "is_marked takes the original ID")
  eq(#grid:selected_items(), 1, "The mark survives a refresh")
  eq(elapsed < 1, true, "PID-keyed refreshes stay fast (" .. elapsed .. " s)")
end

do
  -- Navigation motion: splice, tab underline slide, eased page scroll.
  local styled = ui.paint(ui.theme.muted, "ab") .. ui.paint(ui.theme.accent, "cdef") .. "gh"
  local spliced = ui.splice(styled, 3, 5, "XYZ")
  eq(plain(spliced), "abXYZfgh", "Splice replaces exactly the cells asked for")
  eq(spliced:find(ui.theme.accent .. "m", 1, true) ~= nil, true, "and keeps the style after the cut")
  eq(plain(ui.splice("───界──", 4, 5, "━━")), "───━━──", "Wide cells count as two")
  eq(ui.width(plain(ui.splice("────────────", 4, 17, string.rep("━", 14)))), 12, "A splice never extends the line")
  eq(ui.splice("abc", 5, 8, "x"), "abc", "A patch past the end changes nothing")

  local tabs = ui.tabs{ items = { "One", "Two", "Three" } }
  local page = ui.app{ body = ui.column{ tabs, ui.label{ text = "body" } }, hints = { ui.close_hint } }
  local rest = page:frame(60, 10)
  eq(page:animating(), false)
  tabs:handle("right")
  local f = page:frame(60, 10)
  eq(page:animating(), true, "A tab change slides the underline")
  local start = tabs.slide.start
  page:animate(f, start + ui.motion.fast / 2)
  eq(plain(f[2]):find("━", 1, true) ~= nil, true, "The accent segment is on the rule mid-slide")
  page:animate(f, start + ui.motion.fast + 0.01)
  eq(page:animating(), false)
  eq(plain(f[2]), plain(rest[2]), "The rule is back to rest after the slide")

  local items = {}
  for i = 1, 200 do items[i] = { id = i, name = "row " .. i } end
  local grid = ui.table{ items = items, columns = { { title = "Name", key = "name" } } }
  local list_page = ui.app{ body = grid, focus = grid, hints = { ui.close_hint } }
  list_page:frame(40, 12)
  grid:handle("page_down") -- the first page key only moves to the bottom of this page
  local before = list_page:frame(40, 12)
  grid:handle("page_down")
  local target = grid.index
  local after = list_page:frame(40, 12)
  eq(grid.index, target, "The selection lands at once")
  eq(list_page:animating(), true, "The viewport eases")
  local final_top = grid.top
  local s = grid.scroll.start
  local mid = {}
  for i = 1, 12 do mid[i] = after[i] end
  list_page:animate(mid, s + ui.motion.fast / 3)
  eq(plain(mid[3]) ~= plain(before[3]) and plain(mid[3]) ~= plain(after[3]), true, "Mid-scroll shows rows in between")
  eq(grid.top, final_top, "Hit testing already uses the final viewport")
  list_page:animate(mid, s + ui.motion.fast + 0.01)
  eq(list_page:animating(), false)
  eq(plain(mid[3]):match("row (%d+)"), tostring(final_top + 1), "The scroll settles on the final rows")
  grid:handle("down")
  list_page:frame(40, 12)
  eq(list_page:animating(), false, "Single-row moves do not animate")
  ui.set_motion(false)
  grid:handle("page_down")
  list_page:frame(40, 12)
  tabs:handle("right")
  page:frame(60, 10)
  eq(list_page:animating() or page:animating(), false, "Reduced motion: no scroll or slide")
  ui.set_motion(true)
end

do
  -- Tweened fills and rolling counters.
  local key = {}
  eq(ui.animate_value(key, 0.2), 0.2, "The first value shows as is")
  eq(ui.values_moving(), false)
  local t0 = os.clock()
  local mid = ui.animate_value(key, 0.8)
  eq(mid >= 0.2 and mid < 0.8, true, "A new target eases from the current value")
  eq(ui.values_moving(), true)
  -- Retarget mid-flight: continue from where the fill is, no jump.
  local before = ui.animate_value(key, 0.8)
  local after = ui.animate_value(key, 1.0)
  eq(math.abs(after - before) < 0.05, true, "Retargeting mid-flight continues smoothly")
  eq(ui.animate_value(key, 0), 0, "A reset backwards jumps")
  eq(ui.values_moving(), false, "and leaves nothing moving")

  local bar = ui.progress{ value = 0.1, animate = true }
  local page = ui.app{ body = ui.column{ bar, ui.label{ text = "x" } }, hints = { ui.close_hint } }
  local rest = page:frame(40, 8)
  eq(page:animating(), false, "A static progress bar never animates")
  bar.value = 0.9
  local f = page:frame(40, 8)
  eq(page:animating(), true, "A new value eases the fill")
  eq(page.needs_frame, true, "and asks the loop for frames")
  eq(plain(f[1]):find(" 90%", 1, true) == nil, true, "The label follows the fill, not the target")

  local counter = {}
  eq(ui.rolling(counter, 10), "10")
  local rolled = ui.rolling(counter, 110)
  eq(tonumber(rolled) >= 10 and tonumber(rolled) < 110, true, "Counters roll toward the new number")
  eq(ui.rolling(counter, 50) ~= "50", true, "and roll down too")
  eq(ui.rolling({}, 3.14159, "%.1f"), "3.1", "Counters take a format")
  ui.set_motion(false)
  local still = {}
  ui.animate_value(still, 0.1)
  eq(ui.animate_value(still, 0.7), 0.7, "Reduced motion jumps to the target")
  ui.set_motion(true)
  -- Let every value settle so later checks start at rest.
  local settle = os.clock() + 1
  while ui.values_moving() and os.clock() < settle do end
end

do
  -- Files tree: a refresh glows changed and new entries; expanding and navigating stay quiet.
  local dirs = {
    ["/r"] = { { name = "a.txt", file = true, size = 1 }, { name = "b.txt", file = true, size = 2 }, { name = "sub" } },
    ["/r/sub"] = { { name = "c.txt", file = true, size = 3 } },
    ["/other"] = { { name = "z.txt", file = true, size = 9 } },
  }
  local function fetch(_, path)
    local p = path == "" and "/r" or path
    local entries = {}
    for i, e in ipairs(dirs[p] or {}) do entries[i] = { name = e.name, file = e.file, size = e.size } end
    return { status = "ok", path = p, home = "/home", entries = entries }
  end
  local tree = assert(ui.file_view{ path = "/r", listing = { key = { "glow" }, fetch = fetch }, icons = false })
  local page = ui.app{ body = tree, focus = tree, hints = { ui.close_hint } }
  -- Rows with a tint, once every folder that a frame asked for has answered.
  -- The divider moves too while folders are read, so animating() can't tell.
  local function tinted(frame)
    local count = 0
    for i = 2, 7 do
      local line = frame[i] or ""
      if line:find("48;", 1, true) or line:find("\27%[44m") or line:find("\27%[100m") then count = count + 1 end
    end
    return count
  end
  local function settle()
    for _ = 1, 3 do page:frame(60, 10) page:poll_work() end
    return page:frame(60, 10)
  end
  local quiet = tinted(settle()) -- the selected row
  eq(quiet <= 1, true, "The first listing is quiet")
  tree:handle("last")
  tree:handle("open") -- expand sub: c.txt appears quietly
  eq(tinted(settle()), quiet, "Expanding a folder is not a change")
  dirs["/r"][2].size = 20
  table.insert(dirs["/r"], { name = "new.txt", file = true, size = 5 })
  tree:handle("first")
  tree:refresh()
  local frame = settle()
  eq(tinted(frame), quiet + 2, "A refresh glows the changed and the new entry")
  page:animate(frame, os.clock() + ui.motion.glow + 0.1)
  eq(tinted(frame), quiet, "The glow fades")
  tree:load("/other")
  eq(tinted(settle()), quiet, "A new location starts quiet")
end

do
  local label = ui.label{ text = "ready", height = 1 }
  local row = ui.label{ text = "temporary", height = 1, hidden = true }
  local page = ui.app{ body = ui.column{ label, row } }
  local motion = ui.transitions()
  local function capture(now, width)
    width = width or 46
    local f = page:frame(width, 10)
    motion:observe(page, width, 10, now)
    local result = motion:paint(f, now)
    for i = 1, 10 do
      eq(plain(result[i] or ""):gsub(" +$", ""), plain(f[i] or ""):gsub(" +$", ""), "Only style changes")
    end
    return result
  end
  capture(1)
  eq(motion.active, nil, "First frame is still")
  row.hidden = false
  capture(2)
  eq(motion.active[2].kind, "appear")
  label.disabled = true
  capture(3)
  eq(motion.active[1].kind, "disable")
  label.disabled = false
  capture(4)
  eq(motion.active[1].kind, "enable")
  label.text = "done"
  capture(5)
  eq(motion.active[1].kind, "change")
  row.hidden = true
  local hidden = capture(6)
  eq(motion.active[2].kind, "disappear")
  eq(plain(hidden[2]):find("%S"), nil, "No stale text")
  eq(#page.boxes, 1, "No stale hit target")
  eq(motion:due(6), false, "No duplicate repaint")
  eq(motion:due(7), true, "Final frame due")
  motion:paint(hidden, 7)
  eq(motion.active, nil, "Stop repainting after the fade")
  capture(8, 160)
  eq(motion.active, nil, "Resize is still")
  ui.set_motion(false)
  label.text = "stopped"
  capture(9, 160)
  eq(motion.active, nil, "Reduced motion also covers data changes")
  ui.set_motion(true)
end
do
  local left, right = ui.label{ text = "left" }, ui.label{ text = "right" }
  local page = ui.app{ body = ui.row{ left, right } }
  local motion = ui.transitions()
  page:frame(80, 8)
  motion:observe(page, 80, 8, 1)
  left.text = "updated"
  local frame = page:frame(80, 8)
  motion:observe(page, 80, 8, 2)
  local other = page.boxes[2].lines[1]
  eq(motion:paint(frame, 2)[1]:sub(-#other), other, "A sibling keeps its own styling")
end

do
  -- Only the body flashes on a change. The header, dividers and footer stay steady.
  local tabs = ui.tabs{ items = { "One", "Two" }, index = 1 }
  local count, summary, text = 1, ui.status{ left = "1 item" }, "first"
  local content = ui.rows(function() return { text } end)
  local board, record = ui.column{ tabs, summary, ui.rule(), content }, ui.column{ ui.status{ left = "Task 7" }, ui.rule(), content }
  local page = ui.app{ body = board, counter = function() return count .. "/9" end, hints = { { "↵", "Open" } } }
  local motion, now = ui.transitions(), 0
  local function flashing(shown)
    now = now + 1
    shown = shown or page
    local frame = shown:frame(60, 12)
    motion:observe(shown, 60, 12, now)
    local painted, rows = motion:paint(frame, now), {}
    for y = 1, 12 do
      if painted[y] ~= frame[y] then rows[#rows + 1] = y end
    end
    return table.concat(rows, " ")
  end
  eq(flashing(), "", "First frame is still")
  tabs.index, text = 2, "second"
  eq(flashing(), "5", "A tab switch flashes the body only")
  summary.left, count = "2 items", 2
  eq(flashing(), "", "Summary and footer counter change quietly")
  page.hints = { { "↵", "Resume" } }
  eq(flashing(), "", "A footer action changes quietly")
  tabs.disabled = true
  eq(flashing(), "", "Disabling the tabs is quiet")
  page.body = record
  eq(flashing(), "", "Another header replaces the tabs quietly")
  page.body, text = board, "third"
  eq(flashing(), "5", "And the tabs come back quietly")
  local opened = ui.app{ body = ui.column{ ui.status{ left = "Details" }, ui.rows(function() return { "body" } end) } }
  eq(flashing(opened), "2", "Opening a page flashes its body only")
  opened = ui.app{ body = ui.column{ ui.section{ title = "Delete 1 item" }, ui.rows(function() return { "body" } end) } }
  flashing()
  eq(flashing(opened), "3", "A section title and its gap stay steady too")
  page.body = ui.column{ tabs, ui.rows(function() return { "a", "b", "c", "d" } end) }
  flashing()
  page.body = ui.column{ tabs, ui.status{ left = "One" }, ui.rule(), content }
  eq(flashing(), "5 6", "Rows that left the body never tint a header that took their place")
end

do
  local draws, value = 0, "original"
  local parent = ui.app{ body = ui.rows(function()
    draws = draws + 1
    return { value, "backdrop" }
  end) }
  local motion = ui.transitions()
  local function render(page, time, width)
    width = width or 96
    local frame = parent:frame(width, 20)
    motion:observe(page, width, 20, time)
    local painted = motion:paint(frame, time)
    local layer = page.card_layer
    for y, line in ipairs(frame) do
      if layer and y > layer.y and y <= layer.y + layer.rows then
        local prefix = line:match("^(.-)│")
        local suffix = line:match(".*│(.*)$")
        if prefix then
          eq(painted[y]:sub(1, #prefix), prefix, "The left backdrop stays still")
          eq(painted[y]:sub(-#suffix), suffix, "The right backdrop stays still")
        end
      else
        eq(painted[y], line, "No transition outside the active dialog")
      end
    end
    return painted
  end
  render(parent, 1)
  parent:prompt{ title = "New note", label = "Title", placeholder = "Unnamed", verb = "Create" }
  local dialog = parent.pages[1]
  render(dialog, 2)
  local initial = draws
  value = "updated"
  parent:handle("text", "a")
  render(dialog, 3)
  parent:handle("text", "b")
  local frame = render(dialog, 4)
  eq(dialog.focus.value, "ab")
  eq(motion.active, nil, "Typing never starts a row transition")
  eq(draws, initial, "Typing does not redraw the parent")
  eq(plain(frame[1]):find("original", 1, true), 1)
  dialog.focus.disabled = true
  render(dialog, 5)
  eq(motion.active ~= nil, true, "Changes inside the dialog still animate")
  render(dialog, 6, 80)
  eq(draws, initial + 1, "Resize refreshes the backdrop")
  parent:handle("quit")
  frame = render(parent, 7, 80)
  eq(motion.active, nil, "Dismissing a dialog does not flash the whole pane")
  eq(plain(frame[1]):find("updated", 1, true), 1)
end

print("ui_motion: " .. checks .. " checks passed")
