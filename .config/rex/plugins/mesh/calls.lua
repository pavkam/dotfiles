-- Calling a method from the Mesh pane: the fields of its form and what they make, the state of a call while it is
-- polled, and the document of its answer. No reads and no widgets here.
local ui, model = ...
local G = ui.glyphs -- every symbol comes from the toolkit's table, never as a character in a string
local C = {}

-- The clock of the polls, in whole seconds. Tests replace it.
function C.now() return os.time() end

-- Seconds beyond the method's own timeout until a call that answers nothing is given up, and how long a call that was
-- asked to stop may keep its answer to itself.
C.margin = 35
C.cancel_wait = 15
C.default_timeout = 60

local function one_line(text) return (ui.display((tostring(text):gsub("%s+", " "))):gsub("^ ", ""):gsub(" $", "")) end

-- How each type of a schema is typed in.
local inputs = { string = "line", url = "line", path = "line", text = "text", integer = "number", number = "number",
  boolean = "bool", enum = "choice" }

local function listed(value)
  local list = {}
  for _, item in ipairs(type(value) == "table" and value or {}) do list[#list + 1] = tostring(item) end
  return list
end

-- The parameters of a method as its form asks for them. The reply of `mesh interface` lists them; a schema names them.
function C.fields(method)
  local list, found = {}, type(method.params) == "table" and method.params or {}
  local items = {}
  if found[1] ~= nil then
    for _, item in ipairs(found) do items[#items + 1] = item end
  else
    local names = {}
    for name in pairs(found) do if type(name) == "string" then names[#names + 1] = name end end
    table.sort(names)
    for _, name in ipairs(names) do
      if type(found[name]) == "table" then
        local item = { name = name }
        for key, value in pairs(found[name]) do item[key] = value end
        items[#items + 1] = item
      end
    end
  end
  for _, item in ipairs(items) do
    if type(item) == "table" and type(item.name) == "string" then
      local kind = type(item.type) == "string" and item.type or "string"
      list[#list + 1] = { name = item.name, type = kind, input = inputs[kind] or "line", required = item.required == true,
        default = item.default, description = type(item.description) == "string" and one_line(item.description) or "",
        values = listed(item.values), schemes = listed(item.schemes), hosts = listed(item.hosts), root = item.root,
        min = type(item.min) == "number" and item.min or nil, max = type(item.max) == "number" and item.max or nil,
        max_length = type(item.max_length) == "number" and item.max_length or nil,
        min_length = type(item.min_length) == "number" and item.min_length or nil,
        pattern = type(item.pattern) == "string" and item.pattern or nil, must_exist = item.must_exist == true }
    end
  end
  return list
end

local function number_text(value)
  if value == math.floor(value) and math.abs(value) < 2 ^ 53 then return ("%d"):format(value) end
  return ("%g"):format(value)
end

-- The items of a yes or no, and of a choice. Without a default there is also "not set", so that nothing is sent by chance.
function C.choices(field)
  local list = {}
  if field.input == "bool" then
    if field.default == nil then list[#list + 1] = { label = "Not set", value = "" } end
    list[#list + 1] = { label = "Yes", value = "yes" }
    list[#list + 1] = { label = "No", value = "no" }
  else
    if field.default == nil then list[#list + 1] = { label = "Not set", value = "" } end
    for _, value in ipairs(field.values) do list[#list + 1] = { label = value, value = value } end
  end
  return list
end

-- What a field starts with: its default.
function C.initial(field)
  local default = field.default
  if default == nil then return "" end
  if field.input == "bool" then return default == true and "yes" or "no" end
  if type(default) == "number" then return number_text(default) end
  if type(default) == "table" then return "" end
  return tostring(default)
end

-- The index of the choice that holds `value`.
function C.index(field, value)
  for i, item in ipairs(C.choices(field)) do if item.value == value then return i end end
  return 1
end

-- What a field asks for, in a few words.
function C.kind(field)
  local kind = field.type
  local say = { string = "text", text = "text, several lines", integer = "whole number", number = "number", boolean = "yes or no",
    enum = "one of", url = "URL", path = "path" }
  local words = say[kind] or kind
  if kind == "url" and field.schemes and #field.schemes > 0 then words = "URL " .. table.concat(field.schemes, "/") end
  if kind == "enum" then words = "choice" end
  return words
end

-- Limits of a field, for the line under it.
function C.limits(field)
  local said = {}
  if field.min and field.max then said[1] = ("%s to %s"):format(number_text(field.min), number_text(field.max))
  elseif field.min then said[1] = "at least " .. number_text(field.min)
  elseif field.max then said[1] = "at most " .. number_text(field.max) end
  if field.min_length and field.min_length > 0 then said[#said + 1] = ("%d characters or more"):format(field.min_length) end
  -- A line has 1024 characters at most unless its schema says less, and that is nothing worth saying.
  if field.max_length and field.input ~= "text" and field.max_length < 1024 then
    said[#said + 1] = ("up to %d characters"):format(field.max_length)
  end
  if field.pattern then said[#said + 1] = "pattern " .. field.pattern end
  if field.type == "path" and field.root then said[#said + 1] = "inside " .. tostring(field.root) end
  if field.type == "path" and field.must_exist then said[#said + 1] = "must exist" end
  if field.hosts and #field.hosts > 0 then said[#said + 1] = "hosts " .. table.concat(field.hosts, ", ") end
  return table.concat(said, " " .. G.sep:pad())
end

local missing = { bool = "Choose yes or no", choice = "Choose one" }

local function trimmed(text) return (text:gsub("^%s+", ""):gsub("%s+$", "")) end

-- A value of a field as the method takes it. Returns true and the value (nil when it is left out), or false and why not.
-- Only what is obvious is checked here: the computer that runs the method checks the rest, and its words are shown as they are.
function C.value(field, raw)
  raw = raw or ""
  local input = field.input
  local text = input == "text" and raw or trimmed(raw)
  if (input == "text" and not text:find("%S")) or text == "" then
    if field.required then return false, missing[input] or "Required" end
    return true, nil
  end
  if input == "number" then
    local value = (text:match("^[+-]?%d+%.?%d*$") or text:match("^[+-]?%.%d+$")) and tonumber(text)
    if not value then return false, field.type == "integer" and "Use a whole number" or "Use a number" end
    if field.type == "integer" and value ~= math.floor(value) then return false, "Use a whole number" end
    if field.min and value < field.min then return false, "Use at least " .. number_text(field.min) end
    if field.max and value > field.max then return false, "Use at most " .. number_text(field.max) end
    return true, value
  elseif input == "bool" then
    if text == "yes" then return true, true end
    if text == "no" then return true, false end
    return false, missing.bool
  elseif input == "choice" then
    for _, value in ipairs(field.values) do if value == text then return true, text end end
    return false, "Use one of " .. table.concat(field.values, ", ")
  end
  return true, text
end

-- The parameters that a form makes from its values (by name), the reasons of the fields that are wrong (by name) and the
-- first of those fields.
function C.check(fields, values)
  local params, problems, first = {}, {}, nil
  for _, field in ipairs(fields) do
    local ok, value = C.value(field, values[field.name])
    if not ok then
      problems[field.name] = value
      first = first or field.name
    elseif value ~= nil then
      params[field.name] = value
    end
  end
  return params, problems, first
end

-- One JSON object for the call. An empty table is an array to the encoder, and the command wants an object.
function C.body(params, encode)
  if next(params) == nil then return "{}" end
  return encode(params)
end

-- Seconds, in words of a status line.
local function seconds_text(seconds)
  seconds = math.max(0, math.floor(seconds))
  if seconds < 60 then return ("%d s"):format(seconds) end
  return model.span(seconds)
end

-- How long a call may take from the moment it is sent: the method's time limit.
function C.wait(method)
  return method.timeout or C.default_timeout
end

-- How long a call took: tenths of a second while it is short.
local function took_text(seconds)
  if seconds < 10 then return ("%.1f s"):format(math.max(0, seconds)) end
  return seconds_text(seconds)
end

-- The text of a method's time limit.
function C.limit(method)
  local seconds = method.timeout or C.default_timeout
  if seconds < 60 then return ("%d s"):format(seconds) end
  if seconds % 3600 == 0 then return ("%d h"):format(seconds / 3600) end
  if seconds % 60 == 0 and seconds < 3600 then return ("%d min"):format(seconds / 60) end
  return model.span(seconds)
end

-- JSON as it is written, cut into lines. Keys keep their order and numbers their digits, since nothing is decoded.
local function string_end(text, i)
  i = i + 1
  while i <= #text do
    local c = text:sub(i, i)
    if c == "\\" then i = i + 2
    elseif c == '"' then return i
    else i = i + 1 end
  end
  return #text
end

-- The end of the value that starts at i, of an object, an array, a string or a word.
local function value_end(text, i)
  local c = text:sub(i, i)
  if c == '"' then return string_end(text, i) end
  if c == "{" or c == "[" then
    local depth = 0
    while i <= #text do
      c = text:sub(i, i)
      if c == '"' then i = string_end(text, i)
      elseif c == "{" or c == "[" then depth = depth + 1
      elseif c == "}" or c == "]" then
        depth = depth - 1
        if depth == 0 then return i end
      end
      i = i + 1
    end
    return #text
  end
  local _, stop = text:find("^[^%s,%]}:]+", i)
  return stop or i
end

-- The members of the object that `text` holds, by key: the text of each value.
function C.members(text)
  local found, i = {}, text:find("{", 1, true)
  if not i then return found end
  i = i + 1
  while i <= #text do
    local start = text:find('"', i, true)
    if not start then break end
    local stop = string_end(text, start)
    local key = text:sub(start + 1, stop - 1)
    local colon = text:find(":", stop + 1, true)
    if not colon then break end
    local from = text:find("%S", colon + 1)
    if not from then break end
    local last = value_end(text, from)
    found[key] = text:sub(from, last)
    i = last + 1
  end
  return found
end

-- The lines of a JSON text, indented by two. A text that is no JSON comes back as it is.
function C.pretty(text)
  local lines, line, depth, i, n = {}, {}, 0, 1, #text
  local indent = ""
  local function flush()
    lines[#lines + 1] = indent .. table.concat(line)
    line = {}
  end
  if not (text:find("^%s*[%[{\"%-%d]") or text:find("^%s*true") or text:find("^%s*false") or text:find("^%s*null")) then
    for row in (text .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = row end
    return lines
  end
  while i <= n do
    local c = text:sub(i, i)
    if c == '"' then
      local stop = string_end(text, i)
      line[#line + 1] = text:sub(i, stop)
      i = stop + 1
    elseif c == "{" or c == "[" then
      local close = text:match("^%s*([}%]])", i + 1)
      if close then
        line[#line + 1] = c .. close
        i = select(2, text:find("^%s*[}%]]", i + 1)) + 1
      else
        line[#line + 1] = c
        flush()
        depth, i, indent = depth + 1, i + 1, indent .. "  "
      end
    elseif c == "}" or c == "]" then
      if #line > 0 then flush() end
      if depth > 0 then depth, indent = depth - 1, indent:sub(3) end
      line[#line + 1] = c
      i = i + 1
    elseif c == "," then
      line[#line + 1] = ","
      flush()
      i = i + 1
    elseif c == ":" then
      line[#line + 1] = ": "
      i = i + 1
    elseif c:find("%s") then
      i = i + 1
    else
      line[#line + 1] = c
      i = i + 1
    end
  end
  if #line > 0 then flush() end
  return lines
end

-- The hint that names the next step of an error.
local hints = {
  unavailable = "The computer is offline or cannot be reached. Check the Nodes tab, then run the call again.",
  refused = "The computer refused the call. Check the values, and that the config.yaml of that computer lets you call it.",
}
function C.hint(code) return hints[code] end

local function decode_reply(text, decode)
  local ok, data = pcall(decode, text or "")
  if ok and type(data) == "table" then return data end
end

-- A call while its answer is polled. `state` is one of idle, starting, waiting, cancelling, ok, error and timeout.
function C.call(opts)
  local call = { state = "idle", timeout = opts.timeout or C.default_timeout, decode = opts.decode }

  -- Every place that ends a call goes through here.
  local function finish(self, state, answer)
    self.state, self.answer, self.trouble = state, answer, nil
    self.done = true
  end

  function call:begin(now)
    self.state, self.done, self.answer, self.trouble, self.id, self.cancelling = "starting", false, nil, nil, nil, nil
    self.began, self.deadline, self.cancel_asked = now, now + self.timeout + C.margin, nil
  end

  -- A reply that ends the call, whether it is ok or not.
  function call:settle(data, text, now)
    local members = C.members(text or "")
    if data.ok == true then
      finish(self, "ok", { ok = true, seconds = type(data.seconds) == "number" and data.seconds or now - self.began,
        result = members.result or "null", id = self.id })
      return
    end
    local err = type(data.error) == "table" and data.error or {}
    local detail = C.members(members.error or "").detail
    finish(self, "error", { ok = false, code = type(err.code) == "string" and err.code or "failed",
      message = type(err.message) == "string" and err.message or "The call failed", detail = detail,
      seconds = type(data.seconds) == "number" and data.seconds or nil, exit = type(data.exit) == "number" and data.exit or nil, id = self.id })
  end

  function call:failed(code, message)
    finish(self, "error", { ok = false, code = code, message = message, id = self.id })
  end

  -- The answer of `mesh call --async`: the ID of the call, or a reply that came at once (an offline computer).
  function call:sent(text, now)
    if self.done then return end
    local data = decode_reply(text, self.decode)
    if not data then return self:failed("mesh", "Mesh did not answer") end
    if type(data.error) == "string" then return self:failed("mesh", data.error) end
    if type(data.ok) == "boolean" then
      self.id = type(data.call) == "string" and data.call or nil
      return self:settle(data, text, now)
    end
    if type(data.call) ~= "string" then return self:failed("mesh", "Mesh did not name the call") end
    self.id = data.call
    if self.state == "starting" then self.state = "waiting" end
  end

  -- The answer of `mesh call --result`, read again and again until it is a reply.
  function call:polled(text, now)
    if self.done then return end
    local data = decode_reply(text, self.decode)
    if not data then
      self.trouble = "Cannot read the answer"
      return
    end
    if type(data.error) == "string" then
      -- The call is not known: waiting longer would not help.
      if data.error:find("No such call", 1, true) then return self:failed("lost", data.error) end
      self.trouble = data.error
      return
    end
    self.trouble = nil
    if type(data.ok) == "boolean" then return self:settle(data, text, now) end
    if self.state == "cancelling" then return end
    local status = tostring(data.status or "")
    self.note = status ~= "waiting" and status ~= "sent" and type(data.message) == "string" and one_line(data.message) or nil
    self.state = "waiting"
  end

  -- The user wants the call stopped. True when the command that stops it can run now, which needs the call's ID.
  function call:cancel(now)
    if self.done or self.state == "idle" then return false end
    self.cancel_asked = true
    if self.state ~= "cancelling" then
      self.before_cancel, self.state, self.cancelling = self.state, "cancelling", now + C.cancel_wait
    end
    return self.id ~= nil
  end

  -- The command that stops a call said no. The call goes on.
  function call:cancel_failed(message)
    if self.state ~= "cancelling" then return end
    self.state, self.cancel_asked, self.cancelling = self.before_cancel or "waiting", nil, nil
    self.trouble = message
  end

  -- The clock moved on.
  function call:tick(now)
    if self.done or self.state == "idle" then return end
    if self.state == "cancelling" and self.cancelling and now >= self.cancelling then
      return self:failed("cancelled", "The call was asked to stop. The computer has not answered yet.")
    end
    if now >= self.deadline then
      finish(self, "timeout", { ok = false, code = "timeout", id = self.id,
        message = ("No reply came within %s. The call may still run."):format(seconds_text(self.timeout + C.margin)) })
    end
  end

  function call:elapsed(now) return math.max(0, now - (self.began or now)) end

  -- A line for the status row, and its style.
  function call:status(now)
    local took = seconds_text(self:elapsed(now))
    if self.state == "starting" then return "sending (" .. took .. ")", "info" end
    if self.state == "waiting" then return "waiting (" .. took .. ")", "info" end
    if self.state == "cancelling" then return "cancelling (" .. took .. ")", "warning" end
    if self.state == "ok" then return "done in " .. took_text(self.answer.seconds or self:elapsed(now)), "success" end
    if self.state == "timeout" then return "no reply after " .. took, "warning" end
    if self.state == "error" then return self.answer.code == "failed" and "failed" or "failed (" .. self.answer.code .. ")", "danger" end
    return "", "muted"
  end

  return call
end

-- The document of a call: what was asked, and what came back.
function C.document(call, context, params_text)
  local fields = { { label = "Method", value = context.host .. " " .. context.interface .. "." .. context.method } }
  if call.id then fields[#fields + 1] = { label = "Call", value = call.id } end
  local sections = {}
  local answer = call.answer
  if call.state == "ok" then
    fields[#fields + 1] = { label = "Took", value = { { took_text(answer.seconds), "success" } } }
    sections[1] = { title = "Result", paragraphs = C.pretty(answer.result) }
    return { fields = fields, sections = sections }
  end
  if answer then
    fields[#fields + 1] = { label = "Error", badge = answer.code, badge_style = "danger", value = { { answer.message, "text" } } }
    if answer.seconds and answer.seconds > 0 then fields[#fields + 1] = { label = "Took", value = took_text(answer.seconds) } end
    local hint = C.hint(answer.code)
    if hint then sections[#sections + 1] = { title = "Next step", paragraphs = { hint } } end
    if answer.detail then sections[#sections + 1] = { title = "Detail", paragraphs = C.pretty(answer.detail) } end
    if call.state == "timeout" and call.id then
      sections[#sections + 1] = { title = "Later", paragraphs = { "Its reply, when it comes, is kept: mesh call --result " .. call.id } }
    end
    return { fields = fields, sections = sections }
  end
  if call.note then fields[#fields + 1] = { label = "Note", value = call.note } end
  if call.trouble then fields[#fields + 1] = { label = "Problem", value = { { call.trouble, "warning" } } } end
  if params_text then sections[1] = { title = "Sent", paragraphs = C.pretty(params_text) } end
  return { fields = fields, sections = sections }
end

-- What Ctrl+C takes from an answer: the result, or what the tool said about a failure.
function C.copy_text(call)
  local answer = call.answer
  if not answer then return end
  if answer.ok then return table.concat(C.pretty(answer.result), "\n") end
  if answer.detail then return table.concat(C.pretty(answer.detail), "\n") end
  return answer.code .. ": " .. answer.message
end

return C
