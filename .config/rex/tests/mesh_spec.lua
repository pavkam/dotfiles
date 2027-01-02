-- The Mesh pane: what it says about a reply of the daemon, and the viewer around it.
-- Run with: busted (from .config/rex)
local json = require("tests.support.json")
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
ui.clipboard_writer = function() return { "pbcopy" } end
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

local function offering(data)
  data.nodes[1].machine = { os = "linux", cpu_free_pct = 50, spawn = true, interfaces = {
    { name = "downloads", description = "Download files onto this computer", methods = 2 },
    { name = "build", description = "", methods = 1 },
  } }
  return data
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
    local data = fixture()
    data.host = "laptop"
    for _, row in ipairs(data.posts) do
      for width = 30, 120 do
        for _, line in ipairs(model.post_rows(row, data, width)) do assert.is_true(ui.measure(line) <= width) end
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
    -- The harness is unknown here, so the row starts with the bare name. The role is in words.
    local row = model.leaf(builds, fixture(), 90, 94)[1]
    assert.equal("agent-builder", row[1][1])
    assert.equal("laptop", row[3][1])
    assert.equal("dev", row[#row][1])
    local icons = {}
    for i, role in ipairs({ "lead", "Test lead", "UX reviewer", "QA", "ux", "developer", "linux admin", "" }) do
      local data = fixture()
      data.nodes[2].agents[1].role = role
      icons[i] = icon_kind(model.document(data, "agent", builder).fields[2].icon)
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
    assert.is_nil(model.document(data, "agent", "gone@studio"))
  end)

  local function said(rows)
    local lines = {}
    for i, row in ipairs(rows) do
      -- Drawn, so a span with a width counts as the column that it is.
      lines[i] = plain(ui.label{ spans = row }:draw(ui.measure(row), 1))
    end
    return lines
  end

  local function style_of(rows, words)
    for _, row in ipairs(rows) do
      for _, span in ipairs(row) do if type(span) == "table" and span[1]:find(words, 1, true) then return span[2] end end
    end
  end

  local gib = 1024 ^ 3
  local function machine(extra)
    local row = { os = "linux", arch = "x86_64", cores = 16, cpu_free_pct = 62.4, mem_free_bytes = 9.13 * gib,
      disk_free_bytes = 120.3 * gib, load_1m = 3.2, updated = os.time() - 20, details = "Always on.", spawn = true,
      deny_projects = {}, allow_projects = {}, harnesses = { "claude", "codex" } }
    for key, value in pairs(extra or {}) do row[key] = value end
    return row
  end

  it("puts the purpose of an agent beside its name, or below it on a narrow pane", function()
    local data = fixture()
    data.nodes[1].agents[2].description = "Reviews the index before\nit ships"
    for _, roots in ipairs({ model.nodes(data), model.channels(data) }) do
      for _, root in ipairs(roots) do
        for _, item in ipairs(root.children or {}) do
          for width = 24, 160 do
            local rows = model.leaf(item, data, width - 5, width)
            assert.equal(width >= model.wide and 1 or 2, #rows)
            for _, row in ipairs(rows) do assert.is_true(ui.measure(row) <= width - 5, "width " .. width) end
            assert.truthy(said(rows)[#rows]:find(item.agent.description:sub(1, 6), 1, true), "width " .. width)
          end
        end
      end
    end
    local item = model.nodes(data)[1].children[2]
    assert.truthy(said(model.leaf(item, data, 41, 46))[2]:find("Reviews the index before it ships", 1, true))
    -- The purposes of a wide pane start in one column.
    local function column(n) return (said(model.leaf(model.nodes(data)[1].children[n], data, 115, 120))[1]:find(n == 1 and "Search" or "Reviews")) end
    assert.equal(column(1), column(2))
    for _, empty in ipairs({ "", "  \n" }) do
      item.agent.description = empty
      for _, pane in ipairs({ 46, 120 }) do
        local rows = model.leaf(item, data, pane - 5, pane)
        assert.equal("warning", style_of(rows, "No purpose given"))
      end
    end
    item.agent.description = nil
    assert.truthy(document(data, "agent", reviewer):find("Purpose%s+No purpose given"))
    assert.truthy(document(data, "node", "studio"):find("No purpose given · dev", 1, true))
    assert.truthy(document(data, "channel", "search", nil, 46):find("Search · dev · laptop", 1, true))
  end)

  it("shows what a computer has free and what it starts", function()
    local data = fixture()
    data.nodes[1].machine = machine()
    data.nodes[2].machine = machine{ os = "macos", arch = "arm64", cores = 10, cpu_free_pct = 4, mem_free_bytes = 0.4 * gib,
      disk_free_bytes = 6 * gib, updated = os.time() - 7300, deny_projects = { "job", "inbox" }, harnesses = { "claude" } }
    local roots = model.nodes(data)
    local item = roots[1].children[1]
    assert.same({ "machine", "studio" }, { item.kind, item.target })
    assert.equal(3, #roots[1].children)
    local narrow = said(model.leaf(item, data, 41, 46))
    assert.equal(2, #narrow)
    assert.truthy(narrow[1]:find("62% CPU · 9.1G RAM · 120.3G disk free", 1, true))
    assert.is_true(ui.width(narrow[1]) <= 41)
    assert.truthy(narrow[2]:find("Starts Claude, Codex · Always on.", 1, true))
    assert.equal(1, #model.leaf(item, data, 115, 120))
    local rows = model.leaf(roots[2].children[1], data, 41, 46)
    for _, low in ipairs({ "4% CPU", "409.6M RAM", "6G disk", "Not job, inbox", "Measured 2h ago" }) do
      assert.equal("warning", style_of(rows, low), low)
    end
    assert.equal("macOS · Linked · 1 agent", said({ model.row(roots[2], data, 60).detail })[1])
    assert.equal("Linked · 1 agent", said({ model.row(roots[2], data, 30).detail })[1]:gsub("^macOS · ", ""))
    local text = document(data, "node", "studio")
    for _, words in ipairs({ "Linux · x86_64 · 16 cores", "62% free", "9.1 GiB free", "120.3 GiB free", "3.20 in the last minute",
      "Claude, Codex" }) do
      assert.truthy(text:find(words, 1, true), words)
    end
    assert.truthy(text:find("Projects%s+All") and text:find("Note%s+Always on%."))
    data.nodes[1].machine.spawn, data.nodes[1].machine.details = false, "No new work"
    assert.truthy(said(model.leaf(item, data, 41, 46))[2]:find("Starts no agents · No new work", 1, true))
    assert.truthy(document(data, "node", "laptop"):find("All but job, inbox", 1, true))
    data.nodes[2].machine.allow_projects = { "search" }
    assert.truthy(document(data, "node", "laptop"):find("Only search · Not job, inbox", 1, true))
  end)

  it("copes with a computer that reports little or nothing", function()
    local data = fixture()
    for _, root in ipairs(model.nodes(data)) do
      for _, item in ipairs(root.children or {}) do assert.equal("agent", item.kind) end
    end
    local text = document(data, "node", "laptop")
    assert.truthy(text:find("Not reported", 1, true))
    assert.is_nil(text:find("Policy", 1, true) or text:find("Starts agents", 1, true))
    data.nodes[2].machine = {}
    local item = model.nodes(data)[2].children[1]
    assert.truthy(said(model.leaf(item, data, 41, 46))[1]:find("Free capacity not reported", 1, true))
    assert.truthy(document(data, "node", "laptop"):find("Not reported", 1, true))
    data.nodes[2].machine = { os = "Plan 9", cpu_free_pct = "?", mem_free_bytes = 2 * gib, spawn = false, harnesses = { "codex" },
      error = "Cannot read the disk" }
    item = model.nodes(data)[2].children[1]
    local rows = said(model.leaf(item, data, 41, 46))
    assert.truthy(rows[1]:find("2G RAM free", 1, true))
    assert.truthy(rows[2]:find("Starts no agents", 1, true))
    assert.truthy(rows[3]:find("Cannot read the disk", 1, true))
    text = document(data, "node", "laptop")
    for _, words in ipairs({ "Plan 9", "Starts agents  No", "Codex", "Cannot read the disk" }) do assert.truthy(text:find(words, 1, true), words) end
    assert.is_nil(text:find("CPU", 1, true))
  end)

  it("lists the interfaces of a computer below it, between its capacity and its agents", function()
    local data = offering(fixture())
    local roots = model.nodes(data)
    local kinds = {}
    for i, child in ipairs(roots[1].children) do kinds[i] = child.kind end
    assert.same({ "machine", "interface", "interface", "agent", "agent" }, kinds)
    local item = roots[1].children[2]
    assert.same({ "studio/interface/downloads", "studio downloads", "downloads", "studio" },
      { item.id, item.target, item.label, item.node.host })
    assert.same({ name = "downloads", description = "Download files onto this computer", methods = 2 }, item.interface)
    assert.equal(2, #roots[1].children[1].node.machine.interfaces)
    -- A computer without the field, or with nothing in it, shows nothing extra.
    assert.equal(1, #roots[2].children)
    local plain_machine = fixture()
    plain_machine.nodes[1].machine = machine()
    assert.equal(3, #model.nodes(plain_machine)[1].children)
    plain_machine.nodes[1].machine.interfaces = {}
    assert.equal(3, #model.nodes(plain_machine)[1].children)
  end)

  it("ignores interface entries it cannot read, and keeps an entry without a method count", function()
    local data = fixture()
    data.nodes[1].machine = machine{ interfaces = { "x", { description = "no name" }, { name = "" }, { name = "a\nb", description = 5 },
      { name = "ok", description = "Fine\non two lines" } } }
    local list = model.interfaces(data.nodes[1])
    assert.same({ { name = "a b", description = "" }, { name = "ok", description = "Fine on two lines" } }, list)
    data.nodes[1].machine.interfaces = "broken"
    assert.same({}, model.interfaces(data.nodes[1]))
    assert.same({}, model.interfaces(data.nodes[2]))
  end)

  it("counts the interfaces on the row of a computer while there is room", function()
    local data = offering(fixture())
    local function detail(width)
      return said({ model.row(model.nodes(data)[1], data, width).detail })[1]
    end
    assert.truthy(detail(90):find("This computer · 2 agents · 2 interfaces", 1, true))
    data.nodes[1].machine.interfaces = { data.nodes[1].machine.interfaces[1] }
    assert.truthy(detail(90):find("2 agents · 1 interface", 1, true))
    assert.is_nil(detail(90):find("interfaces", 1, true))
    assert.is_nil(detail(30):find("interface", 1, true))
    assert.is_nil(said({ model.row(model.nodes(fixture())[1], data, 90).detail })[1]:find("interface", 1, true))
    -- The branch never outgrows its row, and a small pane keeps one line per computer.
    data.nodes[1].machine.interfaces = offering(fixture()).nodes[1].machine.interfaces
    for width = 12, 160 do
      for _, root in ipairs(model.nodes(data)) do
        assert.is_true(ui.measure(model.branch(root, data, width, false)) <= width, "width " .. width)
      end
    end
  end)

  it("draws an interface in one row at every width", function()
    local data = offering(fixture())
    local item = model.nodes(data)[1].children[2]
    for width = 8, 160 do
      for _, selected in ipairs({ false, true }) do
        local rows = model.leaf(item, data, width, width + 5, selected)
        assert.equal(1, #rows)
        assert.is_true(ui.measure(rows[1]) <= width, "width " .. width)
      end
    end
    local wide = said(model.leaf(item, data, 80, 85))[1]
    assert.truthy(wide:find("downloads", 1, true) and wide:find("Download files onto this computer", 1, true))
    assert.truthy(wide:find("2 methods", 1, true))
    local narrow = said(model.leaf(item, data, 24, 29))[1]
    assert.truthy(narrow:find("downloads", 1, true) and narrow:find("2 methods", 1, true))
    assert.is_nil(narrow:find("Download files", 1, true))
    -- The name is never cut for the description.
    for width = 20, 120 do
      assert.truthy(said(model.leaf(item, data, width, width + 5))[1]:find("downloads", 1, true), "width " .. width)
    end
    assert.truthy(said(model.leaf(model.nodes(data)[1].children[3], data, 40, 45))[1]:find("1 method", 1, true))
    assert.is_nil(said(model.leaf(model.nodes(data)[1].children[3], data, 40, 45))[1]:find("1 methods", 1, true))
    data.nodes[1].machine.interfaces[1].methods = nil
    local unknown = said(model.leaf(model.nodes(data)[1].children[2], data, 80, 85))[1]
    assert.is_nil(unknown:find("method", 1, true))
    assert.equal("accent", style_of(model.leaf(item, data, 80, 85), ui.glyph("interface")))
  end)

  it("lists the interfaces of a computer in its details, and the mistakes of the local ones as warnings", function()
    local data = offering(fixture())
    local text = document(data, "node", "studio")
    assert.truthy(text:find("Interfaces", 1, true))
    assert.truthy(text:find("downloads%s+Download files onto this computer · 2 methods"))
    assert.truthy(text:find("build%s+No description · 1 method"))
    assert.is_nil(text:find("Not offered", 1, true))
    assert.is_nil(document(data, "node", "laptop"):find("Interfaces", 1, true))
    assert.is_nil(document(fixture(), "node", "studio"):find("Interfaces", 1, true))
    data.errors = { interfaces = { "mesh.interfaces build.yaml: file missing", "mesh.interfaces x: two\nlines" } }
    local found
    for _, section in ipairs(model.document(data, "node", "studio").sections) do
      if section.title == "Interfaces" then found = section end
    end
    assert.equal(2, #found.fields)
    assert.same({ { ui.padded_icon("warning"):gsub(" $", "") .. " ", "warning" }, { "mesh.interfaces build.yaml: file missing", "warning" } },
      found.paragraphs[1])
    assert.equal("mesh.interfaces x: two lines", found.paragraphs[2][2][1])
    assert.truthy(document(data, "node", "studio"):find("file missing", 1, true))
    -- They are this computer's files: no other computer shows them.
    assert.is_nil(document(data, "node", "laptop"):find("file missing", 1, true))
    -- Only errors, no interface offered.
    local only = fixture()
    only.errors = { interfaces = { "mesh.interfaces: must be a list" } }
    assert.truthy(document(only, "node", "studio"):find("must be a list", 1, true))
    only.errors = { interfaces = "text" }
    assert.is_nil(document(only, "node", "studio"):find("Interfaces", 1, true))
  end)

  it("redraws when the numbers of a computer get old", function()
    local data = fixture()
    data.nodes[1].machine = machine{ updated = os.time() - 100 }
    local item = model.nodes(data)[1].children[1]
    model.due = nil
    assert.equal(2, #model.leaf(item, data, 41, 46))
    assert.is_true(math.abs(model.due - (os.time() + 500)) <= 1)
    model.due = nil
  end)

  it("marks an agent in OpenClaw and names its endpoint", function()
    local data = fixture()
    local operator = agent("operator@studio", { from = "openclaw:operator", role = "orchestrator", unread = 1, watching = false })
    table.insert(data.nodes[1].agents, 1, operator)
    table.insert(data.channels[1].agents, "operator@studio")
    local item = model.nodes(data)[1].children[1]
    for _, pane in ipairs({ 46, 72, 120 }) do
      assert.equal("accent", style_of(model.leaf(item, data, pane - 5, pane), "OpenClaw"))
    end
    local general = model.channels(data)[2].children
    assert.equal("accent", style_of(model.leaf(general[#general], data, 41, 46), "OpenClaw"))
    local text = document(data, "agent", "operator@studio")
    assert.truthy(text:find("Endpoint%s+OpenClaw · operator"))
    assert.truthy(text:find("In its OpenClaw session", 1, true))
    assert.is_nil(text:find("Block", 1, true) or text:find("types a line", 1, true))
    assert.is_nil(document(data, "agent", lead):find("OpenClaw", 1, true))
  end)

  it("tells what is wrong with a reply", function()
    local function reply(stdout, stderr) return model.reply({ stdout = stdout, stderr = stderr }, nil, json.decode) end
    assert.equal("studio", reply(json.encode(fixture())).host)
    assert.same({ nil, "Not today" }, { reply('{"error":"Not today"}') })
    local _, why, restart = reply('{"error":"Unknown command. The daemon runs other code than this command."}')
    assert.same({ model.outdated, true }, { why, restart })
    assert.equal("python3: not found", (select(2, reply("", "python3: not found\nmore"))))
    assert.equal("Mesh did not answer", (select(2, reply("", ""))))
    assert.equal("timed out", (select(2, model.reply(nil, "timed out", json.decode))))
  end)
end)

describe("Mesh pane", function()
  local saved, clock
  before_each(function() saved, clock = { rex = _G.rex, ui = _G.ui }, math.ceil(os.clock()) end)
  after_each(function() _G.rex, _G.ui = saved.rex, saved.ui end)

  -- The viewer with a host that answers from `state`.
  local function launch(state, args)
    local app
    local host = { args = args or {}, session_id = "s", block_id = "viewer", json = json, block = { call = function() end },
      session = { new_split = function(spec) state.split = spec return { block_ids = { "child" } } end, list_blocks = function() return { blocks = {} } end },
      call = function() return {} end }
    host.exec = setmetatable({ start = function(argv, options)
      state.ran = argv
      if argv[1] == "pbcopy" then state.copied = options.stdin end
      -- What F5 runs: a start, or a shell line that stops mesh first.
      local kind = argv[1] == "sh" and "restart" or argv[#argv]
      local launches = kind == "restart" or kind == "start"
      if launches then
        state.asked = state.asked or {}
        state.asked[#state.asked + 1], state.launched, state.detached = kind, argv, options.detach
      end
      if kind == "overview" then state.reads = (state.reads or 0) + 1 end
      return { running = function() return state.held ~= nil and state.held[kind] or false end,
        kill = function() state.killed = launches or state.killed end,
        wait = function()
          if launches then return state.answer or { ok = true, stdout = '{"running":true}', stderr = "" } end
          return { ok = true, stdout = kind == "overview" and state.reply or state.text or state.reply, stderr = "" }
        end }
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
      -- The passes of the run loop. A page asks for what it shows after its frame.
      app:frame(w or 90, h or 30)
      ui.refetch(app)
      for _ = 1, 3 do clock = clock + 1 app:poll_work(clock) end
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

  local stopped = '{"running":false}'
  local function healthy() return json.encode(fixture()) end
  local function outdated()
    local data = fixture()
    data.warning = "The daemon runs other code"
    return json.encode(data)
  end
  local function pass(app, times) for _ = 1, times or 3 do clock = clock + 1 app:poll_work(clock) end end
  -- Names of agents are looked up all the time here, so look for the launch alone.
  local function starting(app)
    for _, work in ipairs(app:work()) do if work.kind == "mutation" then return true end end
    return false
  end
  local ways = {
    F5 = function(app) app:handle(app:binding("F5")) end,
    Actions = function(app)
      app:handle("palette")
      app:frame(90, 30)
      app:handle("text", "restart mesh")
      app:frame(90, 30)
      app:handle("open")
    end,
  }

  for way, press in pairs(ways) do
    it("starts a stopped mesh with " .. way .. " and never stops one for it", function()
      local state = { reply = stopped }
      local app, screen = launch(state)
      local text = screen()
      assert.truthy(text:find("Mesh is not running", 1, true) and text:find("F5 Start mesh", 1, true))
      press(app)
      assert.is_true(starting(app))
      assert.truthy(plain((app:frame(90, 30))):find("Starting mesh…", 1, true))
      state.reply = healthy()
      pass(app)
      assert.same({ "start" }, state.asked)
      assert.is_nil(table.concat(state.launched, " "):find("stop", 1, true))
      assert.is_false(starting(app))
      assert.equal("Mesh is running", app.notice.text)
      assert.truthy(plain((app:frame(90, 30))):find("agent-reviewer", 1, true))
    end)

    it("runs nothing with " .. way .. " before the first answer", function()
      local state = { reply = healthy(), held = { overview = true } }
      local app = launch(state)
      app:frame(90, 30)
      pass(app)
      assert.is_nil(plain((app:frame(90, 30))):find("F5", 1, true))
      press(app)
      pass(app)
      assert.is_nil(state.asked)
      assert.equal("Still asking whether Mesh runs", app.notice.text)
      state.held.overview = nil
      pass(app)
      assert.truthy(plain((app:frame(90, 30))):find("agent-reviewer", 1, true))
      assert.is_nil(state.asked)
    end)

    it("runs nothing with " .. way .. " while mesh does not answer", function()
      for _, before in ipairs({ false, stopped, healthy() }) do
        local state = { reply = before or json.encode({ error = "The daemon does not answer." }) }
        local app, screen = launch(state)
        screen()
        state.reply = json.encode({ error = "The daemon does not answer." })
        local text = screen()
        assert.truthy(text:find("The daemon does not answer.", 1, true))
        assert.is_nil(text:find("F5", 1, true))
        press(app)
        pass(app)
        assert.is_nil(state.asked)
        assert.truthy(app.notice.text:find("F5 leaves it alone", 1, true))
      end
    end)

    it("restarts an old mesh with " .. way, function()
      local refused = json.encode({ error = "Unknown command. The daemon runs other code than this command." })
      for _, reply in ipairs({ outdated(), refused }) do
        local state = { reply = reply }
        local app, screen = launch(state)
        assert.truthy(screen():find("F5 Restart", 1, true))
        state.held = { restart = true }
        press(app)
        pass(app)
        assert.same({ "restart" }, state.asked)
        assert.is_true(starting(app))
        state.reply, state.held = healthy(), nil
        pass(app)
        assert.is_false(starting(app))
        assert.equal("Mesh is running", app.notice.text)
        assert.is_nil(screen():find("F5", 1, true))
      end
    end)

    it("asks before it restarts a mesh that is fine with " .. way, function()
      local state = { reply = healthy() }
      local app, screen = launch(state)
      screen()
      press(app)
      pass(app)
      assert.is_nil(state.asked)
      assert.truthy(plain((app:frame(90, 30))):find("Restart mesh?", 1, true))
      app:handle("open")
      pass(app)
      assert.is_nil(state.asked, "Cancel has the focus")
      press(app)
      app:frame(90, 30)
      app:handle("tab") app:handle("open")
      pass(app)
      assert.same({ "restart" }, state.asked)
    end)
  end

  it("does not restart a mesh that another pane has restarted already", function()
    local state = { reply = outdated() }
    local app, screen = launch(state)
    screen()
    state.reply = healthy()
    app:handle("restart_mesh")
    pass(app)
    assert.is_nil(state.asked)
    assert.equal("Mesh is running", app.notice.text)
    assert.is_nil(screen():find("F5", 1, true))
  end)

  it("leaves an old mesh alone when it stops answering before the restart", function()
    local state = { reply = outdated() }
    local app, screen = launch(state)
    screen()
    state.reply = json.encode({ error = "The daemon does not answer." })
    app:handle("restart_mesh")
    pass(app)
    assert.is_nil(state.asked)
    assert.equal("Mesh was not restarted: The daemon does not answer.", app.notice.text)
    assert.equal("error", app.notice.kind)
  end)

  it("shows what runs after a restart that failed", function()
    local state = { reply = outdated() }
    local app, screen = launch(state)
    screen()
    local data = fixture()
    data.warning = "The daemon runs other code"
    data.nodes[1].agents[2].description = "Newer purpose"
    state.reply, state.answer = json.encode(data), { stdout = '{"error":"Mesh is still shutting down."}' }
    app:handle("restart_mesh")
    pass(app)
    assert.equal("Mesh did not start: Mesh is still shutting down.", app.notice.text)
    app:notify(nil)
    assert.truthy(screen():find("Newer purpose", 1, true))
  end)

  it("asks again after a failure as every query does, and at once with Refresh", function()
    local state = { reply = json.encode({ error = "The daemon does not answer." }) }
    local app = launch(state)
    app:frame(90, 30)
    pass(app)
    local reads = state.reads
    for second = 1, 60 do app:on_tick(second) end
    app:poll_work(clock)
    assert.equal(reads, state.reads, "A tick reads nothing by itself")
    clock = clock + 300
    app:poll_work(clock)
    assert.equal(reads + 1, state.reads)
    pass(app)
    state.reply = healthy()
    app:handle("refresh")
    pass(app, 1)
    assert.equal(reads + 2, state.reads)
    pass(app, 1)
    assert.truthy(plain((app:frame(90, 30))):find("agent-reviewer", 1, true))
  end)

  it("starts once, however often F5 is pressed", function()
    local state = { reply = stopped, held = { start = true } }
    local app, screen = launch(state)
    screen()
    for _ = 1, 3 do
      app:handle("restart_mesh")
      assert.truthy(screen():find("Starting mesh…", 1, true))
    end
    assert.is_true(starting(app))
    assert.same({ "start" }, state.asked)
    state.reply, state.held = healthy(), nil
    pass(app)
    app:frame(90, 30)
    pass(app)
    assert.same({ "start" }, state.asked)
    assert.is_false(starting(app))
  end)

  it("says why mesh did not start, and starts it again only when asked", function()
    local state = { reply = stopped }
    local app, screen = launch(state)
    for i, case in ipairs({
      { { stdout = '{"error":"Could not start mesh."}' }, "Mesh did not start: Could not start mesh." },
      { { stdout = "", stderr = "python3: not found" }, "Mesh did not start: python3: not found" },
      { { stdout = stopped }, "Mesh did not start" },
      { { stdout = "", timed_out = true }, "No answer in time, mesh may still start" },
    }) do
      screen()
      state.answer = case[1]
      app:handle("restart_mesh")
      pass(app)
      assert.same({ case[2], "error" }, { app.notice.text, app.notice.kind })
      assert.is_false(starting(app))
      app:on_tick(os.time() + 40)
      assert.truthy(screen():find("F5 Start mesh", 1, true))
      assert.equal(i, #state.asked)
    end
    state.answer = nil
    app:handle("restart_mesh")
    pass(app)
    assert.equal(5, #state.asked)
  end)

  it("finishes a start when the pane closes", function()
    local state = { reply = stopped, held = { start = true } }
    local app, screen = launch(state)
    screen()
    app:handle("restart_mesh")
    pass(app)
    app:handle("quit")
    assert.is_true(app:holds_close())
    assert.truthy(app.notice.text:find("Starting mesh…", 1, true))
    state.reply, state.held = healthy(), nil
    pass(app)
    assert.is_false(app:holds_close())
    app:shutdown()
    assert.same({ "start" }, state.asked)
    assert.is_nil(state.killed)
    assert.is_true(state.detached)
  end)

  it("stops a mesh before it starts the new one, and starts none when the old one stays", function()
    local state = { reply = outdated() }
    local app, screen = launch(state)
    screen()
    app:handle("restart_mesh")
    pass(app)
    local fake = os.tmpname()
    local function run(code)
      local script = assert(io.open(fake, "w"))
      script:write('echo "$1" >&2\n', '[ "$1" = stop ] && { echo \'{"error":"Mesh is still shutting down."}\'; exit ',
        code, "; }\n", "echo '{\"running\":true}'\n")
      script:close()
      local pipe = assert(io.popen(("sh -c '%s' sh sh %s 2>&1"):format(state.launched[3]:gsub("'", "'\\''"), fake)))
      local said = pipe:read("*a")
      pipe:close()
      return said
    end
    assert.equal('stop\nstart\n{"running":true}\n', run(0))
    assert.equal('stop\n{"error":"Mesh is still shutting down."}\n', run(2))
    os.remove(fake)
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

  it("keeps the last answer when the mesh stops answering, says so and recovers", function()
    local state = { reply = json.encode(fixture()) }
    local _, screen = launch(state)
    screen()
    state.reply = json.encode({ error = "The daemon does not answer." })
    local text = screen()
    assert.truthy(text:find("The daemon does not answer.", 1, true))
    assert.truthy(text:find("agent-reviewer", 1, true))
    state.reply = json.encode(fixture())
    text = screen()
    assert.is_nil(text:find("The daemon does not answer.", 1, true))
    assert.truthy(text:find("agent-reviewer", 1, true))
  end)

  it("says why only the start of a message shows, and reads the rest again", function()
    local data = fixture()
    data.posts[1].cut = true
    local state = { reply = json.encode(data), text = json.encode({ error = "No route to laptop." }) }
    local app, screen = launch(state, { detail_kind = "post", detail_id = "p1" })
    local text = screen()
    assert.truthy(text:find("two", 1, true) and text:find("Only the start shows: No route to laptop.", 1, true))
    state.text = json.encode({ message = "one\ntwo\nthree" })
    text = screen()
    assert.truthy(text:find("three", 1, true))
    assert.is_nil(text:find("Only the start shows", 1, true))
    assert.truthy(app:selection_value():find("three", 1, true))
  end)

  it("copies the whole message, or says why it cannot", function()
    local data = fixture()
    data.posts[1].cut = true
    local state = { reply = json.encode(data), text = json.encode({ message = "one\ntwo\nthree" }) }
    local app, screen = launch(state)
    screen()
    app:handle("tab") app:handle("tab")
    local function copy()
      state.ran = nil
      app:handle("copy")
      assert.is_nil(state.ran, "A key runs no command")
      for _ = 1, 3 do clock = clock + 1 app:poll_work(clock) end
    end
    copy()
    assert.equal("one\ntwo\nthree", state.copied)
    state.text = json.encode({ error = "No route to laptop." })
    copy()
    assert.same({ "No route to laptop.", "error" }, { app.notice.text, app.notice.kind })
    assert.equal("one\ntwo\nthree", state.copied, "Never the start in its place")
    state.ran = nil
    app:handle("palette")
    app:frame(90, 30)
    assert.is_nil(state.ran, "Nor does Actions")
  end)

  it("shows the last four messages of all computers below a tab that leaves room for them, or none", function()
    local data = fixture()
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
    app:handle("copy")
    for _ = 1, 3 do clock = clock + 1 app:poll_work(clock) end
    assert.equal("all of it", state.copied)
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

  it("selects, opens, folds and finds rows of two lines", function()
    local data = fixture()
    data.nodes[1].machine = { os = "linux", cpu_free_pct = 50, spawn = true }
    local state = { reply = json.encode(data) }
    local app, screen = launch(state)
    local function row_of(words, w)
      local n = 0
      for line in (screen(w, 40) .. "\n"):gmatch("(.-)\n") do
        n = n + 1
        if line:find(words, 1, true) then return n end
      end
      return nil
    end
    local function opened()
      local id = state.split and json.encode(state.split):match('detail_id[^%w]*([%w%-@]+)')
      state.split = nil
      return id
    end
    local function press(y) app:handle("click", y, 12) app:handle("release", y, 12) end
    -- The purpose belongs to the agent above it.
    press(row_of("agent-reviewer", 46) + 1)
    assert.equal(reviewer, app:selection_value())
    -- What a computer has free opens the computer.
    local free = row_of("50% CPU free", 46)
    press(free + 1) press(free + 1)
    assert.equal("studio", app:selection_value())
    assert.equal("studio", opened())
    app:handle("up") app:handle("open")
    assert.is_nil(row_of("50% CPU free", 46))
    app:handle("open")
    assert.truthy(row_of("50% CPU free", 120))
    app:handle("text", "linux")
    -- The latest messages below the tree name computers too.
    local text = screen(120, 40):match("^(.-)Latest messages")
    assert.truthy(text:find("studio", 1, true))
    assert.is_nil(text:find("laptop", 1, true) or text:find("50% CPU free", 1, true))
  end)

  it("folds the interfaces of a computer below it and opens its details", function()
    local data = offering(fixture())
    local state = { reply = json.encode(data) }
    local app, screen = launch(state)
    local text = screen(120, 40)
    for _, words in ipairs({ "2 interfaces", "downloads", "Download files onto this computer", "2 methods", "build", "1 method" }) do
      assert.truthy(text:find(words, 1, true), words)
    end
    app:handle("open")
    text = screen(120, 40)
    assert.is_nil(text:find("Download files onto this computer", 1, true))
    assert.truthy(text:find("2 interfaces", 1, true))
    app:handle("open")
    -- The computer, its capacity, then the interface.
    app:handle("down") app:handle("down")
    assert.equal("studio downloads", app:selection_value())
    app:handle("open")
    assert.truthy(json.encode(state.split):find('detail_kind[^%w]*node'))
    assert.equal("studio", json.encode(state.split):match('detail_id[^%w]*([%w%-@]+)'))
    app:handle("text", "Download files")
    text = screen(120, 40)
    assert.truthy(text:find("downloads", 1, true))
    assert.is_nil(text:find("agent-reviewer", 1, true))
  end)

  it("keeps one line per row on a small pane, and shows no interfaces of a computer without any", function()
    local data = offering(fixture())
    local _, screen = launch({ reply = json.encode(data) })
    for _, width in ipairs({ 24, 30, 46 }) do
      local text = screen(width, 30)
      assert.is_nil(text:find("interfaces", 1, true), "width " .. width)
      assert.truthy(text:find("downloads", 1, true), "width " .. width)
      for line in (text .. "\n"):gmatch("(.-)\n") do assert.is_true(ui.width(line) <= width, "width " .. width) end
    end
    local _, older = launch({ reply = json.encode(fixture()) })
    local text = older(120, 40)
    assert.is_nil(text:find("interface", 1, true))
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
