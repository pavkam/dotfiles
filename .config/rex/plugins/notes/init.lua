local notes = {}

-- Native Copy replaces the pasteboard only when the terminal has a selection.
local pasteboard = [[
function run() {
  ObjC.import("AppKit");
  const board = $.NSPasteboard.generalPasteboard;
  const text = ObjC.unwrap(board.stringForType($.NSPasteboardTypeString));
  return JSON.stringify({text: text || null});
}
]]

local function clipboard()
  local command = { "/usr/bin/osascript", "-l", "JavaScript", "-e", pasteboard }
  local result, err = rex.exec(command, { timeout = 4 })
  if not result or not result.ok then error(err or "Cannot read the Mac clipboard", 0) end
  local contents = rex.json.decode(result.stdout)
  if not contents then error("Cannot read the Mac clipboard", 0) end
  return contents.text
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
        if toggle then return pane.close(ctx, current, existing) end
        return { block_id = existing }
      end
      return pane.open(ctx, current, {
        source_block = current.block_id,
        path = path,
        store = opts.store,
      }, { focus = toggle })
    end)
    opening[tab] = nil
    if not ok then error(result, 0) end
    return result
  end

  rex.action{
    name = "save_note",
    title = "Save to Notes",
    description = "Save the terminal selection, or clipboard text when nothing is selected",
    keywords = "note capture copy selection clipboard",
    run = function(ctx)
      local source = source_terminal(ctx)
      if pane.find(source, { source }) then error("Focus the terminal beside Notes", 0) end
      if not ctx.client_id then error("Run Save to Notes from the Rex Mac app", 0) end
      if copying then error("A selection is already being copied", 0) end
      copying = true
      local ok, text = pcall(function()
        local result, err = rex.call("client.perform", {
          client_id = ctx.client_id,
          session_id = ctx.session_id,
          block_id = source.block_id,
          action = "pane.copy",
          timeout_ms = 3000,
        })
        if not result then error(err, 0) end
        return clipboard()
      end)
      copying = false
      if not ok then error(text, 0) end
      if not text or text == "" then error("Select terminal text or copy text to the clipboard first", 0) end

      local result, err = rex.exec({ "python3", opts.store, path, "add" }, { stdin = text, timeout = 5 })
      if not result then error(err, 0) end
      if not result.ok then error(result.stderr, 0) end
      local opened, open_err = pcall(ensure_pane, ctx, source, false)
      if not opened then error("Note saved. Cannot open Notes: " .. tostring(open_err), 0) end
      return { saved = true }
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
end

return notes
