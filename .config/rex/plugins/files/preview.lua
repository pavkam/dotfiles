-- Read-only preview for the Files detail pane: the head of a text file, a
-- directory listing, or the type and size of anything else. Works on the
-- host that owns the location, local or SSH, without blocking input.
local M = {}
local sample_bytes, listing_limit = 16384, 200

function M.new(ui, fs, opts)
  opts = opts or {}
  local preview = { entry = nil }
  local view = ui.rich_text{ paragraphs = {}, word_wrap = false, cache_rows = true }
  preview.view = view

  local function glyph(kind) return ui.glyph(kind, opts.icons == false and "unicode" or nil) end

  -- Title and one muted line of facts: size, modified time, mode and Git state.
  local function heading(entry, badge)
    local style = ui.file_style{ file = not entry.is_dir, name = entry.name }
    local icon = opts.icons ~= false and style.icon or (entry.is_dir and glyph("folder") or glyph("file"))
    local facts = {}
    if not entry.is_dir and entry.size then facts[#facts + 1] = { ui.file_size(entry.size), "muted" } end
    if entry.mtime then facts[#facts + 1] = { ui.local_time(entry.mtime, "%Y-%m-%d %H:%M"), "muted" } end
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

  -- Accept only numeric SGR styles from bat. The reader always owns the
  -- original, sanitized text, so copying and selecting ignore color escapes.
  local function numbered(n, line, colored)
    local parts = { { ("%4d  "):format(n), "faint" } }
    if not colored or colored:gsub("\27%[[%d;]*m", "") ~= line then
      parts[2] = line
      return parts
    end
    local at, style = 1, nil
    for start, code, stop in colored:gmatch("()\27%[([%d;]*)m()") do
      if start > at then parts[#parts + 1] = { colored:sub(at, start - 1), style } end
      style = code:match("^%d[%d;]*$") and code ~= "0" and code or nil
      at = stop
    end
    if at <= #colored then parts[#parts + 1] = { colored:sub(at), style } end
    return parts
  end

  local function file_body(rows, data, entry, page)
    if data == "" then
      rows[#rows + 1] = { { "Empty file", "muted" } }
      return show(rows)
    end
    if data:find("%z") then
      rows[#rows + 1] = { { "Binary file", "muted" } }
      rows[#rows + 1] = { { "↵ ", "key" }, { "Open in Leaf", "muted" } }
      return show(rows)
    end
    local lines = ui.lines(data:gsub("\r\n", "\n"), "\n", true)
    local cut = #data >= sample_bytes and (not entry.size or entry.size > #data)
    if cut and #lines > 1 then table.remove(lines) end
    for n, line in ipairs(lines) do lines[n] = ui.display(line:gsub("\t", "  ")) end
    local function render(output)
      local colors = output and ui.lines(output, "\n", true)
      for n, line in ipairs(lines) do rows[#rows + 1] = numbered(n, line, colors and colors[n]) end
      if cut then rows[#rows + 1] = { { "      …", "faint" } } end
      return show(rows)
    end
    if not opts.bat then return render() end
    -- Highlight the bounded sample on the viewer host, including SSH files.
    -- The file name is only a syntax hint. Never reopen the path with bat.
    page:read_named("preview", { opts.bat, "--style=plain", "--paging=never", "--color=always",
      "--wrap=never", "--file-name=" .. entry.name, "-" }, { stdin = table.concat(lines, "\n"), timeout = 2 },
      function(result)
        if preview.entry ~= entry then return false end
        return render(result and result.ok and result.stdout or nil)
      end)
    return false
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

  -- File reads and highlighting share a cancellable job, independent of the listing.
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
      if entry.size == 0 then return file_body(rows, "", entry, page) end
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
    page:read_named("preview", command, { timeout = 6 }, function(result, err)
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
      return file_body(rows, result.stdout, entry, page)
    end)
    return true
  end

  return preview
end

return M
