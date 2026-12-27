local ui = ...
local login = {}
local terminal = "com.superlogical.terminal"
local keys = {
  ["\3"] = "quit", ["\4"] = "quit", ["\13"] = "open", ["\10"] = "open", ["[13u"] = "open",
  ["\8"] = "erase", ["\127"] = "erase", ["[127u"] = "erase", ["\21"] = "clear",
  ["\9"] = "tab", ["[Z"] = "tab", ["[A"] = "account", ["[B"] = "password",
}

-- Keep this form out of the editor, search, undo, selection and copy handlers.
-- Nothing draws the password or its length, even for one frame.
local function frame(form, w, h)
  local hits, result, fields = {}, {}, {}
  local footer = ui.footer(w, { wrap = true, max_lines = 3, hits = hits,
    order = { "Tab", "Enter", "Esc" }, hints = {
      { "Tab", "Field", action = "tab" },
      { "Enter", "Sign in", "success", action = "submit", priority = 0 },
      { "Esc", "Cancel", action = "quit", priority = 0 },
    } })
  local rows = h - #footer
  local function line(row, text, style)
    result[row] = ui.line(w, { { " " .. text, style } })
  end
  line(1, "Remote desktop", "title")
  if rows >= 5 then line(2, ui.fit_middle(form.machine, w - 2), "accent") end
  local first = rows >= 7 and 4 or math.max(2, math.min(3, rows - 2))
  local function field(row, name, label, value)
    local current = form.focus == name
    fields[row] = name
    local prefix = (current and "› " or "  ") .. label .. " "
    result[row] = ui.line(w, { { prefix, current and "focus" or "text" },
      { ui.fit_tail(value, w - ui.width(prefix) - 1), "text" } },
      { background = current and "selection" or "input" })
  end
  field(first, "account", w < 27 and "User" or "Account",
    form.account ~= "" and form.account or (w < 27 and "Current" or "Current Mac user"))
  field(first + 1, "password", "Password", form.password ~= "" and "••••••" or "")
  if form.warning then
    line(first + 2, form.warning, "warning")
  else
    local help = ui.wrap_words("A locked Mac may need a different user.", math.max(1, w - 2))
    local at = first + 2 + (rows >= first + 2 + #help and 1 or 0)
    for i, text in ipairs(help) do
      if at + i - 1 <= rows then line(at + i - 1, text, "text") end
    end
  end
  for i, text in ipairs(footer) do result[rows + i] = text end
  return result, function(event, size, pixels)
    if event.up or event.button ~= 0 then return end
    local row, col = event.row, event.col
    if pixels then
      row = math.floor((row - 1) / math.max(1, size.cell_height_px)) + 1
      col = math.floor((col - 1) / math.max(1, size.cell_width_px)) + 1
    end
    for _, hit in ipairs(hits) do
      if row == rows + hit.row and col >= hit.first and col <= hit.last then return hit.action end
    end
    return fields[row]
  end
end

-- Leave raw mode only after the terminal's input queue goes quiet. The reader
-- and its buffered escape sequences belong to the form alone.
function login.drain()
  local quiet = 0
  while quiet < 2 do quiet = io.read(1) and 0 or quiet + 1 end
end

function login.read(host, opts, machine)
  local form = { machine = machine, account = "", password = "", focus = "password" }
  local read, drawn, hangups = ui.input(keys, opts), {}, 0
  local columns, rows
  local function size() return host.block.call(terminal, "size") end
  while true do
    local box = size()
    if not box then break end
    if columns ~= box.columns or rows ~= box.rows then
      columns, rows, drawn = box.columns, box.rows, {}
    end
    local view, hit = frame(form, box.columns, box.rows)
    ui.render(view, drawn, box.rows, nil, nil, box.columns)
    local started = os.clock()
    local key, value = read()
    hangups = key == "idle" and os.clock() - started < 0.005 and hangups + 1 or 0
    if hangups > 20 then break end
    if key == "pointer" then
      local now = size()
      if not now then break end
      if now.columns == box.columns and now.rows == box.rows
        and now.cell_width_px == box.cell_width_px and now.cell_height_px == box.cell_height_px then
        key = hit(value, now, opts.pixel_mouse)
      end
    end
    if key and key ~= "idle" then form.warning = nil end
    local focus = form.focus
    if key == "quit" then break
    elseif key == "tab" then form.focus = focus == "password" and "account" or "password"
    elseif key == "account" or key == "password" then form.focus = key
    elseif key == "open" and focus == "account" then form.focus = "password"
    elseif key == "open" or key == "submit" then
      if form.password ~= "" then
        login.drain()
        return { account = form.account, password = form.password }
      end
      form.focus, form.warning = "password", "Enter a password"
    elseif key == "erase" then form[focus] = form[focus]:gsub("[^\128-\191][\128-\191]*$", "")
    elseif key == "clear" then form[focus] = ""
    elseif key == "text" or key == "insert" then
      if ui.display(value) ~= value or #form[focus] + #value > 1024 then
        form[focus], form.warning = "", "Check the input"
      else
        form[focus] = form[focus] .. value
      end
    end
  end
  login.drain()
end

return login
