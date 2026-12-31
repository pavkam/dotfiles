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
      ;(owner or page):poll_work(clock)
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
  local function refresh()
    host:retry()
    ui.refetch(page)
    settle()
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
    page = ui.app{ host = rex, body = ui.label{ text = "" } }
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
    assert.same(before, shared())
  end)

  local function open_pane(item)
    local make = ui.app
    ui.app = function(options)
      local made = make(options)
      function made:run() return self end
      return made
    end
    local pane = host:detail(item, function() end)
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
