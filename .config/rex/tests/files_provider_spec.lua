-- Answers of GitHub and GitLab in Files: what stays after a failure, when they
-- are asked for again, and that a view never changes a shared answer.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")

describe("Files provider answers", function()
  local host, page, rex, jobs, reply, provider, clock
  local listed = { update = function() end } -- the provider's tab

  local function review(n, state)
    return { kind = "review", id = "review:" .. n, number = n, title = "Change " .. n, state = state or "opened",
      branch = "topic-" .. n, target = "main", sha = "sha" .. n, same_repo = true }
  end
  local function run(n)
    return { kind = "run", id = "run:" .. n, number = n, sequence = n, title = "Build", workflow = "Build",
      state = "success", sha = "sha1", branch = "main" }
  end
  local function good()
    return { reviews = { items = { review(1) } }, issues = { items = {} }, runs = { items = { run(1) } } }
  end
  local function settle(owner)
    for _ = 1, 4 do
      clock = clock + 0.01
      local target = owner or page
      target:poll_work(clock)
    end
  end
  -- Leave the page for longer than an answer stays fresh, and return to it.
  local function come_back()
    page:unobserve("files.activity")
    settle()
    clock = clock + 120
    settle()
    host:activity(host.view)
    settle()
  end
  -- Ctrl+R as the app handles it.
  local function refresh(owner)
    local target = owner or page
    target:handle("refresh")
    settle(target)
  end
  local function copy(value)
    if type(value) ~= "table" then return value end
    local out = {}
    for key, item in pairs(value) do out[key] = copy(item) end
    return out
  end
  local function shared()
    for _, entry in pairs(ui.queries(rex).entries) do
      if entry.key[8] == "activity" then return entry.data end
    end
  end
  local function new_host(place)
    local made = provider.new(ui, rex, nil, place, function() return page end)
    made.project = { provider = "GitHub", host = "github.com", path = "org/repo", remote = "origin" }
    return made
  end

  before_each(function()
    clock = 1000
    jobs, reply = {}, good()
    rex = { json = { encode = function() return "{}" end, decode = function(value) return value end } }
    rex.exec = { start = function(argv)
      jobs[#jobs + 1] = argv
      return { running = function() return false end, kill = function() end,
        wait = function() return { ok = true, stdout = copy(reply) } end }
    end }
    provider = dofile(root .. "/plugins/files/hosted.lua")
    page = ui.app{ host = rex, body = ui.label{ text = "" }, on_refresh = function()
      if not host.view then return end
      host:retry()
      host:activity(host.view)
    end }
    host = new_host()
  end)

  it("shares one answer until it is stale", function()
    host:activity(listed)
    settle()
    host:activity(listed)
    settle()
    assert.equal(1, #jobs)
    come_back()
    assert.equal(2, #jobs)
  end)

  it("asks once for the marks in another tab, which a refresh there leaves alone", function()
    host:activity()
    settle()
    assert.equal(1, #jobs)
    assert.equal(1, #host.data.reviews.items)
    refresh()
    come_back()
    assert.equal(1, #jobs)
    host:activity(listed)
    settle()
    assert.equal(2, #jobs)
  end)

  it("keeps rows and badges after a failure and says why", function()
    host:activity(listed)
    settle()
    reply = { error = "Request timed out" }
    refresh()
    assert.equal("Request timed out", host.failed)
    assert.equal(1, #host.data.reviews.items)
    assert.equal(1, #host:related("sha1", nil) - 1)
    reply = good()
    come_back()
    assert.is_nil(host.failed)
  end)

  it("shows the reason when there never was an answer, and asks again on return", function()
    reply = { error = "Request timed out" }
    local tree = host:overview(function() end)
    host:activity(tree)
    settle()
    assert.is_nil(host.data)
    assert.equal("Request timed out", tree.empty)
    reply = good()
    come_back()
    assert.equal("", tree.empty)
    assert.is_true(tree:select_id("review:1"))
  end)

  for _, err in ipairs({ "Rate limited. Try again later", "Check gh authentication and repository access" }) do
    it("asks again only on request after: " .. err, function()
      host:activity(listed)
      settle()
      reply = { error = err }
      refresh()
      local asked = #jobs
      reply = good()
      come_back()
      come_back()
      assert.equal(asked, #jobs)
      assert.equal(err, host.failed)
      assert.equal(1, #host.data.reviews.items)
      refresh()
      assert.equal(asked + 1, #jobs)
      assert.is_nil(host.failed)
    end)
  end

  it("stops asking when one section reports the rate limit", function()
    reply.runs = { items = {}, error = "Rate limited. Try again later" }
    host:activity(listed)
    settle()
    come_back()
    assert.equal(1, #jobs)
  end)

  it("goes on asking when only one section has no access", function()
    reply.runs = { items = {}, error = "Check gh authentication and repository access" }
    host:activity(listed)
    settle()
    come_back()
    assert.equal(2, #jobs)
  end)

  it("keeps the rows of a section that failed inside a good answer", function()
    local tree = host:overview(function() end)
    host:activity(tree)
    settle()
    reply = good()
    reply.reviews = { items = {}, error = "gh request failed" }
    reply.runs = { items = { run(1), run(2) } }
    refresh()
    assert.is_true(tree:select_id("review:1"))
    assert.equal("gh request failed", host.data.reviews.error)
    assert.equal(2, #host.data.runs.items)
  end)

  it("never changes the shared answer by drawing or paging", function()
    reply.reviews.next_cursor = "2"
    local before = copy(reply)
    local tree = host:overview(function() end)
    page.body, page.focus = tree, tree
    host:activity(tree)
    settle()
    page:frame(80, 20)
    reply = { items = { review(2) }, next_cursor = nil }
    tree:select_id("reviews:more")
    tree:handle("open")
    settle()
    page:frame(80, 20)
    assert.equal(2, #host.data.reviews.items)
    before.paged = 0
    assert.same(before, shared())
  end)

  local function open_pane(item)
    local make = ui.app
    ui.app = function(options)
      local made = make(options)
      function made:run() return self end
      return made
    end
    local git = { file = function(_, path, _, _, _, on_open)
      return { id = path, label = path, cells = {}, on_open = on_open }
    end }
    local pane = host:detail(item, function() end, nil, git)
    ui.app = make
    settle(pane)
    return pane
  end

  it("asks on the first Ctrl+R of a pane that came with its rows", function()
    host:activity(listed)
    settle()
    local pane = open_pane({ kind = "group", section = "related", title = "Related", sha = "sha1", items = { run(1) } })
    assert.equal(1, #jobs)
    pane:handle("refresh")
    settle(pane)
    assert.equal(2, #jobs)
    pane:handle("refresh")
    settle(pane)
    assert.equal(3, #jobs)
  end)

  it("loads a group that opens without rows, each view with rows of its own", function()
    reply = { items = { review(1) } }
    local before = copy(reply)
    local list = open_pane({ kind = "group", section = "issues", title = "Issues" })
    local row = assert(list.focus:current())
    row.title = "Changed by the view"
    before.paged = 0
    for _, entry in pairs(ui.queries(rex).entries) do assert.same(before, entry.data) end
  end)

  it("starts again from the first page on refresh and keeps the selection", function()
    reply.reviews.next_cursor = "2"
    local tree = host:overview(function() end)
    host:activity(tree)
    settle()
    reply = { items = { review(2) } }
    tree:select_id("reviews:more")
    tree:handle("open")
    settle()
    tree:select_id("review:1")
    reply = good()
    reply.reviews.items[2] = review(3)
    refresh()
    assert.equal(2, #host.data.reviews.items)
    assert.equal("review:3", host.data.reviews.items[2].id)
    assert.equal("review:1", tree:current().id)
  end)

  local function load_more(tree, answer)
    reply = answer
    assert.is_true(tree:select_id("reviews:more"))
    tree:handle("open")
    settle()
  end

  it("reads a further page once for each press, also after a failure, and never on Ctrl+R", function()
    reply.reviews.next_cursor = "2"
    local first = copy(reply)
    local tree = host:overview(function() end)
    host:activity(tree)
    settle()
    local asked = #jobs
    reply = { error = "Request timed out" }
    assert.is_true(tree:select_id("reviews:more"))
    tree:handle("open")
    tree:handle("open")
    settle()
    assert.equal(asked + 1, #jobs)
    assert.equal("Request timed out", host.data.reviews.page_error)
    load_more(tree, { items = { review(2) } })
    assert.equal(asked + 2, #jobs)
    assert.equal(2, #host.data.reviews.items)
    reply = first
    refresh()
    assert.equal(asked + 3, #jobs)
  end)

  it("reads a further page although another request was refused", function()
    reply.reviews.next_cursor = "2"
    local tree = host:overview(function() end)
    host:activity(tree)
    settle()
    load_more(tree, { error = "Rate limited. Try again later" })
    load_more(tree, { items = { review(2) } })
    assert.equal(2, #host.data.reviews.items)
  end)

  it("drops the read of a further page when its tab is left", function()
    reply.reviews.next_cursor = "2"
    local tree = host:overview(function() end)
    host:activity(tree)
    settle()
    reply = { items = { review(2) } }
    tree:select_id("reviews:more")
    tree:handle("open")
    host:cancel()
    settle()
    assert.is_nil(page.observers)
    assert.equal(1, #host.data.reviews.items)
  end)

  it("reads the log of a job on each opening, and keeps no text after it", function()
    local steps = { { number = 1, title = "Checkout", state = "success" },
      { number = 2, title = "Test", state = "failed" } }
    reply = { items = { { kind = "job", id = "job:22", number = 22, title = "Build", state = "failed",
      steps = steps } } }
    local pane = open_pane(run(1))
    local function open_log(id)
      assert.is_true(pane.focus:select_id(id))
      pane:handle("open")
      return assert(pane.pages[1])
    end
    local function text(log)
      local rows = log:frame(80, 12)
      return (table.concat(rows, "\n"):gsub("\27%[[%d;]*m", ""))
    end
    pane.focus:select_id("job:22")
    pane.focus:handle("right")
    local log = open_log("job:22/1")
    assert.truthy(text(log):find("Loading", 1, true))
    reply = { error = "Log unavailable" }
    settle(log)
    assert.truthy(text(log):find("Log unavailable", 1, true))
    reply = { text = "first try", truncated = true }
    refresh(log)
    assert.truthy(text(log):find("first try", 1, true))
    assert.truthy(text(log):find("Earlier output omitted", 1, true))
    -- A dialog over it, also a long one, is no reason to read again.
    local read = #jobs
    log.focus:handle("select_all")
    log:push(ui.app{ body = ui.label{ text = "Dialog" } })
    clock = clock + 120
    settle(log)
    log:pop()
    settle(log)
    assert.equal(read, #jobs)
    assert.truthy(log.focus:selection())
    reply = { error = "Request timed out" }
    refresh(log)
    assert.truthy(text(log):find("first try", 1, true))
    assert.truthy(text(log):find("Not up to date · Request timed out", 1, true))
    pane:handle("quit")
    settle(pane)
    -- Another step has a log of its own, and the same one is read again.
    for _, id in ipairs({ "job:22/2", "job:22/1", "job:22/log" }) do
      local asked = #jobs
      log = open_log(id)
      assert.is_nil(text(log):find("first try", 1, true))
      reply = { text = "log of " .. id }
      settle(log)
      assert.equal(asked + 1, #jobs)
      assert.truthy(text(log):find("log of " .. id, 1, true))
      pane:handle("quit")
      settle(pane)
    end
  end)

  it("starts again from an unchanged first page too", function()
    reply.reviews.next_cursor = "2"
    local first = copy(reply)
    local tree = host:overview(function() end)
    host:activity(tree)
    settle()
    load_more(tree, { items = { review(2) } })
    assert.equal(2, #host.data.reviews.items)
    reply = first
    refresh()
    assert.equal(1, #host.data.reviews.items)
    assert.is_true(tree:select_id("reviews:more"))
    load_more(tree, { error = "Request timed out" })
    assert.equal("Request timed out", host.data.reviews.page_error)
    reply = first
    refresh()
    assert.is_nil(host.data.reviews.page_error)
  end)

  it("starts the files of a review again on refresh", function()
    local function files(...)
      local rows = {}
      for i, path in ipairs({ ... }) do
        rows[i] = { path = path, previous = "", status = "modified", added = 1, removed = 0, index = i, blob = "b" }
      end
      return rows
    end
    local first = { files_total = 2, files = { items = files("one.lua"), next_cursor = "2" } }
    reply = first
    local pane = open_pane(review(1))
    pane:frame(80, 30)
    assert.is_nil(pane.focus:plain_text():find("two.lua", 1, true))
    reply = { items = files("two.lua") }
    for _ = 1, 8 do pane:handle("down") end -- "Load more" is the last row
    pane:handle("open")
    settle(pane)
    pane:frame(80, 30)
    assert.is_truthy(pane.focus:plain_text():find("two.lua", 1, true))
    reply = first
    refresh(pane)
    pane:frame(80, 30)
    assert.is_nil(pane.focus:plain_text():find("two.lua", 1, true))
  end)

  it("stops asking by itself when a further page reports the rate limit", function()
    reply.reviews.next_cursor = "2"
    local tree = host:overview(function() end)
    host:activity(tree)
    settle()
    load_more(tree, { error = "Rate limited. Try again later" })
    local asked = #jobs
    reply = good()
    come_back()
    assert.equal(asked, #jobs)
    refresh()
    assert.equal(asked + 1, #jobs)
  end)

  it("never shares an answer between two hosts of one path", function()
    host:activity(listed)
    settle()
    page:unobserve("files.activity")
    host = new_host("box")
    host:activity(listed)
    assert.is_nil(host.data)
    settle()
    assert.equal(2, #jobs)
  end)
end)
