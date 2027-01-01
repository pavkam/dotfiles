local ui = ...
local G = ui.glyphs

-- One short-lived notice per app, drawn in the footer's message slot. The
-- run loop calls app:expire_notice(now) and the frame asks ui.notice_message.
local kinds = {
  success = { icon = G.check, style = "success", ttl = 4 },
  info = { icon = G.info_mark, style = "info", ttl = 4 },
  warning = { icon = G.alert, style = "warning", ttl = 6 },
  error = { icon = G.cross_mark, style = "danger" },
  progress = { style = "accent" },
}
local spinner = ui.spinner("braille", 0.1)

-- Wall-clock seconds for expiry; tests replace it.
ui.notice_clock = function() return os.time() end

-- Raw input for the common modifier names used in an action's key label.
local function action_keys(label)
  local letter = label:match("^Ctrl%+(%a)$") or ui.ctrl_letter(label, "%a")
  if letter then
    local byte = letter:lower():byte()
    return { [string.char(byte - 96)] = true, ["[" .. byte .. ";5u"] = true }
  end
  return { [label] = true }
end

local function key_caption(label)
  local letter = label:match("^Ctrl%+(%a)$")
  return letter and G.key_ctrl + letter or label
end

-- text nil clears the notice. options: kind, ttl (seconds, false to keep),
-- action = { key = "Ctrl+Z", label = "Undo", run = function(app) end }.
function ui.notify(app, text, options)
  if not text or text == "" then
    app.notice, app.notice_moving = nil, nil
    return
  end
  local opts = type(options) == "string" and { kind = options } or options or {}
  local kind = kinds[opts.kind] and opts.kind or "info"
  local ttl = opts.ttl
  if ttl == nil then ttl = kinds[kind].ttl end
  if opts.action then assert(opts.action.key and opts.action.run, "A notice action needs a key and run") end
  local notice = {
    text = tostring(text), kind = kind, action = opts.action,
    keys = opts.action and action_keys(opts.action.key),
    expires = ttl and ui.notice_clock() + ttl or nil,
  }
  app.notice, app.notice_moving = notice, kind == "progress" and ui.motion_enabled()
  return notice
end

-- Plain words for raw ssh failures, newlines and URL-encoded CR/LF folded into one line.
-- "me@box: Permission denied (publickey)." becomes "Can't reach box: authentication failed (key rejected)".
local ssh_reasons = {
  -- With its methods, as only ssh says it: "(publickey,password)". The words
  -- alone, or with "(os error 13)", can be about a file.
  { "Permission denied %([%w,-]+%)", "authentication failed (key rejected)", pattern = true },
  { "Permission denied, please try again", "authentication failed (key rejected)" },
  { "Too many authentication failures", "authentication failed (too many keys)" },
  { "Host key verification failed", "host key changed or unknown" },
  { "banner exchange", "timed out" }, { "timed out", "timed out" }, { "Connection refused", "connection refused" },
  { "Could not resolve hostname", "unknown host" }, { "Name or service not known", "unknown host" },
  { "No route to host", "unreachable" }, { "Network is unreachable", "unreachable" },
  { "Connection closed by", "connection closed" }, { "Connection reset", "connection reset" },
}
-- label, when given, names the machine (the pane's own host label) instead of the address in the text.
function ui.readable_error(text, label)
  text = tostring(text or "")
  text = text:gsub("%%0[Dd]%%0[Aa]", " "):gsub("%%0[AaDd]", " "):gsub("[\r\n]+", " "):gsub("%s%s+", " ")
  text = text:match("^%s*(.-)%s*$")
  if text:find("[Errno 13] Permission denied", 1, true) then
    return "Access denied. Check file and folder permissions."
  end
  for _, entry in ipairs(ssh_reasons) do
    if text:find(entry[1], 1, not entry.pattern) then
      local host = text:match("[%w._-]+@([%w._-]+):") or text:match("Connection to ([%w._:-]+) ")
        or text:match("hostname ([%w._-]+)") or text:match("host ([%w._-]+)")
      host = label or (host and host:gsub(":%d+$", ""))
      return (host and ("Can't reach " .. host .. ": ") or "Can't connect: ") .. entry[2]
    end
  end
  return text
end

-- Returns true when the notice changed and the frame needs a redraw.
function ui.expire_notice(app, now)
  local notice = app.notice
  if not notice then return false end
  if notice.expires and ui.notice_clock() >= notice.expires then
    app.notice, app.notice_moving = nil, nil
    return true
  end
  if notice.kind == "progress" then
    app.notice_moving = ui.motion_enabled()
    local frame = spinner:frame(now)
    if frame ~= notice.frame then notice.frame = frame return true end
  end
  return false
end

-- The footer message for the active notice: { text = ..., style = ... }.
function ui.notice_message(app)
  local notice = app.notice
  if not notice then return end
  local kind = kinds[notice.kind]
  local icon = tostring(kind.icon or notice.frame or spinner:frame(0))
  local text = icon .. " " .. (notice.kind == "error" and ui.readable_error(notice.text) or notice.text)
  if notice.action then
    text = text + G.sep + (key_caption(notice.action.key) .. " " .. (notice.action.label or "Undo"))
  end
  return { text = text, style = kind.style }
end

-- Keep the footer height while a notice shows: the regular hints keep their
-- rows and the notice replaces the last one. A one-row footer keeps Actions.
function ui.notice_footer(columns, options, message)
  local hits = options.hits or {}
  options.hits = {}
  local base = ui.footer(columns, options)
  if #base <= 1 then
    options.hits, options.message, options.wrap = hits, message, false
    options.fit_message = ui.fit_head
    return ui.footer(columns, options)
  end
  for _, hit in ipairs(options.hits) do
    if hit.row < #base then hits[#hits + 1] = hit end
  end
  local available = columns - (options.count_width or 0) - ((options.count_width or 0) > 0 and 1 or 0)
  available = math.max(0, available)
  base[#base] = ui.row{ height = 1, cells = available, ui.label{ text = { message.text, message.style } } }
  return base
end

-- The divider row with the notice inset at its left: " ✓ Copied … ────".
function ui.notice_row(message)
  return ui.component({ height = 1 }, { build = function(_, columns)
    local inset = columns >= 3 and 1 or 0
    local room = columns - inset * 2
    local used = math.min(ui.width(ui.text(message.text)), math.max(0, room - 2))
    local row = ui.row{ ui.spacer{ width = inset }, ui.label{ text = { message.text, message.style }, width = used } }
    if room - used >= 2 then row[3], row[4] = ui.spacer{ width = 1 }, ui.fill{ style = "divider" } end
    row[#row + 1] = ui.spacer{ width = inset }
    return row
  end })
end

function ui.notice_divider(columns, message)
  return ui.compose(ui.notice_row(message), columns, 1)[1]
end

-- The action name for a notice's key, checked before the app's own keys.
function ui.notice_binding(app, raw)
  local notice = app.notice
  if notice and notice.keys and notice.keys[raw] then return "notice_action" end
end

-- Runs the notice action. Any other key dismisses the notice, so the hints
-- under it return once the user moves on; progress stays until replaced.
function ui.notice_handle(app, key)
  local notice = app.notice
  if not notice or key == nil or key == "idle" then return false end
  if key == "notice_action" then
    app.notice, app.notice_moving = nil, nil
    if notice.action then notice.action.run(app) end
    return true
  end
  if key ~= "release" and key ~= "drag" and notice.kind ~= "progress" then
    app.notice, app.notice_moving = nil, nil
  end
  return false
end
