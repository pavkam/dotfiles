local ui = ...

local function first_child(node)
  for _, child in ipairs(node) do
    if not ui.resolve(child.hidden, child) then return child end
  end
end

-- Boxes side by side, put together as terminal rows. A layout, the search bar
-- on the first row, overlays and transitions all make their rows here.
local canvas = {}
canvas.__index = canvas

-- A page keeps its canvas, live, to change boxes between two layouts.
function ui.canvas(live)
  local made = { parts = {}, ends = {} }
  if live then made.written, made.slots, made.owners = {}, {}, {} end
  return setmetatable(made, canvas)
end

-- Add a box to the right of what its rows have so far. A missing line is blank.
function canvas:put(box, lines)
  local slots = self.slots and {}
  for i = 1, box.h do
    local y = box.y + i - 1
    local parts = self.parts[y]
    if not parts then
      parts = {}
      self.parts[y], self.ends[y] = parts, 1
      if slots then self.owners[y] = {} end
    end
    local gap = box.x - self.ends[y]
    if gap > 0 then parts[#parts + 1] = string.rep(" ", gap) end
    parts[#parts + 1] = lines[i] or string.rep(" ", box.w)
    self.ends[y] = box.x + box.w
    if slots then slots[i], self.owners[y][#parts] = #parts, box.node end
  end
  if slots then self.slots[box] = slots end
end

-- One row, blank up to w cells when a width is given.
function canvas:line(y, w)
  local parts = self.parts[y]
  local rest = w and w - (parts and self.ends[y] or 1) + 1 or 0
  local text = parts and table.concat(parts) or ""
  return rest > 0 and text .. string.rep(" ", rest) or text
end

function canvas:write(frame)
  for y in pairs(self.parts) do
    local line = self:line(y)
    frame[y], self.written[y] = line, line
  end
end

-- Add a box to a row that is written, such as the search bar. The row then
-- keeps its content until the next frame.
function canvas:add(frame, box, lines)
  self:put(box, lines)
  for y = box.y, box.y + box.h - 1 do frame[y] = self:line(y) end
end

-- Change one line of a box. Returns whether its row in the frame changed. A row
-- that something else has written to since is left alone.
function canvas:replace(frame, box, i, line)
  local y, slot = box.y + i - 1, self.slots[box][i]
  local parts = self.parts[y]
  line = line or string.rep(" ", box.w)
  if parts[slot] == line then return false end
  parts[slot] = line
  if frame[y] ~= self.written[y] then return false end
  line = self:line(y)
  if line == frame[y] then return false end
  frame[y], self.written[y] = line, line
  return true
end

-- The row with the cells of some widgets passed through change, or nil when it
-- has only one widget or is no longer the line that was written.
function canvas:changed(y, line, nodes, change)
  local owners, parts, count = self.owners[y], {}, 0
  if not owners or self.written[y] ~= line then return end
  for slot, cells in ipairs(self.parts[y]) do
    local node = owners[slot]
    if node then count = count + 1 end
    parts[slot] = node and nodes[node] and change(cells) or cells
  end
  return count > 1 and table.concat(parts) or nil
end

-- Lay out a widget tree in a rectangle and return its rows, the box of every
-- widget and the caret. focused names the widget with the keyboard focus. The
-- first row takes header_width cells when something else shares its end. With
-- top and last, only the widgets that touch those rows are drawn.
function ui.compose(node, w, h, focused, header_width, top, last)
  local lines, boxes = {}, {}
  if w < 1 or h < 1 then
    for row = 1, math.max(0, h) do lines[row] = "" end
    return lines, boxes
  end
  if not ui.resolve(node.hidden, node) then ui.layout(node, boxes, 1, 1, w, h) end
  local first = w
  if header_width and header_width < w and node.axis == "height" and boxes[1] and boxes[1].h == 1 then
    -- Give the row that shares its end its own layout, so that text at the
    -- right edge moves in instead of being cut off.
    local rest = {}
    first = header_width
    ui.layout(first_child(node), rest, 1, 1, first, 1)
    for _, box in ipairs(boxes) do
      if box.y > 1 then rest[#rest + 1] = box end
    end
    boxes, header_width = rest, nil
  end
  local rows = ui.canvas()
  local caret_row, caret_col
  local function draw_box(box)
    local focus = focused ~= nil and box.node == focused
    local drawn, row, col = box.node:draw(box.w, box.h, focus, box.y == 1 and header_width or nil)
    if focus and row and col then
      -- After the last character the caret can stand one cell past its own
      -- widget, but never outside the tree around it.
      caret_row, caret_col = box.y + row - 1, box.x + col - 1
      if box.node ~= node then caret_col = math.min(w, caret_col) end
    end
    rows:put(box, drawn)
  end
  for _, box in ipairs(boxes) do
    if not top or box.y <= last and box.y + box.h > top then draw_box(box) end
  end
  for y = 1, h do lines[y] = rows:line(y, y == 1 and first or w) end
  return lines, boxes, caret_row, caret_col
end

-- Put a node over rows that are already drawn, for overlays.
function ui.place(lines, node, x, y, w, h)
  for i, line in ipairs((ui.compose(node, w, h or 1))) do
    local row = y + i - 1
    if lines[row] then lines[row] = ui.splice(lines[row], x, x + w - 1, line) end
  end
end

-- The rows of a taller tree from top on, for a view that scrolls it. Its boxes
-- move with it, so a click finds the child under it.
local window = {}
function window:draw(w, h)
  local node, top, lines = self.body, self.top or 1, {}
  local drawn, boxes = ui.compose(node, w, node.height, nil, nil, top, top + h - 1)
  for i = 1, math.min(h, node.height - top + 1) do lines[i] = drawn[top + i - 1] end
  self.child_boxes = {}
  for i, box in ipairs(boxes) do
    self.child_boxes[i] = { node = box.node, x = box.x, y = box.y - top + 1, w = box.w, h = box.h }
  end
  return lines
end
function ui.window(opts) return ui.widget(opts, window) end

-- A widget made of other widgets. build(self, w, h, focus) returns a node, and
-- the child that has the focus when there is one. It never returns text.
-- placed(self, boxes) runs after the layout with the box of every child, so
-- mouse targets come from the same rectangles as the drawing.
local function draw(self, w, h, focus, header_width)
  h = h or self.height or 1
  -- The row that shares its end stays short, even with no cells left.
  local used = header_width and 1 or w < 1 and h or 0
  if self.one_row or h == 1 then w, h, header_width = header_width or w, 1, nil end
  local tree, target = self:build(w, h, focus, header_width)
  local lines, boxes, row, col = ui.compose(tree, w, h, focus and target or nil, header_width)
  self.child_boxes = boxes
  -- Return only the rows that hold a child. The parent leaves the rest blank.
  for _, box in ipairs(boxes) do used = math.max(used, box.y + box.h - 1) end
  for i = #lines, used + 1, -1 do lines[i] = nil end
  if self.placed then self:placed(boxes, w, h) end
  return lines, row, col
end

function ui.component(opts, methods)
  methods = methods or {}
  if not methods.draw then methods.draw = draw end
  return ui.widget(opts, methods)
end

local function title_spans(value, owner)
  value = ui.resolve(value, owner)
  if value == nil then return {} end
  if type(value) == "table" then return value end
  -- Card titles use the shared section heading style.
  return { { value, "help_section" } }
end

-- Bordered panel around any widget tree. Its border, title and body are plain
-- layout children, so the body keeps its own focus, caret, mouse and updates.
-- Without room for a border the title takes the first row.
local function top_edge(self, w)
  local owner = self.surface
  local style = self.style
  local title, right = title_spans(owner.title, owner), title_spans(owner.right, owner)
  -- Corners and dashes take five cells around the title; the right label adds three.
  local room = w - 5
  local right_width = ui.measure(right)
  if right_width + 3 > room - math.min(ui.measure(title), 8) then right_width = 0 end
  local title_width = math.max(0, math.min(ui.measure(title), room - (right_width > 0 and right_width + 3 or 0)))
  local tree = ui.row{ ui.label{ text = "╭─", style = style, width = 2 } }
  if title_width > 0 then
    tree[2], tree[3] = ui.spacer{ width = 1 }, ui.label{ spans = title, width = title_width }
    tree[4] = ui.spacer{ width = 1 }
  end
  tree[#tree + 1] = ui.fill{ style = style }
  if right_width > 0 then
    tree[#tree + 1] = ui.spacer{ width = 1 }
    tree[#tree + 1] = ui.label{ spans = right, width = right_width }
    tree[#tree + 1] = ui.label{ text = " ─", style = style, width = 2 }
  end
  tree[#tree + 1] = ui.label{ text = "╮", style = style, width = 1 }
  return tree
end

-- A border row: a rule between two corners.
function ui.card_edge(left, right, style)
  return ui.row{ height = 1, ui.label{ text = left, style = style, width = 1 }, ui.fill{ style = style },
    ui.label{ text = right, style = style, width = 1 } }
end

local function bottom_edge(self) return ui.card_edge("╰", "╯", self.style) end

local surface = { focusable = false, axis = "height" }

function surface:arrange(w, h, app)
  -- The body takes the keyboard itself, so only the app knows that it has it.
  if self.focus_border and app then self.lit = app.focus == self.body end
  local parts, style = self.edges, self.lit and "border_focus" or self.border or "border"
  if w < 6 or h < 3 then
    self[1], self[2], self[3] = parts.title, self.body, nil
    return
  end
  parts.top.style, parts.left.style, parts.right.style, parts.bottom.style = style, style, style, style
  parts.middle[3] = self.body
  parts.gap_left.width, parts.gap_right.width = self.padding or 1, self.padding or 1
  self[1], self[2], self[3] = parts.top, parts.middle, parts.bottom
end

function surface:draw(w, h, focus)
  self.lit = focus
  local lines, boxes = ui.compose(self, w, h)
  self.child_boxes = boxes
  return lines
end

function ui.surface(opts)
  local function edge(build)
    return ui.component({ surface = opts, height = 1, transitions = false }, { build = build })
  end
  local parts = {
    title = ui.label{ transitions = false, spans = function() return title_spans(opts.title, opts) end },
    top = edge(top_edge), bottom = edge(bottom_edge),
    left = ui.fill{ glyph = "│", width = 1, transitions = false },
    right = ui.fill{ glyph = "│", width = 1, transitions = false },
    gap_left = ui.spacer{ width = 1 }, gap_right = ui.spacer{ width = 1 },
  }
  parts.middle = ui.row{ parts.left, parts.gap_left, opts.body, parts.gap_right, parts.right }
  opts.edges = parts
  return ui.widget(opts, surface)
end
