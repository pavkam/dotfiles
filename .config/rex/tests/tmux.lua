-- lua .config/rex/tests/tmux.lua
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/")
local ui = dofile(root .. "/lib/ui.lua")
local dir = root .. "/plugins/tmux/"
local bridge = assert(loadfile(dir .. "bridge.lua"))(ui)
local host = "user@box:2222"
local id = "900/$0:@12.%41"
local inventory = { hosts = {
  { label = "Other", endpoints = { "unix:///tmp/test", "ssh://-oBad", "ssh://a;echo" } },
  { label = "Lab", endpoints = { "ssh://" .. host, "ssh://" .. host } },
} }
local hosts = bridge.hosts(inventory)
assert(#hosts == 1 and hosts[1].id == host)
local merged = bridge.hosts(inventory, { Alias = host, Board = "board.local" })
assert(#merged == 2 and merged[1].label == "Alias" and merged[2].id == "board.local")
assert(bridge.hosts({}, { Board = "board.local" })[1].label == "Board")
local listing = "900/$0:@12.%40\t1.0\t1 1 1 80x24\tbash\tbuild jobs\n" .. id .. "\t1.1\t1 1 0 80x24\tmake\tbuild jobs\n"
assert(bridge.parse(listing)[2].id == id)
assert(not pcall(bridge.list, "-oBad"))
assert(not pcall(bridge.create, host, "a;b"))
local create = table.concat(bridge.create(host, "work"), " ")
for _, option in ipairs({ "status off", "prefix None", "prefix2 None", "mouse off" }) do
  assert(create:find(option, 1, true))
end
assert(not create:find("set-option -g", 1, true))
assert(not table.concat(bridge.attach(host, id), " "):find("set-option", 1, true))
assert(not pcall(bridge.send, host, id, "line\nbreak"))
assert(not pcall(bridge.capture, host, "0"))
local command, input = bridge.send(host, id, "echo 'a';", true)
assert(input == "echo 'a'\\;" and not table.concat(command):find("echo 'a'", 1, true))
assert(table.concat(command):find("Enter") and not table.concat(bridge.send(host, id, "hello"), " "):find("Enter"))
assert(table.concat(command, " "):find("-p 2222 -- user@box", 1, true))
assert(select(2, bridge.output({ok=false, stderr="info\nMissing tmux\n"})) == "Missing tmux")

-- The command palette is the only UI entry point.
local ctx = { session_id = "session:current", client_id = "client:current" }
local actions, windows, started = {}, {}, {}
local waits = 0
local queued, sent, creates, empty = nil, nil, 0, false
inventory.hosts[3] = { label = "Spare", endpoints = { "ssh://spare" } }
local created = "900/$2:@14.%54\t0.0\t0 1 1 80x24\tbash\twork\n"
rex = {
  json = { decode = function() return {} end },
  call = function(method) assert(method == "hosts.list") return inventory end,
  action = function(action) actions[action.name] = action end,
  bind = function() error("tmux should not register a dedicated shortcut") end,
  client = { queue = function(action, args)
    assert(action == "session.select" and args.session_id == ctx.session_id)
    queued = args.window_id
  end },
  session = { new_window = function(spec)
    windows[#windows + 1] = spec
    return { window_id = "window:" .. #windows }
  end },
  ui = {},
}
rex.exec = setmetatable({ start = function(argv, opts)
  assert(argv[#argv]:find("list-panes", 1, true))
  local addr = argv[#argv - 1]
  started[#started + 1] = opts.detach
  return { wait = function(_, seconds)
    waits = waits + 1
    assert((opts.detach and seconds <= 1) or (not opts.detach and seconds <= 2))
    assert(#started % 2 == 0, "Start both hosts before waiting")
    if empty then return {ok = true, stdout = ""} end
    if addr == "spare" and opts.detach then return { ok = false, stderr = "timeout" } end
    local data = "900/$0:@12.%40\t1.0\t1 1 0 80x24\tbash\tmain\n"
      .. id .. "\t1.1\t1 1 1 80x24\tvim\tmain\n"
    if addr == "spare" then data = data:gsub("1 1 1 80x24", "0 1 1 80x24"):gsub("1 1 0 80x24", "0 1 0 80x24") end
    return { ok = true, stdout = data }
  end }
end }, { __call = function(_, argv, opts)
  local script = argv[#argv]
  if script:find("new-session", 1, true) then
    assert(argv[#argv-1] == "spare" and script:find("work", 1, true))
    creates = creates + 1
    return { ok = true, stdout = created }
  end
  if script:find("list-panes", 1, true) then return { ok = true, stdout = listing } end
  if script:find("capture-pane", 1, true) then return { ok = true, stdout = "screen" } end
  assert(script:find("send-keys", 1, true))
  sent = opts.stdin
  return { ok = true, stdout = "" }
end })
-- Use a private in-memory snapshot, independent of the machine's real cache.
local cache_dir, saved_open, snapshots = "/fixture/tmux", io.open, {}
io.open = function(path, mode)
  if path:sub(1, #cache_dir + 1) ~= cache_dir .. "/" then return saved_open(path, mode) end
  local snapshot = snapshots[path:sub(#cache_dir + 2, -6)]
  if not snapshot then return nil end
  local file = assert(io.tmpfile())
  file:write(snapshot)
  file:seek("set")
  return file
end
dofile(dir .. "init.lua").setup{ root = dir, ui = ui, cache_dir = cache_dir }
local action = actions.tmux_session
assert(action.title == "Tmux Session…")
assert(not actions.open_tmux)
local picked = 0
rex.ui.pick = function(prompt)
  picked = picked + 1
  local rows = prompt.items
  assert(prompt.title == "Tmux Session" and rows[1].title == "Lab · main")
  assert(rows[1].detail == "vim" and rows[1].icon == "terminal")
  assert(rows[1].subtitle == host .. " · 1 attached · Attach in new tab")
  if picked == 1 then
    assert(#rows == 3 and rows[2].id == "new" and rows[3].id == "refresh" and rows[3].subtitle:find("Spare"))
    return "refresh"
  end
  assert(#rows == 4 and rows[2].title == "Spare · main" and rows[2].subtitle == "spare · Detached · Attach in new tab")
  assert(rows[1].id ~= rows[2].id and started[1] and not started[3])
  return rows[2].id
end
local function verify_tab(title, session)
  local result = action.run(ctx)
  local window = windows[#windows]
  assert(window.focus and queued == result.window_id and window.window_label == title)
  assert(window.layout.block.label == "🖥️ " .. title)
  local argv = window.layout.block.options.command
  assert(argv[5] == "ssh" and argv[6] == "-tt" and argv[#argv-1] == "spare")
  assert(argv[#argv]:find(session, 1, true) and not argv[#argv]:find(id, 1, true))
end
verify_tab("Spare · main", "900/$0")
assert(waits == 4)

-- A warm opening must paint and allow cancellation without awaiting either job.
snapshots[host] = host .. "\n" .. listing
snapshots.spare = "spare\n"
rex.ui.pick = function(prompt)
  assert(#started == 6 and started[5] and started[6] and waits == 4)
  assert(#prompt.items == 3 and prompt.items[1].title == "Lab · build jobs")
  return nil, "cancelled"
end
action.run(ctx)
assert(waits == 4)
-- Refresh bypasses the saved listing even when the picker started warm.
local refresh = false
rex.ui.pick = function(prompt)
  if not refresh then
    assert(prompt.items[1].title == "Lab · build jobs")
    refresh = true
    return "refresh"
  end
  assert(prompt.items[1].title == "Lab · main" and waits == 6)
  return nil, "cancelled"
end
action.run(ctx)
assert(refresh and waits == 6)
snapshots[host] = "different@host\n" .. listing
snapshots.spare = "spare\ncorrupt"

-- No sessions is a useful first run. Esc at any step must leave the host alone.
empty = true
for cancel = 1, 4 do
  local step = 0
  rex.ui.pick = function(prompt)
    step = step + 1
    if step == cancel then return nil, "cancelled" end
    if step == 1 then
      assert(#prompt.items == 2 and prompt.items[1].id == "new")
      return "new"
    end
    assert(#prompt.items == 2 and prompt.items[2].title == "Spare" and prompt.items[2].detail == "0 sessions")
    return prompt.items[2].id
  end
  rex.ui.input = function(prompt)
    step = step + 1
    if step == cancel then return nil, "cancelled" end
    if step == 3 then
      assert(prompt.title:find("Spare") and prompt.confirm == "Create")
      return "-invalid"
    end
    assert(step == 4 and prompt.value == "-invalid")
    return "work"
  end
  assert(not action.run(ctx) and #windows == 1 and creates == 0)
end
-- Repeat the last flow, this time accepting the corrected name.
rex.ui.input = function(prompt)
  if not prompt.value then return "-invalid" end
  assert(prompt.value == "-invalid")
  return "work"
end
rex.ui.pick = function(prompt) return prompt.items[1].id == "new" and "new" or prompt.items[2].id end
verify_tab("Spare · work", "900/$2")
assert(creates == 1 and #windows == 2)

assert(actions.tmux_list.run(ctx, {host = host}).panes[2].id == id)
assert(actions.tmux_capture.run(ctx, {host = host, pane = id}).text == "screen")
assert(actions.tmux_send.run(ctx, {host = host, pane = id, text = "pwd", enter = true}).sent and sent == "pwd")
io.open = saved_open
print("tmux: cold and cached picker, refresh, validation, cancellation, tab focus and agent actions passed")
