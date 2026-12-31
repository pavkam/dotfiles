-- Run with luajit .config/rex/tests/files_hosted.lua.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/")
local ui = dofile(root .. "/lib/ui.lua")
local provider = dofile(root .. "/plugins/files/hosted.lua")
local started, reply, busy = 0, nil, true
local job_replies = {}
local rex = {
  json = { encode = function() return "{}" end, decode = function(value) return value end },
  exec = { start = function(argv)
    started = started + 1
    return { running = function() return busy end, wait = function() return { ok = true, stdout = job_replies[argv[#argv]] or reply } end }
  end },
}
local function new_page() return ui.app{ host = rex, body = ui.label{ text = "" } } end
-- A provider with the page that owns its reads.
local function new_provider(toolkit)
  local owner = new_page()
  return provider.new(toolkit, rex, nil, nil, function() return owner end), owner
end
-- An answer needs a turn to start and one to arrive.
local function settle(page)
  local changed = false
  for _ = 1, 4 do changed = page:poll_work() or changed end
  return changed
end
local function is(row, expected) return row ~= nil and row.id == expected.id end
local host, owner = new_provider(ui)
host.head = "main"
host.project = { provider = "GitLab", host = "gitlab.com", path = "group/repo" }
local sha = string.rep("a", 40)
local function run(n, workflow, state)
  return {kind="run", id="run:" .. n, number=n, sequence=n, title=workflow, workflow=workflow,
    state=state, sha=sha, branch="main"}
end
local fork = {kind="review", id="review:1", number=1, title="Fork", state="opened",
  branch="topic", target="main", sha="upstream", same_repo=false}
local local_review = {kind="review", id="review:2", number=2, title="Feature", state="draft",
  branch="topic", target="main", sha="local", same_repo=true}
local issue = {kind="issue", id="issue:3", number=3, title="Text search", state="opened"}
local current, previous, lint = run(12, "Build", "success"), run(11, "Build", "failed"), run(10, "Lint", "failed")
reply = { reviews={items={fork, local_review}}, issues={items={issue}}, runs={items={current, previous, lint}} }
local opened
local landing = host:overview(function(row) opened = row end)
landing:refresh()
landing:refresh()
settle(owner)
assert(started == 1 and host:loading())
busy = false
assert(settle(owner) and not host:loading())
host:activity()
settle(owner)
assert(started == 1)
local branch = host:related("different", "topic")
assert(#branch == 1 and is(branch[1], local_review))
local exact = host:related(sha, nil, "Fix #3")
assert(#exact == 3 and is(exact[1], issue) and is(exact[2], current) and is(exact[3], lint))
assert(#host:related("different", nil, "Other owner/repo#3") == 0)
assert(table.concat(host:issue_refs("Fix #3 & #3, then #11; skip group/repo#12"), ",") == "3,11")
assert(#host:related("upstream") == 1)
local marks = host:badges(sha)
assert(#marks == 3 and marks[1][1] == ui.glyph("gitlab") .. " ", "The provider logo leads the badge row")
host.project.provider = "GitHub"
assert(host:badges(sha)[1][1] == ui.glyph("github") .. " ")
host.project.provider = "GitLab"
rex.args = { icons = false }
assert(#host:badges(sha) == 2, "No logo without icons")
rex.args = nil
local function draw(w, h)
  local text = {}
  for i, line in ipairs(landing:draw(w, h, true)) do
    text[i] = line:gsub("\27%[[%d;]*m", "")
    assert(ui.width(text[i]) == w)
  end
  return table.concat(text, "\n")
end
local small = draw(25, 6)
assert(small:find("Merge requests") and small:find("Open issues") and small:find("Pipelines"))
assert(small:find("MR !1") and not small:find("Text search"))
do
  local page = ui.app{ body = landing, compact_max = 50, focus = landing }
  landing:select_id(fork.id)
  local function frame(w)
    return (table.concat(page:frame(w, 24), "\n"):gsub("\27%[[%d;]*m", ""))
  end
  local mobile = frame(50)
  assert(mobile:find("MR !1") and mobile:find("Fork") and not mobile:find("topic → main", 1, true))
  assert(frame(51):find("topic → main", 1, true))
  assert(frame(120):find("topic → main", 1, true) and page.boxes[1].w == 120)
  assert(started == 1 and is(landing:current(), fork))
end
landing:select_id("reviews")
landing:handle("left")
assert(#landing.rows == 3 and opened == nil)
draw(50, 10)
landing:handle("click", 2, 3) -- the issue group's disclosure arrow
assert(landing:select_id(issue.id))
landing:handle("open")
assert(is(opened, issue))
landing:handle("left")
assert(landing:current().id == "issues")
landing:filter("an issue outside the loaded page")
assert(not landing:current() and landing.source_search().title == "GitLab · All activity")
landing:filter("")
landing:select_id("issues")
landing:handle("left")
assert(not landing:select_id(issue.id))

landing:filter("passed")
assert(is(landing:current(), current) and #landing.rows == 1)
landing:handle("open")
assert(is(opened, current) and not opened.children and started == 1)
landing:filter("")
landing:select_id("runs")
landing:handle("right")
assert(landing:select_id(previous.id))
landing:handle("open")
assert(is(opened, previous) and started == 1)
local job = { id="job:22", kind="job", title="Compile", number=22, state="success" }

-- Slash has the same repository-wide scope from a group, a run, or an
-- empty local filter. Loaded rows supplement provider results by stable ID.
do
  local response
  local page = { host=rex, read_async=function(_, read, _, done)
    return done(read(function(argv)
      assert(argv[3] == "files" and argv[4] == "hosted" and argv[5] == "search" and argv[7] == "activity")
      return {ok=true, stdout=response}
    end))
  end }
  local function find(query, expected)
    local called
    landing.source_search().run(page, query, nil, function(rows, err)
      assert(not err and #rows == #expected)
      for i, row in ipairs(rows) do assert(row.id == expected[i]) end
      called = true
    end)
    assert(called)
  end
  response = {items={current}}
  find("passed build", {current.id}) -- the current selection is a run
  landing:select_id("reviews")
  response = {items={}}
  find("MAIN lint", {lint.id})
  find("passed compile", {})
  landing:filter("nothing loaded")
  assert(not landing:current())
  response = {items={previous}}
  find("failed build", {previous.id})
  landing:filter("")
  landing:select_id("runs")
end

landing:refresh(true)
ui.refetch(owner)
reply = { reviews={items={}}, issues={items={}, error="Check access"}, runs={items={}} }
assert(settle(owner))
landing:select_id("issues")
landing:handle("right")
assert(draw(56, 12):find("Check access") and draw(56, 12):find("No pipelines"))
assert(draw(56, 12):find("Text search") and draw(56, 12):find("Not up to date"), "A failed section keeps its rows")
host:commit(sha, exact, function(data) opened = data end)
reply = { reviews={items={fork}}, runs={items={}, error="Offline"} }
assert(settle(owner) and opened.error:find("Offline") and #opened.items == 4)

-- Each expanded group owns its continuation. Selecting it appends in place.
do
  local new_review = { kind="review", id="review:5", number=5, state="opened", title="New review" }
  local final_review = { kind="review", id="review:6", number=6, state="opened", title="Last review" }
  local another_issue = { kind="issue", id="issue:4", number=4, state="opened", title="Another issue" }
  local data = { reviews={items={fork}, next_cursor="r2"}, issues={items={issue}, next_cursor="i2"},
    runs={items={current}, next_cursor="p2"} }
  host:set_activity(data)
  local tree = host:overview(function() error("Paging must stay in the current tree") end)
  tree:filter("Load more")
  assert(#tree.rows == 0)
  tree:filter("")
  assert(tree:select_id("reviews:more") and tree:current().parent_id == "reviews")
  local before = started
  tree:handle("open")
  tree:handle("open")
  assert(started == before + 1)
  assert(tree:select_id("issues"))
  tree:handle("right")
  assert(tree:select_id("issues:more"))
  tree:handle("open")
  job_replies.r2 = {items={fork, new_review}, next_cursor="r3"}
  job_replies.i2 = {items={another_issue}}
  assert(owner:poll_work() and tree:current().id == another_issue.id)
  assert(#data.reviews.items == 2 and #data.issues.items == 2 and #data.runs.items == 1)
  assert(not tree:select_id("issues:more") and tree:select_id("reviews:more"))
  job_replies.r3 = {error="Offline"}
  tree:handle("open")
  assert(owner:poll_work() and tree:current().more and #data.reviews.items == 2)
  assert(tree:current().error == "Offline")
  job_replies.r3 = {items={final_review}}
  local action_y
  for y, line in ipairs(tree:draw(60, 20, true)) do
    if line:find("Load more", 1, true) then action_y = y break end
  end
  assert(action_y)
  tree:handle("click", action_y, 8)
  tree:handle("click", action_y, 8)
  assert(owner:poll_work() and tree:current().id == final_review.id)
  assert(not tree:select_id("reviews:more") and #data.reviews.items == 3)
  assert(tree:select_id("runs"))
  tree:handle("right")
  assert(tree:select_id("runs:more"))
  job_replies.p2 = {items={current}}
  tree:handle("open")
  assert(owner:poll_work() and tree:current().id == current.id and not tree:select_id("runs:more"))

  -- A slow page from before a refresh must not append to its replacement group.
  data.reviews.next_cursor = "old"
  tree:update()
  assert(tree:select_id("reviews:more"))
  tree:handle("open")
  local fresh = {items={fork}, next_cursor="fresh"}
  host:set_activity({reviews=fresh, issues=data.issues, runs=data.runs})
  tree:update(true)
  job_replies.old = {items={final_review}}
  assert(owner:poll_work() and #fresh.items == 1 and fresh.next_cursor == "fresh")
end

-- Visibility affects the review tree and review searches, including later pages.
-- Keep every loaded item so both controls can be reversed without another read.
for _, name in ipairs({ "GitHub", "GitLab" }) do
  local backend, backend_page = new_provider(ui)
  backend.project = { provider=name, host="example.org", path="group/repo" }
  local merged = {kind="review", id="review:7", number=7, state="merged", title="Integrated"}
  local closed = {kind="review", id="review:8", number=8, state="closed", title="Declined"}
  local data = {reviews={items={merged, closed}, next_cursor="filtered"}, issues={items={issue}}, runs={items={current}}}
  backend:set_activity(data)
  local tree = backend:overview(function() error("Filtering must stay in the tree") end)
  assert(tree:select_id(merged.id))
  local reads = started
  tree:show_review_state("merged", false)
  assert(tree:current().id == "reviews")
  assert(not tree:select_id(merged.id) and tree:select_id(closed.id))
  tree:show_review_state("closed", false)
  assert(not tree:select_id(closed.id) and tree:select_id("reviews"))
  assert(tree:current().count == "0 of 2+" and tree:select_id("reviews:more"))
  assert(started == reads)
  tree:handle("open")
  local older = {kind="review", id="review:9", number=9, state="merged", title="Older merge"}
  job_replies.filtered = {items={older}, next_cursor="only-closed"}
  job_replies["only-closed"] = {items={closed}, next_cursor="drafts"}
  job_replies.drafts = {items={local_review, fork}}
  -- The next page is asked for by the answer before it, and starts a turn later.
  assert(backend_page:poll_work() and not backend_page:poll_work() and started == reads + 2)
  assert(backend_page:poll_work() and not backend_page:poll_work() and started == reads + 3)
  assert(backend_page:poll_work() and tree:current().id == local_review.id)
  assert(not tree:select_id(merged.id) and not tree:select_id(closed.id) and tree:select_id("reviews"))
  assert(tree:current().count == "2 of 5")
  local lookups = {}
  local closed_issue = {kind="issue", id="issue:42", number=42, title="Resolved", state="closed"}
  local search_pages = {
    status={items={merged}, next_cursor="second"}, second={items={closed}, next_cursor="third"},
    third={items={merged, closed, fork, closed_issue}, next_cursor="next"},
  }
  local search_page = { host=rex, read_async=function(_, read, _, done)
    return done(read(function(argv)
      local cursor = argv[#argv]
      lookups[#lookups + 1] = cursor
      return {ok=true, stdout=assert(search_pages[cursor])}
    end))
  end }
  tree.source_search().run(search_page, "status", nil, function(rows, err, cursor)
    assert(#rows == 2 and rows[1] == fork and rows[2] == closed_issue and not err and cursor == "next")
  end)
  assert(table.concat(lookups, ",") == "status,second,third")
  search_pages.second = {items={closed}}
  tree.source_search().run(search_page, "status", nil, function(rows, err, cursor)
    assert(#rows == 0 and not err and not cursor)
  end)
  search_pages.second = {error="Offline"}
  tree.source_search().run(search_page, "status", nil, function(rows, err, cursor)
    assert(#rows == 0 and err == "Offline" and cursor == "second")
  end)
  search_pages.second = {items={closed}, next_cursor="second"}
  tree.source_search().run(search_page, "status", "second", function(rows, err, cursor)
    assert(#rows == 0 and not err and not cursor)
  end)
  search_pages.empty = {items={}, next_cursor="older-runs"}
  search_pages["older-runs"] = {items={previous}}
  tree.source_search().run(search_page, "empty", nil, function(rows, err, cursor)
    assert(#rows == 0 and not err and cursor == "older-runs")
    tree.source_search().run(search_page, "empty", cursor, function(next_rows, next_err, more)
      assert(next_rows[1] == previous and not next_err and not more)
    end)
  end)
  data.reviews.next_cursor = "leave"
  tree:update()
  assert(tree:select_id("reviews:more"))
  tree:handle("open")
  assert(tree:select_id("issues"))
  job_replies.leave = {items={closed}, next_cursor="resume"}
  local pending = started
  assert(backend_page:poll_work() and started == pending and tree:current().id == "issues")
  assert(tree:select_id("reviews:more"))
  tree:handle("open")
  job_replies.resume = {items={older}, next_cursor="resume"}
  assert(backend_page:poll_work() and not tree:select_id("reviews:more") and tree:current().id == fork.id)
  tree:show_review_state("merged", true)
  assert(tree:select_id(merged.id) and not tree:select_id(closed.id))
  tree:filter("Declined")
  assert(not tree:current())
  tree:show_review_state("closed", true)
  assert(tree:current().id == closed.id and tree.query == "Declined")
  assert(#data.reviews.items == 5 and #data.issues.items == 1 and #data.runs.items == 1)
end

-- Run the same reader, key dispatch and layout as a real detail pane.
local detail_ui = setmetatable({ app = function(options)
  local app = ui.app(options)
  function app:run() return self end
  return app
end }, { __index = ui })
local detail_host = provider.new(detail_ui, rex, nil, nil, new_page)
detail_host.project = host.project
local function reader(item, data)
  -- Each reader is a pane of its own, with nothing known yet.
  ui.queries(rex).entries = {}
  local app = detail_host:detail(item)
  reply = data
  assert(settle(app))
  return app
end
local function capture(app, width, height)
  local lines = app:frame(width, height)
  for i, line in ipairs(lines) do
    lines[i] = line:gsub("\27%[[%d;]*m", "")
    assert(ui.width(lines[i]) <= width, lines[i])
  end
  return table.concat(lines, "\n")
end
local function copy_all(app)
  local copied
  app.focus.on_copy = function(_, text) copied = text return true end
  app:handle("select_all")
  app:handle("copy")
  assert(copied == app.focus:selected_text())
  return copied
end
local review = reader(local_review, { author = "sam", fields = { { "Head", "abcdef01" } },
  checks = { { state = "success", title = "Build and test the release" } }, body = "Review body" })
local wide = capture(review, 68, 28)
local col
for _, text in ipairs({ "◇ Draft", "sam", "topic", "abcdef01" }) do
  local start = assert(wide:find(text, 1, true))
  local line = wide:sub(1, start - 1):match("([^\n]*)$")
  col = col or ui.width(line)
  assert(ui.width(line) == col)
end
capture(review, 14, 20)
local review_text = copy_all(review)
assert(review_text:find("Feature\nMR !2  ·  GitLab  ·  group/repo", 1, true))
assert(review_text:find("Status  ◇ Draft\nAuthor  sam\nBranches  topic → main\nHead  abcdef01", 1, true))
assert(review_text:find("Description\nReview body\n\nChecks\nBuild and test the release  ✓ Passed", 1, true))
local issue_page = reader(issue, { author = "sam", body = "First line\r\nSecond line" })
capture(issue_page, 35, 18)
assert(copy_all(issue_page):find("Description\nFirst line\nSecond line", 1, true))
issue_page:handle("document_start")
for _ = 1, 4 do issue_page:handle("select_right") end
local selected
issue_page.focus.on_copy = function(_, text) selected = text return true end
issue_page:handle(issue_page:binding("\3"))
assert(selected == "Text")
local gl_job = reader({ kind = "job", number = 40, title = "Deploy", state = "running", stage = "deploy" },
  { state = "failed", fields = { { "Reason", "script_failure" } } })
capture(gl_job, 24, 16)
local gl_text = copy_all(gl_job)
assert(gl_text:find("Status  × Failed\nStage  deploy\nReason  script_failure", 1, true))
assert(not gl_text:find("Steps", 1, true))

detail_host.project = { provider = "GitHub", host = "github.com", path = "org/repo" }
do
  job.steps = { {number=1, title="Checkout", state="success"}, {number=2, title="Test", state="failed"} }
  local pane = reader(current, {run=current, checks={items={job}}})
  for _, width in ipairs({ 50, 120 }) do
    local frame = capture(pane, width, 20)
    for _, title in ipairs({"Run #12", "Build", "Compile", "Checkout", "Test", "All output"}) do
      assert(frame:find(title, 1, true), frame)
    end
  end
  pane.focus:handle("click", 3, 12)
  assert(pane.focus:current().step.title == "Test")
  pane:handle("up")
  assert(pane.focus:current().step.title == "Checkout")
  reply = { text = "first line\n\nlast line", approximate = true }
  pane:handle("open")
  local log = assert(pane.pages[1])
  assert(log:poll_read())
  assert(capture(log, 50, 18):find("Approximate"))
  log.focus:handle("click", 1, 1)
  log.focus:handle("drag", 1, 6)
  assert(log.focus:selected_text() == "first")
  assert(copy_all(log) == "first line\n\nlast line")
  pane:handle("quit")
  assert(#pane.pages == 0)
  assert(pane.focus:current().step.title == "Checkout")
  assert(pane.focus:select_id("job:22/log"))
  pane:handle("open")
  reply = { error = "Log unavailable" }
  assert(pane.pages[1]:poll_read())
  assert(capture(pane.pages[1], 120, 20):find("Log unavailable"))
  reply = { text = "combined job log" }
  pane:handle("refresh")
  pane.pages[1]:poll_read() -- a read asked for by a refresh starts from the main loop
  assert(pane.pages[1]:poll_read())
  assert(capture(pane.pages[1], 120, 20):find("combined job log"))
end
-- The API ID, workflow ID and human run sequence are deliberately different.
do
  local activity = run(7001, "19", "success")
  activity.sequence, activity.url = 4, "provider/run/7001"
  activity.title = "Workflow #19: Update .github/workflows/check.yml (#42)"
  activity.display_title = "Publish src/app.lua v2.3.1 and #19 [Workflow #19]"
  local data = { run = activity, checks = { items = { job } } }
  local pane = reader(activity, data)
  for _, width in ipairs({ 22, 32, 50, 120 }) do
    local frame = capture(pane, width, 20)
    local brand = assert(frame:find(ui.glyph("github"), 1, true), frame)
    local workflow = assert(frame:find("Workflow #19", brand, true), frame)
    assert(frame:find("Run #4", workflow, true) and not frame:find("Run #7001", 1, true), frame)
    assert(not frame:find("Workflow #19", workflow + 1, true), frame)
    assert(frame:find("org/repo", 1, true) and frame:find(ui.icon("log") .. "All output", 1, true), frame)
    assert(pane:selection_value() == activity.url)
    if width >= 50 then
      assert(frame:find("Update .github/workflows/check.yml (#42)", 1, true), frame)
      assert(frame:find("Publish src/app.lua v2.3.1 and #19", 1, true), frame)
      local ansi = table.concat(pane:frame(width, 20), "\n")
      for _, path in ipairs({ ".github/workflows/check.yml", "src/app.lua" }) do
        assert(ansi:find(ui.paint(ui.theme.accent, path), 1, true), ansi)
      end
    end
  end
  assert(activity.title:match("^Workflow #19") and activity.display_title:match("%[Workflow #19%]$"))
  local frame = capture(pane, 80, 18)
  local _, row = frame:sub(1, assert(frame:find("All output", 1, true))):gsub("\n", "")
  pane:handle("click", row + 1, 11)
  pane:handle("release", row + 1, 11)
  assert(pane.focus:current().title == "All output" and pane.focus:current().id == "job:22/log")
  reply = { text = "full output\nline two" }
  pane:handle("open")
  local log = assert(pane.pages[1])
  assert(log:poll_read())
  capture(log, 32, 18)
  assert(copy_all(log) == reply.text)
  pane:handle("quit")

  local refreshed = run(7001, "12345678", "success")
  refreshed.sequence = 5
  refreshed.title = "(Workflow #12345678) Fix Workflow #123456789 and #4"
  refreshed.display_title = "Workflow #12345678.2"
  reply = { run = refreshed, checks = data.checks }
  pane:handle("refresh")
  assert(settle(pane))
  local narrow = capture(pane, 22, 18)
  assert(narrow:find("Workflow #12345678", 1, true) and narrow:find("Run #5", 1, true), narrow)
  local wide = capture(pane, 120, 18)
  assert(wide:find("Fix Workflow #123456789 and #4", 1, true), wide)
  assert(wide:find("Workflow #12345678.2", 1, true), wide)
  assert(not wide:find("(Workflow #12345678)", 1, true), wide)
  for height = 4, 12 do capture(pane, 24, height) end

  rex.args = { icons = false }
  local fallback = reader(activity, data)
  local plain = capture(fallback, 40, 18)
  assert(plain:find("GitHub › Workflow #19 › Run #4", 1, true), plain)
  assert(plain:find(ui.icon("log", "unicode") .. "All output", 1, true), plain)
  rex.args = nil
end
local since = os.time() - 125
local result = { title = "Compile", state = "in_progress", fields = { { "Started", os.date("!%Y-%m-%dT%H:%M:%SZ", since) } },
  steps = { { title = "Checkout", state = "success" }, { title = "Build the executable", state = "in_progress" },
    { title = "Publish", state = "pending" } } }
local page = reader(job, result)
for _, width in ipairs({ 24, 50, 100 }) do
  local shown = capture(page, width, 22)
  assert(not shown:find("⇧←→ Select", 1, true))
  for _, hint in ipairs({ "⌃P Actions", "Esc Close", "⌃R Refresh" }) do
    assert(shown:find(hint, 1, true), shown)
  end
end
local has_reading
for _, shortcut in ipairs(page.shortcuts) do
  if shortcut[1] == "Ctrl+A" then has_reading = true end
end
assert(has_reading)
local function step_column(text, label, status)
  for line in text:gmatch("[^\n]+") do
    if line:find(label, 1, true) then
      local column = assert(line:find(status, 1, true))
      return ui.width(line:sub(1, column - 1))
    end
  end
  error("Missing step " .. label)
end
local rendered = capture(page, 70, 22)
local step_ink
for _, run in ipairs(page.focus.style_runs) do
  if page.focus.value:sub(run.start + 1, run.stop) == "Checkout" then step_ink = run.style end
end
assert(step_ink == "text")
assert(step_column(rendered, "Checkout", "✓ Passed") == step_column(rendered, "Build the executable", "▶ Running"))
assert(rendered:find("2m ago", 1, true))
local narrow = capture(page, 18, 64)
assert(narrow:match("Checkout *\n *✓ Passed"), "A narrow pane stacks the result below the step name")
for _, width in ipairs({ 9, 18, 28, 40 }) do capture(page, width, 16) end
local text = copy_all(page)
assert(text:find("Steps\nCheckout  ✓ Passed\nBuild the executable  ▶ Running\nPublish  Pending", 1, true))
assert(not text:find("•", 1, true))
local reads_before = started
assert(not page:on_tick(since + 180) and started == reads_before)
assert(page.focus:selected_text() == text)
page:handle("left")
assert(page:on_tick(since + 180) and started == reads_before)
assert(page.focus.value:find("3m ago", 1, true))
for _, finish in ipairs({ { "success", "✓ Passed" }, { "failure", "× Failed" } }) do
  local old = copy_all(page)
  page:handle("refresh")
  local source = finish[1] == "success" and "2024-01-02T16:17:18Z" or "2024-01-02T21:47:18+05:30"
  reply = { state = finish[1], fields = { { "Finished", source }, { "Reason", source } },
    steps = { { title = "Build the executable", state = finish[1] } } }
  assert(settle(page) and page.focus:selected_text() == old)
  page:handle("left")
  assert(page:on_tick(os.time()))
  capture(page, 24, 20)
  local updated = copy_all(page)
  assert(updated:find("Status  " .. finish[2], 1, true))
  assert(updated:find("Finished  " .. os.date("%Y-%m-%d %H:%M:%S %Z", 1704212238), 1, true))
  assert(updated:find("Reason  " .. source, 1, true) and reply.fields[1][2] == source)
  assert(updated:find("Steps\nBuild the executable  " .. finish[2], 1, true))
  local last_style = page.focus.style_runs[#page.focus.style_runs]
  assert(last_style.style == (finish[1] == "success" and "success" or "danger"))
end
page:handle("refresh")
reply = { error = "Provider unavailable" }
assert(settle(page) and page:message() == reply.error)
assert(page.focus:selected_text():find("× Failed", 1, true))
print("Passed hosted Files tree pagination, job states, timestamps, narrow detail layout and selection checks")
