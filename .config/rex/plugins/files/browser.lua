local ui = ui or dofile(rex.args.ui_path or os.getenv("HOME") .. "/.config/rex/lib/ui.lua")
local terminal = "com.superlogical.terminal"
local source_block = assert(rex.args.source_block, "Open this browser with the Rex Open Files action")
local move_hint, tree_hint = ui.move_hint, ui.tree_hint
local open_hint = { "↵", "Open", "success" }
local edit_hint = { "⌃E", "Edit", "success" }
local root_hint = { "⌃↵", "Root", "special" }
local keys_hint = ui.keys_hint
local browse_hints = {
  keys_hint, move_hint, tree_hint, open_hint, edit_hint, root_hint, { "⌫", "Up", "warning" }, { "⌃G", "Source", "special" },
  { "⌃R", "Refresh", "info" }, ui.close_hint,
}
local search_hints = {
  keys_hint, move_hint, tree_hint, open_hint, edit_hint, root_hint,
  { "⌫", "Delete", "warning" }, { "⌃U", "Clear", "special" }, ui.close_hint,
}

local shortcuts = {
  title = "Files",
  { section = "Navigation" },
  { "↑ ↓", "Move selection" },
  { "←", "Collapse a folder or go to its parent" },
  { "→", "Expand a folder or enter its first child" },
  { "PgUp PgDn", "Move one page", alias = "⌘↑ ⌘↓" },
  { "Home End", "Jump to the first or last entry", alias = "⌘← ⌘→" },
  { "Ctrl+A", "Jump to the first entry" },
  { "Backspace", "Go up one directory" },
  { section = "Files and folders" },
  { "Enter", "Toggle a folder or preview a file in Leaf" },
  { "Ctrl+E", "Edit the file in $EDITOR" },
  { "Ctrl+Enter", "Use this folder as the root" },
  { "Ctrl+G", "Go to the source terminal’s directory" },
  { "Ctrl+R", "Refresh the tree" },
  { section = "Filter" },
  { "Type", "Fuzzy-find files and folders" },
  { "Backspace", "Remove the last character" },
  { "Ctrl+U", "Clear the filter" },
  { section = "Mouse" },
  { "Click", "Select an entry" },
  { "Double-click", "Toggle a folder or preview a file" },
  { "Wheel", "Scroll without changing the selection" },
  { section = "Pane" },
  { "Ctrl+Space → f", "Toggle Files in this tab" },
  { "F1", "Show or hide shortcuts" },
  { "Esc", "Close Files", alias = "Ctrl+Q Ctrl+C" },
}

local keys = {
  ["\7"] = "source", ["[103;5u"] = "source",
  ["\1"] = "first", ["[97;5u"] = "first",
  ["\5"] = "edit", ["[101;5u"] = "edit",
}

local editor_launcher = [[
if [ -z "$EDITOR" ]; then
  printf '%s\n' 'Set EDITOR to edit files.' >&2
  exit 1
fi
exec sh -c 'exec '"$EDITOR"' "$1"' rex-files-editor "$1"
]]

local function open_file_pane(view, file, label, command, interactive)
  local blocks = rex.session.list_blocks{}
  local anchor = rex.block_id
  for _, block in ipairs(blocks and blocks.blocks or {}) do
    if block.block_id == source_block and block.placement == "placed" then
      anchor = source_block
      break
    end
  end
  local directory = file:match("^(.*)/[^/]+$") or view:directory()
  local _, err = rex.session.new_split{
    anchor_id = anchor,
    direction = "vertical",
    side = "after",
    ratio = 0.45,
    focus = true,
    layout = { block = {
      flavor = terminal .. ".shell",
      label = label,
      options = { cwd = directory == "" and "/" or directory, command = command, interactive = interactive },
    } },
  }
  if err then view.message = "Cannot open pane: " .. err end
end

local function preview(view, entry)
  local file = entry.path
  local leaf = rex.exec{ "sh", "-c", "command -v leaf" }
  if not leaf or not leaf.ok then
    view.message = "Install Leaf on this host to preview files"
    return
  end
  open_file_pane(view, file, "media-file", { "leaf", "open", file })
end

local function edit(view, entry)
  local file = entry.path
  -- The interactive login shell loads EDITOR from the host's shell configuration.
  open_file_pane(view, file, "Editor", { "sh", "-c", editor_launcher, "rex-files", file }, true)
end

local files = assert(ui.file_view{
  source_block = source_block, icons = rex.args.icons, on_open = preview, on_edit = edit,
})
ui.app{
  body = files, keys = keys, shortcuts = shortcuts,
  hints = function() return files:query() and search_hints or browse_hints end,
  counter = true,
  message = function() return files.message end,
}:run{ id = "files-view", app = "rex-files" }
