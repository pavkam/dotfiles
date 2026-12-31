local ui = ...

-- Durations in seconds. Navigation is fast, fills are slow, glows linger.
ui.motion = { fast = 0.12, base = 0.2, slow = 0.35, glow = 1.2, toast = 3.5 }

local env = os.getenv and os.getenv("REX_UI_MOTION")
local enabled = env ~= "off" and env ~= "0"

-- Reduced motion: tweens and springs jump to their targets, spinners hold still.
function ui.set_motion(on) enabled = on ~= false end
function ui.motion_enabled() return enabled end

local function clamp(t) return t < 0 and 0 or (t > 1 and 1 or t) end
ui.ease = {
  linear = function(t) return clamp(t) end,
  out_cubic = function(t) t = 1 - clamp(t) return 1 - t * t * t end,
  in_out_cubic = function(t)
    t = clamp(t)
    if t < 0.5 then return 4 * t * t * t end
    local u = -2 * t + 2
    return 1 - u * u * u / 2
  end,
  out_back = function(t)
    t = clamp(t)
    local c1 = 1.70158
    local u = t - 1
    return 1 + (c1 + 1) * u * u * u + c1 * u * u
  end,
  out_expo = function(t)
    t = clamp(t)
    return t == 1 and 1 or 1 - 2 ^ (-10 * t)
  end,
}

local tween = {}
tween.__index = tween

-- A value that eases from one number to another over a duration.
-- Times are os.clock() seconds, the clock the app passes to overlays.
function ui.tween(opts)
  local self = setmetatable({
    from = opts.from or 0, to = opts.to or 0, duration = opts.duration or ui.motion.base,
    ease = opts.ease or ui.ease.out_cubic, on_done = opts.on_done, start = opts.start or os.clock(),
  }, tween)
  if type(self.ease) == "string" then self.ease = ui.ease[self.ease] end
  return self
end

function tween:progress(now)
  if not enabled or self.duration <= 0 then return 1 end
  return clamp(((now or os.clock()) - self.start) / self.duration)
end

function tween:settled(now)
  local done = self:progress(now) >= 1
  if done and self.on_done then
    local callback = self.on_done
    self.on_done = nil
    callback(self)
  end
  return done
end

function tween:value(now)
  local t = self:progress(now)
  if t >= 1 then
    self:settled(now)
    return self.to
  end
  return self.from + (self.to - self.from) * self.ease(t)
end

-- Head somewhere new from wherever the value is now, without a jump.
function tween:retarget(to, now)
  now = now or os.clock()
  if to == self.to then return self end
  self.from, self.to, self.start = self:value(now), to, now
  return self
end

local spring = {}
spring.__index = spring

-- Exponential smoothing toward a target: half the distance closes every
-- half_life seconds. Suits counters and live readings that keep moving.
function ui.spring(value, half_life, epsilon)
  return setmetatable({ current = value or 0, target = value or 0, half_life = half_life or 0.15,
    epsilon = epsilon or 0.001, time = nil }, spring)
end

function spring:set(target, now)
  if self.time == nil then self.time = now or os.clock() end
  self.target = target
  return self
end

function spring:value(now)
  now = now or os.clock()
  local dt = self.time and now - self.time or 0
  self.time = now
  if not enabled or self.half_life <= 0 then
    self.current = self.target
  elseif dt > 0 then
    self.current = self.target + (self.current - self.target) * 2 ^ (-dt / self.half_life)
    local scale = math.max(1, math.abs(self.target))
    if math.abs(self.target - self.current) <= self.epsilon * scale then self.current = self.target end
  end
  return self.current
end

function spring:settled(now)
  return self:value(now) == self.target
end

-- Palette-relative colour steps. Each entry is an SGR parameter string for
-- ui.paint, built once per theme. Hex ends interpolate on truecolor terminals.
local ramps = {}
ui.default_ramp = { "focus", "accent", "info", "muted", "divider" }

local function hex(value)
  local r, g, b = tostring(value):match("^#(%x%x)(%x%x)(%x%x)$")
  if r then return tonumber(r, 16), tonumber(g, 16), tonumber(b, 16) end
end

function ui.ramp(roles, steps)
  roles = roles or ui.default_ramp
  steps = steps or #roles
  local key = table.concat(roles, ",") .. ":" .. steps
  local cached = ramps[key]
  if cached then return cached end
  local codes = {}
  local r1, g1, b1 = hex(roles[1])
  local r2, g2, b2 = hex(roles[#roles])
  if r1 and r2 and ui.color_depth and ui.color_depth() == 24 then
    for i = 1, steps do
      local t = steps == 1 and 0 or (i - 1) / (steps - 1)
      local function mix(a, b) return math.floor(a + (b - a) * t + 0.5) end
      codes[i] = ("38;2;%d;%d;%d"):format(mix(r1, r2), mix(g1, g2), mix(b1, b2))
    end
  else
    for i = 1, steps do
      local role = roles[math.min(#roles, math.floor((i - 1) * #roles / steps) + 1)]
      codes[i] = ui.theme[role] or (hex(role) and ui.style({ fg = role })) or ui.style(role)
    end
  end
  ramps[key] = codes
  return codes
end

local set_theme = ui.set_theme
function ui.set_theme(...)
  ramps = {}
  return set_theme(...)
end

local spinners = {
  braille = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" },
  dots = { "⣾", "⣽", "⣻", "⢿", "⡿", "⣟", "⣯", "⣷" },
  line = { "-", "\\", "|", "/" },
}
local still = { braille = "⠿", dots = "⣿", line = "-" }

-- Spinners follow the wall clock, so frame drops never slow them down.
function ui.spinner(kind, interval)
  kind = spinners[kind] and kind or "braille"
  local frames = spinners[kind]
  interval = interval or 0.08
  return {
    frames = frames,
    frame = function(_, now)
      if not enabled then return still[kind] end
      return frames[math.floor((now or os.clock()) / interval) % #frames + 1]
    end,
  }
end

-- Show a spinner where ui.divider_row has it, on a row that carries a message.
function ui.mark_line(line, columns, glyph)
  if columns < 9 then return line end
  return ui.splice(line, columns - 2, columns - 1, " " .. ui.paint(ui.theme.accent, glyph))
end

-- Replace the cells first..last of a styled line with text, keeping the styles
-- on either side. For overlays that draw over part of a rendered row.
function ui.splice(line, first, last, text)
  -- Never extend a line: clip the patch to the cells the line has.
  local cells = ui.width((line:gsub("\27%[[%d;]*m", "")))
  if first > cells or last < first then return line end
  if last > cells then
    text = ui.fit_head((text:gsub("\27%[[%d;]*m", "")), cells - first + 1)
    last = cells
  end
  local before, after, col, i, n = {}, {}, 1, 1, #line
  local active, resumed = "", false
  while i <= n do
    local s, e = line:find("^\27%[[%d;]*m", i)
    if s then
      local code = line:sub(s, e)
      active = code
      if col < first then before[#before + 1] = code elseif col > last then after[#after + 1] = code end
      i = e + 1
    else
      local char = line:match(ui.utf8_char, i) or line:sub(i, i)
      if col < first then
        before[#before + 1] = char
      elseif col > last then
        if not resumed then after[#after + 1], resumed = active, true end
        after[#after + 1] = char
      end
      col = col + ui.width(char)
      i = i + #char
    end
  end
  return table.concat(before) .. "\27[0m" .. text .. table.concat(after)
end

-- Values that ease toward each new target, keyed by widget or by any stable
-- key. The first value shows as is, so a static screen never animates.
-- Progress is monotonic by default: a step backwards (a reset) jumps.
-- A widget holds its own value, so both go together: Rex has no weak tables. The
-- list has only the values that still ease.
local own, named, moving = {}, {}, {}
function ui.animate_value(key, target, opts)
  opts = opts or {}
  local now = os.clock()
  local holder, name = named, key
  if type(key) == "table" then holder, name = key, own end
  local entry = rawget(holder, name)
  if not entry or not enabled then
    rawset(holder, name, { tween = ui.tween{ from = target, to = target, duration = 0, start = now },
      duration = opts.duration or ui.motion.slow })
    return target
  end
  local tween = entry.tween
  if target ~= tween.to then
    local current = tween:value(now)
    if opts.monotonic ~= false and target < current then
      entry.tween = ui.tween{ from = target, to = target, duration = 0, start = now }
    else
      entry.tween = ui.tween{ from = current, to = target, duration = entry.duration, ease = opts.ease or ui.ease.out_cubic, start = now }
      if not entry.moving then entry.moving, moving[#moving + 1] = true, entry end
    end
  end
  return entry.tween:value(now)
end

-- True while any value is still easing. A settled one leaves the list and stays
-- with its widget.
function ui.values_moving(now)
  if #moving == 0 then return false end
  now = now or os.clock()
  local rest = {}
  for _, entry in ipairs(moving) do
    if entry.tween:settled(now) then entry.moving = nil else rest[#rest + 1] = entry end
  end
  moving = rest
  return #rest > 0
end

-- A counter that rolls toward each new number. fmt is a string.format pattern
-- or a function; whole numbers by default.
function ui.rolling(key, number, fmt)
  local value = ui.animate_value(key, number, { monotonic = false, duration = ui.motion.base })
  if type(fmt) == "function" then return fmt(value) end
  if fmt then return string.format(fmt, value) end
  return tostring(math.floor(value + 0.5))
end

-- Lay a style under a whole drawn row, keeping the styles of its cells.
local function tint(line, code)
  return "\27[" .. code .. "m" .. line:gsub("\27%[0m", "\27[0;" .. code .. "m") .. "\27[0m"
end

-- The background steps of a change glow, richest colour tier first.
local glow_cache = {}
function ui.glow_codes()
  local depth = ui.color_depth()
  if glow_cache[depth] then return glow_cache[depth] end
  local codes
  if depth == 24 then
    -- A teal glow easing into a faint surface, then the row's own colours.
    local from, to = { 29, 74, 92 }, { 37, 43, 47 }
    codes = {}
    for i = 0, 11 do
      local t = i / 11
      local function mix(n) return math.floor(from[n] + (to[n] - from[n]) * t + 0.5) end
      codes[#codes + 1] = ("48;2;%d;%d;%d"):format(mix(1), mix(2), mix(3))
    end
  elseif depth == 256 then
    codes = { "48;5;24", "48;5;239", "48;5;238", "48;5;237", "48;5;236" }
  else
    codes = { "44", "100" }
  end
  glow_cache[depth] = codes
  return codes
end

-- The change glow for one drawn row, age seconds after the change; nil once it has faded.
function ui.glow_line(line, age)
  if age < 0 or age >= ui.motion.glow then return nil end
  local codes = ui.glow_codes()
  return tint(line, codes[math.floor(age / ui.motion.glow * #codes) + 1])
end

-- Lay the glow over drawn row y of an overlay. False once it has faded.
function ui.glow(lines, y, age)
  local line = lines[y] and ui.glow_line(lines[y], age)
  if line then lines[y] = line end
  return line ~= nil and line ~= false
end

-- Presentation is separate from layout. Always paint the latest text and
-- hit targets, fading only a surface tint. In particular a removed row never
-- leaves a readable or clickable copy of its previous contents.
local transitions = {}
transitions.__index = transitions

function ui.transitions()
  return setmetatable({}, transitions)
end

local function mark(self, y, kind, now, node)
  local change = self.active[y]
  -- Streaming data must not continuously restart the same transition.
  if not change or change.kind ~= kind or now - change.start >= ui.motion.base then
    change = { kind = kind, start = now }
    self.active[y] = change
  end
  if node then
    change.nodes = change.nodes or {}
    change.nodes[node] = true
  else
    change.nodes = nil
  end
end

local function visible(line)
  return line and line:gsub("\27%[[%d;]*m", ""):find("%S")
end

-- Observe only completed layouts. Cursor/selection moves, scrolling and
-- animation-only repaints do not count as a new data snapshot. Widgets with
-- transitions = false, such as tabs, summaries and dividers, never flash.
function transitions:observe(page, w, h, now)
  if not enabled or page.transitions == false then
    self.active, self.nodes = nil, nil
    return
  end
  local switched = self.page ~= page
  -- Returning from a dialog reveals an existing page. Never treat its
  -- backdrop as newly inserted content or reuse another page's row fades.
  local baseline = not self.nodes or self.width ~= w or self.height ~= h or (switched and self.page and self.page.is_card)
  local previous = self.nodes or {}
  local active, nodes, steady = not switched and self.active or {}, {}, {}
  self.active, self.nodes = active, nodes
  self.page, self.width, self.height = page, w, h
  local layer = page.card_layer
  if layer then w, h = layer.w, layer.rows end
  for _, box in ipairs(page.boxes or {}) do
    local node = box.node
    local prior = previous[node]
    local state = { y = box.y, h = box.h, lines = box.lines, disabled = node.disabled,
      checked = node.checked, status = node.status, rows = node.rows, count = node.rows and #node.rows }
    nodes[node] = state
    local kind
    if not prior or switched then kind = "appear"
    elseif prior.disabled ~= state.disabled then kind = state.disabled and "disable" or "enable"
    elseif prior.checked ~= state.checked or prior.status ~= state.status then kind = "change" end
    local skip = node.transitions == false or node.quiet or node.scroll or node.single_line or node.editable
    local unchanged = prior and node.rows and prior.rows == state.rows and prior.count == state.count
    for i = 1, box.h do
      local y, line = box.y + i - 1, box.lines[i]
      if box.w == w and (node.transitions == false or i == 1 and node.draw_header) then steady[y] = true end
      if not baseline and node.transitions ~= false then
        if kind and visible(line) then
          mark(self, y, kind, now, node)
        elseif not skip and not unchanged and prior and line ~= prior.lines[i] then
          local before, after = visible(prior.lines[i]), visible(line)
          if before or after then
            local removed = not after or (state.count and prior.count and state.count < prior.count)
            mark(self, y, removed and "disappear" or (before and "change" or "appear"), now, node)
          end
        end
      end
    end
  end
  for node, box in pairs(previous) do
    if not nodes[node] and node.transitions ~= false and not switched then
      for i = 1, box.h do
        local y = box.y + i - 1
        if visible(box.lines[i]) then mark(self, y, "disappear", now) end
      end
    end
  end
  -- Only the body flashes. A row that is a header, divider or footer now stays
  -- steady, whatever left it.
  local footer = page.divider_row or page.footer_offset and page.footer_offset + 1 or h + 1
  for y in pairs(active) do
    if steady[y] or y >= footer then active[y] = nil end
  end
  if baseline or not next(active) then self.active = nil end
end

local tones = {
  appear = { "#123039", "#102831", "#0e2029", "#0b1922" },
  change = { "#1a303e", "#142936", "#10222c", "#0b1922" },
  enable = { "#123a34", "#10312d", "#0d2526", "#0b1922" },
  disable = { "#35302b", "#2a2928", "#1f2225", "#101923" },
  disappear = { "#272c34", "#20252c", "#161f28", "#0b1922" },
}
local function transition_line(line, kind, step)
  local depth = ui.color_depth()
  local code
  if depth == 24 then code = ui.style{ bg24 = tones[kind][step] }
  elseif depth == 256 then code = "48;5;" .. (step < 3 and 236 or 234)
  else code = step < 3 and "2" or "" end
  if code == "" then return line end
  return tint(line, code)
end

function transitions:due(now)
  return self.active and (not enabled or not self.next_at or now >= self.next_at)
end

function transitions:paint(frame, now)
  self.next_at = nil
  if not enabled then self.active = nil end
  if not self.active then return frame end
  local output = {}
  for y = 1, self.height do output[y] = frame[y] end
  local page = self.page
  local layer = page.card_layer
  local content = layer and layer.content or frame
  local height = layer and layer.rows or self.height
  for y, change in pairs(self.active) do
    local elapsed = (now - change.start) / ui.motion.base
    if elapsed >= 1 or y > height then
      self.active[y] = nil
    else
      local line = content[y]
      if not line or line == "" then line = string.rep(" ", layer and layer.w or self.width) end
      local step = 1 + math.floor(4 * clamp(elapsed))
      self.next_at = math.min(self.next_at or math.huge, change.start + step * ui.motion.base / 4)
      local function tinted(cells) return transition_line(cells, change.kind, step) end
      line = change.nodes and page.canvas and page.canvas:changed(y, line, change.nodes, tinted) or tinted(line)
      if layer then output[layer.y + y] = layer.render(y, line)
      else output[y] = line end
    end
  end
  if not next(self.active) then self.active = nil end
  return output
end
