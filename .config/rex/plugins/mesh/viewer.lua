local ui = ui or dofile(rex.args.ui_path or os.getenv("HOME") .. "/.config/rex/lib/ui.lua")
local panes = ui:viewer_panes(rex)
local unpack = table.unpack or unpack
local model = assert(loadfile(ui.plugin_dir() .. "model.lua"))(ui)
local count = model.count

-- On another Rex host this viewer is a copy. The mesh to show, and to restart, is the one installed there.
local function command(...)
  if ui.remote then return { os.getenv("HOME") .. "/.local/bin/mesh", ... } end
  return require("dot.backend").command({}, "mesh", { ... })
end

local data, problem, old
local last_reply

-- The whole text of a message. A list has only its start.
local function full_text(exec, post)
  if not post.cut then return post.message end
  local reply, err = model.reply(exec(command("text", post.id), { timeout = 5, stdin = "" }), nil, rex.json.decode)
  if reply and reply.message then return reply.message end
  return nil, err or "This message is gone"
end

-- True when there is something new to draw.
local function receive(result, err)
  local reply = result and result.stdout and result.stdout:gsub('"now": [%d.]+', "", 1)
  if reply and reply ~= "" and reply == last_reply then return false end
  last_reply = reply
  local found, why, restart = model.reply(result, err, rex.json.decode)
  problem, old = why, restart or found and found.warning ~= nil
  if found then data = found.running and found or { host = "", nodes = {}, channels = {}, posts = {}, hourly = {},
    messages = 0, stopped = true } end
  return true
end

local function follow(page, show)
  local function read(self, foreground)
    self:read_async(command("overview"), { timeout = 15, stdin = "" }, function(result, err)
      if not receive(result, err) and os.time() < (model.due or math.huge) then return false end
      model.due = nil
      show()
      return true
    end, foreground)
  end
  function page:on_refresh(reason) read(self, reason == "manual" or reason == "initial") end
  page.auto_refresh = { every = 2, idle_every = 10, run = function(self) read(self) return false end }
  function page:on_paint()
    self.on_paint = nil
    self:refresh("initial")
  end
end

local where = not ui.remote and ui.host.here(rex) or nil
local function host_badge(available)
  return where and ui.host.badge(where, math.max(available, ui.host.badge_min), nil, "This machine") or {}
end

if rex.args.detail_kind then
  local kind, id = rex.args.detail_kind, rex.args.detail_id
  local reader = ui.rich_text{ word_wrap = true }
  local page, text, shown, asked
  local gone = { node = "This computer is not in the mesh any more", agent = "This agent left the mesh",
    channel = "This channel ended", post = "This message is older than a day" }
  local function show()
    local document = data and model.document(data, kind, id, text)
    if document then
      reader:set_content(ui.detail_document(document), shown)
      shown = true
    end
    page.message = problem or data and not document
      and (data.stopped and model.stopped .. ". Start it in the Mesh pane." or gone[kind]) or nil
  end
  page = ui.app{
    body = reader, focus = reader, footer_order = ui.action_order{ open = false },
    shortcuts = ui.reader_shortcuts{ title = "Mesh details" },
    selection_value = function()
      if kind ~= "post" then return id end
      return text, not text and "Still loading" or nil
    end,
    copy_label = kind == "post" and "Copy message" or "Copy name",
  }
  follow(page, function()
    show()
    if kind ~= "post" or asked or not data then return end
    for _, post in ipairs(data.posts) do
      if post.id == id then
        asked = true
        page:effect("text", function(exec)
          text = full_text(exec, post) or post.message
          show()
          return true
        end, { delay = 0 })
      end
    end
  end)
  return page:run{ id = "mesh-detail", app = "rex-mesh" }
end

local width = 80
local app

local function open(kind, id, label)
  local result, err = panes.open(ui.pane_title("🕸 Mesh", label), { detail_kind = kind, detail_id = id })
  if not result then app:notify(err or "Cannot open the details", "error") end
end

local function tree()
  return ui.tree{
    roots = {}, empty = "Loading…", wheel_select = true, search_branches = true,
    format = function(item) return model.row(item, data, width) end,
    search_text = function(item)
      if item.kind == "node" then return item.label end
      if item.kind == "channel" then return item.label .. " " .. item.channel.description end
      return table.concat({ item.agent.address, item.agent.role, item.agent.description, item.agent.workspace }, " ")
    end,
    on_open = function(_, item) open(item.kind, item.target or item.id, item.label) end,
  }
end
local nodes, channels = tree(), tree()

local posts = ui.records{
  items = {}, empty = "Loading…", wheel_select = true, whole_records = true,
  render = function(post, w) return model.post_rows(post, data.host, w) end,
  search_text = function(post)
    local words = { post.from, post.channel or "", post.message }
    for _, to in ipairs(post.to) do words[#words + 1] = to.address end
    return table.concat(words, " ")
  end,
  on_open = function(_, post)
    open("post", post.id, model.short(post.from, data.host) .. " → " .. model.recipient(post, data.host))
  end,
}

-- A reply holds the latest posts only.
local function partial() return data and data.messages > #data.posts end

local chart = ui.card{
  title = "Last 24 hours", height = 7,
  right = function()
    local said = count(data and data.messages or 0, "message")
    return { { partial() and ("%s · Latest %d listed"):format(said, #data.posts) or said, "muted" } }
  end,
  body = ui.bar_chart{
    values = function() return data and data.hourly or {} end,
    style = "series_1",
    labels = function(i, w)
      if i == 24 then return "Now", "title" end
      if i % 6 == 0 and w >= 36 then return os.date("%H:00", math.floor(data.now) - (24 - i) * 3600) end
    end,
  },
}
-- The whole start of the selected message, below the list.
local reader = ui.rich_text{ word_wrap = true }
local preview = ui.card{
  height = 8, body = reader,
  title = function()
    local post = posts:current()
    return post and model.short(post.from, data.host) .. " → " .. model.recipient(post, data.host) or ""
  end,
  right = function()
    local post = posts:current()
    if not post then return end
    local _, style, label = model.state(post)
    return { { label, style } }
  end,
}
local traffic = ui.column{ hidden = true, chart, posts, preview }
-- The latest messages, below the computers and the channels.
local tabs
local latest = ui.card{
  title = "Latest messages", height = 8,
  on_press = function() tabs:select(3) end,
  body = ui.widget({}, { draw = function(_, w, h)
    local lines = {}
    for _, post in ipairs(data and data.posts or {}) do
      if #lines + 2 > h then break end
      for _, row in ipairs(model.post_rows(post, data.host, w)) do lines[#lines + 1] = ui.line(w, row) end
    end
    while #lines < h do lines[#lines + 1] = ui.line(w, {}) end
    return lines
  end }),
}
-- A long problem wraps here when there is nothing else to show.
local fault = ui.rich_text{ word_wrap = true, hidden = true }
channels.hidden = true

local pages = { nodes, channels, traffic }
local views = { nodes, channels, posts }
-- Enter folds a computer or a channel, so its details need their own key. In Traffic Enter opens them.
local footers = { ui.action_order{ "Ctrl+D", "F5" }, ui.action_order{ "Ctrl+D", "F5" }, ui.action_order{ "F5" } }
tabs = ui.tabs{
  focusable = false, divider_badge = host_badge,
  items = { { label = "&Nodes" }, { label = "&Channels", short = "Chan" }, { label = "&Traffic" } },
  on_change = function(_, _, index)
    for i, page in ipairs(pages) do page.hidden = i ~= index or not fault.hidden end
    app.focus, app.footer_order = views[index], footers[index]
  end,
}
local function view() return views[tabs.index] end

-- What is wrong with mesh itself, and the key that helps.
local function trouble()
  if old then return model.outdated .. ". Press F5 to restart it." end
  if data and data.stopped then return model.stopped .. ". Press F5 to start it." end
  return problem
end

local function no_posts(_, query)
  if query == "" then return "No messages in the last day" end
  return partial() and { title = ("No matches in the latest %d messages"):format(#data.posts), short = "No matches" } or nil
end

local function show()
  local help = old and { title = model.outdated, key = "F5", hint = "Restart mesh" }
    or data and data.stopped and { title = model.stopped, key = "F5", hint = "Start mesh" }
  for i, empty in ipairs({ "No computers", "No channels", no_posts }) do views[i].empty = help or empty end
  fault.hidden = data ~= nil or help ~= false and help ~= nil or not problem
  if not fault.hidden then
    fault:set_content(ui.detail_document{ title = "Cannot read the mesh", sections = { { paragraphs = { problem } } } }, true)
  end
  for i, page in ipairs(pages) do page.hidden = i ~= tabs.index or not fault.hidden end
  if not data then return end
  nodes:set_roots(model.nodes(data))
  channels:set_roots(model.channels(data))
  posts:set_items(data.posts)
end

app = ui.app{
  body = ui.column{ tabs, nodes, channels, traffic, fault, latest },
  focus = nodes,
  search = view,
  footer_order = footers[1],
  hints = function()
    local item = tabs.index < 3 and view():current()
    local enter = item and item.children and (view():is_expanded(item) and "Fold" or "Unfold") or "Open"
    local hints = { ui.views_hint, { "↵", enter, action = "open" }, ui.move_hint, ui.refresh_hint, ui.close_hint }
    if item and item.kind ~= "agent" then hints[#hints + 1] = ui.details_hint end
    local stopped = data and data.stopped
    if stopped or old then
      hints[#hints + 1] = { "F5", stopped and "Start mesh" or "Restart mesh", short = stopped and "Start" or "Restart",
        action = "restart_mesh" }
    end
    return hints
  end,
  keys = { F5 = "restart_mesh" },
  actions = {
    { label = "Start or restart mesh", key = "F5", section = "Mesh", action = "restart_mesh" },
  },
  counter = function() return view():counter() end,
  message = function()
    -- An empty view says it in its middle.
    local wrong = trouble()
    if wrong then return #view().items > 0 and wrong or nil end
    local item = tabs.index == 1 and nodes:current()
    if item and item.kind == "node" then
      local why = model.problem(item.node, data)
      if why ~= "" then return why end
    end
    return tabs.index == 3 and data and model.earlier(data) or nil
  end,
  fit_message = ui.fit_head,
  selection_value = function()
    local item = view():current()
    if not item then return end
    if tabs.index == 3 then return full_text(rex.exec, item) end
    return item.target or item.id
  end,
  copy_label = "Copy name or message",
  on_layout = function(_, w, h)
    width = w
    chart.hidden = h < 20 or w < 60 or not data or data.messages == 0 or posts.query ~= ""
    -- Two rows for each message within the borders. They get a third of the pane, or what the tree leaves free.
    local free = math.max(h / 3, h - tabs.height - #view().items)
    local shown = math.min(8, math.floor((free - 2) / 2))
    latest.height, latest.hidden = 2 + 2 * shown, shown < 2 or tabs.index == 3 or not data or #data.posts == 0
    local post = posts:current()
    preview.hidden, preview.height = h < 24 or not post, w < 60 and 10 or 8
    if post then reader:set_content(model.paragraphs(post.message .. (post.cut and "…" or ""))) end
  end,
}

-- Enter folds a branch in a tree, so Details is the way into it.
function app:on_details(item)
  if tabs.index < 3 then open(item.kind, item.target or item.id, item.label) else view():on_open(item) end
end

local function restart()
  -- It goes on when this pane closes. Agents that watch their mail wait for it.
  local ok, err = rex.exec.start({ "sh", "-c", '"$@" stop; "$@" start', "sh", unpack(command()) }, { detach = true })
  app:notify(ok and "Starting mesh…" or err or "Cannot start mesh", { kind = ok and "info" or "error", ttl = 4 })
end

function app:on_key(key, y, x)
  if key == "tab" or key == "backtab" or key == "click" and y <= tabs.height then
    return tabs:handle(key, y, x)
  end
  if key == "restart_mesh" then
    if old or not data or data.stopped then restart()
    else self:confirm("Restart mesh? Its links drop for a moment. No mail is lost.", restart, { verb = "Restart" }) end
    return true
  end
end

follow(app, show)
app:run{ id = "mesh", app = "rex-mesh" }
