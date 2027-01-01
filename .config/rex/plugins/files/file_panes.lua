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
  local G = ui.glyphs
  return function(action, loc, entry)
    local name = loc.path:match("[^/]+$") or "/"
    local label
    local cwd = not loc.host and (loc.path:match("^(.*)/[^/]+$") or "/") or nil
    if cwd == "" then cwd = "/" end
    local argv, interactive, err
    if action == "info" then
      label = ui.pane_title(G.clipboard + "Properties", name, loc.host)
      argv = relaunch{ file_detail = "info", address = fs.format(loc), ssh_host = loc.host }
    elseif action == "edit" or action == "preview" then
      if entry and (entry.is_dir or entry.kind ~= "file" and entry.kind ~= "link") then
        return nil, "Choose a regular file to " .. action
      end
      if action == "edit" then
        label, interactive = ui.pane_title(G.pencil_tip + "Editor", name, loc.host), true
        argv, err = fs.command(loc, { "sh", "-c", editor, "rex-files", loc.path }, true)
        if argv then argv = pane_argv(ui, loc.path, argv) end
      else
        label = ui.pane_title(G.magnifier + "Preview", name, loc.host)
        -- Leaf runs on the viewer's machine: a PATH lookup, no process.
        if not ui.here():which("leaf") then
          argv = relaunch{ file_detail = "preview", address = fs.format(loc), ssh_host = loc.host }
        elseif not loc.host then
          argv = pane_argv(ui, loc.path, { "leaf", "open", loc.path })
        else
          label = ui.pane_title(G.camera + "Snapshot", name, loc.host)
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

local function properties(ui, loc, address, entry, icons, worktree_fields, files, files_style)
  local G = ui.glyphs
  local function icon(glyph, fallback) return icons == false and (fallback or glyph):text("unicode") or tostring(glyph) end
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
    summary[#summary + 1] = { " " .. G.sep:pad(), "faint" }
    if entry.kind == "directory" then summary[#summary + 1] = { "Entry size  ", "muted" } end
    summary[#summary + 1] = { size < 1024 and exact or ui.file_size(size), "text" }
    if size >= 1024 then summary[#summary + 1] = { " (" .. exact .. ")", "muted" } end
  end
  local location = { { icon = icon(G.folder_open, G.home), label = "Path", value = address } }
  if entry.target then
    location[#location + 1] = { icon = icon(G.link), label = "Target", value = entry.target, style = "accent" }
  end
  if files then
    location[#location + 1] = { icon = icon(G.files), label = "Files", value = files, style = files_style }
  end
  for _, field in ipairs(worktree_fields or {}) do location[#location + 1] = field end
  local dates = {}
  local function date(glyph, label, time)
    if time then
      dates[#dates + 1] = { icon = icon(glyph, G.clock), label = label, value = ui.local_time(time) }
    end
  end
  date(G.pencil, "Modified", entry.mtime)
  date(G.plus_circle, "Created", entry.birthtime)
  date(G.visible, "Accessed", entry.atime)
  date(G.history, "Changed", entry.ctime)
  return ui.detail_document{
    title = name, byline = summary, fields = location,
    sections = {
      { title = "Timestamps", fields = dates },
      { title = "Permissions", fields = {
        { icon = icon(G.mode), label = "Mode", value = entry.mode, style = "accent",
          suffix = entry.octal and "(" .. entry.octal .. ")", suffix_style = "text" },
        identity(icon(G.author), "Owner", entry.owner, "UID", entry.uid),
        identity(icon(G.group), "Group", entry.group, "GID", entry.gid),
      } },
    },
  }
end

-- The number of files of a folder, as a field: what the count says now, and
-- after a new one has begun or failed, what the last one found.
local function counted(ui, count)
  local G = ui.glyphs
  local found = count and count.data
  local total = found and found.complete and tostring(found.total)
  if not count or count.fetching or not found and not count.error then
    return "Counting…" .. (total and " " .. G.sep + total .. " before" or ""), "muted"
  end
  if count.error then
    return (total and total + G.sep + "Not up to date" or "Unavailable") + G.sep + count.error, "warning"
  end
  if total then return total, "text" end
  return "Incomplete" .. (found.total > 0 and " " .. G.sep + found.total .. " found" or ""), "warning"
end

-- Properties, or the start of the content. Both are read again only when asked
-- for: a file is read over SSH perhaps, and a count can walk a large tree. No
-- answer outlives the page that shows it.
function M.detail(ui, fs, args)
  local G = ui.glyphs
  local loc = args.location or assert(fs.parse(args.address))
  local info, address = args.file_detail == "info", fs.format(loc)
  local reader = ui.rich_text{ word_wrap = true, paragraphs = { "Loading…" } }
  -- Says why the text below is old, after a read that failed.
  local stale = ui.status{ hidden = true }
  local body = ui.column{ stale, reader }
  if not info then
    table.insert(body, 1, ui.status{ segments = { { text = "Preview" }, { text = address, tail = true } } })
  end
  local function query(name, fetch)
    return { key = { "files", name, loc.host or "", loc.path }, stale = math.huge, keep = 0, fetch = fetch,
      recover = function() end }
  end
  local file_query = info and query("properties", function(exec) return fs.info(loc, exec) end)
    or query("preview", function(exec) return preview(ui, fs, loc, exec) end)
  local count_query = query("count", function(exec) return fs.count_files(loc, exec) end)

  local function content(file, files, style)
    if file.data == nil then
      local problem = { file.error or "File unavailable", "warning" }
      if not info then return { { problem } } end
      return ui.detail_document{ title = "Cannot read properties", byline = address, fields = args.worktree_fields,
        sections = { { paragraphs = { { problem } } } } }
    end
    if info then return properties(ui, loc, address, file.data, args.icons, args.worktree_fields, files, style) end
    local rows = {}
    for line in (file.data .. "\n"):gmatch("(.-)\n") do
      rows[#rows + 1] = ui.display(line:gsub("\r$", ""):gsub("\t", "    "))
    end
    return rows
  end

  -- What the reader has now. A new count waits for the end of a drag or a text
  -- selection, since it moves the text below it.
  local shown = {}
  local function show(page)
    local file = page:observed("file")
    stale.hidden = file.data == nil or not file.error
    stale.left = { { G.alert + "Not up to date" + G.sep + (file.error or ""), "warning" } }
    if file.data == nil and not file.error or page.grab then return end
    local problem, files, style = file.data == nil and file.error or nil, nil, nil
    if info and file.data and file.data.kind == "directory" then files, style = counted(ui, page:observed("count")) end
    local same_file = shown.data == file.data and shown.problem == problem
    if same_file and (shown.files == files and shown.style == style or reader:selection()) then return end
    shown = { data = file.data, problem = problem, files = files, style = style }
    reader:set_content(content(file, files, style), true)
  end

  local app = ui.app{
    compact_max = 50, navigation_hints = false, icons = args.icons,
    body = body, focus = reader, copy_label = "Copy path",
    selection_value = function() return address end,
    counter = function(self) return reader:counter(self.width) end,
    shortcuts = ui.reader_shortcuts{ title = info and "File properties" or "File preview",
      { "Ctrl+R", info and "Refresh properties" or "Read the file again" } },
    before_frame = show,
    -- The metadata is on screen before the walk through the folder begins.
    on_paint = info and function(self)
      local file = self:observed("file")
      if file.data and file.data.kind == "directory" then self:observe("count", count_query)
      else self:unobserve("count") end
    end or nil,
    -- A walk that began before the refresh may have missed what is new.
    on_refresh = info and function(self) ui.queries(self.host):invalidate(count_query.key) end or nil,
  }
  app:observe("file", file_query)
  return app:run{ id = "file-detail", app = "rex-file-detail" }
end

return M
