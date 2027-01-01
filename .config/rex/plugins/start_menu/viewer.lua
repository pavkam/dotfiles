-- The start menu in a Rex pane. shell/start-menu.zsh runs it in new shells:
--   rex do viewer.lua ui_path=… plugin_dir=… result=FILE [auto=true]
-- The choice goes to FILE as lines (folder, command, "close"). Leaving for a plain shell
-- writes no FILE. The rexbackend start_menu module reads and remembers.
local ui = ui or dofile(rex.args.ui_path or os.getenv("HOME") .. "/.config/rex/lib/ui.lua")
local args = rex.args
local result_path = args.result or error("Run start-menu from a shell in a Rex pane", 0)
local backend = require("dot.backend")
local here = ui.plugin_dir()
local items = assert(loadfile(here .. "items.lua"))()
local cat = assert(loadfile(here .. "cat.lua"))(ui)

local function read(result, err)
  if result and result.ok then return rex.json.decode(result.stdout) end
  return nil, ((result and result.stderr ~= "" and result.stderr or err or "The scan gave no answer"):gsub("%s+$", ""))
end

-- The menu paints at once. The last scan fills it a moment later and a fresh one follows. A reloaded
-- viewer starts with what the old one showed.
local empty = { agents = {}, repos = {}, sessions = {}, pinned = {}, groups = {}, folder_agents = {}, title = "", home = "",
  problem = "", icons = false, limits = { repos = { 0, 0 }, sessions = { 0, 0 } } }
local data = ui.reload_state and ui.reload_state.data or empty
local icons = data.icons
ui.set_icons(icons)

local app, list, tabs
local card_height = 7

-- Agents: the tabs above the list choose what opens the selected folder. Each repository keeps its
-- own. A folder that was never opened starts with the agent used last. An agent picked here counts
-- for whichever row opens next.
local last_agent, folder_agents, agent_chosen = data.agent, data.folder_agents, false
if ui.reload_state and ui.reload_state.agent then
  last_agent, folder_agents, agent_chosen = ui.reload_state.agent, {}, true
end
local function agent_for(row)
  local folder = row and items.folder(row)
  return folder and folder_agents[folder] or last_agent
end
local G = ui.glyphs -- every symbol comes from the toolkit's table, never as a character in a string
local agent_styles = { shell = "success", claude = "yellow", codex = "accent", opencode = "green", cursor = "magenta" }
-- The icon of a harness is the toolkit's, as in every other view: by the program that runs, not by the
-- name the settings give it.
local function agent_glyph(name)
  local program = name
  for _, agent in ipairs(data.agents) do
    if agent.name == name then program = agent.program or name end
  end
  return ui.Glyph(ui.program_kind(program) or "agent")
end
local function agent_style(name) return agent_styles[name] or "info" end
-- What starts here is the harness itself.
local function agent_span(name) return { agent_glyph(name) + name, agent_style(name) } end

local function agent_tabs()
  local result, used = {}, {}
  for i, agent in ipairs(data.agents) do
    -- Alt plus the first letter no other agent took.
    local label = agent.name:gsub("&", "&&")
    for at = 1, #agent.name do
      local letter = agent.name:sub(at, at)
      if letter:find("%w") and not used[letter:lower()] and not agent.name:find("&", 1, true) then
        used[letter:lower()] = true
        label = agent.name:sub(1, at - 1) .. "&" .. agent.name:sub(at)
        break
      end
    end
    result[i] = { label = label, icon = agent_glyph(agent.name) }
  end
  return result
end
local function agent_index(name)
  for i, agent in ipairs(data.agents) do
    if agent.name == name then return i end
  end
  return 1
end

-- Row details, right aligned: branch, changes and age. Phone panes keep changes and age.
local function age(time, width)
  if not time or time == 0 then return { "", "muted", width = width } end
  local text = ui.timestamp(time, { days = true })
  local old = os.time() - time
  return { text, old < 3600 and "success" or old < 86400 and "accent" or "muted",
    width = width and math.max(width, ui.width(text)), align = "right" }
end

-- Groups sit side by side in wide panes: the folders and sessions, or with a group of your own, three.
local function columns()
  local n = #list.sections
  return n >= 2 and n <= 3 and app and app.width >= items.columns_from(n) and n or 1
end

local function column_width()
  local width, n = app and app.width or 80, columns()
  if n > 1 then return math.floor((width - 2 * (n - 1)) / n) end
  return width
end

-- A name from the toolkit's icons, or a glyph to show as it is. Plain icon sets take the toolkit's own.
local function glyph_of(name, default)
  if type(name) ~= "string" or name == "" then return default end
  if ui.icons[name] then return tostring(G[name]) end
  return icons and ui.fit_head(name, 2) or default
end

-- What kind of project a repository is draws its icon: proj_python, proj_rust … and proj_git for the rest.
local function project_glyph(kind)
  local name = "proj_" .. tostring(kind)
  return G[ui.icons[name] and name or "proj_git"]
end

local function sync(repo)
  return (repo.ahead > 0 and " " .. G.ahead .. repo.ahead or "") .. (repo.behind > 0 and " " .. G.behind .. repo.behind or "")
end

local function repo_detail(repo, more)
  local width, spans = column_width(), {}
  local wide = width >= 60
  if more and wide then spans[1] = { "+" .. more .. " more  ", "muted" } end
  if wide and repo.branch ~= "" then
    spans[#spans + 1] = { ui.fit_head(repo.branch, width >= 84 and 28 or 16), "muted" }
    spans[#spans + 1] = { sync(repo), "accent" }
  end
  if repo.dirty > 0 then spans[#spans + 1] = { "  " .. (G.dirty + repo.dirty), "warning" } end
  -- An agent session newer than the last change in git shows whose it was.
  local session = repo.session
  local by_agent = session and session.time > repo.time
  spans[#spans + 1] = { "  " .. (by_agent and wide and agent_glyph(session.agent):pad() or "  "),
    by_agent and agent_style(session.agent) or "muted" }
  spans[#spans + 1] = age(by_agent and session.time or repo.time, 8)
  return spans
end

local function count(n, one, many) return n .. " " .. (n == 1 and one or many) end

local function tilde(path)
  if path == data.home then return "~" end
  if path:sub(1, #data.home + 1) == data.home .. "/" then return "~" .. path:sub(#data.home + 1) end
  return path
end

-- Names in a group share a width when they have descriptions, so the descriptions line up.
local function name_width(group)
  if group.name_width == nil then
    group.name_width = 0
    for _, item in ipairs(group.items) do
      if item.description ~= "" then
        for _, each in ipairs(group.items) do group.name_width = math.max(group.name_width, ui.width(each.name)) end
        group.name_width = math.min(group.name_width, 22)
        break
      end
    end
  end
  return group.name_width
end

local function format(row)
  local line = { label = row.name, badge = { row.key or " ", "key" } }
  if row.kind == "repo" then
    line.icon, line.icon_style = tostring(project_glyph(row.repo.kind)), ui.style{ fg = row.repo.color }
    line.detail = repo_detail(row.repo)
  elseif row.kind == "worktree" then
    line.label = (row.last ~= nil and (row.last and G.tree_last or G.tree_mid) + "" or row.parent.name .. " " .. (G.prompt + "")) .. row.name
    line.icon, line.icon_style = tostring(G.worktree), "muted"
    line.detail = repo_detail(row.repo, row.more)
  elseif row.kind == "session" then
    local session = row.session
    line.icon, line.icon_style = agent_glyph(session.agent):lead(), agent_style(session.agent)
    line.detail = {}
    if session.live then line.detail[1] = { column_width() >= 60 and G.running + "running" or tostring(G.running), "success" } end
    if column_width() >= 60 then
      line.detail[#line.detail + 1] = { "  " .. ui.fit_head(session.cwd:match("([^/]*)$"), 20), "muted" }
    end
    line.detail[#line.detail + 1] = { "  " }
    line.detail[#line.detail + 1] = age(session.time, 8)
  else
    local command = row.command
    line.icon = glyph_of(command.icon,
      tostring(G[command.run ~= "" and "run" or command.cwd == data.home and "home" or "folder"]))
    if command.color then line.icon_style = ui.style{ fg = command.color } end
    if command.description ~= "" then
      local pad = row.section and name_width(row.section) - ui.width(row.name) or 0
      line.after = { { "", width = math.max(0, pad) }, { "  " .. command.description, "muted" } }
    end
    line.detail = {}
    if command.tag ~= "" then
      line.detail[1] = { command.tag, command.color and ui.style{ fg = command.color } or "accent" }
    end
    if column_width() >= 60 then
      line.detail[#line.detail + 1] = { (#line.detail > 0 and "  " or "")
        .. (command.run ~= "" and command.run ~= command.name and command.run or tilde(command.cwd)), "muted" }
    end
  end
  return line
end

local plan = items.plan(data, 0) -- how many rows to list, set to the pane's room in on_layout

-- The groups of the list: the menu's own above and below the built-in ones.
local function list_groups()
  local result = {}
  for _, group in ipairs(items.groups(data, true)) do
    if group.id == "folders" then
      result[#result + 1] = { id = "folders", title = "Open", icon = ui.glyph("folder"), optional = true }
    elseif group.id == "sessions" then
      result[#result + 1] = { id = "sessions", title = "Pick up where you left off", icon = ui.glyph("history"), optional = true }
    else
      result[#result + 1] = { id = group.id, title = group.title, icon = glyph_of(group.icon, ui.glyph("pin")), optional = true }
    end
  end
  return result
end
local function set_groups()
  list.groups = list_groups()
  for _, group in ipairs(list.groups) do list.group_tops[group.id] = list.group_tops[group.id] or 1 end
end

list = ui.grouped_list{
  icons = icons, open_on_click = true, loading = not data.scanned,
  group_columns = items.columns_from(2),
  groups = list_groups(),
  group_of = function(row) return row.group end,
  id_of = function(row) return row.id end,
  -- items.search has matched and ranked the rows already.
  search_text = function() return list.query end,
  empty = function(_, query)
    return { title = "Nothing matches “" .. ui.fit_head(query, 24) .. "”", short = "No matches" }
  end,
  highlight_changes = function(row)
    local repo, session = row.repo, row.session
    if repo then return table.concat({ repo.branch, repo.dirty, repo.ahead, repo.behind, repo.time }, "\31") end
    return session and session.title .. "\31" .. tostring(session.live)
      or row.command and row.name .. "\31" .. row.command.description or row.name
  end,
  format = format,
}
local function rows(query)
  if query:find("%S") then return items.search(data, query) end
  return items.recent(data, plan)
end
function list:filter(query)
  self.query, self.follow = ui.text(query), true
  self:quietly(self.set_items, rows(self.query))
  self:select(1)
end
if data ~= empty then list:set_items(rows("")) end -- until then it says "Loading…"

-- The selected row in full, below the list when the pane has room.
local function commits(repo, lines, count)
  for i = 1, math.min(count, #repo.commits) do
    local commit = repo.commits[i]
    lines[#lines + 1] = { left = { { ui.icon("commit"), "muted" }, { commit[2] } }, right = { age(commit[1]) } }
  end
end

local function detail_lines(row, width)
  local lines = {}
  local function text(value, style, count)
    for i, line in ipairs(ui.wrap_words(value, width)) do
      if i > count then break end
      lines[#lines + 1] = { left = { { line, style } } }
    end
  end
  if row.repo then
    local repo = row.repo
    lines[1] = { left = { { ui.icon("branch"), "accent" }, { repo.branch }, { sync(repo) .. "  ", "accent" },
      repo.dirty > 0 and { repo.dirty .. " changed", "warning" } or { "clean", "success" } } }
    commits(repo, lines, #repo.files > 0 and 3 or 4)
    if #repo.files > 0 then
      local files = {}
      for i = 1, math.min(3, #repo.files) do
        files[#files + 1] = { repo.files[i][1] .. " ", repo.files[i][1]:find("D") and "danger" or "warning" }
        files[#files + 1] = { repo.files[i][2] .. "  ", "muted" }
      end
      if repo.dirty > 3 then files[#files + 1] = { "+" .. (repo.dirty - 3) .. " more", "muted" } end
      lines[#lines + 1] = { left = files }
    end
  elseif row.session then
    local session = row.session
    lines[1] = { left = { { ui.icon("folder"), "accent" }, { tilde(session.cwd) },
      { session.branch ~= "" and "  " .. ui.icon("branch") .. session.branch or "", "muted" } },
      right = { age(session.time) } }
    if session.prompt ~= "" then text(G.prompt + session.prompt, "muted", 4) end
  else
    local command, info = row.command, row.command.info
    if command.description ~= "" then text(command.description, "text", 2) end
    if command.run ~= "" then lines[#lines + 1] = { left = { { "$ ", "accent" }, { command.run } } } end
    if command.cwd ~= "" then
      lines[#lines + 1] = { left = { { ui.icon("folder"), "accent" }, { tilde(command.cwd) },
        { info and "  " .. (count(info.dirs, "folder", "folders") + G.sep + count(info.files, "file", "files")) or "", "muted" } } }
    end
    for _, entry in ipairs(info and info.recent or {}) do
      if #lines >= card_height - 2 then break end
      lines[#lines + 1] = { left = { { ui.icon(entry[3] and "folder" or "file"), "muted" }, { entry[2], "muted" } },
        right = { age(entry[1]) } }
    end
  end
  return lines
end

local card = ui.card{
  height = card_height,
  title = function()
    local row = list:current()
    return row and { { row.repo and tilde(row.repo.path) or row.name, "title" } } or ""
  end,
  right = function()
    local row = list:current()
    if not row then return end
    local agent = row.session and row.session.agent or agent_for(row)
    if row.command and row.command.run ~= "" then return end
    return { { row.session and "Resumes with " or "Opens with ", "muted" }, agent_span(agent) }
  end,
  body = ui.component({}, { build = function(_, width)
    local row, lines = list:current(), ui.column{}
    for i, line in ipairs(row and detail_lines(row, width) or {}) do
      local right = line.right and ui.measure(line.right) + 2 or 0
      lines[i] = ui.cells{ { spans = line.left, width = math.max(0, width - right) },
        { spans = line.right, align = "right" } }
    end
    return lines
  end }),
}

local details = ui.checkbox{ label = "Show details", footer_short = "Details", shortcut = "Ctrl+D",
  action = "toggle_details", checked = true }
ui.preferences("start_menu"):bind(details)

tabs = ui.tabs{ items = agent_tabs(), index = agent_index(last_agent), icons = icons, options = { details },
  on_change = function(_, _, index)
    last_agent, folder_agents, agent_chosen = data.agents[index].name, {}, true
  end }

-- The header: the cat, and which machine this is.
local function cat_art(step)
  local art = ui.column{ width = cat.width }
  for i, row in ipairs(cat.rows(step)) do art[i] = ui.label{ spans = row } end
  return art
end
local banner = ui.component({ height = cat.height + 1, search_header = true, transitions = false }, {
  build = function()
    local art = cat.rows((cat.step(os.clock())))
    local found = "" -- until the last scan is here
    if data ~= empty then
      found = " " .. count(#data.repos, "repository", "repositories")
      if data.limits.sessions[2] > 0 then
        found = found .. " and " .. count(#data.sessions, "recent session", "recent sessions")
      end
    end
    local beside = {
      {}, { { data.title, "title" }, { "  " .. (ui.host.machine_name() or ""), "muted" } },
      { { "Type to search" .. found, "muted" } },
      {},
    }
    local header = ui.column{}
    for i = 1, cat.height do
      header[i] = ui.cells{ { width = 1 }, { spans = art[i], width = cat.width }, { width = 2 }, { spans = beside[i] } }
    end
    header[cat.height + 1] = ui.spacer{ height = 1 } -- air above the tabs
    return header
  end,
})
function banner:overlay(lines, now)
  local step, due = cat.step(now)
  ui.place(lines, cat_art(step), 2, 1, cat.width, cat.height)
  return due or false
end

local body, roomy_body = ui.column{ tabs, list, card }, ui.column{ banner, tabs, list, card }

local picked, pick = false, nil
-- A failed write leaves no part of an answer for the shell to act on.
local function answer_shell(text)
  local file = io.open(result_path, "w")
  if not file then return false end
  local written = file:write(text)
  if file:close() and written then return true end
  os.remove(result_path)
  return false
end

function list:on_open(row)
  pick:run{ name = row.name, agent = agent_for(row), choice = items.choice(row) }
end

app = ui.app{
  icons = icons, body = body, focus = list, search = list, option_strip = tabs,
  keys = { ["\3"] = "close", ["[99;5u"] = "close" },
  counter = function() return list:counter() end,
  message = function(self)
    local scan = self:observed("scan")
    if scan and scan.error then return ("Can't scan repositories: " .. scan.error) + G.sep + (G.key_ctrl + "R to retry") end
    return data.problem ~= "" and list.query == "" and data.problem or nil
  end,
  hints = function()
    local row = list:current()
    local hints = { { "Tab", "Choose agent", short = "Agent", action = "tab", priority = 1 }, ui.move_hint }
    if row then
      hints[#hints + 1] = { tostring(G.key_enter), row.session and "Resume session" or "Open", "success",
        short = row.session and "Resume" or "Open", action = "open", priority = 0 }
    end
    hints[#hints + 1] = { "Esc", "Stay in the shell", "key", short = "Shell", action = "quit" }
    return hints
  end,
  shortcuts = {
    title = "Start menu",
    { section = "Open" },
    { "Enter", "Open the folder with the chosen agent, run the command or resume the session", short = "Open" },
    { "1-9", "Open a numbered row, until you type a filter", short = "Open by number" },
    { "Tab", "Choose the agent for what you open next. The repository keeps it. Shift+Tab goes back. Sessions resume with their own agent",
      short = "Choose agent" },
    { G.arrow_left .. " " .. G.arrow_right, "Move between folders and sessions when they sit side by side", short = "Switch column" },
    { "Esc", "Clear the filter, then stay in the shell", short = "Stay in the shell", alias = "Ctrl+C" },
    { section = "View" },
    { "Ctrl+D", "Show or hide the selected row's details in panes with room", short = "Show details" },
    { "Ctrl+R", "Scan repositories and sessions again", short = "Refresh" },
  },
  on_tick = function(_, now) return now % 60 == 0 end, -- ages
  before_frame = function(self, width, height)
    tabs.index = agent_index(agent_for(list:current()))
    self.focus = list -- a click on an agent keeps the arrow keys on the list
    self.body = cat.enabled() and width >= 60 and height >= 30 and roomy_body or body
    details.hidden = width < 40 or height < (width < 60 and 34 or 26)
    card.hidden = details.hidden or not details.checked or not list:current()
    list.group_columns = items.columns_from(#list.sections)
  end,
  on_layout = function(self, width, height)
    if data == empty or list.query ~= "" then return end
    local room = height - tabs.height - (card.hidden and 0 or card.height) - (self.body == roomy_body and banner.height or 0)
    local fit = items.plan(data, room, width)
    if fit.repos ~= plan.repos or fit.sessions ~= plan.sessions or fit.trees ~= plan.trees then
      plan = fit
      list:quietly(list.set_items, rows(""))
      self.needs_frame = true -- the counter was drawn from the old rows
    end
  end,
}

-- With groups side by side, left and right move to the next one at the same height.
local function cross(step)
  local sections = list.sections
  if columns() == 1 then return false end
  local from = 1
  for i, section in ipairs(sections) do
    if list.index > section.start then from = i end
  end
  local to = sections[(from - 1 + step) % #sections + 1]
  if to.count == 0 then return true end
  local offset = list.index - sections[from].start - list.group_tops[sections[from].group.id]
  local target = list.group_tops[to.group.id] + offset
  list:select(to.start + math.max(1, math.min(to.count, target)))
  return true
end

function app:on_key(key)
  if key == "tab" or key == "backtab" then return tabs:handle(key) end
  if key == "left" or key == "right" then return cross(key == "right" and 1 or -1) end
  return false
end

-- Keys pressed before the menu has rows wait for them, so a quick 1 or Enter opens what it always did.
local held = {}
local function hold(key, y, x)
  if data ~= empty or not key or key == "idle" or key == "close" then return false end
  if key == "quit" and #held == 0 then return false end
  if type(x) ~= "number" then held[#held + 1] = { key, y } end -- no mouse: there was nothing to hit
  return true
end

-- Leaving for the shell still remembers a newly chosen agent. Asked for while
-- the menu is open, so closing waits for the write and a failure is seen. One
-- try for each choice: leaving again after a failure just leaves.
local remembered
local function remember()
  if not app.closed or picked or not agent_chosen or pick.pending or remembered == last_agent then return end
  remembered = last_agent
  pick:run{ agent = last_agent }
end

local handle = app.handle
local function handle_key(self, key, y, x)
  if key == "text" and y:find("^[1-9]$") and list.query == "" and not self.filter_prompt and #self.pages == 0 then
    for index, row in ipairs(list.rows) do
      if row.item.key == y then
        list:select(index)
        list:on_open(row.item)
        return true
      end
    end
  end
  return handle(self, key, y, x)
end

function app:handle(key, y, x)
  if key and key ~= "idle" then
    cat.wake(os.clock())
    if pick.pending then return false end -- the first choice counts
  end
  if hold(key, y, x) then return false end
  local handled = handle_key(self, key, y, x)
  remember()
  return handled
end

function app:on_paint()
  if data == empty then return end
  -- The rows have their numbers and their room now.
  local keys = held
  held = {}
  for _, key in ipairs(keys) do
    if self:handle(key[1], key[2]) then self.needs_frame = true end
  end
end

-- Remembers the agent. With a choice, the reply is what the shell does next.
pick = app:mutation{
  scope = "start_menu",
  run = function(exec, input)
    local words = { "pick" }
    if args.auto then words[2] = "--auto" end
    local result, err = exec(backend.command({}, "start_menu", words), {
      stdin = rex.json.encode{ agent = input.agent, choice = input.choice }, timeout = 5,
    })
    if result and result.ok then return result.stdout end
    local why = result and result.stderr ~= "" and result.stderr or err or "the choice can't be saved"
    return nil, input.choice and why or "The agent isn't remembered: " .. why:gsub("%s+$", "")
  end,
  on_success = function(answer, input)
    if not input.choice then return end
    if answer_shell(answer) then
      picked, app.closed = true, true
    else
      app:notify("Can't open " .. input.name .. ": the result file can't be written", "error")
    end
  end,
  on_error = function(why, input)
    if input.choice then app:notify("Can't open " .. input.name .. ": " .. why:gsub("%s+$", ""), "error") end
  end,
}

local function scan_query(operation, timeout)
  return { key = { "start_menu", operation }, stale = math.huge, fetch = function(exec)
    return read(exec(backend.command({}, "start_menu", { operation }), { timeout = timeout }))
  end }
end

local function scan()
  local first = true
  app:observe("scan", scan_query("scan", 60), function(found, result)
    -- Until the user moves, the first row stays the selected one as the first scan reorders.
    local untouched = first and list.index <= 1
    first, list.loading = false, false
    if result.error then return end -- the message says so, and the rows stay
    local fresh = {}
    for name, value in pairs(found) do fresh[name] = value end
    fresh.agents = data.agents -- the tabs stay as they are on screen
    data = fresh
    set_groups()
    list:set_items(rows(list.query))
    if untouched then list:select(1) end
  end)
end

local failure
if data ~= empty then scan() else
  app:observe("list", scan_query("list", 10), function(found, result)
    app:unobserve("list")
    -- Without settings there is no menu. The shell opens the one in the terminal, which says why.
    if not found then
      failure, app.closed = result.error, true
      return
    end
    data, icons = found, found.icons
    ui.set_icons(icons)
    app.icons, list.icons, tabs.icons = icons, icons, icons
    if not agent_chosen then last_agent, folder_agents = data.agent, data.folder_agents end
    tabs.items, tabs.index = agent_tabs(), agent_index(last_agent)
    list.loading = not data.scanned
    plan = items.plan(data, 0)
    set_groups()
    list:quietly(list.set_items, rows(list.query))
    list:select(1)
    scan()
  end)
end

function app.reload_state()
  return { agent = agent_chosen and last_agent, data = data ~= empty and data or nil }
end
-- A menu that was closed without a key.
app.on_exit = remember
app:run{ id = "start-menu", app = "rex-start-menu" }
if failure then error(failure, 0) end
