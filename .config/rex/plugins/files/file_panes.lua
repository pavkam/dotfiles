local M = {}

local editor = [[
editor=${VISUAL:-${EDITOR:-vi}}
exec sh -c 'exec '"$editor"' "$1"' rex-files-editor "$1"
]]

-- Leaf runs beside the manager, so media previews also work when the SSH host
-- has no viewer installed. Stream the bytes directly to disk outside Lua.
local remote_leaf = [[
name=$1
shift
tmp=$(mktemp -d "${TMPDIR:-/tmp}/rex-files.XXXXXXXX") || exit 1
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
if "$@" > "$tmp/$name"; then
  leaf open "$tmp/$name"
else
  printf '\nCannot read file over SSH. Press Enter to close.\n' >&2
  read -r _
  exit 1
fi
]]

-- Rex serializes split requests as JSON. A Unix filename may contain bytes
-- that JSON cannot represent. Decode those arguments inside the child PTY.
local function pane_argv(ui, path, argv)
  if not path:find("[\128-\255]") or ui.display(path) == path then return argv end
  local result = { "sh", "-c", [[
    for encoded do
      decoded=$(printf '%b.' "$encoded")
      shift
      set -- "$@" "${decoded%.}"
    done
    exec "$@"
  ]], "rex-files" }
  for _, arg in ipairs(argv) do
    result[#result + 1] = arg:gsub(".", function(byte) return ("\\0%03o"):format(byte:byte()) end)
  end
  return result
end

function M.opener(ui, fs, host, split, relaunch)
  return function(action, loc, entry)
    local name = loc.path:match("[^/]+$") or "/"
    local label = ui.fit_head(ui.display(name), 54)
    local cwd = not loc.host and (loc.path:match("^(.*)/[^/]+$") or "/") or nil
    if cwd == "" then cwd = "/" end
    local argv, interactive, err
    if action == "tree" then
      cwd, label = not loc.host and loc.path or nil, "Files & Git"
      argv = relaunch{ tree = true, path = loc.path, ssh_host = loc.host, source_block = host.args.source_block or host.block_id }
    elseif action == "info" then
      label = "Properties · " .. label
      argv = relaunch{ file_detail = "info", address = fs.format(loc) }
    elseif action == "edit" or action == "preview" then
      if entry and (entry.is_dir or entry.kind ~= "file" and entry.kind ~= "link") then
        return nil, "Choose a regular file to " .. action
      end
      if action == "edit" then
        label, interactive = "Editor · " .. label, true
        argv, err = fs.command(loc, { "sh", "-c", editor, "rex-files", loc.path }, true)
        if argv then argv = pane_argv(ui, loc.path, argv) end
      else
        label = "Preview · " .. label
        local leaf = host.exec{ "sh", "-c", "command -v leaf" }
        if not leaf or not leaf.ok then
          argv = relaunch{ file_detail = "preview", address = fs.format(loc) }
        elseif not loc.host then
          argv = pane_argv(ui, loc.path, { "leaf", "open", loc.path })
        else
          local read
          read, err = fs.command(loc, { "sh", "-c", '[ -f "$1" ] && exec cat "$1"', "rex-files", loc.path })
          if read then
            argv = { "sh", "-c", remote_leaf, "rex-files", name }
            for _, arg in ipairs(read) do argv[#argv + 1] = arg end
            argv = pane_argv(ui, loc.path, argv)
          end
        end
      end
    else
      return nil, "Unknown file action"
    end
    if not argv then return nil, err end
    local result, failure = split(host.block_id, cwd, label, argv, interactive)
    return result and true or nil, failure
  end
end

local preview_limit = 32 * 1024
local function preview(ui, fs, loc)
  -- The Rex subprocess API transports UTF-8. Encoding before that boundary
  -- also keeps arbitrary binary data out of the terminal.
  local raw, err = fs.run(loc, { "sh", "-c", '[ -f "$1" ] && exec od -An -v -tx1 -N "$2" "$1"',
    "rex-files", loc.path, tostring(preview_limit + 1) })
  if not raw then return nil, err end
  local bytes = {}
  for hex in raw:gmatch("%x%x") do bytes[#bytes + 1] = string.char(tonumber(hex, 16)) end
  local truncated = #bytes > preview_limit
  if truncated then bytes[#bytes] = nil end
  local value = table.concat(bytes)
  local printable = value:gsub("[\t\r\n]", "")
  if ui.display(printable) ~= printable then
    local lines = {}
    for offset = 1, #bytes, 16 do
      local chunk = value:sub(offset, offset + 15)
      local hex = chunk:gsub(".", function(byte) return ("%02x "):format(byte:byte()) end)
      lines[#lines + 1] = ("%08x  %-48s %s"):format(offset - 1, hex, chunk:gsub("[^ -~]", "."))
    end
    value = table.concat(lines, "\n")
  end
  if truncated then value = value .. "\n… Preview limited to 32 KiB" end
  return value
end

function M.detail(ui, fs, args)
  local loc = args.location or assert(fs.parse(args.address))
  local properties = args.file_detail == "info"
  local reader = ui.rich_text{ word_wrap = true }
  local app = ui.app{
    body = ui.column{
      ui.status{ segments = { { text = properties and "Properties" or "Preview" },
        { text = fs.format(loc), tail = true } } },
      reader,
    },
    focus = reader,
    selection_value = function() return fs.format(loc) end,
    counter = function() return reader:counter() end,
    hints = { ui.refresh_hint, ui.select_hint, ui.close_hint },
    shortcuts = ui.reader_shortcuts{ title = properties and "File properties" or "File preview",
      { "F3", "Read the file again" } },
    on_refresh = function()
      local value, err
      if properties then value, err = fs.info(loc) else value, err = preview(ui, fs, loc) end
      local rows = {}
      if value then
        for line in (value .. "\n"):gmatch("(.-)\n") do
          rows[#rows + 1] = ui.display(line:gsub("\r$", ""):gsub("\t", "    "))
        end
      else
        rows[1] = { { err or "Cannot read file", "warning" } }
      end
      reader:set_content(rows, true)
    end,
  }
  app:refresh("initial")
  return app:run{ id = "file-detail", app = "rex-file-detail" }
end

return M
