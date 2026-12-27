local ui = ...
local live = {}
local terminal = "com.superlogical.terminal"
local keys = {
  open = "enter", backspace = "backspace", delete = "delete", tab = "tab", backtab = "backtab",
  up = "up", down = "down", left = "left", right = "right", first = "home", last = "end",
  page_up = "page_up", page_down = "page_down", send_escape = "escape",
}

function live.page(host, target, previous, send)
  local canvas = ui.loader{ label = "" }
  local page
  local function mode()
    if target.desktop then
      local space = (page.width or 40) - 19
      return space > 5 and ui.fit_middle(target.machine, space) .. " " or ""
    end
    if not target.control then return "View only " end
    return (page.width or 40) < 32 and "Live " or "Interactive "
  end
  local function heading()
    local room = (page.width or 40) - ui.width(mode()) - 2
    local name, title = target.name, target.title or ""
    if title == name then title = "" end
    if target.number then title = title .. (title ~= "" and " " or "") .. "#" .. target.id end
    if title == "" then return { { " " .. name, "title" } } end
    -- On a phone the document title often distinguishes two windows of
    -- the same app. Keep both ends even when the app name won't fit.
    if ui.width(name .. title) + 3 > room then
      return { { " " .. ui.fit_middle(title, room), "title" } }
    end
    return { { " " .. name, "title" }, { " · " .. title, "text" } }
  end
  page = ui.app{
    host = host, transitions = false, footer_lines = target.desktop and 3 or 2,
    footer_divider = false, control = target.control,
    palette_title = "Mac Apps", canvas = canvas,
    body = ui.column{
      ui.status{
        left = heading,
        right = function()
          return { { mode(), target.desktop and "accent" or (target.control and "success" or "warning") } }
        end,
      },
      canvas,
    },
    keys = { F3 = "previous", F5 = target.desktop and "spotlight" or "access" },
    footer_order = { "Ctrl+P", "Esc", "F3", "F5" },
    hints = function()
      if target.desktop then
        return {
          { "Esc", "Disconnect", short = "Disconnect", action = "switch", priority = 0 },
          { "F3", "Previous app", short = "Previous", action = "previous" },
          { "F5", "Open Spotlight", short = "Spotlight", action = "spotlight", priority = 0 },
        }
      end
      local hints = { { "Esc", "Switch apps", short = "Apps", action = "switch", priority = 0 } }
      if previous then hints[#hints + 1] = { "F3", "Previous window", short = "Previous", action = "previous" } end
      if not target.control then hints[#hints + 1] = { "F5", "Enable clicks", short = "Clicks", action = "access" } end
      return hints
    end,
    actions = function()
      local items = {
        { label = target.desktop and "Disconnect" or "Switch apps", key = "Esc", section = "Apps", action = "switch" },
        { label = "Refresh image", key = "Ctrl+R", section = "View", action = "refresh" },
        { label = "Close Mac Apps", section = "Pane", action = "dismiss" },
        ui.zoom_action(host),
      }
      if target.desktop then
        items[#items + 1] = { label = "Next window in app", section = "Apps", action = "window" }
      end
      if target.control then
        items[#items + 1] = { label = "Send Escape to app", section = "Input", action = "send_escape" }
      end
      return items
    end,
    on_key = function(self, action, value)
      if action == "quit" or action == "switch" then self.closed = true
      elseif action == "dismiss" then self.closed, self.dismiss = true, true
      elseif action == "refresh" then send{ op = "refresh" }
      elseif target.desktop and (action == "spotlight" or action == "previous" or action == "window") then
        send{ op = "key", key = action }
      elseif action == "previous" and previous then self.closed, self.next = true, previous
      elseif action == "access" and not target.control then self.closed, self.access = true, true
      elseif target.control and keys[action] then send{ op = "key", key = keys[action] }
      elseif target.control and action == "text" then send{ op = "key", text = value }
      else return false end
      return true
    end,
  }
  return page
end

-- SGR positions start at 1. In a cell-only terminal use the centre of each
-- cell, never its top left edge. Keep every click outside the image in Rex.
function live.pointer(page, send, event, cw, ch, pixels)
  local x = pixels and event.col - 0.5 or (event.col - 0.5) * cw
  local y = pixels and event.row - 0.5 or (event.row - 0.5) * ch
  local row, col = math.floor(y / ch) + 1, math.floor(x / cw) + 1
  if #page.pages == 0 then
    local rect = page.viewport
    if page.control and rect and (event.up or (row >= rect.top and row < rect.top + rect.rows)) then
      send{ op = event.up and "up" or "down", button = event.button, x = x, y = y }
      return false
    end
  end
  local action = event.up and "release" or ({ [0] = "click", [32] = "drag", [64] = "wheel_up", [65] = "wheel_down" })[event.button]
  if action then return page:handle(action, row, col) end
end

local function supports_pixels(host, size)
  if (size.cell_width_px or 0) <= 0 or (size.cell_height_px or 0) <= 0 then return false end
  local info = host.block.call(terminal, "modes")
  for _, mode in ipairs(info and info.modes or {}) do
    if mode.number == 1016 then return true end
  end
  return false
end

local function loop(host, job, page, send, size, opts)
  local read = ui.input(setmetatable({}, { __index = function(_, raw) return page:binding(raw) end }), opts)
  local drawn, dirty, checked, hidden, hidden_at, hangups = {}, true, 0, false, 0, 0
  local cw, ch
  local function resize()
    local fresh = host.block.call(terminal, "size")
    if not fresh then page.closed = true return true end
    checked = os.clock()
    if size.columns ~= fresh.columns or size.rows ~= fresh.rows
      or size.cell_width_px ~= fresh.cell_width_px or size.cell_height_px ~= fresh.cell_height_px then
      size, dirty, drawn = fresh, true, {}
      return true
    end
    return false
  end
  while not page.closed and job:running() do
    local now = os.clock()
    if now - hidden_at >= 1 then
      local invisible = ui.pane_hidden()
      if invisible ~= hidden then dirty, hidden = true, invisible end
      hidden_at = now
    end
    if now - checked >= 0.1 then resize() end
    if page.closed then break end
    if dirty then
      local w, h = size.columns, size.rows
      cw = (size.cell_width_px or 0) > 0 and size.cell_width_px or 8
      ch = (size.cell_height_px or 0) > 0 and size.cell_height_px or 16
      local frame, row, col = page:frame(w, h)
      page.viewport = nil
      if not hidden and #page.pages == 0 then
        for _, box in ipairs(page.boxes) do
          if box.node == page.canvas then
            page.viewport = { top = box.y, rows = box.h, columns = box.w, cw = cw, ch = ch }
          end
        end
      end
      send{ op = "layout", viewport = page.viewport, chrome = ui.frame_delta(frame, drawn, h, row, col, w) }
      dirty = false
    end
    local started = os.clock()
    local key, value, x = read()
    hangups = key == "idle" and os.clock() - started < 0.005 and hangups + 1 or 0
    if hangups > 20 then break end
    if key == "pointer" then
      -- A different client can take over sizing while a report is in
      -- flight. Discard stale wheel, press, drag and release coordinates.
      if not resize() then
        dirty = live.pointer(page, send, value, cw, ch, opts.pixel_mouse)
      end
    elseif key and key ~= "idle" then
      dirty = page:handle(key, value, x)
    end
  end
end

function live.run(host, adapter, status, target, previous, login)
  local size = host.block.call(terminal, "size")
  if not size then return nil, "Cannot read the pane size" end
  local opts = {
    idle = "idle", text = "utf8", kitty_keys = true, bracketed_paste = true,
    pixel_mouse = supports_pixels(host, size),
    mouse = function(button, row, col, up)
      return "pointer", { button = button, row = row, col = col, up = up }
    end,
  }
  local page, problem
  ui.full_screen(status, opts, function()
    local argv, credentials = { adapter, "stream" }
    if target.desktop then
      credentials = login.read(host, opts, target.machine)
      if not credentials then return end
      size = host.block.call(terminal, "size")
      if not size then return end
    else
      argv[3], argv[4], argv[5] = tostring(target.id), tostring(target.pid), target.control and "control" or "view"
    end
    ui.render({ ui.line(size.columns, { { " Connecting…", "text" } }) }, {}, size.rows, nil, nil, size.columns)
    local job, err = host.exec.start(argv, { stdin = true })
    if not job then problem = err or "Could not start Mac Apps" return end
    local function send(command)
      local ok = job:write(host.json.encode(command) .. "\n")
      if not ok then page.closed, problem = true, "Connection closed" end
    end
    page = live.page(host, target, previous, send)
    local ok, failure = pcall(function()
      if credentials then
        send(credentials)
        credentials = nil
      end
      loop(host, job, page, send, size, opts)
      if target.desktop and job:running() then send{ op = "release" } end
    end)
    -- Join the only graphics writer before leaving the alternate screen.
    job:close_stdin()
    -- Apple may need four seconds to acknowledge virtual display release.
    local result = job:wait(target.desktop and 6 or 0.75)
    if not result then
      job:kill()
      result = job:wait(0.5)
      if not result then job:kill("SIGKILL") job:wait() end
    end
    page:shutdown()
    if target.desktop then login.drain() end
    if not ok then error(failure, 0) end
    if result and not result.ok and not page.closed then
      local line = (result.stderr or ""):match("[^\r\n]+")
      problem = ui.display(line or (target.desktop and "Remote desktop disconnected" or "Capture stopped"))
    end
  end)
  return page, problem
end

return live
