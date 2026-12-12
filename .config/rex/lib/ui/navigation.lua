local ui = ...

-- Prefer full labels, then short labels, then the active label with adjacent
-- icons. On tiny screens show only the current page. Hits use cell positions.
function ui.tabs(opts)
  local tabs = ui.selector(opts)
  local divider = ui.rule()
  tabs.height, tabs.search_header = 2, true
  local handle = tabs.handle
  function tabs:handle(key, y, x)
    if key == "click" and y ~= 1 then return false end
    if key == "tab" then key = "right" elseif key == "backtab" then key = "left" end
    return handle(self, key, y, x)
  end
  function tabs:draw(columns, h, _, header_width)
    local available = header_width or columns
    -- Keep the edge cell neutral so the terminal's outer gutter stays unfilled.
    local inset = available > 1 and 1 or 0
    local w = available - inset
    local names, total, padding = {}, 0, 2
    self.hits = {}
    for mode = 1, 5 do
      total = 0
      for i, item in ipairs(self.items) do
        local meta = type(item) == "table" and item or {}
        local icon = self.icons ~= false and meta.icon
        local label = mode > 2 and meta.short or ui.item_label(item)
        if mode == 5 and i ~= self.index then label = icon or label:match(ui.utf8_char) or ""
        elseif icon and (mode == 1 or mode == 3) then label = icon .. "  " .. label end
        names[i] = label
        total = total + ui.width(label)
      end
      padding = total + 4 * #names <= w and 2 or 1
      total = total + 2 * padding * #names
      if total <= w then break end
    end
    local bar, used = { string.rep(" ", inset) }, 0
    for i, name in ipairs(names) do
      if total <= w or i == self.index then
        local size = math.min(w, ui.width(name) + 2 * padding)
        local active = i == self.index and not self.disabled
        bar[#bar + 1] = ui.line(size, { name }, {
          align = "center", style = active and "tab_text" or "muted",
          background = active and "tab_background" or nil,
        })
        self.hits[i] = { inset + used + 1, inset + used + size }
        used = used + size
      end
    end
    bar[#bar + 1] = string.rep(" ", w - used)
    local lines = { table.concat(bar) }
    if (h or self.height) > 1 then lines[2] = divider:draw(columns)[1] end
    return lines
  end
  return tabs
end

-- A record may use several styled rows. Navigation and counters still refer
-- to records, and clicking a continuation line selects the same item.
function ui.records(opts)
  local view = ui.list(opts)
  function view:draw(w, h, focused)
    if #self.rows == 0 then
      self.preview_hits, self.visible = {}, 1
      local lines = {}
      if h > 0 then self:draw_empty(lines, w, h, "  ") end
      return lines
    end
    local rendered, lines = {}, {}
    local function rows(i)
      if not rendered[i] then rendered[i] = self.render(self.rows[i].item, math.max(1, w - 2), i == self.index, h) end
      return rendered[i]
    end
    local function top_for(last)
      local used = 0
      for i = last, 1, -1 do
        used = used + #rows(i)
        if used > h then return math.min(i + 1, last) end
      end
      return 1
    end
    self.top = math.min(self.top, top_for(#self.rows))
    if self.follow ~= false then self.top = math.max(top_for(self.index), math.min(self.top, self.index)) end
    self.preview_hits, self.visible, self.offset = {}, 1, 0
    for i = self.top, #self.rows do
      local active = self.index == i
      if self.whole_records and #lines > 0 and #lines + #rows(i) > h then break end
      for n, spans in ipairs(rows(i)) do
        if #lines >= h then return lines end
        local parts = { { active and n == 1 and "❯ " or "  ", focused and "focus" or "muted" } }
        for _, span in ipairs(spans) do
          if active and type(span) == "table" and span[2] == "muted" then span = { span[1], "text" } end
          parts[#parts + 1] = span
        end
        lines[#lines + 1] = ui.line(w, parts, { background = active and "selection" or nil })
        self.preview_hits[#lines] = i
      end
      self.visible = i - self.top + 1
    end
    return lines
  end
  return view
end

-- Nested records with stable IDs. Search exposes matching leaves without
-- changing the expansion state of their parent folders.
function ui.tree(opts)
  local roots, collapsed = {}, {}
  local render, search, open = opts.render, opts.search_text or ui.item_label, opts.on_open
  opts.search_text = function(node) return node.children and "" or search(node) end
  opts.render = function(node, width, selected)
    local guide = ui.fit_tail(node.guide, math.max(0, width - 8))
    if node.children then
      return { { { guide, "muted" }, { collapsed[node.id] and "▸ " or "▾ ", "accent" },
        { node.icon and node.icon .. " " or "", "warning" }, { node.label, "title" },
        { "  " .. #node.children, "muted" } } }
    end
    local rows = render(node, width - ui.width(guide), selected)
    local continuation = ui.fit_tail(node.rails, ui.width(guide))
    for i, row in ipairs(rows) do
      table.insert(row, 1, { i == 1 and guide or continuation, "muted" })
    end
    return rows
  end
  local view = ui.records(opts)
  function view:set_roots(nodes)
    roots = nodes
    local items = {}
    local function visit(children, parent, rails)
      for i, node in ipairs(children) do
        local last = i == #children
        node.parent_id = parent
        node.guide = parent and self.query == "" and (rails .. (last and "└─ " or "├─ ")) or ""
        node.rails = parent and (rails .. (last and "   " or "│  ")) or ""
        items[#items + 1] = node
        if node.children and (not collapsed[node.id] or self.query ~= "") then
          visit(node.children, node.id, node.rails)
        end
      end
    end
    visit(roots, nil, "")
    self:set_items(items)
  end
  function view:filter(text)
    self.query, self.follow = text, true
    self:set_roots(roots)
  end
  function view:on_open(node)
    if node.children then
      collapsed[node.id] = not collapsed[node.id]
      self:set_roots(roots)
    elseif open then open(self, node) end
  end
  local handle = view.handle
  function view:handle(key, y, x, click)
    local node = self:current()
    if node and self.query == "" and key == "left" then
      if node.children and not collapsed[node.id] then self:on_open(node)
      elseif node.parent_id then self:select_id(node.parent_id) end
      return true
    elseif node and node.children and key == "right" then
      if collapsed[node.id] then self:on_open(node)
      elseif #node.children > 0 then self:select(self.index + 1) end
      return true
    end
    return handle(self, key, y, x, click)
  end
  view:set_roots(opts.roots or {})
  return view
end
