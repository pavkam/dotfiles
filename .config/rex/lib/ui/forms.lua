local ui = ...
local G = ui.glyphs

-- Label, single-line editor, optional matches, then secondary context. The field
-- keeps focus while navigating matches. Accepting a suggestion is an undoable edit.
function ui.form_field(opts)
  local input = ui.field{ value = opts.value, placeholder = opts.placeholder, prefix = G.prompt + "",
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
          spans = { { (i == h or type(help[i]) ~= "table") and "╰─ " or "├─ ", "divider" }, { (note.icon or tostring(G.bullet)) .. " ", "accent" } }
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
          { selected and G.chevron_right + "" or "  ", "accent" }, { row.label or row.value, selected and "selected" or "text" } } }
      end
      return lines
    end,
  })
  local form = ui.column{ label, input, menu, notes }
  form.input = input
  local function forget()
    if form.page then form.page:unobserve(input) end
    menu.items, form.asked, form.problem, form.accept_next = {}, nil, nil, nil
  end
  local function take(row)
    if input:replace_value(row.value) then forget() end
  end
  -- A newer answer may come while the list is open. The highlight stays on its
  -- row, so Tab takes what the user sees.
  local function show(rows)
    local held = menu.items[menu.index]
    menu.items, menu.index = rows or {}, 1
    for i, row in ipairs(menu.items) do
      if held and row.value == held.value then menu.index = i end
    end
    if menu.index == 1 then menu.top = 1 end
    form.page.needs_frame = true
  end
  -- Tab came before the rows. It takes the first of a new answer. Rows from an
  -- older one are only shown, since the new ones may differ.
  local function accept(newer_on_its_way)
    if not form.accept_next or (newer_on_its_way and #menu.items == 0) then return end
    form.accept_next = nil
    if not newer_on_its_way and menu.items[1] and form.page.focus == input then take(menu.items[1]) end
  end
  -- Observing runs no command. The page starts it after a paint.
  local function start()
    local text, page = input.value, form.page
    local found, err = opts.complete(text)
    form.due, form.asked = nil, true
    if found and found.key then
      local first = page:observe(input, found, function(rows, result)
        if text ~= input.value then return end
        show(rows)
        accept(result.fetching)
      end)
      -- Rows known without the read, such as the hosts of the pane.
      if first and first.placeholder and not first.error then
        show(first.data)
        accept(true)
      end
    else
      form.problem = err
      show(found)
      accept(false)
    end
    page.needs_frame = true
  end
  -- What to say in place of rows, whether they are still on their way, and
  -- whether a read failed. Rows on screen are old then.
  function form:lookup()
    if not self.asked then return end
    local result = self.page:observed(input)
    if #menu.items > 0 then return nil, false, result and result.error ~= nil end
    if result and result.fetching then return "Looking…", true end
    return result and result.error or self.problem or "No matches", false, result and result.error ~= nil
  end
  function form:clear_matches()
    forget()
    self.due = nil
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
      if form.due and page.focus == input then start() end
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
      local status, looking, failed = self:lookup()
      if #menu.items > 0 then take(menu.items[menu.index])
      -- Look once more. The rows are only shown, and the text stays.
      elseif status and failed then ui.refetch(page, input)
      elseif status and not looking then return false
      else
        self.accept_next = true
        if not looking then start() end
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
    label.hidden = not opts.label or h < 2
    label.right = opts.detail
    if opts.complete and page.focus == input then
      local status, _, failed = self:lookup()
      local hint = status and { { status, "muted" } } or { { "Tab", "key" }, { " complete", "muted" } }
      if status and failed then
        hint = { { status + G.sep + "", "warning" }, { "Tab", "key" }, { " retry", "muted" } }
      elseif failed then table.insert(hint, 1, { "Not up to date" + G.sep + "", "warning" }) end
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
-- lookup avoids installing a backend there while the user is typing. All of it
-- runs in the fetch, so neither typing nor drawing waits for a file or ssh.
local function lookup(exec, context, argv, stdin)
  local result = exec(argv, { timeout = 8, stdin = stdin })
  local json = context.host.json or rex.json
  local ok, rows = pcall(json.decode, result and result.ok and result.stdout or "")
  if ok and type(rows) == "table" then return rows end
  return nil, "Unavailable"
end
local function helper() return require("dot.backend").dir() .. "/rexbackend/_completion.py" end

-- Returns complete(text) for ui.form_field: rows known at once, nil and what is
-- wrong with the text, or a query for the rows.
function ui.path_completion(opts)
  opts = opts or {}
  local base = opts.base or {}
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
  -- Every path field shares the names. They outlive a file that can't be read
  -- for long: old names beat none.
  local function host_names(query)
    return {
      key = { "ssh", "host names" }, stale = 60, keep = math.huge, retry = 1,
      select = function(names) return addresses(query, names) end,
      placeholder = addresses(query, {}),
      fetch = function(exec, context) return lookup(exec, context, { "python3", helper(), "hosts" }) end,
    }
  end
  return function(value)
    local query = value:match("^ssh://([^/]*)$")
    if query then return host_names(query) end
    if value == "ssh:" or value == "ssh:/" or (base.host and value == "ssh") then return { { value = "ssh://" } } end
    if value == "file:" or value == "file:/" or value == "file://" then return { { value = "file:///" } } end
    if value:match("^ssh:///") then return nil, "Check host" end
    local authority = value:match("^ssh://([^/]+)/")
    if not authority and not value:match("^file://") then authority = base.host end
    local dest, port
    if authority then
      dest, port = ui.host.destination(authority)
      if not dest then return nil, "Check host" end
    end
    local kind = opts.directories and "directories" or "paths"
    local folder = authority ~= base.host and authority and "/" or base.path or "."
    return {
      -- Folders change, so nothing is offered from an earlier look.
      key = { "path matches", kind, authority or "", folder, value }, keep = 0,
      select = (value == "ss" or value == "ssh") and function(rows)
        local all = { { value = "ssh://" } }
        for _, row in ipairs(rows) do all[#all + 1] = row end
        return all
      end or nil,
      fetch = function(exec, context)
        local script = helper()
        local argv = { "python3", script, kind, folder, value }
        if not authority then return lookup(exec, context, argv) end
        local file = io.open(script, "rb")
        if not file then return nil, "Unavailable" end
        local source = file:read("*a")
        file:close()
        argv[2] = "-"
        local where = opts.where and opts.where({ host = authority, path = "/" })
          or { kind = "ssh", ssh = { dest = dest, port = port } }
        argv = ui.host.command(where, argv, { mux = false, exec = exec })
        if not argv then return nil, "Check host" end
        return lookup(exec, context, argv, source)
      end,
    }
  end
end
