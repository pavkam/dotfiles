local ui = ...
local width, display, fit_tail, utf8_char = ui.width, ui.display, ui.fit_tail, ui.utf8_char
local folder_open = ""

-- Use the terminal theme's ANSI colors for both light and dark themes.
local folder = { icon = "", color = "accent" }
local generic = { icon = "", color = "text" }
local git = { icon = "", color = "red" }
local config = { icon = "", color = "magenta" }
local lock = { icon = "", color = "yellow" }
local named_styles = {
  [".env"] = config,
  [".gitattributes"] = git,
  [".gitignore"] = git,
  [".gitmodules"] = git,
  ["dockerfile"] = { icon = "", color = "cyan" },
  ["makefile"] = { icon = "", color = "yellow" },
  ["package-lock.json"] = lock,
  ["readme"] = { icon = "", color = "magenta" },
}

local extension_styles = {}
function ui.file_type(icon, color, extensions)
  local style = { icon = icon, color = color }
  for extension in extensions:gmatch("%S+") do
    extension_styles[extension] = style
  end
end

ui.file_type("", "blue", "lua")
ui.file_type("", "green", "py pyi pyw")
ui.file_type("", "yellow", "js jsx mjs cjs")
ui.file_type("", "blue", "ts tsx mts cts")
ui.file_type("", "red", "swift")
ui.file_type("", "red", "rs")
ui.file_type("", "cyan", "go")
ui.file_type("", "red", "java")
ui.file_type("", "blue", "c h")
ui.file_type("", "magenta", "cc cpp cxx hh hpp hxx")
ui.file_type("", "magenta", "cs")
ui.file_type("", "red", "rb")
ui.file_type("", "magenta", "php")
ui.file_type("", "yellow", "zig")
ui.file_type("", "magenta", "ex exs")
ui.file_type("", "green", "sh bash zsh fish")
ui.file_type("", "red", "html htm")
ui.file_type("", "cyan", "css scss sass less")
ui.file_type("", "yellow", "json jsonc")
ui.file_type(config.icon, config.color, "yaml yml toml ini conf cfg")
ui.file_type(lock.icon, lock.color, "lock")
ui.file_type("", "cyan", "sql db sqlite sqlite3")
ui.file_type("", "magenta", "md markdown mdx")
ui.file_type("", "red", "pdf")
ui.file_type("", "blue", "doc docx odt")
ui.file_type("", "green", "csv tsv xls xlsx ods")
ui.file_type("", "red", "ppt pptx odp")
ui.file_type("", "magenta", "png jpg jpeg gif svg webp avif ico heic tiff")
ui.file_type("", "cyan", "mp3 wav flac m4a ogg")
ui.file_type("", "magenta", "mp4 mov mkv webm avi")
ui.file_type("", "yellow", "zip tar gz bz2 xz tgz 7z rar")
ui.file_type("", "cyan", "ttf otf woff woff2")

function ui.file_size(bytes)
  for _, unit in ipairs({ "B", "KiB", "MiB", "GiB", "TiB", "PiB" }) do
    if bytes < 1024 or unit == "PiB" then
      return (bytes % 1 == 0 and "%.0f %s" or "%.1f %s"):format(bytes, unit)
    end
    bytes = bytes / 1024
  end
end

function ui.file_style(entry)
  if not entry.file then return folder end
  local name = entry.name:lower()
  local extension = name:match("%.([^.]+)$")
  return named_styles[name] or extension_styles[extension] or generic
end

-- Keep prose, delimiters and line numbers byte-for-byte. Highlight paths
-- and known file names without styling a URL, a fraction or a release number.
function ui.path_spans(text, normal, highlight)
  local spans, from = {}, 1
  local function emit(stop, ink)
    if stop >= from then spans[#spans + 1] = { text:sub(from, stop), ink } end
    from = stop + 1
  end
  for first, token in text:gmatch("()([^%s%[%]%(%){},;\"'<>\096]+)") do
    local path = token:gsub("[%.:!?]+$", ""):gsub(":%d+$", "")
    local name = path:lower()
    local known = named_styles[name] or extension_styles[name:match("%.([^.]+)$")]
    local nested = path:match("/[^/]") and not path:match("^[%d/]+$")
    if (known or nested) and not path:find("://", 1, true) then
      emit(first - 1, normal)
      emit(first + #path - 1, highlight or "accent")
    end
  end
  emit(#text, normal)
  return spans
end

-- Keep the ten mode cells intact, including setuid, setgid and sticky bits.
local permission_ink = { r = "success", w = "warning", x = "danger", ["-"] = "muted" }
function ui.file_mode(mode)
  local spans = {}
  for i = 1, #mode do
    local c = mode:sub(i, i)
    local ink = i == 1 and (c == "-" and "muted" or "accent") or permission_ink[c] or "special"
    spans[i] = { c, ink }
  end
  return spans
end

-- Fit the name first so a long filename cannot push its size or type off
-- the status row. In a tiny pane the name takes precedence over decoration.
function ui.file_summary(entry, columns, icons)
  local name = ui.display(entry.name)
  local detail = " · " .. (entry.kind == "file" and ui.file_size(entry.size) or entry.kind)
  local style = ui.file_style{ file = not entry.is_dir, name = entry.name }
  local icon = icons ~= false and style.icon .. " " or ""
  local min_name = math.min(4, ui.width(name))
  if ui.width(detail) + min_name > columns then detail = "" end
  if ui.width(icon .. detail) + min_name > columns then icon = "" end
  return { { icon, style.color }, { ui.fit_head(name, columns - ui.width(icon .. detail)), "title" }, { detail, "muted" } }
end

local function join(directory, name) return directory:gsub("/$", "") .. "/" .. name end

local function fuzzy_match(label, needle, letters)
  local text = label:lower()
  local first, last = text:find(needle, 1, true)
  if first then return { { first, last } } end

  local spans, cursor = {}, 1
  for _, letter in ipairs(letters) do
    first, last = text:find(letter, cursor, true)
    if not first then return nil end
    local previous = spans[#spans]
    if previous and previous[2] + 1 == first then
      previous[2] = last
    else
      spans[#spans + 1] = { first, last }
    end
    cursor = last + 1
  end
  return spans
end

local function path_label(path, home)
  if home and home ~= "" then
    if path == home then return "~/" end
    if path:sub(1, #home + 1) == home .. "/" then return "~" .. path:sub(#home + 1) end
  end
  return path
end

-- Render an individual tree row, with the same metrics as the browser.
function ui.file_row(columns, row, opts)
  local entry = row.entry
  local style = ui.file_style(entry)
  local hidden = entry.name:sub(1, 1) == "."
  local icons = opts.icons ~= false
  local open = opts.expanded and not entry.file
  local name_style = opts.selected and "selected" or hidden and "muted" or entry.file and "text" or "accent"
  local guide_style = "muted"
  local icon_style = hidden and guide_style or style.color
  local icon = icons and columns >= 7 and ((open and folder_open or style.icon) .. " ") or ""
  local mark = open and (icons and "" or "⌄") or (icons and "" or "›")
  local branch = columns >= 4 and (entry.file and "  " or mark .. " ") or ""
  local badge = ui.badge_cells(columns, opts.badge)
  local room = columns - 1 - width(branch) - width(icon) - badge
  local guide = fit_tail(row.guide or "", room - 3)
  room = room - width(guide)
  local suffix = room >= 2 and not entry.file and "/" or ""
  local link = entry.symlink and room - #suffix >= 4 and " ↗" or ""
  local full = display(entry.label or entry.name)
  local label = ui.fit_head(full, room - #suffix - width(link))
  local parts = badge > 0 and { opts.badge, " " } or {}
  parts[#parts + 1] = { opts.selected and "❯" or " ", opts.focus == false and "muted" or "focus" }
  parts[#parts + 1] = { guide .. branch, guide_style }
  parts[#parts + 1] = { icon, icon_style }
  local cursor = 1
  local match_end = label == full and #label or math.max(0, #label - #"…")
  for _, span in ipairs(row.matches or {}) do
    if span[1] > match_end then break end
    local last = math.min(span[2], match_end)
    parts[#parts + 1] = { label:sub(cursor, span[1] - 1), name_style }
    parts[#parts + 1] = { label:sub(span[1], last), "match" }
    cursor = last + 1
  end
  parts[#parts + 1] = { label:sub(cursor) .. suffix, name_style }
  parts[#parts + 1] = { link, "special" }
  local style = { background = opts.selected and (opts.focus == false and "selection_inactive" or "selection")
    or opts.hovered and "hover" or nil }
  return ui.line(columns, parts, style)
end

local function read_dir(path, block)
  return rex.block.call("com.superlogical.terminal", "list_dir", {
    block_id = block or rex.block_id,
    path = path,
    files = true,
  })
end

function ui.file_view(opts)
  local view = ui.widget(opts, { focusable = true, search_header = true })
  view.show_hidden = opts.show_hidden ~= false
  local source_block = opts.source_block
  local show_icons = opts.icons ~= false
  local path, home, root, shown, truncated
  local expanded, query = {}, nil
  local selected, top, follow_selection = 1, 1, true
  local visible_rows = 0
  local list = opts.list_dir or read_dir

  local function move_selection(index)
    selected = math.max(1, math.min(index, #shown))
    follow_selection = true
  end

  local function listing(path_request, block)
    local result, err = list(path_request, block)
    if not result or result.status ~= "ok" then
      view.message = "Cannot read directory: " .. (err or (result and result.status) or path_request)
      return nil
    end
    result.entries = result.entries or {}
    local base = result.path
    for _, entry in ipairs(result.entries) do
      entry.label = display(entry.name)
      entry.path = join(base, entry.name)
    end
    table.sort(result.entries, function(a, b)
      local a_file, b_file = a.file == true, b.file == true
      if a_file ~= b_file then return not a_file end
      local left, right = a.name:lower(), b.name:lower()
      if left == right then return a.name < b.name end
      return left < right
    end)
    return result
  end

  -- Change glow: rows whose name, size or time differ after a refresh. A new
  -- location starts a fresh baseline; rows revealed by expanding are quiet.
  local signatures, changed_at = nil, {}
  local function note_changes(refresh)
    local baseline = signatures ~= nil
    signatures = signatures or {}
    local now = os.clock()
    for _, row in ipairs(shown) do
      local e = row.entry
      local signature = e.name .. "\31" .. tostring(e.size or "") .. "\31" .. tostring(e.mtime or e.modified or "")
      if refresh and baseline and signatures[e.path] ~= signature and ui.motion_enabled() then changed_at[e.path] = now end
      signatures[e.path] = signature
    end
  end

  local function filter(select_path, refresh)
    shown, truncated = {}, false
    local needle = query and query:lower()
    local letters = {}
    if needle then
      for letter in needle:gmatch(utf8_char) do
        letters[#letters + 1] = letter
      end
    end
    local function walk(directory, depth, parent, rails)
      truncated = truncated or directory.truncated
      local entries = directory.entries
      if not view.show_hidden then
        entries = {}
        for _, entry in ipairs(directory.entries) do
          if entry.name:sub(1, 1) ~= "." then entries[#entries + 1] = entry end
        end
      end
      for index, entry in ipairs(entries) do
        local last_sibling = index == #entries
        local matches = needle and fuzzy_match(entry.label, needle, letters)
        if not needle or matches then
          local guide = ""
          if needle then
            -- Search may omit a parent or sibling, so keep only the indentation.
            guide = string.rep("  ", depth)
          elseif depth > 0 then
            guide = rails .. (last_sibling and "└ " or "├ ")
          end
          shown[#shown + 1] = { entry = entry, guide = guide, parent = parent, matches = matches }
        end
        local child = not entry.file and expanded[entry.path]
        if child then
          if refresh then
            child = listing(entry.path) or child
            expanded[entry.path] = child
          end
          local child_rails = depth > 0 and (rails .. (last_sibling and "  " or "│ ")) or ""
          walk(child, depth + 1, entry.path, child_rails)
        end
      end
    end

    walk(root, 0, nil, "")
    note_changes(refresh)
    local previous_top = top
    selected, top, follow_selection = 1, 1, true
    for index, row in ipairs(shown) do
      if row.entry.path == select_path then
        selected, top = index, previous_top
        break
      end
    end
  end

  local function load(path_request, select_path, block, refresh)
    local result = listing(path_request, block)
    if not result then return false end
    path, home, root = result.path, result.home, result
    view.message = nil
    if not refresh then
      expanded, query, top = {}, nil, 1
      signatures, changed_at = nil, {}
    end
    filter(select_path, refresh)
    return true
  end

  function view:current() return shown[selected] and shown[selected].entry end
  function view:counter() return (#shown == 0 and 0 or selected) .. "/" .. #shown .. (truncated and "+" or "") end
  function view:visit(directory) return load(directory) end
  function view:directory() return path end
  function view:display_path(value) return display(path_label(value, home)) end
  function view:query() return query end
  function view:set_show_hidden(show)
    local entry = self:current()
    self.show_hidden = show
    filter(entry and entry.path)
  end
  function view:filter(text)
    local entry = self:current()
    query = text ~= "" and text or nil
    filter(entry and entry.path)
  end
  function view:load(directory) return load(directory) end
  function view:refresh()
    local entry = self:current()
    return load(path, entry and entry.path, nil, true)
  end
  function view:draw_header(columns)
    local segments = { { text = self:display_path(path), icon = folder_open, tail = true },
      ui.resolve(self.context, self) }
    return ui.statusline(columns, segments, show_icons)
  end
  local function draw_row(row, columns, selected, focus)
    return ui.file_row(columns, row, {
      selected = selected, focus = focus, icons = show_icons, hovered = view.hovered == row,
      expanded = expanded[row.entry.path], badge = view.badge and view.badge(row.entry),
    })
  end

  -- Recursive matches carry a root-relative label and can include unopened folders.
  function view.draw_item(entry, columns, selected, focus, needle)
    local first, last = display(entry.label or entry.name):lower():find(needle:lower(), 1, true)
    return draw_row({ entry = entry, matches = first and { { first, last } } }, columns, selected, focus)
  end

  function view:draw(columns, rows, focus, header_width)
    local available = math.max(0, rows - 1)
    visible_rows = available
    top = ui.viewport(top, selected, #shown, available, follow_selection)
    local frame = { self:draw_header(header_width or columns) }
    if #shown == 0 and available > 0 then
      frame[2] = ui.line(columns, { { query and "No matches" or "(empty directory)", "muted" } })
    end
    for i = top, math.min(#shown, top + available - 1) do
      frame[i - top + 2] = draw_row(shown[i], columns, i == selected, focus)
    end
    return frame
  end

  function view:overlay(lines, now)
    if next(changed_at) == nil then return false end
    local active = false
    for i = top, math.min(#shown, top + visible_rows - 1) do
      local at = changed_at[shown[i].entry.path]
      local line = lines[i - top + 2]
      if at and line then
        local glowing = ui.glow_line(line, now - at)
        if glowing then
          active = true
          if i ~= selected then lines[i - top + 2] = glowing end
        end
      end
    end
    for p, at in pairs(changed_at) do
      if now - at >= ui.motion.glow then changed_at[p] = nil end
    end
    return active
  end

  function view:hover_at(y)
    if y >= 2 and y <= visible_rows + 1 then return shown[top + y - 2], top + y - 2 end
  end

  function view:drag_to(y)
    local row, index = self:hover_at(y)
    if not row or index == selected then return false end
    move_selection(index)
    return true
  end

  function view:handle(action, value, _, click)
    click = click or ui.item_click(self, action)
    if self.disabled or action == "idle" then return false end
    self.message = nil
    local height = visible_rows
    if action == "drag" then return self:drag_to(value) end
    if action == "click" then
      local row, index = self:hover_at(value)
      if not row then return false end
      move_selection(index)
      return click(self, row.entry.path)
    end

    local row = shown[selected]
    local entry = row and row.entry
    local target = entry and entry.path
    local next_index = ui.navigate(selected, #shown, action, height)
    if action == "wheel_up" or action == "wheel_down" then
      top, follow_selection = ui.navigate(top, #shown, action), false
    elseif next_index then
      if action == "page_up" or action == "page_down" then top = top + next_index - selected end
      move_selection(next_index)
    elseif ui.search_input(ui.search_field(self), action, value) then
      return true
    elseif action == "refresh" then
      load(path, target, nil, true)
    elseif action == "source" then
      load("", nil, source_block)
    elseif action == "backspace" then
      local parent = path:match("^(.*)/[^/]+$")
      if parent then load(parent == "" and "/" or parent, path) end
    elseif action == "root" and entry and not entry.file then
      load(target)
    elseif action == "edit" and entry and entry.file then
      if self.on_edit then self:on_edit(entry) end
    elseif action == "left" and entry then
      if expanded[target] and not entry.file then
        expanded[target] = nil
        filter(target)
      elseif row.parent then
        for index, item in ipairs(shown) do
          if item.entry.path == row.parent then
            move_selection(index)
            break
          end
        end
      end
    elseif entry and (action == "open" or (action == "right" and not entry.file)) then
      local children = expanded[target]
      if entry.file then
        if self.on_open then self:on_open(entry) end
      elseif not children then
        expanded[target] = listing(target)
        filter(target)
      elseif action == "open" then
        expanded[target] = nil
        filter(target)
      else
        local next_row = shown[selected + 1]
        if next_row and next_row.parent == target then move_selection(selected + 1) end
      end
    else
      return false
    end
    return true
  end
  if not load(opts.path or "", nil, source_block) then
    if not source_block or opts.path or not load("") then return nil, view.message end
  end
  return view
end
