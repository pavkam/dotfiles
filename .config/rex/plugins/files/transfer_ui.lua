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
local function host_style(loc) return loc.host and "special" or "accent" end

function M.new(ui, fs, icons)
  local G = ui.glyphs
  local function host_icon(loc) return loc.host and G.host or G.desktop end
  local transfer = {}
  -- The caption of the pane that was picked last, and the viewer it was picked in.
  local captions, picked_in
  local function picked_ids(app) return picked_in == app and captions or nil end

  -- What a page shows is read when it opens and when somebody asks. No answer
  -- outlives its page.
  local function query(name, loc, fetch)
    return { key = { "files", name, loc.host or "", loc.path or "" }, stale = math.huge, keep = 0, fetch = fetch,
      recover = function() end }
  end
  -- Says why the rows below are old, after a read that failed.
  local function stale_notice(failure)
    return ui.status{ hidden = true, left = function()
      return { { G.alert + "Not up to date" + G.sep + ui.readable_error(failure() or ""), "warning" } }
    end }
  end
  -- In place of rows that were never read.
  local function no_rows(state)
    if state.fetching or not state.error then return "Loading…" end
    return { title = ui.readable_error(state.error), key = "Ctrl+R", hint = "Retry" }
  end

  -- Only shorten the exact native label produced by directory_panes.publish.
  local function pane_name(pane)
    local directory = ui.fit_head(ui.display(pane.loc.path:match("[^/]+$") or "/"), 32)
    if pane.label == G.folder_closed + "Files" + G.sep + directory + G.sep + pane.id:sub(-8) then return directory end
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

  -- load(exec) returns { panes =, own = the pane asking }, or nil and a reason. The
  -- picker is there at once. on_pick(pane, exec, close, own) looks at the choice
  -- again and closes the picker, which until then takes the keys. on_new(panes)
  -- gets those that are known by then.
  function transfer.pick(app, title, load, on_pick, on_new, path_label)
    local ids, here, picker, known = {}, nil, nil, nil
    local answered, failure = false, nil
    captions, picked_in = nil, nil
    local columns = {
      { title = "Directory", min = 6, tail = true, style = "title", value = function(pane) return path_text(pane.loc) end },
      { title = "Host", min = 5, fit = 22, value = function(pane)
        return icons ~= false and host_icon(pane.loc) + host_name(pane.loc) or host_name(pane.loc)
      end, style = function(pane) return host_style(pane.loc) end },
      { title = "Block", min = 9, fit = 37, style = "info", value = function(pane) return ids[pane.id] end },
      { title = "Where", min = 4, fit = 30, value = function(pane)
        -- A custom pane name leads; the default one only repeats the folder.
        local name, directory = pane_name(pane), ui.display(pane.loc.path:match("[^/]+$") or "/")
        local place = where(pane, here)
        if name ~= "" and name ~= directory then return name + G.sep + place end
        return place
      end,
        style = function(pane) return select(2, where(pane, here)) == 1 and "success" or "muted" end },
    }
    local panes = ui.table{
      items = {}, columns = columns, center_empty = true, open_on_click = true,
      search_text = function(pane)
        return table.concat({ pane.id, ids[pane.id], pane.label, host_name(pane.loc),
          pane.loc.path, fs.format(pane.loc), (where(pane, here)) }, " ")
      end,
      on_open = function(_, pane)
        captions, picked_in = { [pane.id] = ids[pane.id] }, app
        picker:effect("choice", function(exec) on_pick(pane, exec, function() app:pop() end, here) end)
      end,
    }
    local heading = ui.status{ segments = { { text = title } }, icons = icons }
    local stale = stale_notice(function() return failure end)
    local function open_new()
      app:pop()
      return on_new(known and known.panes or {})
    end
    local new_pane = ui.button{ label = path_label or "Open &new Files pane", width = path_label and 14 or 23,
      on_press = open_new }
    picker = ui.app{
      host = app.host,
      body = ui.column{
        heading, ui.rule(), stale, panes,
        ui.row{ height = 1, new_pane },
      },
      search = panes, icons = icons, focus = panes,
      on_key = function(page, key, letter)
        if key == "accelerator" and letter == "n" then new_pane.on_press() return true end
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
        stale.hidden = not (known and failure) or h < 3
        if not known then panes.empty = no_rows(page:observed("panes")) end
      end,
      hints = { { tostring(G.key_enter), "Choose", "success", action = "open" },
        { "Esc", "Back", "muted", action = "quit" } },
    }
    app:push(picker)
    picker:observe("panes", query("panes", {}, load), function(answer, result)
      local first = not answered
      answered, failure = true, result.error
      if not answer or failure then return end
      known = answer
      -- Only the first answer goes on by itself, and only from the page that asked.
      if first and #answer.panes == 0 and panes.query == ""
        and app.pages[#app.pages] == picker and #picker.pages == 0 then return open_new() end
      here, ids, panes.empty = answer.own, pane_ids(answer.panes), "No other Files panes"
      local ordered = {}
      for i, pane in ipairs(answer.panes) do ordered[i] = pane end
      table.sort(ordered, function(a, b)
        local _, ra = where(a, here)
        local _, rb = where(b, here)
        if ra ~= rb then return ra < rb end
        return (a.loc.path or "") < (b.loc.path or "")
      end)
      panes:set_items(ordered)
    end)
    return picker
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
        local role = i == 1 and G.arrow_ne + "From" or G.arrow_se + "To"
        local id = pane.custom and "" or ids[pane.id]
        local label_width = split and math.max(1, w - 7 - ui.width(id)) or math.min(names, 22, math.floor(w / 5))
        local header = { { role, "muted", width = 8 }, { id .. " ", "info" } }
        header[3] = split and { ui.fit_head(ui.text(pane_name(pane)), label_width), "title" }
          or { pane_name(pane), "title", width = label_width }
        head.left, address.hidden = header, not split
        local row = split and { { "", width = 8 } } or header
        if not split then row[#row + 1] = { "", width = 2 } end
        local symbol = themed_icons and host_icon(loc):pad() or ""
        local host_width = math.min(hosts + ui.width(symbol), math.max(5, math.floor(w / 3)))
        row[#row + 1] = { symbol .. host_name(loc), host_style(loc), width = host_width }
        row[#row + 1] = " "
        row[#row + 1] = { ui.fit_tail(path_text(loc), w - ui.measure(row)), "text" }
        if split then address.left = row end
      end
    end
    return group, layout
  end

  -- Marks can be several levels below the open pane. Collapse only complete
  -- shared directories, keeping each item's remaining path unambiguous.
  local function copy_root(base, jobs)
    if #jobs == 0 then return base end
    local prefix = base.path:gsub("/+$", "") .. "/"
    local common = jobs[1].from.path:match("^.*/")
    for _, job in ipairs(jobs) do
      local loc = job.from
      if loc.host ~= base.host or loc.path:sub(1, #prefix) ~= prefix then return base end
      while #common > #prefix and loc.path:sub(1, #common) ~= common do
        common = common:sub(1, -2):match("^.*/")
      end
      if #common <= #prefix then return base end
    end
    return { host = base.host, path = common:sub(1, -2) }
  end

  function transfer.prompt(app, spec, run)
    local root = copy_root(spec.source.loc, spec.jobs)
    local items = {}
    for i, job in ipairs(spec.jobs) do
      items[i] = { id = i, job = job, name = relative(job.from, root), directory = job.directory,
        note = spec.note and function() return spec.note(job) end }
    end
    local src = fs.format(root)
    local home = not root.host and os.getenv("HOME")
    if home and (src == home or src:sub(1, #home + 1) == home .. "/") then src = "~" .. src:sub(#home + 1) end
    local from, to
    if spec.destination then
      local ids = pane_ids({ spec.source, spec.destination })
      local dest = spec.destination
      local caption = picked_ids(app) and picked_ids(app)[dest.id]
      from = { { ids[spec.source.id], "info" } }
      to = { { icons ~= false and host_icon(dest.loc):pad() or "", host_style(dest.loc) },
        { caption and #caption > #ids[dest.id] and caption or ids[dest.id], "info" } }
    end
    return ui.transfer_dialog(app, {
      title = spec.title or (spec.move and "Move files" or "Copy files"), verb = spec.move and "&Move" or "C&opy",
      source = src, source_detail = from, items = items, inspect = spec.inspect, icons = icons,
      detail = to, read_only = spec.destination ~= nil,
      value = spec.destination and fs.format(spec.destination.loc) or spec.value,
      complete = spec.complete, run = run, check = spec.check,
    })
  end

  -- run(work) does the job in the dialog. spec.check(exec) looks at the items
  -- first, spec.note(job) returns what it found and its style.
  function transfer.confirm(app, spec, run)
    local title, jobs = spec.title, spec.jobs
    local themed_icons = spec.icons
    if themed_icons == nil then themed_icons = icons end
    themed_icons = themed_icons ~= false
    local replace, removing = title == "Replace", title == "Delete"
    local danger = replace or removing
    local peers, layout_peers
    if removing then
      peers = ui.label{ text = path_text(spec.source.loc), style = "muted", height = 1 }
    elseif title ~= "Copy" and title ~= "Move" then
      local destination = spec.destination
      -- The archive prompt accepts a different host or directory from the picked pane.
      if (title == "Archive" or spec.members) and jobs[1] then
        local target = jobs[1].to
        local parent = target.path:match("^(.*)/[^/]+$")
        if not parent or parent == "" then parent = "/" end
        if target.host ~= destination.loc.host or parent ~= destination.loc.path then
          destination = { id = destination.id, custom = true, label = "Custom path",
            loc = { host = target.host, path = parent } }
        end
      end
      peers, layout_peers = endpoints(spec.source, destination, themed_icons, picked_ids(app))
    end
    -- Inspect one folder at a time. Include dotfiles and never follow symlinks.
    -- These rows are read-only and cannot change the pending set of roots.
    local function inspect(loc, directory)
      local view, failure, known
      local address = ui.label{ text = fs.format(loc), style = "muted", hidden = not directory }
      local stale = stale_notice(function() return failure end)
      if directory then
        view = ui.list{
          items = {}, id_of = function(e) return e.path end,
          format = function(e) return ui.display(e.name) .. (e.kind == "directory" and "/" or "") end,
          on_open = function(_, e) inspect({ host = loc.host, path = e.path }, e.kind == "directory") end,
        }
      else
        view = ui.rich_text{ paragraphs = { fs.format(loc) } }
      end
      local page = ui.app{
        host = app.host, body = ui.column{ ui.section{ title = directory and "Folder contents" or "Delete path" },
          address, stale, view },
        focus = view,
        on_layout = directory and function(self, _, h)
          stale.hidden = not (known and failure) or h < 3
          address.hidden = not stale.hidden and h < 5
          view.empty = known and "Empty folder" or no_rows(self:observed("contents"))
        end or nil,
        selection_value = function()
          local entry = directory and view:current()
          return fs.format(entry and { host = loc.host, path = entry.path } or loc)
        end,
        hints = directory and { { tostring(G.key_enter), "Inspect", action = "open" }, ui.close_hint } or { ui.close_hint },
      }
      app:push(page)
      if directory then
        page:observe("contents", query("contents", loc, function(exec) return fs.list(loc, exec) end),
          function(entries, result)
            failure = result.error
            if not entries or failure then return end
            known = true
            view:set_items(entries)
          end)
      end
    end
    local function exact_paths(_, item)
      if removing then return inspect(item.job.from, item.job.directory) end
      local paragraphs = ui.detail_document{ sections = {
        { title = {{"Source  ", "heading"}, {host_name(item.job.from), host_style(item.job.from)}},
          paragraphs = { path_text(item.job.from) } },
        { title = {{"Destination  ", "heading"}, {host_name(item.job.to), host_style(item.job.to)}},
          paragraphs = { path_text(item.job.to) } },
      } }
      local reader = ui.rich_text{ paragraphs = paragraphs }
      app:push(ui.app{
        body = ui.column{ ui.section{ title = title .. " paths", detail = item.id .. "/" .. #jobs }, reader },
        focus = reader, selection_value = function() return fs.format(item.job.to) end,
        shortcuts = ui.reader_shortcuts{title = "Transfer paths"}, hints = { ui.close_hint },
      })
    end

    if title == "Copy" or title == "Move" then
      return transfer.prompt(app, { move = title == "Move", source = spec.source, destination = spec.destination,
        jobs = jobs, inspect = exact_paths, check = spec.check, note = spec.note }, run)
    end

    local rows, recursive = {}, false
    for i, job in ipairs(jobs) do
      if job.directory then recursive = true end
      local source = relative(job.from, spec.source.loc)
      local dest = job.to and relative(job.to, spec.destination.loc)
      local suffix = job.directory and "/" or ""
      rows[i] = { id = i, job = job, name = source .. suffix, renamed = dest and dest ~= source and dest .. (title == "Archive" and "" or suffix) or nil,
        file_style = ui.file_style{ name = source, file = not job.directory } }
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
        local note, style
        if spec.note and not item.renamed then note, style = spec.note(item.job) end
        local name, room
        name, note, room = ui.name_and_note(item.name, note, w - ui.measure(parts))
        parts[#parts + 1] = {name, selected and "selected" or "text"}
        if note ~= "" then parts[#parts + 1] = {note, style or "muted", width = room, align = "right"} end
        if split_name(item, w) then
          return {parts, {{G.arrow_right:pad(), "muted"}, {ui.fit_tail(item.renamed, w - 2), "accent"}}}
        elseif item.renamed then
          parts[#parts + 1] = {" " .. G.arrow_right:pad(), "muted"}
          parts[#parts + 1] = {item.renamed, "accent"}
        end
        return {parts}
      end,
    }

    local function show_members()
      local loc, failure, shown = jobs[1].from, nil, nil
      local reader = ui.rich_text{ paragraphs = { "Loading…" } }
      local stale = stale_notice(function() return failure end)
      -- The text on screen stays until there is another one.
      local function show(page, _, h)
        local state = page:observed("members")
        failure = state.error
        stale.hidden = not (state.data and failure) or h < 3
        local lines = state.data or (state.fetching or not failure) and "Loading…" or failure
        if lines == shown then return end
        shown = lines
        if lines == failure then lines = { { { ui.readable_error(failure), "warning" } } } end
        reader:set_content(type(lines) == "table" and lines or { lines }, true)
      end
      local page = ui.app{ host = app.host, body = ui.column{ ui.section{ title = "Archive members" }, stale, reader },
        focus = reader, on_layout = show, hints = { ui.close_hint },
        shortcuts = ui.reader_shortcuts{ title = "Archive members" } }
      app:push(page)
      page:observe("members", query("members", loc, function(exec)
        local text, err = spec.members(loc, exec)
        if not text then return nil, err end
        local lines = {}
        for line in text:gmatch("[^\r\n]+") do lines[#lines + 1] = ui.display(line) end
        return #lines > 0 and lines or { "Empty archive" }
      end))
    end
    local work = ui.operation{ once = true }
    local page
    -- What to say while the items are looked at, and why nothing can be done.
    local checking = spec.check and { "Checking…", "muted" }
    local cancel = ui.button{ label = "&Cancel", width = 10, on_press = function() app:pop() end }
    local commit
    commit = ui.button{ label = "&" .. title, width = ui.width(title) + 4,
      style = danger and "danger" or "success", disabled = danger or #jobs == 0 or checking ~= nil,
      on_press = function() work:start(app, page, cancel, commit, nil, run) end }
    local heading = ui.section{ title = title .. " " .. #jobs .. (#jobs == 1 and " item" or " items")
      .. (removing and recursive and " including folder contents" or "") }
    local manifest = ui.section{ title = "Items" }
    local warning = ui.label{ style = "warning", height = 1 }
    local function overwrite_notice(w)
      local prefix = ("Overwrite " .. #jobs) + G.sep + ""
      local room = w - ui.width(prefix) - 3
      local source, destination = host_name(spec.source.loc), host_name(spec.destination.loc)
      if room < 4 then return "Overwrite " .. #jobs end
      local left = math.min(ui.width(source), math.max(math.floor(room / 2), room - ui.width(destination)))
      return prefix .. (ui.fit_head(source, left) + G.arrow_right + ui.fit_tail(destination, room - left))
    end
    page = ui.app{
      host = app.host,
      body = ui.column{ heading, peers, warning, manifest, items, work, ui.row{ height = 1, gap = 1, cancel, commit } },
      focus = cancel, keys = spec.members and { F3 = "members" } or nil,
      hints = function(view)
        if not work.hidden then return {} end
        if spec.members then return { { "F3", "Members", action = "members" }, { "Esc", "Cancel", action = "quit" } } end
        if view.height >= 10 then return { { "Esc", "Cancel", "muted", action = "quit" } } end
      end,
      on_layout = function(_, w, h)
        local running = not work.hidden
        warning.hidden = running or not danger and not checking
        warning.style = checking and checking[2] or "warning"
        if checking then
          warning.text = ui.fit_head(checking[1], w)
        elseif removing then
          local prefix = "Permanent" + G.sep + tostring(#jobs) + G.sep + ""
          warning.text = prefix .. ui.fit_tail(host_name(spec.source.loc), w - ui.width(prefix))
        elseif replace then
          warning.text = h >= 6 and w >= 35 and "Overwrites existing files or links." or overwrite_notice(w)
        end
        -- Never leave an invisible destructive accelerator armed after a resize.
        commit.disabled = running or checking ~= nil or #jobs == 0
          or danger and (h < 3 or w < cancel.width + commit.width + 1)
        if commit.disabled and page.focus == commit then page.focus = cancel end
        if layout_peers then layout_peers(w, h - (warning.hidden and 0 or 1)) end
        heading.hidden, peers.hidden = h < (danger and 6 or 5), h < (danger and 5 or 4)
        manifest.hidden, items.hidden = running or h < 7, h < (danger and 3 or 2)
        -- One item stays in view beside the progress, or the reason of a failure.
        work.height = running and math.max(1, math.min(work:rows(w), h - 1)) or 0
        if running then
          heading.hidden, peers.hidden = h < work.height + 4, h < work.height + 7
          items.hidden = h < work.height + 2
        end
        local hint = page.focus == items and (removing and "Enter to inspect" or "Enter for paths") or G.arrow_up .. G.arrow_down .. " to review"
        manifest.detail = #jobs > 1 and items:counter() + G.sep + hint or hint
        -- Let the column collapse heading gaps before clipping the list.
        local fixed = 1 + (heading.hidden and 0 or heading.compact_height) + (peers.hidden and 0 or peers.height)
          + (warning.hidden and 0 or 1) + (manifest.hidden and 0 or manifest.compact_height) + work.height
        local available = math.max(1, math.min(10, h - fixed))
        local count = 0
        for _, item in ipairs(rows) do
          count = count + (split_name(item, w - 2) and 2 or 1)
          if count >= available then break end
        end
        items.height = math.max(1, math.min(count, available))
      end,
      on_key = function(_, key)
        if not work.hidden then return work:handle(key) end
        if key == "members" and spec.members then show_members() return true end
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
    }
    app:push(page)
    if checking then
      ui.check_first(page, spec.check, function(ok, reason)
        checking = not ok and { reason, "warning" } or nil
      end)
    end
    return page
  end
  return transfer
end

return M
