-- Read-only preview for the Files detail pane: the head of a text file, a
-- directory listing, or the type and size of anything else. Works on the
-- host that owns the location, local or SSH, without blocking input.
local M = {}
local sample_bytes, listing_limit = 16384, 200

local function size_label(bytes)
  if not bytes then return "" end
  local units, value, unit = { "B", "KiB", "MiB", "GiB", "TiB" }, bytes, 1
  while value >= 1024 and unit < #units do value, unit = value / 1024, unit + 1 end
  return unit == 1 and (bytes .. " B") or ("%.1f %s"):format(value, units[unit])
end
M.size_label = size_label

function M.new(ui, fs, opts)
  opts = opts or {}
  local preview = { entry = nil }
  local view = ui.rich_text{ paragraphs = {}, word_wrap = false }
  preview.view = view

  local function glyph(kind) return ui.glyph(kind, opts.icons == false and "unicode" or nil) end

  -- Title and one muted line of facts: size, modified time, mode and Git state.
  local function heading(entry, badge)
    local style = ui.file_style{ file = not entry.is_dir, name = entry.name }
    local icon = opts.icons ~= false and style.icon or (entry.is_dir and glyph("folder") or glyph("file"))
    local facts = {}
    if not entry.is_dir and entry.size then facts[#facts + 1] = { size_label(entry.size), "muted" } end
    if entry.mtime then facts[#facts + 1] = { os.date("%Y-%m-%d %H:%M", entry.mtime), "muted" } end
    if entry.mode then facts[#facts + 1] = { entry.mode, "faint" } end
    if badge then facts[#facts + 1] = { badge[1], badge[2] } end
    local line = {}
    for i, fact in ipairs(facts) do
      if i > 1 then line[#line + 1] = { "  ·  ", "faint" } end
      line[#line + 1] = fact
    end
    return {
      { { icon .. " ", style.color }, { ui.display(entry.name) .. (entry.is_dir and "/" or ""), "title" } },
      line,
      "",
    }
  end

  local function show(paragraphs)
    view:set_content(paragraphs)
    return true
  end

  local function file_body(rows, data)
    if data == "" then
      rows[#rows + 1] = { { "Empty file", "muted" } }
      return rows
    end
    if data:find("%z") then
      rows[#rows + 1] = { { "Binary file", "muted" } }
      rows[#rows + 1] = { { "↵ ", "key" }, { "Open in Leaf", "muted" } }
      return rows
    end
    local n, last = 0, data:match(".*\n()") or 1
    -- Drop a partial last line when the sample was cut at the byte limit.
    if #data >= sample_bytes and last > 1 then data = data:sub(1, last - 1) end
    -- Lua 5.5 loop variables are read-only, so expand tabs into a new local.
    for raw in (data:gsub("\r\n", "\n") .. "\n"):gmatch("([^\n]*)\n") do
      n = n + 1
      local line = raw:gsub("\t", "  ")
      rows[#rows + 1] = { { ("%4d  "):format(n), "faint" }, ui.display(line) }
    end
    if #data >= sample_bytes then rows[#rows + 1] = { { "      …", "faint" } } end
    return rows
  end

  local function directory_body(rows, names)
    if #names == 0 then
      rows[#rows + 1] = { { "Empty directory", "muted" } }
      return rows
    end
    local dirs = 0
    for _, name in ipairs(names) do if name:sub(-1) == "/" then dirs = dirs + 1 end end
    local count = #names >= listing_limit and listing_limit .. "+ items" or #names .. (#names == 1 and " item" or " items")
    rows[#rows + 1] = { { count, "muted" },
      { dirs > 0 and ("  ·  " .. dirs .. (dirs == 1 and " folder" or " folders")) or "", "faint" } }
    rows[#rows + 1] = ""
    for _, name in ipairs(names) do
      local dir = name:sub(-1) == "/"
      local style = ui.file_style{ file = not dir, name = dir and name:sub(1, -2) or name }
      local icon = opts.icons ~= false and style.icon or (dir and glyph("folder") or glyph("file"))
      rows[#rows + 1] = { { "  " .. icon .. " ", style.color }, { ui.display(name), dir and "accent" or "text" } }
    end
    return rows
  end

  -- Show entry at loc. page:read_async supersedes an older preview read, so
  -- only the resting selection is read. Returns true when the content changed.
  function preview:show(entry, loc, page, badge)
    self.entry = entry
    if not entry then return show({}) end
    local rows = heading(entry, badge)
    -- A directory's first names come from the Files backend ("files peek");
    -- the head of a file is a plain argv on the location's host.
    local read
    if entry.is_dir then
      read = function() return fs.backend_command(loc, { "peek", loc.path }) end
    elseif entry.kind == "file" then
      if entry.size == 0 then return show(file_body(rows, "")) end
      read = function() return fs.command(loc, { "head", "-c", tostring(sample_bytes), "--", loc.path }) end
    else
      rows[#rows + 1] = { { entry.kind == "link" and "Symbolic link" or "Special file", "muted" } }
      return show(rows)
    end
    local command = page and not page.source and read()
    if not command then
      rows[#rows + 1] = { { "Preview unavailable while searching", "faint" } }
      return show(rows)
    end
    show(rows)
    page:read_async(command, { timeout = 6 }, function(result, err)
      if self.entry ~= entry then return false end
      if not result or not result.ok then
        rows[#rows + 1] = { { err or (result and result.stderr ~= "" and result.stderr) or "Cannot read", "warning" } }
        return show(rows)
      end
      if entry.is_dir then
        local names = {}
        for name in result.stdout:gmatch("[^\n]+") do names[#names + 1] = name end
        return show(directory_body(rows, names))
      end
      return show(file_body(rows, result.stdout))
    end)
    return true
  end

  return preview
end

return M
