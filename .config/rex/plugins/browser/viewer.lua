local ui = ui or dofile(rex.args.ui_path)
local args = rex.args
local app, message
local function history(op, value)
  local result, err = app:exec({ "python3", args.history, op }, { stdin = value or "", timeout = 4 })
  if not result or not result.ok then
    message = err or (result and result.stderr or "History unavailable"):gsub("%s+$", "")
    return
  end
  return rex.json.decode(result.stdout)
end

local list = ui.list{
  wheel_select = true, open_on_click = true,
  id_of = function(item) return item.url end,
  search_text = function(item) return item.url end,
  format = function(item)
    return {
      label = item.url, icon = item.pinned and "★" or "↗",
      icon_style = item.pinned and "warning" or "accent",
    }
  end,
}

-- History returns pins first. Keep a single selection across both sections,
-- with a separate scroll position for each and no selectable heading rows.
local tops = { Pinned = 1, Recent = 1 }
function list:draw(width, height, focused)
  local lines, pins = {}, 0
  self.preview_hits = {}
  while self.rows[pins + 1] and self.rows[pins + 1].item.pinned do pins = pins + 1 end
  local recent = #self.rows - pins
  local function section(name, start, count, space, empty)
    if space >= 2 then
      lines[#lines + 1] = ui.line(width, { "  ", { name, "heading" } })
      if space >= 3 then lines[#lines + 1] = "" end
    end
    if count == 0 then
      lines[#lines + 1] = ui.line(width, { "  ", { empty, "muted" } })
      return
    end
    local capacity = math.max(1, space - 2)
    local selected = self.index - start
    local active = selected >= 1 and selected <= count
    if active then self.visible = capacity end
    tops[name] = ui.viewport(tops[name], selected, count, capacity, active)
    for i = tops[name], math.min(count, tops[name] + capacity - 1) do
      local index = start + i
      self.preview_hits[#lines + 1] = index
      lines[#lines + 1] = ui.list_row(width, self.format(self.rows[index].item), index == self.index, focused)
    end
  end

  if self.query ~= "" and #self.rows == 0 then
    return { ui.line(width, { "  ", { "No matches", "muted" } }) }
  end
  local both = height >= 5 and (self.query == "" or (pins > 0 and recent > 0))
  if both then
    -- Give short sections only the space they need. Share the rest when both overflow.
    local available = height - 1
    local split = math.min(2 + math.max(1, pins), math.floor(available / 2))
    split = math.max(split, available - 2 - math.max(1, recent))
    section("Pinned", 0, pins, split, "No pinned addresses yet")
    lines[#lines + 1] = ""
    section("Recent", pins, recent, available - split, "No recent addresses yet")
  elseif self.index <= pins then
    section("Pinned", 0, pins, height)
  else
    section("Recent", pins, recent, height, "No recent addresses yet")
  end
  return lines
end

local field = ui.search_field(list, {
  prefix = "  › ", placeholder = "URL, port or filter…", select_first = true,
})
app = ui.app {
  bracketed_paste = true,
  selection_value = function(self)
    if self.focus == field and field.value ~= "" then return field.value end
    local item = list:current()
    return item and item.url or field.value
  end,
  body = ui.column{ field, ui.rule(), list },
  focus = field, message = function() return message end,
  counter = function() return list:counter() end,
  keys = {
    ["\16"] = "pin", ["[112;5u"] = "pin",
    ["\4"] = "remove", ["[100;5u"] = "remove",
    ["\24"] = "forget", ["[120;5u"] = "forget",
  },
  hints = function()
    local item = list:current()
    local hints = {}
    if item or field.value ~= "" then hints[#hints + 1] = { "↵", "Open", "success" } end
    if item then
      hints[#hints + 1] = ui.move_hint
      hints[#hints + 1] = { "⌃P", item.pinned and "Unpin" or "Pin", "warning" }
      hints[#hints + 1] = { "⌃D", "Remove", "danger" }
    end
    hints[#hints + 1] = field.value ~= "" and { "Esc", "Clear", "special" } or ui.close_hint
    return hints
  end,
  shortcuts = ui.edit_shortcuts {
    title = "Terminal Browser",
    { section = "Addresses" },
    { "Enter", "Open a URL, domain or port (3000 opens localhost)" },
    { "↓ / Tab", "Choose a filtered address, then Enter to open" },
    { "↑ ↓", "Move through history, or click an address to open" },
    { "Ctrl+U", "Clear the address field" },
    { section = "History" },
    { "Ctrl+P", "Pin or unpin the highlighted address" },
    { "Ctrl+D", "Remove the highlighted address", style = "danger" },
    { "Ctrl+X", "With no selection, clear recent addresses and keep pins", style = "danger" },
    { "Ctrl+R", "Refresh history from other Rex tabs" },
    { section = "Pane" },
    { "Ctrl+Space → B", "Show or hide this tab's browser" },
    { "Ctrl+Space → U", "Open the address picker" },
    { "Esc", "Clear the field, then dismiss the picker" },
  },
}

local function update(op, value)
  local items = history(op, value)
  if items then list:set_items(items) end
end

function app:on_refresh() update("list") end

local function launch(url)
  if args.target then
    -- Never let the CLI pick a different browser when several share a Rex tab.
    local result, err = rex.exec({ "terminal-browser", "ls", "--json" }, { timeout = 4 })
    if not result or not result.ok then return nil, err or "Cannot list browsers" end
    local state = rex.json.decode(result.stdout)
    for _, browser in ipairs(state.browsers or {}) do
      if browser.pane and browser.pane.pane == args.target then
        result, err = rex.exec({ "terminal-browser", "new-tab", "--browser", browser.key, url }, { timeout = 6 })
        if not result or not result.ok then return nil, err or "Cannot open a browser tab" end
        rex.session.focus_block{ block_id = args.target }
        return true
      end
    end
    return nil, "Browser unavailable. Close the picker and try again."
  end

  -- Split the picker itself. Its sibling takes over this space when the picker exits.
  return rex.session.new_split{
    anchor_id = rex.block_id, direction = "horizontal", side = "after", focus = true,
    layout = { block = {
      flavor = "com.superlogical.terminal.shell", label = args.label,
      options = { command = { "terminal-browser", "open", url } },
    } },
  }
end

local function open(text)
  local url = history("normalize", text)
  if not url then return end
  local ok, err = launch(url)
  if not ok then message = err return end
  if history("add", url) then app.closed = true end
end

function list:on_open(item) open(item.url) end
function field:on_submit(text)
  if text ~= "" then open(text) elseif list:current() then open(list:current().url) end
end

function app:on_key(action, value)
  if not action or action == "idle" then return false end
  message = nil
  local item = list:current()
  if action == "forget" then
    self:confirm("Clear recent addresses? Pinned addresses will stay.", function() update("clear") end)
  elseif item and (action == "pin" or action == "remove") then
    update(action, item.url)
  elseif action == "down" and self.focus == field and item then
    self.focus = list
  elseif action == "up" and self.focus == list and list.index == 1 then
    self.focus = field
  elseif (self.focus == list or action == "quit") and ui.search_input(field, action, value) then
    self.focus = field
  else
    return false
  end
  return true
end

if args.url and args.url ~= "" then open(args.url) end
if not app.closed then
  app:refresh("initial")
  app:run{ id = "browser-picker", app = "rex-browser" }
end
