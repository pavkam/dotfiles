local notes = {}

-- Loaded on first use: the toolkit puts lib/ on package.path during setup.
local function clipboard_tool() return require("dot.tools.clipboard") end
-- Commands go through the rex this plugin was given (a fake one in tests).
local function sys() return require("dot.sys").bind(rex) end

local function clipboard(mode)
  local contents, err = clipboard_tool().pasteboard(sys(), mode, rex.json.decode)
  if not contents then error(err or "Cannot read the Mac clipboard", 0) end
  return contents
end

-- The clipboard on this machine: the Mac pasteboard, Wayland or X11. nil when
-- there is none (a headless Linux server), so callers can fall back.
local mac_override
local function on_mac()
  if mac_override ~= nil then return mac_override end
  return clipboard_tool().has_pasteboard(sys())
end

local function system_clipboard()
  if on_mac() then
    local ok, contents = pcall(clipboard, "read")
    if ok then return contents.text end
    return nil, contents
  end
  return clipboard_tool().read_linux(sys())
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
  local G = opts.ui and opts.ui.glyphs
  local pane = sidebar.new{
    ui = opts.ui,
    viewer = opts.viewer,
    status = { id = "notes-view", app = "rex-notes" },
    label = G and G.memo + "Notes" or "Notes",
    full_height = true, ratio = 0.68,
  }
  local opening = {}
  local copying = false

  -- Config actions receive no terminal events. Read the latest OSC 52 copy
  -- on demand and keep its ID across chunks if another copy arrives.
  local function program_copy(block_id)
    local parts, id, offset = {}, nil, 0
    while true do
      local part = rex.block.call(sidebar.terminal, "clipboard_read", {
        block_id = block_id, id = id, offset = offset,
      })
      if not part or not part.id or (id and part.id ~= id) then return nil end
      if not part.data or part.data == "" then return nil end
      parts[#parts + 1] = part.data
      if part.eof then return table.concat(parts) end
      id, offset = part.id, offset + #part.data
    end
  end

  -- Home notes use the shared store: the Tasks master when one is known,
  -- otherwise this machine. The master is read from the same settings and
  -- cache Tasks uses; Notes never probes hosts itself.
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
    -- The "tasks" section of config.yaml, as zsh mirrors it into the cache.
    local mirror = read_json(opts.tasks_config or ((os.getenv("XDG_CACHE_HOME") or (home .. "/.cache")) .. "/dotfiles/config.json"))
    local config = mirror and mirror.tasks
    if type(config) == "table" and type(config.master) == "string" and config.master ~= "" then return config.master end
    -- Discovery caches { checked, master = { dest, label, via }, none, hosts }.
    local route = read_json(state .. "/route.json")
    local found = route and not route.none and type(route.master) == "table" and route.master.dest
    return type(found) == "string" and found ~= "" and found or nil
  end
  -- Where the store runs: nil for this machine, or the master's SSH place
  -- and its destination text. The backend's notes module runs there.
  local function store_place()
    local dest = master_dest()
    local host = opts.ui and opts.ui.host
    if dest and host and host.destination then
      dest = dest:gsub("^ssh://", "")
      local destination, port = host.destination(dest)
      if destination then
        return { kind = "ssh", id = "ssh:" .. dest, label = dest, ssh = { dest = destination, port = port } }, dest
      end
    end
    return nil, nil
  end
  local function store_exec(op, stdin)
    local where = store_place()
    return require("dot.backend").run({ exec = rex.exec, host = opts.ui and opts.ui.host, where = where,
      command_opts = { connect_timeout = 5 } }, "notes", { "default", op },
      { stdin = stdin or "", timeout = 10 })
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
        if toggle then return pane.toggle(ctx, current, existing) end
        return { block_id = existing }
      end
      local _, remote = store_place()
      -- The work pane knows its directory even when the shortcut runs on a
      -- different machine. Resolve Home on the store host, never on the sender.
      local dir = rex.block.call(sidebar.terminal, "list_dir", { block_id = current.block_id, limit = 1 })
      local cwd = dir and dir.status == "ok" and dir.path or nil
      return pane.open(ctx, current, {
        source_block = current.block_id,
        directory = cwd,
        store_host = remote,
        icons = opts.icons ~= false,
      }, { focus = toggle, cwd = cwd })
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
    local _, board = store_place()
    local receipt = { saved = true, message = "Saved “" .. title .. "” to " .. (board or "local Notes") }
    local size = rex.block and rex.block.call(sidebar.terminal, "size", { block_id = source.block_id })
    if size and size.columns and size.columns <= 50 then return receipt end
    local opened, open_err = pcall(ensure_pane, ctx, source, false)
    if not opened then error("Note saved. Cannot open Notes: " .. tostring(open_err), 0) end
    return receipt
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
      if not text or not text:find("%S") then text = program_copy(source.block_id) end
      if not text or not text:find("%S") then error("Copy some text first, or paste it into Add Note…", 0) end
      return save(ctx, source, text)
    end,
  }

  rex.action{
    name = "save_note",
    title = "Open New Note from Selection",
    description = "Save selected terminal text to Notes",
    keywords = "note capture copy selection save to notes",
    run = function(ctx)
      local source = source_terminal(ctx)
      if pane.find(source, { source }) then error("Focus the terminal beside Notes", 0) end
      -- Only use text copied by this request, never a previous clipboard value.
      if not ctx.client_id or not on_mac() then
        error("Selection capture needs a local Mac client. Paste the text into Add Note… instead", 0)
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
          or loadfile(((opts.viewer or ""):match("^(.*)/") or ".") .. "/agent.lua")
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
