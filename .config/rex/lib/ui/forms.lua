local ui = ...

-- Label, single-line editor, optional matches, then secondary context. The field
-- keeps focus while navigating matches. Accepting a suggestion is an undoable edit.
function ui.form_field(opts)
  local input = ui.field{ value = opts.value, placeholder = opts.placeholder, prefix = "› ",
    background = "input", on_submit = opts.on_submit, accept = opts.accept }
  local label = ui.status{ left = { { opts.label or "", "accent" } } }
  local help = type(opts.help) == "table" and opts.help or (opts.help and { opts.help }) or {}
  local notes = ui.component({}, {
    build = function(self, w, h)
      local lines = ui.column{}
      for i = 1, h do
        local note = help[i - (self.gap and 1 or 0)]
        local spans = { "  " }
        if not note then
          spans = { { "│", "divider" } }
        elseif type(note) == "table" then
          spans = { { (i == h or type(help[i]) ~= "table") and "╰─ " or "├─ ", "divider" }, { (note.icon or "•") .. " ", "accent" } }
          local key = note.label .. "  "
          spans[#spans + 1] = { key, "muted" }
          spans[#spans + 1] = { ui.fit_tail(ui.text(note.value), math.max(0, w - ui.measure(spans))), "muted" }
        else spans[#spans + 1] = { note, "muted" } end
        lines[i] = ui.label{ spans = spans }
      end
      return lines
    end,
  })
  local menu = ui.component({ items = {}, index = 1, top = 1 }, {
    row_at = function(self, y) return self.items[self.top + y - 1] end,
    build = function(self, _, h)
      local lines = ui.column{}
      self.top = ui.viewport(self.top, self.index, #self.items, h, true)
      for i = 1, h do
        local n = self.top + i - 1
        local row, selected = self.items[n], self.index == n
        lines[i] = ui.label{ background = selected and "selection" or nil, spans = {
          { selected and "› " or "  ", "accent" }, { row.label or row.value, selected and "selected" or "text" } } }
      end
      return lines
    end,
  })
  local form = ui.column{ label, input, menu, notes }
  form.input = input
  local function take(row)
    if input:replace_value(row.value) then menu.items = {} end
  end
  local function start()
    local query, page, request = input.value, form.page, {}
    form.due, form.ready, form.pending = nil, nil, request
    opts.complete(page, query, function(items, err)
      if form.pending ~= request or query ~= input.value then return false end
      form.pending = nil
      menu.items, menu.index, menu.top = items or {}, 1, 1
      form.status = #menu.items == 0 and (err or "No matches") or nil
      local accept = form.accept_next
      form.accept_next = nil
      if accept and menu.items[1] and page.focus == input then take(menu.items[1]) end
      page.needs_frame = true
      return true
    end, input)
  end
  function form:clear_matches()
    if self.page then self.page:cancel_named(input) end
    menu.items, form.status = {}, nil
    form.due, form.ready, form.pending, form.accept_next = nil, nil, nil, nil
  end
  function input:on_change(value)
    if opts.on_change then opts.on_change(value) end
    local page = form.page
    if not opts.complete or not page then return end
    form:clear_matches()
    if value == "" then return end
    form.due = os.clock() + 0.14
    if form.timer then return end
    form.timer = page:play{ settled = function(_, now)
      if form.due and now < form.due then return false end
      form.timer = nil
      if form.due and page.focus == input then form.ready, page.needs_frame = true, true end
      return true
    end }
  end
  function form:handle(page, key, y, x)
    if not opts.complete then return end
    self.page = page
    if key == "click" then
      for _, box in ipairs(page.boxes) do
        if box.node == menu and y >= box.y and y < box.y + box.h and x >= box.x and x < box.x + box.w then
          local row = menu:row_at(y - box.y + 1)
          if row then take(row) end
          return true
        end
      end
    end
    if page.focus ~= input then return end
    if key == "tab" then
      if #menu.items > 0 then take(menu.items[menu.index])
      elseif self.status then return false
      else
        self.accept_next = true
        if not self.pending then start() end
      end
      return true
    elseif #menu.items > 0 and (key == "up" or key == "down") then
      menu.index = (menu.index - 1 + (key == "down" and 1 or -1)) % #menu.items + 1
      return true
    end
  end
  function form:height_for(page)
    local matches = page.focus == input and math.min(#menu.items, 4) or 0
    return 1 + (opts.label and 1 or 0) + matches + #help + (type(help[1]) == "table" and 1 or 0), matches
  end
  function form:arrange(w, h, page)
    self.page = page
    if self.ready and page.focus == input then start() end
    label.hidden = not opts.label or h < 2
    label.right = opts.detail
    if opts.complete and page.focus == input then
      local status = self.status or (self.pending and "Looking…")
      local hint = status and { { status, "muted" } } or { { "Tab", "key" }, { " complete", "muted" } }
      if ui.width(opts.label or "") + ui.measure(hint) + 2 <= w then label.right = hint end
    end
    local extra = h - (label.hidden and 1 or 2)
    menu.height = page.focus == input and math.min(#menu.items, 4, extra) or 0
    menu.hidden = menu.height == 0
    notes.gap = type(help[1]) == "table" and extra - menu.height > #help
    notes.height = math.min(#help + (notes.gap and 1 or 0), extra - menu.height)
    notes.hidden = notes.height == 0
  end
  return form
end

-- Use the same small read-only helper locally and over SSH. Sending it with the
-- lookup avoids a synchronous backend installation while the user is typing.
function ui.path_completion(opts)
  opts = opts or {}
  local base = opts.base or {}
  local names_key, source = { "ssh", "host names" }, nil
  local function addresses(query, names)
    local user, prefix = query:match("^(.-@)(.*)$")
    prefix = (prefix or query):lower()
    local matches, seen = {}, {}
    local function add(name)
      local bare = name:gsub("^.-@", "")
      if user then name = user .. bare end
      if not seen[name] and ui.host.destination(name) and
        (bare:lower():sub(1, #prefix) == prefix or name:lower():sub(1, #prefix) == prefix) then
        seen[name] = true
        matches[#matches + 1] = { label = name, value = "ssh://" .. name .. "/" }
      end
    end
    if base.host then add(base.host) end
    for _, name in ipairs(opts.hosts or {}) do add(name) end
    for _, name in ipairs(names) do add(name) end
    table.sort(matches, function(a, b) return a.label < b.label end)
    return matches
  end
  return function(page, value, done, key)
    local query = value:match("^ssh://([^/]*)$")
    local shared = ui.queries(page.host)
    local names = query and shared:get(names_key)
    if names then
      done(addresses(query, names.rows))
      if shared:now() - names.at < 60 then return end
      -- Old names were offered at once. The next text gets those read now.
      done = function() end
    end
    if value == "ssh:" or value == "ssh:/" or (base.host and value == "ssh") then
      return done({ { value = "ssh://" } })
    end
    if value == "file:" or value == "file:/" or value == "file://" then
      return done({ { value = "file:///" } })
    end
    local authority = value:match("^ssh://([^/]+)/")
    if value:match("^ssh:///") then return done(nil, "Check host") end
    if not authority and not query and not value:match("^file://") then authority = base.host end
    local script = require("dot.backend").dir() .. "/rexbackend/_completion.py"
    local options = { timeout = 8 }
    local argv = { "python3", script, opts.directories and "directories" or "paths", base.path or ".", value }
    if query then
      argv = { "python3", script, "hosts" }
    elseif authority then
      local dest, port = ui.host.destination(authority)
      if not dest then return done(nil, "Check host") end
      if not source then
        local file = io.open(script, "rb")
        if not file then return done(nil, "Unavailable") end
        source = file:read("*a")
        file:close()
      end
      argv[2], options.stdin = "-", source
      if authority ~= base.host then argv[4] = "/" end
      local where = opts.where and opts.where({ host = authority, path = "/" })
        or { kind = "ssh", ssh = { dest = dest, port = port } }
      argv = ui.host.command(where, argv, { mux = false })
      if not argv then return done(nil, "Check host") end
    end
    page:read_named(key, argv, options, function(result)
      local json = (page.host or rex).json
      local ok, rows = pcall(json and json.decode, result and result.ok and result.stdout or "")
      if not ok or type(rows) ~= "table" then rows = nil end
      if query then
        -- Only an answer is kept, so the next text asks again after a failure.
        -- It outlives a machine that is away for long: old names beat none.
        if rows then shared:set(names_key, { rows = rows, at = shared:now() }, math.huge) end
        return done(addresses(query, rows or {}), not rows and "Unavailable" or nil)
      end
      if not rows then return done(nil, "Unavailable") end
      if value == "ss" or value == "ssh" then
        table.insert(rows, 1, { value = "ssh://" })
      end
      return done(rows)
    end)
  end
end
