-- The tabby in the header, 14 by 4 cells. It blinks, looks around, purrs, sends a heart, naps,
-- wakes with a start and chases a butterfly, in a 20 second routine at 6 steps a second.
-- After a minute without input it naps until the next key, so an idle menu stops drawing.
local ui = ...
local cat = { width = 14, height = 4 }

local CYCLE, STEP, NAP, REST = 120, 1 / 6, 70, 60
local function ink(fg, fg256, fg24) return ui.style{ fg = fg, fg256 = fg256, fg24 = fg24 } end
local fur, tail_ink, eye, nose, bean = ink("yellow", 215, "#ffb05c"), ink("bright_red", 209, "#ff8048"),
  ink("green", 120, "#78eb8c"), ink("magenta", 205, "#ff6ea0"), ink("bright_magenta", 218, "#ffafcd")
local TAILS = { { "  ,", " / ", "_/  " }, { "  )", " | ", "__/ " }, { "'  ", " \\ ", "__/ " }, { "   ", "   ", "__) " } }
local FLICK = { 0, 0, 1, 2, 2, 1, 0 }
local STARS = { "·", "✦", "✧", "✦", "·" }

-- What it does at step t: ears, eyes, gaze, tail pose, paws and sky { column, text, style }.
local function scene(t)
  t = t % CYCLE
  local ears, eyes, look, tail, paws, sky = "/\\_/\\", "o.o", 0, 0, '  (")(")', {}
  local function flick(from) return FLICK[t - from + 1] or 0 end
  if t < 18 then -- idle: blink, flick the tail
    if t == 4 or t == 15 then eyes = "-.-" end
    tail = flick(8)
  elseif t < 30 then -- look around
    look = t < 23 and -1 or t < 25 and 0 or 1
    if t == 24 then eyes = "-.-" end
  elseif t < 42 then -- purr: ear twitch, happy eyes, sparkles
    if t == 30 or t == 31 or t == 34 then ears = "/|_/\\" end
    if t >= 33 then
      eyes = "^.^"
      sky = { { 1, STARS[(t - 33) % 5 + 1], "yellow" }, { 6, STARS[(t - 31) % 5 + 1], "magenta" },
        { 10, STARS[(t - 35) % 5 + 1], "bright_yellow" } }
    end
  elseif t < 54 then -- a heart floats up and away
    if t < 50 then eyes = "^.^" end
    local k = t - 42
    sky = { { 7 + math.floor(k / 2), k < 8 and "♥" or "♡", "red" } }
  elseif t < 78 then -- nap: z's drifting up, tail round the paws
    eyes, tail = "-.-", 3
    local k = t - 54
    sky = { { 8, "z", "blue" } }
    if k >= 8 then sky[2] = { 10, "Z", "bright_blue" } end
    if k >= 16 then sky[3] = { 12, "z", "cyan" } end
    local drifting = sky[math.floor(k / 4) % #sky + 1]
    drifting[1] = drifting[1] + math.floor(k / 3) % 2 - 1
  elseif t < 84 then -- wakes with a start
    eyes = t < 80 and "o.O" or t < 82 and "O.O" or "o.o"
    if t >= 80 and t < 82 then ears, sky = "/|_/|", { { 9, "!", "red" } } end
  elseif t < 108 then -- a butterfly drifts by; eyes follow, then a swat
    local k = t - 84
    local x = 12 - math.floor(k / 2)
    if x >= 0 then
      sky = { { x, k % 4 < 2 and "ʚɞ" or "}{", "magenta" } }
      look = x > 8 and 1 or x < 4 and -1 or 0
    end
    if t >= 102 and t < 106 then eyes, paws = ">.<", '(")_(")_' end
  else -- settle: tail flick, blink, a twinkle
    tail = flick(109)
    if t == 114 then eyes = "-.-" end
    sky = { { 2, ({ "·", "✧", "·" })[math.floor((t - 108) / 4) + 1], "bright_yellow" } }
  end
  return ears, eyes, look, tail, paws, sky
end

-- Four rows of spans at step t.
function cat.rows(t)
  local ears, eyes, look, pose, paws, sky = scene(t)
  local air, at = {}, 0
  for _, thing in ipairs(sky) do
    if thing[1] >= at then
      air[#air + 1] = { "", width = thing[1] - at }
      air[#air + 1] = { thing[2], thing[3] }
      at = thing[1] + ui.width(thing[2])
    end
  end
  local tail = TAILS[pose + 1]
  local left, right = look < 0 and "" or look > 0 and "  " or " ", look < 0 and "  " or look > 0 and "" or " "
  local feet = {}
  for char in paws:gmatch(".") do feet[#feet + 1] = { char, char == '"' and bean or fur } end
  feet[#feet + 1] = { tail[3], tail_ink }
  return {
    air,
    { { "  " .. ears .. " ", fur }, { tail[1], tail_ink } },
    { { " (" .. left, fur }, { eyes:sub(1, 1), eye }, { eyes:sub(2, 2), nose }, { eyes:sub(3, 3), eye },
      { right .. ") ", fur }, { tail[2], tail_ink } },
    feet,
  }
end

-- DOTFILES_CAT wins, else shell.cat of config.yaml as the settings module mirrors it. Read once.
local function configured()
  local env = os.getenv("DOTFILES_CAT")
  if env then return env ~= "0" end
  local base = os.getenv("XDG_CACHE_HOME") or ((os.getenv("HOME") or "") .. "/.cache")
  local file = io.open(base .. "/dotfiles/config.json", "r")
  if not file then return true end
  local text = file:read("*a")
  file:close()
  local ok, settings = pcall(rex.json.decode, text)
  return not (ok and type(settings) == "table" and type(settings.shell) == "table" and settings.shell.cat == false)
end
local shown = configured()
function cat.enabled() return shown end

local born, awake = os.clock(), os.clock()
function cat.wake(now)
  if now - awake >= REST then born = now - 78 * STEP end -- it wakes with a start
  awake = now
end

-- The step to show now and when the next one is due (nil at rest).
function cat.step(now)
  if not ui.motion_enabled() then return 0 end
  if now - awake >= REST then return NAP end
  local t = math.floor((now - born) / STEP)
  return t, born + (t + 1) * STEP
end

return cat
