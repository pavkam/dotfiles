local ui = ui or dofile(rex.args.ui_path)
local store = assert(rex.args.store)
local app, state, failure
local last_poll = 0

local colors = {
  done = "success", cancelled = "muted", superseded = "muted", todo = "accent",
  ["in progress"] = "focus", ["in review"] = "special", integrating = "info",
  blocked = "danger", ["unmet prerequisites"] = "warning",
}
local icons = { project = "◈", lane = "◇", task = "▪", comment = "›" }
local status_icons = {
  backlog = "·", todo = "○", blocked = "⊘", ["unmet prerequisites"] = "◷",
  ["in progress"] = "◐", ["in review"] = "◎", integrating = "⇄",
  done = "✓", cancelled = "×", superseded = "↪",
}
local children = { project = "lanes", lane = "tasks", task = "comments" }
local function tone(item) return colors[item.effective_status] or "muted" end
local function icon(item)
  if item.kind == "task" then return status_icons[item.effective_status] or icons.task end
  return item.icon and item.icon ~= "" and item.icon or icons[item.kind]
end
local function color(item)
  if item.kind == "task" then return tone(item) end
  return item.color and item.color ~= "" and item.color or "accent"
end
local function first_line(text) return (text or ""):match("^[^\r\n]*") end
local function contact(item) return item.agent .. "  ·  " .. item.block_id end

local function summary(item)
  if item.kind == "task" then return item.effective_status end
  local count = ("%d/%d %s"):format(item.completed, item.total, children[item.kind])
  return item.effective_status == "open" and count or count .. "  ·  " .. item.effective_status
end

local function event_changes(item)
  local keys = {}
  for key in pairs(item.changes) do keys[#keys + 1] = key end
  table.sort(keys)
  local lines = {}
  for _, k in ipairs(keys) do
    local change = item.changes[k]
    local function fmt(v) return v == nil and "∅" or tostring(v) end
    lines[#lines + 1] = k .. "   " .. fmt(change.before) .. " → " .. fmt(change.after)
  end
  return lines
end

local function row_parts(item)
  if item.relation then
    return item.satisfied == 1 and "✓" or "◌", tone(item), item.title, item.relation .. "  ·  " .. item.effective_status
  elseif item.kind == "comment" then
    return "›", "info", first_line(item.description), contact(item)
  end
  local detail = summary(item)
  if item.kind == "task" and item.owner_agent ~= "" then detail = detail .. "  ·  " .. item.owner_agent end
  return icon(item), color(item), item.title, detail
end

local function tree_active() return state and state.tab == "tree" end

local function tree_row(item, width)
  local branch = item.last_child and "└─ " or "├─ "
  local guide = ""
  if item.kind == "lane" then guide = branch
  elseif item.kind == "task" then guide = (item.last_lane and "   " or "│  ") .. branch end
  local first = { { guide, "divider" } }
  if item.kind ~= "task" then
    first[#first + 1] = { item.total == 0 and "  " or state.folded[item.id] and "▸ " or "▾ ", "muted" }
  end
  first[#first + 1] = { icon(item) .. " ", color(item) }
  if item.kind == "task" and item.icon and item.icon ~= "" then
    first[#first + 1] = { item.icon .. " ", item.color ~= "" and item.color or "accent" }
  end
  first[#first + 1] = { item.title, item.kind == "task" and "text" or "title" }
  if item.watching then first[#first + 1] = { "  ◉ Watching", "info" } end
  if item.kind == "task" then
    if item.priority and item.priority ~= 0 then first[#first + 1] = { "  Priority " .. item.priority, "muted" } end
    return { first }
  end
  local indent = string.rep(" ", ui.width(guide) + ui.width(icon(item)) + 3)
  local steps = math.max(2, math.min(14, math.floor((width - #indent) / 3)))
  local filled = item.total > 0 and math.floor(steps * item.completed / item.total) or 0
  return { first, { indent, { string.rep("━", filled), "success" },
    { string.rep("─", steps - filled), "divider" }, { "  " .. summary(item), tone(item) } } }
end

local records = ui.records{
  wheel_select = true, whole_records = true, center_empty = true,
  search_text = function(item)
    local _, _, title, detail = row_parts(item)
    return table.concat({ title, detail, item.description or "", item.id or "" }, " ")
  end,
  format = function(item)
    local glyph, style, title, detail = row_parts(item)
    return { icon = glyph, icon_style = style, label = title, detail = detail }
  end,
  render = function(item, width)
    if tree_active() then return tree_row(item, width) end
    local glyph, style, title, detail = row_parts(item)
    local first = { { glyph .. "  ", style }, { title, "title" } }
    local second = { { "   " .. detail, tone(item) } }
    if item.total and item.total > 0 and width >= 28 then
      local steps = math.min(12, math.floor(width / 4))
      local filled = math.floor(steps * item.completed / item.total)
      second = { "   ", { string.rep("━", filled), "success" }, { string.rep("─", steps - filled), "divider" },
        { "  " .. detail, tone(item) } }
    end
    return { first, second }
  end,
}
local function event_item(event) return event.kind .. " #" .. event.item end
local function event_change(event)
  local change = event.changes.effective_status or event.changes.status
  return change and change.after and (event.action .. " → " .. change.after) or event.action
end
local function event_time(at, _, width)
  local date, time = at:match("^(%d%d%d%d%-%d%d%-%d%d)T(%d%d:%d%d:%d%d)")
  if not date then return at end
  return width >= 19 and date .. " " .. time or time
end
local function inbox_change(event)
  local changes = event.changes
  local action = event_change(event)
  if event.kind == "comment" and event.parent then action = "Comment on #" .. event.parent end
  local field = changes.title or changes.path or changes.location or changes.description
  local value = field and (field.after or field.before)
  if type(value) == "string" and value ~= "" then
    return action .. " · " .. ui.fit_head(first_line(value), 120)
  end
  if changes.priority and event.action == "prioritized" then return "Priority → " .. changes.priority.after end
  return action
end
local function event_table(empty, watched)
  local describe = watched and inbox_change or event_change
  local subject = { title = "Item", value = event_item, min = 10, style = "accent" }
  local change = { title = watched and "Watched update" or "Change", value = describe, min = 10, weight = 3 }
  local columns = {
    watched and change or subject, watched and subject or change,
    { title = "UTC", key = "at", min = 8, weight = 2, format = event_time },
    { title = "Agent", key = "agent", min = 6, min_columns = 42, style = "muted" },
  }
  for _, column in ipairs(columns) do column.sortable = not watched end
  return ui.table{
    wheel_select = true, center_empty = true, empty = empty, columns = columns,
    search_text = function(event)
      return table.concat({ event_item(event), describe(event), event.at, event.agent,
        event.block_id or "", event.id }, " ")
    end,
  }
end
local history = event_table("No history", false)
local actor_colors = { "accent", "info", "special", "success", "warning" }
local milestones = { claim = "●", handoff = "⇄", review = "◇", finish = "✓", comment = "›",
  artifact = "◆", dependency = "⇢", coordination = "◎", release = "○", file = "▤", work = "·" }
local function actor_color(block)
  local hash = 0
  for i = 1, #block do hash = (hash * 31 + block:byte(i)) % 65521 end
  return actor_colors[1 + hash % #actor_colors]
end
local function short_contact(block)
  local id, host = block:match("^block:([^@]+)(.*)$")
  return id and id:sub(-6) .. host or block
end
local function contribution_note(e)
  local peer = e.previous_owner or e.task_owner
  if not peer then return e.detail end
  local name = peer.agent
  if name == e.agent then name = name .. " · " .. short_contact(peer.block_id) end
  return (e.previous_owner and "Previously claimed by " or "Work claimed by ") .. name
end
local function contribution_text(e)
  return table.concat({ e.at, e.agent, e.summary, e.subject_kind .. " #" .. e.subject_id,
    e.subject_title, contribution_note(e), e.block_id }, "  ")
end
local lanes, lane_index, lane_names, name_block = {}, {}, {}, {}
local function actor_label(name, block)
  return name_block[name] == false and (name .. " · " .. short_contact(block)) or name
end
local function parallel_tracks(width) return width >= 78 and #lanes >= 2 and #lanes <= 5 end
local function track(e, width, marker)
  local wide = width >= 45
  local time = wide and (marker and e.at:sub(12, 16) .. "  " or "       ") or ""
  local spans = { { time, "muted" } }
  if not parallel_tracks(width) then
    spans[#spans + 1] = { (marker or "│") .. "  ", marker and actor_color(e.block_id) or "divider" }
    return spans
  end
  local active = lane_index[e.block_id]
  local prior = marker and e.previous_owner and lane_index[e.previous_owner.block_id]
  for i, block in ipairs(lanes) do
    local glyph = i == active and marker or "│"
    if prior and i == prior then glyph = prior < active and "├" or "┤" end
    local joins = prior and i >= math.min(active, prior) and i < math.max(active, prior)
    spans[#spans + 1] = { glyph .. (joins and "─" or " "), actor_color(block) }
  end
  spans[#spans + 1] = " "
  return spans
end
local timeline = ui.records{
  wheel_select = true, whole_records = true, center_empty = true, empty = "No contributions yet",
  search_text = function(e) return e.category .. " " .. contribution_text(e) end,
  render = function(e, width, _, height)
    local ink = actor_color(e.block_id)
    local rows = {}
    local date = e.at:sub(1, 10)
    if e.starts_day and height >= 4 then
      local day = { { date .. " UTC  ", "muted" } }
      if parallel_tracks(width) then
        local room = math.floor((width - 16) / #lanes) - 4
        for _, block in ipairs(lanes) do
          day[#day + 1] = { "│ " .. ui.fit_head(actor_label(lane_names[block], block), room) .. "  ", actor_color(block) }
        end
      else day[#day + 1] = { string.rep("─", math.max(0, width - 16)), "divider" } end
      rows[1] = day
    end
    local wide = width >= 45
    local clock = e.at:sub(12, 16)
    local header = track(e, width, milestones[e.category])
    header[#header + 1] = { ui.fit_head(actor_label(e.agent, e.block_id), math.max(8, math.floor(width / 3))), ink }
    if wide then
      header[#header + 1] = { "  " .. e.summary, "title" }
    else
      header[#header + 1] = { "  " .. clock, "muted" }
    end
    rows[#rows + 1] = header
    local function line(text, style)
      local parts = track(e, width)
      parts[#parts + 1] = { text, style }
      rows[#rows + 1] = parts
    end
    if not wide and #rows < height then line(e.summary, "title") end
    if #rows < height then
      line("#" .. e.subject_id .. "  " .. e.subject_title, "text")
    end
    local note = contribution_note(e)
    if note ~= "" and #rows < height then line(note, "muted") end
    return rows
  end,
}
local set_timeline_items = timeline.set_items
function timeline:set_items(items)
  set_timeline_items(self, items)
  lanes, lane_index, lane_names, name_block = {}, {}, {}, {}
  local prior_day
  for _, row in ipairs(self.rows) do
    local e = row.item
    local day = e.at:sub(1, 10)
    e.starts_day, prior_day = day ~= prior_day, day
    if name_block[e.agent] == nil then name_block[e.agent] = e.block_id
    elseif name_block[e.agent] ~= e.block_id then name_block[e.agent] = false end
    if not lane_index[e.block_id] then
      lanes[#lanes + 1] = e.block_id
      lane_index[e.block_id] = true
      lane_names[e.block_id] = e.agent
    end
  end
  table.sort(lanes)
  for i, block in ipairs(lanes) do lane_index[block] = i end
end
local inbox = event_table({ text = "No unread updates. Use Ctrl+W on a project, lane or task to watch it.",
  short = "No unread updates" }, true)
local ready = ui.table{
  wheel_select = true, center_empty = true, empty = "No tasks ready to claim",
  columns = {
    { title = "Ready to claim", key = "title", min = 12, weight = 3 },
    { title = "Priority", key = "priority", min = 8, style = "accent" },
    { title = "Project / lane", value = function(t) return "#" .. t.project .. " / #" .. t.lane end, min = 14 },
  },
}
local scopes = ui.table{
  wheel_select = true, center_empty = true, empty = "No file scopes declared",
  columns = {
    { title = "File or directory", key = "path", min = 12, weight = 2, tail = true },
    { title = "Repository", key = "repo", min = 10, tail = true, style = "accent" },
  },
}
local conflicts = ui.table{
  wheel_select = true, center_empty = true, empty = "No overlapping claims",
  columns = {
    { title = "Held path", key = "path", min = 10, weight = 2, tail = true },
    { title = "Claimed by", key = "owner_agent", min = 10, style = "info" },
    { title = "Holding task", value = function(t) return "#" .. t.task .. " " .. t.title end, min = 12, weight = 2 },
    { title = "Repository", key = "repo", min = 10, tail = true },
  },
}
local artifacts = ui.table{
  wheel_select = true, center_empty = true, empty = "No artifacts attached",
  columns = {
    { title = "Artifact", key = "title", min = 10, weight = 2 },
    { title = "Kind", key = "kind", min = 7, style = "accent" },
    { title = "Location", key = "location", min = 12, weight = 3, tail = true },
    { title = "Added by", key = "agent", min = 8 },
  },
}
local collections = { timeline = timeline, history = history, inbox = inbox, ready = ready, scopes = scopes,
  conflicts = conflicts, artifacts = artifacts }
local list = records
local tabs = ui.tabs{ items = {} }
local heading = ui.status{}

local function call(request)
  request.board = rex.args.board
  local result, err = rex.exec({ "python3", store, rex.args.source_block or rex.block_id,
    (rex.args.source_label or "Agent Tasks") .. " (board)" },
    { stdin = assert(rex.json.encode(request)), timeout = request.board and request.board ~= "local" and 16 or 8 })
  if not result or not result.ok then return nil, err or (result and result.stderr) or "Tracker unavailable" end
  return rex.json.decode(result.stdout)
end

-- History entries are immutable. Pass their ID through Rex and read the field
-- changes here, since a long description can exceed a process argument limit.
if rex.args.event_id then
  local title = ui.label{ text = "History entry #" .. rex.args.event_id, style = "title" }
  local body = ui.text_view{ text = "" }
  local event_view = ui.app{
    body = ui.column{ title, ui.rule(), body }, focus = body,
    selection_value = function() if body.text ~= "" then return title.text .. "\n" .. body.text end end,
    hints = { { "Esc", "Close", "muted" } },
    on_refresh = function(self)
      local event, err = call({ op = "event", id = rex.args.event_id })
      self.message = err
      if event then
        title.text = event_item(event) .. "  ·  " .. event.action
        body.text = event.at .. "\n" .. contact(event) .. "\n\n" .. table.concat(event_changes(event), "\n")
      end
    end,
  }
  event_view:on_refresh()
  return event_view:run{ id = "tasks-event", app = "rex-tasks" }
end

-- Re-read the selected attachment or scope by ID. Locations are plain text,
-- and even a very large artifact description stays out of the launch command.
if rex.args.entry_id then
  local id, tab = rex.args.entry_id, rex.args.entry_tab
  local artifact = tab == "artifacts"
  local label = (artifact and "Artifact #" or "File scope #") .. id
  local body = ui.text_view{}
  local revision, watch_revision, location
  local function read(self, quiet)
    last_poll = os.time()
    local data, err = call({ op = "screen", tab = tab, id = rex.args.record_id,
      limit = 1, cursor = id > 1 and id - 1 or nil,
      since = quiet and revision or nil, since_watch = quiet and watch_revision or nil })
    self.message = err
    if not data then revision = nil return true end
    if quiet and data.revision == revision and data.watch_revision == watch_revision then return false end
    revision, watch_revision = data.revision, data.watch_revision
    local entry = data.items and data.items[1]
    location = entry and entry.id == id and (artifact and entry.location or entry.path)
    if not entry or entry.id ~= id then
      body.text = artifact and "Artifact no longer attached" or "File scope no longer declared"
    elseif artifact then
      body.text = { { entry.title, "title" }, { entry.kind, "accent" }, "",
        { "Location", "title" }, entry.location, "", { "Added by", "title" }, contact(entry) }
      if entry.description and entry.description ~= "" then
        table.insert(body.text, "")
        table.insert(body.text, { "Description", "title" })
        table.insert(body.text, entry.description)
      end
    else
      body.text = { { "Repository", "title" }, entry.repo, "", { "File or directory", "title" }, entry.path }
    end
    return true
  end
  local entry_view = ui.app{
    selection_value = function() return location end,
    body = ui.column{ ui.label{ text = label, style = "title" }, ui.rule(), body }, focus = body,
    hints = { { "↑ ↓", "Scroll", "accent" }, { "Esc", "Close", "muted" } },
    on_refresh = function(self) read(self) end,
    on_tick = function(self, now) return now - last_poll >= 2 and read(self, true) end,
  }
  entry_view:on_refresh()
  return entry_view:run{ id = "tasks-entry", app = "rex-tasks" }
end

local function event_line(event)
  local text = event.kind .. " #" .. event.item .. " " .. event.action
  if event.status then text = text .. " → " .. event.status end
  return text .. "  ·  " .. event.agent
end

local function excerpt(comment) return comment.body .. (comment.truncated and "…" or "") end

local function recent_lines(item)
  local comments, history = {}, {}
  for _, c in ipairs(item.recent_comments or {}) do
    comments[#comments + 1] = c.agent .. " · " .. excerpt(c)
  end
  for _, event in ipairs(item.recent_history or {}) do
    history[#history + 1] = event_line(event)
  end
  return comments, history
end

local function field_text(value, placeholder)
  if not value or value == "" then return { placeholder, "muted" } end
  return { value, "text" }
end

local preview = {}
function preview:layout(item, w, budget)
  local comments, history = recent_lines(item)
  local lines = { ui.divider(w), ui.line(w, {
    { icon(item) .. "  ", color(item) }, { item.title, "title" },
    { "   " .. item.kind .. " #" .. item.id .. "  ·  " .. summary(item), tone(item) },
  }) }
  local entries = {}
  local function add(label, text, style, gap_priority, placeholder)
    local body = field_text(text, placeholder)
    local width = math.max(1, w - #label)
    local sample = ui.fit_head(body[1], width * (budget + 1))
    local rows = {}
    for paragraph in (sample .. "\n"):gmatch("(.-)\n") do
      for _, row in ipairs(ui.wrap_words(paragraph, width)) do rows[#rows + 1] = row end
      if #rows > budget then break end
    end
    entries[#entries + 1] = { label = label, style = style, body_style = body[2], gap = gap_priority, rows = rows, visible = 1 }
  end
  if budget >= 5 then add("", item.description, "text", 3, "No description") end
  add("Comment  ", comments[1], "info", 1, "No comments yet")
  if budget >= 6 and comments[2] then add("         ", comments[2], "info") end
  add("History  ", history[1], "special", 2, "No changes yet")
  if #lines + #entries < budget and history[2] then add("         ", history[2], "special") end

  -- Give each section a line first, then separate sections and share any
  -- remaining rows between long entries so a description cannot bury activity.
  local spare = budget - #lines - #entries
  local gaps = math.min(3, spare)
  spare = spare - gaps
  for row = 2, spare + 1 do
    local before = spare
    for _, entry in ipairs(entries) do
      if spare > 0 and entry.rows[row] then entry.visible, spare = row, spare - 1 end
    end
    if spare == 0 or spare == before then break end
  end
  for _, entry in ipairs(entries) do
    if entry.gap and entry.gap <= gaps then lines[#lines + 1] = "" end
    for row = 1, entry.visible do
      local text = entry.rows[row]
      if row == entry.visible and entry.rows[row + 1] then text = text .. "…" end
      local label = row == 1 and entry.label or string.rep(" ", #entry.label)
      lines[#lines + 1] = ui.line(w, { { label, entry.style }, { text, entry.body_style } })
    end
  end
  self.lines, self.height = lines, #lines
end
function preview:draw() return self.lines end

local function title_case(text) return (text:gsub("^%l", string.upper)) end

local function section(title, w)
  local rule = string.rep("─", math.max(0, w - ui.width(title) - 2))
  return { ui.line(w, { { title, "title" }, "  ", { rule, "divider" } }) }
end

local function paragraph(rows, w, text, style, inset)
  local indent = string.rep(" ", w >= 16 and (inset or 0) or 0)
  local room = w - #indent
  for source in (text:gsub("\r\n", "\n"):gsub("\r", "\n") .. "\n"):gmatch("(.-)\n") do
    local line = source:gsub("\t", "    ")
    -- Preserve alignment in indented text and preformatted snippets.
    local preformatted = line:match("^%s") or line:find("  ", 1, true)
    local wrap = preformatted and ui.wrap_text or ui.wrap_words
    local parts = ui.width(line) <= room and { line } or wrap(line, room)
    for _, part in ipairs(parts) do rows[#rows + 1] = ui.line(w, { indent, { part, style } }) end
  end
end

local progress = ui.progress{ percent = false }
local function metadata(item, w)
  local group = item.kind == "project" or item.kind == "lane"
  local rows = section(group and "Progress" or item.kind == "task" and "Status" or "Contributor", w)
  if group then
    local count = ("%d/%d %s"):format(item.completed, item.total, children[item.kind])
    local status = item.effective_status
    if status ~= "open" then count = count .. " · " .. title_case(status) end
    local bar = math.min(14, w - ui.width(count) - 2)
    if bar >= 5 and item.total > 0 then
      progress.value = item.completed / item.total
      rows[#rows + 1] = progress:draw(bar)[1] .. ui.line(w - bar, { "  ", { count, status == "open" and "text" or tone(item) } })
    else
      paragraph(rows, w, count, tone(item))
    end
  elseif item.kind == "task" then
    paragraph(rows, w, icon(item) .. " " .. title_case(item.effective_status), tone(item))
    if item.priority ~= nil then paragraph(rows, w, "Priority " .. item.priority, "text") end
    if item.effective_status ~= item.status then paragraph(rows, w, "Workflow · " .. item.status, "text") end
    if item.superseded_by then paragraph(rows, w, "Superseded by #" .. item.superseded_by, "info") end
  end
  if item.kind ~= "comment" then rows[#rows + 1] = "" end
  local function contact_row(label, agent, block)
    local byline = { { label .. " ", "muted" }, { agent, "info" } }
    local size = ui.measure(byline)
    if size + 3 + ui.width(block) <= w then
      byline[#byline + 1] = { " · ", "divider" }
      byline[#byline + 1] = { block, "muted" }
      rows[#rows + 1] = ui.line(w, byline)
    else
      if size <= w then rows[#rows + 1] = ui.line(w, byline)
      else paragraph(rows, w, label .. " " .. agent, "text") end
      paragraph(rows, w, block, "muted")
    end
  end
  if item.coordinator then contact_row("Coordinator", item.coordinator.agent, item.coordinator.block_id) end
  if item.owner_block ~= "" and item.owner_block == item.block_id and item.owner_agent == item.agent then
    contact_row("Claimed and last updated by", item.agent, item.block_id)
  else
    if item.owner_block ~= "" then contact_row("Claimed by", item.owner_agent, item.owner_block) end
    contact_row("Last updated by", item.agent, item.block_id)
  end
  return rows
end

local function comment_rows(item, w)
  local rows = section("Recent comments", w)
  for i, comment in ipairs(item.recent_comments or {}) do
    if i > 1 then rows[#rows + 1] = "" end
    paragraph(rows, w, comment.agent, "info")
    paragraph(rows, w, excerpt(comment), "text", 2)
  end
  if #rows == 1 then paragraph(rows, w, "No comments yet", "muted") end
  return rows
end

local function history_rows(item, w)
  local rows, prior, last_stamp = section("Recent history", w)
  for _, event in ipairs(item.recent_history or {}) do
    local stamp = event_time(event.at, nil, 19) .. " UTC"
    if not prior or prior.agent ~= event.agent or prior.block_id ~= event.block_id or last_stamp ~= stamp then
      if prior then rows[#rows + 1] = "" end
      paragraph(rows, w, event.agent .. " · " .. stamp, "muted")
    end
    local action = event.action == "state" and "Status changed" or title_case(event.action)
    if event.status then
      action = (event.action == "state" and "" or action .. " ") .. "→ " .. title_case(event.status)
    end
    paragraph(rows, w, title_case(event_item(event)) .. " " .. action, "text", 2)
    prior, last_stamp = event, stamp
  end
  if #rows == 1 then paragraph(rows, w, "No changes yet", "muted") end
  return rows
end

local function describe(item, w)
  if type(item) ~= "table" then return {} end
  local wide = w >= 96
  local left = math.min(76, w)
  -- Reserve 42 cells for a full Rex block ID beside the four-cell gutter.
  if wide then left = math.min(left, math.floor((w - 4) * 0.58), w - 4 - 42) end
  local right = wide and math.min(76, w - left - 4) or left
  local lines = {}
  local function pair(a, b)
    if wide then
      local blank = string.rep(" ", left)
      for i = 1, math.max(#a, #b) do
        lines[#lines + 1] = (a[i] and a[i] ~= "" and a[i] or blank) .. "    " .. (b[i] or "")
      end
    else
      for _, line in ipairs(a) do lines[#lines + 1] = line end
      lines[#lines + 1] = ""
      for _, line in ipairs(b) do lines[#lines + 1] = line end
    end
  end
  local description = section(item.kind == "comment" and "Message" or "Description", left)
  local body = field_text(item.description, "No description")
  paragraph(description, left, body[1], body[2])
  pair(description, metadata(item, right))
  if item.kind ~= "comment" then
    lines[#lines + 1] = ""
    pair(comment_rows(item, left), history_rows(item, right))
  end
  return lines
end
local details = ui.text_view{ render = describe }

local function select_list()
  list = collections[state.tab] or records
  list:set_items({})
  list:filter("")
  state.next_cursor = nil
end
local function configure_tabs()
  select_list()
  local kind = state.kind
  local items = {}
  local function add(key, label, short, glyph)
    items[#items + 1] = { key = key, label = label, short = short, icon = glyph }
    if key == state.tab then tabs.index = #items end
  end
  if kind then add("details", "Details", "Info", "≡") end
  if not kind then
    add("tree", "Progress", "Progress", "⑂")
  elseif kind ~= "comment" then
    local name = ({ project = "Lanes", lane = "Tasks", task = "Comments" })[kind]
    add("work", name, name, "▦")
  end
  if kind == "project" or kind == "lane" then add("comments", "Comments", "Chat", "›") end
  if kind == "project" or kind == "task" then add("dependencies", "Prerequisites", "Deps", "⇢") end
  if kind == "task" then
    add("scopes", "File scopes", "Files", "▤")
    add("conflicts", "Conflicts", "Held", "⊘")
  end
  if kind and kind ~= "comment" then add("artifacts", "Artifacts", "Art", "⌁") end
  if kind and kind ~= "comment" then add("timeline", "Timeline", "Time", "◷") end
  add("history", "History", "Log", "↻")
  if not kind then
    add("timeline", "Timeline", "Time", "◷")
    add("inbox", "Inbox", "Inbox", "✉")
    add("ready", "Ready", "Ready", "○")
  end
  tabs.items = items
end

local function open_pane(label, options)
  options.store = store
  options.board = rex.args.board
  options.source_block = rex.args.source_block or rex.block_id
  options.source_label = rex.args.source_label
  local result, err = rex.session.new_split{
    anchor_id = rex.block_id, direction = "vertical", side = "after", ratio = 0.45, focus = true,
    layout = { block = { flavor = "com.superlogical.terminal.shell", label = label,
      options = { command = ui.relaunch(options) } } },
  }
  if not result then app.edit_notice = err or "Cannot open details pane" end
end

function records:on_open(item)
  local label = title_case(item.kind) .. " #" .. item.id
  if item.title and item.title ~= "" then label = label .. " · " .. ui.fit_head(item.title, 48) end
  open_pane(label, { record_id = item.id, record_kind = item.kind })
end
function history:on_open(item)
  open_pane("History #" .. item.id .. " · " .. event_item(item), { event_id = item.id })
end
inbox.on_open = history.on_open
timeline.on_open = history.on_open
ready.on_open = records.on_open
function conflicts:on_open(item)
  records:on_open({ id = item.task, kind = "task", title = item.title })
end
local function open_entry(_, item)
  local label = state.tab == "artifacts" and "Artifact" or "File scope"
  open_pane(label .. " #" .. item.id, { record_id = state.id, entry_tab = state.tab, entry_id = item.id })
end
scopes.on_open, artifacts.on_open = open_entry, open_entry

local function load_page(quiet)
  last_poll = os.time()
  local cursor = state.cursors[#state.cursors]
  local request = { op = "screen", id = state.id, tab = state.tab, limit = 25,
    actor_event = state.tab == "timeline" and state.actor_event or nil,
    cursor = cursor > 0 and cursor or nil, since = quiet and state.revision or nil,
    since_watch = quiet and state.watch_revision or nil }
  if tree_active() and next(state.folded) then
    local ids = {}
    for id in pairs(state.folded) do ids[#ids + 1] = tostring(id) end
    request.folded = table.concat(ids, ",")
  end
  local data, err = call(request)
  if not data then
    failure, state.revision = err or "Cannot read task tracker", nil
    return true
  end
  local recovered = failure ~= nil
  failure = nil
  if data.deleted then
    app.closed = true
    return true
  end
  if quiet and data.revision == state.revision and data.watch_revision == state.watch_revision then return recovered end
  state.watch_revision = data.watch_revision
  state.revision, state.item, state.next_cursor = data.revision, data.item, data.next_cursor
  local items = data.items or {}
  if cursor > 0 and #items == 0 then
    table.remove(state.cursors)
    return load_page()
  end
  if tree_active() then
    local outline = data.context or {}
    state.first_item = items[1] and items[1].id
    for _, item in ipairs(items) do
      outline[#outline + 1] = item
      if item.kind ~= "task" then state.pages[item.id] = #state.cursors end
    end
    local last_lane = {}
    for _, item in ipairs(outline) do
      if item.kind == "lane" then last_lane[item.id] = item.last_child end
      item.last_lane = last_lane[item.lane]
    end
    items = outline
  end
  list:set_items(items)
  if state.tab == "details" and data.item then details.text = data.item end
  if quiet and app.pulse then app:pulse() end
  return true
end

function tabs:on_change(item)
  state.actor_event, state.actor_name = nil, nil
  state.tab, state.cursors = item.key, { 0 }
  select_list()
  load_page()
  list:select(1)
  details.top = 1
end

local function comment(target)
  if target.kind == "comment" then return end
  local parent = target.id
  local editor = ui.editor{ value = "", word_wrap = true }
  local form = ui.app{
    selection_value = function() return editor.value end,
    body = ui.column{ ui.label{ text = "Comment on " .. target.title, style = "title" }, ui.rule(), editor },
    focus = editor, bracketed_paste = true, keys = { ["\19"] = "save", ["[115;5u"] = "save" },
    hints = { { "⌃S", "Post", "success" }, { "Esc", "Cancel", "muted" } },
  }
  function form:on_key(key)
    if key ~= "save" then return false end
    local result, err = call({ op = "create", kind = "comment", parent = parent, description = editor.value })
    if not result then self.message = err return true end
    app:pop()
    if tree_active() then load_page() return true end
    state.tab, state.cursors = state.kind == "task" and "work" or "comments", { 0 }
    configure_tabs()
    load_page()
    list:select_id(result.id)
    return true
  end
  app:push(form)
end

local keys = {
  ["\20"] = "sort_next", ["[116;5u"] = "sort_next", ["\2"] = "sort_reverse", ["[98;5u"] = "sort_reverse",
  ["\16"] = "prev", ["[112;5u"] = "prev", ["\14"] = "next", ["[110;5u"] = "next",
  ["\15"] = "comment", ["[111;5u"] = "comment",
  ["\23"] = "watch", ["[119;5u"] = "watch", ["\11"] = "ack", ["[107;5u"] = "ack",
  ["\7"] = "timeline_actor", ["[103;5u"] = "timeline_actor",
  ["[57349u"] = "delete",
}
local shortcuts = {
  title = "Agent Tasks", { "Enter", "Open the selection in a pane below", alias = "Double-click" },
  { "Tab / Shift+Tab", "Switch tabs" }, { "↑ ↓", "Select an item and preview its activity" },
  { "← →", "Fold or expand a branch, or move to its parent or first child" },
  { "Ctrl+P / Ctrl+N", "Previous or next page" }, { "Ctrl+O", "Comment on this project, lane or task" },
  { "Ctrl+W", "Watch or unwatch the selected tree item or the open record" },
  { "Ctrl+K", "Mark Inbox updates read through the selected event" },
  { "Ctrl+G", "Follow the selected Timeline agent across pages, or show everyone" },
  { "Ctrl+Enter", "Open the work item from Timeline or the changed record from Inbox or History" },
  { "Ctrl+T / Ctrl+B", "Cycle the table sort column or reverse its order on this page (Inbox stays oldest first)" },
  { "Delete", "Delete the selected or open project" }, { "Ctrl+R", "Refresh immediately" },
  { "Esc", "Close this pane" },
}
local board_body = ui.column{ tabs, records, preview }
local record_body = ui.column{ heading, tabs, records, details }
app = ui.app{
  body = board_body,
  selection_value = function()
    local item = list:current()
    if state.tab == "details" then item = state.item end
    if not item then return end
    if list == timeline then return contribution_text(item) end
    if state.tab == "history" or state.tab == "inbox" then return event_item(item) .. " " .. event_change(item) end
    if state.tab == "scopes" or state.tab == "conflicts" then return item.path end
    if state.tab == "artifacts" then return item.location end
    if item.kind == "comment" then return item.description end
    return (item.kind or "task") .. " #" .. item.id .. " " .. (item.title or "")
  end,
  focus = list, keys = keys, shortcuts = shortcuts,
  search = function() if state.tab ~= "details" then return list end end,
  on_refresh = function() load_page() end,
  on_tick = function(_, now) return now - last_poll >= 2 and load_page(true) end,
}
function app:before_frame()
  local item = state.item
  board_body[2], record_body[3] = list, list
  self.body = state.id and record_body or board_body
  heading.left = item and { { icon(item) .. "  ", color(item) }, { item.title ~= "" and item.title or "Comment", "title" } }
  local location = item and item.kind .. " #" .. item.id
  if item and item.watching then location = location .. "  ·  Watching" end
  heading.right = location and { { location, "muted" } } or nil
  local reading = state.tab == "details"
  list.hidden, details.hidden = reading, not reading
  self.focus = reading and details or list
  local page = #state.cursors
  self.counter = not reading and ((page > 1 or state.next_cursor) and ("p" .. page .. "  ") or "") .. list:counter() or nil
  self.message = failure
  self.hints = { ui.keys_hint, { "Tab", "Views", "accent" } }
  if not reading and list:current() then self.hints[#self.hints + 1] = { "↵", "Open", "success" } end
  local target = tree_active() and list:current() or item
  if target and target.kind ~= "comment" then
    self.hints[#self.hints + 1] = { "⌃W", target.watching and "Unwatch" or "Watch", "info" }
  end
  if list == inbox and list:current() then self.hints[#self.hints + 1] = { "⌃K", "Read through here", "info" } end
  if list == timeline and (list:current() or state.actor_event) then
    self.hints[#self.hints + 1] = { "⌃G", state.actor_name and ("All · following " .. state.actor_name) or "Follow agent", "info" }
  end
  if tree_active() then self.hints[#self.hints + 1] = { "← →", "Fold", "accent" } end
  if page > 1 or state.next_cursor then self.hints[#self.hints + 1] = { "⌃P ⌃N", "Page", "special" } end
  self.hints[#self.hints + 1] = { "Esc", "Close", "muted" }
  local empty = state.tab == "work" and (children[state.kind] or "projects") or state.tab
  records.empty = tree_active() and "No projects" or "No " .. empty
end

function app:on_layout(width, height)
  -- Leave room below the title when the tabs, column headings and a data row still fit.
  heading.height = height >= 6 and 2 or 1
  local item = tree_active() and list:current()
  preview.hidden = not item or height < 9
  if preview.hidden then return end
  local tree_height = tabs.height
  for _, row in ipairs(list.rows) do tree_height = tree_height + (row.item.kind == "task" and 1 or 2) end
  local budget = math.max(math.floor(height * 0.45 + 0.5), height - tree_height)
  preview:layout(item, width, budget)
end

local function next_page()
  state.cursors[#state.cursors + 1] = state.next_cursor
  load_page()
  -- Continuation pages start with ancestor context. Select the first new row.
  list:select(1)
  if tree_active() and state.first_item then list:select_id(state.first_item) end
end

local function move_in_tree(key)
  local item = list:current()
  if not item then return true end
  local branch = item.kind ~= "task" and item.total > 0
  if branch and ((key == "left" and not state.folded[item.id]) or (key == "right" and state.folded[item.id])) then
    local page = state.pages[item.id] or 1
    while #state.cursors > page do table.remove(state.cursors) end
    state.folded[item.id] = key == "left" or nil
    load_page()
    list:select_id(item.id)
  elseif key == "left" and item.parent then
    list:select_id(item.parent)
  elseif key == "right" and branch then
    local child = list.rows[list.index + 1]
    if child and child.item.parent == item.id then list:select(list.index + 1)
    elseif state.next_cursor then next_page() end
  end
  return true
end

function records:on_row_click(item, y, x)
  if not tree_active() or item.kind == "task" or item.total == 0 or self.preview_hits[y - 1] == self.index then
    return false
  end
  local arrow = item.kind == "lane" and 6 or 3
  if x >= arrow and x <= arrow + 1 then
    return move_in_tree(state.folded[item.id] and "right" or "left")
  end
end

function app:on_key(key)
  if key == "refresh" and not self.refresh then return load_page() end
  if tree_active() and (key == "left" or key == "right") then return move_in_tree(key) end
  if key == "tab" or key == "right" then return tabs:handle("right") end
  if key == "backtab" or key == "left" then return tabs:handle("left") end
  local target = tree_active() and list:current() or state.item
  if key == "comment" and target then comment(target) return true end
  if key == "watch" and target and target.kind ~= "comment" then
    local result, err = call({ op = target.watching and "unwatch" or "watch", id = target.id })
    if result then load_page() else self.edit_notice = err end
    return true
  end
  if key == "ack" and list == inbox and list:current() then
    local id = list:current().id
    self:confirm("Mark watched updates through #" .. id .. " as read?\nIncludes earlier pages and updates hidden by the filter.", function()
      local result, err = call({ op = "ack", cursor = id })
      if not result then self.edit_notice = err return end
      state.cursors = { 0 }
      load_page()
      list:select(1)
    end)
    return true
  end
  if key == "timeline_actor" and list == timeline then
    local e = list:current()
    if state.actor_event then
      state.actor_event, state.actor_name = nil, nil
    elseif e then
      state.actor_event, state.actor_name = e.id, actor_label(e.agent, e.block_id)
    else return true end
    state.cursors = { 0 }
    load_page()
    list:select(1)
    return true
  end
  if key == "root" and list == timeline and list:current() then
    local e = list:current()
    if e.archived == 1 then self.edit_notice = "This record is archived"
    else records:on_open({ kind = e.subject_kind, id = e.subject_id, title = e.subject_title }) end
    return true
  end
  if key == "root" and (list == history or list == inbox) and list:current() then
    local event = list:current()
    records:on_open({ kind = event.kind, id = event.item })
    return true
  end
  if key == "next" and state.next_cursor then
    next_page()
    return true
  elseif key == "prev" and #state.cursors > 1 then
    table.remove(state.cursors)
  elseif key == "delete" then
    if target and target.kind == "project" then
      self:confirm("Delete “" .. target.title .. "” and its lanes, tasks and comments?", function()
        local result, err = call({ op = "delete", id = target.id })
        if result then load_page() else failure = err end
      end)
    end
    return true
  else
    return false
  end
  load_page()
  list:select(1)
  return true
end

state = { id = rex.args.record_id, kind = rex.args.record_kind, tab = rex.args.record_id and "details" or "tree",
  cursors = { 0 }, folded = {}, pages = {} }
configure_tabs()
load_page()
local root_status = rex.args.board and rex.args.board ~= "local" and "tasks-view-" .. rex.args.board or "tasks-view"
app:run{ id = state.id and "tasks-record" or root_status, app = "rex-tasks" }
