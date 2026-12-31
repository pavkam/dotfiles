-- Shared queries, mutations and the work they show, with a fake host and clock.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local checks = 0
local function check(ok, message)
  checks = checks + 1
  if not ok then error(message or "check failed", 2) end
end
local function eq(a, b, message)
  check(a == b, (message or "") .. " expected " .. tostring(b) .. ", got " .. tostring(a))
end
local function plain(text) return (text:gsub("\27%[[%d;]*m", "")) end

-- A host whose commands end when the test says so.
local function rig()
  local jobs, host = {}, { exec = {} }
  function host.exec.start(argv, options)
    if argv[1] == "missing" then return nil, "missing command" end
    local job = { argv = argv, options = options, name = table.concat(argv, " ") }
    function job:running() return not self.result end
    function job:kill() self.killed = true end
    function job:wait()
      if not self.result and self.on_wait then self.on_wait(self) end
      check(self.result and not self.killed, "Never collect a running or cancelled job: " .. self.name)
      return self.result
    end
    function job:reply(text) self.result = { ok = true, stdout = text } return self end
    function job:fail(text) self.result = { ok = false, stderr = text } return self end
    jobs[#jobs + 1] = job
    return job
  end
  return host, jobs
end
local function command(name)
  return function(exec)
    local result, err = exec({ name })
    if not result or not result.ok then return nil, err or result.stderr end
    return result.stdout
  end
end
local function page_with(host, text, opts)
  opts = opts or {}
  opts.host, opts.body = host, opts.body or ui.label{ text = text }
  opts.hints = opts.hints or { ui.close_hint }
  return ui.app(opts)
end
local function draw(page) page.needs_frame = nil return plain(table.concat(page:frame(60, 12), "\n")) end

do -- Drawing returns at once, one fetch serves everyone, data redraws the page.
  local host, jobs = rig()
  local seen = {}
  local function agent(id)
    return ui.label{ text = function()
      local q = ui.query{ key = { "agents", "hub" }, fetch = command("inspect"),
        select = function(all) return all == "claude" and id .. ":" .. all or false end }
      seen[id] = q
      return q.data or id
    end }
  end
  local page = page_with(host, nil, { body = ui.column{ agent("a"), agent("b") } })
  local text = draw(page)
  check(text:find("a", 1, true) and #jobs == 0, "The first frame draws the fallback and runs nothing")
  eq(seen.a.status, "loading")
  eq(seen.a.fetching, true)
  page:poll_work(100)
  eq(#jobs, 1, "Two components share one fetch")
  draw(page)
  page:poll_work(100.1)
  eq(#jobs, 1, "Repainting keeps the fetch")
  check(page:working(100.1), "A first load is work")
  jobs[1]:reply("claude")
  check(page:poll_work(100.2), "Data redraws the page")
  text = draw(page)
  check(text:find("a:claude", 1, true) and text:find("b:claude", 1, true), "Both show their part")
  eq(seen.a.status, "ready")
  check(not page:working(100.2), "Work ends with the answer")
  page:poll_work(1000)
  eq(#jobs, 1, "Nothing is read again without an interval")
end

do -- A component that is no longer drawn stops its fetch and keeps the cache.
  local host, jobs = rig()
  local shown, id = true, "one"
  local label = ui.label{ text = function()
    if not shown then return "none" end
    local q = ui.query{ key = { "item", id }, stale = 10, fetch = command("read " .. id) }
    return q.data or "waiting"
  end }
  local page = page_with(host, nil, { body = label })
  draw(page) page:poll_work(1)
  id = "two"
  draw(page) page:poll_work(1)
  check(jobs[1].killed and #jobs == 2, "A new key cancels the old fetch")
  jobs[2]:reply("second") page:poll_work(2)
  shown = false draw(page)
  shown = true
  check(draw(page):find("second", 1, true), "The cached answer shows at once")
  page:poll_work(3)
  eq(#jobs, 2, "A fresh answer is not read again")
  shown = false draw(page)
  page:poll_work(20)
  shown = true
  check(draw(page):find("second", 1, true), "A stale answer still shows")
  page:poll_work(20)
  eq(#jobs, 3, "and is read again")
  shown = false draw(page)
  check(jobs[3].killed and ui.queries(host):get({ "item", "two" }) == "second")
  page:poll_work(400)
  eq(ui.queries(host):get({ "item", "two" }), nil, "An unobserved answer expires")
end

do -- keep = 0 forgets as soon as nobody looks.
  local host, jobs = rig()
  local page = page_with(host, "x")
  page:observe("v", { key = "v", keep = 0, fetch = command("v") })
  page:poll_work(1) jobs[1]:reply("old") page:poll_work(1)
  page:unobserve("v")
  eq(page:observe("v", { key = "v", keep = 0, fetch = command("v") }).data, nil)
end

do -- Errors keep the data, thrown errors are errors, nil is a failure, false is data.
  local host, jobs = rig()
  local calls, page = {}, page_with(host, "x")
  local def = { key = { "tasks", 1 }, stale = 999, fetch = command("tasks") }
  page:observe("tasks", def, function(data, result) calls[#calls + 1] = { data, result.error } end)
  page:poll_work(1) jobs[1]:reply("rows") page:poll_work(1)
  eq(#calls, 1)
  check(page:refresh(), "Ctrl+R works without on_refresh")
  page:poll_work(2) jobs[2]:reply("rows") page:poll_work(2)
  eq(#calls, 1, "Equal data is not a change")
  page:refresh() page:poll_work(3) jobs[3]:fail("offline") page:poll_work(3)
  local q = page:observed("tasks")
  check(q.data == "rows" and q.error == "offline" and q.status == "failed", "The last good data stays")
  check(q.stale, "A failed refresh marks it as outdated, however recent it is")
  check(calls[2][1] == "rows" and calls[2][2] == "offline", "The page model hears about the error")
  page:refresh() page:poll_work(4) jobs[4]:reply("rows") page:poll_work(4)
  check(page:observed("tasks").error == nil and #calls == 3, "Success clears the error")
  page:observe("bad", { key = "bad", fetch = function() error("broken parser", 0) end })
  page:observe("none", { key = "none", fetch = function() end })
  page:observe("missing", { key = "missing", fetch = command("missing") })
  page:observe("no", { key = "no", fetch = function() return false end })
  page:poll_work(5)
  eq(page:observed("bad").error, "broken parser")
  eq(page:observed("none").error, "No data")
  eq(page:observed("missing").error, "missing command")
  check(page:observed("no").data == false and page:observed("no").status == "ready")
end

do -- Keys are typed and exact. Prefixes match whole parts.
  local host = rig()
  local cache = ui.queries(host)
  cache:set({ "a", 1 }, "number") cache:set({ "a", "1" }, "text") cache:set("a1", "joined")
  cache:set({ "a", { 1, 2 } }, "list")
  eq(cache:get({ "a", 1 }), "number") eq(cache:get({ "a", "1" }), "text") eq(cache:get({ "a1" }), "joined")
  eq(cache:get({ "a", { 1, 2 } }), "list")
  eq(cache:invalidate({ "a" }), 3)
  check(not pcall(cache.set, cache, { name = "x" }, 1) and not pcall(cache.set, cache, {}, 1), "Bad keys fail loudly")
  cache:set("flag", false)
  cache:set("flag", function(old) check(old == false, "An updater sees false") return true end)
  eq(cache:get("flag"), true)
end

do -- Invalidation, set and refresh never let an older read win.
  local host, jobs = rig()
  local page = page_with(host, "x")
  page:observe("row", { key = { "row", 7 }, stale = 60, fetch = command("row") })
  page:poll_work(1)
  ui.queries(host):invalidate({ "row" })
  page:poll_work(1)
  check(jobs[1].killed and #jobs == 2, "A read from before the change starts again")
  ui.queries(host):set({ "row", 7 }, "saved")
  check(jobs[2].killed and page:observed("row").data == "saved")
  page:poll_work(2)
  eq(#jobs, 3)
  page:refresh() page:poll_work(2)
  eq(#jobs, 3, "A refresh joins the running fetch")
  jobs[3]:reply("fresh") page:poll_work(3)
  local q = page:observed("row")
  check(q.data == "fresh" and not q.stale)
end

do -- Switching keys keeps the previous rows, without delivering them as new.
  local host, jobs = rig()
  local page, got = page_with(host, "x"), {}
  local function tab(name)
    return page:observe("rows", { key = { "rows", name }, stale = 60, previous = true, fetch = command(name) },
      function(data) got[#got + 1] = data end)
  end
  tab("open") page:poll_work(1) jobs[1]:reply("open rows") page:poll_work(1)
  local q = tab("done")
  check(q.data == "open rows" and q.previous and #got == 1)
  page:poll_work(2) jobs[2]:reply("done rows") page:poll_work(2)
  q = page:observed("rows")
  check(q.data == "done rows" and not q.previous)
  tab("open")
  eq(got[3], "open rows", "A cached key is delivered at once")
  eq(#jobs, 2)
end

do -- Retry, back-off and enabled.
  local host, jobs = rig()
  local page = page_with(host, "x")
  page:observe("r", { key = "r", retry = 1, fetch = command("r") })
  page:poll_work(1) jobs[1]:fail("flaky") page:poll_work(1)
  eq(page:observed("r").status, "loading", "An attempt left is not a failure yet")
  page:poll_work(1.5) eq(#jobs, 1)
  page:poll_work(2.1) eq(#jobs, 2)
  jobs[2]:fail("down") page:poll_work(2.2)
  eq(page:observed("r").error, "down")
  page:poll_work(50) eq(#jobs, 2)
  local def = { key = "off", enabled = false, fetch = command("off") }
  page:observe("off", def) page:poll_work(51) eq(#jobs, 2)
  def.enabled = nil
  page:observe("off", def) page:poll_work(52) eq(#jobs, 3)
  def.enabled = false
  page:observe("off", def) check(jobs[3].killed, "Disabling stops the fetch")
end

do -- Intervals run on the visible page only, quietly, and back off.
  local host, jobs = rig()
  local page = page_with(host, "x", { auto_refresh = { every = 1000, run = function() return false end,
    hidden = function() return false end } })
  page:observe("clock", { key = "clock", every = 2, idle_every = 2, fetch = command("clock") })
  page:poll_work(100) jobs[1]:reply("1") page:poll_work(100)
  page:poll_work(101) eq(#jobs, 1)
  page:poll_work(102.1) eq(#jobs, 2)
  check(not page:working(102.2), "A short poll stays quiet")
  check(page:working(102.4), "A long one shows")
  page.pulse_start = nil
  jobs[2]:reply("2") page:poll_work(102.5)
  check(page.pulse_start, "Changed data pulses")
  local child = page:push(page_with(host, "child"))
  page:poll_work(110) eq(#jobs, 2, "A covered page does not poll")
  page:pop() check(child.parent_page == page)
  page:poll_work(110.1) eq(#jobs, 3, "It catches up when shown")
  jobs[3]:fail("down") page:poll_work(110.2)
  page:poll_work(112.5) eq(#jobs, 3, "Failures wait longer")
  page:poll_work(114.3) eq(#jobs, 4)
  page.refresh_state.hidden = true
  page.auto_refresh.hidden = function() return true end
  jobs[4]:reply("3") page:poll_work(114.4)
  page:poll_work(120) eq(#jobs, 4, "A hidden pane polls rarely")
end

do -- Only components that show fetching or stale redraw for them.
  local host, jobs = rig()
  local flag = false
  local page = page_with(host, nil, { body = ui.label{ text = function()
    local q = ui.query{ key = "f", fetch = command("f") }
    return (q.data or "-") .. (flag and q.fetching and " …" or "")
  end } })
  draw(page) page:poll_work(1) jobs[1]:reply("v") page:poll_work(1) draw(page)
  page:refresh() page.needs_frame = nil
  page:poll_work(2) jobs[2]:reply("v") page:poll_work(2)
  check(not page.needs_frame, "Equal data needs no frame")
  flag = true draw(page)
  page:refresh() page:poll_work(3)
  check(page.needs_frame and draw(page):find("v …", 1, true))
  jobs[3]:reply("v") page:poll_work(3)
  check(page.needs_frame and not draw(page):find("…", 1, true), "The mark clears without new data")
end

do -- At most six fetches run together.
  local host, jobs = rig()
  local page = page_with(host, "x")
  for i = 1, 9 do page:observe("n" .. i, { key = { "n", i }, fetch = command("n" .. i) }) end
  page:poll_work(1) eq(#jobs, 6)
  jobs[1]:reply("done") page:poll_work(1) eq(#jobs, 7)
  page:shutdown()
  local killed = 0
  for _, job in ipairs(jobs) do killed = killed + (job.killed and 1 or 0) end
  check(killed == 6 and not page.observers, "Closing the page stops its reads")
end

do -- Writes: ordered in a scope, parallel across scopes, never killed or repeated.
  local host, jobs = rig()
  local page, done = page_with(host, "x"), {}
  page:observe("t", { key = { "tasks", 1 }, stale = 999, fetch = command("tasks") })
  page:poll_work(1) jobs[1]:reply("a") page:poll_work(1)
  local dialog = page:push(page_with(host, "dialog"))
  local save = dialog:mutation{ scope = "tasks", invalidates = { { "tasks" } },
    run = function(exec, input) return command("save " .. input)(exec) end,
    on_success = function(_, input) done[#done + 1] = input end }
  local other = dialog:mutation{ run = command("other"), on_error = function(err) done[#done + 1] = err end }
  save:run("one") save:run("two") other:run()
  check(save.pending and ui.saving(page))
  page:poll_work(2)
  eq(#jobs, 3, "One write of each scope")
  local names = { [jobs[2].name] = jobs[2], [jobs[3].name] = jobs[3] }
  check(names["save one"] and names.other and page:working(2))
  page:pop() page:refresh()
  names["save one"]:reply("ok") names.other:fail("denied")
  page:poll_work(3) page:poll_work(3)
  check(not names["save one"].killed and #done == 2, "A closed dialog does not stop its write")
  check(not page.notice, "A handled error is not repeated")
  local second
  for _, job in ipairs(jobs) do if job.name == "save two" then second = job end end
  check(second and save.pending, "The next write of the scope follows")
  second:fail("disk full") page:poll_work(4)
  check(save.error == "disk full" and not save.pending and not ui.saving(page))
  check(page.notice and page.notice.text == "disk full", "The visible page reports it")
  page:poll_work(5)
  eq(jobs[#jobs].name, "tasks", "The source is read again")
end

do -- A write has to answer. false counts, a bare nil does not.
  local host = rig()
  local page = page_with(host, "x")
  local silent, no = page:mutation{ run = function() end }, page:mutation{ run = function() return false end }
  local broken = page:mutation{ run = function() error("broken", 0) end }
  silent:run() no:run() broken:run() page:poll_work(1) page:poll_work(1)
  eq(silent.error, "No answer") eq(broken.error, "broken")
  check(no.error == nil and no.data == false and not no.pending)
end

do -- Closing waits for the write, and a failure keeps the viewer open.
  local host, jobs = rig()
  local page = page_with(host, "x")
  local save = page:mutation{ run = command("save"), on_error = function() end }
  save:run() page:poll_work(1)
  page:handle("quit")
  check(page.closed and page:holds_close() and page.notice.text:find("Saving", 1, true))
  jobs[1]:fail("offline") page:poll_work(2)
  check(page:holds_close() and not page.closed and page.notice.text == "offline")
  save:run() page:poll_work(3) page:handle("quit")
  check(page:holds_close())
  jobs[2]:reply("ok") page:poll_work(4)
  check(not page:holds_close() and page.closed)
  -- The terminal is gone: finish what was asked for before leaving.
  save:run() save:run()
  page:poll_work(5)
  local count = 0
  jobs[3].on_wait = function(job) count = count + 1 job:reply("ok") end
  local start = host.exec.start
  host.exec.start = function(...) local job = start(...) job.on_wait = jobs[3].on_wait return job end
  page:shutdown()
  eq(count, 2) check(not ui.saving(page))
end

do -- Reads on a page: long polls are not work, a dialog shows on the page behind it.
  local host, jobs = rig()
  local page = page_with(host, "page")
  page:read_async({ "wait" }, {}, function() return false end)
  page.pending_read.waiting = true
  check(not page:working(os.clock() + 10))
  page.pending_read.waiting = nil
  check(page:working(os.clock() + 10) and not page:working(page.pending_read.started))
  page:cancel_read()
  page:frame(60, 20)
  local divider = assert(page.divider_row)
  page:confirm("Sure?", function() end)
  local still = page:frame(60, 20)[divider]
  page:mutation{ run = command("save") }:run()
  page:poll_work(1)
  local frame = page:frame(60, 20)
  check(frame[divider] ~= still, "The divider behind the dialog moves")
  jobs[#jobs]:reply("ok") page:poll_work(2)
  page.pages[1].pulse_start = nil
  eq(page:frame(60, 20)[divider], still, "and rests again")
end

do -- A message on the divider leaves room for the spinner.
  local host, jobs = rig()
  local page = page_with(host, "page")
  local function row() page:frame(40, 12) return plain(page:frame(40, 12)[page.divider_row]) end
  local function spins(line)
    for glyph in ("⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"):gmatch(ui.utf8_char) do
      if line:find(glyph, 1, true) then return true end
    end
    return false
  end
  for _, text in ipairs({ "Copied", ("A long message "):rep(9) }) do
    page:notify(text, "success")
    local still = row()
    check(still:find("✓", 1, true) and not spins(still))
    page:mutation{ run = command("save") }:run()
    page:poll_work(1)
    local moving = row()
    check(spins(moving) and moving:find("✓", 1, true) and ui.width(moving) == ui.width(still), "Both show")
    jobs[#jobs]:reply("ok") page:poll_work(2)
    page.pulse_start = nil
    eq(row(), still)
  end
end

do -- Nothing hangs for ever, and the cache is bounded.
  local host, jobs = rig()
  local page = page_with(host, "x")
  page:observe("a", { key = "a", fetch = function(exec)
    return exec({ "own" }, { timeout = 3, stdin = "" }).stdout
  end })
  page:mutation{ run = command("none") }:run()
  page:poll_work(1)
  for _, job in ipairs(jobs) do eq(job.options.timeout, job.name == "own" and 3 or 60) end
  local cache = ui.queries(host)
  cache:poll(1)
  for i = 1, 600 do cache:set({ "n", i }, i) end
  cache:poll(40)
  local count = 0
  for _ in pairs(cache.entries) do count = count + 1 end
  check(count <= 501 and cache.entries["s1:a"], "The oldest unobserved answers go first")
end

do -- An operation goes on under another page and refreshes what it changed.
  local host, jobs = rig()
  local page = page_with(host, "page")
  page:observe("files", { key = "files", stale = 99, fetch = command("list") })
  page:poll_work(1) jobs[1]:reply("a") page:poll_work(1)
  page:prompt{ title = "Copy", label = "To", value = "x", invalidates = { "files" }, run = function(work)
    work.exec({ "copy one" }) work.exec({ "copy two" })
    return "Copied"
  end }
  local dialog = page.pages[1]
  page:frame(60, 20)
  dialog:handle("open")
  eq(jobs[2].name, "copy one")
  local over = page:push(page_with(host, "over"))
  jobs[2]:reply("") page:poll_work(2)
  check(jobs[3] and jobs[3].name == "copy two" and page:working(2), "The covered write advances")
  jobs[3]:reply("") page:poll_work(3) page:poll_work(100)
  check(#page.pages == 2 and page.pages[2] == over, "It never closes the page on top")
  eq(jobs[4].name, "list")
  page:pop() page:poll_work(101)
  eq(#page.pages, 0)
end

do -- A host without background commands answers in the same pass.
  local calls = 0
  local host = { exec = function() calls = calls + 1 return { ok = true, stdout = "now" } end }
  local page = page_with(host, "x")
  page:observe("v", { key = "v", fetch = command("v") })
  eq(calls, 0) page:poll_work(1)
  check(calls == 1 and page:observed("v").data == "now")
  eq(ui.query{ key = "v", fetch = command("v") }.status, "loading", "Outside a frame another host's cache stays apart")
  eq(calls, 1)
end
do -- A write may ask for others in new scopes while it starts.
  local host = rig()
  local page, ran = page_with(host, "x"), 0
  page:mutation{ scope = "first", run = function()
    for i = 1, 20 do
      page:mutation{ scope = "next" .. i, run = function() ran = ran + 1 return true end }:run()
    end
    return true
  end }:run()
  for i = 1, 5 do page:poll_work(i) end
  check(ran == 20 and not ui.saving(page), "Every write runs once")
end
do -- A page that is not open hears of a change when it is shown. pulse = false keeps the divider still.
  local host, jobs = rig()
  local shown, tab = page_with(host, "shown"), page_with(host, "tab")
  local heard = {}
  shown:observe("v", { key = "v", every = 2, stale = 2, pulse = false, fetch = command("v") },
    function(data) heard[#heard + 1] = "shown " .. data end)
  tab:observe("v", { key = "v", every = 2, stale = 2, fetch = command("v") },
    function(data) heard[#heard + 1] = "tab " .. data end)
  shown:poll_work(1) jobs[1]:reply("a") shown:poll_work(2)
  shown:poll_work(5) jobs[2]:reply("b") shown:poll_work(6)
  eq(table.concat(heard, ", "), "shown a, shown b")
  check(not shown.pulse_start and not tab.pulse_start, "Neither page pulses")
  tab:poll_work(6.1)
  eq(table.concat(heard, ", "), "shown a, shown b, tab b", "Only the newest answer counts")
  tab:poll_work(6.2)
  eq(#heard, 3)
end
do -- Without an interval a failing request still backs off.
  local host, jobs = rig()
  local page = page_with(host, "x")
  page:observe("v", { key = { "down" }, every = 0, idle_every = 0, stale = 60,
    fetch = function(exec, context) context.wait() local result = exec({ "wait" }) return nil, result.stderr end })
  for i = 1, 60 do
    page:poll_work(i / 10)
    local job = jobs[#jobs]
    if job and job:running() then job:fail("offline") end
  end
  check(#jobs >= 2 and #jobs <= 3, "A dead host is asked " .. #jobs .. " times in 6 seconds")
end

do -- A fetch that waits for news is no work, holds no slot and gives way to Ctrl+R.
  local host, jobs = rig()
  local page, seen, saw = page_with(host, "x"), {}, nil
  local function news(exec, context)
    if context.data then context.wait() end
    local result = exec({ context.data and "wait" or "read" }, { timeout = 60 })
    return result.ok and result.stdout or nil, result.stderr
  end
  for i = 1, 7 do
    page:observe("v" .. i, { key = { "v", i }, every = 0, idle_every = 0, stale = 60, fetch = news },
      function(data) seen[i] = data end)
  end
  page:poll_work(1)
  eq(#jobs, 6, "Reads share the slots")
  for i = 1, 6 do jobs[i]:reply("a") end
  page:poll_work(2) jobs[7]:reply("a") page:poll_work(3) page:poll_work(4)
  eq(#jobs, 14, "All seven wait at the same time")
  check(not page:working(60), "Waiting is no work, however long")
  check(not page:observed("v1").fetching and not page:observed("v1").stale)
  page.pulse_start = nil
  local first
  for i = 8, 14 do first = first or jobs[i].name == "wait" and jobs[i] end
  first:reply("b") page:poll_work(5)
  for i = 1, 7 do saw = saw or seen[i] == "b" end
  check(saw and page.pulse_start, "News is delivered and pulses the divider")
  page:poll_work(6)
  local before = #jobs
  page:refresh()
  check(page:working(6), "Ctrl+R is work at once")
  page:poll_work(7)
  local killed = 0
  for i = 1, before do if jobs[i].killed then killed = killed + 1 end end
  eq(killed, 7, "It replaces every waiting request")
end
print("ui_query: " .. checks .. " checks passed")
