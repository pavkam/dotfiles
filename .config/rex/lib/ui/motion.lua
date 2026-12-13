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
local keyed = {}
function ui.animate_value(key, target, opts)
  opts = opts or {}
  local now = os.clock()
  local entry = keyed[key]
  if not entry or not enabled then
    keyed[key] = { tween = ui.tween{ from = target, to = target, duration = 0, start = now },
      duration = opts.duration or ui.motion.slow }
    return target
  end
  local tween = entry.tween
  if target ~= tween.to then
    local current = tween:value(now)
    if opts.monotonic ~= false and target < current then
      entry.tween = ui.tween{ from = target, to = target, duration = 0, start = now }
    else
      entry.tween = ui.tween{ from = current, to = target, duration = entry.duration, ease = opts.ease or ui.ease.out_cubic, start = now }
    end
  end
  return entry.tween:value(now)
end

-- True while any keyed value is still easing; settled entries keep their value.
function ui.values_moving(now)
  now = now or os.clock()
  for _, entry in pairs(keyed) do
    if not entry.tween:settled(now) then return true end
  end
  return false
end

-- A counter that rolls toward each new number. fmt is a string.format pattern
-- or a function; whole numbers by default.
function ui.rolling(key, number, fmt)
  local value = ui.animate_value(key, number, { monotonic = false, duration = ui.motion.base })
  if type(fmt) == "function" then return fmt(value) end
  if fmt then return string.format(fmt, value) end
  return tostring(math.floor(value + 0.5))
end
