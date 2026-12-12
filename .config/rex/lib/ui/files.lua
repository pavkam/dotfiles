local ui = ...
local width, display, fit_tail, utf8_char = ui.width, ui.display, ui.fit_tail, ui.utf8_char
local folder_open = ""

-- Use the terminal theme's ANSI colors for both light and dark themes.
local folder = { icon = "", color = 36 }
local generic = { icon = "", color = 39 }
local git = { icon = "", color = 31 }
local config = { icon = "", color = 35 }
local lock = { icon = "", color = 33 }
local named_styles = {
  [".env"] = config,
  [".gitattributes"] = git,
  [".gitignore"] = git,
  [".gitmodules"] = git,
  ["dockerfile"] = { icon = "", color = 36 },
  ["makefile"] = { icon = "", color = 33 },
  ["package-lock.json"] = lock,
  ["readme"] = { icon = "", color = 35 },
}

local extension_styles = {}
function ui.file_type(icon, color, extensions)
  local style = { icon = icon, color = color }
  for extension in extensions:gmatch("%S+") do
    extension_styles[extension] = style
  end
end

ui.file_type("", 34, "lua")
ui.file_type("", 32, "py pyi pyw")
ui.file_type("", 33, "js jsx mjs cjs")
ui.file_type("", 34, "ts tsx mts cts")
ui.file_type("", 31, "swift")
ui.file_type("", 31, "rs")
ui.file_type("", 36, "go")
ui.file_type("", 31, "java")
ui.file_type("", 34, "c h")
ui.file_type("", 35, "cc cpp cxx hh hpp hxx")
ui.file_type("", 35, "cs")
ui.file_type("", 31, "rb")
ui.file_type("", 35, "php")
ui.file_type("", 33, "zig")
ui.file_type("", 35, "ex exs")
ui.file_type("", 32, "sh bash zsh fish")
ui.file_type("", 31, "html htm")
ui.file_type("", 36, "css scss sass less")
ui.file_type("", 33, "json jsonc")
ui.file_type(config.icon, config.color, "yaml yml toml ini conf cfg")
ui.file_type(lock.icon, lock.color, "lock")
ui.file_type("", 36, "sql db sqlite sqlite3")
ui.file_type("", 35, "md markdown mdx")
ui.file_type("", 31, "pdf")
ui.file_type("", 34, "doc docx odt")
ui.file_type("", 32, "csv tsv xls xlsx ods")
ui.file_type("", 31, "ppt pptx odp")
ui.file_type("", 35, "png jpg jpeg gif svg webp avif ico heic tiff")
ui.file_type("", 36, "mp3 wav flac m4a ogg")
ui.file_type("", 35, "mp4 mov mkv webm avi")
ui.file_type("", 33, "zip tar gz bz2 xz tgz 7z rar")
ui.file_type("", 36, "ttf otf woff woff2")

function ui.file_style(entry)
  if not entry.file then return folder end
  local name = entry.name:lower()
  local extension = name:match("%.([^.]+)$")
  return named_styles[name] or extension_styles[extension] or generic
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
  local guide_style = opts.selected and "37" or "muted"
  local icon_style = hidden and guide_style or style.color
  local icon = icons and columns >= 7 and ((open and folder_open or style.icon) .. " ") or ""
  local mark = open and (icons and "" or "⌄") or (icons and "" or "›")
  local branch = columns >= 4 and (entry.file and "  " or mark .. " ") or ""
  local room = columns - 1 - width(branch) - width(icon)
  local guide = fit_tail(row.guide or "", room - 3)
  room = room - width(guide)
  local suffix = room >= 2 and not entry.file and "/" or ""
  local link = entry.symlink and room - #suffix >= 4 and " ↗" or ""
  local full = entry.label or display(entry.name)
  local label = ui.fit_head(full, room - #suffix - width(link))
  local parts = {
    { opts.selected and "❯" or " ", opts.focus == false and "muted" or "focus" },
    { guide .. branch, guide_style },
    { icon, icon_style },
  }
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
  return ui.line(columns, parts, { background = opts.selected and "selection" or nil })
end

local function read_dir(path, block)
  return rex.block.call("com.superlogical.terminal", "list_dir", {
    block_id = block or rex.block_id,
    path = path,
    files = true,
  })
end

function ui.file_view(opts)
  local view = ui.widget(opts, { focusable = true })
  local source_block = opts.source_block
  local show_icons = opts.icons ~= false
  local path, home, root, shown, truncated
  local expanded, query = {}, nil
  local selected, top, follow_selection = 1, 1, true
  local last_click, visible_rows = nil, 0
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
      for index, entry in ipairs(directory.entries) do
        local last_sibling = index == #directory.entries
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
    end
    filter(select_path, refresh)
    return true
  end

  function view:current() return shown[selected] and shown[selected].entry end
  function view:counter() return (#shown == 0 and 0 or selected) .. "/" .. #shown .. (truncated and "+" or "") end
  function view:directory() return path end
  function view:query() return query end
  function view:load(directory) return load(directory) end
  function view:refresh()
    local entry = self:current()
    return load(path, entry and entry.path, nil, true)
  end
  function view:draw(columns, rows, focus)
    local available = math.max(0, rows - 1)
    visible_rows = available
    top = ui.viewport(top, selected, #shown, available, follow_selection)
    local search, room = "", columns
    if query and columns >= 8 then
      local term = fit_tail(query, math.min(28, math.floor(columns / 2) - 4))
      search = " " .. (show_icons and "" or "⌕") .. " " .. term .. " "
      room = columns - width(search)
    end
    local icon = show_icons and room >= 4 and folder_open .. " " or ""
    local label = fit_tail(display(path_label(path, home)), room - width(icon) - (search ~= "" and 1 or 0))
    local frame = {
      ui.line(room, { { icon, "accent" }, { label, "title" } })
        .. ui.line(columns - room, { { search, "search" } }),
    }
    if #shown == 0 and available > 0 then
      frame[2] = ui.line(columns, { { query and "(no matches)" or "(empty directory)", "muted" } })
    end
    for i = top, math.min(#shown, top + available - 1) do
      local row = shown[i]
      frame[i - top + 2] = ui.file_row(columns, row, {
        selected = i == selected,
        expanded = expanded[row.entry.path],
        icons = show_icons,
        focus = focus,
      })
    end
    return frame
  end

  function view:handle(action, value)
    if self.disabled then return false end
    if action == "idle" then
      if last_click then
        last_click.idle_ticks = last_click.idle_ticks + 1
        if last_click.idle_ticks >= 4 then last_click = nil end
      end
      return false
    end
    self.message = nil
    local height = visible_rows
    if action == "click" then
      local clicked = top + value - 2
      if value >= 2 and value <= height + 1 and shown[clicked] then
        local clicked_path = shown[clicked].entry.path
        local now = os.time()
        move_selection(clicked)
        if last_click and clicked_path == last_click.path and now - last_click.time <= 1 then
          action, last_click = "open", nil
        else
          last_click = { path = clicked_path, time = now, idle_ticks = 0 }
        end
      else
        last_click = nil
      end
    else
      last_click = nil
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
    elseif action == "text" then
      query = (query or "") .. display(value)
      filter(target)
    elseif action == "clear" and query then
      query = nil
      filter(target)
    elseif action == "backspace" and query then
      local remaining = query:gsub(utf8_char .. "$", "")
      query = remaining ~= "" and remaining or nil
      filter(target)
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
    elseif action ~= "click" then
      return false
    end
    return true
  end
  if not load(opts.path or "", nil, source_block) then
    if not source_block or opts.path or not load("") then return nil, view.message end
  end
  return view
end
