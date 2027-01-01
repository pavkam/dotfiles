local ui = ...
local G = ui.glyphs
local function clamp(i, n) return math.max(1, math.min(i, n)) end

function ui.navigate(index, count, key, page)
  local step = math.max(1, page or 1)
  local moves = { up = -1, down = 1, page_up = -step, page_down = step, wheel_up = -3, wheel_down = 3 }
  if key == "first" then return 1 end
  if key == "last" then return math.max(1, count) end
  if moves[key] then return clamp(index + moves[key], count) end
end

function ui.viewport(top, index, count, height, follow)
  height = math.max(1, height)
  if follow ~= false then top = math.max(index - height + 1, math.min(top, index)) end
  return clamp(top, count - height + 1)
end

-- Reserve the first column even on clean rows. A leading badge must stay
-- outside the cursor, mark gutter and tree guides at every depth.
function ui.badge_cells(columns, badge)
  return badge and columns >= 10 and 2 or 0
end

-- One list row as a node: badge, cursor, mark, guide, icon and label at the
-- left, the detail at the right.
function ui.list_row(columns, item, selected, focus, marked, compact_marks, guide)
  local label = ui.item_label(item)
  local meta = type(item) == "table" and item or {}
  local parts = ui.badge_cells(columns, meta.badge) > 0 and { meta.badge, " " } or {}
  parts[#parts + 1] = { selected and G.prompt_chevron + "" or "  ", focus == false and "muted" or "focus" }
  if marked ~= nil then
    if compact_marks then parts[#parts + 1] = { marked and G.check + "" or "  ", "warning" }
    else parts[#parts + 1] = { marked and "[" .. G.check .. "] " or "[ ] ", marked and "success" or "muted" } end
  end
  if guide then parts[#parts + 1] = { guide, "muted" } end
  if meta.icon then parts[#parts + 1] = { meta.icon .. " ", meta.icon_style or "accent" } end
  parts[#parts + 1] = { label, compact_marks and marked and "warning" or meta.style or (selected and "selected" or "text") }
  for _, span in ipairs(meta.after or {}) do parts[#parts + 1] = span end
  local right, ink = meta.detail, meta.detail_style or (selected and "selected" or "muted")
  if right and type(right) ~= "table" then right = { { ui.text(right), ink } }
  elseif right then
    -- A span without a style has the one of the detail.
    local spans = {}
    for i, span in ipairs(right) do
      if type(span) ~= "table" then span = { span, ink }
      elseif not span[2] and not span.live then
        local styled = { span[1], ink }
        for name, value in pairs(span) do if type(name) == "string" then styled[name] = value end end
        span = styled
      end
      spans[i] = span
    end
    right = spans
  end
  local n = right and ui.measure(right) or 0
  local background = selected and (focus == false and "selection_inactive" or "selection") or nil
  if n == 0 or n + 7 > columns then return ui.label{ spans = parts, background = background } end
  -- detail_end pulls the detail in from the pane edge, next to the labels.
  local stop = meta.detail_end and math.max(n + 7, math.min(columns, meta.detail_end)) or columns
  return ui.cells{ gap = 1, background = background,
    { spans = parts, width = stop - n - 1 }, { spans = right, width = n } }
end

local function cell(col, item)
  if col.value then return col.value(item) end
  return item[col.key]
end

local function column_weight(col)
  if col.width then return 0 end
  return col.weight or (col.fit and 0 or 1)
end

-- Reserve the visible columns' minima, fit compact columns to their contents,
-- then distribute the remaining cells among the flexible columns.
local function measure_columns(view, width)
  local columns = view.columns
  local widths, weight, remaining = {}, 0, width
  for i, col in ipairs(columns) do
    local gap = i == 1 and 0 or (view.column_gap or 1)
    local n = col.width or col.min or 4
    if i > 1 and (remaining < n + gap or width + 2 < (col.min_columns or 0)) then break end
    widths[i] = math.min(n, remaining)
    remaining = remaining - widths[i] - gap
    weight = weight + column_weight(col)
  end
  for i, n in ipairs(widths) do
    local col = columns[i]
    if col.fit and remaining > 0 then
      local limit = math.min(col.fit, n + remaining)
      local want = ui.width(col.title or col.key or "") + (view.sorted == i and 1 or 0)
      for index, row in ipairs(view.rows) do
        if want >= limit or row.item == view.more_item then break end
        local value = cell(col, row.item)
        if col.format then value = col.format(value, row.item, limit, index == view.index) end
        want = math.max(want, type(value) == "table" and ui.measure(value) or ui.width(ui.text(value)))
      end
      local extra = math.max(0, math.min(want, limit) - n)
      widths[i], remaining = n + extra, remaining - extra
    end
  end
  for i, n in ipairs(widths) do
    local share = column_weight(columns[i])
    if share > 0 and weight > 0 then
      local extra = math.floor(remaining * share / weight)
      widths[i], weight, remaining = n + extra, weight - share, remaining - extra
    end
  end
  return widths
end

local function table_row(self, w, item, selected, focus)
  if item and item == self.more_item then
    return ui.list_row(w, { label = G.arrow_down .. "  Load more", style = "accent" }, selected, focus)
  end
  local header = item == nil
  local bold = not header and ui.resolve(self.row_bold, item, selected)
  local background = selected and (focus and "selection" or "selection_inactive") or nil
  local gap = self.column_gap or 1
  local used = math.min(2, w)
  local cells = ui.cells{ background = background, bold = bold,
    { text = selected and G.prompt_chevron + "" or "  ", style = focus and "focus" or "muted", width = used } }
  local row = cells
  for i, size in ipairs(self.widths) do
    local col = self.columns[i]
    if i > 1 and gap > 0 then
      cells[#cells + 1] = { width = gap }
      used = used + gap
    end
    local value, style, spans
    if header then
      value, style = col.title or col.key or "", "table_heading"
      if self.sorted == i then
        value = (self.desc and G.arrow_down or G.arrow_up) .. value
        style = "active"
      end
      self.hits[i] = { used + 1, used + size }
    else
      value = cell(col, item)
      style = ui.resolve(col.style, item, value, selected) or (selected and "selected" or "text")
      if col.format then
        value = col.format(value, item, size, selected)
        if type(value) == "table" then spans = value end
      end
    end
    local edit = self.cell_editor
    if selected and edit and edit.column == i then
      -- The field is a widget of its own, between the cells on both sides.
      edit.field.align = col.align
      cells.width = used
      cells = ui.cells{ background = background, bold = bold }
      row = ui.row{ height = 1, row, ui.row{ width = size, edit.field }, cells }
    else
      cells[#cells + 1] = { spans = spans, text = value, width = size, tail = col.tail,
        style = style, align = col.align }
    end
    used = used + size
  end
  return row
end

-- A record can start with table cells and continue with free-form lines.
-- Use the table's column sizing, gutter, clipping and selection background.
function ui.table_record(row, w, selected, focus)
  row.rows = { { item = row.item } }
  row.widths = measure_columns(row, math.max(0, w - 2))
  return table_row(row, w, row.item, selected, focus)
end

local view = { focusable = true }
-- Rex's Lua host sizes a table's array part to its largest integer key, so a
-- PID-keyed table can take gigabytes. Key per-row state by string instead.
local function key(id) return type(id) == "number" and tostring(id) or id end
ui.row_key = key
local function identity(self, item)
  if self.id_of then return assert(self.id_of(item), "Missing row ID") end
  if type(item) == "table" and item.id ~= nil then return item.id end
  return item
end

function view:selected_items()
  local result = {}
  for _, item in ipairs(self.items) do
    if self.marked[key(identity(self, item))] then result[#result + 1] = item end
  end
  return result
end

local function mark(self, row, checked)
  self.marked[key(row.id)] = checked or nil
  if self.on_toggle then self:on_toggle(row.item, checked) end
end

function view:toggle()
  local row = self.rows[self.index]
  if not row or not self.multiple then return false end
  self.mark_range = nil
  mark(self, row, not self:is_marked(row.id))
  if self.on_marks_changed then self:on_marks_changed() end
  return true
end

function view:is_marked(id) return self.marked[key(id)] == true end

-- Keyboard and pointer share one visible-row anchor. Only undo marks this
-- gesture added, so shrinking the range preserves individually marked files.
function view:extend_marks(index)
  if not self.range_select or not self.multiple or not self.rows[index] then return false end
  local range = self.mark_range or { anchor = self.index, added = {} }
  local first, last = math.min(index, range.anchor), math.max(index, range.anchor)
  local old_first, old_last = range.first or range.anchor, range.last or range.anchor - 1
  local function update(a, b, checked)
    for i = a, b do
      local row = self.rows[i]
      if (checked and not self:is_marked(row.id)) or (not checked and range.added[i]) then
        range.added[i] = checked or nil
        mark(self, row, checked)
      end
    end
  end
  -- Only visit the changed ends, even on a long Shift+arrow repeat.
  update(old_first, first - 1, false)
  update(last + 1, old_last, false)
  update(first, old_first - 1, true)
  update(old_last + 1, last, true)
  range.first, range.last = first, last
  self:select(index)
  self.mark_range = range
  if self.on_marks_changed then self:on_marks_changed() end
  return true
end

function view:current()
  local row = self.rows[self.index]
  if row then return row.item end
end
-- Only carry data across a rebuild. New rows may arrive asynchronously and
-- in another order, so prefer the row ID to a numeric cursor position.
function view:save_position()
  local row = self.rows[self.index]
  return { id = row and row.id, index = self.index, top = self.top, follow = self.follow,
    query = self.query, sorted = self.sorted, desc = self.desc }
end
function view:restore_position(position)
  if position.sorted and self.columns and self.columns[position.sorted] then
    self.sorted, self.desc = position.sorted, position.desc
  end
  self.pending_position = position
  if self.query ~= position.query then self:filter(position.query)
  elseif #self.items > 0 then self:quietly(self.set_items, self.items) end
end
function view:select_id(id)
  for i, row in ipairs(self.rows) do
    if row.id == id then
      self:select(i)
      return true
    end
  end
  return false
end
function view:counter() return (#self.rows == 0 and 0 or self.index) .. "/" .. #self.rows end
function view:select(index)
  self.mark_range, self.pending_position = nil, nil
  local old = self.index
  self.index, self.follow = clamp(index, #self.rows), true
  if self.index ~= old and self.on_change then self:on_change(self:current(), self.index) end
end

-- A list can be filled from several reads. group.loading, a value or a
-- function, says that the rows of this group are still on their way.
local function group_loading(group) return ui.resolve(group.loading, group) and true or false end

-- Partition after filtering, before restoring selection by ID. Headings never
-- enter the row model, so navigation and counters only see actual items.
local function group_rows(self)
  local buckets = {}
  for _, group in ipairs(self.groups) do buckets[group.id] = {} end
  for _, row in ipairs(self.rows) do
    local group = row.item == self.more_item and self.groups[#self.groups].id or self.group_of(row.item)
    local bucket = assert(buckets[group], "Unknown list group")
    bucket[#bucket + 1] = row
  end
  self.rows, self.sections, self.preview_hits = {}, {}, {}
  if self.continuous then self.lines, self.line_of, self.line_top, self.base_lines = {}, {}, 1, nil end
  for _, group in ipairs(self.groups) do
    local bucket = buckets[group.id]
    if #bucket > 0 or (self.query == "" and (group_loading(group)
        or not self.hide_empty_groups and not group.optional)) then
      self.sections[#self.sections + 1] = { group = group, start = #self.rows, count = #bucket }
      if self.continuous then
        if self.group_gap and #self.lines > 0 then self.lines[#self.lines + 1] = false end
        self.lines[#self.lines + 1] = group
        self.lines[#self.lines + 1] = false
        if #bucket == 0 and (group.empty or group_loading(group)) then
          self.lines[#self.lines + 1] = { empty_group = group }
        end
      end
      for _, row in ipairs(bucket) do
        self.rows[#self.rows + 1] = row
        if self.continuous then
          self.lines[#self.lines + 1] = #self.rows
          self.line_of[#self.rows] = #self.lines
        end
      end
    end
  end
end

-- Change highlight. Rows whose signature differs from the last refresh glow
-- and fade over ui.motion.glow, see motion.lua.
local function signature_of(self, item)
  if type(self.highlight_changes) == "function" then return self.highlight_changes(item) end
  if self.columns then
    local parts = {}
    for i, col in ipairs(self.columns) do parts[i] = ui.text(cell(col, item)) end
    return table.concat(parts, "\31")
  end
  if type(item) == "table" then return ui.item_label(item) .. "\31" .. ui.text(item.detail) end
  return tostring(item)
end

-- Remember every row seen, so folding, filtering or sorting never looks new.
local function note_changes(self, items)
  local seen, quiet = self.signatures, self.quiet or not ui.motion_enabled()
  -- The first rows a view receives are its baseline, even after an empty start.
  if seen and next(seen) == nil then seen = nil end
  local now = os.clock()
  self.changed_at, self.changed_ids = self.changed_at or {}, self.changed_ids or {}
  self.signatures = seen or {}
  for _, item in ipairs(items) do
    local id = identity(self, item)
    local k = key(id)
    local signature = signature_of(self, item)
    if seen and not quiet and seen[k] ~= signature then self.changed_at[k], self.changed_ids[k] = now, id end
    self.signatures[k] = signature
  end
end

-- Run a set_items without marking anything, for navigation and view changes.
function view:quietly(fn, ...)
  local was = self.quiet
  self.quiet = true
  local ok, err = pcall(fn, self, ...)
  self.quiet = was
  if not ok then error(err, 0) end
end

-- IDs of rows still glowing, for a "3 new" badge.
function view:changed_rows(now)
  now = now or os.clock()
  local ids = {}
  for k, at in pairs(self.changed_at or {}) do
    if now - at < ui.motion.glow then ids[#ids + 1] = self.changed_ids[k] end
  end
  return ids
end

local list_line -- defined with the drawing code below

function view:overlay(lines, now, box)
  local scroll = self.scroll
  if scroll then
    local t = (now - scroll.start) / ui.motion.fast
    if t >= 1 or self.top ~= scroll.to or not ui.motion_enabled() then
      self.scroll = nil
    else
      local top = math.floor(scroll.from + (scroll.to - scroll.from) * ui.ease.out_cubic(t) + 0.5)
      scroll.shown = top
      for k = 0, self.visible - 1 do
        local i, y = top + k, self.offset + k + 1
        if self.rows[i] then
          local row = self.columns
            and table_row(self, self.drawn_w, self.rows[i].item, i == self.index, self.drawn_focus)
            or list_line(self, i, self.drawn_w, self.drawn_focus)
          lines[y] = ui.compose(row, self.drawn_w, 1)[1]
        elseif lines[y] then
          lines[y] = ui.compose(ui.spacer{}, self.drawn_w, 1)[1]
        end
      end
      return true
    end
  end
  local changed = self.changed_at
  if not changed or next(changed) == nil then return false end
  local map, glow, active = self.line_rows or self.preview_hits, ui.motion.glow, false
  -- The glow changes colour only at its steps, so report when the next one is due
  -- and let the run loop sleep until then instead of drawing every frame.
  local codes, next_at = ui.glow_codes(), nil
  for line, i in pairs(map or {}) do
    local row = self.rows[i]
    local at = row and changed[key(row.id)]
    if at and now - at < glow and lines[line] then
      active = true
      local step = math.floor((now - at) / glow * #codes)
      local due = at + (step + 1) * glow / #codes
      if not next_at or due < next_at then next_at = due end
      -- The selected row keeps its selection colours.
      if i ~= self.index then ui.glow(lines, line, now - at) end
    end
  end
  for k, at in pairs(changed) do
    if now - at >= glow then changed[k], self.changed_ids[k] = nil, nil end
  end
  return active and next_at or false
end

-- Rebuild only when data, filter or sort changes. Leave the source array alone.
function view:set_items(items)
  self.mark_range = nil
  if self.constructed then self.received = true end
  if self.highlight_changes then
    if rawget(self, "overlay") == false then self.overlay = nil end
    note_changes(self, items)
  end
  local prior = self.rows[self.index]
  local keep = prior and prior.id
  local retained = {}
  self.items, self.rows = items, {}
  for i, item in ipairs(items) do
    local id = identity(self, item)
    if self.marked[key(id)] then retained[key(id)] = true end
    local match = true
    if self.query ~= "" then
      local text
      if self.search_text then
        text = self.search_text(item)
      elseif self.columns then
        local fields = {}
        for j, col in ipairs(self.columns) do
          fields[j] = ui.text(cell(col, item))
        end
        text = table.concat(fields, " ")
      else
        text = ui.item_label(item)
      end
      match = ui.text(text):lower():find(self.query:lower(), 1, true)
    end
    if match then self.rows[#self.rows + 1] = { item = item, id = id, order = i } end
  end
  self.marked = retained
  if self.group_of then group_rows(self) end
  if self.sorted then
    local col = self.columns[self.sorted]
    table.sort(self.rows, function(a, b)
      if a.item == self.more_item then return false end
      if b.item == self.more_item then return true end
      local x, y = cell(col, a.item), cell(col, b.item)
      -- Compare numeric and textual values in separate groups for a total order.
      local nx, ny = type(x) == "number", type(y) == "number"
      if nx ~= ny then
        if self.desc then return ny end
        return nx
      end
      if not nx then x, y = ui.text(x), ui.text(y) end
      if x == y then return a.order < b.order end
      if self.desc then return x > y end
      return x < y
    end)
  end
  -- A partial position waits for its row, as long as more rows are on their way.
  local position = self.pending_position
  local here = position and not position.partial
  for _, row in ipairs(position and self.rows or {}) do here = here or row.id == position.id end
  if here and #items > 0 then
    self.pending_position, keep = nil, position.id
    self.index, self.top, self.follow = position.index, position.top, position.follow
  end
  self.index = clamp(self.index, #self.rows)
  for i, row in ipairs(self.rows) do
    if row.id == keep then
      self.index = i
      break
    end
  end
  if not position then self.top = ui.viewport(self.top, self.index, #self.rows, self.visible or 1, self.follow) end
end
function view:filter(query)
  self.query, self.follow = ui.text(query), true
  self:quietly(self.set_items, self.items)
end
function view:sort(i, desc)
  if not self.columns[i] or self.columns[i].sortable == false then return false end
  if desc == nil then desc = self.sorted == i and not self.desc end
  self.sorted, self.desc, self.follow = i, desc, true
  self:quietly(self.set_items, self.items)
  return true
end
local function preview_lines(text, width, limit)
  local lines = {}
  for line in (text or ""):gmatch("[^\r\n]+") do
    local first = line:find("%S")
    if first then
      -- Limit work on large pasted paragraphs. One extra row signals overflow.
      local sample = ui.fit_head(line:sub(first), (width + 1) * (limit + 1))
      for _, part in ipairs(ui.wrap_words(sample, width)) do
        if #lines == limit then
          lines[limit] = ui.fit_head(lines[limit] .. "…", width)
          return lines
        end
        lines[#lines + 1] = part
      end
    end
  end
  return lines
end

-- Scroll by item, but fit the viewport and map clicks by terminal row.
local function layout_previews(self, w, h)
  local width = w - 4
  local limit = math.min(self.preview_lines or 2, h - 1)
  if width < 4 or limit < 1 or #self.rows == 0 then return end
  local function preview(i)
    local row = self.rows[i]
    if row.item == self.more_item then return {} end
    if row.width ~= width or row.limit ~= limit then
      row.preview = preview_lines(self.preview(row.item, i), width, limit)
      row.width, row.limit = width, limit
    end
    return row.preview
  end
  local function page_start(last)
    local used = 0
    for i = last, 1, -1 do
      used = used + 1 + #preview(i)
      if used > h then return i + 1 end
    end
    return 1
  end
  self.top = math.min(self.top, page_start(#self.rows))
  if self.follow ~= false then
    self.top = math.max(page_start(self.index), math.min(self.top, self.index))
  end
  return preview
end

-- An empty state is a string, { title, short, hint, key, actions, art }, or a
-- function(view, query) returning either. A filter with no hits always names
-- the query and offers Esc to clear it.
function ui.empty_state(spec, query, view)
  query = query or ""
  if type(spec) == "function" then spec = spec(view, query)
  elseif query ~= "" then spec = nil end
  if query ~= "" and not spec then
    local shown = ui.fit_head(query:gsub("%s+", " "), 24)
    spec = { title = "No matches for “" .. shown .. "”", short = "No matches" }
  end
  if type(spec) ~= "table" then spec = { title = spec or "No items" } end
  local state = { title = spec.title or spec.text or "No items", short = spec.short, art = spec.art, actions = {} }
  if spec.hint then state.actions[1] = { spec.key, spec.hint } end
  for _, action in ipairs(spec.actions or {}) do state.actions[#state.actions + 1] = action end
  if query ~= "" then
    local has_clear
    for _, action in ipairs(state.actions) do has_clear = has_clear or action[1] == "Esc" end
    if not has_clear then state.actions[#state.actions + 1] = { "Esc", "Clear filter" } end
  end
  return state
end

-- The next-step line: keys in the key role, labels muted, joined by dots.
-- Actions that don't fit are left off rather than clipped mid-word.
function ui.empty_actions(actions, w)
  local spans, used = {}, 0
  for _, action in ipairs(actions) do
    local key, label = action[1] and ui.key_label(action[1]), action[2]
    local size = (key and ui.width(key) + 1 or 0) + ui.width(label) + (used > 0 and 3 or 0)
    if used + size > w then break end
    if used > 0 then spans[#spans + 1] = { " " .. G.sep:pad(), "muted" } end
    if key then spans[#spans + 1] = { key .. " ", ui.theme.key and "key" or "accent" } end
    spans[#spans + 1] = { label, "muted" }
    used = used + size
  end
  return spans, used
end

-- The message of an empty view. One placement everywhere: centred in the body,
-- or on the first row of a shallow body (4 rows or fewer). center = false keeps
-- it on the first row, true centres it even then.
function ui.empty_message(state, w, h, indent, center)
  indent = indent or ""
  local hint = #state.actions > 0 and h >= 2 and ui.empty_actions(state.actions, w - #indent) or {}
  if (center == false or (h <= 4 and not center)) and not state.art then
    local text = state.short and ui.width(state.title) > w - #indent and state.short or state.title
    local rows = ui.column{ ui.label{ spans = { indent, { text, "muted" } } } }
    if #hint > 0 then
      table.insert(hint, 1, indent)
      rows[2] = ui.label{ spans = hint }
    end
    return rows
  end
  local text = state.short and ui.width(state.title) > w and state.short or state.title
  local art = state.art
  if art and #art > 0 and h >= #art + 3 then
    for _, row in ipairs(art) do
      if ui.width(row) > w then art = nil break end
    end
  else
    art = nil
  end
  local height = (art and #art + 2 or 1) + (#hint > 0 and 1 or 0)
  -- Keep the title on the middle row; the next step hangs below it.
  local pad = art and math.ceil((h - height) / 2) or math.min(math.ceil((h - 1) / 2), h - height)
  local rows = ui.column{ ui.spacer{ height = math.max(0, pad) },
    ui.label{ text = { text, "muted" }, align = "center" } }
  if #hint > 0 then rows[#rows + 1] = ui.label{ spans = hint, align = "center" } end
  if not art then return rows end
  rows[#rows + 1] = ui.spacer{ height = 1 }
  for _, row in ipairs(art) do rows[#rows + 1] = ui.label{ text = { row, "accent" }, align = "center" } end
  return rows
end

-- Only a first read shows "Loading…"; a refresh keeps what the view already showed.
function view:first_load()
  if #self.rows > 0 then return false end
  for _, group in ipairs(self.groups or {}) do if group_loading(group) then return true end end
  return not self.received and (self.loading or self.page_loading) and true or false
end

function view:empty_rows(w, h, indent)
  return ui.empty_message(ui.empty_state(self.empty, self.query, self), w, h, indent, self.center_empty)
end

function list_line(self, i, w, focus)
  local row = self.rows[i]
  if self.draw_item and row.item ~= self.more_item then
    local node, mark_x = self.draw_item(row.item, w, i == self.index, focus, self.match_query or self.query)
    row.mark_x = mark_x
    return ui.content(node or {}, { height = 1 })
  end
  local label = row.item == self.more_item and { label = G.arrow_down .. "  Load more", style = "accent" }
    or self.format and self.format(row.item, i) or row.item
  local marked
  if self.multiple then
    marked = self.marked[key(row.id)] == true
    row.mark_x = 3 + ui.badge_cells(w, type(label) == "table" and label.badge)
  end
  return ui.list_row(w, label, i == self.index, focus, marked, self.compact_marks)
end

-- A list and its scrollbar share one viewport, measured in display lines.
-- For a continuous grouped list, headings occupy lines but never receive focus.
local function scrollbar(self, w, h, top, count)
  self.bar = nil
  if not self.scrollbar or count <= h or h < 2 or w < 3 then return w end
  local size = math.max(1, math.min(h - 1, math.floor(h * h / count + 0.5)))
  local first = 1 + math.floor((top - 1) * (h - size) / (count - h) + 0.5)
  self.bar = { x = w, height = h, count = count, size = size, first = first, last = first + size - 1 }
  return w - 2 -- Leave one blank cell between the content and the track.
end

-- Rows with their track and thumb beside them, one blank cell apart.
local function beside(self, rows)
  local bar = self.bar
  if not bar then return rows end
  local function track(height) return ui.fill{ glyph = "│", style = "muted", height = height } end
  return ui.row{ rows, ui.spacer{ width = 1 }, ui.column{ width = 1, track(bar.first - 1),
    ui.fill{ glyph = "█", style = "accent", height = bar.size }, track(bar.height - bar.last) } }
end

local function press_bar(self, y)
  local bar = self.bar
  local hit = y >= bar.first and y <= bar.last
  local offset = hit and y - bar.first or math.floor(bar.size / 2)
  local function move(view, row)
    local current = view.bar
    if not current then return false end
    local travel = current.height - current.size
    local ratio = math.max(0, math.min(1, (row - offset - 1) / travel))
    local top = 1 + math.floor(ratio * (current.count - current.height) + 0.5)
    local bottom = top + current.height - 1
    if view.continuous then
      local selected = view.line_of[view.index]
      if not selected then view.line_top = top return true end
      local pos = math.max(top, math.min(bottom, selected))
      -- A scrollbar move can land on both a spacer and a heading.
      local step = pos == top and 1 or -1
      while view.lines[pos] ~= nil and type(view.lines[pos]) ~= "number" do pos = pos + step end
      if not view.lines[pos] then return false end
      view:select(view.lines[pos])
      view.line_top = top
    else
      if view.select then view:select(math.max(top, math.min(bottom, view.index))) end
      view.top = top
    end
    return true
  end
  if not hit then move(self, y) end
  return true, nil, move
end

-- Read-only views share the same thumb and track, without selecting a row.
ui.scrollbar = { layout = scrollbar, beside = beside, press = press_bar }

function view:build(w, h, focus)
  local rows = ui.column{}
  local edit = self.cell_editor
  if edit then edit.x, edit.y = nil, nil end
  if self.columns then
    self.widths, self.hits = measure_columns(self, math.max(0, w - 2)), {}
    if h >= 2 then rows[1] = table_row(self, w, nil, false, focus) end
  end
  self.offset = #rows
  self.visible = math.max(0, h - self.offset)
  local preview = self.preview and not self.columns and layout_previews(self, w, h)
  self.preview_hits = preview and {} or nil
  if not preview then self.top = ui.viewport(self.top, self.index, #self.rows, self.visible, self.follow) end
  if not self.columns and not preview then w = scrollbar(self, w, h, self.top, #self.rows) end
  local from = self.scroll_from
  self.scroll_from = nil
  if from and not self.bar and not preview and math.abs(from - self.top) > 1 and ui.motion_enabled() then
    self.scroll = { from = from, to = self.top, start = os.clock() }
  elseif from then
    self.scroll = nil
  end
  self.drawn_w, self.drawn_focus = w, focus
  local loading = self.visible > 0 and self:first_load()
  -- Scroll easing runs as an overlay, so opted-out views join the layer only then.
  local moving = self.scroll
  if moving and rawget(self, "overlay") == false then self.overlay, self.overlay_borrowed = nil, true
  elseif not moving and self.overlay_borrowed then self.overlay, self.overlay_borrowed = false, nil end
  if loading then
    rows[#rows + 1] = ui.loading_label(self.loading_label)
  elseif #self.rows == 0 and self.visible > 0 then
    rows[#rows + 1] = self:empty_rows(w, self.visible)
  end
  self.line_rows = {}
  for i = self.top, math.min(#self.rows, self.top + self.visible - 1) do
    if #rows >= h then break end
    if self.columns then
      rows[#rows + 1] = table_row(self, w, self.rows[i].item, i == self.index, focus)
      self.line_rows[#rows] = i
    else
      rows[#rows + 1] = list_line(self, i, w, focus)
      self.line_rows[#rows] = i
      if preview then
        self.preview_hits[#rows] = i
        local parts = preview(i)
        local count = math.min(#parts, h - #rows)
        for n = 1, count do
          rows[#rows + 1] = ui.label{ spans = { "    ", { parts[n], "muted" } } }
          self.preview_hits[#rows] = i
        end
        if count == #parts then self.visible = i - self.top + 1 end
      end
    end
  end
  return beside(self, rows), edit and edit.field
end

-- The cell editor takes the pointer over the cell that it was drawn in.
function view:placed(boxes)
  local edit = self.cell_editor
  for _, box in ipairs(edit and boxes or {}) do
    if box.node == edit.field then edit.x, edit.y, edit.width = box.x, box.y, box.w end
  end
end

function view:edit_cell(column, field)
  if field then
    assert(self.columns[column] and self:current() and field.single_line)
    self.cell_editor = { column = column, field = field }
    self.selection = function() return field:selection() end
    self.follow, self.draggable = true, true
  else
    self.cell_editor, self.selection, self.draggable = nil, nil, nil
  end
end

local jumps = { page_up = true, page_down = true, first = true, last = true, wheel_up = true, wheel_down = true }
-- Clicks and motion must hit the same logical record, even on a continuation
-- line, during a scroll, or in a multi-column grouped list.
function view:row_at(y, x)
  if self.bar and x >= self.bar.x - 1 then return end
  if self.preview_cols then
    for _, col in ipairs(self.preview_cols) do
      if x >= col.x and x < col.x + col.w then return col.hits[y] end
    end
  elseif self.preview_hits then return self.preview_hits[y]
  elseif self.offset and y > self.offset and y <= self.offset + self.visible then
    return (self.scroll and self.scroll.shown or self.top) + y - self.offset - 1
  end
end

function view:drag_to(y, x)
  local index = self:row_at(y, x)
  if not index or not self.rows[index] or index == self.index then return false end
  if self.range_select then return self:extend_marks(index) end
  self:select(index)
  return true
end

function view:handle(key, y, x, click)
  click = click or ui.item_click(self, key)
  if self.disabled then return false end
  -- Page and wheel jumps ease the viewport; the selection lands at once.
  if jumps[key] then self.scroll_from = self.top end
  local edit = self.cell_editor
  if edit then
    if key == "click" or key == "drag" then
      if not edit.x then return false end
      if key == "click" and (y ~= edit.y or x < edit.x or x >= edit.x + edit.width) then return false end
      return edit.field:handle(key, 1, x - edit.x + 1)
    end
    return edit.field:handle(key, y, x)
  end
  if key == "drag" then return self:drag_to(y, x) end
  if key == "click" and self.bar and x == self.bar.x then return press_bar(self, y) end
  if self.multiple and key == "text" and y == " " then return self:toggle() end
  if self.columns and (key == "sort_next" or key == "sort_reverse"
    or key == "text" and (y == "s" or y == "S")) then
    if (key == "sort_reverse" or y == "S") and self.sorted then return self:sort(self.sorted) end
    for step = 1, #self.columns do
      local i = ((self.sorted or 0) + step - 1) % #self.columns + 1
      if self.columns[i].sortable ~= false then return self:sort(i, false) end
    end
  end
  if key == "click" or key == "shift_click" then
    if y == 1 and self.offset == 1 then
      if key == "shift_click" then return false end
      for i, hit in ipairs(self.hits) do
        if x >= hit[1] and x <= hit[2] then return self:sort(i) end
      end
      return false
    end
    local index = self:row_at(y, x)
    local row = index and self.rows[index]
    if not row then return false end
    if key == "shift_click" then return self:extend_marks(index) end
    self:select(index)
    if self.multiple then
      local start = row.mark_x or 3
      if x >= start and x < start + (self.compact_marks and 2 or 3) then return self:toggle() end
    end
    if self.on_row_click and self:on_row_click(row.item, y, x) then return true end
    return click(self, row.id)
  elseif not self.wheel_select and (key == "wheel_up" or key == "wheel_down") then
    self.top = ui.navigate(self.top, #self.rows, key)
    self.follow = false
    return true
  end
  if self.range_select and key then
    local move = key:match("^select_(.+)$")
    local target = move and ui.navigate(self.index, #self.rows, move, self.visible)
    if target then return self:extend_marks(target) end
  end
  local index = ui.navigate(self.index, #self.rows, key, self.visible)
  if index then
    self:select(index)
    return true
  end
  if key == "open" and self.rows[self.index] and self.on_open then
    self:on_open(self:current(), self.index)
    return true
  end
  return false
end

function ui.list(opts)
  ui.component(opts, view)
  -- Only views that highlight changes take part in the animation layer.
  if not opts.highlight_changes then opts.overlay = false end
  opts.marked = {}
  opts.rows, opts.index, opts.top, opts.query = {}, opts.index or 1, 1, opts.query or ""
  opts:set_items(opts.items or {})
  -- Items given up front count as received; later set_items calls always do.
  opts.received, opts.constructed = opts.items ~= nil and #opts.items > 0 or nil, true
  opts.top = 1
  return opts
end

-- Each group needs a heading and one item, plus a gap between groups.
-- Distribute extra lines evenly, returning unused space from short groups.
local function group_layout(sections, index, h)
  local active = sections[#sections]
  for _, section in ipairs(sections) do
    if index > section.start and index <= section.start + section.count then active = section end
    section.height = 2
  end
  local spare = h - (3 * #sections - 1)
  if spare < 0 then
    active.height = h
    return { active }
  end
  -- Share the spare rows in proportion to what each group still wants (a
  -- blank under its heading, then its rows); rounding rows go to the largest
  -- remainders. Moving the selection never reshapes the layout.
  local wants, total = {}, 0
  for i, section in ipairs(sections) do
    wants[i] = math.max(1, section.count)
    total = total + wants[i]
  end
  if spare >= total then
    for i, section in ipairs(sections) do section.height = 2 + wants[i] end
    return sections
  end
  local order, given = {}, 0
  for i, section in ipairs(sections) do
    local share = spare * wants[i] / total
    local whole = math.min(wants[i], math.floor(share))
    section.height, given = 2 + whole, given + whole
    order[#order + 1] = { i = i, rest = share - whole }
  end
  table.sort(order, function(a, b)
    if a.rest ~= b.rest then return a.rest > b.rest end
    return a.i < b.i
  end)
  local left = spare - given
  while left > 0 do
    local before = left
    for _, entry in ipairs(order) do
      local section = sections[entry.i]
      if left > 0 and section.height < 2 + wants[entry.i] then
        section.height, left = section.height + 1, left - 1
      end
    end
    if left == before then break end
  end
  return sections
end

local function group_empty(self, group, w)
  if group_loading(group) then return ui.loading_label(self.loading_label) end
  local state = ui.empty_state(group.empty, "", self)
  local row = { "  ", { state.title, "muted" } }
  local spans = ui.empty_actions(state.actions, w - 5 - ui.width(state.title))
  if #spans > 0 then
    row[#row + 1] = { " " .. G.sep:pad(), "muted" }
    for _, span in ipairs(spans) do row[#row + 1] = span end
  end
  return ui.label{ spans = row }
end

-- Map each preview line to its parent item. Keep the unwrapped stream so a
-- resize or a preview toggle only rebuilds the line map, never the selection.
local function group_previews(self, w, h)
  local limit = self.preview and math.min(self.preview_lines or 2, h - 1) or 0
  local width = w - 4
  if width < 4 then limit = 0 end
  local compact = h <= ui.section_height
  if not self.base_lines and limit == 0 and not compact then return end
  self.base_lines = self.base_lines or self.lines
  local lines = {}
  for i, index in ipairs(self.base_lines) do
    -- A two-row viewport fits a heading and a command. Keep the full
    -- stream for the next resize and calculate hits on the visible rows.
    if not (compact and index == false and type(self.base_lines[i - 1]) == "table") then
      lines[#lines + 1] = index
    end
    if type(index) == "number" then
      local row = self.rows[index]
      self.line_of[index] = #lines
      if limit > 0 and row.item ~= self.more_item then
        row.preview = preview_lines(self.preview(row.item, index), width, limit)
        for _ = 1, #row.preview do lines[#lines + 1] = index end
      end
    end
  end
  self.lines = lines
end

-- Render one uninterrupted stream of headings and items. Row indices stay
-- independent of headings, so arrows, filtering and Tab all share selection.
local function continuous_rows(self, w, h, focus)
  local lines = ui.column{}
  if not self.base_lines or self.wrap_width ~= w or self.wrap_height ~= h or self.wrap_preview ~= self.preview then
    self.wrap_width, self.wrap_height, self.wrap_preview = w, h, self.preview
    group_previews(self, w, h)
    if self.scrollbar and #self.lines > h then group_previews(self, w - 2, h) end
  end
  local index = self.line_of[self.index]
  local top = ui.viewport(self.line_top, index or 1, #self.lines, h, index ~= nil)
  if index and self.preview then
    -- Bring the selected body into view too. At the end, reveal any
    -- trailing empty section if it fits alongside the selected note.
    local last = index
    while self.lines[last + 1] == self.index do last = last + 1 end
    if self.index == #self.rows and #self.lines - index < h then last = #self.lines end
    top = math.max(top, last - h + 1)
  end
  -- Reveal the heading when navigating up to a group. A dragged thumb
  -- owns its exact top line, even if it lands just below a heading.
  local heading = top - math.min(h - 1, ui.section_height)
  if index == top and top < self.line_top and type(self.lines[heading]) == "table" then
    top = heading
  end
  self.line_top = top
  w = scrollbar(self, w, h, top, #self.lines)
  for i = top, math.min(top + h - 1, #self.lines) do
    local row = self.lines[i]
    if row == false then
      lines[#lines + 1] = ui.spacer{ height = 1 }
    elseif type(row) == "table" then
      if row.empty_group then
        lines[#lines + 1] = group_empty(self, row.empty_group, w)
      else
        lines[#lines + 1] = ui.heading{ title = ui.resolve(row.title, row, w),
          inset = w > 1 and not row.icon and " " or "", icon = self.icons ~= false and row.icon or nil,
          detail = row.detail, detail_style = row.detail_style }
      end
    elseif self.line_of[row] ~= i then
      lines[#lines + 1] = ui.label{ spans = { "    ", { self.rows[row].preview[i - self.line_of[row]], "muted" } } }
      self.preview_hits[#lines] = row
    else
      lines[#lines + 1] = list_line(self, row, w, focus)
      self.preview_hits[#lines] = row
      self.visible = self.visible + 1
    end
  end
  return beside(self, lines)
end

-- Draw one group: heading, optional blank, then its rows or its empty message.
local function section_rows(self, section, w, height, focus, lines, hits)
  local group = section.group
  local capacity = math.max(1, height - ui.section_height)
  local selected = self.index - section.start
  local active = selected >= 1 and selected <= section.count
  local top, last
  if section.count > 0 then
    if active then self.visible = capacity end
    top = ui.viewport(self.group_tops[group.id], selected, section.count, capacity, active)
    self.group_tops[group.id] = top
    last = math.min(section.count, top + capacity - 1)
  end
  if height >= 2 then
    -- A group that cannot show every row says how many are out of view, on
    -- its heading, so the cue costs no row and the window follows the selection.
    local hidden = top and section.count - (last - top + 1) or 0
    ui.add_heading(lines, { title = group.title,
      inset = w > 1 and " " or "", icon = self.icons ~= false and group.icon or nil,
      detail = hidden > 0 and ("+" .. hidden .. " more") or nil,
    }, height - capacity)
  end
  if section.count == 0 then
    lines[#lines + 1] = group_empty(self, group, w)
    return
  end
  for i = top, last do
    local index = section.start + i
    lines[#lines + 1] = list_line(self, index, w, focus)
    hits[#lines] = index
  end
end

local function grouped_tree(self, w, h, focus)
  self.preview_hits, self.preview_cols, self.visible, self.bar = {}, nil, 0, nil
  if #self.sections == 0 then
    -- Groups without rows can be hidden, so there may be none to carry the label.
    if h > 0 and self:first_load() then return ui.column{ ui.loading_label(self.loading_label) } end
    return self:empty_rows(w, h)
  end
  if self.continuous then return continuous_rows(self, w, h, focus) end
  -- Wide panes: one column per group, side by side, when group_columns cells fit them.
  local n = #self.sections
  if self.group_columns and w >= self.group_columns and n >= 2 and n <= (self.max_group_columns or 3) and h >= 3 then
    local gap = 2
    local cw = math.floor((w - gap * (n - 1)) / n)
    local columns, x = ui.row{ gap = gap }, 1
    self.preview_hits = nil
    self.preview_cols = {}
    for i, section in ipairs(self.sections) do
      local width = i == n and w - (x - 1) or cw
      local hits = {}
      columns[i] = ui.column{ width = width }
      section_rows(self, section, width, h, focus, columns[i], hits)
      self.preview_cols[i] = { x = x, w = width, hits = hits }
      x = x + width + gap
    end
    return columns
  end
  local lines = ui.column{}
  for index, section in ipairs(group_layout(self.sections, self.index, h)) do
    if index > 1 then lines[#lines + 1] = ui.spacer{ height = 1 } end
    section_rows(self, section, w, section.height, focus, lines, self.preview_hits)
  end
  return lines
end

function ui.grouped_list(opts)
  assert(opts.groups and #opts.groups > 0 and opts.group_of, "A grouped list needs groups and group_of")
  assert(not opts.columns and (not opts.preview or opts.continuous), "Grouped previews require a continuous list")
  opts.group_tops = {}
  for _, group in ipairs(opts.groups) do
    assert(group.id and group.title and not opts.group_tops[group.id], "Each group needs a unique ID and a title")
    opts.group_tops[group.id] = 1
  end
  opts.build, opts.wheel_select = grouped_tree, true
  return ui.list(opts)
end

function ui.table(opts)
  assert(not opts.multiple, "Use ui.list for multiple selection")
  assert(opts.columns and #opts.columns > 0, "A table needs columns")
  for i, col in ipairs(opts.columns) do
    local align = col.align
    assert(align == nil or align == "left" or align == "center" or align == "right",
      "Column " .. i .. " alignment must be left, center or right")
    if col.fit then
      assert(not col.width and type(col.fit) == "number" and col.fit % 1 == 0 and col.fit >= (col.min or 4),
        "Column " .. i .. " fit must be a cell limit at least as large as its minimum, without a fixed width")
    end
  end
  return ui.list(opts)
end
