local ui = ...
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

function ui.list_row(columns, item, selected, focus, marked)
  local label = ui.item_label(item)
  local meta = type(item) == "table" and item or {}
  local parts = { { selected and "❯ " or "  ", focus == false and "muted" or "focus" } }
  if marked ~= nil then parts[#parts + 1] = { marked and "[✓] " or "[ ] ", marked and "success" or "muted" } end
  if meta.icon then parts[#parts + 1] = { meta.icon .. " ", meta.icon_style or "accent" } end
  parts[#parts + 1] = { label, meta.style or (selected and "selected" or "text") }
  local right = meta.detail and ui.text(meta.detail) or ""
  local n = ui.width(right)
  local background = selected and "selection" or nil
  if n > 0 and n + 7 <= columns then
    return ui.line(columns - n - 1, parts, { background = background })
      .. ui.line(1, {}, { background = background })
      .. ui.line(
        n,
        { { right, meta.detail_style or (selected and "selected" or "muted") } },
        { background = background }
      )
  end
  return ui.line(columns, parts, { background = background })
end

-- Allocate minimum widths first. Trailing columns disappear before the primary one.
local function measure_columns(columns, width)
  local widths, weight, remaining = {}, 0, width
  for i, col in ipairs(columns) do
    local gap = i == 1 and 0 or 1
    local n = col.width or col.min or 4
    if i > 1 and (remaining < n + gap or width + 2 < (col.min_columns or 0)) then break end
    widths[i] = math.min(n, remaining)
    remaining = remaining - widths[i] - gap
    if not col.width then weight = weight + (col.weight or 1) end
  end
  for i, n in ipairs(widths) do
    local col = columns[i]
    if not col.width and weight > 0 then
      local share = col.weight or 1
      local extra = math.floor(remaining * share / weight)
      widths[i], weight, remaining = n + extra, weight - share, remaining - extra
    end
  end
  return widths
end

local function cell(col, item)
  if col.value then return col.value(item) end
  return item[col.key]
end

local function table_row(self, w, item, selected, focus)
  local header = item == nil
  local background = selected and "selection" or nil
  local lines, used = {}, math.min(2, w)
  lines[1] = ui.line(
    used,
    { { selected and "❯ " or "  ", focus and "focus" or "muted" } },
    { background = background }
  )
  for i, size in ipairs(self.widths) do
    local col = self.columns[i]
    if i > 1 then
      lines[#lines + 1] = ui.line(1, {}, { background = background })
      used = used + 1
    end
    local value, style
    if header then
      value, style = col.title or col.key or "", "heading"
      if self.sorted == i then
        value = (self.desc and "↓" or "↑") .. value
        style = "active"
      end
      self.hits[i] = { used + 1, used + size }
    else
      value = cell(col, item)
      style = ui.resolve(col.style, item, value, selected) or (selected and "selected" or "text")
      if col.format then value = col.format(value, item, size) end
    end
    if col.tail then value = ui.fit_tail(ui.text(value), size) end
    lines[#lines + 1] = ui.line(size, { { value, style } }, { align = col.align, background = background })
    used = used + size
  end
  lines[#lines + 1] = ui.line(w - used, {}, { background = background })
  return table.concat(lines)
end

local view = { focusable = true }
local function identity(self, item)
  if self.id_of then return assert(self.id_of(item), "Missing row ID") end
  if type(item) == "table" and item.id ~= nil then return item.id end
  return item
end

function view:selected_items()
  local result = {}
  for _, item in ipairs(self.items) do
    if self.marked[identity(self, item)] then result[#result + 1] = item end
  end
  return result
end

function view:toggle()
  local row = self.rows[self.index]
  if not row or not self.multiple then return false end
  if self.marked[row.id] then
    self.marked[row.id] = nil
  else
    self.marked[row.id] = true
  end
  if self.on_toggle then self:on_toggle(row.item, self.marked[row.id] == true) end
  return true
end

function view:current()
  local row = self.rows[self.index]
  if row then return row.item end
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
  local old = self.index
  self.index, self.follow = clamp(index, #self.rows), true
  if self.index ~= old and self.on_change then self:on_change(self:current(), self.index) end
end

-- Rebuild only when data, filter or sort changes. Leave the source array alone.
function view:set_items(items)
  local prior = self.rows[self.index]
  local keep = prior and prior.id
  local retained = {}
  self.items, self.rows = items, {}
  for i, item in ipairs(items) do
    local id = identity(self, item)
    if self.marked[id] then retained[id] = true end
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
  if self.sorted then
    local col = self.columns[self.sorted]
    table.sort(self.rows, function(a, b)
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
  self.index = clamp(self.index, #self.rows)
  for i, row in ipairs(self.rows) do
    if row.id == keep then
      self.index = i
      break
    end
  end
  self.top = ui.viewport(self.top, self.index, #self.rows, self.visible or 1, self.follow)
end
function view:filter(query)
  self.query, self.follow = ui.text(query), true
  self:set_items(self.items)
end
function view:sort(i, desc)
  if not self.columns[i] or self.columns[i].sortable == false then return false end
  if desc == nil then desc = self.sorted == i and not self.desc end
  self.sorted, self.desc, self.follow = i, desc, true
  self:set_items(self.items)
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

function view:draw(w, h, focus)
  local lines = {}
  if self.columns then
    self.widths, self.hits = measure_columns(self.columns, math.max(0, w - 2)), {}
    if h >= 2 then lines[1] = table_row(self, w, nil, false, focus) end
  end
  self.offset = #lines
  self.visible = math.max(0, h - self.offset)
  local preview = self.preview and not self.columns and layout_previews(self, w, h)
  self.preview_hits = preview and {} or nil
  if not preview then self.top = ui.viewport(self.top, self.index, #self.rows, self.visible, self.follow) end
  if #self.rows == 0 and self.visible > 0 then
    lines[#lines + 1] = ui.line(w, { { self.query ~= "" and "No matches" or self.empty or "No items", "muted" } })
  end
  for i = self.top, math.min(#self.rows, self.top + self.visible - 1) do
    if #lines >= h then break end
    local item, selected = self.rows[i].item, i == self.index
    if self.columns then
      lines[#lines + 1] = table_row(self, w, item, selected, focus)
    else
      local label = self.format and self.format(item, i) or item
      local marked
      if self.multiple then marked = self.marked[self.rows[i].id] == true end
      lines[#lines + 1] = ui.list_row(w, label, selected, focus, marked)
      if preview then
        self.preview_hits[#lines] = i
        local parts = preview(i)
        local count = math.min(#parts, h - #lines)
        for n = 1, count do
          lines[#lines + 1] = ui.line(w, { "    ", { parts[n], "muted" } })
          self.preview_hits[#lines] = i
        end
        if count == #parts then self.visible = i - self.top + 1 end
      end
    end
  end
  return lines
end
function view:handle(key, y, x)
  if self.disabled then return false end
  if self.multiple and key == "text" and y == " " then return self:toggle() end
  if self.columns and key == "text" and (y == "s" or y == "S") then
    if y == "S" and self.sorted then return self:sort(self.sorted) end
    for step = 1, #self.columns do
      local i = ((self.sorted or 0) + step - 1) % #self.columns + 1
      if self.columns[i].sortable ~= false then return self:sort(i, false) end
    end
  end
  if key == "click" then
    if y == 1 and self.offset == 1 then
      for i, hit in ipairs(self.hits) do
        if x >= hit[1] and x <= hit[2] then return self:sort(i) end
      end
      return false
    end
    local index = self.top + y - self.offset - 1
    if self.preview_hits then index = self.preview_hits[y] end
    if not index or not self.rows[index] then return false end
    self:select(index)
    if self.multiple and x >= 3 and x <= 5 then return self:toggle() end
    if not self.open_on_click then return true end
    key = "open"
  elseif not self.wheel_select and (key == "wheel_up" or key == "wheel_down") then
    self.top = ui.navigate(self.top, #self.rows, key)
    self.follow = false
    return true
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
  ui.widget(opts, view)
  opts.marked = {}
  opts.rows, opts.index, opts.top, opts.query = {}, opts.index or 1, 1, opts.query or ""
  opts:set_items(opts.items or {})
  opts.top = 1
  return opts
end
function ui.table(opts)
  assert(not opts.multiple, "Use ui.list for multiple selection")
  assert(opts.columns and #opts.columns > 0, "A table needs columns")
  return ui.list(opts)
end
