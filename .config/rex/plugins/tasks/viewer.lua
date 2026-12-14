local ui = ui or dofile(rex.args.ui_path)
-- The store is the backend's tasks module on this machine: the checkout here,
-- or the bundle's copy on another Rex host (ui points dot.backend at it). It
-- forwards to the board's host itself (docs/tasks.md).
local backend = require("dot.backend")
local app, state, failure
local last_poll = 0
local board = rex.args.board
-- A plain ssh pane opens the board in its remote repository (see init.lua).
local pane_remote = type(rex.args.repository) == "table"
local remote = (board and board ~= "local") or pane_remote
-- Set when the opener pane moved to another machine after this board opened.
local moved
local route = {}

local colors = {
  done = "success", cancelled = "muted", superseded = "muted", todo = "accent",
  ["in progress"] = "focus", ["in review"] = "special", integrating = "info",
  blocked = "danger", ["unmet prerequisites"] = "warning",
}
-- Tasks draws its own geometric vocabulary, so it always takes the unicode icon set.
local function glyph(kind) return ui.glyph(kind, "unicode") end
local icons = { project = glyph("project"), lane = glyph("lane"), task = glyph("task"), comment = glyph("comment") }
local status_icons = {
  backlog = "·", todo = "○", blocked = "⊘", ["unmet prerequisites"] = "◷",
  ["in progress"] = "◐", ["in review"] = "◎", integrating = "⇄",
  done = "✓", cancelled = "×", superseded = "↪",
}
local children = { project = "lanes", lane = "tasks", task = "comments" }
local function tone(item) return colors[item.effective_status] or "muted" end
-- A lane's mark reports its state: ◇ empty, ◆ open work, ✓ every task closed.
local function lane_state(item)
  if (item.total or 0) == 0 then return "empty" end
  return item.completed >= item.total and "done" or "active"
end
local lane_marks = { empty = { "◇", "muted" }, active = { "◆", "accent" }, done = { "✓", "success" } }
local function icon(item)
  if item.kind == "task" then return status_icons[item.effective_status] or icons.task end
  if item.icon and item.icon ~= "" then return item.icon end
  if item.kind == "lane" then return lane_marks[lane_state(item)][1] end
  return icons[item.kind]
end
local function color(item)
  if item.kind == "task" then return tone(item) end
  -- Colour means state for lanes, so their own colour is not used for the mark.
  if item.kind == "lane" then return lane_marks[lane_state(item)][2] end
  return item.color and item.color ~= "" and item.color or "accent"
end
local function first_line(text) return (text or ""):match("^[^\r\n]*") end
-- Board aliases are local names. The store resolves the actual SSH route
-- and qualifies bare authority contacts before they reach this viewer.
local laptop, server, workstation = "  ", "  ", "  "
local function machine(block)
  if not block or block == "" then return end
  local host = block:match("@([^@]+)$")
  -- On a local board every unqualified or same-host contact is local, so a
  -- stamp would repeat on every row; only other machines are named.
  if not host then return end
  if host == route.origin then
    if not remote then return end
    return laptop .. "local", "success"
  end
  if host == route.host then return server .. host, "accent" end
  return workstation .. host, "special"
end
local function person(agent, block)
  local badge = machine(block)
  return badge and agent .. "  " .. badge or agent
end
local function named_pane(name)
  return name and name ~= "" and name ~= "shell" and name ~= "terminal"
end
-- Labels of this session's blocks, refreshed at most every 5 s, so a generic
-- agent ("shell") can be named by its pane label instead of a long title.
local block_labels, block_labels_at = {}, -math.huge
local function block_label(block)
  if not block or block == "" then return end
  local now = os.time()
  if now - block_labels_at >= 5 and rex.session and rex.session.list_blocks then
    block_labels_at, block_labels = now, {}
    local listed = rex.session.list_blocks{}
    for _, entry in ipairs(listed and listed.blocks or {}) do
      if entry.block_id and entry.label and entry.label ~= "" then block_labels[entry.block_id] = entry.label end
    end
  end
  return block_labels[(block:gsub("@[^@]+$", ""))]
end
local generic_roles = { [""] = true, shell = true, agent = true, terminal = true }
-- A short name for a person or agent: its agent label, else its pane label, else
-- a pane name of at most 20 cells. The full pane name stays in record details.
local function pane_actor(agent, name, block)
  local role = (agent or ""):gsub(" %(board%)$", "")
  if not generic_roles[role] then
    if named_pane(name) and name ~= role and ui.width(name) <= 20 then return name .. " · " .. role end
    return role
  end
  local label = block_label(block)
  if named_pane(label) and not generic_roles[label] then return label end
  if not named_pane(name) then return agent end
  if ui.width(name) <= 20 then return name end
  -- Cut a long pane title at a word boundary rather than mid-word.
  local short = ""
  for word in name:gmatch("%S+") do
    local next_short = short == "" and word or short .. " " .. word
    if ui.width(next_short) > 20 then break end
    short = next_short
  end
  return short ~= "" and short or ui.fit_head(name, 20)
end
local function actor(item) return pane_actor(item.agent, item.pane_name, item.block_id) end
local function author(item) return person(actor(item), item.block_id) end
local function owner_name(item) return pane_actor(item.owner_agent, item.owner_pane_name, item.owner_block) end
local function owner(item) return person(owner_name(item), item.owner_block) end
local function contact(item)
  return named_pane(item.pane_name) and author(item) or author(item) .. "  ·  " .. item.block_id
end

local function pane_field(item)
  local name = item.pane_name
  if named_pane(name) then
    return { icon = "▣", label = "Pane", value = name }
  end
  -- Older events can lack a snapshot. Only look up contacts belonging to this host.
  local id, host = item.block_id:match("^([^@]+)@(.+)$")
  if (host and host == route.origin) or (not host and not remote) then
    local state = rex.session.list_blocks and rex.session.list_blocks{}
    for _, block in ipairs(state and state.blocks or {}) do
      if block.block_id == (id or item.block_id) then
        name = ui.text(ui.pane_name(rex, block)):gsub("^\226[\160-\163][\128-\191]%s+", "")
        if named_pane(name) then
          return { icon = "▣", label = "Current pane", value = name }
        end
        break
      end
    end
  end
  return { icon = "▣", label = "Rex block", value = item.block_id }
end

local notice, notice_until
local function board_route(width)
  local host = remote and (route.host or board) or route.origin
  if not (ui.host and ui.host.route) then
    return host and { { text = host, icon = (remote and server or laptop):match("%S+") } } or nil
  end
  -- The shared route badge: where this pane runs, how the board is reached
  -- and the host it lives on (ui.host.route).
  -- A board routed to the master host (#275) names that host; this host may be
  -- anything. route.master and route.read_only come from the store's reply.
  -- A pane inside ssh works on that machine: name it and the board folder there.
  local place, opts, extra = nil, { icons = rex.args.icons, name = route.origin }, nil
  local folder = pane_remote and rex.args.repository
  if route.master and route.master ~= route.origin then
    place = ui.host.remote_place(route.master)
    if route.read_only then extra = { text = "read-only" } end
  elseif folder then
    place = ui.host.remote_place(folder.host)
    opts.name, extra = nil, folder.path and folder.path ~= "" and { text = folder.path, tail = true } or nil
  elseif remote and host then
    place, opts.alias = ui.host.remote_place(host), board
  elseif host then
    place = ui.host.here(rex)
  else
    return
  end
  local function segments(room)
    local list = ui.host.route(place, math.max(room, ui.host.badge_min), opts) or {}
    if route.read_only and list[#list] and list[#list].mode == "ssh" then list[#list].style = "warning" end
    return list
  end
  local function cells(list)
    local total = 0
    for _, s in ipairs(list) do total = total + ui.width(s.text) + 5 end
    return total
  end
  -- The activity ribbon is secondary to the board badge: changed rows already
  -- glow, so narrow panes skip it, and wider ones cap it at 40% of the header
  -- with a gap before the badge.
  if notice and width >= 60 then
    local room = math.floor(width * 0.4)
    local badge = segments(width - room - 2)
    local message = notice.byline
    if room >= ui.width(message) + 10 and notice.title ~= "" then message = message .. " · " .. notice.title end
    local list = { { text = ui.fit_head(message, room) } }
    if cells(badge) <= width - room then
      for _, s in ipairs(badge) do list[#list + 1] = s end
    end
    return list
  end
  local list = segments(width)
  if extra and cells(list) + ui.width(extra.text) + 5 <= width then list[#list + 1] = extra end
  return list
end
local function board_location(width)
  if not state or not state.project then return board_route(width) end
  local title = state.project_title or ("Project #" .. state.project)
  local label = ui.fit_head(title, math.max(1, width - 2))
  local segments = { { text = label, icon = "◈" } }
  local room = width - ui.width(label) - 6
  if room >= 18 then
    for _, segment in ipairs(board_route(room) or {}) do segments[#segments + 1] = segment end
  end
  return segments
end
-- While the master is unreachable the store answers from the clone's copy:
-- say so, and when it was last in sync, instead of failing every read.
local function read_only_message()
  if not route.read_only then return end
  local since = type(route.last_sync) == "string" and route.last_sync:match("T(%d%d:%d%d)") or nil
  return "Board on " .. (route.master or "the master host") .. " is unreachable · read-only"
    .. (since and " since " .. since or "") .. " · F3 Retry"
end
local function expire_notice(now)
  if notice_until and now >= notice_until then
    notice, notice_until = nil, nil
    return true
  end
end

local function reader_body(reader)
  return ui.column{ ui.rule{ segments = board_location, icons = rex.args.icons }, reader }
end
local function layout_reader(self, _, height)
  self.body[1].hidden = height < 3 or (not remote and not route.origin)
end

local function attribution(item)
  if item.coordinator then return "Lead", actor(item.coordinator), item.coordinator.block_id, item.coordinator.pane_name end
  if item.kind == "task" and item.owner_block and item.owner_block ~= "" then
    return "Owner", owner_name(item), item.owner_block, item.owner_pane_name
  end
  return "Updated by", actor(item), item.block_id, item.pane_name
end

local project_tasks -- Defined once the tree collection exists.
-- Lane totals per project from a background list read, for trees whose lanes
-- are not all loaded yet: project id -> { completed, total, lanes }.
local lane_totals, lane_totals_revision, lane_job = {}, nil, nil
local lane_titles = {} -- lane id -> title, from the same background read
local function progress_count(item)
  local units = children[item.kind]
  return ("%d/%d %s"):format(item.completed, item.total, item.total == 1 and units:sub(1, -2) or units)
end
local function summary(item)
  if item.kind == "task" then return item.effective_status end
  local count = progress_count(item)
  return item.effective_status == "open" and count or count .. "  ·  " .. item.effective_status
end

local function row_parts(item)
  if item.relation then
    return item.satisfied == 1 and "✓" or "◌", tone(item), item.title, item.relation .. "  ·  " .. item.effective_status
  elseif item.kind == "comment" then
    return "›", "info", first_line(item.description), contact(item)
  end
  local detail = summary(item)
  if item.kind == "task" and item.owner_agent ~= "" then detail = detail .. "  ·  " .. owner(item) end
  return icon(item), color(item), item.title, detail
end

local function tree_active() return state and state.tab == "tree" end
local function lists_work()
  return tree_active() or (state.tab == "work" and (state.kind == "project" or state.kind == "lane"))
end
local finished = ui.checkbox{ label = "&Finished", short = "Fin", shortcut = "F7",
  action = "toggle_finished", checked = not rex.args.hide_finished }
local function has_children(item)
  return item.kind ~= "task" and item.total > (finished.checked and 0 or item.completed)
end

local tree_kinds = { project = "Project", lane = "Lane", task = "Task" }
local task_phases = { ["in progress"] = "In progress", ["in review"] = "In review",
  integrating = "Integrating", blocked = "Manually blocked" }
local other_statuses = { todo = "To do", backlog = "Backlog", superseded = "Superseded", cancelled = "Cancelled" }
local function blocker_label(item)
  local b = item.blocker
  if b then
    local more = b.count > 1 and (" (+" .. (b.count - 1) .. " more)") or ""
    return "Blocked by " .. b.kind .. " #" .. b.id .. more .. " · " .. first_line(b.title)
  end
  if item.effective_status == "unmet prerequisites" then return "Waiting on prerequisites" end
end

local function task_activity(lines, item, phase, blocked, indent, width)
  local claimed = item.owner_block and item.owner_block ~= ""
  if phase or claimed then
    local work = { indent }
    if phase then work[#work + 1] = { phase, tone(item) } end
    if claimed then
      local name = owner_name(item)
      if not name or name == "" then name = item.owner_block end
      local label = phase and " · Owner " or "Claim held by "
      if phase and ui.measure(work) + ui.width(label .. name) > width then
        lines[#lines + 1] = work
        work, label = { indent }, "Owner "
      end
      work[#work + 1] = { label, "muted" }
      work[#work + 1] = { name, "info" }
      local badge, ink = machine(item.owner_block)
      if badge then
        if ui.measure(work) + ui.width(badge) + 2 > width then
          lines[#lines + 1] = work
          work = { indent }
        end
        work[#work + 1] = { (#work > 1 and "  " or "") .. badge, ink }
      end
    elseif phase ~= "Manually blocked" then
      work[#work + 1] = { " · Unassigned", "muted" }
    end
    lines[#lines + 1] = work
  end
  if blocked then lines[#lines + 1] = { indent, { blocked, "warning" } } end
end

-- Done/total as a meter with an eighth-cell edge, then the count in muted ink
-- (success once everything is closed).
local function progress_spans(item, cells, label_width, compact)
  local completed, total, label = item.completed, item.total, progress_count(item)
  local tasks_done, tasks = project_tasks(item)
  if tasks_done then
    completed, total = tasks_done, tasks
    label = ("%d/%d %s"):format(tasks_done, tasks, tasks == 1 and "task" or "tasks")
  end
  if compact then label = completed .. "/" .. total end
  local done = total > 0 and completed >= total
  local spans = ui.meter_spans(cells, total > 0 and completed / total or 0, { style = "accent", done = "success" })
  if label_width then label = label .. string.rep(" ", math.max(0, label_width - ui.width(label))) end
  spans[#spans + 1] = { "  " .. label, done and "success" or "muted" }
  return spans
end
local function progress_row(item, width, indent)
  local spans = progress_spans(item, width)
  if indent then table.insert(spans, 1, indent) end
  return spans
end

-- Compact (phone) rows: one line each, shallow indents instead of guides,
-- and no number, byline or meter. The mark and its colour carry the status;
-- the preview below the tree and Enter give the rest.
local function compact_tree_row(item, width, flat)
  local first = {}
  if not flat then
    first[1] = { item.kind == "lane" and "  " or item.kind == "task" and "      " or "", "divider" }
    if item.kind ~= "task" then
      first[#first + 1] = { not has_children(item) and "  " or item.folded and "▸ " or "▾ ", "muted" }
    end
  end
  first[#first + 1] = { icon(item) .. " ", color(item) }
  if item.kind == "task" and item.icon and item.icon ~= "" then
    first[#first + 1] = { item.icon .. " ", item.color ~= "" and item.color or "accent" }
  end
  local right = {}
  if item.watching then right[#right + 1] = { "◉", "info" } end
  if item.kind == "task" then
    if (item.priority or 0) >= 80 then right[#right + 1] = { "P" .. item.priority, "muted" } end
  elseif item.total == 0 then
    right[#right + 1] = { "empty", "faint" }
  else
    local tasks_done, tasks = project_tasks(item)
    right[#right + 1] = { (tasks_done or item.completed) .. "/" .. (tasks or item.total),
      (item.completed >= item.total and item.total > 0) and "success" or "muted" }
  end
  local tail = {}
  for i, span in ipairs(right) do
    if i > 1 then tail[#tail + 1] = " " end
    tail[#tail + 1] = span
  end
  local room = width - ui.measure(first) - (#tail > 0 and ui.measure(tail) + 2 or 0)
  local title = item.title ~= "" and item.title or (item.kind .. " #" .. item.id)
  first[#first + 1] = { ui.fit_head(title, math.max(4, room)), item.kind == "task" and "text" or "title" }
  if #tail > 0 then
    first[#first + 1] = string.rep(" ", math.max(1, width - ui.measure(first) - ui.measure(tail)))
    for _, span in ipairs(tail) do first[#first + 1] = span end
  end
  return { first }
end

-- Where a row's fold arrow sits, counting the two-cell selection gutter.
local function fold_arrow_column(item)
  if item.kind ~= "lane" then return 3 end
  return ui.compact() and 5 or 6
end

local function tree_row(item, width, flat)
  if ui.compact() then return compact_tree_row(item, width, flat) end
  local branch = item.last_child and "└─ " or "├─ "
  local guide = ""
  if not flat then
    if item.kind == "lane" then guide = branch
    elseif item.kind == "task" then guide = (item.last_lane and "   " or "│  ") .. branch end
  end
  local first = { { guide, "divider" } }
  if not flat and item.kind ~= "task" then
    first[#first + 1] = { not has_children(item) and "  " or item.folded and "▸ " or "▾ ", "muted" }
  end
  first[#first + 1] = { icon(item) .. " ", color(item) }
  if item.kind == "task" and item.icon and item.icon ~= "" then
    first[#first + 1] = { item.icon .. " ", item.color ~= "" and item.color or "accent" }
  end
  -- Narrow rows drop the kind word (the mark already says it) and keep the number.
  local narrow = width < 60
  local kind = tree_kinds[item.kind]
  first[#first + 1] = { narrow and "#" .. item.id .. " " or kind .. (width >= 48 and " #" .. item.id or "") .. "  ", "muted" }
  -- From 60 columns a task keeps quiet right-aligned columns, status then
  -- priority ("P90"), and its title gives way first.
  local columns = item.kind == "task" and width >= 60
  local column_width = 2 + 10 + 1 + 4
  local title = item.title
  -- A narrow row keeps a top-band priority (P80 and up) at its right edge.
  local urgent = narrow and item.kind == "task" and (item.priority or 0) >= 80 and "P" .. item.priority or nil
  if columns then
    title = ui.fit_head(title, math.max(8, width - ui.measure(first) - column_width - (item.watching and 12 or 0)))
  elseif urgent then
    title = ui.fit_head(title, math.max(8, width - ui.measure(first) - ui.width(urgent) - 1))
  end
  first[#first + 1] = { title, item.kind == "task" and "text" or "title" }
  local title_span = first[#first]
  if item.watching then first[#first + 1] = { "  ◉ Watching", "info" } end
  local lines = { first }
  local indent = string.rep(" ", ui.width(guide) + ui.width(icon(item)) + (item.kind == "task" and 1 or 3))
  local blocked = blocker_label(item)
  if item.kind == "task" then
    local phase = task_phases[item.effective_status]
    local status = not (phase or blocked) and other_statuses[item.effective_status] or nil
    if columns then
      local priority = item.priority and item.priority ~= 0 and "P" .. item.priority or ""
      local pad = width - ui.measure(first) - column_width + 2
      first[#first + 1] = string.rep(" ", math.max(2, pad))
      first[#first + 1] = { ui.fit_head(status or "", 10) .. string.rep(" ", 10 - ui.width(ui.fit_head(status or "", 10))), tone(item) }
      first[#first + 1] = { " " .. string.rep(" ", 4 - math.min(4, ui.width(priority))) .. priority, "muted" }
    elseif urgent then
      first[#first + 1] = string.rep(" ", math.max(1, width - ui.measure(first) - ui.width(urgent)))
      first[#first + 1] = { urgent, "muted" }
    elseif status then
      first[#first + 1] = { "  " .. status, tone(item) }
    end
    if phase or blocked then
      task_activity(lines, item, phase, blocked, indent, width)
      return lines
    end
  else
    if item.total == 0 then
      first[#first + 1] = { "  · empty", "faint" }
    else
      -- Keep the meter on the title row, right-aligned so lanes line up, when
      -- it fits beside the title; otherwise it takes the row below.
      local cells, label_width = width >= 90 and 12 or 8, 11
      local used = ui.measure(first)
      local pad = width - used - cells - 2 - label_width
      local compact
      if pad < 3 then
        -- Narrow: a 6-cell meter and a bare count stay on the title row; the
        -- title gives way down to 8 cells before the meter takes its own row.
        local tasks_done, tasks = project_tasks(item)
        local count = (tasks_done or item.completed) .. "/" .. (tasks or item.total)
        cells, label_width = 6, ui.width(count)
        local room = width - (used - ui.width(title_span[1])) - cells - 2 - label_width - 2
        if room >= 8 then
          title_span[1] = ui.fit_head(title_span[1], room)
          used, compact = ui.measure(first), true
          pad = width - used - cells - 2 - label_width
        end
      end
      if pad >= 2 then
        first[#first + 1] = string.rep(" ", pad)
        for _, span in ipairs(progress_spans(item, cells, label_width, compact)) do first[#first + 1] = span end
      else
        lines[2] = progress_row(item, math.max(4, math.min(12, math.floor((width - #indent) / 3))), indent)
      end
    end
    if blocked then lines[#lines + 1] = { indent, { blocked, "warning" } } end
  end

  local role, agent, block, pane = attribution(item)
  -- The local board already identifies this machine. Keep routine local
  -- edits in the record history, and leave the tree's bylines for live work and cross-host contacts.
  if not remote and role ~= "Lead" and not (block and block:find("@", 1, true)) then return lines end
  local badge, style = machine(block)
  if not badge and (not pane or pane == "") then return lines end
  badge = badge or ""
  local line = lines[#lines]
  local used = ui.measure(line)
  local name_width = math.max(12, ui.width(agent))
  local needed = 12 + name_width + 2 + ui.width(badge)
  if used + 3 + needed <= width then
    local start = math.max(used + 3, math.min(48, width - needed))
    line[#line + 1] = { string.rep(" ", start - used) .. role .. string.rep(" ", 12 - #role), "muted" }
    line[#line + 1] = { agent .. string.rep(" ", name_width + 2 - ui.width(agent)), "info" }
    line[#line + 1] = { badge, style }
  else
    -- A second line keeps the machine visible even when the title fills its row.
    local inset = math.min(#indent, math.max(0, width - ui.width(badge) - 12))
    local room = width - inset - ui.width(badge) - 2
    local label = room >= #role + 8 and role .. "  " or ""
    lines[#lines + 1] = { { string.rep(" ", inset) .. label, "muted" },
      { ui.fit_head(agent, math.max(0, room - #label)) .. "  ", "info" }, { badge, style } }
  end
  return lines
end

-- A row glows after a live update when anything its row shows has changed.
local function record_signature(item)
  return table.concat({ item.kind or "", item.effective_status or "", tostring(item.priority or ""), item.title or "",
    tostring(item.satisfied or ""), tostring(item.completed or ""), tostring(item.total or ""),
    item.owner_agent or "", item.owner_block or "", tostring(item.watching or "") }, "\31")
end
local records = ui.records{
  highlight_changes = record_signature,
  wheel_select = true, whole_records = true, center_empty = true,
  search_text = function(item)
    local _, _, title, detail = row_parts(item)
    local _, agent, block = attribution(item)
    return table.concat({ title, detail, item.description or "", item.kind or "", item.id or "",
      agent or "", block or "", blocker_label(item) or "" }, " ")
  end,
  format = function(item)
    local glyph, style, title, detail = row_parts(item)
    return { icon = glyph, icon_style = style, label = title, detail = detail }
  end,
  render = function(item, width, _, _, flat)
    if tree_active() and item.kind ~= "comment" then return tree_row(item, width, flat) end
    local glyph, style, title, detail = row_parts(item)
    local first = { { glyph .. "  ", style }, { title, "title" } }
    local second = { { "   " .. detail, tone(item) } }
    if item.total and item.total > 0 and width >= 28 then
      local steps = math.min(12, math.floor(width / 4))
      second = progress_row(item, steps, detail, "   ")
    end
    return { first, second }
  end,
}
-- A project stores lane counts only. When every lane is loaded in the tree,
-- weight its progress by their tasks so closed work shows before a lane ends.
function project_tasks(item)
  if item.kind ~= "project" then return end
  local lanes, completed, total = 0, 0, 0
  for _, row in ipairs(records.items or {}) do
    if row.kind == "lane" and row.parent == item.id then
      lanes, completed, total = lanes + 1, completed + (row.completed or 0), total + (row.total or 0)
    end
  end
  if lanes == item.total and total > 0 then return completed, total end
  local known = lane_totals[item.id]
  if known and known.lanes == item.total and known.total > 0 then return known.completed, known.total end
end
local function event_item(event) return event.kind .. " #" .. event.item end
local function event_change(event)
  local change = event.changes.effective_status or event.changes.status
  return change and change.after and (event.action .. " → " .. change.after) or event.action
end
local history_kinds = icons
-- One-cell glyphs only: a double-width icon would shift every column after it.
local history_actions = {
  created = { "+", "success" }, updated = { "✎", "info" }, deleted = { "✗", "danger" },
  state = { "↻", "info" }, claimed = { "●", "focus" }, prioritized = { "↑", "warning" },
  coordinator = { "◎", "special" }, depend = { "⇢", "accent" }, undepend = { "⇠", "muted" },
  attached = { "⊕", "accent" }, ["artifact updated"] = { "◆", "info" }, detached = { "⊖", "muted" },
  scope = { "▤", "accent" }, unscope = { "▤", "muted" },
  ["delivery reminder"] = { "✉", "warning" }, ["reminder scheduled"] = { "◷", "info" },
  ["reminder cancelled"] = { "×", "muted" },
}
local function history_subject(label, event, width)
  local glyph = history_kinds[event.kind] or "▪"
  if ui.width(glyph .. " " .. label) > width then label = "#" .. event.item end
  return glyph .. " " .. label
end
local function history_change(label, event)
  local glyph = history_actions[event.action]
  local status = event.changes.effective_status or event.changes.status
  if status and (event.action == "state" or event.action == "updated") then
    local after = status.after
    if after == "open" then return { { "○ ", "accent" }, label } end
    if status_icons[after] then return { { status_icons[after] .. " ", colors[after] or "muted" }, label } end
  end
  return { { (glyph and glyph[1] or "·") .. " ", glyph and glyph[2] or "muted" }, label }
end
local next_time_change = math.huge
local function event_time(at, opts)
  local label, next_change = ui.timestamp(at, opts)
  if next_change then next_time_change = math.min(next_time_change, next_change) end
  return label
end
local function title_case(text) return (text:gsub("^%l", string.upper)) end
local inbox_verbs = { claimed = "Claimed task", scope = "Planned edit", unscope = "Removed planned edit",
  attached = "Shared artifact", detached = "Removed artifact", ["artifact updated"] = "Updated artifact",
  depend = "Added prerequisite", undepend = "Removed prerequisite", prioritized = "Changed priority",
  ["delivery reminder"] = "Delivery reminder", ["reminder scheduled"] = "Scheduled reminder",
  ["reminder cancelled"] = "Cancelled reminder" }
local function inbox_action(event)
  local action, ch = event.action, event.changes
  if action == "coordinator" then
    local change = ch.coordinator_block_id or ch.coordinator_agent or {}
    if not change.after or change.after == "" then return "Stepped down as coordinator" end
    if not change.before or change.before == "" then return "Became coordinator" end
    return change.before ~= change.after and "Took over coordination" or "Updated coordinator details"
  end
  if action == "state" then
    if ch.effective_status and ch.effective_status.after then return "Now " .. ch.effective_status.after .. " (automatic)" end
    return "Updated progress (automatic)"
  end
  if action == "updated" and ch.status and ch.status.after then return "Set status to " .. ch.status.after end
  if action == "created" or action == "updated" or action == "deleted" then
    if action == "created" and event.kind == "comment" then return "Left a comment" end
    local verb = ({ created = "Created", updated = "Edited", deleted = "Archived" })[action]
    return verb .. " " .. event.kind
  end
  return inbox_verbs[action] or title_case(action)
end
local function inbox_change(event)
  local changes, action = event.changes, inbox_action(event)
  local field = changes.path or changes.title or changes.location or changes.description
  local value = field and (field.after or field.before)
  if type(value) == "string" and value ~= "" then
    if changes.path then value = value:match("([^/]+)/?$") or value end
    return action .. " · " .. ui.fit_head(first_line(value), 120)
  end
  if changes.priority and changes.priority.after then return action .. " to " .. changes.priority.after end
  if changes.requires then return action .. " #" .. (changes.requires.after or changes.requires.before) end
  return action
end
local function inbox_subject(event)
  local subject = event.notification and event.notification.subject
  if subject then return subject end
  if event.kind == "comment" and event.parent then
    local kind = event.parent == event.project and "project" or event.parent == event.lane and "lane" or "task"
    return { kind = kind, id = event.parent }
  end
  return { kind = event.kind, id = event.item }
end
local function work_label(item)
  return title_case(item.kind) .. " #" .. item.id .. (item.title and item.title ~= "" and " · " .. item.title or "")
end
local function inbox_item(event)
  local item = inbox_subject(event)
  return item.title and item.title ~= "" and item.title or work_label(item)
end
local function delivery_reason(notice)
  local watch = notice and notice.watch
  if notice and notice.direct then return "You contributed to this project and received its delivery reminder." end
  if watch then return "This pane watches " .. watch.kind .. " #" .. watch.id .. (watch.title and watch.title ~= "" and " · " .. watch.title or "") end
  return "This pane receives updates from watched work and project reminders."
end
local function event_table(empty, watched)
  local describe = watched and inbox_change or event_change
  local subject = { title = "Item", value = event_item, min = 10, style = "accent" }
  local change = { title = watched and "What happened" or "Change", value = describe, min = 10, weight = 4 }
  if watched then
    subject.title, subject.value, subject.weight = "Work item", inbox_item, 3
    change.format = function(label, event, width)
      if event.changes.path then
        local verb = inbox_action(event) .. " · "
        local filename = label:sub(#verb + 1)
        if width > ui.width(verb) + 6 then
          label = verb .. ui.fit_tail(filename, width - ui.width(verb) - 2)
        end
      end
      return history_change(label, event)
    end
  else subject.format, change.format = history_subject, history_change end
  local columns = {
    watched and change or subject, watched and subject or change,
    { title = "When", key = "at", min = 8, weight = 2,
      format = function(at, _, width) return event_time(at, { width = width }) end },
    { title = "Agent", value = actor, min = 6, min_columns = 42, style = "info",
      -- Pane labels share an "agent-" prefix; drop it before truncating a narrow cell.
      format = function(name, _, width)
        if ui.width(name) > width and name:match("^agent%-.") then return name:sub(7) end
        return name
      end },
    { title = "Host", value = function(e) return machine(e.block_id) or "" end, min = 12, min_columns = 64, align = "right",
      style = function(e) local _, style = machine(e.block_id) return style or "muted" end },
  }
  if watched then
    change.min, subject.min = 15, 12
    columns[3].min, columns[3].fit, columns[3].min_columns = 8, 10, 48
    columns[4].min, columns[4].min_columns = 9, 64
    columns[5].min, columns[5].fit = 7, 24
  else
    subject.min, subject.fit = 8, 22
    change.min, change.fit = 8, 32
    columns[3].min, columns[3].fit = 8, 23
    -- Compact panes give the change the Agent column's room; Enter shows who.
    columns[4].min, columns[4].min_columns = 11, 60
    columns[5].min, columns[5].fit = 7, 26
  end
  for _, column in ipairs(columns) do column.sortable = not watched end
  return ui.table{
    highlight_changes = true,
    wheel_select = true, center_empty = true, empty = empty, columns = columns,
    search_text = function(event)
      return table.concat({ event_item(event), watched and work_label(inbox_subject(event)) or "", describe(event), event.at, actor(event),
        event.block_id or "", event.id }, " ")
    end,
  }
end
local history = event_table("No history", false)
local actor_colors = { "accent", "info", "special", "success", "warning" }
local milestones = { claim = "●", handoff = "⇄", review = "◇", finish = "✓", comment = "›",
  artifact = "◆", dependency = "⇢", coordination = "◎", release = "○", file = "▤", work = "▪" }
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
  local name = actor(peer)
  if name == actor(e) then name = name .. " · " .. short_contact(peer.block_id)
  else name = person(name, peer.block_id) end
  return (e.previous_owner and "Previously claimed by " or "Work claimed by ") .. name
end
local function contribution_text(e)
  return table.concat({ e.at, actor(e), e.summary, e.subject_kind .. " #" .. e.subject_id,
    e.subject_title, contribution_note(e), e.block_id }, "  ")
end
local function actor_label(graph, name, block)
  if graph.name_block[name] == false then return name .. " · " .. short_contact(block) end
  return person(name, block)
end

local timeline = ui.list{
  draggable = true, center_empty = true, empty = "No contributions yet",
  search_text = function(e) return e.category .. " " .. contribution_text(e) end,
}
local set_timeline_items, select_event = timeline.set_items, timeline.select
function timeline:select(index)
  self.panned, self.extra_pan = false, nil
  select_event(self, index)
end

function timeline:set_items(items)
  -- Anchor a detached viewport to real identities. Loading older events shifts
  -- chronological column numbers; a new agent can also shift the sorted lanes.
  local anchor, old_lane
  if self.panned and self.query == self.graph_query and self.pitch then
    anchor = self.rows[self.event_count - math.floor(self.x / self.pitch)]
    old_lane = self.lanes[1 + math.floor(self.y / self.stride)]
  end
  set_timeline_items(self, items)
  self.graph_query, self.layout, self.edges = self.query, nil, {}
  local lanes, lane_index, lane_names, name_block = {}, {}, {}, {}
  self.lanes, self.lane_index, self.lane_names, self.name_block = lanes, lane_index, lane_names, name_block
  self.event_count = #self.rows
  if self.more_item and items[#items] == self.more_item then self.event_count = self.event_count - 1 end
  local newer, found = {}, false
  for i = 1, self.event_count do
    local row = self.rows[i]
    local e = row.item
    local name = actor(e)
    if name_block[name] == nil then name_block[name] = e.block_id
    elseif name_block[name] ~= e.block_id then name_block[name] = false end
    if not lane_names[e.block_id] then
      lanes[#lanes + 1] = e.block_id
      lane_names[e.block_id] = name
    end
    if newer[e.subject_id] then self.edges[#self.edges + 1] = { i, newer[e.subject_id] } end
    newer[e.subject_id] = i
    if anchor and row.id == anchor.id then
      self.x = (self.event_count - i) * self.pitch + self.x % self.pitch
      found = true
    end
  end
  table.sort(lanes, function(a, b)
    if lane_names[a] == lane_names[b] then return a < b end
    return lane_names[a] < lane_names[b]
  end)
  for i, block in ipairs(lanes) do lane_index[block] = i end
  if old_lane and lane_index[old_lane] then
    self.y = (lane_index[old_lane] - 1) * self.stride + self.y % self.stride
  end
  self.panned = found
  if self.extra_pan and found then self.x = math.max(0, self.x - self.extra_pan) end
  self.extra_pan = nil
end

local function graph_layout(graph, h, with_caption)
  local caption = with_caption and (h >= 15 and 6 or h >= 8 and 3 or 0) or 0
  local room = math.max(1, h - caption)
  local axis = room >= 6 and 2 or 0
  local plot = room - axis
  -- Small splits retain both sides of a handoff using a two-line node.
  local card = plot >= math.min(2, #graph.lanes) * 5 - 1 and plot >= 4 and 4 or plot >= 2 and 2 or 1
  local stride = card + 1
  local rows = math.max(1, math.min(plot, #graph.lanes * stride))
  return { axis = axis, card = card, stride = stride, height = axis + rows, caption = caption }
end

local function clamp_offset(pos, limit)
  return math.max(0, math.min(pos, limit))
end

function timeline:pan(dx, dy)
  if not self.pitch then return false end
  self.panned = true
  local target = self.x + dx
  if self == timeline and dx < 0 then state.more_error = nil end
  self.extra_pan = self == timeline and target < 0 and state.next_cursor and math.min(-target, self.pitch) or nil
  self.x, self.y = clamp_offset(target, self.max_x), clamp_offset(self.y + dy, self.max_y)
  return true
end

function timeline:draw(w, h)
  local lines, n = {}, self.event_count or 0
  local selected = math.min(self.index, n)
  local current = self.rows[selected] and self.rows[selected].item
  local lanes, lane_index, lane_names = self.lanes, self.lane_index, self.lane_names
  self.node_hits, self.nav_hits = {}, {}
  if w < 1 or h < 1 then return lines end
  if not current then self:draw_empty(lines, w, h) return lines end
  local layout = self.layout
  if not layout or layout.height ~= h then layout = graph_layout(self, h) end
  local axis, card_h, stride = layout.axis, layout.card, layout.stride
  -- Compact panes narrow the agent column and widen the cards, so one event
  -- reads in full with a glimpse of its neighbour.
  local compact = ui.compact()
  local gutter = compact and math.min(math.floor(w / 5), 9) or math.min(math.floor(w / 4), 21)
  local plot, rows = w - gutter, layout.height - axis
  local card = math.max(1, compact and math.min(30, plot - 8) or math.min(21, plot))
  local pitch = card + 5
  local selected_x, selected_y = (n - selected) * pitch, (lane_index[current.block_id] - 1) * stride
  local function offset(previous, old_step, step, size, visible, selected, extent)
    local pos = previous or 0
    if old_step and step ~= old_step then
      pos = math.floor(pos / old_step) * step + math.min(pos % old_step, step - 1)
    end
    if not self.panned then pos = math.min(selected, math.max(pos, selected + extent - visible)) end
    return clamp_offset(pos, size - visible)
  end
  local world_w, world_h = (n - 1) * pitch + card, #lanes * stride
  self.x = offset(self.x, self.pitch, pitch, world_w, plot, selected_x, card)
  self.y = offset(self.y, self.stride, stride, world_h, rows, selected_y, card_h)
  self.max_x, self.max_y = math.max(0, world_w - plot), math.max(0, world_h - rows)
  self.pitch, self.stride = pitch, stride
  local first = 1 + math.floor(self.x / pitch)
  local last = math.min(n, 1 + math.floor((self.x + plot - 1) / pitch))
  self.first_event, self.visible = first, last - first + 1
  local grid = {}
  for y = 1, layout.height do grid[y] = {} end
  -- Plot coordinates are local to the viewport. Only materialize visible cells,
  -- including the visible segment of an edge whose endpoints are both offscreen.
  local function put(x, y, glyph, style)
    if grid[y] and x >= 1 and x <= plot then grid[y][x] = { glyph, style } end
  end
  local function text_at(x, y, text, ink)
    if not grid[y] then return end
    local previous
    for ch in ui.text(text):gmatch(ui.utf8_char) do
      local size = ui.width(ch)
      if size == 0 then
        if previous then previous[1] = previous[1] .. ch end
      else
        previous = nil
        if x >= 1 and x + size - 1 <= plot then
          previous = { ch, ink }
          grid[y][x] = previous
          if size == 2 then grid[y][x + 1] = { "", ink } end
        end
        x = x + size
        if x > plot + 1 then break end
      end
    end
  end
  local function pos(index)
    return (n - index) * pitch + 1 - self.x, (lane_index[self.rows[index].item.block_id] - 1) * stride + axis + 1 - self.y
  end
  local function horizontal(x1, x2, y, glyph, ink)
    if y <= axis or y > layout.height then return end
    for x = math.max(1, x1), math.min(plot, x2) do put(x, y, glyph, ink) end
  end
  local function edge(pair, active)
    local ax, ay = pos(pair[1])
    local bx, by = pos(pair[2])
    if ax > plot or bx < 1 then return end
    local ink = active and "accent" or "muted"
    local bar, upright = active and "━" or "─", active and "┃" or "│"
    local source = ax + card
    local port = card_h == 4 and 1 or 0
    by = by + port
    if pair[1] - pair[2] > 1 then
      -- Leave a distant predecessor through its bottom port. Running along
      -- the lane center would imply a connection to every intervening card.
      ay = ay + card_h
      source = ax + math.floor(card / 2)
      if ay > axis then put(source, ay, active and "┗" or "╰", ink) end
      source = source + 1
    else
      ay = ay + port
    end
    local bend = bx - 3
    horizontal(source, bend - 1, ay, bar, ink)
    if ay ~= by then
      if ay > axis then put(bend, ay, ay < by and (active and "┓" or "╮") or (active and "┛" or "╯"), ink) end
      for y = math.max(axis + 1, math.min(ay, by) + 1), math.min(layout.height, math.max(ay, by) - 1) do
        put(bend, y, upright, ink)
      end
      if by > axis then put(bend, by, ay < by and (active and "┗" or "╰") or (active and "┏" or "╭"), ink) end
    else
      horizontal(bend, bend, ay, bar, ink)
    end
    horizontal(bend + 1, bx - 2, by, bar, ink)
    if by > axis then put(bx - 1, by, "▶", ink) end
  end
  for _, active in ipairs({ false, true }) do
    for _, pair in ipairs(self.edges) do
      if (self.rows[pair[1]].item.subject_id == current.subject_id) == active then edge(pair, active) end
    end
  end

  local function draw_card(index, e, x, y)
    local selected = index == self.index
    local ink = selected and "focus" or actor_color(e.block_id)
    local body = selected and "title" or "text"
    local action = (milestones[e.category] or "○") .. " " .. e.summary
    local subject = "#" .. e.subject_id .. " " .. e.subject_title
    local function label(s, width) return ui.fit_head(s, math.max(0, width), true) end
    local box
    if card_h == 4 and card >= 5 then
      local rule = string.rep(selected and "━" or "─", card - 2)
      local side = selected and "┃" or "│"
      box = { { (selected and "┏" or "╭") .. rule .. (selected and "┓" or "╮"), ink },
        { side .. label(action, card - 2) .. side, ink },
        { side .. label(subject, card - 2) .. side, body },
        { (selected and "┗" or "╰") .. rule .. (selected and "┛" or "╯"), ink } }
    else
      local compact = card >= 5 and ("[" .. label(action, card - 2) .. "]") or label(action, card)
      box = { { compact, selected and "button" or ink } }
      if card_h > 1 then box[2] = { label(subject, card), body } end
    end
    for k, line in ipairs(box) do
      local ry = y + k - 1
      if ry > axis and ry <= layout.height then
        text_at(x, ry, line[1], line[2])
        local hits = self.node_hits[ry] or {}
        for col = math.max(1, x), math.min(plot, x + card - 1) do hits[gutter + col] = index end
        self.node_hits[ry] = hits
      end
    end
  end
  for rank = first, last do
    local index = n + 1 - rank
    local e = self.rows[index].item
    local x, y = pos(index)
    -- Only whole tick labels: a time cut by the pane edge reads as a wrong time.
    if axis > 0 and x >= 1 and x + 7 <= plot then text_at(x, 2, e.at:sub(12, 19), "muted") end
    draw_card(index, e, x, y)
  end
  if axis > 0 then
    local date = self.rows[n + 1 - first].item.at:sub(1, 10)
    local finish = self.rows[n + 1 - last].item.at:sub(1, 10)
    if date ~= finish then date = date .. " – " .. finish end
    local title = ui.fit_head(date .. " UTC", w)
    local controls, space = {}, w - ui.width(title) - 2
    local function control(label, action)
      local size = ui.width(label) + (#controls > 0 and 2 or 0)
      if size <= space then
        controls[#controls + 1] = { label, action }
        space = space - size
      end
    end
    if selected_x + card <= self.x or selected_x >= self.x + plot or
      selected_y + card_h <= self.y or selected_y >= self.y + rows then control("◎ Locate", "locate") end
    if self.x > 0 or (self == timeline and state.next_cursor) then control("← Older", "pan_left") end
    if self.x < self.max_x then control("Newer →", "pan_right") end
    local spans = { { title, "title" }, string.rep(" ", math.max(0, space + 2)) }
    local col = ui.measure(spans) + 1
    for i, button in ipairs(controls) do
      if i > 1 then spans[#spans + 1] = "  " col = col + 2 end
      spans[#spans + 1] = { button[1], "accent" }
      for x = col, col + ui.width(button[1]) - 1 do self.nav_hits[x] = button[2] end
      col = col + ui.width(button[1])
    end
    lines[1] = ui.line(w, spans)
  end
  for y = axis > 0 and 2 or 1, layout.height do
    local wy = self.y + y - axis - 1
    local block = y > axis and lanes[1 + math.floor(wy / stride)]
    local label, ink = "", "muted"
    if y == 2 and axis > 0 then label = "Agent"
    elseif block then
      local line = wy % stride - (card_h == 4 and 1 or 0)
      if line == 0 then label, ink = lane_names[block], actor_color(block)
      elseif line == 1 then label = ui.fit_tail(short_contact(block), math.max(0, gutter - 1)) end
    end
    local spans = { { ui.fit_head(label, math.max(0, gutter - 1), true), ink } }
    if gutter > 0 then spans[#spans + 1] = { "│", "divider" } end
    local run, last_ink = {}, nil
    for x = 1, plot do
      local cell = grid[y][x]
      local style = cell and cell[2] or "muted"
      if last_ink and style ~= last_ink then spans[#spans + 1] = { table.concat(run), last_ink } run = {} end
      run[#run + 1] = cell and cell[1] or " "
      last_ink = style
    end
    spans[#spans + 1] = { table.concat(run), last_ink }
    lines[y] = ui.line(w, spans)
  end
  return lines
end

local timeline_handle = timeline.handle
local function handle_timeline(self, key, y, x, click)
  if not self:current() then return timeline_handle(self, key, y, x, click) end
  if key == "click" then
    self.drag_x, self.drag_y = x, y
    local index = self.node_hits and self.node_hits[y] and self.node_hits[y][x]
    local action = y == 1 and self.nav_hits and self.nav_hits[x]
    self.pressed = action and { action = action } or index and
      { id = self.rows[index].id, click = click or ui.item_click(self, key) } or nil
    return true
  end
  if key == "locate" then self:select(self.index) return true end
  if key == "drag" and self.drag_x then
    self.pressed = nil
    local dx, dy = self.drag_x - x, self.drag_y - y
    self.drag_x, self.drag_y = x, y
    return self:pan(dx, dy)
  end
  if key == "pan_left" or key == "wheel_up" then return self:pan(-self.pitch, 0) end
  if key == "pan_right" or key == "wheel_down" then return self:pan(self.pitch, 0) end
  if key == "pan_up" or key == "pan_down" then return self:pan(0, key == "pan_up" and -self.stride or self.stride) end
  if key == "left" or key == "right" then
    self:select(self.index + (key == "left" and 1 or -1))
    return true
  end
  if key == "up" or key == "down" then
    local lane = self.lane_index[self:current().block_id] + (key == "up" and -1 or 1)
    local best
    for i, row in ipairs(self.rows) do
      if row.item.block_id == self.lanes[lane] and (not best or math.abs(i - self.index) < math.abs(best - self.index)) then
        best = i
      end
    end
    self:select(best or self.index)
    return true
  end
  return timeline_handle(self, key, y, x, click)
end

timeline.handle = handle_timeline

-- A search has its own graph viewport and lane index. Its continuation is a
-- selectable row below the plot, outside the time axis and event hit boxes.
function timeline:source_results(opts)
  local results = ui.list(opts)
  results.set_items, results.select, results.pan = self.set_items, self.select, self.pan
  function results:draw(w, h, focus)
    self.more_y = self.event_count < #self.rows and h > 0 and h or nil
    local lines = timeline.draw(self, w, self.more_y and h - 1 or h)
    if self.more_y then
      for i = #lines + 1, h - 1 do lines[i] = string.rep(" ", w) end
      lines[h] = ui.list_row(w, { label = "↓  Load more", style = "accent" }, self.index == #self.rows, focus)
    end
    return lines
  end
  function results:handle(key, y, x, click)
    if key == "click" then
      local action = y == 1 and self.nav_hits[x]
      if action then return handle_timeline(self, action) end
      local index = y == self.more_y and #self.rows or self.node_hits[y] and self.node_hits[y][x]
      if not index then return false end
      self:select(index)
      return (click or ui.item_click(self, key))(self, self.rows[index].id)
    end
    return timeline_handle(self, key, y, x, click)
  end
  return results
end

local inbox = event_table({ title = "No unread notifications", short = "No unread notifications",
  actions = { { "⌃W", "Watch work in Progress" } } }, true)
-- Lane names come from the Progress rows already loaded; unknown lanes keep their number.
local function lane_name(task)
  for _, row in ipairs(records.items or {}) do
    if row.kind == "lane" and row.id == task.lane then return row.title end
  end
  return lane_titles[task.lane] or "Lane #" .. tostring(task.lane)
end
local ready = ui.table{
  wheel_select = true, center_empty = true,
  empty = { title = "No tasks ready to claim", actions = { { "Tab", "Progress shows what is blocked" } } },
  columns = {
    { title = "Ready to claim", key = "title", min = 12, weight = 4 },
    { title = "Lane", value = lane_name, min = 8, fit = 28, style = "accent" },
    { title = "Pri", value = function(t) return t.priority and t.priority ~= 0 and "P" .. t.priority or "" end,
      width = 4, align = "right", style = "muted" },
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
    { title = "Claimed by", value = owner, min = 10, style = "info" },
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
    { title = "Added by", value = author, min = 8 },
  },
}
local collections = { timeline = timeline, history = history, inbox = inbox, ready = ready, scopes = scopes,
  conflicts = conflicts, artifacts = artifacts }
local list = records
local tabs = ui.tabs{ items = {}, divider_segments = board_location, icons = rex.args.icons,
  options = function() if lists_work() then return { finished } end end }
local heading = ui.status{}

local function command(request, viewer, source_label)
  request.directory, request.repository = rex.args.directory, rex.args.repository
  request.board = board
  local args = { rex.args.source_block or rex.block_id,
    (source_label or rex.args.source_label or "Agent Tasks") .. " (board)" }
  if viewer then args[#args + 1] = "--viewer" end
  return backend.command({ exec = rex.exec }, "tasks", args), { stdin = assert(rex.json.encode(request)), timeout = (remote and 16 or 8) + (request.timeout or 0) }
end

local decode
-- Refresh lane_totals once per board revision without blocking input: start
-- the read, then collect it on a later tick.
local function poll_lane_totals()
  if lane_job then
    if lane_job:running() then return false end
    local data = decode(lane_job:wait())
    lane_job = nil
    if not data or type(data.items) ~= "table" then return false end
    local totals = {}
    for _, lane in ipairs(data.items) do
      lane_titles[lane.id] = lane.title
      local entry = totals[lane.parent] or { completed = 0, total = 0, lanes = 0 }
      entry.completed, entry.total = entry.completed + (lane.completed or 0), entry.total + (lane.total or 0)
      entry.lanes = entry.lanes + 1
      totals[lane.parent] = entry
    end
    lane_totals = totals
    return true
  end
  -- Remote boards would pay an SSH round trip per revision; they keep lane counts.
  local on_ready = state.tab == "ready"
  if remote or not (tree_active() or on_ready) or state.id or not state.revision or lane_totals_revision == state.revision then return false end
  if type(rex.exec) ~= "table" or not rex.exec.start then return false end
  local wanted = false
  if on_ready then
    for _, task in ipairs(ready.items or {}) do
      if not lane_titles[task.lane] then wanted = true break end
    end
  end
  for _, row in ipairs(records.items or {}) do
    if row.kind == "project" and row.total > 0 then
      local lanes = 0
      for _, other in ipairs(records.items) do
        if other.kind == "lane" and other.parent == row.id then lanes = lanes + 1 end
      end
      if lanes < row.total then wanted = true break end
    end
  end
  if not wanted then return false end
  lane_totals_revision = state.revision
  local argv, opts = command({ op = "list", kind = "lane", limit = 100 }, true)
  lane_job = rex.exec.start(argv, opts)
  return false
end
function decode(result, err)
  if not result or not result.ok then
    return nil, first_line(err or (result and result.stderr)) or "Tracker unavailable"
  end
  return rex.json.decode(result.stdout)
end

local function call(request)
  -- A board writes on behalf of its opener. A rename since opening applies to this contribution.
  request.pane_name = rex.args.source_pane_name
  local source = rex.args.source_block or rex.block_id
  local label
  local state = rex.session.list_blocks and rex.session.list_blocks{}
  for _, block in ipairs(state and state.blocks or {}) do
    if block.block_id == source then
      request.pane_name = ui.pane_name(rex, block)
      label = block.label
      break
    end
  end
  return decode(rex.exec(command(request, false, label)))
end

local live_reads = true
local function fetch(view, request, foreground, apply)
  if not foreground and view.pending_read then return false end
  if live_reads and not foreground and request.since and type(rex.exec) == "table" and rex.exec.start then
    -- A long wait costs one store process per 50 s on an unchanged board; any
    -- change still returns at once.
    request.timeout = 50
  end
  local argv, opts = command(request, true)
  local started = view:read_async(argv, opts, function(result, err)
    last_poll = os.time()
    local data, failure = decode(result, err)
    if not data and (request.timeout or request.live) and failure and failure:find("Unknown field", 1, true) then
      live_reads, request.timeout, request.live = false, nil, nil
      return fetch(view, request, foreground, apply)
    end
    if data and data.route then route = data.route end
    local change = data and data.activity
    if change then
      notice = { byline = change.summary .. " #" .. change.subject_id .. " · " .. actor(change),
        title = change.subject_title or "" }
      notice_until = os.time() + 10
    end
    return apply(data, failure) or change ~= nil
  end, foreground)
  if request.timeout and view.pending_read then view.pending_read.revision_wait = true end
  return started
end

local function styled(text, style) return { { text, style } } end
local function parent_label(item)
  if not item.parent then return end
  local kind = item.parent == item.project and "Project" or item.parent == item.lane and "Lane"
    or item.kind == "comment" and "Task" or "Parent"
  return kind .. " #" .. item.parent
end

local field_icons = { effective_status = "◐", status = "◐", satisfied = "✓", completed = "✓",
  total = "Σ", priority = "↑", requires = "⇢", parent = "⊢", project = icons.project, lane = icons.lane,
  block_id = "▣", owner_block = "▣", agent = "♙", owner_agent = "♙", pane_name = "▣",
  owner_pane_name = "▣", title = "≡", location = "↗", path = "⌁", repo = glyph("repo"), artifact = "◆" }
local function event_document(event, pane)
  local changes = event.changes
  local created = event.action == "created"
  local comment = event.kind == "comment"
  local actions = { state = "Status changed", depend = "Dependency added", undepend = "Dependency removed",
    attached = "Artifact attached", detached = "Artifact detached", scope = "File scope added",
    unscope = "File scope removed", coordinator = "Coordinator changed", prioritized = "Priority changed" }
  local subject = title_case(event_item(event))
  local parent = parent_label(event)
  if comment then subject = subject .. " " .. event.action .. (parent and " on " .. parent or "")
  else subject = subject .. "  ·  " .. (actions[event.action] or title_case(event.action)) end
  local stamp = event_time(event.at, { precise = true })
  local byline = { { (rex.args.notification and "By " or "") .. author(event), "info" }, { "  ·  " .. stamp, "muted" } }
  if parent and not comment then byline[#byline + 1] = { "  ·  " .. parent, "muted" } end
  local sections = {}
  local body = changes.description
  if body then
    local has_after = body.after and body.after ~= ""
    if has_after then
      sections[#sections + 1] = { title = comment and "Message" or "Description", paragraphs = { body.after } }
    end
    if body.before and body.before ~= "" then
      local prefix = has_after and "Previous " or "Removed "
      sections[#sections + 1] = { title = prefix .. (comment and "message" or "description"), paragraphs = { body.before } }
    end
  end
  -- Creation snapshots include identity fields already shown in the byline and context.
  local identity = { id = event.item, kind = event.kind, parent = event.parent,
    agent = event.agent, block_id = event.block_id, pane_name = event.pane_name }
  local keys = {}
  for key, change in pairs(changes) do
    local shown = identity[key] ~= nil and identity[key] == change.after or
      ((key == "project" or key == "lane") and change.after == event.parent)
    local coordinator = rex.args.notification and event.action == "coordinator" and key:match("^coordinator_")
    if key ~= "description" and not coordinator and not (created and shown and change.before == nil) then
      keys[#keys + 1] = key
    end
  end
  table.sort(keys)
  local fields = {}
  local names = { repo = "Repository", path = "File or directory" }
  for _, key in ipairs(keys) do
    local change = changes[key]
    local label = rex.args.notification and names[key] or title_case((key:gsub("_", " ")))
    local field = { icon = field_icons[key], label = label }
    local before = change.before ~= nil and change.before ~= ""
    local after = change.after ~= nil and change.after ~= ""
    if before and after and change.before ~= change.after then
      field.transition = change
    elseif after then field.value = change.after
    elseif before then field.value = tostring(change.before) .. " (removed)"
    else field.value, field.style = "Cleared", "muted" end
    fields[#fields + 1] = field
  end
  pane.gap = #keys > 0
  fields[#fields + 1] = pane
  sections[#sections + 1] = { title = #keys > 0 and (created and "Details" or "Changes") or nil, fields = fields }
  local message = comment and body and (body.after ~= "" and body.after or body.before)
  local context
  if rex.args.notification then
    event.notification = rex.args.notification
    subject = inbox_action(event)
    context = { { label = "Work item", value = work_label(inbox_subject(event)) },
      { label = "Why here", value = delivery_reason(event.notification) } }
    local previous = changes.coordinator_agent and changes.coordinator_agent.before
    if previous and previous ~= "" then context[#context + 1] = { label = "Previous coordinator", value = previous } end
  end
  return ui.detail_document{ title = subject, byline = byline, fields = context, sections = sections }, message ~= "" and message or nil
end

-- Read the immutable event by ID so archived records and long comments retain their original text.
if rex.args.event_id then
  local body = ui.rich_text{ word_wrap = true, max_width = 96 }
  local current, pane, message, revision
  local function render()
    next_time_change = math.huge
    local rows
    rows, message = event_document(current, pane)
    body:set_content(rows, true)
    return true
  end
  local event_view = ui.app{
    body = reader_body(body), focus = body, on_layout = layout_reader,
    selection_value = function() return message or (body.value ~= "" and body.value) end,
    hints = { ui.select_hint, ui.close_hint }, shortcuts = ui.reader_shortcuts{ title = rex.args.notification and "Notification" or "History" },
    on_refresh = function(self)
      return fetch(self, { op = "event", id = rex.args.event_id, live = live_reads or nil }, true, function(event, err)
        self.message = err
        if event then
          current, pane = event, pane_field(event)
          revision = event.revision
          render()
        end
        return true
      end)
    end,
    -- Probe for a newer revision every second in use, 10 s idle, 30 s hidden.
    auto_refresh = { every = 1, idle_every = 10, hidden_every = 30, run = function(self)
      if current and revision then
        fetch(self, { op = "revision", id = current.item, since = revision }, false, function(data)
          if data then revision = data.revision end
          return false
        end)
      end
      return false
    end },
    on_tick = function(self, now)
      local expired = expire_notice(now)
      -- Without the run loop's scheduler (embedded or tests), probe from the tick.
      local fetched = not self.refresh_state and current and revision and now - last_poll >= 1 and
        fetch(self, { op = "revision", id = current.item, since = revision }, false, function(data)
          if data then revision = data.revision end
          return false
        end)
      return (current and now >= next_time_change and not body:selection() and render()) or fetched or expired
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
  local body = ui.rich_text{ word_wrap = true, max_width = 96 }
  local revision, watch_revision, location
  local function read(self, quiet)
    return fetch(self, { op = "screen", tab = tab, id = rex.args.record_id,
      limit = 1, cursor = id > 1 and id - 1 or nil,
      since = quiet and revision or nil, since_watch = quiet and watch_revision or nil },
      not quiet, function(data, err)
      self.message = err
      if not data then revision = nil return true end
      if quiet and data.revision == revision and data.watch_revision == watch_revision then return false end
      revision, watch_revision = data.revision, data.watch_revision
      local entry = data.items and data.items[1]
      location = entry and entry.id == id and (artifact and entry.location or entry.path)
      local document
      if not location then
        document = { byline = artifact and "Artifact no longer attached" or "File scope no longer declared" }
      elseif artifact then
        document = { title = entry.title, byline = { { entry.kind, "accent" }, { "  ·  " .. author(entry), "info" } },
          fields = { { icon = "↗", label = "Location", value = entry.location }, pane_field(entry) },
          sections = { { title = "Description", paragraphs = entry.description ~= "" and { entry.description } or nil } } }
      else
        document = { title = label, fields = { { icon = "⌁", label = "File or directory", value = entry.path },
          { icon = glyph("repo"), label = "Repository", value = entry.repo } } }
      end
      body:set_content(ui.detail_document(document), true)
      return true
    end)
  end
  local entry_view = ui.app{
    selection_value = function() return location end,
    body = reader_body(body), focus = body, on_layout = layout_reader,
    hints = { ui.select_hint, ui.close_hint }, shortcuts = ui.reader_shortcuts{ title = label },
    on_refresh = function(self) read(self) end,
    -- Re-read every second in use, 10 s idle, 30 s hidden.
    auto_refresh = { every = 1, idle_every = 10, hidden_every = 30, run = function(self) read(self, true) return false end },
    on_tick = function(self, now)
      local expired = expire_notice(now)
      -- Without the run loop's scheduler (embedded or tests), read from the tick.
      return (not self.refresh_state and now - last_poll >= 1 and read(self, true)) or expired
    end,
  }
  entry_view:on_refresh()
  return entry_view:run{ id = "tasks-entry", app = "rex-tasks" }
end

local function event_line(event)
  local text = event.kind .. " #" .. event.item .. " " .. event.action
  if event.status then text = text .. " → " .. event.status end
  return text .. "  ·  " .. author(event)
end

local function excerpt(comment) return comment.body .. (comment.truncated and "…" or "") end

local function recent_lines(item)
  local comments, history = {}, {}
  for _, c in ipairs(item.recent_comments or {}) do
    comments[#comments + 1] = excerpt(c) .. "  ·  " .. author(c)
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

local preview = ui.rich_text{ word_wrap = true }
local preview_rule = ui.rule()
function preview:layout(item, w, budget)
  local comments, history = recent_lines(item)
  local activity = table.concat(comments, "\n") .. "\0" .. table.concat(history, "\n")
  if self.item == item and self.revision == state.revision and self.description == item.description
    and self.activity == activity and self.layout_width == w and self.budget == budget
    and self.titled == self.show_title and self.compact == ui.compact() then return end
  self.compact = ui.compact()
  self.item, self.revision, self.description, self.activity = item, state.revision, item.description, activity
  self.titled = self.show_title
  self.layout_width, self.budget = w, budget
  if ui.compact() then return self:compact_layout(item, w, budget) end
  local fields = {
    { icon = "◐", label = "Status", value = title_case(item.effective_status), style = tone(item) },
  }
  if item.kind == "project" or item.kind == "lane" then
    local tasks_done, tasks = project_tasks(item)
    local value = progress_count(item)
    if tasks_done then value = value .. "  ·  " .. tasks_done .. "/" .. tasks .. " tasks" end
    fields[#fields + 1] = { icon = "◴", label = "Progress", value = value }
  end
  local function add(glyph, label, value, empty)
    local span = field_text(value, empty)
    fields[#fields + 1] = { icon = glyph, label = label, value = span[1], style = span[2] }
  end
  -- Bound the description before measuring it. Only a pane's worth can be seen here.
  local description = item.description or ""
  local stop = (budget + 2) * w * 4
  if #description > stop then
    while description:byte(stop + 1) and description:byte(stop + 1) >= 128
      and description:byte(stop + 1) < 192 do stop = stop + 1 end
    description = description:sub(1, stop) .. "…"
  end
  add("≡", "Description", description, "No description")
  add(icons.comment, "Comments", table.concat(comments, "\n"), "No comments yet")
  add("↻", "History", table.concat(history, "\n"), "No changes yet")

  local doc = {}
  local room = budget - 1 -- Leave a row for the divider above the preview.
  if room > #fields and self.show_title ~= false then
    local id = "   " .. item.kind .. " #" .. item.id
    local glyph = icon(item) .. "  "
    local title = ui.fit_head(item.title, math.max(1, w - 1 - ui.width(glyph .. id)))
    doc[1] = { { glyph, color(item) }, { title, "title" },
      { ui.fit_head(id, math.max(0, w - 1 - ui.width(glyph .. title))), "muted" } }
    room = room - 1
  end

  -- Measure the actual property list. Its value column, hanging indents and
  -- stacked labels on narrow panes come from the same layout used for display.
  local group = ui.field_list(fields)
  local sample = ui.rich_text{ word_wrap = true, paragraphs = { group } }
  sample:prepare(w)
  local row, ranges = 1, {}
  for i, field in ipairs(sample.fields) do
    local first = row
    while sample.rows[row + 1] and sample.rows[row + 1].start <= field.body do row = row + 1 end
    -- Reserve the label (which can wrap) and at least one row of its value.
    room = room - (row - first + 1)
    ranges[i] = { visible = row }
    repeat row = row + 1 until not sample.rows[row] or sample.rows[row].start > field.stop
    ranges[i].last = row - 1
  end
  -- Separate the heading and activity groups when the pane has space.
  for _, i in ipairs({ 1, #fields - 1, #fields }) do
    if room > 0 and (i > 1 or doc[1]) then fields[i].gap, room = true, room - 1 end
  end
  -- Share the remaining lines so a long description cannot push history out.
  while room > 0 do
    local prior = room
    for _, range in ipairs(ranges) do
      if room > 0 and range.visible < range.last then
        range.visible, room = range.visible + 1, room - 1
      end
    end
    if room == prior then break end
  end
  for i, range in ipairs(ranges) do
    if range.visible < range.last then
      local last = sample.rows[range.visible]
      local body = sample.fields[i].body
      local start = math.max(body, last.start)
      local tail = ui.fit_head(sample.value:sub(start + 1, last.stop), math.max(0, last.room - 1))
      fields[i].value = sample.value:sub(body + 1, start) .. tail:gsub("…$", "") .. "…"
    end
  end
  doc[#doc + 1] = group
  self:set_content(doc)
  self:prepare(w)
  self.height = math.min(#self.rows, budget - 1)
end

-- Compact panes: the full title the tree row cut, one status line, and as
-- much description as fits. Comments and history wait behind Enter.
function preview:compact_layout(item, w, budget)
  local status = { { icon(item) .. " ", color(item) }, { title_case(item.effective_status), tone(item) },
    { "  ·  " .. item.kind .. " #" .. item.id, "muted" } }
  if item.kind == "project" or item.kind == "lane" then
    local tasks_done, tasks = project_tasks(item)
    status[#status + 1] = { "  ·  " .. progress_count(item), "muted" }
    if tasks_done then status[#status + 1] = { "  ·  " .. tasks_done .. "/" .. tasks .. " tasks", "muted" } end
  else
    local blocked = blocker_label(item)
    if blocked then status[#status + 1] = { "  ·  " .. blocked, "warning" } end
  end
  -- Name who holds the item, with the machine when it is another one.
  local role, agent, block = attribution(item)
  if role ~= "Updated by" and agent and agent ~= "" then
    status[#status + 1] = { "  ·  " .. role .. " ", "muted" }
    status[#status + 1] = { person(agent, block), "info" }
  end
  local doc = { { { item.title ~= "" and item.title or item.kind .. " #" .. item.id, "title" } }, status }
  local description = (item.description or ""):gsub("%s+$", "")
  -- Bound the description before measuring it; only a pane's worth can show.
  local stop = (budget + 2) * w * 2
  if #description > stop then
    while description:byte(stop + 1) and description:byte(stop + 1) >= 128
      and description:byte(stop + 1) < 192 do stop = stop + 1 end
    description = description:sub(1, stop)
  end
  local offset = 0
  for _, paragraph in ipairs(doc) do
    for _, span in ipairs(paragraph) do offset = offset + #span[1] end
    offset = offset + 1
  end
  doc[#doc + 1] = { { description ~= "" and description or "No description", description ~= "" and "text" or "muted" } }
  self:set_content(doc)
  self:prepare(w)
  local limit = budget - 1
  if description ~= "" and #self.rows > limit and limit >= 3 then
    -- End the visible description on a whole word with an ellipsis.
    local last = self.rows[limit]
    local shown = self.value:sub(offset + 1, math.max(offset, last.stop)):gsub("%s*%S*$", "")
    doc[#doc] = { { shown .. "…", "text" } }
    self:set_content(doc)
    self:prepare(w)
  end
  self.height = math.max(0, math.min(#self.rows, limit))
end

local function metadata(item)
  local group = item.kind ~= "task"
  local rows = {}
  if group then
    local bar = progress_spans(item, 12)
    if item.effective_status ~= "open" then bar[#bar + 1] = { "  ·  " .. item.effective_status, tone(item) } end
    rows[#rows + 1] = bar
  else
    rows[#rows + 1] = styled(icon(item) .. " " .. title_case(item.effective_status), tone(item))
    if item.priority ~= nil then rows[#rows + 1] = "Priority " .. item.priority end
    if item.effective_status ~= item.status then rows[#rows + 1] = "Workflow · " .. item.status end
    if item.superseded_by then rows[#rows + 1] = "Superseded by #" .. item.superseded_by end
  end
  local function byline(label, agent, block, name)
    rows[#rows + 1] = { { label .. " ", "muted" }, { person(agent, block), "info" } }
    if not named_pane(name) then rows[#rows + 1] = styled(block, "muted") end
  end
  rows[#rows + 1] = ""
  if item.coordinator then
    byline("Coordinator", actor(item.coordinator), item.coordinator.block_id, item.coordinator.pane_name)
  end
  if item.owner_block ~= "" and item.owner_block == item.block_id and owner_name(item) == actor(item) then
    byline("Claimed and last updated by", actor(item), item.block_id, item.pane_name)
  else
    if item.owner_block ~= "" then byline("Claimed by", owner_name(item), item.owner_block, item.owner_pane_name) end
    byline("Last updated by", actor(item), item.block_id, item.pane_name)
  end
  return { title = group and "Progress" or "Status", paragraphs = rows }
end

local function comment_rows(item)
  local rows = {}
  for i, c in ipairs(item.recent_comments or {}) do
    if i > 1 then rows[#rows + 1] = "" end
    rows[#rows + 1] = styled(author(c), "info")
    rows[#rows + 1] = excerpt(c)
  end
  if #rows == 0 then rows[1] = styled("No comments yet", "muted") end
  return { title = "Recent comments", paragraphs = rows }
end

local function history_rows(item, now)
  local rows, prior, last_stamp = {}
  for _, event in ipairs(item.recent_history or {}) do
    local stamp = event.at:sub(1, 19)
    if not prior or actor(prior) ~= actor(event) or prior.block_id ~= event.block_id or last_stamp ~= stamp then
      if prior then rows[#rows + 1] = "" end
      rows[#rows + 1] = styled(author(event) .. " · " .. event_time(event.at, { now = now }), "muted")
    end
    local action = event.action == "state" and "Status changed" or title_case(event.action)
    if event.status then
      action = (event.action == "state" and "" or action .. " ") .. "→ " .. title_case(event.status)
    end
    rows[#rows + 1] = title_case(event_item(event)) .. " " .. action
    prior, last_stamp = event, stamp
  end
  if #rows == 0 then rows[1] = styled("No changes yet", "muted") end
  return { title = "Recent history", paragraphs = rows }
end

local details = ui.rich_text{ word_wrap = true, max_width = 96 }
local function describe(item, keep_position)
  details.as_of = details:selection() and details.as_of or os.time()
  local body = field_text(item.description, item.kind == "comment" and "Empty comment" or "No description")
  if item.kind == "comment" then
    local parent = parent_label(item)
    local latest = (item.recent_history or {})[1]
    local byline = { { latest and latest.action == "created" and "Posted by " or "Last updated by ", "muted" },
      { author(item), "info" } }
    if latest and latest.at then
      byline[#byline + 1] = { "  ·  " .. event_time(latest.at, { now = details.as_of }), "muted" }
    end
    if parent then byline[#byline + 1] = { "  ·  " .. parent, "muted" } end
    if not keep_position or not details.pane then details.pane = pane_field(item) end
    details:set_content(ui.detail_document{ byline = byline, sections = {
      { title = "Message", paragraphs = { { body } } }, { fields = { details.pane } },
    } }, keep_position)
    return
  end
  details:set_content(ui.detail_document{ columns = 2, sections = {
    { title = "Description", paragraphs = { { body } } }, metadata(item), comment_rows(item),
    history_rows(item, details.as_of),
  } }, keep_position)
end

local function select_list(keep_list)
  list = collections[state.tab] or records
  if not keep_list then
    list:set_items({})
    list:filter("")
  end
  state.next_cursor, state.revision, state.watch_revision = nil, nil, nil
  state.advance, state.more_error, state.fold_request = nil, nil, nil
end
local function configure_tabs(keep_list)
  select_list(keep_list)
  local kind = state.kind
  local items = {}
  local function add(key, label, short, glyph)
    items[#items + 1] = { key = key, label = label, short = short, icon = glyph }
    if key == state.tab then tabs.index = #items end
  end
  if kind then add("details", "&Details", "Det", "≡") end
  if not kind then
    add("tree", "&Progress", "Prog", glyph("progress"))
  elseif kind ~= "comment" then
    local name = ({ project = "&Lanes", lane = "Tas&ks", task = "&Comments" })[kind]
    add("work", name, nil, "▦")
  end
  if kind == "project" or kind == "lane" then add("comments", "&Comments", "Chat", "›") end
  if kind == "project" or kind == "task" then add("dependencies", "&Prerequisites", "Deps", "⇢") end
  if kind == "task" then
    add("scopes", "File &scopes", "Files", "▤")
    add("conflicts", "Co&nflicts", "Conf", "⊘")
  end
  if kind and kind ~= "comment" then add("artifacts", "&Artifacts", "Art", "⌁") end
  if kind and kind ~= "comment" then add("timeline", "&Timeline", "Time", "◷") end
  add("history", "&History", "Hist", glyph("history"))
  if not kind then
    add("timeline", "&Timeline", "Time", glyph("time"))
    add("inbox", "&Notifications", "Notif", glyph("notification"))
    add("ready", "&Ready", nil, glyph("ready"))
  end
  tabs.items = items
end

local function open_pane(label, options)
  options.directory, options.repository = rex.args.directory, rex.args.repository
  options.board = rex.args.board
  options.icons = rex.args.icons
  options.source_block = rex.args.source_block or rex.block_id
  options.source_label = rex.args.source_label
  options.source_pane_name = rex.args.source_pane_name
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
  open_pane(label, { record_id = item.id, record_kind = item.kind, hide_finished = not finished.checked or nil })
end
function history:on_open(item)
  open_pane("History #" .. item.id .. " · " .. event_item(item), { event_id = item.id })
end
function inbox:on_open(item)
  open_pane("Notification #" .. item.id .. " · " .. inbox_action(item),
    { event_id = item.id, notification = item.notification or { subject = inbox_subject(item) } })
end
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

local function source_label(item)
  if list == timeline then return contribution_text(item) end
  if list == history then return event_item(item) .. "  " .. event_change(item) end
  if list == inbox then return inbox_change(item) .. "  " .. work_label(inbox_subject(item)) end
  if list == scopes or list == conflicts then return item.repo .. "  " .. item.path end
  if list == artifacts then return item.title .. "  " .. item.location end
  return title_case(item.kind or "task") .. " #" .. item.id .. "  " ..
    (item.kind == "comment" and first_line(item.description) or item.title or "")
end

local function board_search()
  return {
    title = (state.project_title or "Board") .. " · " .. ui.caption(tabs:current().label), label = source_label,
    open = function(item) list:on_open(item) end,
    run = function(page, query, cursor, done)
      local argv, opts = command({ op = "search", id = state.id or state.project, tab = state.tab, actor_event = state.actor_event,
        hide_finished = lists_work() and not finished.checked or nil,
        query = query, cursor = cursor, limit = 100 }, true)
      return ui.read_search_json(page, argv, opts, done)
    end,
  }
end
records.source_search = board_search
for _, view in pairs(collections) do view.source_search = board_search end

local function waiting_for_page()
  return app.loading and not state.keep_content
end

local batch_size = 25

-- Refresh the loaded prefix as one snapshot. A continuation normally reads only
-- the next batch. If the board changed between reads, rebuild from the start.
local function load_page(options)
  options = options or {}
  local quiet, extend, fold = options.quiet, options.extend, options.fold
  if quiet and app.pending_read then return false end
  local folded = fold or state.folded
  local step = math.max(batch_size, math.min(100, (app.height or 0) - tabs.height))
  local target = math.max(batch_size, #list.items + (extend and step or 0))
  local items, snapshot, restarted = {}, nil, false
  local check_anchor = not fold and not options.after
  local function failed(err)
    if extend then state.more_error = true end
    if not extend and not quiet and (not fold or not state.keep_content) then
      state.unavailable, state.revision = true, nil
    end
    state.fold_request, state.advance, failure = nil, nil, err or "Cannot read task tracker"
    return true
  end
  if not quiet then
    state.fold_request = fold
    state.keep_content = options.keep_content and not waiting_for_page() and state.revision ~= nil and not state.unavailable
    state.more_error, failure = nil, nil
    if not extend then state.advance = nil end
  end
  local function read(cursor, probe)
    local request = { op = "screen", id = state.id or state.project, tab = state.tab,
      hide_finished = lists_work() and not finished.checked or nil,
      limit = math.min(100, target - #items), cursor = cursor,
      actor_event = state.tab == "timeline" and state.actor_event or nil,
      since = probe and state.revision or nil, since_watch = probe and state.watch_revision or nil,
      -- Only stores that returned a stamp understand it.
      stamp = probe and state.stamp or nil }
    if tree_active() and next(folded) then
      local ids = {}
      for id in pairs(folded) do ids[#ids + 1] = tostring(id) end
      request.folded = table.concat(ids, ",")
    end
    return fetch(app, request, not quiet, function(data, err)
      if not data then return failed(err) end
      if data.deleted then
        app.closed = true
        return true
      end
      if data.stamp then state.stamp = data.stamp end
      if probe and data.revision == state.revision and data.watch_revision == state.watch_revision then
        local recovered = failure ~= nil
        failure, state.more_error = nil, nil
        return recovered
      end
      if snapshot and (data.revision ~= snapshot.revision or data.watch_revision ~= snapshot.watch_revision) then
        if restarted then return failed("Board changed while loading. Scroll or refresh to retry.") end
        items, snapshot, restarted = {}, nil, true
        return read(nil)
      end
      snapshot = data
      local batch = data.items or {}
      for _, item in ipairs(batch) do items[#items + 1] = item end
      if data.next_cursor and (#batch == 0 or cursor == data.next_cursor) then return failed("Invalid continuation cursor") end
      if data.next_cursor and #items >= target and check_anchor and (not extend or restarted) then
        check_anchor = false
        -- New rows ahead of the selection can push it just beyond our previous
        -- window. Look one batch farther without chasing a deleted item forever.
        local anchor = list:current()
        if anchor then
          local found = false
          for _, item in ipairs(items) do
            if item.id == anchor.id then found = true break end
          end
          if not found then target = target + step end
        end
      end
      if data.next_cursor and #items < target then return read(data.next_cursor) end

      state.revision, state.watch_revision = data.revision, data.watch_revision
      state.item, state.next_cursor = data.item, data.next_cursor
      if state.project and data.item then state.project_title = data.item.title end
      state.fold_request, state.more_error, state.unavailable, failure = nil, nil, nil, nil
      if tree_active() then
        -- Each continuation repeats its ancestors in context. Our prefix already contains them.
        state.folded = folded
        local last_lane = {}
        for _, item in ipairs(items) do
          item.folded = folded[item.id]
          if item.kind == "lane" then last_lane[item.id] = item.last_child end
          item.last_lane = last_lane[item.lane]
        end
      end
      -- Only a live update marks changed rows; opening a tab, paging, folding
      -- and filters rebuild the list quietly.
      if (quiet and not extend and not fold) or not list.quietly then list:set_items(items)
      else list:quietly(list.set_items, items) end
      if state.tab == "details" and data.item then describe(data.item) end
      if options.after then options.after() end
      local advance = state.advance
      state.advance = nil
      if advance and list:current() and list:current().id == advance.id
        and list.query == advance.query and app.focus == advance.focus then
        local goal = list.index + advance.step
        list:select(goal)
        if state.next_cursor and goal > #list.rows then
          advance.id, advance.step = list:current().id, goal - #list.rows
          state.advance = advance
        end
      end
      return true
    end)
  end
  if extend then
    for i, item in ipairs(list.items) do items[i] = item end
    snapshot = { revision = state.revision, watch_revision = state.watch_revision }
    return read(state.next_cursor)
  end
  return read(nil, quiet)
end

function finished:on_change()
  load_page{ fold = state.fold_request }
  if app.source then app.source:schedule() end
end

local function load_more()
  if state.next_cursor and not app.loading and not state.unavailable then
    return load_page{ keep_content = true, extend = true }
  end
end

local function first_row() list:select(1) end

function tabs:on_change(item)
  app:end_source()
  state.actor_event, state.actor_name = nil, nil
  state.tab = item.key
  select_list()
  load_page{ after = first_row }
end

local function comment(target)
  if target.kind == "comment" then return end
  local parent = target.id
  local editor = ui.editor{ value = "", word_wrap = true }
  local heading = ui.status{
    left = { { icon(target) .. "  ", color(target) }, { "Comment on ", "muted" }, { target.title, "title" } },
    right = { { target.kind .. " #" .. target.id, "muted" } },
  }
  local form = ui.app{
    selection_value = function() return editor.value end,
    body = ui.column{ heading, ui.rule(), ui.label{ height = 1, style = "muted", text = function()
      return editor.value == "" and "Note for the agents · F2 posts · Esc cancels" or ""
    end }, editor },
    focus = editor, bracketed_paste = true, keys = { F2 = "save", ["\19"] = "save", ["[115;5u"] = "save" },
    hints = { { "F2", "Post", "success" }, { "Esc", "Cancel", "muted" } },
    shortcuts = ui.edit_shortcuts{ title = "Comment", { "F2", "Post comment", alias = "Ctrl+S" }, { "Esc", "Cancel" } },
  }
  function form:on_key(key)
    if key ~= "save" then return false end
    local result, err = call({ op = "create", kind = "comment", parent = parent, description = editor.value })
    if not result then self.message = err return true end
    app:pop()
    if tree_active() then load_page() return true end
    state.tab = state.kind == "task" and "work" or "comments"
    configure_tabs()
    load_page{ after = function() list:select_id(result.id) end }
    return true
  end
  app:push(form)
end

-- Enter on a Progress row moves into its preview when that shows the record.
local function focuses_details(page)
  return tree_active() and page.focus == list and not preview.hidden and list:current() ~= nil
end

local keys = {
  F4 = "comment", F5 = "local_board", F7 = "toggle_finished", F9 = "preview",
  ["\20"] = "sort_next", ["[116;5u"] = "sort_next", ["\2"] = "sort_reverse", ["[98;5u"] = "sort_reverse",
  ["\15"] = "comment", ["[111;5u"] = "comment",
  ["\23"] = "watch", ["[119;5u"] = "watch", ["\11"] = "ack", ["[107;5u"] = "ack",
  ["\7"] = "timeline_actor", ["[103;5u"] = "timeline_actor",
  ["[57349u"] = "delete",
}
local shortcuts = {
  title = "Agent Tasks",
  { section = "Navigate" },
  { "Tab / Shift+Tab", "Switch tabs" },
  { "↑ ↓", "Select an item and preview its activity" },
  { "Enter", "Open the selected record in a pane below; in Progress, focus its details first" },
  { "Double-click", "Open the record in a pane below" },
  { "F9", "Move between the list and its selectable preview" },
  { "F3", "Refresh immediately" },
  { "F5", "From a pane inside ssh, open this machine's board instead; after the pane moves, open its board" },
  { "Esc", "Close the pane" },
  { section = "Progress" },
  { "← →", "Fold or expand a branch, or move to its parent or first child" },
  { "F7", "Show or hide finished work in Progress, Lanes and Tasks" },
  { section = "Records" },
  { "F4", "Comment on this project, lane or task", alias = "Ctrl+O" },
  { "Ctrl+W", "Watch or unwatch the selected tree item or the open record" },
  { "Drag / Shift+arrows", "Select text in Details and previews" },
  { "Ctrl+T / Ctrl+B", "Sort loaded rows by the next column or reverse the order (notifications stay oldest first)" },
  { "Delete", "Delete the selected or open project", style = "danger" },
  { section = "Timeline" },
  { "Drag / Shift+arrows", "Pan across time and agents" },
  { "Wheel / Ctrl+L", "Pan through time / locate the selected event" },
  { "← → / ↑ ↓", "Move through events or between agents" },
  { "Ctrl+G", "Follow the selected agent, or show everyone" },
  { "Ctrl+Enter", "Open the work item from Timeline or Notifications, or the changed record from History" },
  { section = "Notifications" },
  { "Ctrl+K", "Mark this and earlier notifications as read for the opening pane" },
}
local board_body = ui.column{ tabs, records, preview_rule, preview }
-- From the l breakpoint up, Progress shows the tree and its record side by side.
local side_rule = ui.widget({ width = 3, focusable = false }, { draw = function(_, w, h)
  local lines = {}
  -- The rule takes the focus colour while the record beside it has focus.
  local style = app and app.focus == preview and "focus" or ui.theme.border and "border" or "divider"
  for i = 1, h do lines[i] = ui.line(w, { " ", { "│", style } }) end
  return lines
end })
local board_wide = ui.column{ tabs, ui.row{ records, side_rule, preview } }
local function wide_tree(page)
  return tree_active() and page.size ~= nil and page.size:at_least("l") and (page.size.height or 0) >= 12
end
local inbox_heading = ui.status{}
local inbox_reason = ui.label{ style = "info", text = function()
  local e = app:current_item(inbox)
  return e and delivery_reason(e.notification) or ""
end }
local notifications_body = ui.column{ tabs, inbox_heading, inbox, inbox_reason }
local record_body = ui.column{ heading, tabs, records, details, preview_rule, preview }
local loader = ui.loader{}
local board_loading = ui.column{ tabs, loader }
local record_loading = ui.column{ heading, tabs, loader }
local unavailable = ui.list{ focusable = false, center_empty = true,
  empty = { text = "⚠  Board unavailable  ·  F3 to retry", short = "⚠  F3 to retry" } }
app = ui.app{
  body = board_body,
  selection_value = function()
    if waiting_for_page() or state.unavailable then return end
    local item = list:current()
    if state.tab == "details" then item = state.item end
    if not item then return end
    if list == timeline then return contribution_text(item) end
    if list == inbox then return inbox_change(item) .. " · " .. work_label(inbox_subject(item)) end
    if state.tab == "history" then return event_item(item) .. " " .. event_change(item) end
    if state.tab == "scopes" or state.tab == "conflicts" then return item.path end
    if state.tab == "artifacts" then return item.location end
    if item.kind == "comment" then return item.description end
    return (item.kind or "task") .. " #" .. item.id .. " " .. (item.title or "")
  end,
  focus = list, keys = keys, shortcuts = shortcuts, option_strip = tabs,
  search = function(self) if state.tab ~= "details" and self.focus ~= preview and not waiting_for_page() and not state.unavailable then return list end end,
  on_refresh = function() load_page{ keep_content = true } end,
  -- Probe for a new revision every second while in use, every 10 s when idle
  -- and every 30 s in a background tab. The long-poll read stays primary: the
  -- scheduler never overlaps it.
  auto_refresh = { every = 1, idle_every = 10, hidden_every = 30,
    run = function() load_page{ quiet = true } return false end },
  on_tick = function(self, now)
    local expired = expire_notice(now)
    -- Without the run loop's scheduler (embedded or tests), probe from the tick.
    local fetched = (not self.refresh_state and now - last_poll >= 1 and load_page{ quiet = true }) or expired
    fetched = poll_lane_totals() or fetched
    if now < next_time_change then return fetched end
    local reader = state.tab == "details" and details or list == timeline and preview
    if reader and reader:selection() then return fetched end
    next_time_change = math.huge
    if state.tab == "details" and state.item then describe(state.item, true) end
    return true
  end,
}
function app:before_frame()
  local item = state.item
  board_body[2], record_body[3] = list, list
  -- Show the Host column only when a loaded row was made on another machine.
  if list == history or list == inbox then
    local stamped = false
    for _, event in ipairs(list.items or {}) do
      if machine(event.block_id) then stamped = true break end
    end
    local host_column = list.columns and list.columns[#list.columns]
    if host_column and host_column.title == "Host" then
      host_column.base_min_columns = host_column.base_min_columns or host_column.min_columns
      host_column.min_columns = stamped and host_column.base_min_columns or math.huge
    end
  end
  self.body = state.id and record_body or list == inbox and notifications_body or board_body
  records.width = nil
  -- On compact panes the task title leads and the lane name gives way.
  ready.columns[2].fit = ui.compact(self.size and self.size.width or 80) and 14 or 28
  if not state.id and wide_tree(self) then
    self.body = board_wide
    records.width = math.max(48, math.floor((self.size.width - 3) * 0.5))
  end
  heading.left = item and { { icon(item) .. "  ", color(item) }, { item.title ~= "" and item.title or "Comment", "title" } }
  -- Compact panes give the title the room; the footer's Watch box shows watching.
  local compact = ui.compact(self.size and self.size.width or 80)
  local location = item and (compact and "#" .. item.id or item.kind .. " #" .. item.id)
  if item and item.watching and not compact then location = location .. "  ·  Watching" end
  heading.right = location and { { location, "muted" } } or nil
  if item and item.kind == "comment" then
    heading.left, heading.right = { { "›  ", "info" }, { "Comment #" .. item.id, "title" } }, nil
  end
  if waiting_for_page() or state.unavailable then
    local content = self.loading and loader or unavailable
    board_loading[2], record_loading[3] = content, content
    self.body = state.id and record_loading or board_loading
    self.focus, self.counter, self.message = tabs, nil, failure
    self.hints = { ui.keys_hint, ui.views_hint, ui.refresh_hint,
      ui.close_hint }
    return
  end
  local reading = state.tab == "details"
  list.hidden, details.hidden = reading, not reading
  if reading then self.focus = details
  elseif self.focus ~= preview or (not tree_active() and list ~= timeline) then self.focus = list end
  self.counter = not reading and (list:counter() .. (state.next_cursor and "+" or "")) or nil
  self.message = failure or read_only_message()
  self.hints = { ui.keys_hint, ui.views_hint, ui.refresh_hint }
  if reading then self.hints[#self.hints + 1] = ui.select_hint end
  if not reading and list:current() then
    self.hints[#self.hints + 1] = { "↵", focuses_details(self) and (ui.compact() and "Details" or "Focus details") or "Open", "success" }
  end
  local target = tree_active() and list:current() or (state.id and item)
  if target and target.kind ~= "comment" then
    self.hints[#self.hints + 1] = { "F4", "Comment", "info" }
    self.hints[#self.hints + 1] = { "⌃W", "Watch", "info", checked = not not target.watching, action = "watch" }
  end
  if list == inbox and list:current() then self.hints[#self.hints + 1] = { "⌃K", "Mark read through here", "info" } end
  if list == timeline and (list:current() or state.actor_event) then
    if self.focus == preview then self.hints[#self.hints + 1] = ui.select_hint
    else
      table.insert(self.hints, 1, { "Drag/⇧↑↓←→", "Pan", "accent" })
      self.hints[#self.hints + 1] = { "← →", "Events", "accent" }
      self.hints[#self.hints + 1] = { "↑ ↓", "Agents", "accent" }
    end
    self.hints[#self.hints + 1] = { "⌃G", state.actor_name and ("Follow " .. state.actor_name) or "Follow agent", "info",
      checked = state.actor_event ~= nil, action = "timeline_actor" }
  end
  if tree_active() then
    self.hints[#self.hints + 1] = self.focus == preview and ui.select_hint or { "← →", "Fold", "accent", reminder = true }
  end
  if (tree_active() or list == timeline) and not preview.hidden then
    self.hints[#self.hints + 1] = { "F9", self.focus == preview and (tree_active() and "Tree" or "Graph") or "Preview", "info" }
  end
  -- Mark the divider when the preview has focus, since its text has no cursor.
  preview_rule.style = self.focus == preview and "focus" or nil
  preview_rule.badge = self.focus == preview and { { "Details", "focus" } } or nil
  self.hints[#self.hints + 1] = { "Esc", "Close", "muted" }
  local empty = state.tab == "work" and (children[state.kind] or "projects") or state.tab
  if lists_work() and not finished.checked then
    records.empty = tree_active() and { title = "No unfinished work", key = "F7", hint = "Show finished" }
      or "No unfinished " .. empty
  elseif tree_active() then
    -- Name the board that was searched and what makes one appear.
    local place = pane_remote and rex.args.repository
    local where = place and (place.host .. ":" .. (place.path or "")) or nil
    records.empty = {
      title = where and "No Rex Tasks board in " .. where or "No projects on this board yet",
      short = where and "No board on " .. place.host or "No projects yet",
      actions = place and { { "F3", "Refresh" }, { "F5", "Open local board" }, { nil, "Agents start one with op=create kind=project" } }
        or { { "F3", "Refresh" }, { nil, "Agents start one with op=create kind=project" } },
    }
  else
    records.empty = "No " .. empty
  end
end

function app:on_layout(width, height)
  -- Leave room below the title when the tabs, column headings and a data row still fit.
  heading.height = height >= 6 and 2 or 1
  if waiting_for_page() or state.unavailable then return end
  local visible = self.source and self.source.display and self.source.results or list
  if list == inbox then
    local name = rex.args.source_pane_name or rex.args.source_label
    preview.hidden, preview_rule.hidden = true, true
    inbox_heading.left = { { name and name ~= "" and "Unread for " .. ui.fit_head(name, 24) or "Unread for this pane", "title" } }
    if width >= 64 then inbox_heading.left[2] = { "  ·  Watched work and reminders", "muted" } end
    inbox_heading.right = width >= 45 and self:current_item(inbox) and { { "Oldest first", "muted" } } or nil
    inbox_heading.hidden = height < 6
    inbox_reason.hidden = height < 8 or not self:current_item(inbox)
    return
  end
  if list == timeline and self:current_item(list) then
    local h = height - tabs.height - (state.id and heading.height or 0)
    if visible.event_count < #visible.rows then h = h - 1 end
    local layout = h > 0 and graph_layout(visible, h, true)
    visible.layout = layout
    if layout and layout.caption > 0 then
      local event = self:current_item(list)
      local rows = { { { milestones[event.category] .. "  " .. event.summary, "title" },
        { "   " .. actor_label(visible, actor(event), event.block_id), actor_color(event.block_id) } },
        { { event.subject_kind .. " #" .. event.subject_id .. "  ", "accent" }, event.subject_title } }
      local note = contribution_note(event)
      if note ~= "" then rows[#rows + 1] = note end
      preview.as_of = preview:selection() and preview.as_of or os.time()
      rows[#rows + 1] = styled(event_time(event.at, { now = preview.as_of }), "muted")
      if width >= 54 and h - layout.height >= #rows + 3 then
        rows[#rows + 1] = ""
        rows[#rows + 1] = styled("● Claim   ⇄ Handoff   ◇ Review   ◆ Artifact   ✓ Done", "muted")
      end
      preview.item = nil
      preview:set_content(rows)
      preview.hidden, preview_rule.hidden = false, layout.caption < 5
      preview.height = h - layout.height - (preview_rule.hidden and 0 or 1)
      return
    end
  end
  local item = tree_active() and self:current_item(list)
  if item and self.body == board_wide then
    preview.hidden, preview_rule.hidden, preview.show_title = false, true, true
    preview:layout(item, math.max(1, width - records.width - 3), height - tabs.height + 1)
    preview.height = nil
    return
  end
  preview.hidden = not item or height < 9
  preview_rule.hidden = preview.hidden
  if preview.hidden then
    if self.focus == preview then self.focus = list end
    return
  end
  local tree_height = tabs.height
  for _, row in ipairs(visible.rows) do
    tree_height = tree_height + #visible.render(row.item, math.max(0, width - 2))
    if tree_height >= height then break end
  end
  -- Stacked under the tree, the preview skips the title the selected row
  -- already shows, and takes about a third of a tall narrow pane.
  preview.show_title = false
  local share = ui.compact() and 0.3 or 0.45
  local budget = math.max(math.floor(height * share + 0.5), height - tree_height)
  preview:layout(item, width, budget)
end

-- The collection knows its actual viewport after drawing, including variable-height
-- tree rows and the space used by the preview. Request more as the edge comes into view.
local draw_frame = app.frame
function app:frame(w, h)
  while true do
    local frame, row, col = draw_frame(self, w, h)
    if self.source or #self.pages > 0 or self.help_top or not state.next_cursor or (self.pending_read and not self.pending_read.revision_wait)
      or state.more_error or state.unavailable or state.tab == "details" then return frame, row, col end
    local near_end = list.top + (list.visible or 1) >= #list.rows - 1
    if list == timeline then near_end = #list.rows == 0 or (timeline.first_event or 1) <= 2 end
    if not near_end or not load_more() or self.pending_read then return frame, row, col end
  end
end

-- Carry any part of a navigation step past the loaded edge through the read.
-- Mouse events reach this hook only over their own widget.
local function continue_at_edge(widget)
  local handle = widget.handle
  function widget:handle(key, ...)
    local step
    if key == "page_down" then step = math.max(1, self.visible or 1)
    elseif key == "wheel_down" and self ~= timeline then step = 3
    elseif key == (self == timeline and "left" or "down") then step = 1 end
    if step and state.next_cursor and self:current() and self.index + step > #self.rows then
      local remaining = self.index + step - #self.rows
      self:select(#self.rows)
      local id, prior = self:current().id, state.advance
      if prior and prior.id == id and prior.query == self.query and prior.focus == app.focus then
        remaining = remaining + prior.step
      end
      state.advance = { id = id, query = self.query, focus = app.focus, step = remaining }
      load_more()
      return true
    end
    if key ~= "idle" then state.advance = nil end
    return handle(self, key, ...)
  end
end
continue_at_edge(records)
for _, widget in pairs(collections) do continue_at_edge(widget) end

local function move_in_tree(key)
  local item = list:current()
  if not item then return true end
  local branch = has_children(item)
  local requested = state.fold_request or state.folded
  if branch and ((key == "left" and not requested[item.id]) or (key == "right" and requested[item.id])) then
    local fold = {}
    for id in pairs(requested) do fold[id] = true end
    fold[item.id] = key == "left" or nil
    -- Swap the outline and its disclosures in one frame when the response
    -- arrives. set_items keeps the current selection by ID, even if it moved during the read.
    load_page{ keep_content = true, fold = fold }
  elseif key == "left" and item.parent then
    list:select_id(item.parent)
  elseif key == "right" and branch then
    local child = list.rows[list.index + 1]
    if child and child.item.parent == item.id then list:select(list.index + 1)
    elseif state.next_cursor and list.query == "" and list.index == #list.rows then
      records:handle("down")
    end
  end
  return true
end

function records:on_row_click(item, y, x)
  if not tree_active() or not has_children(item) or self.preview_hits[y - 1] == self.index then
    return false
  end
  local arrow = fold_arrow_column(item)
  if x >= arrow and x <= arrow + 1 then
    return move_in_tree((state.fold_request or state.folded)[item.id] and "right" or "left")
  end
end

-- The shared mouse grab routes the final motion, including a release outside
-- the plot. Commit the click only if no motion turned the press into a pan.
local handle_app = app.handle
function app:handle(key, y, x)
  local release = key == "release" and self.grab and self.grab.node == timeline and self.focus == timeline
  local handled = handle_app(self, key, y, x)
  if release then
    local pressed = timeline.pressed
    timeline.pressed = nil
    if pressed and pressed.action then return timeline:handle(pressed.action) end
    if pressed and timeline:select_id(pressed.id) then
      timeline.panned = true
      return pressed.click(timeline, pressed.id)
    end
  end
  return handled
end

local pan_keys = { ["[1;2D"] = "pan_left", ["[1;2C"] = "pan_right",
  ["[1;2A"] = "pan_up", ["[1;2B"] = "pan_down", ["\12"] = "locate", ["[108;5u"] = "locate" }
local app_binding = app.binding
-- A double-click arrives as "open" from inside the click; it opens the record
-- directly, while the Enter key first moves into the Progress preview.
local app_handle, clicking = app.handle, false
function app:handle(key, y, x)
  if key ~= "click" then return app_handle(self, key, y, x) end
  clicking = true
  local ok, handled = pcall(app_handle, self, key, y, x)
  clicking = false
  if not ok then error(handled, 0) end
  return handled
end
function app:binding(raw)
  if self.focus == timeline and #self.pages == 0 and not self.source and not self.help_top and pan_keys[raw] then return pan_keys[raw] end
  return app_binding(self, raw)
end

function app:on_key(key)
  if waiting_for_page() or state.unavailable then
    if key == "tab" or key == "backtab" then return tabs:handle(key) end
    return key ~= "accelerator" and key ~= "click" and key ~= "refresh" and key ~= "quit" and key ~= "close" and key ~= "idle"
  end
  if key == "refresh" and not self.refresh then return load_page() end
  if key == "local_board" and (pane_remote or moved) then
    -- Hand over to the board for where the pane is now (or this machine's
    -- board from an ssh pane), then close.
    local argv = { "rex", "do", "-b", rex.args.source_block or rex.block_id, "open_tasks" }
    if not (moved and moved.kind == "ssh") then argv[#argv + 1] = "local_board=true" end
    local result, err = rex.exec(argv, { timeout = 15 })
    if result and result.ok then self.closed = true
    else self.edit_notice = (result and result.stderr ~= "" and result.stderr:match("[^\n]+")) or err or "Cannot open the local board" end
    return true
  end
  if key == "preview" and not preview.hidden then
    self.focus = self.focus == preview and list or preview
    return true
  end
  -- In Progress the preview already shows the record, so Enter moves into it
  -- first; the next Enter (or a double-click on the row) opens the record pane.
  if key == "open" and not clicking and focuses_details(self) then
    self.focus = preview
    return true
  end
  if self.focus == preview and key == "open" and list:current() then
    -- Return to the tree, so coming back from the record pane continues there.
    if tree_active() then self.focus = list end
    list:on_open(list:current())
    return true
  end
  if tree_active() and (key == "left" or key == "right") then
    if self.focus == preview then return false end
    return move_in_tree(key)
  end
  if list == timeline and (key == "left" or key == "right") then
    if self.focus == preview then return false end
    return timeline:handle(key)
  end
  if key == "tab" or key == "backtab" then return tabs:handle(key) end
  local target = tree_active() and list:current() or (state.id and state.item)
  if key == "comment" and target then comment(target) return true end
  if key == "watch" and target and target.kind ~= "comment" then
    local result, err = call({ op = target.watching and "unwatch" or "watch", id = target.id })
    if result then load_page() else self.edit_notice = err end
    return true
  end
  if key == "ack" and list == inbox and list:current() then
    local id = list:current().id
    local scope = state.project and " in this project" or ""
    self:confirm("Mark this notification and all earlier updates" .. scope .. " as read for this pane?\nIncludes updates hidden by the filter.", function()
      local result, err = call({ op = "ack", cursor = id, project = state.project })
      if not result then self.edit_notice = err return end
      load_page{ after = first_row }
    end)
    return true
  end
  if key == "timeline_actor" and list == timeline then
    local e = list:current()
    if state.actor_event then
      state.actor_event, state.actor_name = nil, nil
    elseif e then
      state.actor_event, state.actor_name = e.id, actor_label(timeline, actor(e), e.block_id)
    else return true end
    load_page{ after = first_row }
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
    records:on_open(list == inbox and inbox_subject(event) or { kind = event.kind, id = event.item })
    return true
  end
  if key == "delete" then
    if target and target.kind == "project" then
      self:confirm("Delete “" .. target.title .. "” and its lanes, tasks and comments?", function()
        local result, err = call({ op = "delete", id = target.id })
        if result then load_page() else failure = err end
      end)
    end
    return true
  end
  return false
end

state = { id = rex.args.record_id, kind = rex.args.record_kind, project = rex.args.project,
  project_title = rex.args.project_title,
  tab = rex.args.record_id and "details" or "tree", folded = {} }
configure_tabs()
load_page()
local root_status = rex.args.board and rex.args.board ~= "local" and "tasks-view-" .. rex.args.board or "tasks-view"
-- Follow the opener pane: when it enters or leaves ssh, say so and offer its
-- board on F5. The open board stays until the user switches.
if not state.id and board == "local" and ui.host and ui.host.follow and rex.args.source_block then
  ui.host.follow(app, { block = rex.args.source_block, interval = 2, on_change = function(self, where)
    local here = pane_remote and rex.args.repository.id or "local"
    local there = where.kind == "local" and "local" or (where.kind == "ssh" and where.ssh and not where.via and where.id) or nil
    moved = there and there ~= here and where or nil
    if moved then
      self.edit_notice = (moved.kind == "local" and "The pane is back on this machine"
        or "The pane is now on " .. (ui.host.label(moved) or moved.label)) .. " · F5 Open its board"
    else
      self.edit_notice = nil
    end
  end })
end
app:run{ id = state.id and "tasks-record" or rex.args.status_id or root_status, app = "rex-tasks" }
