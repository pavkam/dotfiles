-- Drawing never waits. This replays the viewer checks of plugins.lua and
-- records each Rex call, command or file that opens inside a frame, also in
-- cards, nested pages and views with a frame of their own. It holds every check
-- of plugins.lua, so run-all.sh runs this one instead. A function that a module
-- took from io or os while it loaded is not seen.
-- Run with: rex do "$PWD/tests/plugins_io.lua" (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local unpack = rawget(table, "unpack") or unpack
local seen, order, frames, guarded, depth = {}, {}, 0, {}, 0

local function record(name)
  -- The caller first, then who called it.
  local sites = {}
  for level = 3, 40 do
    local info = debug.getinfo(level, "Sl")
    if not info or #sites == 5 then break end
    local path = info.source:match("/(plugins/.*)$") or info.source:match("/(lib/.*)$")
    if path then sites[#sites + 1] = path .. ":" .. info.currentline end
  end
  local key = name .. "  " .. table.concat(sites, " < ")
  if not seen[key] then order[#order + 1] = key end
  seen[key] = (seen[key] or 0) + 1
end

-- Replace what can block for the length of one frame, then put it back.
local function guard(host, run)
  local undo = {}
  local function wrap(owner, key, name)
    if type(owner) ~= "table" then return end
    local original, meta = rawget(owner, key), nil
    if type(original) == "table" then meta = getmetatable(original) end
    local called = function(...) record(name) return original(...) end
    if type(meta) == "table" and meta.__call then
      called = setmetatable({}, { __index = original, __newindex = original,
        __call = function(_, ...) record(name) return original(...) end })
    elseif type(original) ~= "function" then return end
    undo[#undo + 1] = function() rawset(owner, key, original) end
    rawset(owner, key, called)
  end
  wrap(host.exec, "start", "exec.start")
  wrap(host, "exec", "exec")
  wrap(host, "call", "rex.call")
  wrap(host.block, "call", "block.call")
  for key, value in pairs(type(host.session) == "table" and host.session or {}) do
    if type(value) == "function" then wrap(host.session, key, "session." .. key) end
  end
  -- Files and shell commands are the same for every host, so once is enough.
  if depth == 0 then
    for _, key in ipairs({ "open", "lines", "popen" }) do wrap(io, key, "io." .. key) end
    wrap(os, "execute", "os.execute")
  end
  guarded[host], depth = true, depth + 1
  local result = { pcall(run) }
  guarded[host], depth = nil, depth - 1
  for i = #undo, 1, -1 do undo[i]() end
  if not result[1] then error(result[2], 0) end
  return unpack(result, 2)
end

local function watch(frame)
  return function(self, ...)
    local host = self.host
    -- A page inside this one is covered already, unless it has another host.
    if type(host) ~= "table" or guarded[host] then return frame(self, ...) end
    local args, count = { ... }, select("#", ...)
    frames = frames + 1
    return guard(host, function() return frame(self, unpack(args, 1, count)) end)
  end
end

-- Watch the frame of every page, also one that a card or a viewer replaces.
local function watched(path)
  local value = dofile(path)
  if not path:find("/lib/ui.lua", 1, true) then return value end
  local create = value.app
  function value.app(options)
    local app = create(options)
    local methods = getmetatable(app).__index
    local frame = watch(app.frame)
    rawset(app, "frame", nil)
    return setmetatable(app, {
      __index = function(_, key)
        if key == "frame" then return frame end
        return methods[key]
      end,
      __newindex = function(self, key, new)
        if key == "frame" then frame = watch(new) else rawset(self, key, new) end
      end,
    })
  end
  return value
end

-- The guard must see each way to wait, or a clean run says nothing.
do
  local ui = watched(root .. "/lib/ui.lua")
  local function answer() return { ok = true, stdout = "" } end
  local function host()
    return { exec = setmetatable({ start = answer }, { __call = answer }), call = answer,
      block = { call = answer }, session = { list_blocks = answer } }
  end
  local function page(rex, wait)
    return ui.app{ host = rex, body = ui.label{ text = function() if wait then wait(rex) end return "Text" end } }
  end
  local function finds(name, app)
    seen, order = {}, {}
    app:frame(60, 12)
    assert(#order > 0 and order[1]:find(name, 1, true) == 1, "The guard misses " .. name)
  end
  finds("exec ", page(host(), function(rex) rex.exec({ "true" }) end))
  finds("exec.start", page(host(), function(rex) rex.exec.start({ "true" }) end))
  finds("rex.call", page(host(), function(rex) rex.call("client.list", {}) end))
  finds("block.call", page(host(), function(rex) rex.block.call("terminal", "title", {}) end))
  finds("session.list_blocks", page(host(), function(rex) rex.session.list_blocks() end))
  -- Harmless ones: an empty file and a command that does nothing. Rex itself
  -- refuses some of these, which the guard has to see as well.
  local open, execute = io.open, os.execute
  finds("io.open", page(host(), function() io.open("/dev/null"):close() end))
  for _, call in ipairs({ { io, "lines", "/dev/null", "io.lines" }, { io, "popen", "true", "io.popen" },
    { os, "execute", "true", "os.execute" } }) do
    local library, key, argument, name = unpack(call)
    if type(library[key]) == "function" then
      finds(name, page(host(), function() pcall(library[key], argument) end))
    end
  end
  -- A page with a host of its own inside another frame counts once.
  local opened = 0
  local inner = page(host(), function()
    opened = opened + 1
    io.open("/dev/null"):close()
  end)
  finds("io.open", page(host(), function() inner:frame(20, 4) end))
  assert(#order == 1 and seen[order[1]] == opened, "The guard counts a file twice")
  assert(io.open == open and os.execute == execute, "The guard leaves its wrapper on io or os")
  local plain = { exec = answer }
  finds("exec ", page(plain, function(rex) rex.exec({ "true" }) end))
  assert(plain.exec == answer, "The guard leaves its wrapper behind")
  local custom = page(host())
  local draw = custom.frame
  function custom:frame(...) self.host.exec({ "true" }) return draw(self, ...) end
  finds("exec ", custom)
  local owner = page(host())
  owner:card(page(host(), function(rex) rex.exec({ "true" }) end), function() return 30, 6 end)
  finds("exec ", owner)
  seen, order = {}, {}
  page(host()):frame(60, 12)
  assert(#order == 0, "The guard reports a frame that does not wait")
  seen, order, frames = {}, {}, 0
end

local path = root .. "/tests/plugins.lua"
local file = assert(io.open(path))
local source = file:read("*a")
file:close()
local env = setmetatable({ dofile = watched }, { __index = _G })
local chunk
if setfenv then chunk = setfenv(assert(loadstring(source, "@" .. path)), env)
else chunk = assert(load(source, "@" .. path, "t", env)) end
chunk()
assert(frames > 1000, "The viewer checks drew only " .. frames .. " frames")
table.sort(order)
for _, key in ipairs(order) do print(key .. "  x" .. seen[key]) end
assert(#order == 0, #order .. " places wait inside a frame")
print("plugins_io: " .. frames .. " frames, no call, command or file inside one")
