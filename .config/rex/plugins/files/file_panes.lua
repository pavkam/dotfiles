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
    local label
    local cwd = not loc.host and (loc.path:match("^(.*)/[^/]+$") or "/") or nil
    if cwd == "" then cwd = "/" end
    local argv, interactive, err
    if action == "info" then
      label = ui.pane_title("📋 Properties", name, loc.host)
      argv = relaunch{ file_detail = "info", address = fs.format(loc), ssh_host = loc.host }
    elseif action == "edit" or action == "preview" then
      if entry and (entry.is_dir or entry.kind ~= "file" and entry.kind ~= "link") then
        return nil, "Choose a regular file to " .. action
      end
      if action == "edit" then
        label, interactive = ui.pane_title("✏️ Editor", name, loc.host), true
        argv, err = fs.command(loc, { "sh", "-c", editor, "rex-files", loc.path }, true)
        if argv then argv = pane_argv(ui, loc.path, argv) end
      else
        label = ui.pane_title("🔎 Preview", name, loc.host)
        -- Leaf runs on the viewer's machine: a PATH lookup, no process.
        if not ui.here():which("leaf") then
          argv = relaunch{ file_detail = "preview", address = fs.format(loc), ssh_host = loc.host }
        elseif not loc.host then
          argv = pane_argv(ui, loc.path, { "leaf", "open", loc.path })
        else
          label = ui.pane_title("📸 Snapshot", name, loc.host)
          local read
          read, err = fs.backend_command(loc, { "cat", loc.path })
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
local function preview(ui, fs, loc, exec)
  -- The Rex subprocess API transports UTF-8. Encoding before that boundary
  -- also keeps arbitrary binary data out of the terminal.
  local raw, err = fs.backend_run(loc, { "hexdump", loc.path, tostring(preview_limit + 1) }, nil, exec)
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

local kinds = { file = "File", directory = "Directory", link = "Symbolic link", other = "Special file" }

local function properties(ui, loc, address, entry, icons, worktree_fields)
  local function icon(nerd, fallback) return icons == false and fallback or nerd end
  local function identity(glyph, label, name, kind, id)
    local number = kind .. " " .. id
    return { icon = glyph, label = label, value = name or number, suffix = name and "(" .. number .. ")" }
  end
  local name = ui.display(loc.path:match("[^/]+$") or "/")
  local style = ui.file_style{ name = name, file = not entry.is_dir }
  local summary = { { kinds[entry.kind], style.color } }
  local size = entry.size
  if size then
    local exact = ("%.0f"):format(size) .. (size == 1 and " byte" or " bytes")
    summary[#summary + 1] = { " · ", "faint" }
    if entry.kind == "directory" then summary[#summary + 1] = { "Entry size  ", "muted" } end
    summary[#summary + 1] = { size < 1024 and exact or ui.file_size(size), "text" }
    if size >= 1024 then summary[#summary + 1] = { " (" .. exact .. ")", "muted" } end
  end
  local location = { { icon = icon("", "⌂"), label = "Path", value = address } }
  if entry.target then
    location[#location + 1] = { icon = icon("", "↗"), label = "Target", value = entry.target, style = "accent" }
  end
  local files
  if entry.kind == "directory" then
    files = { icon = icon("", "▤"), label = "Files", value = "Counting…", style = "muted" }
    location[#location + 1] = files
  end
  for _, field in ipairs(worktree_fields or {}) do location[#location + 1] = field end
  local dates = {}
  local function date(glyph, label, time)
    if time then
      dates[#dates + 1] = { icon = icon(glyph, "◷"), label = label, value = ui.local_time(time) }
    end
  end
  date("", "Modified", entry.mtime)
  date("", "Created", entry.birthtime)
  date("", "Accessed", entry.atime)
  date("", "Changed", entry.ctime)
  return ui.detail_document{
    title = name, byline = summary, fields = location,
    sections = {
      { title = "Timestamps", fields = dates },
      { title = "Permissions", fields = {
        { icon = icon("", "◇"), label = "Mode", value = entry.mode, style = "accent",
          suffix = entry.octal and "(" .. entry.octal .. ")", suffix_style = "text" },
        identity(icon("", "♙"), "Owner", entry.owner, "UID", entry.uid),
        identity(icon("", "≡"), "Group", entry.group, "GID", entry.gid),
      } },
    },
  }, files
end

function M.detail(ui, fs, args)
  local loc = args.location or assert(fs.parse(args.address))
  local info, address = args.file_detail == "info", fs.format(loc)
  local reader = ui.rich_text{ word_wrap = true, paragraphs = { "Loading…" } }
  -- Says why the text below is old, after a read that failed.
  local stale = ui.status{ hidden = true }
  local function outdated(err)
    stale.hidden, stale.left = not err, { { "⚠ Not up to date · " .. (err or ""), "warning" } }
  end
  local body = ui.column{ stale, reader }
  if not info then
    table.insert(body, 1, ui.status{ segments = { { text = "Preview" }, { text = address, tail = true } } })
  end
  local current, known, shown
  local function refresh_info(page)
    page:cancel_read()
    if current and current.warning and current.warning == page.notice then page:notify(nil) end
    local request = {}
    current = request
    return fs.info(loc, page, function(entry, err)
      if page.closed or current ~= request then return false end
      if entry then
        request.rows, request.files = properties(ui, loc, address, entry, args.icons, args.worktree_fields)
        if known and known.count and request.files then
          request.files.value = "Counting… · " .. known.count .. " before"
        end
        known = request
        outdated()
      elseif known then
        -- The refresh stopped a count that was still running.
        if known.files and not known.counted then
          known.started, known.files.value, known.files.style = true, "Not counted", "muted"
        end
        current = known
        outdated(err or "File unavailable")
      else
        request.rows = ui.detail_document{
          title = "Cannot read properties", byline = address, fields = args.worktree_fields, sections = {
            { paragraphs = { { { err or "File unavailable", "warning" } } } },
          },
        }
      end
      reader:set_content(current.rows, true)
      return true
    end)
  end
  local function show_count(page)
    -- Let a drag or a text selection finish before changing buffer offsets.
    if not current or not current.ready or page.grab or reader:selection() then return false end
    current.ready = nil
    reader:set_content(current.rows, true)
    return true
  end
  local function start_count(page)
    -- Paint the metadata and placeholder before starting the recursive read.
    local request = current
    if not request or not request.files or request.started or page.closed then return end
    request.started = true
    fs.count_files(loc, page, function(result, err)
      if page.closed or current ~= request then return false end
      local field = request.files
      if not result then
        field.value, field.style = "Unavailable", "warning"
        if err then request.warning = page:notify(err, "warning") end
      elseif not result.complete then
        field.value, field.style = "Incomplete", "warning"
        if result.total > 0 then field.value = field.value .. " · " .. result.total .. " found" end
      else
        field.value, field.style = tostring(result.total), "text"
        request.count = result.total
      end
      request.ready, request.counted = true, true
      if show_count(page) then page.needs_frame = true end
      return true
    end)
  end
  local app = ui.app{
    compact_max = 50, navigation_hints = false, icons = args.icons,
    body = body, focus = reader, copy_label = "Copy path",
    selection_value = function() return address end,
    counter = function(self) return reader:counter(self.width) end,
    shortcuts = ui.reader_shortcuts{ title = info and "File properties" or "File preview",
      { "Ctrl+R", info and "Refresh properties" or "Read the file again" } },
    on_paint = info and start_count, on_tick = info and show_count,
    on_refresh = function(self, _, exec)
      if info then return refresh_info(self) end
      local value, err = preview(ui, fs, loc, exec)
      outdated(not value and shown and (err or "Cannot read file") or nil)
      if not value and shown then return true end
      shown = value ~= nil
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
