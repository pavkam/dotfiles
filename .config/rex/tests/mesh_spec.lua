-- The Mesh pane: what it says about a reply of the daemon, and the viewer around it.
-- Run with: busted (from .config/rex)
local json = require("tests.support.json")
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local model = assert(loadfile(root .. "/plugins/mesh/model.lua"))(ui)

local uuid = "-01a2b740-1111-4222-8333-0123456789ab"
local lead, reviewer, builder = "agent-lead" .. uuid .. "@studio", "agent-reviewer" .. uuid .. "@studio", "agent-builder" .. uuid .. "@laptop"
local now = os.time()

local function agent(address, extra)
  local row = { address = address, role = "dev", description = "Search", workspace = "", channels = { "search" }, from = "rex:block:1" }
  for key, value in pairs(extra or {}) do row[key] = value end
  return row
end

local function post(id, channel, states, extra)
  local to = {}
  for address, status in pairs(states) do to[#to + 1] = { address = address, status = status } end
  local row = { id = id, from = lead, channel = channel, to = to, sent = now, message = "one\ntwo", text = id }
  for key, value in pairs(extra or {}) do row[key] = value end
  return row
end

local function fixture()
  local hourly = {}
  for i = 1, 24 do hourly[i] = i % 3 end
  return { running = true, build = "x", host = "studio", now = now, error = "", messages = 2, hourly = hourly,
    nodes = {
      { host = "studio", path = { "studio" }, error = "", messages = 2,
        agents = { agent(lead, { unread = 0, watching = true }), agent(reviewer, { unread = 2, watching = false }) } },
      { host = "laptop", path = { "studio", "laptop" }, error = "", messages = 1, agents = { agent(builder) } },
      { host = "mini", path = { "studio", "laptop", "mini" }, error = "", messages = 0, agents = {} },
      { host = "attic", path = {}, error = "Mesh does not answer on attic. Run mesh start there.", messages = 0, agents = {} },
    },
    channels = {
      { id = "general", description = "Everyone", agents = { lead, reviewer, builder }, posts = 0 },
      { id = "search", description = "Use this channel to plan the search", agents = { lead, reviewer, builder }, posts = 1, last = now },
    },
    posts = { post("p1", nil, { [builder] = "acknowledged" }), post("p2", "search", { [reviewer] = "received", [builder] = "acknowledged" }) },
  }
end

local function plain(lines)
  for i, line in ipairs(lines) do lines[i] = line:gsub("\27%[[%d;]*m", "") end
  return table.concat(lines, "\n")
end

local function icon_kind(icon)
  for _, kind in ipairs({ "role_lead", "role_review", "role_test", "role_design", "role_build", "agent" }) do
    if icon:sub(1, #ui.glyph(kind)) == ui.glyph(kind) then return kind end
  end
end

local function document(data, kind, id, text, width)
  local reader = ui.rich_text{ word_wrap = true }
  reader:set_content(ui.detail_document(assert(model.document(data, kind, id, text))))
  return plain((reader:draw(width or 90, 40, true)))
end

describe("Mesh model", function()
  it("drops the pane's UUID, and the computer when it is this one", function()
    assert.equal("agent-lead", model.short(lead, "studio"))
    assert.equal("agent-lead@studio", model.short(lead, "laptop"))
    assert.equal("agent-1234@studio", model.short("agent-1234@studio", "laptop"))
  end)

  it("says how a computer is reached", function()
    local said = {}
    for i, node in ipairs(fixture().nodes) do said[i] = model.link(node, "studio") end
    assert.same({ "This computer", "Linked", "Through laptop", "Not linked" }, said)
  end)

  it("sums a post up by its worst delivery", function()
    local function label(states) return (select(3, model.state(post("p", "search", states)))) end
    assert.equal("Acknowledged", label({ a = "acknowledged", b = "acknowledged" }))
    assert.equal("1 of 2 acknowledged", label({ a = "acknowledged", b = "received" }))
    assert.equal("Waiting for 1 of 2", label({ a = "acknowledged", b = "pending" }))
    assert.equal("Failed for 1 of 3", label({ a = "failed", b = "pending", c = "read" }))
    assert.equal("Failed", label({ a = "failed" }))
  end)

  it("tells how long ago, and when that changes", function()
    model.due = nil
    assert.equal("5m ago", model.time(now - 330.5))
    assert.is_true(model.due > now and model.due <= now + 60)
    assert.equal(os.date("%Y-%m-%d", now - 90000), model.time(now - 90000))
    assert.equal("—", model.time(nil))
  end)

  it("marks a computer that has a problem, also when it is linked", function()
    local data = fixture()
    data.error, data.nodes[2].error = "Rex has no host gone.", "Lost the link to laptop."
    local function row(i, width)
      local line = model.row({ kind = "node", node = data.nodes[i], label = "x" }, data, width or 90)
      local said = ""
      for _, span in ipairs(line.detail) do said = said .. span[1] end
      return { said, line.icon_style }
    end
    assert.same({ "This computer · Problem · 2 agents", "warning" }, row(1))
    assert.same({ "Linked · Problem · 1 agent", "warning" }, row(2))
    assert.same({ "Linked · Problem", "warning" }, row(2, 46))
    assert.same({ "Through laptop · 0 agents", "success" }, row(3))
    assert.same({ "Not linked", "danger" }, row(4))
    assert.truthy(document(data, "node", "studio"):find("Rex has no host gone.", 1, true))
  end)

  it("fits a message into its rows at every width", function()
    for _, row in ipairs(fixture().posts) do
      for width = 30, 120 do
        for _, line in ipairs(model.post_rows(row, "laptop", width)) do assert.is_true(ui.measure(line) <= width) end
      end
    end
  end)

  it("folds only computers with agents", function()
    local roots = model.nodes(fixture())
    assert.equal(2, #roots[1].children)
    assert.is_nil(roots[4].children)
  end)

  it("lists the agents of each channel, and the channel of everyone last", function()
    local roots = model.channels(fixture())
    assert.same({ "search", "general" }, { roots[1].id, roots[2].id })
    assert.equal(3, #roots[1].children)
    assert.equal(builder, roots[1].children[3].target)
    local builds = roots[1].children[3]
    assert.same({ "agent-builder", "laptop" }, { builds.label, builds.host })
    local icons = {}
    for i, role in ipairs({ "lead", "Test lead", "UX reviewer", "QA", "ux", "developer", "linux admin", "" }) do
      builds.agent.role = role
      local row = model.row(builds, fixture(), 90)
      assert.equal("laptop", row.after[2][1])
      icons[i] = icon_kind(row.icon)
    end
    assert.same({ "role_lead", "role_lead", "role_review", "role_test", "role_design", "role_build", "agent", "agent" }, icons)
    assert.are_not.equal(roots[1].children[1].id, roots[2].children[1].id)
  end)

  it("describes a computer, an agent, a channel and a message", function()
    local data = fixture()
    local text = document(data, "node", "attic")
    assert.truthy(text:find("Mesh does not answer on attic", 1, true))
    assert.truthy(text:find("No agents", 1, true))
    assert.truthy(document(data, "node", "mini"):find("studio → laptop → mini", 1, true))
    text = document(data, "agent", reviewer)
    for _, words in ipairs({ "2 unread", "block:1", "When Mesh types a line", "general, search", "agent-lead → #search" }) do
      assert.truthy(text:find(words, 1, true), words)
    end
    assert.is_nil(document(data, "agent", builder):find("unread", 1, true))
    assert.truthy(document(data, "agent", builder):find("Known only on laptop", 1, true))
    data.posts = {}
    assert.truthy(document(data, "agent", builder):find("None in the last day", 1, true))
    data.nodes[2].earlier = true
    text = document(data, "agent", builder)
    assert.truthy(text:find("Update mesh on laptop to see them", 1, true))
    assert.is_nil(text:find("None in the last day", 1, true))
    data = fixture()
    assert.truthy(document(data, "channel", "search"):find("Use this channel to plan the search", 1, true))
    text = document(data, "post", "p2", "one\ntwo\nthree")
    for _, words in ipairs({ "\ntwo", "\nthree", "Recipients", "1 of 2 acknowledged", "agent-builder@laptop" }) do
      assert.truthy(text:find(words, 1, true), words)
    end
    text = document(data, "post", "p1")
    for _, words in ipairs({ "Sender", "Recipient ", "agent-builder@laptop", "State", "Acknowledged" }) do
      assert.truthy(text:find(words, 1, true), words)
    end
    -- One recipient needs no list, and shows when it acknowledged once that is known.
    assert.is_nil(text:find("Recipient ─", 1, true) or text:find("Latency", 1, true))
    data.posts[1].to[1].acked = now + 72.4
    text = document(data, "post", "p1")
    assert.truthy(text:find("Latency%s+1 min 12 s"))
    assert.truthy(text:find("Acknowledged%s+%d%d%d%d%-"))
    assert.is_nil(text:find("State", 1, true))
    data.posts[1].channel = "search"
    assert.truthy(document(data, "post", "p1"):find("#search · agent-builder@laptop", 1, true))
    data.posts[1].channel = nil
    data.posts[1].to = { { address = builder, status = "failed", error = "Agent left." } }
    assert.truthy(document(data, "post", "p1"):find("Failed · Agent left.", 1, true))
    for _, to in ipairs(data.posts[2].to) do if to.status == "acknowledged" then to.acked = now + 6 end end
    text = document(data, "post", "p2")
    assert.truthy(text:find("#search · 2 agents", 1, true) and text:find("Acknowledged after 6 s", 1, true))
    assert.same({ "under 1 s", "under 1 s", "59 s", "1 h 1 min" }, { model.span(-3), model.span(0.2), model.span(59), model.span(3661) })
    data.posts[1].to = { { address = ("agent-with-quite-a-long-name"):rep(2) .. "@laptop", status = "acknowledged" },
      { address = lead, status = "failed", error = "Agent left before it arrived." } }
    text = document(data, "post", "p1", nil, 60)
    assert.truthy(text:find("Acknowledged", 1, true) and text:find("Agent left before it arrived.", 1, true))
    data.nodes[2].earlier = true
    assert.truthy(document(data, "node", "laptop"):find("Update mesh there", 1, true))
    assert.is_nil(model.document(data, "agent", "gone@studio"))
  end)

  it("tells what is wrong with a reply", function()
    local function reply(stdout, stderr) return model.reply({ stdout = stdout, stderr = stderr }, nil, json.decode) end
    assert.equal("studio", reply(json.encode(fixture())).host)
    assert.same({ nil, "Not today" }, { reply('{"error":"Not today"}') })
    local _, why, restart = reply('{"error":"Unknown command. The daemon runs other code than this command."}')
    assert.same({ model.outdated, true }, { why, restart })
    assert.truthy(select(2, reply('{"error":"argument command: invalid choice"}')):find("older mesh", 1, true))
    assert.equal("python3: not found", (select(2, reply("", "python3: not found\nmore"))))
    assert.equal("Mesh did not answer", (select(2, reply("", ""))))
    assert.equal("timed out", (select(2, model.reply(nil, "timed out", json.decode))))
  end)
end)

describe("Mesh pane", function()
  local saved
  before_each(function() saved = { rex = _G.rex, ui = _G.ui } end)
  after_each(function() _G.rex, _G.ui = saved.rex, saved.ui end)

  -- The viewer with a host that answers from `state`.
  local function launch(state, args)
    local app
    local host = { args = args or {}, session_id = "s", block_id = "viewer", json = json, block = { call = function() end },
      session = { new_split = function(spec) state.split = spec return { block_ids = { "child" } } end, list_blocks = function() return { blocks = {} } end },
      call = function() return {} end }
    host.exec = setmetatable({ start = function(argv)
      state.ran = argv
      return { running = function() return false end, kill = function() end,
        wait = function() return { ok = true, stdout = state.reply, stderr = "" } end }
    end }, { __call = function(_, argv)
      state.ran = argv
      return { ok = true, stdout = state.text or state.reply, stderr = "" }
    end })
    local facade = setmetatable({}, { __index = ui })
    function facade.plugin_dir() return root .. "/plugins/mesh/" end
    function facade.app(opts)
      opts.host = host
      app = ui.app(opts)
      function app:run(status) self.status = status end
      return app
    end
    _G.rex, _G.ui = host, facade
    assert(loadfile(root .. "/plugins/mesh/viewer.lua"))()
    local function screen(w, h)
      app:on_refresh("auto")
      app:poll_read()
      return plain((app:frame(w or 90, h or 30)))
    end
    return app, screen
  end

  it("shows computers, channels and traffic on three tabs", function()
    local app, screen = launch({ reply = json.encode(fixture()) })
    local text = screen()
    for _, words in ipairs({ "studio", "agent-reviewer", "2 unread", "Through laptop", "Not linked" }) do
      assert.truthy(text:find(words, 1, true), words)
    end
    app:handle("tab")
    text = screen()
    assert.truthy(text:find("#search", 1, true) and text:find("agent-builder@laptop", 1, true))
    app:handle("down")
    assert.equal(lead, app:selection_value())
    app:handle("up") app:handle("open")
    assert.is_nil(screen():match("agent%-lead.*#general"))
    app:handle("tab")
    text = screen()
    assert.truthy(text:find("Last 24 hours", 1, true))
    assert.truthy(text:find("agent-lead → agent-builder@laptop", 1, true))
    assert.is_nil(screen(90, 14):find("Last 24 hours", 1, true))
    for _, width in ipairs({ 12, 24, 46, 180 }) do screen(width, 16) end
  end)

  it("keeps the selection when new messages arrive", function()
    local data = fixture()
    local state = { reply = json.encode(data) }
    local app, screen = launch(state)
    screen()
    app:handle("tab") app:handle("tab")
    app:handle("down")
    assert.equal("p2", app.focus:current().id)
    table.insert(data.posts, 1, post("p0", nil, { [reviewer] = "received" }))
    state.reply = json.encode(data)
    screen()
    assert.equal("p2", app.focus:current().id)
  end)

  it("offers to start a stopped mesh and to restart an old one", function()
    local state = { reply = '{"running":false}' }
    local app, screen = launch(state)
    local text = screen()
    assert.truthy(text:find("Mesh is not running", 1, true) and text:find("F5 Start mesh", 1, true))
    app:handle("restart_mesh")
    assert.equal("sh", state.ran[1])
    assert.truthy(state.ran[3]:find('stop; "$@" start', 1, true))
    app:notify(nil)
    local data = fixture()
    data.warning = "The daemon runs other code"
    data.posts[1].message = nil
    state.reply = json.encode(data)
    screen(90, 34)
    assert.truthy(screen():find("Press F5 to restart it", 1, true))
  end)

  it("says nothing about the mesh before it knows", function()
    local app = launch({ reply = json.encode(fixture()) })
    for _ = 1, 3 do
      local text = plain((app:frame(90, 30)))
      assert.truthy(text:find("Loading…", 1, true))
      assert.is_nil(text:find("No ", 1, true))
      app:handle("tab")
    end
  end)

  it("shows a long problem in full on a phone", function()
    local app, screen = launch({ reply = json.encode({ error = "Mesh needs a private directory owned by you with mode 700 at /home/someone/.local/state/mesh." }) })
    local text = screen(46, 24):gsub("%s+", " ")
    assert.truthy(text:find("owned by you with mode 700 at", 1, true))
    app:handle("tab")
    assert.truthy(screen(46, 24):find("Cannot read the mesh", 1, true))
  end)

  it("copies the whole message, or says why it cannot", function()
    local data = fixture()
    data.posts[1].cut = true
    local state = { reply = json.encode(data), text = json.encode({ message = "one\ntwo\nthree" }) }
    local app, screen = launch(state)
    screen()
    app:handle("tab") app:handle("tab")
    assert.equal("one\ntwo\nthree", app:selection_value())
    state.text = json.encode({ error = "No route to laptop." })
    assert.same({ nil, "No route to laptop." }, { app:selection_value() })
  end)

  it("shows the last four messages of all computers below a tab that leaves room for them, or none", function()
    local data = fixture()
    data.nodes[2].earlier = true
    for i = 1, 30 do data.posts[i] = post("p" .. i, nil, { [builder] = "read" }, { message = "text " .. i .. (" word"):rep(60) }) end
    local app, screen = launch({ reply = json.encode(data) })
    for tab = 1, 3 do
      local fits
      for h = 8, 50 do
        local text = screen(90, h)
        local box = text:match("╭─ Latest messages.*╯")
        assert.is_true(not fits or box ~= nil)
        if box and not fits then
          fits = h
          -- Nothing above is cut to make room.
          if tab == 1 then assert.truthy(text:find("attic", 1, true)) end
          if tab == 2 then assert.truthy(text:find("#general", 1, true)) end
          if tab == 3 then assert.truthy(text:find("text 10 ", 1, true)) end
        end
        if box then
          assert.truthy(box:find("1 computer missing", 1, true))
          assert.equal(9, select(2, box:gsub("\n", "")))
          for i = 1, 5 do assert.equal(i < 5, box:find("text " .. i .. " ", 1, true) ~= nil) end
        end
      end
      assert.is_true(fits ~= nil and fits > 16)
      app:handle("tab")
    end
    data.posts = { data.posts[1] }
    app, screen = launch({ reply = json.encode(data) })
    assert.equal(3, select(2, screen(90, 40):match("╭─ Latest messages.*╯"):gsub("\n", "")))
    data.posts = {}
    app, screen = launch({ reply = json.encode(data) })
    assert.is_nil(screen(90, 40):find("Latest messages", 1, true))
  end)

  it("opens the latest messages with the mouse and the keyboard", function()
    local data = fixture()
    for _, sent in ipairs(data.posts) do sent.cut = true end
    local state = { reply = json.encode(data), text = json.encode({ message = "all of it" }) }
    local app, screen = launch(state)
    local function opened()
      local said = state.split and json.encode(state.split) or ""
      state.split = nil
      return said:match("detail_id[^%w]*(p%d)")
    end
    local row, n = nil, 0
    for line in (screen(90, 40) .. "\n"):gmatch("(.-)\n") do
      n = n + 1
      if line:find("agent-lead → #search", 1, true) then row = n end
    end
    for _ = 1, 2 do app:handle("click", row, 10) app:handle("release", row, 10) end
    assert.equal("p2", opened())
    assert.equal("all of it", app:selection_value())
    app:handle("up") app:handle("up")
    assert.not_equal("all of it", app:selection_value())
    for _ = 1, 12 do app:handle("down") end
    app:handle("up") app:handle("open")
    assert.equal("p1", opened())
    -- A pane that gets too short gives the keyboard back to the tab.
    screen(90, 12)
    app:handle("open")
    assert.is_nil(opened())
    -- In Traffic the list above opens as before.
    app:handle("tab") app:handle("tab") screen(90, 40)
    app:handle("open")
    assert.equal("p1", opened())
  end)

  it("says that it lists only the latest messages", function()
    local data = fixture()
    data.messages = 900
    local app, screen = launch({ reply = json.encode(data) })
    screen()
    app:handle("tab") app:handle("tab")
    assert.truthy(screen():find("900 messages · Latest 2 listed", 1, true))
    assert.is_nil(screen(46, 24):find("Last 24 hours", 1, true))
    app:handle("text", "zzz")
    assert.truthy(screen():find("No matches in the latest 2 messages", 1, true))
  end)

  it("asks before it restarts a mesh that is fine", function()
    local state = { reply = json.encode(fixture()) }
    local app, screen = launch(state)
    screen()
    state.ran = nil
    app:handle("restart_mesh")
    assert.is_nil(state.ran)
    assert.truthy(plain((app:frame(90, 30))):find("Restart mesh?", 1, true))
  end)

  it("opens an item in its own pane", function()
    local state = { reply = json.encode(fixture()) }
    local app, screen = launch(state)
    screen()
    app:handle("details")
    assert.is_table(state.split)
    state.split = nil
    app:handle("down") app:handle("open")
    assert.is_table(state.split)
  end)
end)
