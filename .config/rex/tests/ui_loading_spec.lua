-- What a list says before its first answer, and after an empty one.
-- Run with: busted (from .config/rex)
local ui = dofile("lib/ui.lua")

describe("a grouped list", function()
  local clock, jobs, host
  before_each(function()
    clock, jobs, host = math.ceil(os.clock()), {}, { exec = {} }
    function host.exec.start()
      local job = {}
      function job:running() return not self.result end
      function job:kill() self.killed = true end
      function job:wait() return self.result end
      jobs[#jobs + 1] = job
      return job
    end
  end)

  local function launch(extra)
    local opts = {
      groups = { { id = "a", title = "Here", optional = true }, { id = "b", title = "There", optional = true } },
      group_of = function(row) return row.group end, id_of = function(row) return row.name end,
      format = function(row) return row.name end, empty = "Nothing here",
    }
    for name, value in pairs(extra or {}) do opts[name] = value end
    local list = ui.grouped_list(opts)
    local app = ui.app{ body = list, focus = list, host = host }
    app:observe("rows", { key = { "rows" }, fetch = function(exec)
      local result = exec({ "read" })
      if result.ok then return result.rows end
      return nil, "No answer"
    end }, function(rows) if rows then list:set_items(rows) end end)
    return app
  end
  local function pass(app, w, h)
    clock = clock + 1
    app:poll_work(clock)
    return (table.concat((app:frame(w or 60, h or 12)), "\n"):gsub("\27%[[%d;]*m", ""))
  end
  local function reply(app, rows)
    jobs[#jobs].result = { ok = rows ~= nil, rows = rows }
    return pass(app)
  end
  local function shows(text, wanted)
    for _, words in ipairs({ "Loading…", "Nothing here" }) do
      assert.equal(words == wanted, text:find(words, 1, true) ~= nil, words .. " in\n" .. text)
    end
  end

  for name, extra in pairs({ plain = {}, continuous = { continuous = true }, ["side by side"] = { group_columns = 40 },
    ["with its groups hidden"] = { hide_empty_groups = true } }) do
    it("says that it loads until the first answer, " .. name, function()
      local app = launch(extra)
      shows(pass(app), "Loading…")
      shows(pass(app, 12, 4), "Loading…")
      shows(reply(app, {}), "Nothing here")
      -- A refresh keeps what the list showed.
      app:handle("refresh")
      shows(pass(app), "Nothing here")
      local text = reply(app, { { name = "one", group = "b" } })
      shows(text, nil)
      assert.truthy(text:find("There", 1, true) and text:find("one", 1, true))
    end)
  end

  for name, extra in pairs({ plain = {}, continuous = { continuous = true },
    ["side by side"] = { group_columns = 40 } }) do
    it("shows the rows it has while another group loads, " .. name, function()
      local loading = { a = true, b = true }
      local groups = {}
      for i, id in ipairs({ "a", "b" }) do
        groups[i] = { id = id, title = "Group " .. id, empty = "Nothing here",
          loading = function() return loading[id] end }
      end
      local list = ui.grouped_list{ groups = groups, hide_empty_groups = true, continuous = extra.continuous,
        group_columns = extra.group_columns, empty = "Nothing here", format = function(row) return row.name end,
        group_of = function(row) return row.group end, id_of = function(row) return row.name end }
      local app = ui.app{ body = list, focus = list, host = host }
      list:set_items({})
      shows(pass(app), "Loading…")
      loading.b = false
      list:set_items({ { name = "one", group = "b" } })
      local text = pass(app)
      shows(text, "Loading…")
      assert.truthy(text:find("Group a", 1, true) and text:find("one", 1, true))
      list:filter("zzz")
      shows(pass(app), "Loading…")
      list:filter("")
      loading.a = false
      list:set_items({ { name = "one", group = "b" } })
      text = pass(app)
      shows(text, nil)
      assert.falsy(text:find("Group a", 1, true))
      list:set_items({})
      shows(pass(app), "Nothing here")
    end)
  end

  it("stops saying so when the first read fails", function()
    local app = launch()
    shows(pass(app), "Loading…")
    shows(reply(app, nil), "Nothing here")
  end)

  it("uses its own label, also without a query", function()
    local app = launch{ loading = true, loading_label = "Scanning" }
    app:unobserve("rows")
    assert.truthy(pass(app):find("Scanning", 1, true))
  end)
end)
