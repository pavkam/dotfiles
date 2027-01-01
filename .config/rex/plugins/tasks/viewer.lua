local ui = ui or dofile(rex.args.ui_path)
local H = {} -- helpers used once, kept off the top level: Rex compiles a viewer as one function with a limit on locals
local viewer_panes = ui:viewer_panes(rex)
-- The store is the backend's tasks module on this machine: the checkout here,
-- or the bundle's copy on another Rex host (ui points dot.backend at it). It
-- forwards to the board's host itself (docs/tasks.md).
local backend = require("dot.backend")
local store = assert(loadfile(ui.plugin_dir() .. "store.lua"))(ui)
local limits = dofile(ui.plugin_dir() .. "limits.lua")(ui)
local images = dofile(ui.plugin_dir() .. "images.lua")(ui)
store.read_pages = dofile(ui.plugin_dir() .. "pages.lua")
local app, state
-- Redirect detached resource views left open across a live reload.
local initial_tab = rex.args.collection
if initial_tab == "dependencies" or initial_tab == "conflicts" then initial_tab = "details" end
if initial_tab == "details" or initial_tab == "scopes" or initial_tab == "artifacts" then
  rex.args.collection = nil
end
local board = rex.args.board
-- A plain SSH pane resolves its repository once. Child panes inherit it.
local pane_remote = type(rex.args.repository) == "table"
local remote = (board and board ~= "local") or pane_remote
-- Set when the opener pane moved to another machine after this board opened.
local moved
-- Until the first reply, reads ask the store which board this pane's agent
-- works on. A board picked here is noted for the pane with its next read.
local locating, picked = rex.args.locate == true, nil
local board_folder = type(rex.args.repository) == "string" and rex.args.repository or rex.args.directory
local function child_status(name)
  return rex.args.board_root and name .. "/" .. rex.args.board_root or name
end
local route = {}

local colors = {
  done = "success", cancelled = "muted", superseded = "muted", todo = "accent",
  ["in progress"] = "focus", ["in review"] = "special", integrating = "info",
  blocked = "danger", ["needs decision"] = "warning", ["unmet prerequisites"] = "warning",
}
-- Tasks draws its own geometric vocabulary, so it always takes the unicode icon set.
local function glyph(kind) return ui.glyphs[kind]:text("unicode") end
local G = ui.glyphs
local icons = { project = glyph("project"), lane = glyph("lane"), task = glyph("task"), comment = glyph("comment") }
local status_icons = {
  backlog = glyph("backlog"), todo = glyph("ready"), blocked = glyph("blocked"), ["needs decision"] = glyph("help"),
  ["unmet prerequisites"] = glyph("time"), ["in progress"] = glyph("doing"), ["in review"] = glyph("reviewing"),
  integrating = glyph("review"), done = glyph("success"), cancelled = glyph("close"), superseded = glyph("superseded"),
}
local children = { project = "lanes", lane = "tasks", task = "comments" }
local function tone(item) return colors[item.effective_status] or "muted" end
-- A lane's mark reports its state: ◇ empty, ◆ open work, ✓ every task closed.
local function lane_state(item)
  if (item.total or 0) == 0 then return "empty" end
  return item.completed >= item.total and "done" or "active"
end
local lane_marks = { empty = { glyph("lane"), "muted" }, active = { glyph("lane_open"), "accent" }, done = { glyph("success"), "success" } }
local function icon(item)
  if item.status == "needs decision" then return glyph("help") end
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
-- A board name is the computer that holds it, or a local name for one. The store
-- finds it over Mesh and qualifies bare authority contacts before they reach this viewer.
local function nerd(kind) return ui.glyphs[kind]:text("nerd") end
local laptop, server, workstation = nerd("local") .. "  ", nerd("host") .. "  ", nerd("desktop") .. "  "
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
local function machine_suffix(block)
  local badge = machine(block)
  return badge and "  " .. badge or ""
end
local function named_pane(name)
  return name and name ~= "" and name ~= "shell" and name ~= "terminal"
end
-- Where an agent's pane is. The store qualifies every contact of a remote
-- board, so a bare block there is on an unknown computer.
local function pane_of(block)
  local host = nil
  if remote then host = false end
  return { block = block, host = host, here = route.origin }
end
-- A generic agent ("shell") can be named by its pane label instead of a long title.
function H.block_label(block)
  if block and block ~= "" then return ui.agent_pane(pane_of(block)) end
end
local generic_roles = { [""] = true, shell = true, agent = true, terminal = true }
-- A short name for a person or agent: its agent label, else its pane label, else
-- a pane name of at most 20 cells. The full pane name stays in record details.
function H.pane_actor(agent, name, block)
  local role = (agent or ""):gsub(" %(board%)$", "")
  if not generic_roles[role] then
    if named_pane(name) and name ~= role and ui.width(name) <= 20 then return name + G.sep + role end
    return role
  end
  local label = H.block_label(block)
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
-- The fields of a record that say who wrote it, or who holds its claim.
local function contact_fields(item, held)
  if held then return item.owner_agent, item.owner_pane_name, item.owner_block, item.owner_program end
  return item.agent, item.pane_name, item.block_id, item.pane_program
end
-- The plain name, for search, sorting and copying.
local function actor_name(item, held)
  local agent, pane, block = contact_fields(item, held)
  return H.pane_actor(agent, pane, block) or ""
end
-- The agent as a view shows it. Options are those of ui.agent; `place` adds the
-- computer that holds its pane.
local function agent_span(item, held, opts)
  opts = opts or {}
  local _, _, block, program = contact_fields(item, held)
  return ui.agent(function()
    local identity = pane_of(block)
    identity.name, identity.program, identity.icons = actor_name(item, held), program, rex.args.icons
    return identity
  end, { style = opts.style, width = opts.width, suffix = opts.place and machine_suffix(block) or nil })
end
local function author_name(item) return actor_name(item) .. machine_suffix(item.block_id) end
-- A block ID identifies a contact whose pane has no name of its own.
function H.contact_block(item)
  return not named_pane(item.pane_name) and { "  " .. G.sep .. "  " .. item.block_id, "muted" } or nil
end

local function pane_field(item)
  local name = item.pane_name
  if named_pane(name) then
    return { icon = glyph("pane"), label = "Pane", value = name }
  end
  -- The board itself sends time limit alerts and resets tasks.
  if item.block_id == "" then return { icon = glyph("pane"), label = "Sent by", value = "The board" } end
  -- Older events can lack a snapshot. Only look up contacts belonging to this host.
  local function field()
    local host = item.block_id:match("@(.+)$")
    if (host and host == route.origin) or (not host and not remote) then
      local label, title = ui.agent_pane(pane_of(item.block_id))
      if not named_pane(label) then label = title and ui.text(title):gsub("^\226[\160-\163][\128-\191]%s+", "") end
      if named_pane(label) then return { icon = glyph("pane"), label = "Current pane", value = label } end
    end
    return { icon = glyph("pane"), label = "Rex block", value = item.block_id }
  end
  local shown = field()
  shown.live = field
  return shown
end

-- Each project row carries a short, chronological tail of the same history
-- snapshot as the tree. Following a selection never starts another request.
local feed_styles = {
  claim = { glyph("running"), "accent" }, finish = { glyph("success"), "success" }, comment = { glyph("comment"), "info" },
  review = { glyph("reviewing"), "special" }, handoff = { glyph("review"), "special" }, dependency = { glyph("time"), "warning" },
  release = { glyph("ready"), "warning" }, artifact = { glyph("lane_open"), "success" }, file = { glyph("subscription"), "info" },
}
local feed_short = {
  ["Returned to todo at the time limit"] = "Returned to todo",
  ["Needs decision after the time limit"] = "Needs decision",
  ["Time limit notice not delivered"] = "Alert not delivered",
}
function H.feed_line(e, w)
  local mark = feed_styles[e.category] or { glyph("lane"), "accent" }
  local who = agent_span(e, false, { style = "title", width = math.min(22, math.floor(w / 4)) })
  local clock = w >= 66 and ui.local_time(e.at, "%H:%M:%S")
  local summary = e.category == "comment" and (e.summary == "Edited a comment" and "Edited comment" or "Comment") or e.summary
  local action = summary .. " #" .. e.subject_id
  if w < 52 then
    -- Keep the number, and some of the title, in a small pane.
    local id = "#" .. e.subject_id
    local room = w - ui.width(mark[1] .. " " .. who[1] .. "  ") - ui.width(" " .. id)
    action = e.category == "comment" and id or ui.fit_head(feed_short[summary] or summary, math.max(1, room)) .. " " .. id
  end
  return { { clock and clock .. "  " or "", "muted" },
    { mark[1] .. " ", mark[2] }, who, "  ", { action, mark[2] },
    { "  " .. (e.text or ""), "text" } }
end

local feed = ui.activity_feed{
  hidden = true, render = H.feed_line, heading_height = ui.section_height,
  heading = function(self, w)
    return { title = "Activity" + G.sep + ui.fit_head(self.title, w - 13), style = "accent" }
  end,
}

function feed:layout(project, width, height)
  local events = project and project.feed
  self.hidden = not events or #events == 0 or height < 12 or width < 32
  if self.hidden then self:update(nil, {}) return 0 end
  self.height = self.heading_height + math.min(#events, math.max(2, math.floor(height / 7)))
  self.title = project.title
  self:update(project.id, events)
  return self.height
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
  if rex.args.ssh then
    place = ui.host.remote_place(rex.args.ssh.label)
  elseif route.master and route.master ~= route.origin then
    place = ui.host.remote_place(route.master)
    if route.read_only then extra = { text = "read-only" } end
  elseif folder then
    place = ui.host.remote_place(folder.host)
    opts.name, extra = nil, folder.path and folder.path ~= "" and { text = folder.path, tail = true } or nil
  elseif remote and host then
    place = ui.host.remote_place(host, "Mesh " .. G.arrow_right:pad())
  elseif host then
    place = ui.host.here()
  else
    return
  end
  local function segments(room)
    if room < ui.host.badge_min then opts.budget = math.max(1, room - 5) end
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
  if notice and feed.hidden and width >= 60 then
    local room = math.floor(width * 0.4)
    local badge = segments(width - room - 2)
    local message = notice.byline + G.sep + agent_span(notice.change)[1]
    if room >= ui.width(message) + 10 and notice.title ~= "" then message = message + G.sep + notice.title end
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
-- Only project tabs follow the selection. Progress, History and Ready
-- keep the scope the board was launched with.
local project_tabs = { details = true, comments = true, artifacts = true }
local function project_tab() return not state.id and project_tabs[state.tab] end
local function scope_id()
  return state.id or (project_tab() and state.selected_project) or state.project
end
local function board_location(width)
  local project = state and not state.id and scope_id()
  if not project then return board_route(width) end
  local title = state.item and state.item.title or (project == state.project and state.project_title) or ("Project #" .. project)
  local segments = board_route(math.min(width, math.max(ui.host.badge_min, math.floor(width * 0.6)))) or {}
  local room = width - 5
  for _, segment in ipairs(segments) do room = room - ui.width(segment.text) - 5 end
  if room > 2 then segments[#segments + 1] = { text = ui.fit_head(title, room), icon = glyph("project") } end
  return segments
end
-- While the master is unreachable the store answers from the clone's copy:
-- say so, and when it was last in sync, instead of failing every read.
local function read_only_message()
  if not route.read_only then return end
  local since = ui.local_time(route.last_sync, "%H:%M")
  local text = ("Board on " .. (route.master or "the master host") .. " is unreachable") + G.sep + "read-only"
    .. (since and " since " .. since or "")
  return text + G.sep + G.key_ctrl + "R Retry"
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
function H.layout_reader(self, _, height)
  self.body[1].hidden = height < 3 or (not remote and not route.origin)
end

-- The role of the agent a row names, the record that holds its contact fields,
-- and whether those are the owner's.
local function attribution(item)
  if item.coordinator then return "Lead", item.coordinator, false end
  if item.kind == "task" and item.owner_block and item.owner_block ~= "" then return "Owner", item, true end
  return "Updated by", item, false
end

local project_tasks -- Defined once the tree collection exists.
-- Lane totals per project from a background list read, for trees whose lanes
-- are not all loaded yet: project id -> { completed, total, lanes }.
local lane_totals, lane_totals_revision = {}, nil
local lane_titles = {} -- lane id -> title, from the same background read
local function progress_count(item)
  local units = children[item.kind]
  return ("%d/%d %s"):format(item.completed, item.total, item.total == 1 and units:sub(1, -2) or units)
end
local function summary(item)
  if item.kind == "task" then return item.effective_status end
  local count = progress_count(item)
  return item.effective_status == "open" and count or count .. "  " .. G.sep .. "  " .. item.effective_status
end

local function row_parts(item)
  if item.kind == "comment" then return glyph("comment"), "info", first_line(item.description) end
  return icon(item), color(item), item.title
end
local structure = dofile(ui.plugin_dir() .. "structure.lua")(ui, rex)
local function assignee(item) return structure.short(item.assignee) end
local function row_detail(item, style, width)
  if item.kind == "comment" then
    return { agent_span(item, false, { place = true, style = style, width = width }), H.contact_block(item) }
  end
  local spans = { { summary(item), style } }
  if item.kind == "task" and item.owner_agent ~= "" then
    spans[2] = { "  " .. G.sep .. "  ", style }
    spans[3] = agent_span(item, true, { place = true, style = style,
      width = width and math.max(0, width - ui.measure(spans)) })
  elseif item.assignee then
    spans[2] = { "  " .. G.sep .. "  " .. assignee(item), "info" }
  elseif structure.lead_name(item) then
    spans[2] = { "  " .. G.sep .. "  ", style }
    spans[3] = structure.lead_span(structure.lead_name(item), "info", width and math.max(1, width - ui.measure(spans)))
  end
  return spans
end

local function tree_active() return state and state.tab == "tree" end
local function lists_work()
  return tree_active() or (state.tab == "work" and state.kind == "lane")
end
local prefs = ui.preferences("tasks")
local finished = ui.checkbox{ label = "Show finished", short = "Finished", footer_short = "Finished", shortcut = "F7",
  action = "toggle_finished", checked = true }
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
    return ("Blocked by " .. b.kind .. " #" .. b.id .. more) + G.sep + first_line(b.title)
  end
  if item.effective_status == "unmet prerequisites" then return "Waiting on prerequisites" end
end

-- The next second when a relative time on screen reads differently.
local next_time_change = math.huge
local function until_change(label, next_change)
  if next_change then next_time_change = math.min(next_time_change, next_change) end
  return label
end
-- How long a task has been in progress, in review or blocked by an agent, and
-- its limit when the board sends one. Another label in place of the phase, such
-- as a pending decision, has no age. Amber starts at 80% of the limit. Returns
-- the clock as spans, the longest first, and what happens once time is up.
local function status_clock(item, now)
  if item.status == "needs decision" or item.lead_only or item.user_hold then return end
  local limit = tonumber(item.limit_minutes)
  if limit and limit <= 0 then limit = nil end
  local phase = item.effective_status
  if phase ~= "in progress" and phase ~= "in review" and not (phase == "blocked" and limit) then return end
  now = now or os.time()
  local label, next_change, age = ui.elapsed(item.status_since, { now = now })
  if not label then return end
  until_change(label, next_change)
  if not limit then return { { glyph("time") .. " " .. label, "muted" } } end
  -- The board's clock decides. This machine's may run a little behind.
  local over = age >= limit * 60 or item.timeout_stage ~= nil
  local style = over and "danger" or age >= limit * 48 and "warning" or "muted"
  -- The colour can change between two minutes.
  if not over then until_change(nil, math.ceil(now - age + limit * (style == "muted" and 48 or 60))) end
  local mark = (over and glyph("alert") or glyph("time")) .. " "
  local clock = { { mark .. label .. " / " .. limits.label(limit), style }, { mark .. label, style } }
  if not over then return clock end
  local due, wait = tonumber(item.timeout_due), " next"
  if due and due > now then
    local minutes = math.ceil((due - now) / 60)
    -- A step takes ten minutes. The board rounds its end up to a whole second.
    if item.timeout_stage then minutes = math.min(minutes, 10) end
    until_change(nil, math.ceil(due - (minutes - 1) * 60))
    wait = " in " .. limits.label(minutes)
  end
  if item.timeout_stage == "owner" then
    -- The board says when a lead other than the owner is next.
    return clock, { item.timeout_lead_next == true and "Lead alert" or "Next alert", wait, short = "Alert" }
  end
  if item.timeout_stage == "lead" then
    -- The last return asks the user instead of reopening the task.
    local last = item.owner_block and item.owner_block ~= "" and item.return_limit and (tonumber(item.ttl) or 0) <= 1
    return clock, { last and "Needs decision" or "Reopens", wait, short = last and "Decision" or "Reopens" }
  end
  return clock, { "Alert", wait, short = "Alert" }
end
-- What the board does next about a task over its limit, the longest text first.
local function timeout_texts(item, step)
  local text = step[1] .. step[2]
  if item.timeout_missed ~= true then return { "Over limit" + G.sep + text, text } end
  return { "Alert missed" + G.sep + text, "Missed" + G.sep + text,
    "Missed" + G.sep + step.short .. step[2]:gsub("^ in", "") }
end
local function timeout_line(item, indent, step, width)
  local texts = timeout_texts(item, step)
  local room = math.max(1, width - indent - 2)
  -- Leave room for the longest countdown, so the wording stays while it runs.
  -- The clock above says over limit too, so rows drop those words together.
  local longest = (item.timeout_missed == true and step[1] or "Needs decision") .. " in 10m"
  local spare = math.max(0, ui.width(longest) - ui.width(step[1] .. step[2]))
  local text = texts[#texts]
  for _, each in ipairs(texts) do
    if ui.width(each) + spare <= room then text = each break end
  end
  return { { "", width = indent }, { glyph("alert") .. " " .. ui.fit_head(text, room), "danger" } }
end

local function task_activity(lines, item, phase, blocked, indent, width)
  local inset = { "", width = indent }
  local claimed = item.owner_block and item.owner_block ~= ""
  if phase or claimed or item.assignee then
    local work = { inset }
    if phase then work[#work + 1] = { phase, tone(item) } end
    -- The age ends the phase line at the right edge, so what follows the phase
    -- wraps before it. Later lines have the full width.
    local clock, step = status_clock(item)
    local age, limit = nil, width
    for _, span in ipairs(clock or {}) do
      if ui.measure(work) <= width - ui.width(span[1]) - 2 then
        age, limit = span, width - ui.width(span[1]) - 2
        break
      end
    end
    local function finish()
      if age and ui.measure(work) <= limit then
        work[#work + 1] = { "", width = width - ui.measure(work) - ui.width(age[1]) }
        work[#work + 1] = age
      end
      lines[#lines + 1] = work
      age, limit = nil, width
    end
    if claimed then
      local who = agent_span(item, true)
      if who[1] == "" then who = { item.owner_block, "info" } end
      local label = phase and " " .. G.sep:pad() .. "Owner " or "Claim held by "
      if phase and ui.measure(work) + ui.width(label .. who[1]) > limit then
        finish()
        work, label = { inset }, "Owner "
      end
      work[#work + 1] = { label, "muted" }
      work[#work + 1] = who
      local badge, ink = machine(item.owner_block)
      if badge then
        if ui.measure(work) + ui.width(badge) + 2 > limit then
          finish()
          work = { inset }
        end
        work[#work + 1] = { (#work > 1 and "  " or "") .. badge, ink }
      end
    elseif not item.assignee and phase ~= "Manually blocked" and not item.lead_only and item.status ~= "needs decision" then
      work[#work + 1] = { " " .. G.sep:pad() .. "Unassigned", "muted" }
    end
    if item.assignee and (not claimed or item.status == "needs decision") then
      local label, name = "Assigned to ", assignee(item)
      if #work > 1 and ui.measure(work) + ui.width(" " .. G.sep:pad() .. label .. name) > limit then
        finish()
        work = { inset }
      end
      if #work > 1 then label = " " .. G.sep:pad() .. label end
      work[#work + 1] = { label, "muted" }
      work[#work + 1] = { ui.fit_head(name, math.max(0, limit - ui.measure(work))), "info" }
    end
    finish()
    if step then lines[#lines + 1] = timeout_line(item, indent, step, width) end
  end
  if blocked then lines[#lines + 1] = { inset, { blocked, "warning" } } end
end

-- Done/total as a meter with its percentage inside, then the count in muted ink
-- (success once everything is closed).
local function progress_spans(item, cells, label_width, compact)
  local completed, total, label = item.completed, item.total, progress_count(item)
  local tasks_done, tasks = project_tasks(item)
  if tasks_done then
    completed, total = tasks_done, tasks
    label = ("%d/%d %s"):format(tasks_done, tasks, tasks == 1 and "task" or "tasks")
  end
  if compact or (label_width and ui.width(label) > label_width) then label = completed .. "/" .. total end
  local done = total > 0 and completed >= total
  local spans = ui.meter_spans(cells, total > 0 and completed / total or 0,
    { style = "accent", done = "success", percent = "inside" })
  spans[#spans + 1] = "  "
  spans[#spans + 1] = { label, done and "success" or "muted", align = "right",
    width = label_width and math.max(label_width, ui.width(label)) }
  return spans
end
local function progress_row(item, width, indent)
  local spans = progress_spans(item, width)
  if indent then table.insert(spans, 1, indent) end
  return spans
end

-- Compact (phone) rows: one line each, shallow indents instead of guides,
-- and no number, byline or meter. The mark and its colour carry the status;
-- Enter opens the full record. Only an overdue task adds a line for its next step.
function H.compact_tree_row(item, width, flat)
  local first = {}
  if not flat then
    first[1] = { item.kind == "lane" and "  " or item.kind == "task" and "      " or "", "divider" }
    if item.kind ~= "task" then
      first[#first + 1] = { not has_children(item) and "  " or (item.folded and glyph("collapsed") or glyph("expanded")) .. " ", "muted" }
    end
  end
  first[#first + 1] = { icon(item) .. " ", color(item) }
  if item.kind == "task" and item.icon and item.icon ~= "" then
    first[#first + 1] = { item.icon .. " ", item.color ~= "" and item.color or "accent" }
  end
  local right = {}
  if item.kind == "task" then
    if item.status == "needs decision" then right[#right + 1] = { "Decide", "warning" }
    elseif item.lead_only then right[#right + 1] = { "Lead", "info" }
    elseif (item.priority or 0) >= 80 then right[#right + 1] = { "P" .. item.priority, "muted" } end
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
  local owner = item.assignee and assignee(item) or structure.lead_name(item)
  if owner then
    local gap = #tail > 0 and 1 or 2
    local space = room - math.min(ui.width(title), 10) - gap
    if space >= 4 then
      local span = item.assignee and { ui.fit_head(owner, space), "info" } or structure.lead_span(owner, "info", space)
      if #tail > 0 then tail[#tail + 1] = " " end
      tail[#tail + 1], room = span, room - ui.measure({ span }) - gap
    end
  end
  -- The age joins the priority only while a readable part of the title stays.
  local clock, step
  if item.kind == "task" then clock, step = status_clock(item) end
  for _, age in ipairs(clock or {}) do
    local left = room - ui.width(age[1]) - (#tail > 0 and 1 or 2)
    if left >= math.min(ui.width(title), 12) then
      if #tail > 0 then tail[#tail + 1] = " " end
      tail[#tail + 1], room = age, left
      break
    end
  end
  first[#first + 1] = { ui.fit_head(title, math.max(4, room)), item.kind == "task" and "text" or "title" }
  if #tail > 0 then
    first[#first + 1] = { "", width = math.max(1, width - ui.measure(first) - ui.measure(tail)) }
    for _, span in ipairs(tail) do first[#first + 1] = span end
  end
  return { first, step and timeout_line(item, flat and 0 or 6, step, width) or nil }
end

-- Where a row's fold arrow sits, counting the two-cell selection gutter.
function H.fold_arrow_column(item)
  if item.kind ~= "lane" then return 3 end
  return ui.compact() and 5 or 6
end

local function tree_row(item, width, flat)
  if ui.compact() then return H.compact_tree_row(item, width, flat) end
  local branch = (item.last_child and glyph("tree_last") or glyph("tree_mid")) .. "─ "
  local guide = ""
  if not flat then
    if item.kind == "lane" then guide = branch
    elseif item.kind == "task" then guide = (item.last_lane and "   " or "│  ") .. branch end
  end
  local first = { { guide, "divider" } }
  if not flat and item.kind ~= "task" then
    first[#first + 1] = { not has_children(item) and "  " or (item.folded and glyph("collapsed") or glyph("expanded")) .. " ", "muted" }
  end
  first[#first + 1] = { icon(item) .. " ", color(item) }
  if item.kind == "task" and item.icon and item.icon ~= "" then
    first[#first + 1] = { item.icon .. " ", item.color ~= "" and item.color or "accent" }
  end
  -- Narrow rows drop the kind word (the mark already says it) and keep the number.
  -- The records gutter takes two cells, so a 60-column pane renders at 58.
  local narrow = width < 58
  local kind = tree_kinds[item.kind]
  first[#first + 1] = { narrow and "#" .. item.id .. " " or kind .. (width >= 48 and " #" .. item.id or "") .. "  ", "muted" }
  -- Lane counts share the space used by status, a gap and priority.
  local meta_width = 10 + 1 + 4
  local available = width - ui.measure(first)
  local title_span = { item.title, item.kind == "task" and "text" or "title" }
  first[#first + 1] = title_span
  local lines = { first }
  local indent = ui.width(guide) + ui.width(icon(item)) + (item.kind == "task" and 1 or 3)
  local blocked = blocker_label(item)
  if item.kind == "task" then
    local phase = task_phases[item.effective_status]
    if item.status == "needs decision" then phase = "Needs decision"
    elseif item.lead_only then phase = "Queued for lead"
    elseif item.user_hold then phase = "Blocked by user" end
    local status = not (phase or blocked) and other_statuses[item.effective_status] or nil
    if not narrow then
      -- Use the gap first for longer priorities, then shorten the title.
      local priority = item.priority and item.priority ~= 0 and "P" .. item.priority or ""
      local used = ui.width(status or "") + ui.width(priority)
      local gap = math.max(1, meta_width - used)
      title_span.width = math.max(0, available - used - gap - 2)
      first[#first + 1] = { "  " .. (status or ""), tone(item) }
      first[#first + 1] = { "", width = gap }
      first[#first + 1] = { priority, "muted" }
    elseif (item.priority or 0) >= 80 then
      local urgent = "P" .. item.priority
      title_span.width = math.max(0, available - ui.width(urgent) - 1)
      first[#first + 1] = { " " .. urgent, "muted" }
    elseif status then
      first[#first + 1] = { "  " .. status, tone(item) }
    end
    if phase or blocked or item.assignee then
      task_activity(lines, item, phase, blocked, indent, width)
      return lines
    end
  else
    if item.total == 0 then
      first[#first + 1] = { "  " .. G.sep:pad() .. "empty", "faint" }
    else
      -- Choose the meter width once for the pane, regardless of title length.
      local cells = narrow and 6 or width >= 90 and 12 or 8
      local bar = progress_spans(item, cells, not narrow and meta_width or nil, narrow)
      local room = available - ui.measure(bar) - 2
      if room >= 8 then
        title_span.width = room
        first[#first + 1] = "  "
        for _, span in ipairs(bar) do first[#first + 1] = span end
      else
        local cells_below = math.max(4, math.min(12, math.floor((width - indent) / 3)))
        lines[2] = progress_row(item, cells_below, { "", width = indent })
      end
    end
    if blocked then lines[#lines + 1] = { { "", width = indent }, { blocked, "warning" } } end
    if structure.lead_name(item) then
      lines[#lines + 1] = { { "", width = indent }, { "Lead ", "muted" },
        structure.lead_span(structure.lead_name(item), "info", math.max(1, width - indent - 5)) }
    end
  end

  local role, record, held = attribution(item)
  local _, pane, block = contact_fields(record, held)
  -- The local board already identifies this machine. Keep routine local
  -- edits in the record history, and leave the tree's bylines for live work and cross-host contacts.
  if not remote and role ~= "Lead" and not (block and block:find("@", 1, true)) then return lines end
  local badge, style = machine(block)
  if not badge and (not pane or pane == "") then return lines end
  badge = badge or ""
  local who = agent_span(record, held)
  local line = lines[#lines]
  local used = ui.measure(line)
  local name_width = math.max(12, ui.width(who[1]))
  local needed = 12 + name_width + 2 + ui.width(badge)
  if used + 3 + needed <= width then
    local start = math.max(used + 3, math.min(48, width - needed))
    line[#line + 1] = { "", width = start - used }
    line[#line + 1] = { role, "muted", width = math.max(12, #role) }
    line[#line + 1] = who
    line[#line + 1] = { "", width = name_width + 2 - ui.width(who[1]) }
    line[#line + 1] = { badge, style }
  else
    -- A second line keeps the machine visible even when the title fills its row.
    local inset = math.min(indent, math.max(0, width - ui.width(badge) - 12))
    local room = width - inset - ui.width(badge) - 2
    local label = room >= #role + 8 and role .. "  " or ""
    lines[#lines + 1] = { { "", width = inset }, { label, "muted" },
      agent_span(record, held, { width = math.max(0, room - #label) }), "  ", { badge, style } }
  end
  return lines
end

-- A row glows after a live update when anything its row shows has changed.
local function record_signature(item)
  return table.concat({ item.kind or "", item.effective_status or "", tostring(item.priority or ""), item.title or "",
    tostring(item.satisfied or ""), tostring(item.completed or ""), tostring(item.total or ""),
    item.assignee or "", item.lead or "", item.owner_agent or "", item.owner_block or "", item.owner_program or "",
    item.pane_program or "", tostring(item.limit_minutes or ""), tostring(item.timeout_stage or "") }, "\31")
end
local list
local records = ui.records{
  highlight_changes = record_signature,
  -- A faint rule closes a lane's visible tasks before the next lane in the
  -- unfiltered Progress tree. It keeps the guide of the lanes still to come.
  separator = function(item, following, width)
    if not (tree_active() and item.kind == "task" and following.kind == "lane"
      and not (list and list.query and list.query ~= "")) then return nil end
    -- Compact rows have no trunk, so their rule only indents.
    local guide = ui.compact() and "  " or item.last_lane and "   " or "│  "
    local rule = math.max(0, width - ui.width(guide))
    return { { guide, "divider" }, { "", "faint", width = rule, fill = "─" } }
  end,
  wheel_select = true, whole_records = true, center_empty = true,
  search_text = function(item)
    local _, _, title = row_parts(item)
    local _, record, held = attribution(item)
    local _, _, block = contact_fields(record, held)
    return table.concat({ title, item.kind == "comment" and author_name(item) or summary(item),
      item.description or "", item.kind or "", item.id or "", item.assignee or "", assignee(item), structure.lead_name(item) or "",
      actor_name(record, held), block or "", item.agent or "", item.owner_agent or "", item.pane_name or "",
      item.owner_pane_name or "", blocker_label(item) or "", item.decision_request or "", item.project_title or "" }, " ")
  end,
  format = function(item)
    local glyph, style, title = row_parts(item)
    return { icon = glyph, icon_style = style, label = title, detail = row_detail(item, "muted") }
  end,
  render = function(item, width, _, _, flat)
    if state.tab == "decisions" then
      local rows = { { { "? #" .. item.id .. "  ", "warning" }, { item.title, "title" } } }
      local questions = type(item.decision_questions) == "table" and item.decision_questions or {}
      if #questions > 1 then
        -- Keep the title and up to three separate prompts readable. Copy and
        -- search still use the complete request including all option labels.
        for i = 1, math.min(3, #questions) do
          local prompt = type(questions[i]) == "table" and questions[i].prompt
          rows[#rows + 1] = { { "  " .. i .. ". ", "muted" },
            { type(prompt) == "string" and prompt:gsub("%s+", " ") or "Question unavailable", "text" } }
        end
      else
        local prompt = type(questions[1]) == "table" and questions[1].prompt
        local text = type(prompt) == "string" and prompt or item.decision_request or item.description
        local lines = ui.wrap_words(text, math.max(1, width - 2))
        for i = 1, math.min(3, #lines) do
          rows[#rows + 1] = { { "  " .. lines[i] .. (i == 3 and #lines > 3 and "…" or ""), "text" } }
        end
      end
      local project = item.project_title or "Project #" .. item.project
      local who = item.coordinator and agent_span(item.coordinator, false) or { glyph("agent") .. " No lead", "info" }
      -- The recipient matters most: the count goes first, then part of the project.
      local room = width - 2 - ui.width(who[1])
      local place = "  " .. project .. "  " .. G.sep .. "  " .. (#questions > 1 and #questions .. " questions  " .. G.sep .. "  " or "")
      if ui.width(place) - 2 > room then place = "  " .. project .. "  " .. G.sep .. "  " end
      if ui.width(place) - 2 > room then
        place = "  " .. (room >= 10 and ui.fit_head(project, room - 5) .. "  " .. G.sep .. "  " or "")
      end
      if item.coordinator then
        who = agent_span(item.coordinator, false, { width = math.max(0, width - ui.width(place)) })
      end
      rows[#rows + 1] = { { place, "muted" }, who }
      if item.assignee then rows[#rows + 1] = { { "  Assigned to " .. assignee(item), "info" } } end
      return rows
    end
    if tree_active() and item.kind ~= "comment" then
      local filtered = flat or (list and list.query and list.query ~= "")
      local rows = tree_row(item, width, filtered)
      if filtered and item.parent then
        local path = item.project and item.project ~= item.parent and ("#" .. item.project .. " " .. glyph("prompt") .. " ") or ""
        rows[#rows + 1] = { { path .. "#" .. item.parent .. " " .. glyph("prompt") .. " #" .. item.id, "muted" } }
      end
      return rows
    end
    local glyph, style, title = row_parts(item)
    local first = { { glyph .. "  ", style }, { title, "title" } }
    local second = row_detail(item, tone(item), width - 3)
    table.insert(second, 1, "   ")
    if item.total and item.total > 0 and width >= 28 then
      local steps = math.min(12, math.floor(width / 4))
      second = progress_row(item, steps, summary(item))
    end
    local rows = { first, second }
    if item.kind == "task" then
      -- The clock ends the status line, or takes its own when that is full.
      local clock, step = status_clock(item)
      if clock then
        local age = clock[1]
        if ui.width(age[1]) + 3 > width then age = clock[2] or age end
        local room = width - ui.measure(second) - ui.width(age[1])
        if room >= 2 then
          second[#second + 1] = { "", width = room }
          second[#second + 1] = age
        else rows[3] = { "   ", age } end
      end
      if step then rows[#rows + 1] = timeout_line(item, 3, step, width) end
    end
    return rows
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
-- History names the steps of a time limit as Activity does.
local function event_action(event)
  if event.action == "time limit notice missed" then return "time limit notice not delivered" end
  if event.action ~= "time limit warning" then return event.action end
  local stage = event.changes.timeout_stage
  return stage and stage.after == "lead" and "time limit escalated" or "time limit passed"
end
local function event_change(event)
  local change = event.changes.effective_status or event.changes.status
  local action = event_action(event)
  return change and change.after and (action + G.arrow_right + change.after) or action
end
local history_kinds = icons
-- One-cell glyphs only: a double-width icon would shift every column after it.
local history_actions = {
  created = { glyph("plus"), "success" }, updated = { glyph("pencil"), "info" }, deleted = { glyph("error"), "danger" },
  state = { glyph("refresh"), "info" }, claimed = { glyph("running"), "focus" }, prioritized = { glyph("ahead"), "warning" },
  coordinator = { glyph("reviewing"), "special" }, depend = { glyph("requires"), "accent" },
  undepend = { glyph("unrequires"), "muted" }, attached = { glyph("plus_circle"), "accent" },
  ["artifact updated"] = { glyph("lane_open"), "info" }, detached = { glyph("detach"), "muted" },
  scope = { glyph("files"), "accent" }, unscope = { glyph("files"), "muted" },
  ["delivery reminder"] = { glyph("notification"), "warning" }, ["reminder scheduled"] = { glyph("time"), "info" },
  ["reminder cancelled"] = { glyph("close"), "muted" }, ["set time limits"] = { glyph("time"), "info" },
  ["time limit warning"] = { glyph("time"), "warning" }, ["time limit notice missed"] = { glyph("notification"), "danger" },
  ["time limit reset"] = { glyph("refresh"), "warning" },
}
function H.history_subject(label, event, width)
  local symbol = history_kinds[event.kind] or glyph("task")
  if ui.width(symbol .. " " .. label) > width then label = "#" .. event.item end
  return symbol .. " " .. label
end
function H.history_change(label, event)
  local entry = history_actions[event.action]
  local status = event.changes.effective_status or event.changes.status
  if status and (event.action == "state" or event.action == "updated") then
    local after = status.after
    if after == "open" then return { { glyph("ready") .. " ", "accent" }, label } end
    if status_icons[after] then return { { status_icons[after] .. " ", colors[after] or "muted" }, label } end
  end
  return { { (entry and entry[1] or glyph("backlog")) .. " ", entry and entry[2] or "muted" }, label }
end
local function event_time(at, opts) return until_change(ui.timestamp(at, opts)) end
local function title_case(text) return (text:gsub("^%l", string.upper)) end
-- Fit values before spreading spare width across the visible fields.
local history = ui.table{
  highlight_changes = true, wheel_select = true, center_empty = true, empty = "No history",
  columns = {
    { title = "Item", value = event_item, min = 8, fit = 22, weight = 1, style = "accent", format = H.history_subject },
    { title = "Change", value = event_change, min = 8, fit = 32, weight = 1, format = H.history_change },
    { title = "When", key = "at", min = 8, fit = 23, weight = 1,
      format = function(at, _, width) return event_time(at, { width = width }) end },
    { title = "Agent", value = function(e) return actor_name(e) end, min = 11, min_columns = 60, fit = 32,
      weight = 1, style = "info",
      format = function(_, e, width) return { agent_span(e, false, { width = width }) } end },
    { title = "Host", value = function(e) return machine(e.block_id) or "" end,
      min = 7, min_columns = 64, fit = 26, align = "right",
      style = function(e) local _, style = machine(e.block_id) return style or "muted" end },
  },
  search_text = function(event)
    return table.concat({ event_item(event), event_change(event), event.at, actor_name(event), event.agent or "",
      event.pane_name or "", event.block_id or "", event.id }, " ")
  end,
}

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
    { title = "Ready to claim", value = function(t)
      return t.assignee and (t.title + G.sep + assignee(t)) or t.title
    end, min = 12, weight = 4 },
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
-- A picture shows its size and type where a reference shows its location.
function images.artifact_title(e)
  return images.is_image(e) and glyph("image") .. " " .. e.title or e.title
end
function images.artifact_location(e)
  if not images.is_image(e) then return e.location end
  local attachment = type(e.attachment) == "table" and e.attachment or nil
  local detail = attachment and images.detail_text(attachment) or ""
  local kind = attachment and images.type_text(attachment.mime)
  return kind and detail ~= "" and (detail + G.sep + kind) or detail ~= "" and detail or kind or e.location
end
local artifacts = ui.table{
  wheel_select = true, center_empty = true, empty = "No artifacts attached",
  columns = {
    { title = "Artifact", value = images.artifact_title, min = 10, weight = 2 },
    { title = "Kind", key = "kind", min = 7, style = "accent" },
    { title = "Location", value = images.artifact_location, min = 12, weight = 3, tail = true },
    { title = "Added by", value = author_name, min = 8,
      format = function(_, e, width) return { agent_span(e, false, { place = true, width = width }) } end },
  },
}
-- The pop-out reads the same contributions as the project strip, with
-- pagination and event readers. Keep the most recent contribution first.
local function activity_text(event)
  return (event.category == "comment" and event.detail or event.subject_title) or ""
end
local activity = ui.records{
  wheel_select = true, center_empty = true, empty = "No project activity",
  search_text = function(e)
    return table.concat({ author_name(e), e.agent or "", e.pane_name or "", e.summary, e.subject_id,
      activity_text(e), e.at }, " ")
  end,
  render = function(e, width)
    local mark = feed_styles[e.category] or { glyph("lane"), "accent" }
    local rows = { { { mark[1] .. " ", mark[2] }, agent_span(e, false, { place = true, style = "title" }),
      { "  " .. e.summary .. " #" .. e.subject_id, mark[2] }, { "  " .. event_time(e.at), "muted" } } }
    for _, line in ipairs(ui.wrap_words(activity_text(e), math.max(1, width - 2))) do
      rows[#rows + 1] = { { "  " .. line, "text" } }
    end
    return rows
  end,
}
local collections = { history = history, timeline = activity, ready = ready, scopes = scopes,
  artifacts = artifacts }
list = records
local function forget_deleted_project()
  notice, notice_until = nil, nil
  store.forgotten = (store.forgotten or 0) + 1
  -- A snapshot from before deletion may contain rows that no longer exist.
  for _, view in pairs(collections) do
    if view ~= list and #view.items > 0 then
      view:quietly(view.set_items, {})
      view.received = nil
    end
  end
end
local tabs = ui.tabs{ items = {}, divider_segments = board_location, icons = rex.args.icons,
  options = function()
    if lists_work() then return { finished } end
  end }
local heading = ui.status{ hidden = rex.args.collection == "decisions" }
if not rex.args.collection then ui.section_header(heading) end

local function command(request, viewer, source_label)
  request.directory, request.repository = rex.args.directory, rex.args.repository
  request.board = board
  local args = { rex.args.source_block or rex.block_id,
    (source_label or rex.args.source_label or "Agent Tasks") .. " (board)" }
  if viewer then args[#args + 1] = "--viewer" end
  return backend.command({ exec = rex.exec }, "tasks", args),
    store.options(assert(rex.json.encode(request)), remote, request.timeout, request.op)
end

local function home_path(path)
  local home = os.getenv("HOME") or ""
  if home ~= "" and (path == home or path:sub(1, #home + 1) == home .. "/") then return "~" .. path:sub(#home + 1) end
  return path
end

-- Point this pane, and every pane it opens, at another board.
local function set_board(repository, alias)
  board = alias or "local"
  rex.args.board, rex.args.repository, board_folder = board, repository, repository
  remote, pane_remote = board ~= "local", false
  local name = alias or repository:match("([^/]+)/*$") or repository
  if rex.session and rex.session.set_block_label then
    viewer_panes.rename(ui.pane_title(rex.args.collection == "decisions" and "Decisions" or G.clipboard + "Tasks", name))
  end
end

local decode
-- Lane totals are independent of the screen and its long poll.
function H.poll_lane_totals()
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
  local revision = state.revision
  -- One answer for each revision. A failure waits for the next one.
  app:observe("lanes", { key = { "tasks", "lanes", board or "local", tostring(board_folder or ""), revision },
    stale = math.huge, fetch = function(exec)
      local data, problem = decode(exec(command({ op = "list", kind = "lane", limit = 100 }, true)))
      if data and type(data.items) == "table" then return data.items end
      return nil, problem or "Invalid lane list"
    end }, function(lanes)
    lane_totals_revision = revision
    if not lanes then return end
    local totals = {}
    for _, lane in ipairs(lanes) do
      lane_titles[lane.id] = lane.title
      local entry = totals[lane.parent] or { completed = 0, total = 0, lanes = 0 }
      entry.completed, entry.total = entry.completed + (lane.completed or 0), entry.total + (lane.total or 0)
      entry.lanes = entry.lanes + 1
      totals[lane.parent] = entry
    end
    lane_totals = totals
  end)
  return false
end
function decode(result, err)
  if not result or not result.ok then
    local problem, transient = store.problem(result, err)
    local message = first_line(problem)
    if not message:find("%S") and result and result.stdout then
      local ok, reply = pcall(rex.json.decode, result.stdout)
      if ok and type(reply) == "table" and type(reply.error) == "string" then message = first_line(reply.error) end
    end
    return nil, message:find("%S") and message or "Task board unavailable", transient
  end
  local ok, reply = pcall(rex.json.decode, result.stdout)
  if not ok or reply == nil then return nil, "Invalid task response" end
  return reply
end

local function write_command(request)
  -- A board writes on behalf of its opener. A rename since opening applies to this contribution.
  request.pane_name, request.pane_program = rex.args.source_pane_name, rex.args.source_program
  local source = rex.args.source_block or rex.block_id
  local label
  local state = rex.session.list_blocks and rex.session.list_blocks{}
  for _, block in ipairs(state and state.blocks or {}) do
    if block.block_id == source then
      request.pane_name = ui.pane_name(rex, block)
      request.pane_program = ui.pane_program(rex, block)
      label = block.label
      break
    end
  end
  return command(request, request.op == "block" or request.op == "decide" or request.op == "set_limits"
    or request.op == "attach_image", label)
end

structure.env.command, structure.env.write_command, structure.env.decode = command, write_command, decode
structure.env.icon, structure.env.backend, structure.env.title_case = icon, backend, title_case
structure.env.app, structure.env.board = function() return app end, function() return board end

local function returns(item)
  if item.return_limit then return ("Returns used %d/%d"):format(item.return_limit - item.ttl, item.return_limit) end
end

-- Pass just the task ID to the editor. Fetch fresh questions and handoff
-- information together, and bind the entire answer to that snapshot.
if rex.args.decision_id then
  local id = rex.args.decision_id
  local function reply(op, result, err)
    local data, problem = decode(result, err)
    if type(data) == "table" and data.id == id and not data.error then
      -- A partial get must not reach the summary renderer or enable Save.
      -- A write receipt, on the other hand, only needs the matching ID.
      if op == "get" and data.destination and (data.kind ~= "task" or type(data.title) ~= "string"
        or type(data.effective_status) ~= "string" or not data.project or not data.lane) then
        return nil, "Incomplete task details. Press " .. (G.key_ctrl + "R to retry.")
      end
      return data
    end
    return nil, ui.readable_error(problem or (type(data) == "table" and data.error) or "Invalid task response")
  end
  local function read(exec, view)
    local argv, opts = command({ op = "get", id = id }, true)
    return reply("get", store.fetch(exec, argv, opts, view))
  end
  local function save(exec, request)
    local result, err = exec(write_command(request))
    local saved, problem = reply("decide", result, err)
    return saved, problem, not saved and store.unconfirmed(result, err, (decode(result, err)))
  end
  local function recipient(item, width)
    local label = item.destination == "lead queue" and glyph("log") .. " Queue for " or glyph("move") .. " Assign to "
    -- A narrow pane keeps the arrow and the name.
    if width < ui.width(label) + 10 then label = label:match("^%S+ ") end
    return { { label, "info" }, agent_span(item.coordinator, false, { width = math.max(0, width - ui.width(label)) }) }
  end
  local function summary(item, header, destination, width)
    local project = item.project_title or ("Project #" .. item.project)
    local lane = item.lane_title or lane_name(item)
    local status = { { icon(item) .. " " .. title_case(item.effective_status), tone(item) } }
    if item.priority and item.priority ~= 0 then status[#status + 1] = { "  " .. glyph("ahead") .. " Priority " .. item.priority, "muted" } end
    header.left = { { "#" .. item.id .. "  ", tone(item) }, { item.title, "title" },
      { "  " .. G.sep .. "  " .. icons.project .. " " .. project, "muted" }, { "  " .. glyph("prompt") .. "  " .. icons.lane .. " " .. lane, "info" } }
    header.right = width >= ui.measure(status) + 18 and status or { { icon(item), tone(item) } }
    destination.left = not item.coordinator
      and { { glyph("agent") .. " No lead", "muted" }, { "  " .. glyph("returns") .. " Return to queue", "info" } }
      or recipient(item, width)
    local budget = returns(item)
    if budget and width < ui.measure(destination.left) + #budget + 4 then budget = budget:match("%d+/%d+$") end
    destination.right = budget and width >= ui.measure(destination.left) + #budget + 3
      and { { glyph("refresh") .. " " .. budget, "muted" } } or nil
  end
  local form = dofile(ui.plugin_dir() .. "decision.lua")(ui, {
    id = id, key = { "tasks", "decision", id }, read = read, save = save, summary = summary,
  })
  return form:run{ id = child_status("tasks-decision"), app = "rex-tasks" }
end

-- The board keeps watching in its own pane while the floating editor is open.
if rex.args.comment_target then
  local target = rex.args.comment_target
  local editor = ui.editor{ value = "", word_wrap = true }
  local heading = ui.status{
    left = { { target.icon .. "  ", target.color }, { title_case(target.kind) .. " #" .. target.id, "info" },
      { " " .. G.sep:pad() .. "Comment on ", "muted" }, { target.title, "title" } },
  }
  local post, submit
  -- The board knows a repeat by this ID, so trying again never posts twice.
  -- unsure: a try got no answer. plain: tries go without an ID, because an older
  -- board refused it. found: what that board has instead, for the person to judge.
  -- tried: every text that was sent without an answer.
  local request, unsure, found, tried = store.request_id(), false, nil, {}
  local plain = request == nil
  local function new_request()
    request, unsure, tried = store.request_id(), false, {}
    plain = plain or request == nil
  end
  local form = ui.app{
    selection_value = function() return editor.value end,
    can_reload = function() return editor.value == "" and not post.pending end,
    body = ui.column{ heading, ui.rule(), editor },
    focus = editor, bracketed_paste = true, keys = { F2 = "save", ["\19"] = "save", ["[115;5u"] = "save" },
    hints = { { "F2", "Post", "success" }, { "Esc", "Cancel", "muted" } },
    shortcuts = ui.edit_shortcuts{ title = "Comment", { "F2", "Post comment", alias = "Ctrl+S" }, { "Esc", "Cancel" } },
  }
  post = form:mutation{
    scope = "tasks",
    run = function(exec, input)
      local text = input.text
      -- A narrow pane gets short words whole. Its key bar still explains F2.
      local function fit(wide, short) return ui.width(wide) + 6 <= (form.width or 80) and wide or short end
      local lost = fit("Post not confirmed" + G.sep + "F2 Try again", "Not confirmed" + G.sep + "F2")
      -- The board can't tell whether this is a repeat. Look for the first one.
      local function look()
        local reply, problem = decode(exec(command{ op = "list", kind = "comment", parent = target.id, limit = 100 }))
        if type(reply) ~= "table" or type(reply.items) ~= "table" then
          return nil, "Can't check the comments" + G.sep + ui.readable_error(problem or "Invalid task response")
        end
        local same, earlier
        for _, row in ipairs(reply.items) do
          if tried[row.description] then
            if row.description == text then same = math.max(same or 0, row.id)
            else earlier = math.max(earlier or 0, row.id) end
          end
        end
        found = same and "#" .. same .. " has the same text."
          or earlier and "#" .. earlier .. " is an earlier version."
          or reply.next_cursor and "It is not among the last 100 comments."
          or "The first try is not there so far."
        return nil, fit("Post not confirmed", "Not confirmed")
      end
      if input.sure then new_request()
      elseif unsure and plain then return look() end
      local function send()
        local result, err = exec(write_command{ op = "create", kind = "comment", parent = target.id,
          description = text, request_id = not plain and request or nil,
          request_since = not plain and unsure and (target.revision or 0) or nil })
        local reply, problem = decode(result, err)
        if type(reply) == "table" and reply.error then problem = reply.error end
        return reply, problem, store.unconfirmed(result, err, reply)
      end
      local reply, problem, missing = send()
      if not plain and not missing and problem and problem:find("^Too many comments since the first try") then
        return look()
      end
      if not plain and not missing and (problem == "Unknown field for create: request_id"
          or problem == "Unknown field for create: request_id, request_since") then
        -- This refusal comes before the board writes, so this try may go without
        -- its ID. An earlier one that got no answer may still be there.
        plain = true
        if unsure then return nil, lost end
        reply, problem, missing = send()
      end
      if not problem and type(reply) == "table" and reply.id and reply.kind == "comment"
          and reply.parent == target.id then
        if not reply.repeated or reply.same_text and reply.deleted ~= 1 then return reply end
        -- An earlier try had arrived, but it is not what the editor holds now.
        new_request()
        if reply.deleted == 1 then
          return nil, fit("Posted before, then deleted" + G.sep + "F2 Post again", "Deleted" + G.sep + "F2")
        end
        return nil, fit(("Posted before as #" .. reply.id) + G.sep + "F2 Post this too", "Old text is #" .. reply.id)
      end
      -- A refusal is about this try. An earlier one may be on the board all the same.
      if problem and not missing then
        return nil, (unsure and "Post not confirmed" or "Not posted") + G.sep + ui.readable_error(problem)
      end
      unsure, tried[text] = true, true
      return nil, lost
    end,
    on_success = function() form.closed = true end,
    on_error = function(problem)
      form:notify(nil)
      form.edit_notice = problem
      if not found then return end
      local seen = found
      found = nil
      form:confirm({ "Post again?", seen }, function() submit(true) end, { verb = "Post" })
    end,
  }
  function submit(sure)
    form:notify(unsure and plain and not sure and "Checking the comments…" or "Posting…", "progress")
    return post:run{ text = editor.value, sure = sure }
  end
  function form:on_key(key)
    if post.pending then return key ~= "idle" end
    if key == "quit" and editor.value:find("%S") then
      self:confirm("Discard the comment on " .. target.kind .. " #" .. target.id .. "?",
        function() self.closed = true end, { danger = true, verb = "Discard" })
      return true
    end
    if key ~= "save" then return false end
    if not editor.value:find("%S") then self.edit_notice = "Write a comment first" return true end
    return submit()
  end
  return form:run{ id = child_status("tasks-comment"), app = "rex-tasks" }
end

local live_reads = true
-- News is announced once, by the reply that brings it. A kept reply has none.
function store.announce(data, since)
  local change = data.activity
  if change then
    notice = { byline = change.summary .. " #" .. change.subject_id, change = change,
      title = change.subject_title or "" }
    notice_until = os.time() + 10
  elseif since and data.revision ~= since then
    -- Deletion advances the revision without leaving a new event to show.
    forget_deleted_project()
  end
end

-- What every reply can carry besides its answer. True when the record is gone.
local function take_reply(view, data, since)
  if data.deleted then
    if view == app and project_tab() and scope_id() ~= state.project then
      state.selected_project = nil
      tabs:select(1)
    else view.closed = true end
    return true
  end
  if data.route then route = data.route end
  store.announce(data, since)
end

-- One request of a query. With context the board holds it open until there is
-- news: one store process for 50 s on an unchanged board. An older board
-- answers at once, and the interval of the query spaces the requests.
function store.ask(exec, view, request, context)
  if context and live_reads then
    request.timeout = 50
    context.wait()
  end
  local argv, opts = command(request, true)
  local data, problem, transient
  if context then data, problem, transient = decode(exec(argv, opts))
  else data, problem, transient = decode(store.fetch(exec, argv, opts, view)) end
  if not data and (request.timeout or request.live) and problem and problem:find("Unknown field", 1, true) then
    live_reads, request.timeout, request.live = false, nil, nil
    return store.ask(exec, view, request, context)
  end
  return data, problem, transient
end

-- An open record. One query reads it, and another waits for news of it: a fetch
-- can't tell Ctrl+R from a poll, and Ctrl+R has to read the record again.
--   key       the parts that name the record
--   record()  the request that reads it
--   news(data)  the request that asks for news, with the revision in data
--   apply(data)  shows it
--   whole     news brings the record itself
function store.follow(view, opts)
  local revision, watch_revision, current
  local function key(name)
    local parts = { "tasks", name, board or "local", tostring(board_folder or "") }
    for _, part in ipairs(opts.key) do parts[#parts + 1] = part end
    return parts
  end
  local function ask(exec, request, context)
    local data, problem = store.ask(exec, view, request, context)
    if data then
      store.announce(data, request.since)
      data.activity, view.needs_frame = nil, true
    end
    return data, problem
  end
  local function show_problem()
    local record, news = view:observed("record"), view:observed("news")
    view.message = record and record.error or news and news.error or nil
  end
  local follow_news
  -- Until the record has been read there is nothing to wait with, so ask again.
  local function read_record(again)
    view:observe("record", { key = key(opts.key[1] .. " record"), stale = opts.whole and 0 or math.huge,
      every = again and 1 or nil, idle_every = 10, hidden_every = 30,
      fetch = function(exec) return ask(exec, opts.record()) end }, function(data, result)
      read_record(result.error ~= nil)
      show_problem()
      if not data or result.error or take_reply(view, data) then return end
      current, revision, watch_revision = data, data.revision, data.watch_revision
      opts.apply(data)
      follow_news()
    end)
  end
  function follow_news()
    view:observe("news", { key = key(opts.key[1] .. " news"), enabled = revision ~= nil, pulse = false, keep = 0,
      every = 1, idle_every = 10, hidden_every = 30, fetch = function(exec, context)
        local request = opts.news(current)
        -- After a failure ask at once whether the board is back. It would hold
        -- a request with a revision until something changes.
        if view:observed("news").error then return ask(exec, request) end
        request.since, request.since_watch = revision, watch_revision
        return ask(exec, request, context)
      end }, function(news, result)
      show_problem()
      if not news or result.error or take_reply(view, news) then return end
      local failed = view:observed("record").error
      local changed = news.revision ~= revision or news.watch_revision ~= watch_revision
      if not opts.whole then
        revision = news.revision
        if failed then ui.queries(view.host):invalidate(key(opts.key[1] .. " record")) end
      elseif changed or failed then
        ui.queries(view.host):set(key(opts.key[1] .. " record"), news)
      end
    end)
  end
  read_record(true)
end

local function styled(text, style) return { { text, style } } end
local function parent_label(item)
  if not item.parent then return end
  local kind = item.parent == item.project and "Project" or item.parent == item.lane and "Lane"
    or item.kind == "comment" and "Task" or "Parent"
  return kind .. " #" .. item.parent
end

local field_icons = { effective_status = glyph("doing"), status = glyph("doing"), satisfied = glyph("success"),
  completed = glyph("success"), total = glyph("total"), priority = glyph("ahead"), requires = glyph("requires"),
  parent = glyph("parent"), project = icons.project, lane = icons.lane, block_id = glyph("pane"),
  owner_block = glyph("pane"), agent = glyph("agent"), owner_agent = glyph("agent"), pane_name = glyph("pane"),
  owner_pane_name = glyph("pane"), title = glyph("log"), location = glyph("link"), path = glyph("path"),
  repo = glyph("repo"), artifact = glyph("lane_open") }
-- Time limits are stored as minutes and Unix seconds.
local event_values = { limit_minutes = { "Time limit", limits.label }, timeout_stage = { "Alert to" },
  timeout_due = { "Next step", ui.local_time } }
for _, field in ipairs(limits.fields) do event_values[field.key] = { field.label .. " limit", limits.label } end
for key in pairs(event_values) do field_icons[key] = glyph("time") end
local function event_value(key, value)
  local format = event_values[key] and event_values[key][2]
  return format and type(value) == "number" and format(value) or value
end
function H.event_document(event, pane)
  local changes = event.changes
  -- The two sides of a handover, each with the harness its own event recorded.
  -- An older event has none, and what holds the task now says nothing about it.
  local programs = { agent = "pane_program", owner_agent = "owner_program",
    coordinator_agent = "coordinator_pane_program" }
  local function party(key, side, style)
    local name = changes[key][side]
    if not programs[key] or type(name) ~= "string" or name == "" then return end
    local recorded = changes[programs[key]]
    return ui.agent({ name = name, program = recorded and recorded[side], icons = rex.args.icons }, { style = style })
  end
  local created = event.action == "created"
  local comment = event.kind == "comment"
  local actions = { state = "Status changed", depend = "Dependency added", undepend = "Dependency removed",
    attached = "Artifact attached", detached = "Artifact detached", scope = "File scope added",
    unscope = "File scope removed", coordinator = "Coordinator changed", prioritized = "Priority changed" }
  local subject = title_case(event_item(event))
  local parent = parent_label(event)
  if comment then subject = subject .. " " .. event.action .. (parent and " on " .. parent or "")
  else subject = subject .. "  " .. G.sep .. "  " .. (actions[event.action] or title_case(event_action(event))) end
  local stamp = event_time(event.at, { precise = true })
  local byline = { agent_span(event, false, { place = true }), { "  " .. G.sep .. "  " .. stamp, "muted" } }
  if parent and not comment then byline[#byline + 1] = { "  " .. G.sep .. "  " .. parent, "muted" } end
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
    -- The readable request and comment already cover these structured fields.
    if key ~= "decision_questions" and key ~= "decision_answers" and key ~= "mesh_reply" and not key:match("^assignee_")
        and key ~= "description" and key ~= "owner_program" and not key:match("pane_program$")
        and not (created and shown and change.before == nil) then
      keys[#keys + 1] = key
    end
  end
  table.sort(keys)
  local fields = {}
  for _, key in ipairs(keys) do
    local change = { before = event_value(key, changes[key].before), after = event_value(key, changes[key].after) }
    local label = event_values[key] and event_values[key][1] or title_case((key:gsub("_", " ")))
    local field = { icon = field_icons[key], label = label }
    local before = change.before ~= nil and change.before ~= ""
    local after = change.after ~= nil and change.after ~= ""
    local from, to = party(key, "before", "text"), party(key, "after", "accent")
    if before and after and change.before ~= change.after then
      if from then field.value = { from, { " " .. G.arrow_right:pad(), "muted" }, to } else field.transition = change end
    elseif after then field.value = to and { to } or change.after
    elseif before then field.value = from and { from, " (removed)" } or tostring(change.before) .. " (removed)"
    else field.value, field.style = "Cleared", "muted" end
    fields[#fields + 1] = field
  end
  pane.gap = #keys > 0
  fields[#fields + 1] = pane
  sections[#sections + 1] = { title = #keys > 0 and (created and "Details" or "Changes") or nil, fields = fields }
  local message = comment and body and (body.after ~= "" and body.after or body.before)
  return ui.detail_document{ title = subject, byline = byline, sections = sections }, message ~= "" and message or nil
end

-- Read the original event by ID, including the full text of long comments.
if rex.args.event_id then
  local body = ui.rich_text{ word_wrap = true, max_width = 96 }
  local current, pane, message
  local function render()
    next_time_change = math.huge
    local rows
    rows, message = H.event_document(current, pane)
    body:set_content(rows, true)
    return true
  end
  local event_view = ui.app{
    body = reader_body(body), focus = body, on_layout = H.layout_reader,
    selection_value = function() return message or (body.value ~= "" and body:plain_text()) end,
    shortcuts = ui.reader_shortcuts{ title = "History" },
    on_tick = function(_, now)
      local expired = expire_notice(now)
      return (current and now >= next_time_change and not body:selection() and render()) or expired
    end,
  }
  store.follow(event_view, { key = { "event", rex.args.event_id },
    record = function() return { op = "event", id = rex.args.event_id, live = live_reads or nil } end,
    news = function(event) return { op = "revision", id = event.item } end,
    apply = function(event)
      current, pane = event, pane_field(event)
      render()
    end })
  return event_view:run{ id = child_status("tasks-event"), app = "rex-tasks" }
end

-- Keep the list, filter and scroll position underneath the entry reader.
-- Refresh by ID so removing a row never substitutes the next attachment.
local function open_entry(_, item)
  local id, tab, parent = item.id, state.tab, scope_id()
  local artifact = tab == "artifacts"
  local label = (artifact and "Artifact #" or "File scope #") .. id
  local body = ui.rich_text{ word_wrap = true, max_width = 96 }
  local location, picture
  local function show(entry)
    location = entry and entry.id == id and (artifact and entry.location or entry.path)
    picture = location and artifact and images.is_image(entry) and entry or nil
    local document
    if not location then
      document = { byline = artifact and "Artifact no longer attached" or "File scope no longer declared" }
    elseif picture then
      local attachment = type(entry.attachment) == "table" and entry.attachment or {}
      local fields = { { icon = glyph("image"), label = "Size", value = images.size_text(attachment.size) } }
      if attachment.width and attachment.height then
        fields[#fields + 1] = { icon = glyph("total"), label = "Dimensions", value = attachment.width .. " x " .. attachment.height }
      end
      fields[#fields + 1] = { icon = glyph("log"), label = "Type",
        value = images.type_text(attachment.mime) and (images.type_text(attachment.mime) + G.sep + attachment.mime)
          or attachment.mime or "Image" }
      fields[#fields + 1] = pane_field(entry)
      document = { title = entry.title, byline = { { entry.kind, "accent" }, { "  " .. G.sep .. "  ", "info" },
        agent_span(entry, false, { place = true }) }, fields = fields,
        sections = { { title = "Description", paragraphs = entry.description ~= "" and { entry.description } or nil },
          { paragraphs = { { { "Enter or O", "accent" }, { ": open image", "text" } } } } } }
    elseif artifact then
      document = { title = entry.title, byline = { { entry.kind, "accent" }, { "  " .. G.sep .. "  ", "info" },
        agent_span(entry, false, { place = true }) },
        fields = { { icon = glyph("link"), label = "Location", value = entry.location }, pane_field(entry) },
        sections = { { title = "Description", paragraphs = entry.description ~= "" and { entry.description } or nil } } }
    else
      document = { title = label, fields = { { icon = glyph("path"), label = "File or directory", value = entry.path },
        { icon = glyph("repo"), label = "Repository", value = entry.repo } } }
    end
    body:set_content(ui.detail_document(document), true)
  end
  local context = ui.section_header(ui.status{ left = heading.left, right = heading.right })
  local entry_view = ui.app{
    selection_value = function() return location end,
    body = ui.column{ context, ui.rule{ segments = board_location, icons = rex.args.icons }, body }, focus = body,
    on_layout = function(self, _, height)
      context.hidden = height < 2
      self.body[2].hidden = height < 4 or (not remote and not route.origin)
    end,
    shortcuts = ui.reader_shortcuts{ title = label },
    hints = function()
      local hints = { { "Esc", "Back", "muted", action = "quit" }, ui.refresh_hint }
      if picture then table.insert(hints, 1, { "Enter", "Open image", "success", action = "open" }) end
      return hints
    end,
    on_key = function(self, key, y)
      if picture and (key == "open" or (key == "text" and (y == "o" or y == "O"))) then
        if not self.viewing.pending then
          self:notify("Opening image…", "progress")
          self.viewing:run{ artifact = picture, parent = parent }
        end
        return true
      end
      return false
    end,
    on_tick = function(_, now) return expire_notice(now) end,
  }
  -- The file, from the board's disk when the board is on this computer, else from the board
  -- over the same route as every other request. The picture opens beside the viewer with Leaf.
  entry_view.viewing = entry_view:mutation{
    scope = "tasks-images",
    run = function(exec, input)
      local attachment = type(input.artifact.attachment) == "table" and input.artifact.attachment or {}
      if not remote then
        local path = images.local_file(board_folder, images.stored_name(input.artifact), attachment.size)
        if path then return { path = path } end
      end
      local path, problem = images.fetch(exec, function(request)
        local answer, why = decode(exec(command(request, true)))
        if type(answer) == "table" and answer.error then return nil, ui.readable_error(answer.error) end
        return answer, why
      end, input.artifact, input.parent, attachment.size)
      if not path then return nil, problem end
      return { path = path }
    end,
    on_success = function(found)
      if not ui.here():which("leaf") then
        entry_view:notify("Leaf is not installed" + G.sep + ("Image saved to " .. home_path(found.path)), "warning")
        return
      end
      local result, err = ui.open_pane(rex, { position = "right", ratio = 0.5, label = "media-image",
        command = { "leaf", "open", found.path } })
      if result then entry_view:notify(nil)
      else entry_view:notify("Cannot open the image: " .. tostring(err) + G.sep + home_path(found.path), "warning") end
    end,
    on_error = function(problem) entry_view:notify("Cannot open the image: " .. problem, "warning") end,
  }
  local function request()
    return { op = "screen", tab = tab, id = parent, limit = 1, cursor = id > 1 and id - 1 or nil }
  end
  show(item)
  app:push(entry_view)
  store.follow(entry_view, { key = { tab, parent or false, id }, whole = true, record = request, news = request,
    apply = function(data) show(data.items and data.items[1]) end })
end
scopes.on_open, artifacts.on_open = open_entry, open_entry

function H.field_text(value, placeholder)
  if not value or value == "" then return { placeholder, "muted" } end
  return { value, "text" }
end

local edit_limits -- Defined with the record actions.
-- The three limits in force for a project or lane, and where each comes from.
-- Older board hosts send none.
function H.limit_section(item)
  if type(item.time_limits) ~= "table" then return end
  local entries = {}
  for _, field in ipairs(limits.fields) do
    local minutes = tonumber(item.time_limits[field.key])
    if minutes then
      local source = item[field.key] and "set here" or item.kind == "lane" and "inherited" or "default"
      entries[#entries + 1] = { id = "limit:" .. field.key, icon = glyph("time"), icon_style = "accent",
        label = ui.compact() and field.short or field.label,
        value = { { limits.label(minutes), "text" }, { "  " .. G.sep .. "  " .. source, item[field.key] and "accent" or "muted" } },
        action = "Edit limits", on_open = function() edit_limits(item, field.key) end }
    end
  end
  if #entries == 0 then return end
  return { title = "Time limits", [route.read_only and "fields" or "items"] = entries }
end

local function metadata(item, now)
  local group = item.kind ~= "task"
  local rows = {}
  if group then
    local bar = progress_spans(item, 12)
    if item.effective_status ~= "open" then bar[#bar + 1] = { "  " .. G.sep .. "  " .. item.effective_status, tone(item) } end
    rows[#rows + 1] = bar
    if structure.lead_name(item) then rows[#rows + 1] = { { "Lead ", "muted" }, structure.lead_span(structure.lead_name(item), "info") } end
  else
    local status = styled(icon(item) .. " " .. title_case(item.effective_status), tone(item))
    if item.priority ~= nil then status[#status + 1] = { "  " .. G.sep .. "  Priority " .. item.priority, "muted" } end
    rows[#rows + 1] = status
    local clock, step = status_clock(item, now)
    if clock then rows[#rows + 1] = { clock[1] } end
    if step then rows[#rows + 1] = styled(timeout_texts(item, step)[1], "danger") end
    if returns(item) then rows[#rows + 1] = returns(item) end
    if item.lead_only then rows[#rows + 1] = styled("Queued for lead", "info") end
    if item.assignee then rows[#rows + 1] = styled("Assigned to " .. assignee(item), "info") end
    if item.user_hold then rows[#rows + 1] = styled("Blocked by user", "warning") end
    if item.effective_status ~= item.status then rows[#rows + 1] = "Workflow" + G.sep + item.status end
  end
  local function byline(label, record, held)
    local _, name, block = contact_fields(record, held)
    rows[#rows + 1] = { { label .. " ", "muted" }, agent_span(record, held, { place = true }) }
    if not named_pane(name) then rows[#rows + 1] = styled(block, "muted") end
  end
  rows[#rows + 1] = ""
  if item.coordinator then
    byline("Coordinator", item.coordinator)
  end
  if item.owner_block ~= "" and item.owner_block == item.block_id and actor_name(item, true) == actor_name(item) then
    byline("Claimed and last updated by", item)
  else
    if item.owner_block ~= "" then byline("Claimed by", item, true) end
    byline("Last updated by", item)
  end
  return { title = group and "Progress" or "Status", paragraphs = rows }
end

-- Keep every excerpt attached to its original audit event, even after edits.
local function recent_activity(item, now)
  local entries = {}
  local events = item.recent_activity
  if not events then
    -- Older board hosts return comment excerpts without event IDs. Keep
    -- them readable without guessing which history row they came from.
    local paragraphs = {}
    for _, comment in ipairs(item.recent_comments or {}) do
      paragraphs[#paragraphs + 1] = { agent_span(comment, false, { place = true }), { "  Commented", "info" },
        { "\n" .. comment.body .. (comment.truncated and "…" or ""), "text" } }
    end
    paragraphs[#paragraphs + 1] = styled("Open History for all events. Update Rex on the board host for the timeline.", "muted")
    return { title = "Recent activity", paragraphs = paragraphs }
  end
  for i, event in ipairs(events) do
    local mark = feed_styles[event.category] or { glyph("lane"), "accent" }
    local symbol, style = status_icons[event.status] or mark[1], colors[event.status] or mark[2]
    local action = event.summary
    if event.category == "comment" then
      symbol = glyph("running")
      action = event.action == "updated" and "Edited comment" or "Commented"
    elseif event.category == "claim" then symbol = status_icons["in progress"] end
    -- Keep the separator and age together when the byline wraps.
    local line = { agent_span(event, false, { place = true }), { "  " .. action, style },
      { "  " .. G.sep .. "  " .. event_time(event.at, { now = now }), "muted", keep_together = true } }
    if event.subject_id ~= item.id then
      line[#line + 1] = { "\n#" .. event.subject_id .. " " .. event.subject_title, "title" }
    end
    if event.detail and event.detail ~= "" then line[#line + 1] = { "\n" .. event.detail, "text" } end
    if i < #events or item.more_activity then line[#line + 1] = "\n" end
    entries[#entries + 1] = { id = "event:" .. event.id, icon = symbol, icon_style = style, value = line,
      continuation = i < #events and "│" or nil, action = "View event",
      on_open = function() history:on_open(event) end }
  end
  local note = #entries == 0 and "No activity yet" or item.more_activity and "More in History"
  return { title = "Recent activity", items = entries, paragraphs = note and { styled(note, "muted") } or nil }
end

local function open_pane(label, options)
  options.directory, options.repository = rex.args.directory, rex.args.repository
  options.board = rex.args.board
  options.board_root = rex.args.board_root or (rex.args.status_id and rex.block_id:gsub("^block:", ""):gsub("%-", ""))
  options.icons = rex.args.icons
  options.source_block = rex.args.source_block or rex.block_id
  options.source_label = rex.args.source_label
  options.source_pane_name, options.source_program = rex.args.source_pane_name, rex.args.source_program
  local mark = options.comment_target and G.speech or options.event_id and G.clock_four
    or options.collection and G.chart_bar
    or ({ project = G.clipboard, lane = G.folder_opened, task = G.pushpin, comment = G.speech })[options.record_kind]
  local title = ui.pane_title((mark or G.page) + label)
  local floating = options.decision_id and { bounds = { 0.1, 0.15, 0.8, 0.7 } }
    or options.comment_target and { bounds = { 0.2, 0.25, 0.6, 0.5 } }
  local result, err = viewer_panes.open(title, options, floating)
  if not result then app.edit_notice = err or "Cannot open pane" end
  return result and result.block_ids and result.block_ids[1]
end

function H.relation_label(row)
  if row.relation == "conflict" then return "Conflicts with", "warning", glyph("blocked") end
  if row.relation == "replacement" then return "Superseded by", "muted", glyph("superseded") end
  if row.relation == "replaces" then return "Supersedes", "muted", glyph("returns") end
  if row.relation == "required by" then
    if row.unmet then return "Blocking", "warning", glyph("move") end
    return "Required by", "accent", glyph("move")
  end
  if row.unmet then return "Blocked by", "danger", glyph("arrow_left") end
  return "Requires", "accent", glyph("arrow_left")
end

-- Older hosts only previewed a few prerequisites and file conflicts.
function H.relation_preview(item)
  local preview, rows = item.related or {}, {}
  for _, link in ipairs(preview.dependencies and preview.dependencies.items or {}) do
    rows[#rows + 1] = { id = link.id, title = link.title, kind = link.kind, relation = link.relation,
      effective_status = link.effective_status,
      unmet = item.effective_status == "unmet prerequisites" and link.satisfied == 0 }
  end
  for _, scope in ipairs(preview.conflicts and preview.conflicts.items or {}) do
    rows[#rows + 1] = { id = scope.task, title = scope.title, kind = "task", relation = "conflict",
      effective_status = scope.status, repo = scope.repo, path = scope.path,
      owner_agent = scope.owner_agent, owner_pane_name = scope.owner_pane_name, owner_block = scope.owner_block }
  end
  return rows
end

local function relations(item, compact)
  local entries = {}
  for _, row in ipairs(item.relations or H.relation_preview(item)) do
    local label, style, mark = H.relation_label(row)
    local title = (row.kind == "project" and "Project " or "") .. "#" .. row.id .. " " .. ui.text(row.title)
    local value = { { title, "text" } }
    if row.relation == "conflict" then
      value[#value + 1] = "\n"
      value[#value + 1] = agent_span(row, true, { place = true, style = "muted" })
      value[#value + 1] = { "  " .. G.sep .. "  " .. row.repo .. ":" .. row.path, "muted" }
    end
    entries[#entries + 1] = {
      id = table.concat({ row.relation, row.id, row.repo or "", row.path or "" }, "\0"),
      label = label, label_style = style, icon = mark, icon_style = style, value = value,
      badge = title_case(row.effective_status), badge_style = tone(row), action = "Open " .. row.kind,
      on_open = function() records:on_open(row) end }
  end
  local note
  if not item.relations then note = "Update Rex on the board host to see all relations."
  elseif #entries == 0 then note = "No relations" end
  if #entries > 0 and not compact then
    table.insert(entries, 1, { column_heading = true, label = "Relation", badge = "Status", value = "Record", icon = "",
      label_style = "table_heading", style = "table_heading", badge_style = "table_heading" })
  end
  return { title = "Relations", items = entries, paragraphs = note and { styled(note, "muted") } or nil }
end

local details = ui.rich_text{ word_wrap = true, scroll_to_items = true }
local function describe(item, keep_position, compact)
  if compact ~= nil then details.compact = compact end
  details.as_of = details:selection() and details.as_of or os.time()
  local body = H.field_text(item.description, item.kind == "comment" and "Empty comment" or "No description")
  if item.kind == "comment" then
    local parent = parent_label(item)
    local latest = (item.recent_history or {})[1]
    local byline = { { latest and latest.action == "created" and "Posted by " or "Last updated by ", "muted" },
      agent_span(item, false, { place = true }) }
    if latest and latest.at then
      byline[#byline + 1] = { "  " .. G.sep .. "  " .. event_time(latest.at, { now = details.as_of }), "muted" }
    end
    if parent then byline[#byline + 1] = { "  " .. G.sep .. "  " .. parent, "muted" } end
    if not keep_position or not details.pane then details.pane = pane_field(item) end
    details:set_content(ui.detail_document{ byline = byline, sections = {
      { title = "Message", paragraphs = { { body } } }, { fields = { details.pane } },
    } }, keep_position)
    return
  end
  local sections = { metadata(item, details.as_of), { title = "Description", paragraphs = { { body } } } }
  if item.decision_request then
    table.insert(sections, 1, { title = "Needs decision", paragraphs = { item.decision_request } })
  end
  if item.kind == "project" or item.kind == "lane" then sections[#sections + 1] = H.limit_section(item) end
  if item.kind == "task" or item.kind == "project" then sections[#sections + 1] = relations(item, details.compact) end
  sections[#sections + 1] = recent_activity(item, details.as_of)
  details:set_content(ui.detail_document{ sections = sections }, keep_position)
end

-- Keep Progress alive while other tabs read their own rows. In particular,
-- loading comments must not discard the selected task or its tree filter.
local project_rows = ui.records{ center_empty = true, whole_records = true, wheel_select = true, highlight_changes = record_signature,
  search_text = records.search_text, render = records.render, format = records.format }
local function select_list()
  list = collections[state.tab] or (project_tab() and project_rows or records)
  state.projects = nil
  -- Tabs of one record share its heading, including during a background read.
  if not state.id then state.item = nil end
  if not tree_active() then
    if list == records or list == project_rows then list:set_items({}) end
    if list.query ~= "" then list:filter("") end
  end
  state.next_cursor, state.revision, state.watch_revision, state.stamp = nil, nil, nil, nil
  state.advance, state.fold_request = nil, nil
end
local collection_title
local function configure_tabs()
  select_list()
  local kind = state.kind
  local items = {}
  local function add(key, label, short, glyph)
    items[#items + 1] = { key = key, label = label, short = short, icon = glyph }
    if key == state.tab then tabs.index = #items end
  end
  if rex.args.collection then
    if state.tab == "timeline" then collection_title = "Activity" end
    if state.tab == "decisions" then collection_title = "Decisions" end
    assert(collection_title, "Unknown Tasks collection")
    return
  end
  if not kind then
    add("tree", "&Progress", "Prog", glyph("progress"))
    add("history", "&History", "Hist", glyph("history"))
    add("ready", "&Ready", nil, glyph("ready"))
  end
  add("details", "&Details", "Det", glyph("log"))
  if kind == "lane" or kind == "task" then
    add("work", kind == "lane" and "Tas&ks" or "&Comments", nil, glyph("grid"))
  end
  if not kind or kind == "lane" or kind == "project" then add("comments", "&Comments", "Chat", glyph("comment")) end
  if kind == "task" then add("scopes", "File &scopes", "Scopes", glyph("files")) end
  if kind ~= "comment" then add("artifacts", "&Artifacts", "Art", glyph("path")) end
  if kind then add("history", "&History", "Hist", glyph("history")) end
  tabs.items = items
end

function feed:current()
  if not tree_active() or not state.projects then return end
  local selected = app:current_item(list)
  return selected and state.projects[state.project or selected.project or selected.id]
end
-- A board owns one Activity split. Its pane stays on the project it opened
-- with, even when Progress moves to another project.
local activity_pane = ui.pane_toggle(rex, function()
  local project = feed:current()
  if project then
    return open_pane("Activity" + G.sep + ui.fit_head(project.title, 48),
      { record_id = project.id, record_kind = "project", collection = "timeline" })
  end
end)

local decision_pane = ui.pane_toggle(rex, function()
  return open_pane("Decisions", { collection = "decisions", project = state.project, project_title = state.project_title })
end)

-- Track only our editor. When its layer closes, re-read the board right
-- away, even if a remote long poll is pending or this list has been idle.
local decision_editor = ui.pane_toggle(rex)
local function decide(item)
  if route.read_only then app.edit_notice = read_only_message() return end
  local id = open_pane(ui.pane_title("Decision #" .. item.id, item.title), { decision_id = item.id })
  if id then decision_editor:own(id) end
end

function records:on_open(item)
  if state.tab == "decisions" then return decide(item) end
  if item.kind == "project" and not item.relation then
    if tree_active() and not app.source then return end
    -- A project link in search or History targets the existing Details tab.
    if not state.id then
      state.selected_project = item.id
      return tabs:accelerate("d")
    end
    return
  end
  local label = title_case(item.kind) .. " #" .. item.id
  if item.title and item.title ~= "" then label = label + G.sep + ui.fit_head(item.title, 48) end
  open_pane(label, { record_id = item.id, record_kind = item.kind, record_title = item.title, hide_finished = not finished.checked })
end
function history:on_open(item)
  open_pane(("History #" .. item.id) + G.sep + event_item(item), { event_id = item.id })
end
activity.on_open = history.on_open
ready.on_open, project_rows.on_open = records.on_open, records.on_open

local function source_label(item)
  if list == activity then
    return author_name(item) .. "  " .. item.summary .. " #" .. item.subject_id .. "  " .. activity_text(item)
  end
  if list == history then return event_item(item) .. "  " .. event_change(item) end
  if list == scopes then return item.repo .. "  " .. item.path end
  if list == artifacts then return item.title .. "  " .. item.location end
  return title_case(item.kind or "task") .. " #" .. item.id .. "  " ..
    (item.kind == "comment" and first_line(item.description) or item.title or "")
end

local function board_search()
  return {
    title = (state.project_title or "Board") + G.sep + (collection_title or ui.caption(tabs:current().label)), label = source_label,
    open = function(item) list:on_open(item) end,
    scope = function()
      return { tostring(board), tostring(board_folder), tostring(state.tab), tostring(scope_id()),
        lists_work() and not finished.checked }
    end,
    fetch = function(exec, query, cursor)
      local argv, options = command({ op = "search", id = scope_id(), tab = state.tab,
        hide_finished = lists_work() and not finished.checked or nil,
        query = query, cursor = cursor, limit = 100 }, true)
      return ui.search_json(exec, argv, options, rex)
    end,
  }
end
records.source_search, project_rows.source_search = board_search, board_search
for _, view in pairs(collections) do
  view.source_search = board_search
end

-- Rows are on screen once state.revision is known. Before that the board is
-- waiting, or unavailable when the read failed.
function store.board_status()
  if state.revision ~= nil then return "ready" end
  if app.readers and app.readers.tab then return "waiting" end
  local read = app:observed(rex.args.ssh and "target" or "page")
  if not read then return end
  return read.error and not read.fetching and "unavailable" or "waiting"
end
local function waiting_for_page() return store.board_status() == "waiting" end
local function unavailable_board() return store.board_status() == "unavailable" end

function store.board_problem()
  local read = app:observed(rex.args.ssh and "target" or "page")
  if read and read.error and not read.fetching then
    return state.revision ~= nil and read.error + G.sep + G.key_ctrl + "R to retry" or read.error
  end
  local news = app:observed("news")
  return news and news.error or nil
end

local batch_size = 25
local choose_board, load_page
do -- Only load_page is needed below.
local function hides_finished() return lists_work() and not finished.checked or nil end
local function fold_list(folded)
  if not tree_active() or not next(folded) then return end
  local ids = {}
  for id in pairs(folded) do ids[#ids + 1] = tostring(id) end
  table.sort(ids)
  return table.concat(ids, ",")
end
local function board_key(name, folded)
  return { "tasks", name, board or "local", tostring(board_folder or ""), state.tab, scope_id() or false,
    hides_finished() or false, fold_list(folded) or "" }
end
local function key_name(key)
  local parts = {}
  for i, part in ipairs(key) do parts[i] = tostring(part) end
  return table.concat(parts, "\n")
end
local function board_request(folded, cursor, limit)
  return { op = "screen", id = scope_id(), tab = state.tab, locate = locating or nil, remember = picked,
    hide_finished = hides_finished(), folded = fold_list(folded), limit = limit, cursor = cursor }
end

-- A plain SSH pane finds its repository once, for all tabs.
function H.find_board()
  local argv = ui.command(ui.plugin_dir() .. "resolve.lua", {
    source_block = rex.args.source_block, ssh = rex.args.ssh, repository = rex.args.repository,
  })
  argv[#argv + 1] = "--json"
  local key = { "tasks", "target", rex.args.source_block or "", tostring(rex.args.ssh.id) }
  local before = app:observed("target")
  -- Trying again by hand doesn't end the tries that the board makes by itself.
  local def = { key = key, stale = math.huge, keep = 0, every = before and store.retry_target and 1 or nil,
    idle_every = 10, hidden_every = 30, fetch = function(exec)
      local target, problem, transient = decode(exec(argv, { timeout = 45 }))
      store.retry_target = transient or false
      return target, problem
    end }
  local function found(target, result)
    if result.error and not result.fetching and store.retry_target ~= (def.every ~= nil) then
      -- A connection that failed is tried again, ever less often.
      def.every = store.retry_target and 1 or nil
      app:observe("target", def, found)
    end
    if not target or result.error then return end
    rex.args.repository, rex.args.ssh = target, nil
    pane_remote, remote = true, true
    app:unobserve("target")
    -- A tab that has not settled yet reads by itself.
    if not (app.readers and app.readers.tab) then load_page{ after = state.first_row } end
  end
  app:observe("target", def, found)
  if before and before.error then ui.queries(app.host):invalidate(key) end
end

-- Wait for the next revision. The reply that brings it is also the first batch
-- of the new rows. again replaces the request that is open or was due.
local function follow_board(again)
  local key = board_key("news", state.folded)
  app:observe("news", { key = key, pulse = false, keep = 0,
    -- Keep visible decision queues current while the user answers in another pane.
    every = 1, idle_every = rex.args.collection == "decisions" and 1 or 10, hidden_every = 30,
    fetch = function(exec, context)
      local request = board_request(state.folded, nil, math.min(100, math.max(batch_size, #list.items)))
      -- After a failure ask at once whether the board is back. It would hold a
      -- request with a revision until something changes.
      local failed = app:observed("news").error or app:observed("page").error
      if not failed then
        request.since, request.since_watch, request.stamp = state.revision, state.watch_revision, state.stamp
      end
      local data, problem = store.ask(exec, app, request, not failed and context or nil)
      if not data then return nil, problem end
      store.announce(data, request.since)
      data.activity, app.needs_frame = nil, true
      -- Each reply counts as new, so one that ends a failure is always heard.
      store.asked = (store.asked or 0) + 1
      data.asked = store.asked
      return data
    end }, function(news, result)
    if not news or result.error or take_reply(app, news) then return end
    local page = app:observed("page")
    if not page or page.fetching then return end
    if not page.error and news.revision == state.revision and news.watch_revision == state.watch_revision then
      -- Only stores that returned a stamp understand it.
      state.stamp = news.stamp
      return
    end
    load_page{ quiet = true, first = news }
  end)
  if again then ui.queries(app.host):invalidate(key) end
end

-- Put a snapshot on screen. plan says why it was read.
local function show_page(plan, data)
  local found = plan.found or locating and data.located
  if locating then
    locating = false
    if found then
      board_folder, plan.found = found.repository, found
      if found.reason ~= "folder" then
        set_board(found.repository, found.board)
        -- The reason comes first: a narrow pane cuts the end of a notice.
        local path = home_path(found.repository)
        local place = found.board or path:match("[^/]+$") or path
        if found.reason == "gone" then app:notify("This pane's folder is gone" + G.sep + ("Showing " .. place), "warning")
        elseif found.reason == "mesh" then app:notify("The projects of this repository are on " .. place, "info")
        elseif found.reason == "picked" then app:notify("Picked for this pane: " .. place, "info")
        else app:notify("This pane's agent works in " .. place, "info") end
      end
      -- The board may have its name only now. Keep the answer under it, which
      -- shows it.
      local key = board_key("page", plan.folded)
      if key_name(key) ~= state.page then
        plan.def.key, plan.def.stale, state.page = key, 1, key_name(key)
        ui.queries(app.host):set(key, data)
        app:observe("page", plan.def, plan.def.on_change)
        return
      end
    end
  end
  state.revision, state.watch_revision, state.stamp = data.revision, data.watch_revision, data.stamp
  state.item, state.next_cursor = data.item, data.next_cursor
  if data.decision_count then state.decision_count = data.decision_count end
  if state.project and data.item and data.item.id == state.project then state.project_title = data.item.title end
  state.fold_request = nil
  local items = data.items
  if tree_active() then
    state.projects = {}
    for _, row in ipairs(items) do
      if row.kind == "project" then state.projects[row.id] = row end
    end
    -- A read can discover the last project disappeared while another tab was
    -- open, without a revision notification.
    if finished.checked and #items == 0 then forget_deleted_project() end
    state.folded = plan.folded
  end
  -- Only a live update marks changed rows; opening a tab, paging, folding
  -- and filters rebuild the list quietly.
  local latest = list == activity and list.index == 1 and list.query == ""
  if plan.live or not list.quietly then list:set_items(items)
  else list:quietly(list.set_items, items) end
  if latest and list.index > 1 then list:select(1) end
  if state.tab == "details" and data.item then describe(data.item, plan.keep_content) end
  if plan.after then plan.after() end
  -- An empty board is rarely what the pane was opened for.
  if found and (found.others or 0) > 0 and (#items == 0 or found.reason == "gone") and tree_active()
      and not rex.args.pick and #app.pages == 0 then
    local folder = home_path(found.repository)
    choose_board(found.reason == "gone" and "This pane's folder is gone" or
      "No projects in " .. (folder:match("[^/]+$") or folder))
  end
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
  plan.after, plan.found = nil, nil
end

-- Read the rows of the current tab, or the next batch of them. What an earlier
-- read of the same tab left is on screen until the answer comes.
--   keep_content  the rows on screen stay valid until then
--   fold     the folds to show, once their rows are here
--   extend   read the next batch only
--   after    called with the first rows
--   hold     show what is known, and read later
--   quiet, first  news of the board, and the batch it brought
function load_page(options)
  options = options or {}
  app:cancel_named("tab")
  if rex.args.ssh then
    state.first_row = options.after
    H.find_board()
    return true
  end
  if project_tab() and not scope_id() then
    app:unobserve("page")
    app:unobserve("news")
    return false
  end
  local plan = { folded = options.fold or state.folded, after = options.after, first = options.first,
    extend = options.extend, fold = options.fold, top = options.after ~= nil, live = options.quiet,
    keep_content = options.keep_content or options.quiet }
  local key = board_key("page", plan.folded)
  local name = key_name(key)
  local same, held = app:observed("page") ~= nil and state.page == name, state.held
  if same and held and not options.hold then plan = held end
  if not options.quiet then
    state.fold_request = options.fold
    if not options.extend then state.advance = nil end
    if not plan.keep_content and not same then state.revision = nil end
  end
  -- A read of the same rows leaves the wait alone. It stays valid, and it is
  -- what notices that a broken board is back.
  if not same then app:unobserve("news") end
  state.page, state.held = name, options.hold and plan or nil
  local function fetch(exec)
    local first = not plan.used
    plan.used = true
    local transient
    local function ask(cursor, limit)
      local request = board_request(plan.folded, cursor, limit)
      local data, problem, temporary = store.ask(exec, app, request)
      transient = temporary
      if data then
        -- The board has noted the choice.
        if request.remember then picked = nil end
        store.announce(data)
        data.activity = nil
      end
      return data, problem
    end
    local step = math.max(batch_size, math.min(100, (app.height or 0) - tabs.height))
    local extend = first and plan.extend
    local data, problem = store.read_pages(ask, {
      rows = first and plan.top and batch_size or math.max(batch_size, #list.items + (extend and step or 0)),
      step = step, first = first and plan.first or nil,
      prefix = extend and { items = list.items, revision = state.revision, watch_revision = state.watch_revision,
        next_cursor = state.next_cursor } or nil,
      anchor = not plan.fold and not plan.top and function()
        local row = list:current()
        return row and row.id
      end or nil })
    state.transient = transient or false
    if not data or data.deleted then return data, problem or "Cannot read task tracker" end
    -- Each read counts as new, so one that ends with the same rows is heard too.
    store.asked = (store.asked or 0) + 1
    data.asked, data.forgotten = store.asked, store.forgotten or 0
    if tree_active() then
      -- Each continuation repeats its ancestors in context. Our prefix already contains them.
      local last_lane = {}
      for _, item in ipairs(data.items) do
        item.folded = plan.folded[item.id]
        if item.kind == "lane" then last_lane[item.id] = item.last_child end
        item.last_lane = last_lane[item.lane]
      end
    end
    return data
  end
  local function on_change(data, result)
    local current = not result.fetching and state.held ~= plan
    if result.error then
      -- Rows that this tab had before stay readable, with the failure above them.
      if data and state.revision == nil and not data.deleted and data.forgotten == (store.forgotten or 0) then
        show_page(plan, data)
      end
      state.advance = nil
      if state.fold_request then
        -- The rows on screen still have the old folds.
        state.fold_request = nil
        app:notify(result.error, { kind = "error", ttl = 3 })
        load_page{ keep_content = true }
      elseif state.revision ~= nil then
        -- The open wait would answer only when something changes, and leave the
        -- failure on screen until then. Ask instead whether the board is back.
        if current then follow_board(app:observed("news") ~= nil) end
      elseif state.transient ~= (plan.def.every ~= nil) then
        -- Ask again after a busy or timed-out first read. Other errors (such as
        -- an unknown board) need a manual refresh.
        plan.def.every = state.transient and 1 or nil
        app:observe("page", plan.def, on_change)
      end
      return
    end
    if not data or take_reply(app, data) then return end
    -- Rows from before a deletion may no longer exist.
    if not current and data.forgotten ~= (store.forgotten or 0) then return end
    if plan.def.every then
      plan.def.every = nil
      app:observe("page", plan.def, on_change)
    end
    show_page(plan, data)
    -- Wait for news of rows that were read, not of what an earlier read left.
    if current and state.revision ~= nil then
      plan.live, plan.fold, plan.keep_content = true, nil, true
      -- The board can be read, so a failed wait starts again at once.
      local news = app:observed("news")
      follow_board(news and news.error ~= nil)
    end
  end
  plan.def = { key = key, fetch = fetch, on_change = on_change, enabled = not options.hold,
    -- Reading by hand doesn't end the tries that the board makes by itself.
    every = same and state.revision == nil and state.transient and 1 or nil,
    idle_every = 10, hidden_every = 30 }
  app:observe("page", plan.def, on_change)
  if same and not held then ui.queries(app.host):invalidate(key) end
  -- A tab that comes back with its last failure hears nothing if it fails the
  -- same way again. Ask from here on whether the board is back.
  if not options.hold and state.revision ~= nil and app:observed("page").error and not app:observed("news") then
    follow_board()
  end
  return true
end
end

function finished:on_change()
  load_page{ fold = state.fold_request }
  if app.source then app.source:schedule() end
end
prefs:bind(finished)
-- A child starts with its opener's filter even if another pane changed the saved default.
if rex.args.hide_finished ~= nil then finished.checked = not rex.args.hide_finished end

local function load_more()
  local read = app:observed("page")
  if state.next_cursor and state.revision ~= nil and read and not read.fetching and not read.error then
    return load_page{ keep_content = true, extend = true }
  end
end

local function open_board(repository, alias)
  activity_pane:close(app)
  decision_pane:close(app)
  if app.handoff then app:end_handoff() end
  set_board(repository, alias)
  -- Start afresh, also when it is the board that is open already.
  app:unobserve("page")
  app:unobserve("news")
  route, notice, notice_until, moved = {}, nil, nil, nil
  app:unobserve("lanes")
  lane_totals, lane_totals_revision, lane_titles = {}, nil, {}
  locating, picked = false, true
  app:end_source()
  records:filter("")
  for _, view in pairs(collections) do view:set_items({}) view.received = nil end
  records:set_items({})
  records.received = nil
  state = { tab = "tree", folded = {} }
  configure_tabs()
  load_page()
end

local function choose_folder()
  ui.pick_folder(app, { title = "Open a folder's board", verb = "Open", path = board_folder,
    source_block = rex.block_id, icons = rex.args.icons, accepted = function(path) open_board(path) end })
end

-- The title says why when the list opens by itself.
function choose_board(title)
  dofile(ui.plugin_dir() .. "boards.lua")(ui, app, {
    title = title,
    current = function() return board_folder, board ~= "local" and board or nil end,
    command = function()
      return backend.command({ exec = rex.exec }, "tasks", { "--boards", rex.args.directory or "",
        rex.args.source_block or rex.block_id }), { timeout = 15 }
    end,
    choose = open_board, folder = choose_folder,
  })
end
-- Boards are picked here, also those on other computers. A pane inside ssh shows one there.
local function can_choose() return not state.id and not collection_title and not pane_remote and not rex.args.ssh end

local function first_row() list:select(1) end
local function tab_options()
  if not tree_active() then return { after = first_row } end
end

function tabs:on_change(item)
  if tree_active() then
    local row = app:current_item(records)
    state.selected_project = state.project or row and (row.project or (row.kind == "project" and row.id) or
      (row.kind == "lane" and row.parent)) or nil
  end
  app:end_source()
  state.tab = item.key
  select_list()
  if type(rex.exec) ~= "table" or not rex.exec.start then return load_page(tab_options()) end
  -- Show the tab at once, with the rows it had. Read it when the tab stays, and
  -- share any SSH discovery across rapid switches.
  local options = tab_options() or {}
  options.hold = true
  load_page(options)
  app:effect("tab", function() return load_page(tab_options()) end, { delay = ui.motion.fast })
end

local function comment(target)
  if target.kind == "comment" then return end
  open_pane("Comment" + G.sep + (title_case(target.kind) .. " #" .. target.id), {
    comment_target = { id = target.id, kind = target.kind, title = ui.fit_head(target.title, 100),
      icon = icon(target), color = color(target), revision = state.revision },
  })
end

local keys = {
  F3 = "boards", F4 = "reply", F5 = "local_board", F7 = "toggle_finished", F8 = "activity", F9 = "decisions",
  ["\20"] = "sort_next", ["[116;5u"] = "sort_next", ["\2"] = "sort_reverse", ["[98;5u"] = "sort_reverse",
  ["\4"] = "reply", ["[100;5u"] = "reply",
  ["[57349u"] = "delete",
  ["\24"] = "cancel", ["[120;5u"] = "cancel",
}
local shortcuts = {
  title = "Agent Tasks",
  { section = "Navigate" },
  { "Tab / Shift+Tab", "Switch tabs" },
  { glyph("arrow_up") .. " " .. glyph("arrow_down"), "Select row" },
  { "Double-click", "Open the selected record or activity event" },
  { "Ctrl+R", "Refresh" },
  { "F5", "Open the local board or follow the work pane to its new host.", short = "Switch board" },
  { "F3", "Open another board from the ones this machine knows, or from any folder.", short = "Open a board" },
  { "Esc", "Close pane" },
  { section = "Progress" },
  { G.arrow_left + G.arrow_right, "Fold or expand a branch, or move to its parent or first child.", short = "Fold / expand" },
  { "F7", "Include finished work in Progress and Tasks.", short = "Show finished" },
  { section = "Records" },
  { "Ctrl+X", "Cancel the selected task, or every unfinished task in a lane.", short = "Cancel" },
  { "Drag / Shift+arrows", "Select text" },
  { "Ctrl+T / Ctrl+B", "Sort loaded rows by the next column or reverse the order.", short = "Sort / reverse" },
}
local board_body = ui.column{ tabs, records, details, feed }
local record_nav = rex.args.collection and ui.rule{ segments = board_location, icons = rex.args.icons } or tabs
local record_body = ui.column{ heading, record_nav, records, details }
local loader = ui.loader{}
local board_loading = ui.column{ tabs, loader }
local no_project = ui.column{ tabs, ui.list{ center_empty = true, empty = "Select a project in Progress" } }
local record_loading = ui.column{ heading, record_nav, loader }
local unavailable = ui.list{ focusable = false, center_empty = true,
  empty = { text = glyph("alert") .. "  Board unavailable  " .. G.sep .. "  " .. (G.key_ctrl + "R to retry"),
    short = glyph("alert") .. "  " .. (G.key_ctrl + "R to retry") } }
-- A project header on a child list is context, never the selection.
local function deletable_project()
  if collection_title or waiting_for_page() or unavailable_board() or app.source then return end
  local project
  if tree_active() and app.focus == records and list.query == "" then project = records:current()
  elseif state.tab == "details" and app.focus == details then project = state.item end
  if project and project.kind == "project" then return project end
end
local closed_statuses = { done = true, cancelled = true, superseded = true }
structure.env.closed = closed_statuses
-- The task or lane that Block and Cancel act on: the selected row of the
-- outline, or the record open in a Details pane.
local function status_target()
  if (collection_title and state.tab ~= "decisions") or waiting_for_page() or unavailable_board()
      or app.source or route.read_only then return end
  local item
  if tree_active() or state.tab == "decisions" then item = records:current()
  elseif state.tab == "details" then item = state.item end
  if item and (item.kind == "task" or item.kind == "lane") then return item end
end
local function needs_decision(item)
  return item.kind == "task" and (item.status == "blocked" or item.status == "needs decision")
end
local function can_block(item)
  return item and item.kind == "task" and not closed_statuses[item.status] and not needs_decision(item)
end
-- Every way of replying uses the same record, including from its other tabs.
local function reply_target()
  if waiting_for_page() or unavailable_board() or app.source or route.read_only then return end
  local item
  if lists_work() or state.tab == "decisions" or state.tab == "ready" then item = list:current()
  elseif not collection_title and (state.id or project_tab()) then item = state.item end
  if item and item.kind ~= "comment" then return item end
end
local function reply_action()
  local item = reply_target()
  if not item then return end
  local decision = needs_decision(item)
  return { label = decision and "Write decision and unblock" or "Add comment",
    short = decision and "Decide" or "Comment", key = "Ctrl+D", alias = "F4",
    section = "Records", action = "reply" }
end
-- The project or lane whose limits Actions can change: the selected row of the
-- outline, or the record these tabs belong to.
local function limits_target()
  if collection_title or waiting_for_page() or unavailable_board() or app.source or route.read_only then return end
  local item
  if tree_active() then item = records:current()
  elseif state.id or project_tab() then item = state.item end
  if item and (item.kind == "project" or item.kind == "lane") and type(item.time_limits) == "table" then return item end
end
function edit_limits(item, key)
  if route.read_only then app.edit_notice = read_only_message() return end
  local function receive(id, result, err)
    local data, problem = decode(result, err)
    if type(data) == "table" and data.id == id and not data.error then return data end
    return nil, ui.readable_error(problem or type(data) == "table" and data.error or "Invalid task response")
  end
  limits.edit(app, { item = item, focus = key,
    key = { "tasks", "limits", board or "local", tostring(board_folder or ""), item.kind, item.id },
    read = function(exec, id, page)
      local argv, opts = command({ op = "get", id = id }, true)
      return receive(id, store.fetch(exec, argv, opts, page))
    end,
    save = function(exec, request)
      request.op = "set_limits"
      return receive(request.id, exec(write_command(request)))
    end,
    saved = function()
      app:notify("Time limits saved", "success")
      load_page{ keep_content = true }
    end })
end
-- The project or lane that merging, compacting and lane leads act on: the selected row of
-- the outline, or the record open in a Details pane.
local function structure_target()
  if collection_title or waiting_for_page() or unavailable_board() or app.source or route.read_only then return end
  local item
  if tree_active() then item = records:current()
  elseif state.id or project_tab() then item = state.item end
  if item and (item.kind == "project" or item.kind == "lane") and item.version then return item end
end
-- The project, lane or task that a picture goes to: as for a comment, the selected row or the open record.
function images.image_target()
  if collection_title or waiting_for_page() or unavailable_board() or app.source or route.read_only then return end
  local item
  if lists_work() or state.tab == "ready" then item = list:current()
  elseif state.id or project_tab() then item = state.item end
  if item and (item.kind == "project" or item.kind == "lane" or item.kind == "task") then return item end
end
-- Sources are { clipboard = true }, or { path, name } for a file. The write reads them, so the screen stays free.
function images.attach_images(target, sources)
  if app.board_write.pending then app.edit_notice = "Wait for the last change to be saved" return end
  app:notify("Attaching…", "progress")
  app.board_write:run{ op = "attach_image", id = target.id, kind = target.kind, images = sources }
end
local function can_cancel(item)
  return not collection_title and item and not closed_statuses[item.kind == "task" and item.status or item.effective_status]
end
app = ui.app{
  body = board_body,
  footer_order = ui.action_order{ "Ctrl+Enter", "Ctrl+D", "Ctrl+B", "Ctrl+X",
    "F3", "F5", "F7", "F8", "F9" },
  actions = function()
    local actions = {}
    if can_choose() then
      actions[#actions + 1] = { label = "Open a board", short = "Boards", key = "F3", action = "boards", section = "Board" }
      actions[#actions + 1] = { label = "Open a folder's board", section = "Board", run = choose_folder }
    end
    if state.id then
      actions[#actions + 1] = ui.zoom_action(rex)
    end
    if waiting_for_page() or unavailable_board() then return actions end
    if deletable_project() then
      actions[#actions + 1] = { label = "Delete project", key = "Delete", action = "delete", section = "Project" }
    end
    for _, action in ipairs(structure.actions(structure_target())) do actions[#actions + 1] = action end
    local target, limited = status_target(), limits_target()
    if limited then
      actions[#actions + 1] = { label = "Set " .. limited.kind .. " time limits", short = "Time limits",
        description = "Choose how long a task can wait before the board alerts its agents",
        section = title_case(limited.kind), run = function() edit_limits(limited) end }
    end
    actions[#actions + 1] = reply_action()
    local picture = images.image_target()
    if picture then
      actions[#actions + 1] = { label = "Attach image from clipboard", short = "Image", section = "Records",
        description = "Attach the picture on the clipboard to this " .. picture.kind,
        run = function() images.attach_images(picture, { { clipboard = true } }) end }
    end
    if can_block(target) then
      actions[#actions + 1] = { label = "Block task", short = "Block", key = "Ctrl+B", action = "block", section = "Status" }
    end
    if tree_active() then
      actions[#actions + 1] = { label = decision_pane.id and "Close decisions" or "Open pending decisions",
        short = "Decisions", key = "F9", checked = decision_pane.id ~= nil,
        action = "decisions", section = "Open in pane" }
    end
    if can_cancel(target) then
      actions[#actions + 1] = { label = "Cancel " .. target.kind, short = "Cancel", key = "Ctrl+X",
        action = "cancel", section = "Status" }
    end
    return actions
  end,
  selection_value = function()
    if waiting_for_page() or unavailable_board() or (project_tab() and not scope_id()) then return end
    local item = list:current()
    if state.tab == "details" then item = state.item end
    if not item then return end
    if list == activity then return source_label(item) end
    if state.tab == "decisions" then return item.decision_request or item.description end
    if state.tab == "history" then return event_item(item) .. " " .. event_change(item) end
    if state.tab == "scopes" then return item.path end
    if state.tab == "artifacts" then return item.location end
    if item.kind == "comment" then return item.description end
    return (item.kind or "task") .. " #" .. item.id .. " " .. (item.title or "")
  end,
  focus = list, keys = keys, option_strip = tabs,
  shortcuts = rex.args.collection and {
    title = "Agent Tasks", { "Enter", rex.args.collection == "decisions" and "Write decision" or "Open in pane" },
    { "Ctrl+R", "Refresh" }, ui.close_hint,
  } or shortcuts,
  search = function(self)
    if state.tab == "details" or (project_tab() and not scope_id()) then return end
    if not waiting_for_page() and not unavailable_board() then return list end
  end,
  on_refresh = function() load_page{ keep_content = true } end,
  on_tick = function(self, now)
    self:follow_handoff(now)
    local fetched = expire_notice(now)
    fetched = H.poll_lane_totals() or fetched
    if now < next_time_change then return fetched end
    local reader = state.tab == "details" and details
    if reader and reader:selection() then return fetched end
    next_time_change = math.huge
    if state.tab == "details" and state.item then describe(state.item, true) end
    return true
  end,
}
activity_pane:watch(app)
decision_pane:watch(app)
decision_editor:watch(app, function() load_page{ keep_content = true } end)

-- F5 hands over to the board for another place. One write launches it, then a
-- shared read asks for its first screen. This board closes only once that is
-- there, and nothing launches twice by itself. app.handoff is the change that
-- is under way. Another board in this pane drops it, and a late reply with it.
app.launch = app:mutation{
  closing = "Opening board…",
  run = function(exec, input)
    local result, err = exec(input.argv, { timeout = 15 })
    if result and result.timed_out then return nil, "No answer in time, the new board may still open" end
    if not result or not result.ok then
      return nil, (result and result.stderr or err or ""):match("[^\r\n]+") or "Cannot open the board"
    end
    local ok, data = pcall(rex.json.decode, result.stdout)
    local id = ok and type(data) == "table" and (data.block_id or data.block_ids and data.block_ids[1])
    if not id or id == rex.block_id then return nil, "Could not identify the new board" end
    return id
  end,
  on_success = function(id, input)
    -- Closed or moved on meanwhile: the new board stays, but takes nothing over.
    if app.closed or app.handoff ~= input.handoff then return end
    input.handoff.id, input.handoff.deadline = id, os.time() + 45
    app:observe("handoff", { key = { "rex", "board-loaded", id }, every = 0.5, hidden_every = 2,
      fetch = function(exec)
        local answer, err = exec({ "rex", "block", "call", "-s", id, "-b", id, "program_status" }, { timeout = 5 })
        if not answer or not answer.ok then
          local problem = (answer and answer.stderr or err or ""):match("[^\r\n]+") or "No answer"
          -- Any other failure says nothing about the board, so it is asked again.
          if problem:find("block target .+ not found") then return { gone = true } end
          return nil, problem
        end
        local ok, status = pcall(rex.json.decode, answer.stdout)
        if not ok or type(status) ~= "table" then return nil, "Unreadable answer" end
        for _, record in ipairs(status.records or {}) do
          if record.app == "rex-tasks" and record.id == "board-loaded" then return { ready = true } end
        end
        return {}
      end }, function(found)
        if not app.handoff or not found then return end
        if found.gone then app:end_handoff("The new board was closed") end
        if found.ready then
          app:unobserve("handoff")
          app.handoff.ready = true
          app:follow_handoff(os.time())
        end
      end)
  end,
  on_error = function(problem, input)
    if app.handoff == input.handoff then app:end_handoff(problem) else app:notify(problem, "warning") end
  end,
}
function app:busy() return self.handoff ~= nil end
function app:hand_over(argv)
  if self.launch.pending or self.handoff then return end
  self.handoff = { notice = self:notify("Opening board…", "progress") }
  self.launch:run{ argv = argv, handoff = self.handoff }
end
function app:end_handoff(problem)
  if self.notice == self.handoff.notice then self:notify(nil) end
  self.handoff = nil
  self:unobserve("handoff")
  self.edit_notice = problem and problem + G.sep + "Current board kept open" or nil
  self.needs_frame = true
end
-- Runs while this page is on top, so a comment being written is never closed.
function app:follow_handoff(now)
  local handoff = self.handoff
  if not handoff or not handoff.id or self.closed or #self.pages > 0 then return end
  if handoff.ready then
    -- Someone who went to another tab meanwhile is not brought back.
    local ok, problem = ui.pane_hidden(), nil
    if not ok then ok, problem = ui.focus_pane(rex, handoff.id) end
    if not ok then return self:end_handoff(problem or "Cannot focus the new board") end
    self.handoff, self.closed = nil, true
  elseif now >= handoff.deadline then
    local read = self:observed("handoff")
    if not handoff.last then
      -- Looks rest under a dialog and after failures, so take a last one.
      handoff.last = true
      ui.queries(self.host):invalidate({ "rex", "board-loaded", handoff.id })
    elseif not read.fetching then
      self:end_handoff(read.error and "Cannot check the new board: " .. read.error or "Board unavailable")
    end
  end
end
local function history_target()
  local event = list == history and list:current()
  if event and event.item and event.action ~= "deleted" then return event end
end
function app:before_frame()
  local item = state.item
  board_body[2], record_body[3] = list, list
  -- Show the Host column only when a loaded row was made on another machine.
  if list == history then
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
  self.body = (state.id or collection_title) and record_body or board_body
  -- On compact panes the task title leads and the lane name gives way.
  ready.columns[2].fit = ui.compact(self.size and self.size.width or 80) and 14 or 28
  heading.left = item and { { icon(item) .. "  ", color(item) }, { item.title ~= "" and item.title or "Comment", "title" } }
  local compact = ui.compact(self.size and self.size.width or 80)
  if state.tab == "details" and item and details.compact ~= compact and not details:selection() then
    describe(item, true, compact)
  end
  local location = item and (compact and "#" .. item.id or item.kind .. " #" .. item.id)
  heading.right = location and { { location, "muted" } } or nil
  if item and item.parent and not collection_title then
    local parent = parent_label(item)
    local prefix = (compact and ("#" .. item.parent) or parent) .. " " .. glyph("prompt") .. " "
    heading.left = { { prefix, "muted" }, { icon(item) .. "  ", color(item) },
      { item.title ~= "" and item.title or "Comment", "title" } }
  end
  if state.id and not item and not collection_title and rex.args.record_title then
    -- Whoever opened this pane knew the title before the board answers.
    heading.left = { { (icons[state.kind] or glyph("ready")) .. "  ", "muted" }, { first_line(rex.args.record_title), "title" } }
    heading.right = { { (compact and "" or (state.kind or "") .. " ") .. "#" .. state.id, "muted" } }
  end
  if collection_title then
    heading.left = { { collection_title, "title" }, { item and " " .. G.sep:pad() .. item.title or "", "muted" } }
  elseif item and item.kind == "comment" then
    heading.left, heading.right = { { (parent_label(item) or "") .. " " .. glyph("prompt") .. " ", "info" }, { "Comment #" .. item.id, "title" } }, nil
  end
  local switches = {}
  if not state.id and not collection_title and (pane_remote or moved) then
    local label = moved and moved.kind == "ssh" and (ui.host.label(moved) or "remote") or "local board"
    switches[1] = { "F5", "Open " .. label, action = "local_board" }
  end
  if project_tab() and not scope_id() and not waiting_for_page() then
    self.body, self.focus, self.counter, self.message = no_project, tabs, nil, nil
    self.hints = { ui.views_hint, ui.close_hint }
    return
  end
  if can_choose() then switches[#switches + 1] = { "F3", "Boards", action = "boards" } end
  list.loading = nil
  if waiting_for_page() or unavailable_board() then
    local content = unavailable
    if waiting_for_page() then
      -- Keep cached rows and table headings, without showing another project's data.
      local reusable = not project_tab() and (tree_active() or collections[state.tab])
      content = reusable and (list.columns or list.received) and list or loader
      -- A new tab says so at once, not only when its read has begun.
      list.loading = true
    end
    board_loading[2], record_loading[3] = content, content
    self.body = (state.id or collection_title) and record_loading or board_loading
    self.focus, self.counter, self.message = tabs, nil, store.board_problem()
    self.hints = collection_title and { ui.refresh_hint, ui.close_hint } or { ui.views_hint, ui.refresh_hint, ui.close_hint }
    for _, hint in ipairs(switches) do self.hints[#self.hints + 1] = hint end
    return
  end
  local reading = state.tab == "details"
  list.hidden, details.hidden = reading, not reading
  self.focus = reading and details or list
  self.counter = not reading and (list:counter() .. (state.next_cursor and "+" or "")) or nil
  self.message = store.board_problem() or read_only_message()
  self.hints = collection_title and { ui.refresh_hint } or { ui.views_hint, ui.refresh_hint }
  if reading and details.item_list then
    local selected = details:current_item()
    self.hints[#self.hints + 1] = ui.move_hint
    if selected then
      self.hints[#self.hints + 1] = { tostring(G.key_enter), selected.entry.action, "success", action = "open" }
    end
  elseif not reading and list:current() then
    self.hints[#self.hints + 1] = ui.move_hint
    local label = (list == history or list == activity) and "View event" or list == ready and "View task" or "Open"
    if state.tab ~= "decisions" and (list ~= records or list:current().kind ~= "project") then
      self.hints[#self.hints + 1] = { tostring(G.key_enter), label, "success" }
    end
    if history_target() then
      self.hints[#self.hints + 1] = { "Ctrl+Enter", "Open record", action = "root", priority = 3 }
    end
  end
  for _, hint in ipairs(switches) do self.hints[#self.hints + 1] = hint end
  local reply = reply_action()
  if reply then
    self.hints[#self.hints + 1] = { reply.key, reply.short, reply.short == "Decide" and "success" or "info",
      action = reply.action, priority = -1 }
  end
  local status_item = status_target()
  if can_block(status_item) then
    self.hints[#self.hints + 1] = { "Ctrl+B", "Block", "warning", action = "block", priority = 0 }
  end
  if can_cancel(status_item) then
    self.hints[#self.hints + 1] = { "Ctrl+X", "Cancel " .. status_item.kind, "danger", short = "Cancel", action = "cancel" }
  end
  if tree_active() then
    self.hints[#self.hints + 1] = { G.arrow_left + G.arrow_right, "Fold", "accent", reminder = true }
    local count = state.decision_count or 0
    self.hints[#self.hints + 1] = { "F9", decision_pane.id and "Close decisions" or "Open pending decisions",
      short = count > 0 and ("Decisions " .. count) or "Decisions", checked = decision_pane.id ~= nil,
      action = "decisions", priority = count > 0 and 0 or 2 }
  end
  if list == activity or (tree_active() and (activity_pane.id or feed:current())) then
    local open = list == activity or activity_pane.id ~= nil
    self.hints[#self.hints + 1] = { "F8", open and "Close activity" or "Open activity",
      short = "Activity", action = "activity", checked = open }
  end
  self.hints[#self.hints + 1] = ui.close_hint
  local empty = state.tab == "work" and (children[state.kind] or "projects") or state.tab
  if state.tab == "decisions" then
    records.empty = "No decisions waiting"
  elseif lists_work() and not finished.checked then
    records.empty = tree_active() and { title = "No unfinished work", key = "F7", hint = "Show finished" }
      or "No unfinished " .. empty
  elseif tree_active() then
    -- Name the board that was searched and what makes one appear.
    local place = pane_remote and rex.args.repository
    local where = place and (place.host .. ":" .. (place.path or "")) or nil
    records.empty = {
      title = where and "No Rex Tasks board in " .. where or "No projects on this board yet",
      short = where and "No board on " .. place.host or "No projects yet",
      actions = place and { { G.key_ctrl + "R", "Refresh" }, { "F5", "Open local board" }, { nil, "Agents start one with op=create kind=project" } }
        or { { "F3", "Other boards" }, { G.key_ctrl + "R", "Refresh" }, { nil, "Agents start one with op=create kind=project" } },
    }
  else
    if list == project_rows then project_rows.empty = "No " .. empty else records.empty = "No " .. empty end
  end
end

function app:on_layout(width, height)
  local project = not waiting_for_page() and not unavailable_board() and feed:current()
  feed:layout(project, width, height)
end

-- Request more rows when the edge of the variable-height tree has come into
-- view. This runs after the paint, since a frame starts no reads.
function app:on_paint()
  if self.source or #self.pages > 0 or not state.next_cursor or state.tab == "details" then return end
  local near_end = list.top + (list.visible or 1) >= #list.rows - 1
  if near_end and load_more() then self.needs_frame = true end
end

-- Carry any part of a navigation step past the loaded edge through the read.
-- Mouse events reach this hook only over their own widget.
local function continue_at_edge(widget)
  local handle = widget.handle
  function widget:handle(key, ...)
    local step
    if key == "page_down" then step = math.max(1, self.visible or 1)
    elseif key == "wheel_down" then step = 3
    elseif key == "down" then step = 1 end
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
continue_at_edge(project_rows)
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
  local arrow = H.fold_arrow_column(item)
  if x >= arrow and x <= arrow + 1 then
    return move_in_tree((state.fold_request or state.folded)[item.id] and "right" or "left")
  end
end

-- Block, cancel and delete. One at a time, since each needs the version that
-- the one before it left.
app.board_write = app:mutation{
  scope = "tasks",
  -- The reason names the item, since another page or board may be on screen
  -- by then. It is a notice, because the next read replaces the board's own problem.
  run = function(exec, request)
    -- Pictures are read and sent here, one op each, and the answer says what went where.
    if request.images then
      return images.attach(exec, request, function(payload)
        local answer, why = decode(exec(write_command(payload)))
        if type(answer) == "table" and answer.error then return nil, ui.readable_error(answer.error) end
        return answer, why
      end)
    end
    local data, problem = decode(exec(write_command(request)))
    if type(data) == "table" and data.error then data, problem = nil, data.error end
    if data then return data end
    local name, id = structure.name(request)
    return nil, ("%s #%d: %s"):format(name, id, problem or "No answer")
  end,
  on_success = function(data, request)
    if request.images then
      local text, kind = images.notice(data)
      local last = data.attached[#data.attached]
      if last then
        local after
        if state.tab == "artifacts" then
          after = function() if last.id then list:select_id(last.id) end end
        end
        load_page{ keep_content = true, fold = state.fold_request, after = after }
      end
      app:notify(text, kind)
      return
    end
    if request.op == "delete" or structure.ops[request.op] then forget_deleted_project() end
    local after
    if request.op == "merge_projects" or request.op == "merge_lanes" then
      -- The source is gone: the row that took its tasks is the sensible selection.
      after = function() if tree_active() then records:select_id(request.id) end end
    end
    -- Keep a fold that was made while the write ran.
    load_page{ keep_content = request.op ~= "delete", fold = state.fold_request, after = after }
    local text = structure.notice(data, request)
    if text then app:notify(text, "success") end
  end,
}
-- A pasted or dropped picture file goes to the selected record. Any other paste stays
-- text, and so does every paste in an editor, which is a page of its own.
images.handle = app.handle
function app:handle(key, y, x)
  if key == "insert" and #self.pages == 0 and not self.source then
    local files = images.parse_paths(y)
    if files then
      local target = images.image_target()
      if target then
        local sources = {}
        for i, file in ipairs(files) do sources[i] = { path = file.path, name = file.name } end
        images.attach_images(target, sources)
      else
        self.edit_notice = read_only_message() or "Select a project, lane or task to attach the image to"
      end
      return true
    end
  end
  return images.handle(self, key, y, x)
end
function app:on_key(key)
  if collection_title and (key == "tab" or key == "backtab" or key == "delete") then return true end
  if key == "decisions" then
    if state.tab == "decisions" then self.closed = true
    elseif tree_active() then
      local _, err = decision_pane:switch(self)
      if err then self.edit_notice = err end
    end
    return true
  end
  if key == "activity" then
    if list == activity then self.closed = true
    elseif tree_active() then
      local _, err = activity_pane:switch(self)
      if err then self.edit_notice = err end
    end
    return true
  end
  if key == "boards" then
    if can_choose() then choose_board() end
    return true
  end
  if key ~= "local_board" and (waiting_for_page() or unavailable_board()) then
    if key == "tab" or key == "backtab" then return tabs:handle(key) end
    return key ~= "accelerator" and key ~= "click" and key ~= "refresh" and key ~= "quit" and key ~= "close" and key ~= "idle"
  end
  if key == "refresh" and not self.refresh then return load_page() end
  if key == "local_board" and not state.id and not collection_title and (pane_remote or moved) then
    -- Hand over to the board for where the pane is now (or this machine's
    -- board from an ssh pane), then close.
    local argv = { "rex", "do", "-b", rex.args.source_block or rex.block_id, "open_tasks", "--json", "handoff=true" }
    if not (moved and moved.kind == "ssh") then argv[#argv + 1] = "local_board=true" end
    self:hand_over(argv)
    return true
  end
  if tree_active() and (key == "left" or key == "right") then
    return move_in_tree(key)
  end
  if key == "tab" or key == "backtab" then return tabs:handle(key) end
  if key == "reply" then
    local target = reply_target()
    if target then
      if needs_decision(target) then decide(target) else comment(target) end
    end
    return true
  end
  if key == "root" and list == history then
    local event = history_target()
    if event then records:on_open({ kind = event.kind, id = event.item }) end
    return true
  end
  if key == "block" or key == "cancel" or key == "cut" or key == "sort_reverse" then
    local item = status_target()
    if key == "sort_reverse" then
      if not item then return false end
      key = "block"
    end
    if key == "block" then
      if not can_block(item) then return true end
    elseif not can_cancel(item) then
      return true
    end
    if app.board_write.pending then self.edit_notice = "Wait for the last change to be saved" return true end
    local function write(request)
      request.id, request.version = item.id, item.version
      app.board_write:run(request)
    end
    if key == "block" then
      write{ op = "block" }
    else
      self:confirm({ "Mark " .. item.kind .. " #" .. item.id .. " “" .. item.title .. "” as cancelled?",
        "Board" + G.sep + (board or "local"),
        item.kind == "lane" and "Every unfinished task in this lane is cancelled." or "The task is marked cancelled." },
        function() write{ op = "cancel" } end, { danger = true, verb = "Mark cancelled" })
    end
    return true
  end
  if key == "delete" then
    local project = deletable_project()
    if project and app.board_write.pending then self.edit_notice = "Wait for the last change to be saved"
    elseif project then
      self:confirm({ "Permanently delete project #" .. project.id .. " “" .. project.title .. "”?",
        "Board" + G.sep + (board or "local"),
        "This removes all its lanes, tasks, comments, history and reminders." }, function()
        app.board_write:run{ op = "delete", id = project.id, version = project.version }
      end, { danger = true, verb = "Delete" })
    end
    return true
  end
  return false
end

-- Pass only data to the next viewer. Its widgets and callbacks come from the
-- new code. Keep the loaded prefix so selection survives past the first page.
function app:can_reload()
  local read = app:observed("page")
  return not app.handoff and not app.launch.pending and not (read and read.fetching)
    and not app.board_write.pending and not state.advance and not state.fold_request
end
function app:reload_state()
  return {
    tab = state.tab, folded = state.folded, selected_project = state.selected_project,
    project = state.project, project_title = state.project_title,
    item = state.item, projects = state.projects, revision = state.revision, decision_count = state.decision_count,
    next_cursor = state.next_cursor, watch_revision = state.watch_revision, route = route,
    items = list.items, progress = list ~= records and { items = records.items, position = records:save_position() },
    details_top = details.top,
    finished = finished.checked, activity = activity_pane.id, decisions = decision_pane.id, editor = decision_editor.id,
  }
end
local function resume(saved)
  locating, finished.checked = false, saved.finished
  if saved.activity then activity_pane:own(saved.activity) end
  if saved.decisions then decision_pane:own(saved.decisions) end
  if saved.editor then decision_editor:own(saved.editor) end
  state.tab, state.folded, state.selected_project = saved.tab, saved.folded, saved.selected_project
  if state.tab == "dependencies" or state.tab == "conflicts" then state.tab = "details" end
  -- Opening another board clears the original launcher's project scope.
  state.project, state.project_title = saved.project, saved.project_title
  configure_tabs()
  state.item, state.projects = saved.item, saved.projects
  state.revision, state.decision_count = saved.revision, saved.decision_count
  route = saved.route or {}
  if state.tab == saved.tab then
    state.next_cursor, state.watch_revision = saved.next_cursor, saved.watch_revision
  end
  if saved.progress then
    records:quietly(records.set_items, saved.progress.items)
    records:restore_position(saved.progress.position)
  end
  if state.tab == saved.tab then list:quietly(list.set_items, saved.items) end
  if state.tab == "details" and state.item then
    describe(state.item)
    details.top = saved.details_top
  end
end
state = { id = rex.args.record_id, kind = rex.args.record_kind, project = rex.args.project,
  project_title = rex.args.project_title,
  tab = initial_tab or (rex.args.record_id and "details" or "tree"), folded = {} }
if ui.reload_state then resume(ui.reload_state) else configure_tabs() end
load_page{ keep_content = ui.reload_state ~= nil }
if not ui.reload_state and rex.args.pick and can_choose() then
  if rex.args.pick == "folder" then choose_folder() else choose_board() end
end
-- Follow the opener pane: when it enters or leaves ssh, say so and offer its
-- board on F5. The open board stays until the user switches.
if not state.id and not collection_title and board == "local" and ui.host and ui.host.follow and rex.args.source_block then
  local function place(self, where)
    -- An unknown place is no move, and never means this machine.
    if not ui.host.known(where) then return end
    local here = pane_remote and rex.args.repository.id or rex.args.ssh and rex.args.ssh.id or "local"
    local before = moved
    moved = where.id ~= here and where or nil
    if moved then
      self.edit_notice = (moved.kind == "local" and "The pane is back on this machine"
        or "The pane is now on " .. (ui.host.label(moved) or moved.label)) + G.sep + "F5 Open its board"
    elseif before then
      self.edit_notice = nil
    end
  end
  -- A first place from the cache is no change, so on_change does not hear of it.
  place(app, ui.host.follow(app, { rex = rex, block = rex.args.source_block, interval = 2, peek = true,
    on_change = place }))
end
-- F5 opens the destination without focus. Its predecessor waits for a successful first paint.
local loaded
if rex.args.status_id and not state.id then
  function app:on_exit()
    if loaded then io.write("\27]7501;state=clear:id=board-loaded\7") io.flush() end
  end
  local page_in = app.on_paint
  function app:on_paint()
    page_in(self)
    local ready = state.revision ~= nil
    if (loaded or false) ~= ready then
      loaded = ready
      io.write("\27]7501;id=board-loaded:state=" .. (ready and "idle" or "clear") .. ":app=rex-tasks\7")
      io.flush()
    end
  end
end
local root_status = rex.args.board and rex.args.board ~= "local" and "tasks-view-" .. rex.args.board or "tasks-view"
app:run{ id = state.id and child_status("tasks-record") or rex.args.status_id
  or collection_title and child_status("tasks-questions") or root_status, app = "rex-tasks" }
