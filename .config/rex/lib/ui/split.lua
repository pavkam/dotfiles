local ui = ...

-- Anchor to the tiled root of the calling pane's tab so the new pane spans
-- the full height, even when the caller is stacked or floating.
function ui.open_right_column(block_id, spec)
  local view, err = rex.session.view{}
  if not view then return nil, err end
  for _, window in ipairs(view.windows) do
    local root, found
    for _, layer in ipairs(window.layers) do
      if layer.kind == "tiled" then root = layer.layout end
      for _, block in ipairs(layer.blocks or {}) do
        if block.block_id == block_id then found = true end
      end
    end
    if found then
      local anchor = root and (root.block_id or (root.split and root.split.split_id))
      if not anchor then return nil, "Open a tiled pane in this tab before opening a sidebar" end
      spec.anchor_id, spec.direction, spec.side = anchor, "horizontal", "after"
      return rex.session.new_split(spec)
    end
  end
  return nil, "The calling pane is no longer in a Rex tab"
end

-- Breakpoints by pane width: xs < 60, m 60-119, l 120-199, xl >= 200.
-- short (< 16 rows) and tall (>= 40 rows) describe the height.
local order = { xs = 1, m = 2, l = 3, xl = 4 }
function ui.breakpoint(w, h, compact_max)
  local name = w >= 200 and "xl" or w >= 120 and "l" or w > (compact_max or 59) and "m" or "xs"
  return name, (h or 24) < 16, (h or 24) >= 40
end

-- A size record for app.size: name, short, tall, width, height, and at_least(name).
function ui.size(w, h, compact_max)
  local name, short, tall = ui.breakpoint(w, h, compact_max)
  return { name = name, short = short, tall = tall, width = w, height = h,
    at_least = function(self, other) return order[self.name] >= (order[other] or 1) end }
end

local rule = {}
function rule:draw(w, h)
  local style = ui.theme.border and "border" or "divider"
  local lines = {}
  if self.vertical then
    for i = 1, h do lines[i] = ui.line(w, { { self.glyph, style } }) end
  else
    local inset = w >= 3 and 1 or 0
    lines[1] = ui.line(w, { string.rep(" ", inset), { string.rep("─", w - inset * 2), style } })
    for i = 2, h do lines[i] = string.rep(" ", w) end
  end
  return lines
end

local function selected(master, app)
  if master and master.current then
    if app and app.current_item then return app:current_item(master) end
    return master:current()
  end
end

-- Side by side from the breakpoint up; below it the detail goes under the
-- master (collapse = "below") or disappears (collapse = "hidden").
function ui.split_mode(opts, w, h, app)
  if opts.toggle and (not opts.toggle.checked or not selected(opts.master, app)) then
    return "hidden"
  end
  local wide = order[ui.breakpoint(w, h)] >= order[opts.breakpoint or "l"]
  local rule = 1 + (opts.gutter or 1)
  local master = math.max(opts.min_master or 40, math.floor((w - rule) * (opts.ratio or 0.42)))
  if wide and w - rule - master >= (opts.min_detail or 30) and h >= (opts.min_side_height or 0) then
    return "side", master
  end
  if (opts.collapse or "below") == "below" and h >= (opts.min_height or 12) then return "below" end
  return "hidden"
end

local function selection_key(item)
  if type(item) == "table" then return item.id or item.path or item end
  return item
end

-- Arrange runs at layout time with the box size, before children are placed.
local function arrange(self, w, h, app)
  local master, divider, detail = self[1], self[2], self[3]
  local mode, master_width = ui.split_mode(self, w, h, app)
  if mode == "hidden" and self.mode ~= "hidden" then
    if app and app.focus == detail then app.focus = master end
    if self.mode and self.on_hide then self:on_hide() end
    if self.toggle or self.on_hide then self.shown_once = nil end
  end
  if self.toggle then self.toggle.needs_space = self.toggle.checked and mode == "hidden" and selected(master, app) ~= nil end
  self.mode = mode
  master.width, master.height = nil, nil
  detail.width, detail.height = nil, nil
  divider.hidden, detail.hidden = mode == "hidden", mode == "hidden"
  if mode == "side" then
    self.axis = "width"
    master.width, divider.width, divider.height = master_width, 1 + (self.gutter or 1), nil
    divider.vertical = true
  else
    self.axis = "height"
    divider.width, divider.height, divider.vertical = nil, 1, false
    local size = self.detail_height
    if type(size) == "function" then size = size(self, h) end
    detail.height = math.max(1, math.min(h - 4, size or math.floor(h * 0.45)))
  end
  if mode == "hidden" or not self.on_select then self.due = nil return end
  local current = selected(master, app)
  -- A search result and the original selection may share an ID but have
  -- different detail data. Re-evaluate when crossing the search boundary.
  local searching = app and app.source ~= nil
  if searching ~= self.searching then self.shown_once, self.searching = nil, searching end
  local key = selection_key(current)
  if key == self.shown_key and self.shown_once then self.due = nil return end
  local function show(item)
    self.shown_key, self.shown_once, self.due = selection_key(item), true, nil
    self.on_select(self, item)
  end
  -- Keep one timer for the burst. Resolve both the item and its key when
  -- it fires, since the closure may have been installed many rows ago.
  if not self.shown_once or not app or not app.play then return show(current) end
  if self.wanted == key and self.due then return end
  self.wanted, self.due = key, os.clock() + (self.debounce or 0.12)
  if self.timer then return end
  self.timer = app:play({ settled = function(_, clock)
    if not self.due then self.timer = nil return true end
    if (clock or os.clock()) >= self.due then
      show(selected(master, app))
      -- Request just the final frame. Stay awake until it has been painted.
      app.needs_frame = true
    end
    return false
  end })
end

-- ui.split{ master = view, detail = widget, ratio = 0.42, min_master = 40,
--   min_detail = 30, min_side_height = 0, breakpoint = "l", collapse = "below" | "hidden", gutter = 1,
--   toggle = checkbox, on_hide(split), detail_height = rows or function(split, height), on_select(split, item) }
function ui.split(opts)
  local divider = ui.widget({ glyph = opts.divider or "│", focusable = false }, rule)
  local node = { opts.master, divider, opts.detail, axis = "width" }
  for k, v in pairs(opts) do
    if k ~= "master" and k ~= "detail" then node[k] = v end
  end
  node.master, node.detail, node.divider, node.arrange = opts.master, opts.detail, divider, arrange
  return node
end
