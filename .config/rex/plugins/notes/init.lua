local notes = {}

-- Native Copy leaves the pasteboard untouched without a selection. Compare
-- revisions so selecting the same text twice still works.
local pasteboard = [[
function run(argv) {
  ObjC.import("AppKit");
  const board = $.NSPasteboard.generalPasteboard;
  const revision = String(board.changeCount);
  if (argv[0] === "revision" || argv[0] === revision) {
    return JSON.stringify({revision: revision});
  }
  const text = ObjC.unwrap(board.stringForType($.NSPasteboardTypeString));
  if (String(board.changeCount) !== revision) throw Error("Clipboard changed while reading");
  return JSON.stringify({revision: revision, text: text || null});
}
]]

local function clipboard(mode)
  local command = { "/usr/bin/osascript", "-l", "JavaScript", "-e", pasteboard, mode }
  local result, err = rex.exec(command, { timeout = 4 })
  if not result or not result.ok then error(err or "Cannot read the Mac clipboard", 0) end
  local contents = rex.json.decode(result.stdout)
  if not contents or not contents.revision then error("Cannot read the Mac clipboard", 0) end
  return contents
end

-- The clipboard on this machine: the Mac pasteboard, Wayland or X11. nil when
-- there is none (a headless Linux server), so callers can fall back.
local mac_override
local function on_mac()
  if mac_override ~= nil then return mac_override end
  local file = io.open("/usr/bin/osascript", "r")
  if file then file:close() end
  return file ~= nil
end

local function system_clipboard()
  if on_mac() then
    local ok, contents = pcall(clipboard, "read")
    if ok then return contents.text end
    return nil, contents
  end
  local result = rex.exec({ "sh", "-c", [[
    if [ -n "$WAYLAND_DISPLAY" ] && command -v wl-paste >/dev/null; then exec wl-paste --no-newline
    elif [ -n "$DISPLAY" ] && command -v xclip >/dev/null; then exec xclip -selection clipboard -o
    elif [ -n "$DISPLAY" ] && command -v xsel >/dev/null; then exec xsel --clipboard --output
    else exit 127; fi
  ]] }, { timeout = 4 })
  if result and result.ok then return result.stdout end
  return nil, "No clipboard on this host"
end

local function prompt(options)
  local text, why, detail = rex.ui.input(options)
  if text ~= nil then return text end
  if why == "cancelled" or why == "timeout" then return nil end
  error(detail or "Cannot open the note input (" .. tostring(why) .. ")", 0)
end

function notes.setup(opts)
  -- opts.mac forces the pasteboard path on or off (tests); otherwise detected.
  mac_override = opts.mac
  local sidebar = opts.sidebar
  local pane = sidebar.new{
    ui = opts.ui,
    viewer = opts.viewer,
    status = { id = "notes-view", app = "rex-notes" },
    label = "Notes",
    full_height = true, ratio = 0.68,
  }
  local data_home = os.getenv("XDG_DATA_HOME")
  if not data_home or data_home == "" then data_home = os.getenv("HOME") .. "/.local/share" end
  local path = data_home .. "/rex/notes.json"
  local opening = {}
  local copying = false

  -- Each terminal's last mouse selection and last program copy (OSC 52), as
  -- the terminal reports them. Capture needs no OS clipboard on any platform.
  local recent = { selection = {}, copy = {} }
  local function remember(kind)
    return function(_, event)
      if type(event) ~= "table" or not event.block_id then return end
      recent[kind][event.block_id] = { text = event.text, id = event.id, at = os.time() }
    end
  end
  if rex.on then
    pcall(rex.on, "terminal.selection_copied", remember("selection"))
    pcall(rex.on, "terminal.clipboard_written", remember("copy"))
  end
  local function recalled(kind, block_id, max_age)
    local entry = recent[kind][block_id]
    if not entry or os.time() - entry.at > (max_age or 900) then return nil end
    if entry.text then return entry.text end
    if entry.id then
      local method = kind == "selection" and "blob_read" or "clipboard_read"
      local read = rex.block.call("com.superlogical.terminal", method, { block_id = block_id, id = entry.id })
      return read and (read.text or read.data)
    end
  end

  -- One Notes store for every host: the Tasks master when one is known,
  -- otherwise this machine. The master is read from the same settings and
  -- cache Tasks uses; Notes never probes hosts itself.
  local store_source
  local function read_json(file_path)
    local file = io.open(file_path, "r")
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    local ok, value = pcall(rex.json.decode, text)
    return ok and type(value) == "table" and value or nil
  end
  local function master_dest()
    -- opts.master names the store host directly (false keeps it local).
    if opts.master ~= nil then return opts.master or nil end
    local env = os.getenv("REX_TASKS_MASTER")
    if env and env ~= "" then return env end
    local home = os.getenv("HOME") or ""
    local state = opts.tasks_state or ((os.getenv("XDG_STATE_HOME") or (home .. "/.local/state")) .. "/rex/tasks")
    if read_json(state .. "/master.json") then return nil end -- this host is the master
    local config = read_json(opts.tasks_config or ((os.getenv("XDG_CONFIG_HOME") or (home .. "/.config")) .. "/rex/task-boards.json"))
    if config and config.master then return config.master end
    -- Discovery caches { checked, master = { dest, label, via }, none, hosts }.
    local route = read_json(state .. "/route.json")
    local found = route and not route.none and type(route.master) == "table" and route.master.dest
    return type(found) == "string" and found ~= "" and found or nil
  end
  -- argv prefix for store.py; append the operation. remote names the master.
  local function store_place()
    local dest = master_dest()
    local host = opts.ui and opts.ui.host
    if dest and host and host.destination then
      dest = dest:gsub("^ssh://", "")
      local destination, port = host.destination(dest)
      if destination then
        if not store_source then
          local file = io.open(opts.store, "r")
          store_source = file and file:read("*a")
          if file then file:close() end
        end
        if store_source then
          local prefix = host.command({ kind = "ssh", ssh = { dest = destination, port = port } },
            { "python3", "-c", store_source, "default" }, { connect_timeout = 5 })
          if prefix then return prefix, dest end
        end
      end
    end
    return { "python3", opts.store, path }, nil
  end
  local function store_exec(op, stdin)
    local prefix = store_place()
    local argv = {}
    for i, word in ipairs(prefix) do argv[i] = word end
    argv[#argv + 1] = op
    return rex.exec(argv, { stdin = stdin or "", timeout = 10 })
  end

  local function source_terminal(ctx)
    local source, blocks = sidebar.source(ctx, "Focus a terminal in a tab to open Notes")
    if not sidebar.is_terminal(source) then error("Focus a terminal in a tab to open Notes", 0) end
    return source, blocks
  end

  local function ensure_pane(ctx, source, toggle)
    local tab = source.window_id
    if opening[tab] then return end
    opening[tab] = true
    local ok, result = pcall(function()
      local current, blocks = source_terminal(ctx)
      local existing = pane.find(current, blocks)
      if existing then
        -- Drafts live in their own editor panes. This toggle targets the list.
        if toggle then return pane.close(ctx, current, existing) end
        return { block_id = existing }
      end
      local prefix, remote = store_place()
      return pane.open(ctx, current, {
        source_block = current.block_id,
        path = path,
        store = opts.store,
        store_cmd = remote and prefix or nil,
        store_host = remote,
        icons = opts.icons ~= false,
      }, { focus = toggle })
    end)
    opening[tab] = nil
    if not ok then error(result, 0) end
    return result
  end

  local function save(ctx, source, body)
    local title = prompt{ title = "Note Title", value = "Unnamed", confirm = "Save Note" }
    if title == nil then return end
    title = title:gsub("[\r\n\t]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    if title == "" then title = "Unnamed" end
    local text = title .. "\n" .. body
    local result, err = store_exec("add", text)
    if not result then error(err, 0) end
    if not result.ok then error(result.stderr, 0) end
    local opened, open_err = pcall(ensure_pane, ctx, source, false)
    if not opened then error("Note saved. Cannot open Notes: " .. tostring(open_err), 0) end
    return { saved = true }
  end

  rex.action{
    name = "add_note",
    title = "Add Note…",
    description = "Type a quick note in the command palette",
    keywords = "note new input write quick capture",
    run = function(ctx)
      local source = source_terminal(ctx)
      local text = prompt{ title = "Add Note", placeholder = "Type a note", confirm = "Next" }
      if not text or not text:find("%S") then return end
      return save(ctx, source, text)
    end,
  }

  rex.action{
    name = "add_note_from_clipboard",
    title = "Add Note from Clipboard",
    description = "Save the text on this machine's clipboard, or the last text a program copied in the pane",
    keywords = "note paste clipboard capture",
    run = function(ctx)
      local source = source_terminal(ctx)
      local text = system_clipboard()
      if not text or not text:find("%S") then text = recalled("copy", source.block_id) end
      if not text or not text:find("%S") then error("Copy some text first, or use Add Note from Selection", 0) end
      return save(ctx, source, text)
    end,
  }

  rex.action{
    name = "save_note",
    title = "Add Note from Selection",
    description = "Save selected terminal text to Notes",
    keywords = "note capture copy selection save to notes",
    run = function(ctx)
      local source = source_terminal(ctx)
      if pane.find(source, { source }) then error("Focus the terminal beside Notes", 0) end
      -- The terminal reports each finished mouse selection, on any platform.
      local selected = recalled("selection", source.block_id)
      if selected and selected:find("%S") then return save(ctx, source, selected) end
      -- Keyboard selections (copy mode) reach only the client's clipboard,
      -- which this machine can read on a Mac.
      if not ctx.client_id or not on_mac() then
        error("Select text in the terminal with the mouse first", 0)
      end
      if copying then error("A selection is already being copied", 0) end
      copying = true
      local ok, text = pcall(function()
        local before = clipboard("revision").revision
        local result, err = rex.call("client.perform", {
          client_id = ctx.client_id,
          session_id = ctx.session_id,
          block_id = source.block_id,
          action = "pane.copy",
          timeout_ms = 3000,
        })
        if not result then error(err, 0) end
        return clipboard(before).text
      end)
      copying = false
      if not ok then error(text, 0) end
      if not text or not text:find("%S") then error("Select text in the terminal first", 0) end
      return save(ctx, source, text)
    end,
  }

  rex.action{
    name = "open_notes",
    title = "Toggle Notes",
    description = "Open or close the Notes pane for this tab",
    keywords = "note list snippets",
    run = function(ctx)
      return ensure_pane(ctx, source_terminal(ctx), true)
    end,
  }

  rex.bind(opts.capture_key, "save_note")
  rex.bind(opts.key, "open_notes")

  -- Agent API: the same Notes file, as plain tables for rex do --json.
  local here = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/") or "."
  local agent
  local function call(method)
    return function(_, args)
      if not agent then
        local loaded = loadfile(here .. "/agent.lua")
          or loadfile(((opts.store or ""):match("^(.*)/") or ".") .. "/agent.lua")
        agent = assert(loaded, "Notes needs agent.lua beside init.lua")().new(store_exec, rex.json.decode)
      end
      local result, err = agent[method](args or {})
      if not result then error(err or "Notes request failed", 0) end
      return result
    end
  end
  rex.action{ name = "notes_add", title = "Add a note (agents)", description = "Save a note; the title becomes its first line",
    args = { text = "string", title = "string?" }, run = call("add") }
  rex.action{ name = "notes_list", title = "List notes (agents)", description = "Newest notes first, optionally filtered by words",
    args = { query = "string?", limit = "integer?" }, run = call("list") }
  rex.action{ name = "notes_read", title = "Read a note (agents)", description = "One note's full text by ID",
    args = { id = "string" }, run = call("read") }
end

return notes
