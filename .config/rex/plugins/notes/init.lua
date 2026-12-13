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

local function prompt(options)
  local text, why, detail = rex.ui.input(options)
  if text ~= nil then return text end
  if why == "cancelled" or why == "timeout" then return nil end
  error(detail or "Cannot open the note input (" .. tostring(why) .. ")", 0)
end

function notes.setup(opts)
  local sidebar = opts.sidebar
  local pane = sidebar.new{
    ui = opts.ui,
    viewer = opts.viewer,
    status = { id = "notes-view", app = "rex-notes" },
    label = "Notes",
    ratio = 0.68,
  }
  local data_home = os.getenv("XDG_DATA_HOME")
  if not data_home or data_home == "" then data_home = os.getenv("HOME") .. "/.local/share" end
  local path = data_home .. "/rex/notes.json"
  local opening = {}
  local copying = false

  local function source_terminal(ctx)
    if ctx.server then error("Notes is available in local Rex tabs on this Mac", 0) end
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
      return pane.open(ctx, current, {
        source_block = current.block_id,
        path = path,
        store = opts.store,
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
    local result, err = rex.exec({ "python3", opts.store, path, "add" }, { stdin = text, timeout = 5 })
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
    description = "Save the text currently on the Mac clipboard",
    keywords = "note paste clipboard capture",
    run = function(ctx)
      local source = source_terminal(ctx)
      local text = clipboard("read").text
      if not text or not text:find("%S") then error("Copy some text to the clipboard first", 0) end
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
      if not ctx.client_id then error("Select text in the Rex Mac app first", 0) end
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
      agent = agent or assert(loadfile(here .. "/agent.lua"))().new(path, opts.store, rex.exec, rex.json.decode)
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
