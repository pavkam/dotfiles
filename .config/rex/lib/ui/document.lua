local ui = ...
local document = { focusable = true, draggable = true }

-- Consume exactly one line ending so blank lines at the start of the body survive.
function ui.split_document(value)
  local split = value:find("[\r\n]")
  if not split then return value, "" end
  local separator = value:sub(split, split)
  if separator == "\r" and value:sub(split + 1, split + 1) == "\n" then separator = "\r\n" end
  return value:sub(1, split - 1), value:sub(split + #separator), separator
end

function document:set(value)
  self.value = value or ""
  local title, body, separator = ui.split_document(self.value)
  self.separator = separator or "\n"
  self.title:set(title)
  -- The field sanitizes single-line input. Keep tabs in captured titles
  -- intact in storage, and let ui.line sanitize them for display.
  self.title.value, self.title.cursor = title, #title
  self.body:set(body)
  self.body.newline = self.separator
  self.explicit_empty = separator and body == ""
  self.active = separator and self.body or self.title
  self.edits = {}
end

local function focus(self, target)
  if self.active == target then return end
  self.active.anchor = nil
  self.active = target
end

function document:selection() return self.active:selection() end
function document:selected_text() return self.active:selected_text() end

local function inset(w) return w >= 10 and 1 or 0 end

function document:counter(w)
  if self.active == self.title then
    return "1:" .. (ui.width(self.title.value:sub(1, self.title.cursor)) + 1)
  end
  local width = w or self.width or 80
  return self.body:counter(width - 2 * inset(width), 1)
end

function document:draw(w, h, focused)
  local lines = {}
  local cursor_row, cursor_col
  local pad = inset(w)
  local margin = string.rep(" ", pad)
  local width = w - 2 * pad
  self.width, self.pad = w, pad
  local title = self.active == self.title
  self.offset = h >= 3 and 2 or h >= 2 and 1 or title and 1 or 0
  if self.offset > 0 then
    local heading, row, col = self.title:draw(width, 1, focused and title)
    lines[1] = margin .. heading[1] .. margin
    if row then cursor_row, cursor_col = row, pad + col end
    if self.offset == 2 then lines[2] = ui.line(w, { string.rep("─", w) }, { style = "divider" }) end
  end
  if h > self.offset then
    local body, row, col = self.body:draw(width, h - self.offset, focused and not title)
    if row then cursor_row, cursor_col = row + self.offset, pad + col end
    if self.body.value == "" and self.placeholder then
      body[1] = ui.line(width, { { self.placeholder, "muted" } })
    end
    for _, line in ipairs(body) do lines[#lines + 1] = margin .. line .. margin end
  end
  return lines, cursor_row, cursor_col
end

function document:handle(key, data, x)
  if self.disabled or not key or key == "idle" then return false end
  local title, body = self.title, self.body
  if key == "drag" then
    local row = self.active == title and 1 or data - self.offset
    return self.active:handle("drag", row, x - self.pad)
  elseif key == "click" then
    if data == 1 and self.offset > 0 then
      focus(self, title)
    elseif data > self.offset then
      focus(self, body)
      data = data - self.offset
      if not body.hits[data] then return body:handle("document_end") end
    else
      return false
    end
    x = math.max(1, x - self.pad)
  elseif key == "down" and self.active == title then
    focus(self, body)
    return body:handle("document_start")
  elseif key == "up" and self.active == body and body:at_first_row() then
    focus(self, title)
    return true
  elseif key == "document_start" then
    focus(self, title)
  elseif key == "document_end" or key == "page_down" or key == "wheel_down" or key == "wheel_up" then
    focus(self, body)
  elseif key == "undo" then
    local target = table.remove(self.edits)
    if not target then return false end
    focus(self, target)
  end

  local target = self.active
  local before = target.value
  local handled, err = target:handle(key, data, x)
  if before ~= target.value then
    if key ~= "undo" then
      self.edits[#self.edits + 1] = target
      if #self.edits > 100 then table.remove(self.edits, 1) end
    end
    local join = (body.value ~= "" or self.explicit_empty) and self.separator or ""
    self.value = title.value .. join .. body.value
    if self.on_change then self:on_change(self.value) end
  end
  return handled, err
end

function ui.document(opts)
  local self = ui.widget(opts or {}, document)
  self.title = ui.field { placeholder = self.title_hint or "Title", style = "focus" }
  self.body = ui.editor { word_wrap = true }
  local function copy(_, text)
    if self.on_copy then return self:on_copy(text) end
    return ui.copy_text(text)
  end
  self.title.on_copy, self.body.on_copy = copy, copy
  self:set(self.value)
  return self
end
