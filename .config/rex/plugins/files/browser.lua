local ui = ui or dofile(rex.args.ui_path or os.getenv("HOME") .. "/.config/rex/lib/ui.lua")
local paint, width, display = ui.paint, ui.width, ui.display
local fit_tail, go_to, utf8_char = ui.fit_tail, ui.go_to, ui.utf8_char
local terminal = "com.superlogical.terminal"
local source_block = assert(rex.args.source_block, "Open this browser with the Rex Open Files action")
local esc = "\27"
local show_icons = rex.args.icons ~= false
local folder_open = ""
local folder_closed_mark = show_icons and "" or "›"
local folder_open_mark = show_icons and "" or "⌄"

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
local function file_type(icon, color, extensions)
  local style = { icon = icon, color = color }
  for extension in extensions:gmatch("%S+") do
    extension_styles[extension] = style
  end
end

file_type("", 34, "lua")
file_type("", 32, "py pyi pyw")
file_type("", 33, "js jsx mjs cjs")
file_type("", 34, "ts tsx mts cts")
file_type("", 31, "swift")
file_type("", 31, "rs")
file_type("", 36, "go")
file_type("", 31, "java")
file_type("", 34, "c h")
file_type("", 35, "cc cpp cxx hh hpp hxx")
file_type("", 35, "cs")
file_type("", 31, "rb")
file_type("", 35, "php")
file_type("", 33, "zig")
file_type("", 35, "ex exs")
file_type("", 32, "sh bash zsh fish")
file_type("", 31, "html htm")
file_type("", 36, "css scss sass less")
file_type("", 33, "json jsonc")
file_type(config.icon, config.color, "yaml yml toml ini conf cfg")
file_type(lock.icon, lock.color, "lock")
file_type("", 36, "sql db sqlite sqlite3")
file_type("", 35, "md markdown mdx")
file_type("", 31, "pdf")
file_type("", 34, "doc docx odt")
file_type("", 32, "csv tsv xls xlsx ods")
file_type("", 31, "ppt pptx odp")
file_type("", 35, "png jpg jpeg gif svg webp avif ico heic tiff")
file_type("", 36, "mp3 wav flac m4a ogg")
file_type("", 35, "mp4 mov mkv webm avi")
file_type("", 33, "zip tar gz bz2 xz tgz 7z rar")
file_type("", 36, "ttf otf woff woff2")

local function entry_style(entry)
  if not entry.file then return folder end
  local name = entry.name:lower()
  local extension = name:match("%.([^.]+)$")
  return named_styles[name] or extension_styles[extension] or generic
end

local function stty(script, argument)
  local command = { "sh", "-c", script }
  if argument then command[4], command[5] = "stty", argument end
  local result, err = rex.exec(command)
  if not result then return nil, err end
  if not result.ok then return nil, result.stderr end
  return result.stdout
end

local function join(directory, name)
  return directory:gsub("/$", "") .. "/" .. name
end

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

local function list_height(rows, footer_rows)
  local available = rows - footer_rows - 1
  if available >= 2 then return available - 1 end
  return math.max(0, available)
end

local function path_label(path, home)
  if home and home ~= "" then
    if path == home then return "~/" end
    if path:sub(1, #home + 1) == home .. "/" then return "~" .. path:sub(#home + 1) end
  end
  return path
end

local move_hint, tree_hint = ui.move_hint, ui.tree_hint
local open_hint = { "↵", "Open", 32 }
local edit_hint = { "⌃E", "Edit", 32 }
local root_hint = { "⌃↵", "Root", 35 }
local close_hint = { "⌃Q", "Close", 31 }
local keys_hint = ui.keys_hint
local browse_hints = {
  keys_hint, move_hint, tree_hint, open_hint, edit_hint, root_hint, { "⌫", "Up", 33 }, { "⌃G", "Source", 35 },
  { "⌃R", "Refresh", 34 }, close_hint,
}
local search_hints = {
  keys_hint, move_hint, tree_hint, open_hint, edit_hint, root_hint, { "⌫", "Delete", 33 }, { "⎋", "Clear", 35 }, close_hint,
}
local guide_hints = { { "F1/⎋", "Back", 35 }, { "↑↓", "Scroll", 36 } }

local shortcuts = {
  { "↑ / ↓", "Move selection" },
  { "← / →", "Collapse or expand a folder, or move to its parent or first child" },
  { "PgUp / PgDn · ⌘↑ / ⌘↓", "Move selection by a page" },
  { "Home / End · ⌘← / ⌘→", "Select the first or last entry" },
  { "⌃A", "Select the first entry" },
  { "Enter", "Toggle a folder or preview a file in Leaf" },
  { "⌃Enter", "Make the selected folder the browser root" },
  { "⌃E", "Edit the selected file in $EDITOR" },
  { "⌫ Backspace", "Go up a directory, or delete a character while filtering" },
  { "Typing", "Fuzzy-filter filenames" },
  { "Esc", "Clear the filter or leave this guide" },
  { "⌃G", "Jump to the source terminal's directory" },
  { "⌃R", "Refresh the tree" },
  { "⌃Q / ⌃C", "Close the Files pane" },
  { "⌃Space then f", "Toggle Files in the current tab" },
  { "F1", "Toggle this shortcut guide" },
  { "Click", "Select a row" },
  { "Double-click", "Same as Enter" },
  { "Mouse wheel", "Scroll without moving the selection" },
}

local keys = {
  ["\3"] = "quit", ["\17"] = "quit",
  ["\7"] = "source", ["\18"] = "refresh",
  ["\8"] = "backspace", ["\127"] = "backspace",
  ["\r"] = "open", ["\n"] = "open",
  ["[13u"] = "open", ["[13;5u"] = "root", ["[27u"] = "escape", ["[127u"] = "backspace",
  ["[99;5u"] = "quit", ["[113;5u"] = "quit", ["[103;5u"] = "source", ["[114;5u"] = "refresh",
  ["[A"] = "up", ["OA"] = "up", ["[B"] = "down", ["OB"] = "down",
  ["[C"] = "right", ["OC"] = "right", ["[D"] = "left", ["OD"] = "left",
  ["[5~"] = "page_up", ["[6~"] = "page_down",
  ["[H"] = "first", ["OH"] = "first", ["[F"] = "last", ["OF"] = "last",
  ["[1;9A"] = "page_up", ["[1;9B"] = "page_down",
  ["[1;9D"] = "first", ["[1;9C"] = "last",
  ["\1"] = "first", ["[97;5u"] = "first", ["\5"] = "edit", ["[101;5u"] = "edit",
  ["OP"] = "help", ["[P"] = "help", ["[11~"] = "help", ["[57364u"] = "help",
}

local editor_launcher = [[
if [ -z "$EDITOR" ]; then
  printf '%s\n' 'Set EDITOR to edit files.' >&2
  exit 1
fi
exec sh -c 'exec '"$EDITOR"' "$1"' rex-files-editor "$1"
]]

local pending_input
local function read_input()
  local first = pending_input or io.read(1)
  pending_input = nil
  if not first then return "idle" end

  if first == esc then
    local sequence = io.read(1)
    if sequence ~= "[" and sequence ~= "O" then
      pending_input = sequence
      return "escape"
    end
    for _ = 1, 32 do
      local byte = io.read(1)
      if not byte then return end
      sequence = sequence .. byte
      if byte:match("[@-~]") then
        local button, row = sequence:match("^%[<(%d+);%d+;(%d+)M$")
        if button == "0" then return "click", tonumber(row) end
        if button == "64" then return "wheel_up" end
        if button == "65" then return "wheel_down" end
        return keys[sequence]
      end
    end
    return
  end

  if keys[first] then return keys[first] end
  local lead = first:byte()
  if lead >= 32 and lead < 127 then return "text", first end
  if lead < 194 or lead > 244 then return end
  local remaining = lead < 224 and 1 or (lead < 240 and 2 or 3)
  local text = first
  for _ = 1, remaining do
    local byte = io.read(1)
    if not byte or not byte:match("[\128-\191]") then
      pending_input = byte
      return
    end
    text = text .. byte
  end
  return "text", text
end

local function browse()
  local path, home, root, shown, truncated
  local expanded = {}
  local query
  local selected, top = 1, 1
  local follow_selection = true
  local last_click
  local message
  local rendered_rows = {}
  local clear_line = esc .. "[2K"
  local showing_help, help_top = false, 1
  local visible_rows = 0

  local function move_selection(index)
    selected = math.max(1, math.min(index, #shown))
    follow_selection = true
  end

  local function scroll(delta)
    top = top + delta
    follow_selection = false
  end

  local function listing(path_request, block)
    local result, err = rex.block.call(terminal, "list_dir", {
      block_id = block or rex.block_id,
      path = path_request,
      files = true,
    })
    if not result or result.status ~= "ok" then
      message = "Cannot read directory: " .. (err or result.status)
      return nil
    end

    result.entries = result.entries or {}
    local base = path_request == "" and result.path or path_request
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
      for letter in needle:gmatch(utf8_char) do letters[#letters + 1] = letter end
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
    message = nil
    if not refresh then
      expanded, query, top = {}, nil, 1
    end
    filter(select_path, refresh)
    return true
  end

  local function open_file_pane(file, label, command, interactive)
    local blocks = rex.session.list_blocks{}
    local anchor = rex.block_id
    for _, block in ipairs(blocks and blocks.blocks or {}) do
      if block.block_id == source_block and block.placement == "placed" then
        anchor = source_block
        break
      end
    end
    local directory = file:match("^(.*)/[^/]+$") or path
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
    if err then message = "Cannot open pane: " .. err end
  end

  local function preview(file)
    local leaf = rex.exec{ "sh", "-c", "command -v leaf" }
    if not leaf or not leaf.ok then
      message = "Install Leaf on this host to preview files"
      return
    end
    open_file_pane(file, "media-file", { "leaf", "open", file })
  end

  local function edit(file)
    -- The interactive login shell loads EDITOR from the host's shell configuration.
    open_file_pane(file, "Editor", { "sh", "-c", editor_launcher, "rex-files", file }, true)
  end

  local function file_frame(columns, available)
    if available > 0 then
      if follow_selection then
        if selected < top then top = selected end
        if selected >= top + available then top = selected - available + 1 end
      end
      top = math.max(1, math.min(top, #shown - available + 1))
    end

    local frame = {}
    local path_width = columns
    local search_box = ""
    if query and columns >= 8 then
      local search_icon = show_icons and "" or "⌕"
      local term = fit_tail(query, math.min(28, math.floor(columns / 2) - 4))
      local search = " " .. search_icon .. " " .. term .. " "
      local column = math.max(1, columns - width(search) + 1)
      search_box = go_to(1, column) .. paint("7;36", search)
      path_width = column - 2
    end
    local root_icon = show_icons and path_width >= 4 and (folder_open .. " ") or ""
    frame[1] = paint("36", root_icon)
      .. paint("1", fit_tail(display(path_label(path, home)), path_width - width(root_icon)))
      .. search_box

    if #shown == 0 and available > 0 then
      frame[2] = paint("90", ui.fit_head(query and "(no matches)" or "(empty directory)", columns))
    end
    for i = top, math.min(#shown, top + available - 1) do
      local row = shown[i]
      local entry = row.entry
      local style = entry_style(entry)
      local hidden = entry.name:sub(1, 1) == "."
      local is_selected = i == selected
      local background = is_selected and ui.selection.background or nil
      local is_open = not entry.file and expanded[entry.path]
      local name_style = is_selected and ui.selection.text or (hidden and "90" or (entry.file and "39" or "36"))
      local guide_style = is_selected and "37" or "90"
      local icon_style = hidden and guide_style or tostring(style.color)
      local icon = show_icons and columns >= 7 and ((is_open and folder_open or style.icon) .. " ") or ""
      local marker = is_selected and paint(ui.selection.marker, "❯", background) or " "
      local branch = columns >= 4 and (entry.file and "  " or (is_open and folder_open_mark or folder_closed_mark) .. " ") or ""
      local room = columns - 1 - width(branch) - width(icon)
      local guide = fit_tail(row.guide, room - 3)
      room = room - width(guide)
      local suffix = room >= 2 and not entry.file and "/" or ""
      local link = entry.symlink and room - #suffix >= 4 and " ↗" or ""
      local label = ui.fit_head(entry.label, room - #suffix - width(link))
      local name = paint(name_style, label, background)
      if row.matches then
        local parts, cursor = {}, 1
        local match_end = label == entry.label and #label or math.max(0, #label - #"…")
        for _, span in ipairs(row.matches) do
          if span[1] > match_end then break end
          local last = math.min(span[2], match_end)
          parts[#parts + 1] = paint(name_style, label:sub(cursor, span[1] - 1), background)
          parts[#parts + 1] = paint("1;4;93", label:sub(span[1], last), background)
          cursor = last + 1
        end
        parts[#parts + 1] = paint(name_style, label:sub(cursor), background)
        name = table.concat(parts)
      end
      local fill = background and (esc .. "[" .. background .. "m" .. clear_line) or ""
      frame[i - top + 2] = fill .. marker .. paint(guide_style, guide .. branch, background)
        .. paint(icon_style, icon, background) .. name .. paint(name_style, suffix, background)
        .. paint("35", link, background) .. esc .. "[0m"
    end

    return frame
  end

  local function help_frame(columns, available, lines)
    local frame = { paint("1", fit_tail("Keyboard shortcuts", columns)) }
    for i = help_top, math.min(#lines, help_top + available - 1) do
      frame[i - help_top + 2] = lines[i]
    end
    return frame
  end

  local function draw(rows, columns)
    local guide = showing_help and ui.shortcuts(columns, shortcuts)
    local hints = showing_help and guide_hints or (query and search_hints or browse_hints)
    local count = (#shown == 0 and "0" or selected) .. "/" .. #shown .. (truncated and "+" or "")
    local count_width = 2 * #tostring(guide and #guide or #shown) + 1
    if not showing_help and truncated then count_width = count_width + 1 end
    local footer = {}
    if rows >= 2 then
      footer = ui.footer(columns, {
        hints = hints,
        count_width = count_width,
        message = not showing_help and message,
        wrap = rows >= 4,
      })
    end
    visible_rows = list_height(rows, #footer)
    if guide then
      help_top = math.max(1, math.min(help_top, #guide - math.max(1, visible_rows) + 1))
      count = help_top .. "/" .. #guide
    end
    local frame = guide and help_frame(columns, visible_rows, guide) or file_frame(columns, visible_rows)
    ui.place_footer(frame, rows, columns, footer, count, rows - #footer > visible_rows + 1)
    ui.render(frame, rendered_rows, rows)
  end

  if not load("", nil, source_block) and not load("") then error(message, 0) end

  local rows, columns, checked_at
  local dirty = true
  local help_scroll = { up = -1, down = 1, wheel_up = -3, wheel_down = 3 }

  while true do
    local now = os.time()
    if now ~= checked_at then
      local size = rex.block.call(terminal, "size")
      local new_rows, new_columns = 24, 80
      if size and size.rows > 0 and size.columns > 0 then
        new_rows, new_columns = size.rows, size.columns
      end
      if new_rows ~= rows or new_columns ~= columns then
        rendered_rows = {}
        dirty = true
      end
      rows, columns, checked_at = new_rows, new_columns, now
    end
    if dirty then draw(rows, columns) end
    dirty = false

    local action, value = read_input()
    if action == "idle" then
      -- VTIME in raw mode is one tenth of a second with no input.
      if last_click then
        last_click.idle_ticks = last_click.idle_ticks + 1
        if last_click.idle_ticks >= 4 then last_click = nil end
      end
    elseif action == "help" or (showing_help and action == "escape") then
      showing_help, help_top, last_click = not showing_help, 1, nil
      dirty = true
    elseif showing_help and action ~= "quit" then
      local delta = help_scroll[action]
      local page = math.max(1, visible_rows)
      if action == "page_up" then delta = -page end
      if action == "page_down" then delta = page end
      if action == "first" then help_top = 1 end
      if action == "last" then help_top = math.huge end
      if delta then help_top = help_top + delta end
      dirty = delta ~= nil or action == "first" or action == "last"
    elseif action then
      message = nil
      dirty = true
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
      local page = math.max(1, height)
      if action == "quit" then
        return
      elseif action == "down" then
        move_selection(selected + 1)
      elseif action == "up" then
        move_selection(selected - 1)
      elseif action == "page_down" then
        top = top + page
        move_selection(selected + page)
      elseif action == "page_up" then
        top = top - page
        move_selection(selected - page)
      elseif action == "first" then
        move_selection(1)
      elseif action == "last" then
        move_selection(#shown)
      elseif action == "wheel_up" then
        scroll(-3)
      elseif action == "wheel_down" then
        scroll(3)
      elseif action == "text" then
        query = (query or "") .. display(value)
        filter(target)
      elseif action == "escape" and query then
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
        edit(target)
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
          preview(target)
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
        dirty = false
      end
    end
  end
end

local saved = assert(stty("stty -g < /dev/tty")):gsub("%s+$", "")
assert(stty("stty raw -echo min 0 time 1 < /dev/tty"))
io.write(esc .. "[?1049h" .. esc .. "[>1u" .. esc .. "[?25l" .. esc .. "[?7l" .. esc .. "[?1000h" .. esc .. "[?1006h")
io.write(esc .. "]7501;id=files-view:state=idle:app=rex-files\7")
local ok, err = pcall(browse)
io.write(esc .. "[0m" .. esc .. "[?1006l" .. esc .. "[?1000l" .. esc .. "[?7h" .. esc .. "[?25h" .. esc .. "[<u" .. esc .. "[?1049l")
io.flush()
stty('stty "$1" < /dev/tty', saved)
if not ok then error(err, 0) end
