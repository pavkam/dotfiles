local ui = ...
local G = ui.glyphs

local function collapsed_tab(label, at, icon)
  if icon then return tostring(icon) end
  if at then return label:sub(at, at), 1 end
  return label:match(ui.utf8_char) or ""
end

local function in_footer(tabs, control)
  return tabs.footer_options and control.checked ~= nil and control.shortcut
end

-- Reserve room for tab navigation before placing complete one-line controls at the right.
local function fit_options(tabs, controls, room)
  local boxes = {}
  for _, control in ipairs(controls or {}) do
    if not in_footer(tabs, control) and not ui.resolve(control.hidden, control) then
      assert(control.width or control.preferred_width, "A tab option needs a width or preferred_width method")
      boxes[#boxes + 1] = { control = control }
    end
  end
  if #boxes == 0 then return boxes, 0 end
  local navigation, active = 0, 0
  for i, item in ipairs(tabs.items) do
    local meta = type(item) == "table" and item or {}
    local label, at = ui.caption(ui.item_label(item), meta.short)
    if i == tabs.index then active = ui.width(label)
    else label = collapsed_tab(label, at, tabs.icons ~= false and meta.icon) end
    navigation = navigation + ui.width(label) + 2
  end
  local function measure(mode)
    local size = 1 -- gap between navigation and options
    for _, box in ipairs(boxes) do
      local control = box.control
      box.w = control.width or control:preferred_width(mode)
      size = size + box.w + 1 -- gap between controls, or the right inset
    end
    return size
  end
  if navigation + measure("short") > room then navigation = active end
  for _, mode in ipairs({ "full", "label", "short" }) do
    local size = measure(mode)
    if navigation + size <= room then return boxes, size end
  end
  return {}, 0
end

-- Footer controls can stand alone on pages without tabs.
function ui.option_strip(options, tabs)
  tabs = tabs or {}
  tabs.options = options
  function tabs:option_hints()
    local hints = {}
    for _, control in ipairs(ui.resolve(self.options, self) or {}) do
      if control.checked ~= nil and control.shortcut and not self.disabled and not control.disabled and not ui.resolve(control.hidden, control) then
        local label = ui.text(ui.resolve(control.label, control))
        hints[#hints + 1] = { control.shortcut, label, "accent", short = control.footer_short, checked = control.checked, action = control.action, needs_space = control.needs_space }
      end
    end
    return hints
  end
  function tabs:activate_option(action)
    if self.disabled or not action then return false end
    for _, control in ipairs(ui.resolve(self.options, self) or {}) do
      if control.action == action and control.handle and not control.disabled and not ui.resolve(control.hidden, control) then
        return control:handle("open")
      end
    end
    return false
  end
  return tabs
end

-- Prefer full labels, then short labels, then the active label with adjacent
-- icons. On tiny screens show only the current page. Hits use cell positions.
function ui.tabs(opts)
  local tabs = ui.option_strip(opts.options, ui.selector(opts))
  local divider = ui.rule{ badge = opts.divider_badge, segments = opts.divider_segments, icons = opts.icons }
  tabs.height, tabs.search_header = 2, true
  if tabs.transitions == nil then tabs.transitions = false end
  local handle, select_accelerator = tabs.handle, tabs.accelerate
  tabs.hits, tabs.option_boxes = {}, {}
  function tabs:accelerate(letter)
    if select_accelerator(self, letter) then return true end
    for _, control in ipairs(ui.resolve(self.options, self) or {}) do
      if not in_footer(self, control) and ui.accelerate(control, letter) then return true end
    end
    return false
  end
  function tabs:handle(key, y, x)
    if key == "click" then
      if self.disabled or y ~= 1 or self.drawn_index ~= self.index then return false end
      for _, box in ipairs(self.option_boxes or {}) do
        if x >= box.x and x < box.x + box.w then
          local control = box.control
          if control.disabled or ui.resolve(control.hidden, control) or not control.handle then return false end
          return control:handle(key, 1, x - box.x + 1)
        end
      end
    end
    if key == "tab" then key = "right" elseif key == "backtab" then key = "left" end
    return handle(self, key, y, x) or self:activate_option(key)
  end
  function tabs:build(columns, h, _, header_width)
    local available = header_width or columns
    -- Keep the edge cell neutral so the terminal's outer gutter stays unfilled.
    local inset = math.min(1, available)
    local controls, reserved = fit_options(self, ui.resolve(self.options, self), available - inset)
    self.drawn_index = self.index
    local w = available - inset - reserved
    local names, positions, total, padding = {}, {}, 0, 2
    -- Modes: icon and label, label, then the active label with icons for the
    -- rest, before abbreviations: icon and short label, a tighter icon and
    -- short label, short label. Without icons, collapsed tabs would be bare
    -- letters, so a pager (‹ Label ›) takes their place. On compact (phone)
    -- panes plain tabs skip the abbreviations too: one readable name beats a
    -- row of clipped ones.
    local iconic = false
    for _, item in ipairs(self.items) do
      if self.icons ~= false and type(item) == "table" and item.icon then iconic = true break end
    end
    local fits = false
    local modes = iconic and { 1, 2, 6, 3, 4, 5 } or ui.compact() and { 1, 2 } or { 1, 2, 3, 4, 5 }
    if #self.items > 1 and w >= 12 and ui.resolve(self.compact) then
      modes = iconic and { 6 } or {} -- Active label and icons, or the pager below.
    end
    for _, mode in ipairs(modes) do
      total = 0
      for i, item in ipairs(self.items) do
        local meta = type(item) == "table" and item or {}
        -- An icon given as a Glyph brings the room it needs; a plain string keeps one space.
        local glyph = ui.is_glyph(meta.icon) and meta.icon or nil
        local icon = self.icons ~= false and (glyph and tostring(glyph) or meta.icon)
        local gap = glyph and icon and glyph:pad():sub(#icon + 1) or " "
        -- The active tab keeps its full label beside the others' icons.
        local label, at = ui.caption(ui.item_label(item), mode > 2 and mode ~= 6 and meta.short)
        if mode == 6 and i ~= self.index then
          label, at = collapsed_tab(label, at, icon)
        elseif icon and mode == 6 then
          label, at = icon .. gap .. label, at and at + #icon + #gap
        elseif icon and (mode == 1 or mode == 3) then
          label, at = icon .. "  " .. label, at and at + #icon + 2
        elseif icon and mode == 4 then
          label, at = icon .. gap .. label, at and at + #icon + #gap
        end
        names[i], positions[i] = label, at
        total = total + ui.width(label)
      end
      padding = total + 4 * #names <= w and 2 or 1
      total = total + 2 * padding * #names
      if total <= w then fits = true break end
    end
    local bar = ui.row{ height = 1, ui.spacer{ width = inset } }
    if not fits and #self.items > 1 and w >= 12 then
      -- Pager: the active tab between arrows, which select its neighbours.
      local item = self.items[self.index]
      local meta = type(item) == "table" and item or {}
      local label, at = ui.caption(ui.item_label(item))
      local icon = iconic and meta.icon and tostring(meta.icon)
      if icon and ui.width(icon .. " " .. label) + 6 <= w then label, at = icon .. " " .. label, at and at + #icon + 1 end
      local count = self.index .. "/" .. #self.items
      local room = w - 8
      if room - ui.width(count) - 1 >= 6 then room = room - ui.width(count) - 1 end
      if ui.width(label) > room then label, at = ui.fit_head(label, room), nil end
      local active = not self.disabled
      local first, last = self.index > 1, self.index < #self.items
      -- An arrow selects the tab it points to.
      local size = ui.width(label) + 2
      bar[2] = ui.label{ text = { first and " " .. G.chevron_left:pad() or "   ", "accent" }, width = 3, tab = first and self.index - 1 }
      bar[3] = ui.label{ spans = ui.caption_spans(label, active and at, active and "tab_text" or "muted"), width = size,
        align = "center", background = active and "tab_background" or nil, tab = self.index }
      bar[4] = ui.label{ text = { last and " " .. G.chevron_right:pad() or "   ", "accent" }, width = 3, tab = last and self.index + 1 }
      if ui.width(count) + 1 <= w - size - 6 then
        bar[5] = ui.label{ text = { " " .. count, "muted" }, width = ui.width(count) + 1 }
      end
      names = {}
    end
    for i, name in ipairs(names) do
      if w > 0 and (total <= w or i == self.index) then
        local active = i == self.index and not self.disabled
        local style = active and "tab_text" or "muted"
        bar[#bar + 1] = ui.label{ spans = ui.caption_spans(name, not self.disabled and positions[i], style),
          width = math.min(w, ui.width(name) + 2 * padding), align = "center",
          background = active and "tab_background" or nil, tab = i }
      end
    end
    bar[#bar + 1] = ui.spacer{}
    for _, box in ipairs(controls) do
      bar[#bar + 1] = ui.spacer{ width = 1 }
      bar[#bar + 1] = ui.row{ width = box.w, box.control }
    end
    if #controls > 0 then bar[#bar + 1] = ui.spacer{ width = 1 } end
    self.drawn_controls = {}
    for _, box in ipairs(controls) do self.drawn_controls[box.control] = true end
    return ui.column{ bar, (h or self.height) > 1 and divider or nil }
  end
  -- Tabs and options answer the pointer where the layout put them.
  function tabs:placed(boxes, columns)
    self.hits, self.option_boxes = {}, {}
    for _, box in ipairs(boxes) do
      if box.node.tab then self.hits[box.node.tab] = { box.x, box.x + box.w - 1 }
      elseif self.drawn_controls[box.node] then
        self.option_boxes[#self.option_boxes + 1] = { control = box.node, x = box.x, w = box.w }
      end
    end
    -- A tab change slides an accent segment from the old tab to the new one.
    local from, to = self.slide_hits and self.slide_index and self.slide_hits[self.slide_index], self.hits[self.index]
    if self.slide_index and self.slide_index ~= self.index and from and to and ui.motion_enabled() then
      self.slide = { from = from, to = to, start = os.clock(), width = columns }
    end
    self.slide_index, self.slide_hits = self.index, self.hits
  end
  function tabs:overlay(lines, now, box)
    local slide = self.slide
    if not slide or not lines[2] then return false end
    if not ui.motion_enabled() then
      self.slide = nil
      return false
    end
    -- A resize mid-slide moves every tab; drop the slide rather than draw stale positions.
    if slide.width ~= box.w then
      self.slide = nil
      return false
    end
    local t = (now - slide.start) / ui.motion.fast
    if t >= 1 then
      self.slide = nil
      return false
    end
    local e = ui.ease.out_cubic(t)
    local first = math.floor(slide.from[1] + (slide.to[1] - slide.from[1]) * e + 0.5)
    local last = math.floor(slide.from[2] + (slide.to[2] - slide.from[2]) * e + 0.5)
    if last >= first then
      ui.place(lines, ui.fill{ glyph = "━", style = "accent" }, first, 2, last - first + 1)
    end
    return true
  end
  return tabs
end

function ui.load_more_row(label, err)
  local rows = { { { G.arrow_down .. "  " .. (label or "Load more"), "accent" } } }
  if err then rows[2] = { { err, "warning" } } end
  return rows
end

-- A record may use several styled rows. Navigation and counters still refer
-- to records, and clicking a continuation line selects the same item.
function ui.records(opts)
  local view = ui.list(opts)
  function view:build(w, h, focused)
    if #self.rows == 0 then
      self.preview_hits, self.visible = {}, 1
      return self:empty_rows(w, h, "  ")
    end
    local rendered, lines = {}, ui.column{}
    local function rows(i)
      if not rendered[i] then rendered[i] = self.render(self.rows[i].item, math.max(1, w - 2), i == self.index, h) end
      return rendered[i]
    end
    -- An optional rule between two displayed records costs one row. It never
    -- leads the viewport and never trails it, so no hit area or orphan appears.
    local rules = self.separator and {}
    local function rule(i)
      if not rules then return end
      if rules[i] == nil then
        local next_row = self.rows[i + 1]
        rules[i] = next_row and self.separator(self.rows[i].item, next_row.item, math.max(1, w - 2)) or false
      end
      return rules[i]
    end
    local function top_for(last)
      local used = 0
      for i = last, 1, -1 do
        used = used + #rows(i) + (i < last and rule(i) and 1 or 0)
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
        if n == 1 and spans.columns then
          lines[#lines + 1] = ui.table_record(spans, w, active, focused)
        else
          local background = active and (focused and "selection" or "selection_inactive") or nil
          local gutter = { active and n == 1 and G.prompt_chevron + "" or "  ", focused and "focus" or "muted" }
          if spans.draw or spans.axis then
            lines[#lines + 1] = ui.row{ height = 1,
              ui.label{ text = gutter, width = 2, background = background }, spans }
          else
            local parts = { gutter }
            for _, span in ipairs(spans) do
              local now = active and ui.current_span(span)
              if type(now) == "table" and now[2] == "muted" then
                span = { now[1], "text", width = span.width, align = span.align, fill = span.fill,
                  copy_skip = now.copy_skip }
              end
              parts[#parts + 1] = span
            end
            lines[#lines + 1] = ui.label{ spans = parts, background = background }
          end
        end
        self.preview_hits[#lines] = i
      end
      self.visible = i - self.top + 1
      local line = rule(i)
      if line then
        -- The rule and the record after it appear together or not at all.
        if #lines + 1 + (self.whole_records and #rows(i + 1) or 1) > h then break end
        local parts = { { "  ", "muted" } }
        for _, span in ipairs(line) do parts[#parts + 1] = span end
        lines[#lines + 1] = ui.label{ spans = parts }
      end
    end
    return lines
  end
  return view
end

-- Nested records with stable IDs. Search exposes matching leaves without
-- changing the expansion state of their parent folders.
-- Set node.collapsed to fold a branch initially. render_branch supplies its
-- label spans, and on_expand can load children on demand. With search_branches,
-- opening a matching branch reveals it in the tree and clears the query.
function ui.tree(opts)
  local roots, collapsed, parents = {}, {}, {}
  local render, search, open = opts.render, opts.search_text or ui.item_label, opts.on_open
  local function folded(node)
    if collapsed[node.id] ~= nil then return collapsed[node.id] end
    return node.collapsed == true
  end
  opts.search_text = function(node)
    if node.children and not opts.search_branches then return "" end
    return search(node)
  end
  -- Single-line trees share list icons, right-aligned details and mark gutters.
  local view
  if opts.format then
    view = ui.list(opts)
    function view:source_results(options)
      options.format = opts.format
      return ui.list(options)
    end
    function view.draw_item(node, w, selected, focus)
      local label = opts.format(node)
      local gutter = view.multiple and (view.compact_marks and 2 or 4) or 0
      local badge = ui.badge_cells(w, type(label) == "table" and label.badge)
      local guide = ui.fit_tail(node.guide, math.max(0, w - badge - gutter - 10))
      local mark_x = 3 + badge
      node.disclosure_x = mark_x + gutter + ui.width(guide)
      local prefix = guide .. (node.children and (folded(node) and G.collapsed + "" or G.expanded + "") or "  ")
      local marked
      if view.multiple then marked = view:is_marked(node.id) end
      return ui.list_row(w, label, selected, focus, marked, view.compact_marks, prefix), mark_x
    end
  else
    opts.render_leaf = render
    opts.render = function(node, width, selected)
      local guide = ui.fit_tail(node.guide, math.max(0, width - 8))
      if node.children then
        local line = opts.render_branch and opts.render_branch(node, selected)
          or { { node.icon and node.icon .. " " or "", "warning" }, { node.label, "title" },
            { "  " .. #node.children, "muted" } }
        table.insert(line, 1, { folded(node) and G.collapsed + "" or G.expanded + "", "accent" })
        table.insert(line, 1, { guide, "muted" })
        node.disclosure_x = ui.width(guide) + 3
        return { line }
      end
      local rows = render(node, width - ui.width(guide), selected)
      local continuation = ui.fit_tail(node.rails, ui.width(guide))
      for i, row in ipairs(rows) do
        table.insert(row, 1, { i == 1 and guide or continuation, "muted" })
      end
      return rows
    end
    view = ui.records(opts)
  end
  function view:set_roots(nodes, reset_folds)
    if reset_folds then collapsed = {} end
    roots, parents = nodes, {}
    local items = {}
    local function visit(children, parent, rails)
      for i, node in ipairs(children) do
        local last = i == #children
        if node.children and collapsed[node.id] == nil then collapsed[node.id] = folded(node) end
        node.parent_id = parent
        parents[node.id] = parent
        node.guide = parent and self.query == "" and (rails .. (last and "└─ " or "├─ ")) or ""
        node.rails = parent and (rails .. (last and "   " or "│  ")) or ""
        items[#items + 1] = node
        if node.children and (not folded(node) or self.query ~= "") then
          visit(node.children, node.id, node.rails)
        end
      end
    end
    visit(roots, nil, "")
    local marks = self.marked
    self:set_items(items)
    if self.multiple then self.marked = marks end
  end
  function view:filter(text)
    self.query, self.follow = text, true
    self:quietly(self.set_roots, roots)
  end
  local save_position, restore_position = view.save_position, view.restore_position
  function view:save_position()
    local position = save_position(self)
    position.folds = {}
    for id, value in pairs(collapsed) do position.folds[id] = value end
    return position
  end
  function view:restore_position(position)
    if position.folds then
      collapsed = position.folds
      if #roots > 0 then self:quietly(self.set_roots, roots) end
    end
    restore_position(self, position)
  end
  function view:on_open(node)
    if node.children then
      -- Folding and unfolding reveal rows; they are not changes.
      local was = self.quiet
      self.quiet = true
      if self.query ~= "" and opts.search_branches then
        local id = node.id
        while id do
          collapsed[id] = false
          id = parents[id]
        end
        self.query = ""
      else collapsed[node.id] = not folded(node) end
      self:set_roots(roots)
      self:select_id(node.id)
      if not folded(node) and opts.on_expand and opts.on_expand(self, node) == false then
        collapsed[node.id] = true
        self:set_roots(roots)
      end
      self.quiet = was
    elseif open then open(self, node) end
  end
  function view:is_expanded(node) return not folded(node) end
  function view:collapse(node) collapsed[node.id] = true end
  local row_click = opts.on_row_click
  function view:on_row_click(node, y, x)
    if node.children and x == node.disclosure_x then
      self:on_open(node)
      return true
    end
    if row_click then return row_click(self, node, y, x) end
  end
  local handle = view.handle
  function view:handle(key, y, x, click)
    local node = self:current()
    if node and self.range_select and self.query == "" then
      if key == "select_left" and node.parent_id then
        for i = self.index - 1, 1, -1 do
          if self.rows[i].id == node.parent_id then return self:extend_marks(i) end
        end
      elseif key == "select_right" and node.children and not folded(node) and #node.children > 0 then
        return self:extend_marks(self.index + 1)
      end
    end
    if node and self.query == "" and key == "left" then
      if node.children and not folded(node) then self:on_open(node)
      elseif node.parent_id then self:select_id(node.parent_id) end
      return true
    elseif node and node.children and key == "right" then
      if folded(node) then self:on_open(node)
      elseif #node.children > 0 then self:select(self.index + 1) end
      return true
    end
    return handle(self, key, y, x, click)
  end
  view:set_roots(opts.roots or {})
  return view
end
