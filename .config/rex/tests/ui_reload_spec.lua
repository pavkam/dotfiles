-- Exercise the shared local viewer loader with real Lua files, no Rex server.
local lfs = require("lfs")
local toolkit = lfs.currentdir() .. "/lib/ui.lua"
local source = [[
local ui = ui or dofile(rex.args.ui_path)
local tabs = ui.tabs{ items = { { label = "First" }, { label = "Second" } } }
local list = ui.list{ items = { "alpha", "beta", "gamma" } }
local app = ui.app{ body = ui.column{ tabs, list }, focus = list }
app.version, app.tabs = "one-" .. dofile(ui.plugin_dir() .. "helper.lua"), tabs
if ui.reload_state then app:run() end
return app, ui
]]

local function put(path, text)
  local file = assert(io.open(path, "wb"))
  file:write(text)
  file:close()
end

describe("Local viewer hot reload", function()
  local dir, original, loaded, app, ui, watch, clock
  local function poll()
    clock = clock + 2
    return watch(app, app, clock, 60, 14)
  end
  local function apply()
    assert.is_nil(poll()) -- settle a burst of writes
    local replacement = assert(poll(), app.notice and app.notice.text or "No replacement")
    app:shutdown()
    app, watch = replacement.root, replacement.watch
  end

  before_each(function()
    local path = os.tmpname()
    os.remove(path)
    assert(lfs.mkdir(path))
    dir = path .. "/"
    put(dir .. "helper.lua", "return 'red'")
    put(dir .. "viewer.lua", source)
    original, loaded = _G.rex, {}
    for name, module in pairs(package.loaded) do
      if name:match("^dot%.") then loaded[name] = module end
    end
    _G.rex = {
      args = { ui_path = toolkit, plugin_dir = dir },
      block = { call = function(_, action, args)
        if action ~= "list_dir" then return end
        assert.are.equal(dir, args.path)
        local entries = {}
        for name in lfs.dir(dir) do
          if name ~= "." and name ~= ".." then entries[#entries + 1] = { file = true, name = name } end
        end
        return { entries = entries }
      end },
    }
    app, ui = dofile(dir .. "viewer.lua")
    app:frame(60, 14)
    watch, clock = assert(ui.watch_viewer()), os.clock()
  end)

  after_each(function()
    _G.rex = original
    for name in pairs(package.loaded) do
      if name:match("^dot%.") then package.loaded[name] = loaded[name] end
    end
    for _, name in ipairs({ "viewer.lua", "helper.lua", "new.lua", "init.lua", "unrelated.txt" }) do os.remove(dir .. name) end
    assert(lfs.rmdir(dir))
  end)

  it("rebuilds after same-size saves, keeping the tab, filter and selected row by ID", function()
    app.tabs:select(2)
    app.focus:filter("a")
    app.focus:select(3)
    put(dir .. "viewer.lua", source:gsub("one%-", "two-"):gsub('"alpha", "beta", "gamma"', '"gamma", "alpha", "beta"'))
    apply()
    assert.are.equal("two-red", app.version)
    assert.are.equal(2, app.tabs.index)
    assert.are.equal("a", app.focus.query)
    assert.are.equal("gamma", app.focus:current())
    assert.are.equal(1, app.focus.index)
    put(dir .. "helper.lua", "return 'tan'")
    apply()
    assert.are.equal("two-tan", app.version)
    put(dir .. "init.lua", "error('server only')")
    put(dir .. "unrelated.txt", "not code")
    assert.is_nil(poll())
    assert.is_nil(poll())
    assert.is_nil(app.notice)
  end)

  it("retries when a missing helper appears and notices a save during startup", function()
    put(dir .. "viewer.lua", source:gsub("helper%.lua", "new.lua"))
    assert.is_nil(poll())
    assert.is_nil(poll())
    assert.matches("Reload failed", app.notice.text)
    put(dir .. "new.lua", [[
      local f = assert(io.open(rex.args.plugin_dir .. "new.lua", "w"))
      f:write("return 'later'")
      f:close()
      return "first"
    ]])
    apply()
    assert.are.equal("one-first", app.version)
    apply()
    assert.are.equal("one-later", app.version)
  end)

  it("recovers after syntax, startup and first frame errors without retiring the working app", function()
    local args, sys = rex.args, require("dot.sys")
    for _, broken in ipairs({
      "local =",
      "rex.args.bad = true error('startup')",
      source:gsub("if ui.reload_state", "function app:before_frame() error('bad layout') end\nif ui.reload_state", 1) .. "\n",
    }) do
      put(dir .. "viewer.lua", broken)
      assert.is_nil(poll())
      assert.is_nil(poll())
      assert.matches("Reload failed", app.notice.text)
      app.notice = nil
      assert.is_nil(poll())
      assert.is_nil(app.notice)
      assert.are.equal(sys, require("dot.sys"))
      assert.are.equal(args, rex.args)
      assert.is_nil(rex.args.bad)
      app:frame(38, 12)
    end
    put(dir .. "viewer.lua", source)
    apply()
    assert.are.equal("one-red", app.version)
  end)

  it("coalesces saves and waits for dialogs, operations and drafts", function()
    app:push(ui.app{ body = ui.label{ text = "Confirm" } })
    put(dir .. "helper.lua", "return 'old'")
    assert.is_nil(poll())
    assert.is_nil(poll())
    app:pop()
    app.operation = {}
    assert.is_nil(poll())
    app.operation = nil
    local dirty = true
    app.can_reload = function() return not dirty end
    put(dir .. "helper.lua", "return 'new'")
    assert.is_nil(poll())
    assert.is_nil(poll())
    dirty = false
    assert.are.equal("one-new", poll().root.version)
  end)

  it("defers for a typed field without a plugin hook", function()
    local field = ui.field{}
    app.body, app.focus = field, field
    app:frame(60, 14)
    field:handle("text", "draft")
    put(dir .. "helper.lua", "return 'new'")
    assert.is_nil(poll())
    assert.is_nil(poll())
    assert.are.equal("draft", field.value)
    field:set("")
    assert.are.equal("one-new", poll().root.version)
  end)

  it("picks up changes on return to a hidden tab", function()
    app.refresh_state = { hidden = true }
    put(dir .. "helper.lua", "return 'new'")
    assert.is_nil(poll())
    assert.is_nil(poll())
    app.refresh_state.hidden = false
    apply()
    assert.are.equal("one-new", app.version)
  end)

  it("watches a standalone entry without listing the surrounding folder", function()
    rex.args.plugin_dir = nil
    rex.block.call = function(_, action) assert.are_not.equal("list_dir", action) end
    local standalone = source:gsub('dofile%(ui%.plugin_dir%(%) %.%. "helper%.lua"%)', '"plain"')
    put(dir .. "viewer.lua", standalone)
    app, ui = dofile(dir .. "viewer.lua")
    watch = assert(ui.watch_viewer())
    put(dir .. "helper.lua", "error('unrelated')")
    assert.is_nil(poll())
    assert.is_nil(poll())
    put(dir .. "viewer.lua", standalone:gsub("one%-", "two-"))
    apply()
    assert.are.equal("two-plain", app.version)
  end)

  it("stages a direct toolkit dofile without nesting a second terminal loop", function()
    local direct = source:gsub("ui or dofile", "dofile"):gsub("one%-", "two-")
    put(dir .. "viewer.lua", direct)
    apply()
    assert.are.equal("two-red", app.version)
  end)

  it("keeps an expanded tree and the selection when the new roots arrive", function()
    local function folder()
      return { id = "docs", label = "Docs", collapsed = true, children = { { id = "faq", label = "FAQ" } } }
    end
    local tree = ui.tree{ roots = { folder() } }
    tree:handle("right")
    tree:handle("right")
    assert.are.equal("faq", tree:current().id)
    local rebuilt = ui.tree{}
    rebuilt:restore_position(tree:save_position())
    rebuilt:set_roots({ folder() })
    assert.are.equal("faq", rebuilt:current().id)
  end)

  it("restores an asynchronous list once, and lets new input take precedence", function()
    app.focus:select(2)
    local list = ui.list{}
    list:restore_position(app.focus:save_position())
    list:set_items({ "new", "alpha", "beta" })
    assert.are.equal("beta", list:current())
    assert.are.equal(3, list.index)
    list:select(1)
    list:set_items({ "beta", "alpha", "new" })
    assert.are.equal("new", list:current())
  end)
end)
