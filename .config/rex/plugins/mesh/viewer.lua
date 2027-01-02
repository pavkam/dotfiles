local ui = ui or dofile(rex.args.ui_path or os.getenv("HOME") .. "/.config/rex/lib/ui.lua")
local G = ui.glyphs -- every symbol comes from the toolkit's table, never as a character in a string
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

-- The whole text of a message. A list has only its start.
local function full_text(exec, post)
  if not post.cut then return post.message end
  local reply, err = model.reply(exec(command("text", post.id), { timeout = 5, stdin = "" }), nil, rex.json.decode)
  if reply and reply.message then return reply.message end
  return nil, err or "This message is gone"
end

-- Every reply has a new time. One that says nothing else new is the answer that is shown already.
local last = {}
local function overview(exec, context)
  local result, err = exec(command("overview"), { timeout = 15, stdin = "" })
  local reply, why = model.reply(result, err, rex.json.decode)
  if not reply then return nil, why end
  local text = result.stdout:gsub('"now": [%d.]+', "", 1)
  if context.data and context.data == last.data and text == last.text then return context.data end
  last = { data = reply, text = text }
  return reply
end

local overview_key = { "mesh", "overview" }
local function follow(page, show)
  page:observe("mesh", { key = overview_key, stale = 2, every = 2, idle_every = 10, fetch = overview },
    function(found, result)
      problem, old = result.error, result.error == model.outdated or not result.error and found.warning ~= nil
      if found then data = found.running and found or { host = "", nodes = {}, channels = {}, posts = {}, hourly = {},
        messages = 0, stopped = true } end
      model.due = nil
      show()
    end)
  function page.on_tick(_, now)
    -- An age on screen has passed its step.
    if not data or now < (model.due or math.huge) then return false end
    model.due = nil
    show()
    return true
  end
end

local function host_badge(available)
  return ui.host.badge(ui.host.here(), math.max(available, ui.host.badge_min), nil, "This machine")
end

if rex.args.detail_kind then
  local kind, id = rex.args.detail_kind, rex.args.detail_id
  local reader = ui.rich_text{ word_wrap = true }
  local page, text, unread, shown
  local gone = { node = "This computer is not in the mesh any more", agent = "This agent left the mesh",
    channel = "This channel ended", post = "This message is older than a day" }
  local function show()
    local document = data and model.document(data, kind, id, text)
    if document then
      reader:set_content(ui.detail_document(document), shown)
      shown = true
    end
    page.message = problem or data and not document
      and (data.stopped and model.stopped .. ". Start it in the Mesh pane." or gone[kind])
      or unread and ("Only the start shows: " .. unread) + G.sep + (G.key_ctrl + "R to retry") or nil
  end
  page = ui.app{
    body = reader, focus = reader, footer_order = ui.action_order{ open = false },
    shortcuts = ui.reader_shortcuts{ title = "Mesh details" },
    selection_value = function()
      if kind ~= "post" then return id end
      return text, not text and (unread or "Still loading") or nil
    end,
    copy_label = kind == "post" and "Copy message" or "Copy name",
  }
  follow(page, function()
    show()
    if kind ~= "post" or not data then return end
    for _, post in ipairs(data.posts) do
      -- A message never changes, so one answer is enough. Until then its start shows.
      if post.id == id then
        page:observe("text", { key = { "mesh", "text", id }, stale = math.huge,
          fetch = function(exec) return full_text(exec, post) end },
          function(found, result)
            text, unread = found, result.error
            show()
          end)
      end
    end
  end)
  return page:run{ id = "mesh-detail", app = "rex-mesh" }
end

local calls = assert(loadfile(ui.plugin_dir() .. "calls.lua"))(ui, model)
local forms = assert(loadfile(ui.plugin_dir() .. "callform.lua"))(ui, model, calls, command)

local width = 80
local app

local function open(kind, id, label)
  local result, err = panes.open(ui.pane_title(G.spiderweb + "Mesh", label), { detail_kind = kind, detail_id = id })
  if not result then app:notify(err or "Cannot open the details", "error") end
end

local function open_item(item)
  -- A computer's capacity and interfaces open the details of that computer.
  if item.kind == "interface" then return open("node", item.node.host, item.node.host) end
  -- In the Interfaces tab a method opens its call form, and the rest the details of its computer.
  if item.kind == "method" then return forms.open(app, item) end
  if item.kind == "offer" or item.kind == "offer_host" then return open("node", item.host, item.host) end
  if item.kind == "note" then return end
  open(item.kind == "machine" and "node" or item.kind, item.target or item.id, item.host and model.short(item.target, data.host) or item.label)
end

local function tree()
  return ui.tree{
    roots = {}, empty = "Loading…", wheel_select = true, search_branches = true, whole_records = true,
    render_branch = function(item, selected) return model.branch(item, data, width, selected) end,
    render = function(item, w, selected) return model.leaf(item, data, w, width, selected) end,
    search_text = function(item)
      if item.kind == "node" then return item.label .. " " .. (model.system(item.node) or "") end
      -- Without its computer above it, this row would not say whose it is.
      if item.kind == "machine" then return "" end
      if item.kind == "interface" then return item.label .. " " .. item.interface.description end
      if item.kind == "channel" then return item.label .. " " .. item.channel.description end
      return table.concat({ item.agent.address, item.agent.role, item.agent.description, item.agent.workspace,
        model.openclaw(item.agent) and "openclaw" or "" }, " ")
    end,
    on_open = function(_, item) open_item(item) end,
  }
end
local nodes, channels = tree(), tree()

-- The Interfaces tab: computers, their interfaces and the methods of each. Enter on a method opens its call form.
local function offer_tree()
  local view
  view = ui.tree{
    roots = {}, empty = "Loading…", wheel_select = true, search_branches = true, whole_records = true,
    render_branch = function(item, selected) return model.offer_branch(item, width - ui.width(item.guide or ""), selected) end,
    render = function(item, w, selected) return model.method_rows(item, w, selected, view.query ~= "") end,
    search_text = function(item)
      if item.kind == "method" then return table.concat({ item.host, item.interface.name, item.method.name, item.method.description }, " ") end
      if item.kind == "offer" then return item.label .. " " .. item.interface.description end
      return item.kind == "offer_host" and item.label or ""
    end,
    on_open = function(_, item) if item.kind == "method" then forms.open(app, item) end end,
  }
  return view
end
local offers = offer_tree()

local function messages()
  return ui.records{
    items = {}, empty = "Loading…", wheel_select = true, whole_records = true,
    render = function(post, w) return model.post_rows(post, data, w) end,
    search_text = function(post)
      local words = { post.from, post.channel or "", post.message }
      for _, to in ipairs(post.to) do words[#words + 1] = to.address end
      return table.concat(words, " ")
    end,
    on_open = function(_, post)
      open("post", post.id, model.short(post.from, data.host) + G.arrow_right + model.recipient(post, data.host))
    end,
  }
end
-- The last four messages of all computers show below the tabs, where they leave room for them.
local posts, recent = messages(), messages()

-- A reply holds the latest posts only.
local function partial() return data and data.messages > #data.posts end

local chart = ui.card{
  title = "Last 24 hours", height = 7,
  right = function()
    local said = count(data and data.messages or 0, "message")
    return { { partial() and said + G.sep + ("Latest %d listed"):format(#data.posts) or said, "muted" } }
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
local traffic = ui.column{ hidden = true, chart, posts }
local tabs
local latest = ui.card{
  focus_border = true,
  title = "Latest messages",
  body = recent,
}
-- A long problem wraps here when there is nothing else to show.
local fault = ui.rich_text{ word_wrap = true, hidden = true }
channels.hidden, offers.hidden = true, true

local pages = { nodes, channels, traffic, offers }
local views = { nodes, channels, posts, offers }
-- Enter folds a computer or a channel, so its details need their own key. In Traffic Enter opens them.
local footers = { ui.action_order{ "Ctrl+D", "F5" }, ui.action_order{ "Ctrl+D", "F5" }, ui.action_order{ "F5" },
  ui.action_order{ "Ctrl+D", "F5" } }
-- The Interfaces tab reads the registry and the methods of each interface only while it shows.
local set_registry
tabs = ui.tabs{
  focusable = false, divider_badge = host_badge,
  items = { { label = "&Nodes" }, { label = "&Channels", short = "Chan" }, { label = "&Traffic" },
    { label = "&Interfaces", short = "Ifaces" } },
  on_change = function(_, _, index)
    for i, page in ipairs(pages) do page.hidden = i ~= index or not fault.hidden end
    app.focus, app.footer_order = views[index], footers[index]
    set_registry(index == 4)
  end,
}
local function view() return views[tabs.index] end
-- The list that has the keyboard: the one of the tab, or the latest messages below it.
local function active() return app.focus == recent and recent or view() end

-- What F5 can do. Only the last answer counts, and none after a failed read.
local launch
local function offer()
  if launch.pending then return end
  if old then return "restart" end
  if problem or not data then return end
  return data.stopped and "start" or "ask"
end

-- What is wrong with mesh itself, and the key that helps.
local function trouble()
  if launch.pending then return "Starting mesh…" end
  local can = offer()
  if can == "restart" then return model.outdated .. ". Press F5 to restart it." end
  if can == "start" then return model.stopped .. ". Press F5 to start it." end
  return problem
end

local function no_posts(_, query)
  if query == "" then return "No messages in the last day" end
  return partial() and { title = ("No matches in the latest %d messages"):format(#data.posts), short = "No matches" } or nil
end

-- The Interfaces tab: the computers that offer interfaces, and the methods of each interface by its signature. A read that
-- failed has its reason.
local registry, registry_known, registry_problem, reads = {}, false, nil, {}
local offer_sig, offers_outdated

local function methods_of(host, entry, computer)
  local read = reads[model.signature(host, entry, computer)]
  if not read then return nil end
  return read.methods, read.error
end

local function show()
  local can = offer()
  local help = launch.pending and { title = "Starting mesh…" }
    or can == "restart" and { title = model.outdated, key = "F5", hint = "Restart mesh" }
    or can == "start" and { title = model.stopped, key = "F5", hint = "Start mesh" }
    or data and data.stopped and { title = problem, key = "Ctrl+R", hint = "Retry" }
  local none = registry_known and "No computer offers interfaces" or registry_problem or "Loading…"
  for i, empty in ipairs({ "No computers", "No channels", no_posts, none }) do views[i].empty = help or empty end
  fault.hidden = data ~= nil or help ~= false and help ~= nil or not problem
  if not fault.hidden then
    fault:set_content(ui.detail_document{ title = "Cannot read the mesh", sections = { { paragraphs = { problem } } } }, true)
  end
  for i, page in ipairs(pages) do page.hidden = i ~= tabs.index or not fault.hidden end
  offers:set_roots(model.offers(registry, methods_of))
  if not data then return end
  -- The overview lists the interfaces of every computer, so it tells when the registry changed.
  local signature = model.offer_signature(data)
  if signature ~= offer_sig then
    local known = offer_sig ~= nil
    offer_sig = signature
    if known and tabs.index == 4 then ui.refetch(app, "interfaces") elseif known then offers_outdated = true end
  end
  nodes:set_roots(model.nodes(data))
  channels:set_roots(model.channels(data))
  posts:set_items(data.posts)
  recent:set_items({ unpack(data.posts, 1, 4) })
end

-- The methods of an interface are read once for each signature of it, and again when the tab refreshes.
local watching = {}
local function watch_interfaces(found)
  registry, registry_known = model.registry(found), true
  local wanted, current = {}, {}
  for _, computer in ipairs(registry) do
    for _, entry in ipairs(computer.interfaces) do
      local host, name = computer.host, "interface " .. computer.host .. "/" .. entry.name
      local signature = model.signature(host, entry, computer)
      wanted[name], watching[name], current[signature] = true, true, true
      app:observe(name, { key = { "mesh", "interface", signature }, stale = 60, keep = 600, fetch = function(exec)
        local result, err = exec(command("interface", host, entry.name), { timeout = 15, stdin = "" })
        local reply, why = model.reply(result, err, rex.json.decode)
        if not reply then return nil, why end
        return model.interface_methods(reply)
      end }, function(methods, result)
        reads[signature] = methods and { methods = methods } or { error = result.error or "Cannot read the methods" }
        show()
      end)
    end
  end
  for name in pairs(watching) do
    if not wanted[name] then
      watching[name] = nil
      app:unobserve(name)
    end
  end
  for signature in pairs(reads) do if not current[signature] then reads[signature] = nil end end
end

-- Reads the registry while the Interfaces tab shows, never for the other tabs.
function set_registry(on)
  app:observe("interfaces", { key = { "mesh", "interfaces" }, enabled = on, stale = 5, every = 30, idle_every = 120,
    fetch = function(exec)
      local result, err = exec(command("interfaces"), { timeout = 15, stdin = "" })
      return model.reply(result, err, rex.json.decode)
    end }, function(found, result)
    registry_problem = result.error
    if found then watch_interfaces(found) end
    show()
  end)
  if on and offers_outdated then
    offers_outdated = nil
    ui.refetch(app, "interfaces")
  end
end

app = ui.app{
  body = ui.column{ tabs, nodes, channels, traffic, offers, fault, latest },
  focus = nodes,
  search = view,
  footer_order = footers[1],
  hints = function()
    local item = active() ~= recent and tabs.index ~= 3 and view():current()
    local enter = item and item.children and (view():is_expanded(item) and "Fold" or "Unfold")
      or item and item.kind == "method" and "Call" or "Open"
    local hints = { ui.views_hint, { tostring(G.key_enter), enter, action = "open" }, ui.move_hint, ui.refresh_hint, ui.close_hint }
    if item and (item.kind == "node" or item.kind == "channel" or item.kind == "offer" or item.kind == "offer_host") then
      hints[#hints + 1] = ui.details_hint
    end
    local can = offer()
    if can == "start" or can == "restart" then
      hints[#hints + 1] = { "F5", can == "start" and "Start mesh" or "Restart mesh",
        short = can == "start" and "Start" or "Restart", action = "restart_mesh" }
    end
    return hints
  end,
  keys = { F5 = "restart_mesh" },
  actions = {
    { label = "Start or restart mesh", key = "F5", section = "Mesh", action = "restart_mesh" },
  },
  counter = function() return active():counter() end,
  message = function()
    -- An empty view says it in its middle.
    local wrong = trouble() or tabs.index == 4 and registry_problem or nil
    if wrong then return #view().items > 0 and wrong or nil end
    local item = tabs.index == 1 and nodes:current()
    if item and item.node then
      local why = model.problem(item.node, data)
      if why ~= "" then return why end
    end
  end,
  fit_message = ui.fit_head,
  selection_value = function()
    local item = active():current()
    if not item then return end
    -- The list has only the start of a long message. Never copy that in its place.
    if item.cut then return { text = item.message, load = function(exec) return full_text(exec, item) end } end
    if item.to then return item.message end
    return item.target or item.id
  end,
  copy_label = "Copy name or message",
  on_layout = function(self, w, h)
    width = w
    chart.hidden = h < 20 or w < 60 or not data or data.messages == 0 or posts.query ~= ""
    -- A tree keeps all its rows. The list of messages can be endless, so it keeps ten.
    local used = 0
    if tabs.index == 3 then used = math.min(10, #posts.items) * 2 + (chart.hidden and 0 or chart.height)
    else
      for _, item in ipairs(view().items) do
        if used > h then break end
        used = used + (item.children and 1 or tabs.index == 4 and 1 or #model.leaf(item, data, w, w))
      end
    end
    latest.height = 2 + 2 * #recent.items
    latest.hidden = #recent.items == 0 or h - tabs.height - used < latest.height
    if latest.hidden and self.focus == recent then self.focus = view() end
  end,
}

-- Enter folds a branch in a tree, so Details is the way into it.
function app:on_details(item)
  if item.to then active():on_open(item) else open_item(item) end
end

-- Start leaves a mesh that runs alone, so only a restart stops one. The command
-- goes on when this pane is gone, since agents that watch their mail wait for it.
local restart_line = 'said=$("$@" stop) || { printf "%s\n" "$said"; exit 2; }; "$@" start'
launch = app:mutation{
  scope = "mesh", closing = "Starting mesh…",
  run = function(exec, can)
    if can == "restart" then
      -- Another pane may have done this since the last read.
      local found, why = overview(exec, {})
      if found and found.running and not found.warning then return found end
      if not found and why ~= model.outdated then return nil, "Mesh was not restarted: " .. why end
    end
    local argv = can == "start" and command("start") or { "sh", "-c", restart_line, "sh", unpack(command()) }
    -- A mesh that delivers its last mail can take over a minute to stop.
    local result, err = exec(argv, { stdin = "", timeout = 90, detach = true })
    if result and result.timed_out then return nil, "No answer in time, mesh may still start" end
    local reply, why = model.reply(result, err, rex.json.decode)
    if not reply then return nil, "Mesh did not start: " .. why end
    if not reply.running then return nil, "Mesh did not start" end
    -- Show what runs now, or leave that to the next read.
    return overview(exec, {}) or false
  end,
  invalidates = function(found) return found and {} or { overview_key } end,
  on_success = function(found)
    if found then ui.queries(app.host):set(overview_key, found) end
    if not found or found.running then app:notify("Mesh is running", "success") end
    show()
  end,
  on_error = function(err)
    app:notify(err, "error")
    show()
  end,
}
local function start_mesh(can)
  launch:run(can)
  show()
end

function app:on_key(key, y, x)
  if key == "tab" or key == "backtab" or key == "click" and y <= tabs.height then
    return tabs:handle(key, y, x)
  end
  -- The arrows go on from the last row of the tab into the latest messages, and back.
  if key == "down" and self.focus == view() and not latest.hidden and view().index >= #view().rows then
    self.focus, recent.index = recent, 1
    return true
  elseif key == "up" and self.focus == recent and recent.index == 1 then
    self.focus = view()
    return true
  end
  if key == "restart_mesh" then
    local can = offer()
    if can == "start" or can == "restart" then start_mesh(can)
    elseif can == "ask" then
      self:confirm("Restart mesh? Its links drop for a moment. No mail is lost.", function() start_mesh(can) end,
        { verb = "Restart" })
    elseif not launch.pending then
      self:notify(problem and "Mesh did not answer, so F5 leaves it alone. Press " .. (G.key_ctrl + "R to ask again")
        or "Still asking whether Mesh runs", "warning")
    end
    return true
  end
end

set_registry(false)
follow(app, show)
app:run{ id = "mesh", app = "rex-mesh" }
