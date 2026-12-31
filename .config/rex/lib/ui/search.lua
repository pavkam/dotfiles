local ui = ...

-- Views own their query. Refreshes and page changes can replace it independently
-- of the editor, so sync only when the model really changed.
function ui.search_field(view, opts)
  local query = ui.resolve(view.query, view) or ""
  if not view.search_field then
    local field = ui.field(opts or {})
    function field:on_change(value)
      view:filter(value)
      if self.select_first then view:select(1) end
    end
    view.search_field = field
  end
  local field = view.search_field
  if field.value ~= query then field:set(query) end
  return field
end

local edit = {
  backspace = true, delete = true, clear = true, undo = true, select_all = true,
  left = true, right = true, word_left = true, word_right = true,
  document_start = true, document_end = true,
}

function ui.search_input(field, key, value, x, active)
  if not field or not key then return false end
  if key ~= "text" and key ~= "insert" then
    if field.value == "" and not active then return false end
    if key == "quit" then key = "clear" end
    if not edit[key] and not key:match("^select_") then return false end
  end
  field:handle(key, value, x)
  return true
end

function ui.search_hints(hints, searching, empty, source, local_filter)
  if searching and empty then
    local result = { ui.clear_filter_hint, source and { "/", "Search", action = "search_source" } or nil }
    for _, hint in ipairs(hints) do
      if hint.checked ~= nil then result[#result + 1] = hint end
    end
    return result
  end
  local result = {}
  if searching then result[1] = ui.clear_filter_hint
  elseif not source and not local_filter then result[1] = { "Type", "to filter", "accent", reminder = true } end
  if source or (local_filter and not searching) then result[#result + 1] = ui.source_hint end
  for _, hint in ipairs(hints) do
    local key = hint[1]
    if not (searching and (key == ui.close_hint[1] or key == "Esc" or key == "⌫")) then
      result[#result + 1] = hint
    end
  end
  return result
end

-- Keep the left edge stable as the query grows. The field scrolls internally.
function ui.search_width(w)
  return math.min(w, 26, math.max(8, math.min(18, math.floor(w / 2)), math.floor(w / 3)))
end

function ui.draw_search(app, field, frame, w)
  local width = ui.search_width(w)
  local left = w - width
  local icon = app.source and field == app.source.field and "/" or app.icons == false and "⌕" or ""
  field.prefix = width >= 18 and "  " .. icon .. "  " or width >= 8 and " " .. icon .. " " or ""
  local lines, _, _, col = ui.compose(field, width, 1, field)
  app.canvas:add(frame, { x = left + 1, y = 1, w = width, h = 1 }, lines)
  app.search_x = left + 1
  return col and 1, col and left + col
end

function ui.search_shortcuts(source, select_all)
  local shortcuts = { title = source.title }
  for _, row in ipairs(source) do shortcuts[#shortcuts + 1] = row end
  shortcuts[#shortcuts + 1] = { section = "Search" }
  shortcuts[#shortcuts + 1] = { "Type", "Filter list" }
  shortcuts[#shortcuts + 1] = { "↑ ↓", "Select match" }
  shortcuts[#shortcuts + 1] = { "← →", "Move filter cursor" }
  shortcuts[#shortcuts + 1] = { "Backspace", "Delete character" }
  if select_all ~= false then shortcuts[#shortcuts + 1] = { "Ctrl+A", "Select filter text" } end
  shortcuts[#shortcuts + 1] = { "Esc", "Clear the filter", short = "Clear filter", alias = "Ctrl+U" }
  return shortcuts
end

ui.clear_filter_hint = { "Esc", "Clear filter", "special", action = "quit" }
ui.source_hint = { "/", "Search", "info", action = "search_source", priority = 1 }

function ui.source_shortcuts(shortcuts, active)
  local result = { title = shortcuts.title }
  for _, row in ipairs(shortcuts) do result[#result + 1] = row end
  if active then
    result[#result + 1] = { section = "Source search" }
    result[#result + 1] = { "Type", "Update matches" }
    result[#result + 1] = { "Ctrl+R", "Retry search" }
    result[#result + 1] = { "Esc", "Back to list" }
  else
    result[#result + 1] = { "/", "Search source" }
  end
  return result
end

-- Every word has to occur in the text of an item, in any order.
function ui.match_items(items, query, text)
  local matches, words = {}, {}
  for word in query:lower():gmatch("%S+") do words[#words + 1] = word end
  for _, item in ipairs(items) do
    local value, match = text(item):lower(), true
    for _, word in ipairs(words) do
      if not value:find(word, 1, true) then match = false; break end
    end
    if match then matches[#matches + 1] = item end
  end
  return matches
end

-- Every read of a search asks a new question, so none meets the answer of another.
local asked = 0

-- The search owns a replaceable read and its result rows. The plugin keeps its
-- active collection, tabs and original selection throughout the search.
function ui.start_source(app, source, view, provider, query)
  source.view, source.provider = view, provider
  local function scope_id()
    local scope = provider.scope and provider.scope(app)
    return scope ~= nil and ui.key_id(scope) or nil
  end
  local field = ui.field{ value = query, placeholder = provider.placeholder or provider.title }
  source.field = field
  local more = {}
  local function id(item)
    if item == more then return more end
    -- Grouped items can share a backend ID across different sources.
    if view.groups and view.id_of then return view.id_of(item) end
    return (type(item) == "table" and item.id) or (view.id_of and view.id_of(item)) or item
  end
  local opts = { id_of = id, wheel_select = true, center_empty = true, empty = "No matches", more_item = more,
    open_on_click = view.open_on_click, whole_records = view.whole_records }
  local results
  if view.source_results then
    results = view:source_results(opts)
  elseif view.columns then
    opts.columns, opts.row_bold = view.columns, view.row_bold
    opts.sorted, opts.desc = view.sorted, view.desc
    results = ui.table(opts)
  elseif view.groups then
    opts.groups, opts.group_of, opts.format, opts.icons = view.groups, view.group_of, view.format, view.icons
    opts.hide_empty_groups = true
    if view.continuous then
      opts.continuous, opts.scrollbar, opts.group_gap = true, view.scrollbar, view.group_gap
      opts.preview, opts.preview_lines = view.preview, view.preview_lines
    end
    results = ui.grouped_list(opts)
  elseif provider.render or view.render then
    local render = provider.render or view.render_leaf or view.render
    opts.render = function(item, w, selected, height)
      if item == more then return ui.load_more_row(provider.more_label) end
      return render(item, w, selected, height, true)
    end
    results = ui.records(opts)
  else
    opts.format = view.format
    if not opts.format and provider.label and not view.draw_item then
      opts.format = function(item)
        if type(item) ~= "table" then return provider.label(item) end
        if item.label or item.name then return item end
        return ui.widget({ label = provider.label(item) }, item)
      end
    end
    opts.preview, opts.preview_lines = view.preview, view.preview_lines
    opts.draw_item = view.draw_item
    results = ui.list(opts)
  end
  source.results = results

  -- provider.fetch runs as a query of the page. An answer that comes while a
  -- dialog is open waits, so the rows never change under what it is about.
  local cancel_read = source.cancel_read
  function source:cancel_read()
    self.answer = nil
    ui.unobserve(app, self)
    cancel_read(self)
  end
  function source:reading()
    return self.pending_read ~= nil or self.answer ~= nil or ui.read_state(app, self) ~= nil
  end
  function source:take_answer()
    local answer = self.answer
    if not answer then return false end
    self.answer = nil
    return answer()
  end

  -- True once the view shows another folder, host or board than the one that the
  -- rows are from.
  function source:moved() return self.scope ~= scope_id() end

  -- answered: the rows are an answer to this question. Asking the same question
  -- again keeps them in use, also when it fails. Other text or another option
  -- that changes what is searched is a new question.
  function source:schedule(again)
    self:cancel_read()
    if self:moved() then again = false end
    self.matched, self.lost, self.chosen = nil, nil, nil
    self.revision, self.scope = (self.revision or 0) + 1, scope_id()
    self.message, self.retry_more = nil, false
    if not again or not self.answered then self.answered, self.ready, self.cursor = false, false, nil end
    self.due = field.value:find("%S") and os.clock() + (provider.rows and 0 or 0.25) or nil
    if not self.due then
      self.display = false
      results:set_items({})
    end
  end

  -- A list that its viewer holds completely is matched where it is, without a
  -- read of its own. provider.rows returns the same table until a row changes,
  -- nil while the list has nothing to show, and the reason of a failed refresh.
  function source:follow()
    local query_text = field.value
    if not query_text:find("%S") then return false end
    local rows, problem = provider.rows(app)
    if problem and rows and #rows == 0 then rows = nil end
    local last = self.matched
    if last and last.rows == rows and last.problem == problem then return false end
    self.matched, self.message = { rows = rows, problem = problem }, problem
    local again = last and self.ready
    -- Without rows the list itself says why.
    self.display, self.ready = rows ~= nil, rows ~= nil
    -- The chosen row is remembered while the list has nothing to show.
    local current = again and results:current()
    if current and self.lost == nil then self.chosen = id(current) end
    if not rows then
      results:set_items({})
      return true
    end
    results.match_query, results.empty = query_text, "No matches"
    results:set_items(ui.match_items(rows, query_text, provider.search_text or view.search_text or ui.item_label))
    if self.chosen == nil then
      if not again then results:select(1) end
      return true
    end
    -- Another row is where the chosen one was. Enter must not take it unseen.
    results:select_id(self.chosen)
    local now = results:current()
    self.lost = now and id(now) ~= self.chosen and id(now) or nil
    return true
  end

  -- The row as the list has it now, or nil when it is gone. Only looks, so that
  -- a palette or a frame may ask too.
  function source:present(item)
    if not provider.rows then return item end
    local wanted = id(item)
    if self.lost ~= nil and self.lost == wanted then return nil end
    for _, row in ipairs(provider.rows(app) or {}) do
      if id(row) == wanted then return row end
    end
  end

  -- True when the chosen row is gone. That is said once, for Enter, Copy or
  -- Send. After it the row that is selected now can be used.
  function source:refuse()
    local item = self:current()
    if not item or self:present(item) then return false end
    self:follow()
    self.lost, self.chosen = nil, nil
    app.edit_notice = provider.gone or "No longer in the list"
    return true
  end

  function source:load(append)
    self.due, self.retry_more = nil, false
    if provider.rows then return self:follow() end
    if self:moved() then return self:schedule() end
    local revision = self.revision
    local query_text = field.value
    local function done(items, err, cursor)
      if app.source ~= self or self.revision ~= revision then return false end
      self.display, self.message = true, err
      self.retry_more = err and (append or cursor ~= nil)
      if not items then
        self.message = err or "Search failed"
        if not append and not self.answered then
          results.empty = "Search failed"
          results:set_items({})
        end
        return true
      end
      local rows, at = {}, {}
      local current = results:current()
      local on_row = current ~= nil and current ~= more
      if append then
        for _, row in ipairs(results.items) do
          if row ~= more then rows[#rows + 1] = row at[id(row)] = #rows end
        end
      end
      local first = #rows + 1
      for _, row in ipairs(items) do
        local row_id = id(row)
        -- A later page can have a newer copy of a row that is here already, or
        -- the real one in place of one that was only known from before.
        if not at[row_id] then
          rows[#rows + 1] = row
          at[row_id] = #rows
        elseif at[row_id] < first then rows[at[row_id]] = row end
      end
      results.match_query = query_text
      local again = self.answered
      self.cursor, self.ready, self.answered = cursor, true, true
      if cursor then rows[#rows + 1] = more end
      results.empty = "No matches"
      results:set_items(rows)
      if append and rows[first] and not on_row then
        results:select_id(id(rows[first]))
      elseif not append and not again then
        results:select(1)
      end
      return true
    end
    local from = append and self.cursor or nil
    if not provider.fetch then return provider.run(self, query_text, from, done) end
    asked = asked + 1
    self.answer = nil
    ui.observe(app, self, { key = { "source search", asked }, keep = 0, stale = math.huge, fetch = function(exec)
      local answer, err = provider.fetch(exec, query_text, from)
      if type(answer) == "table" and type(answer.items) == "table" then return answer end
      return nil, err or "Search failed"
    end }, function(answer, state)
      -- One answer is all it needs. Nothing reads it again or keeps it.
      ui.unobserve(app, self)
      answer = answer or { problem = state.error }
      self.answer = function() return done(answer.items, answer.problem, answer.next) end
      if not app:covered() then self:take_answer() end
    end)
    return true
  end

  function source:current()
    local item = results:current()
    if self.ready and item ~= more and not self:moved() then return item end
  end
  function source:open_label()
    local item = self:current()
    if not item then return provider.more_label or "Load more" end
    return provider.open_label and provider.open_label(item) or "Open"
  end
  function source:selection_value()
    local item = self:current()
    item = item and self:present(item)
    if item then return (provider.copy or provider.label or ui.item_label)(item) end
  end
  function source:counter()
    if not self.ready then return "" end
    if results:current() == more then return "More" end
    local count = #results.items - (self.cursor and 1 or 0)
    return count > 0 and (results.index .. "/" .. count .. (self.cursor and "+" or "")) or "0/0"
  end
  function results:on_open(item)
    if not source.ready or source:moved() then return end
    if item == more then
      if not source:reading() then source:load(true) end
    else
      if source:refuse() then return end
      local _, err = provider.open(source:present(item), app)
      app.edit_notice = err or app.edit_notice
    end
  end
  function field:on_change() source:schedule() end
  source:schedule()
  if provider.rows then
    local handle = results.handle
    function results:handle(key, ...)
      if key ~= "open" then source.lost, source.chosen = nil, nil end
      return handle(self, key, ...)
    end
    ui.refetch(app)
  end
end

-- For provider.fetch: runs a command that prints {items, error, next_cursor} as
-- JSON. argv can also be a request of require("dot.backend"), a function(exec).
-- host is the Rex host of the viewer.
function ui.search_json(exec, argv, options, host)
  local result, err
  if type(argv) == "function" then result, err = argv(exec) else result, err = exec(argv, options) end
  if not result or not result.ok then
    return nil, err or (result and (result.stderr or ""):match("[^\r\n]+")) or "Search failed"
  end
  local ok, data = pcall((host or rex).json.decode, result.stdout)
  if not ok or type(data) ~= "table" then return nil, "Invalid search response" end
  if type(data.items) ~= "table" then return nil, data.error or "Invalid search response" end
  return { items = data.items, problem = data.error, next = data.next_cursor }
end

function ui.read_search_json(page, argv, options, done)
  local host = page.host or rex
  return page:read_async(argv, options, function(result, err)
    if not result or not result.ok then
      return done(nil, err or (result and (result.stderr or ""):match("[^\r\n]+")) or "Search failed")
    end
    local ok, data = pcall(host.json.decode, result.stdout)
    if not ok or type(data) ~= "table" then return done(nil, "Invalid search response") end
    if type(data.items) ~= "table" then return done(nil, data.error or "Invalid search response") end
    return done(data.items, data.error, data.next_cursor)
  end, true)
end
