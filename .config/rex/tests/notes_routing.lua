-- Notes store routing: local by default, the Tasks master over ssh when one
-- is named, and clipboard capture on a host without a desktop.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
-- The plugin loads dot.* from lib/, as the toolkit arranges in a Rex session.
package.path = root .. "/lib/?.lua;" .. package.path
local checks = 0
local function check(ok, msg) checks = checks + 1 assert(ok, msg) end

local opts_missing, installed = false, false
local function load(opts, read_copy)
  local actions, calls, handlers = {}, {}, {}
  local host = {
    action = function(spec) actions[spec.name] = spec.run end,
    bind = function() end,
    on = function(name, fn) handlers[name] = fn end,
    json = { decode = function(text)
      if text:find("^%s*{") then return rex.json.decode(text) end -- route and config files
      return text == "[]" and {} or { { id = "a1", text = "Title\nbody" } }
    end },
    exec = function(argv, opts)
      if argv[1] == "wl-paste" or argv[1] == "xclip" or argv[1] == "xsel" then return { ok = false } end
      calls[#calls + 1] = { argv = argv, stdin = opts and opts.stdin }
      -- opts.missing: the remote host has no backend blob until one is installed.
      if opts_missing and argv[1] == "ssh" and argv[#argv] ~= "--install" and not installed then
        return { ok = false, code = 75, stdout = "", stderr = "rex-backend-missing\n" }
      end
      if argv[#argv] == "--install" then installed = true end
      return { ok = true, stdout = "a1\n" }
    end,
    block = { call = function(terminal, method, args)
      if method == "list_dir" then
        assert(args.block_id == "work" and args.limit == 1)
        return { status = "ok", path = "/work/project" }
      end
      if method == "size" then return { columns = 40 } end
      assert(terminal == "com.superlogical.terminal" and method == "clipboard_read" and args.block_id == "work")
      return read_copy(args)
    end },
    ui = { input = function(o) if o.title == "Note Title" then return "Saved", "ok" end end },
  }
  local file = assert(io.open(root .. "/plugins/notes/init.lua"))
  local plugin = assert((loadstring or load)("local rex = ...\n" .. file:read("*a"), "@notes"))(host)
  file:close()
  local source = { block_id = "work", window_id = "w" }
  local pane = { find = function() end, open = function(_, _, args, options) return { args = args, options = options } end }
  opts.sidebar = { terminal = "com.superlogical.terminal", new = function() return pane end,
    source = function() return source end, is_terminal = function() return true end }
  opts.viewer = root .. "/plugins/notes/viewer.lua"
  opts.capture_key, opts.key, opts.mac = "c", "k", false
  plugin.setup(opts)
  return actions, calls, handlers
end

-- No master: the backend folder runs here on the local file.
local actions, calls = load({ master = false })
actions.notes_add(nil, { text = "hello" })
check(calls[1].argv[1] == "python3" and calls[1].argv[2]:find("/backend$") and calls[1].argv[3] == "notes"
  and calls[#calls].argv[#calls[#calls].argv] == "add", "Local store by default")

local opened = actions.open_notes({ server = "remote" })
check(opened.args.directory == "/work/project" and opened.options.cwd == "/work/project"
  and not opened.args.section and not opened.args.path, "Use the work pane directory without shipping the sender's home")
check(calls[1].argv[4] == "default", "The backend resolves the local Home store")

-- A master: the same operation runs over ssh, with the store's own path there.
local commanded
local ui = { host = {
  destination = function(dest) return dest, nil end,
  command = function(where, argv)
    commanded = where
    local out = { "ssh", where.ssh.dest }
    for _, word in ipairs(argv) do out[#out + 1] = word end
    return out
  end,
} }
actions, calls = load({ master = "ssh://box", ui = ui })
actions.notes_add(nil, { text = "hello" })
local argv = calls[#calls].argv
check(argv[1] == "ssh" and argv[2] == "box" and commanded.ssh.dest == "box", "Route to the master over ssh")
check(argv[3] == "python3" and argv[4] == "-c" and argv[5]:find("rex-backend-missing", 1, true)
  and argv[6]:match("^%x+$") and #argv[6] == 64 and argv[7] == "notes" and argv[8] == "default"
  and argv[#argv] == "add" and calls[#calls].stdin == "hello",
  "Send only boot.py and the blob's SHA, and let the master resolve its own Notes path")
local listed = actions.notes_list(nil, {})
check(listed.count == 1 and calls[#calls].argv[#calls[#calls].argv] == "list", "Read through the same route")

-- First contact: the master has no blob yet. Upload it once (base64 on stdin) and retry.
opts_missing, installed = true, false
actions, calls = load({ master = "ssh://box", ui = ui })
actions.notes_add(nil, { text = "hello" })
check(#calls == 3 and calls[2].argv[#calls[2].argv] == "--install" and calls[2].argv[#calls[2].argv - 1] == calls[1].argv[6]
  and calls[2].stdin:match("^[%w+/=]+$") and calls[3].argv[#calls[3].argv] == "add",
  "Install the SHA-named blob once, then retry the request")
opts_missing = false

-- A master found by Tasks discovery (route cache) is used; a "none" answer is not.
local dir = assert(rex.exec({ "mktemp", "-d" })).stdout:gsub("%s+$", "")
local function route(text)
  local f = assert(io.open(dir .. "/route.json", "w")) f:write(text) f:close()
end
route('{"checked":1,"master":{"dest":"ssh://found","label":"found","via":"discovery"}}')
actions, calls = load({ tasks_state = dir, tasks_config = dir .. "/none.json", ui = ui })
actions.notes_add(nil, { text = "hello" })
check(calls[#calls].argv[1] == "ssh" and calls[#calls].argv[2] == "found", "Use the discovered master")
route('{"checked":1,"none":"No Rex host carries the Tasks master marker"}')
actions, calls = load({ tasks_state = dir, tasks_config = dir .. "/none.json", ui = ui })
actions.notes_add(nil, { text = "hello" })
check(calls[#calls].argv[1] == "python3", "No master found: stay local")

-- tasks.master from config.yaml, as the JSON mirror in the cache says, wins over discovery.
local mirror = dir .. "/config.json"
local f = assert(io.open(mirror, "w")) f:write('{"tasks":{"master":"configured"}}') f:close()
route('{"checked":1,"master":{"dest":"ssh://found","label":"found","via":"discovery"}}')
actions, calls = load({ tasks_state = dir, tasks_config = mirror, ui = ui })
actions.notes_add(nil, { text = "hello" })
check(calls[#calls].argv[1] == "ssh" and calls[#calls].argv[2] == "configured", "Use tasks.master from config.yaml")
rex.exec({ "rm", "-rf", dir })

-- Rex exposes rex.on in init.lua but warns and never dispatches events there.
local handlers, reads = nil, 0
local first = "copied ✓\n"
local last = { id = 7, data = "second line", eof = true }
actions, calls, handlers = load({ master = false }, function(args)
  reads = reads + 1
  if (args.offset or 0) == 0 then
    assert(not args.id, "Ask for the newest copy on each invocation")
    return { id = 7, data = first, eof = false }
  end
  assert(args.id == 7 and args.offset == #first, "Continue the same copy at the byte offset")
  return last
end)
check(next(handlers) == nil and reads == 0, "Config setup must not register event handlers or read the clipboard")
local ctx = { block_id = "work", client_id = "remote" }
actions.add_note_from_clipboard(ctx)
check(reads == 2 and calls[1].stdin == "Saved\n" .. first .. "second line", "Save the complete program copy")
last.id = 8
local ok, err = pcall(actions.add_note_from_clipboard, ctx)
check(not ok and err:find("Copy some text") and #calls == 1, "Never mix two program copies")
last = nil
ok, err = pcall(actions.add_note_from_clipboard, ctx)
check(not ok and err:find("Copy some text") and reads == 6 and #calls == 1, "Never save a partial copy")
ok, err = pcall(actions.save_note, ctx)
check(not ok and err:find("Paste the text") and reads == 6 and #calls == 1, "A program copy is not a selection")
print("Notes routing passed (" .. checks .. " checks)")
