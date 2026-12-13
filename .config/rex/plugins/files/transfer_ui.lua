local M = {}

-- Match the Files directory header. Extend the suffix only when two panes
-- on this page would otherwise have the same visible ID.
local function pane_ids(targets)
  local counts, ids = {}, {}
  for _, pane in ipairs(targets) do
    local id = pane.id:gsub("^block:", "")
    for n = math.min(8, #id), #id do
      local suffix = id:sub(-n)
      counts[suffix] = (counts[suffix] or 0) + 1
    end
  end
  for _, pane in ipairs(targets) do
    local id = pane.id:gsub("^block:", "")
    local n = math.min(8, #id)
    while n < #id and counts[id:sub(-n)] > 1 do n = n + 1 end
    ids[pane.id] = "#" .. id:sub(-n)
  end
  return ids
end

local function host_name(loc) return loc.host or "Local" end
local function host_icon(loc) return loc.host and "" or "" end
local function host_style(loc) return loc.host and "special" or "accent" end

function M.new(ui, fs, icons)
  local transfer = {}
  local picked_ids = setmetatable({}, { __mode = "k" })

  -- Only shorten the exact native label produced by directory_panes.publish.
  local function pane_name(pane)
    local directory = ui.fit_head(ui.display(pane.loc.path:match("[^/]+$") or "/"), 32)
    if pane.label == "📁 Files · " .. directory .. " · " .. pane.id:sub(-8) then return directory end
    return pane.label or ""
  end

  -- Plain names stay readable. Escape control bytes and invalid UTF-8 with
  -- the filesystem's reversible URI format before handing text to a widget.
  local function path_text(loc)
    if ui.display(loc.path) ~= loc.path then return fs.format(loc) end
    return loc.path
  end

  local function relative(loc, base)
    local prefix = base.path:gsub("/+$", "") .. "/"
    if loc.host == base.host and loc.path:sub(1, #prefix) == prefix and #loc.path > #prefix then
      local name = loc.path:sub(#prefix + 1)
      if ui.display(name) == name then return name end
    end
    return fs.format(loc)
  end

  -- here = { window_id, session_id } of the pane asking. Nearer panes first.
  local function where(pane, here)
    if here and pane.window_id and pane.window_id == here.window_id then return "This tab", 1 end
    if here and pane.session_id and pane.session_id == here.session_id then return "This session", 2 end
    return pane.session_name or "Other session", 3
  end

  function transfer.pick(app, title, targets, on_pick, on_new, here)
    local ids = pane_ids(targets)
    picked_ids[app] = nil
    if #targets == 0 then return on_new() end
    local ordered = {}
    for i, pane in ipairs(targets) do ordered[i] = pane end
    table.sort(ordered, function(a, b)
      local _, ra = where(a, here)
      local _, rb = where(b, here)
      if ra ~= rb then return ra < rb end
      return (a.loc.path or "") < (b.loc.path or "")
    end)
    targets = ordered
    local columns = {
      { title = "Directory", min = 6, tail = true, style = "title", value = function(pane) return path_text(pane.loc) end },
      { title = "Host", min = 5, fit = 22, value = function(pane)
        return (icons ~= false and host_icon(pane.loc) .. " " or "") .. host_name(pane.loc)
      end, style = function(pane) return host_style(pane.loc) end },
      { title = "Block", min = 9, fit = 37, style = "info", value = function(pane) return ids[pane.id] end },
      { title = "Where", min = 4, fit = 30, value = function(pane)
        -- A custom pane name leads; the default one only repeats the folder.
        local name, directory = pane_name(pane), ui.display(pane.loc.path:match("[^/]+$") or "/")
        local place = where(pane, here)
        if name ~= "" and name ~= directory then return name .. " · " .. place end
        return place
      end,
        style = function(pane) return select(2, where(pane, here)) == 1 and "success" or "muted" end },
    }
    local panes = ui.table{
      items = targets, columns = columns, center_empty = true, open_on_click = true,
      search_text = function(pane)
        return table.concat({ pane.id, ids[pane.id], pane.label, host_name(pane.loc),
          pane.loc.path, fs.format(pane.loc), (where(pane, here)) }, " ")
      end,
      on_open = function(_, pane)
        picked_ids[app] = { [pane.id] = ids[pane.id] }
        app:pop()
        on_pick(pane)
      end,
    }
    local heading = ui.status{ segments = { { text = title } }, icons = icons }
    local new_pane = ui.button{ label = "Open &new Files pane", width = 23,
      on_press = function() app:pop() on_new() end }
    return app:push(ui.app{
      body = ui.column{
        heading, ui.rule(), panes,
        ui.row{ height = 1, new_pane },
      },
      search = panes, icons = icons, focus = panes,
      on_key = function(page, key)
        if key == "down" and page.focus == panes and panes.index >= #panes.rows then
          page.focus = new_pane
          return true
        elseif key == "up" and page.focus == new_pane and #panes.rows > 0 then
          page.focus = panes
          panes:select(#panes.rows)
          return true
        end
      end,
      on_layout = function(page, w, h)
        columns[2].fit, columns[4].fit = math.min(22, math.floor(w / 4)), math.min(30, math.floor(w / 4))
        heading.hidden, page.body[2].hidden = h < 4, h < 6
      end,
      hints = { { "↵", "Choose", "success", action = "open" }, { "Tab", "Switch", "accent" },
        { "Esc", "Back", "muted", action = "quit" } },
    })
  end

  -- Keep identification and location aligned across both endpoints. In a
  -- narrow pane the address moves to its own line, with the same left inset.
  local function endpoints(source, destination, themed_icons, picked)
    local ids = pane_ids({source, destination})
    -- Another destination in the picker may have required a longer suffix.
    local caption = picked and picked[destination.id]
    if caption and #caption > #ids[destination.id] then ids[destination.id] = caption end
    local lines = { ui.status{}, ui.status{}, ui.status{}, ui.status{} }
    local group = ui.column(lines)
    local function layout(w, h)
      local split = w < 66 and h >= 8
      local names = math.max(ui.width(ui.text(pane_name(source))), ui.width(ui.text(pane_name(destination))))
      local hosts = math.max(ui.width(host_name(source.loc)), ui.width(host_name(destination.loc)))
      group.height = split and 4 or 2
      for i, pane in ipairs({source, destination}) do
        local loc, head, address = pane.loc, lines[2 * i - 1], lines[2 * i]
        local role = i == 1 and "From  " or "To    "
        local id = ids[pane.id]
        local label_width = split and math.max(1, w - 7 - ui.width(id)) or math.min(names, 22, math.floor(w / 5))
        local header = { { role, "muted" }, { id .. " ", "info" },
          { ui.fit_head(ui.text(pane_name(pane)), label_width, not split), "title" } }
        head.left, address.hidden = header, not split
        local row = split and { "      " } or header
        if not split then row[#row + 1] = "  " end
        local symbol = themed_icons and host_icon(loc) .. " " or ""
        local host_width = math.min(hosts + ui.width(symbol), math.max(5, math.floor(w / 3)))
        local host = ui.fit_head(symbol .. host_name(loc), host_width, true)
        row[#row + 1] = { host .. " ", host_style(loc) }
        row[#row + 1] = { ui.fit_tail(path_text(loc), w - ui.measure(row)), "text" }
        if split then address.left = row end
      end
    end
    return group, layout
  end

  function transfer.confirm(app, spec, accept)
    local title, jobs = spec.title, spec.jobs
    local themed_icons = spec.icons
    if themed_icons == nil then themed_icons = icons end
    themed_icons = themed_icons ~= false
    local replace = title == "Replace"
    local peers, layout_peers = endpoints(spec.source, spec.destination, themed_icons, picked_ids[app])
    local rows = {}
    for i, job in ipairs(jobs) do
      local source, dest = relative(job.from, spec.source.loc), relative(job.to, spec.destination.loc)
      local suffix = job.directory and "/" or ""
      rows[i] = { id = i, job = job, name = source .. suffix, renamed = dest ~= source and dest .. suffix or nil,
        file_style = ui.file_style{ name = source, file = not job.directory } }
    end

    local function exact_paths(_, item)
      local paragraphs = {
        {{"Source  ", "heading"}, {host_name(item.job.from), host_style(item.job.from)}}, path_text(item.job.from), "",
        {{"Destination  ", "heading"}, {host_name(item.job.to), host_style(item.job.to)}}, path_text(item.job.to),
      }
      local reader = ui.rich_text{ paragraphs = paragraphs }
      app:push(ui.app{
        body = ui.column{ ui.section{ title = title .. " paths", detail = item.id .. "/" .. #jobs }, reader },
        focus = reader, selection_value = function() return fs.format(item.job.to) end,
        shortcuts = ui.reader_shortcuts{title = "Transfer paths"}, hints = { ui.select_hint, ui.close_hint },
      })
    end

    local function split_name(item, w)
      local icon_width = themed_icons and ui.width(item.file_style.icon) + 1 or 0
      return item.renamed and icon_width + ui.width(item.name) + 3 + ui.width(item.renamed) > w
    end
    local items = ui.records{
      items = rows, on_open = exact_paths, wheel_select = true,
      render = function(item, w, selected)
        local parts = {}
        if themed_icons then parts[#parts + 1] = {item.file_style.icon .. " ", item.file_style.color} end
        parts[#parts + 1] = {ui.fit_tail(item.name, w - ui.measure(parts)), selected and "selected" or "text"}
        if split_name(item, w) then
          return {parts, {{"→ ", "muted"}, {ui.fit_tail(item.renamed, w - 2), "accent"}}}
        elseif item.renamed then
          parts[#parts + 1] = {" → ", "muted"}
          parts[#parts + 1] = {item.renamed, "accent"}
        end
        return {parts}
      end,
    }

    local cancel = ui.button{ label = "&Cancel", width = 10, on_press = function() app:pop() end }
    local commit = ui.button{ label = title == "Copy" and "C&opy" or "&" .. title,
      width = ui.width(title) + 4, style = replace and "danger" or "success", disabled = #jobs == 0,
      on_press = function() app:pop() accept() end }
    local heading = ui.section{ title = title .. " " .. #jobs .. (#jobs == 1 and " item" or " items") }
    local manifest = ui.section{ title = "Items" }
    local warning = ui.label{ text = "Overwrites existing files or links.", style = "warning", hidden = not replace }
    return app:push(ui.app{
      body = ui.column{ heading, peers, warning, manifest, items, ui.row{height = 1, gap = 1, cancel, commit} },
      focus = cancel,
      hints = function(page)
        if page.height >= 10 then return { { "↑↓", "Review", "accent" }, { "Tab", "Choose", "accent" },
          { "Esc", "Cancel", "muted", action = "quit" } } end
      end,
      on_layout = function(page, w, h)
        warning.hidden = not replace or h < 6
        layout_peers(w, h - (warning.hidden and 0 or 1))
        heading.hidden, peers.hidden = h < 5, h < 4
        manifest.hidden, items.hidden = h < 7, h < 2
        local hint = page.focus == items and "Enter for paths" or "↑↓ to review"
        manifest.detail = #jobs > 1 and items:counter() .. " · " .. hint or hint
        local fixed = 1 + (heading.hidden and 0 or 1) + (peers.hidden and 0 or peers.height)
          + (warning.hidden and 0 or 1) + (manifest.hidden and 0 or 1)
        local available = math.max(1, math.min(10, h - fixed))
        local count = 0
        for _, item in ipairs(rows) do
          count = count + (split_name(item, w - 2) and 2 or 1)
          if count >= available then break end
        end
        items.height = math.max(1, math.min(count, available))
      end,
      on_key = function(page, key)
        if key == "left" or key == "right" then
          page.focus = page.focus == cancel and not commit.disabled and commit or cancel
          return true
        end
        if key == "up" or key == "down" or key == "first" or key == "last"
          or key == "page_up" or key == "page_down" then
          page.focus = items
          return items:handle(key)
        end
      end,
    })
  end
  return transfer
end

return M
