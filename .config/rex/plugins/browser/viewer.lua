local ui = ui or dofile(rex.args.ui_path)
local args = rex.args
local icons = args.icons ~= false
local app, message
local function history(op, value)
  local result, err = app:exec({ "python3", args.history, op }, { stdin = value or "", timeout = 4 })
  if not result or not result.ok then
    message = err or (result and result.stderr or "History unavailable"):gsub("%s+$", "")
    return
  end
  return rex.json.decode(result.stdout)
end

local list = ui.grouped_list{
  icons = icons, open_on_click = true, center_empty = true,
  groups = {
    { id = "pinned", title = "Pinned", empty = { title = "No pinned addresses", key = "F2", hint = "Pin selected" } },
    { id = "recent", title = "Recent", empty = { title = "No recent addresses", hint = "Type a URL or port" } },
  },
  -- The field doubles as an address bar, so a filter with no hits can still open.
  empty = function(_, query)
    if query == "" then return { title = "No addresses yet", hint = "Type a port, URL or host" } end
    local shown = ui.fit_head(query, 24)
    return { title = "No saved address matches “" .. shown .. "”", short = "No matches", key = "↵", hint = "Open " .. shown }
  end,
  group_of = function(item) return item.pinned and "pinned" or "recent" end,
  id_of = function(item) return item.url end,
  search_text = function(item) return item.url end,
  format = function(item)
    return {
      label = item.url, icon = icons and (item.pinned and "★" or "↗") or nil,
      icon_style = item.pinned and "warning" or "accent",
    }
  end,
}

local field = ui.search_field(list, {
  prefix = "  › ", placeholder = "URL, port or filter…", select_first = true,
})
app = ui.app {
  icons = icons,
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
    F2 = "pin", F5 = "open",
    ["\16"] = "pin", ["[112;5u"] = "pin",
    ["\4"] = "remove", ["[100;5u"] = "remove",
    ["\24"] = "forget", ["[120;5u"] = "forget",
  },
  hints = function()
    local item = list:current()
    local hints = (field.value == "" or app.focus == list) and { ui.source_hint } or {}
    if item or field.value ~= "" then hints[#hints + 1] = { "↵", "Open", "success" } end
    if item then
      hints[#hints + 1] = ui.move_hint
      hints[#hints + 1] = { "F2", "&Pinned", "warning", checked = not not item.pinned, action = "pin" }
      hints[#hints + 1] = { "⌃D", "Remove", "danger" }
    end
    hints[#hints + 1] = ui.refresh_hint
    hints[#hints + 1] = field.value ~= "" and { "Esc", "Clear", "special" } or ui.close_hint
    return hints
  end,
  shortcuts = ui.edit_shortcuts {
    title = "Terminal Browser",
    { section = "Addresses" },
    { "Enter", "Open a URL, domain or port (3000 opens localhost)", alias = "F5" },
    { "↓ / Tab", "Choose a filtered address, then Enter to open" },
    { "↑ ↓", "Move through history, or click an address to open" },
    { "Ctrl+U", "Clear the address field" },
    { section = "History" },
    { "F2", "Pin or unpin the highlighted address", alias = "Ctrl+P" },
    { "Ctrl+D", "Remove the highlighted address", style = "danger" },
    { "Ctrl+X", "With no selection, clear recent addresses and keep pins", style = "danger" },
    { "F3", "Refresh history from other Rex tabs" },
    { section = "Pane" },
    { "Ctrl+Space → B", "Show or hide this tab's browser" },
    { "Ctrl+Space → U", "Open the address picker" },
    { "Esc", "Clear the field, then dismiss the picker" },
  },
}

-- The address field doubles as a filter. Keep editing shortcuts available
-- after moving into history, while copy and Enter still target the chosen URL.
local binding = app.binding
function app:binding(raw)
  local action = binding(self, raw)
  if action or self.help_top or self.focus ~= list or field.value == "" then return action end
  return ui.edit_key(field, raw)
end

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

function app.source_search()
  if app.focus == field and field.value ~= "" then return end
  return {
    view = list, input = field, title = "Address history", initial_query = field.value, label = function(item) return item.url end,
    open = function(item, page)
      open(item.url)
      if message then page.edit_notice = message end
    end,
    run = function(page, query, _, done)
      ui.read_search_json(page, { "python3", args.history, "search" }, { stdin = query, timeout = 4 }, done)
    end,
  }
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
