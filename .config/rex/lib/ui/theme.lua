local ui = ...
local esc = "\27["
-- Rex resolves these ANSI slots in the displaying terminal, including over SSH.
ui.palette = {}
for i, name in ipairs({ "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white" }) do
  ui.palette[name], ui.palette["bright_" .. name] = i - 1, i + 7
end
local defaults = {
  text = "39",
  bright = "bright_white",
  muted = "bright_black",
  title = { bold = true },
  -- Underline is reserved for accelerators and links.
  heading = { bold = true },
  table_heading = { bold = true, fg = "bright_black" },
  help_section = { bold = true },
  faint = { dim = true, fg = "bright_black" },
  -- Panels, cards and dialogs. 16-colour terminals get no fill and rely on a border.
  raised = { bg256 = 235, bg24 = "#25272a" },
  input = { bg = "black", bg256 = 233, bg24 = "#101820" },
  -- The selected row of a view without focus: dimmer, so the focused view stands out.
  selection_inactive = { bg = "black", bg256 = 236, bg24 = "#272b2d" },
  border = { dim = true, fg = "bright_black" },
  border_focus = "cyan",
  -- Ordinary shortcut ink. Toggles use state colors and destructive actions use danger.
  key = { bold = true, fg = "cyan" },
  -- Sequential load ramp, low to high.
  chart_1 = { dim = true, fg = "cyan" },
  chart_2 = "cyan",
  chart_3 = "yellow",
  chart_4 = "red",
  -- Categorical series.
  series_1 = "cyan",
  series_2 = "magenta",
  series_3 = "yellow",
  series_4 = "green",
  series_5 = "blue",
  series_6 = "bright_red",
  accent = "cyan",
  accelerator = { bold = true, underline = true, fg = "bright_yellow" },
  focus = { bold = true, fg = "bright_cyan" },
  success = "green",
  warning = "yellow",
  danger = "red",
  info = "blue",
  special = "magenta",
  active = { bold = true, underline = true, fg = "cyan" },
  match = { bold = true, underline = true, fg = "bright_yellow" },
  selected = { bold = true, fg = "bright_white" },
  selected_muted = "white",
  -- The selected row: an accent tint on 256-colour and truecolor terminals, grey on 16.
  -- 15% cyan over a dark background keeps every text role legible (see tests/ui.lua).
  selection = { bg = "bright_black", bg256 = 237, bg24 = "#2d3738" },
  tab_text = "black",
  tab_background = { bg = "bright_cyan" },
  search = { reverse = true, fg = "cyan" },
  cursor = { reverse = true },
  text_selection = { fg = "black", bg = "bright_cyan" },
  divider = { dim = true, fg = "bright_black" },
  button = { bold = true, reverse = true, fg = "cyan" },
  -- A focused destructive button in a confirmation.
  button_danger = { bold = true, reverse = true, fg = "red" },
}
local function color(value, background)
  local slot = ui.palette[value]
  if slot then return tostring((slot < 8 and 30 or 90) + slot % 8 + (background and 10 or 0)) end
  if type(value) == "number" then
    assert(value >= 0 and value <= 255 and value % 1 == 0, "Expected palette index 0..255")
    return (background and "48;5;" or "38;5;") .. value
  end
  assert(type(value) == "string" and value:match("^#%x%x%x%x%x%x$"), "Expected a palette name, index or #RRGGBB")
  return (background and "48;2;" or "38;2;")
    .. table.concat(
      { tonumber(value:sub(2, 3), 16), tonumber(value:sub(4, 5), 16), tonumber(value:sub(6), 16) },
      ";"
    )
end

-- 16, 256 or 24 (truecolor). REX_COLOR_DEPTH overrides the terminal's own report.
local depth
function ui.color_depth()
  if depth then return depth end
  local getenv = os and os.getenv or function() end
  local forced = tonumber(getenv("REX_COLOR_DEPTH") or "")
  local colorterm, term = (getenv("COLORTERM") or ""):lower(), (getenv("TERM") or ""):lower()
  if forced == 16 or forced == 256 or forced == 24 then depth = forced
  elseif colorterm == "truecolor" or colorterm == "24bit" or term:find("direct", 1, true) then depth = 24
  elseif term:find("256color", 1, true) then depth = 256
  else depth = 16 end
  return depth
end

-- Pick the richest variant the terminal supports: fg24, then fg256, then fg.
local function tier(spec, key)
  local d = ui.color_depth()
  if d == 24 and spec[key .. "24"] ~= nil then return spec[key .. "24"] end
  if d ~= 16 and spec[key .. "256"] ~= nil then return spec[key .. "256"] end
  return spec[key]
end

-- Only trusted style codes reach SGR. Widget data is always plain text.
function ui.style(spec)
  if type(spec) == "table" then
    local codes = {}
    if spec.bold then codes[#codes + 1] = "1" end
    if spec.dim then codes[#codes + 1] = "2" end
    if spec.italic then codes[#codes + 1] = "3" end
    if spec.underline then codes[#codes + 1] = "4" end
    if spec.reverse then codes[#codes + 1] = "7" end
    local fg, bg = tier(spec, "fg"), tier(spec, "bg")
    if fg then codes[#codes + 1] = color(fg) end
    if bg then codes[#codes + 1] = color(bg, true) end
    return table.concat(codes, ";")
  end
  spec = tostring(spec or "text")
  if ui.palette[spec] or spec:sub(1, 1) == "#" then return color(spec) end
  if spec:match("^%d[%d;]*$") then return spec end
  assert(ui.theme[spec], "Unknown style " .. spec)
  return ui.theme[spec]
end

local status_backgrounds = { "tab_background", "selection" }
local status_inks = { "tab_text", "selected" }
local status_fills = {}

-- Pass 16, 256 or 24 to force a colour tier (nil detects it again), then rebuild the theme.
function ui.set_color_depth(value, overrides)
  assert(value == nil or value == 16 or value == 256 or value == 24, "Expected a colour depth of 16, 256 or 24")
  depth = value
  ui.set_theme(overrides or ui.theme_overrides)
end

function ui.set_theme(overrides)
  ui.theme_overrides = overrides
  local theme = {}
  for key, spec in pairs(defaults) do theme[key] = ui.style(spec) end
  for key, spec in pairs(overrides or {}) do
    theme[key] = ui.style(spec)
  end
  ui.theme = theme
  for i, role in ipairs(status_backgrounds) do
    local spec = (overrides or {})[role] or defaults[role]
    status_fills[i] = type(spec) == "table" and tier(spec, "bg") or nil
  end
  ui.selection = { background = theme.selection, marker = theme.focus, text = theme.selected,
    edge = status_fills[2] and color(status_fills[2]) or theme.muted }
  ui.table_heading_style = theme.table_heading
end
ui.set_theme()

function ui.text(value)
  if value == nil then return "" end
  return ui.display(tostring(value))
end

-- What a span shows now. One with a live function is asked again in every frame,
-- once however many times it is measured and painted, so its query keeps an
-- observer. A row can therefore be built long before it is drawn.
-- The page remembers what it read in this frame. The span knows no page, so a
-- row that is kept never keeps a closed page.
function ui.note_span(span, now)
  local page = ui.drawing
  if not page then return now end
  local seen = page.live_spans
  if not seen or seen.pass ~= page.query_pass then
    seen = { pass = page.query_pass, now = {} }
    page.live_spans = seen
  end
  seen.now[span] = now
  return now
end

function ui.current_span(span)
  if type(span) ~= "table" or not span.live then return span end
  local page = ui.drawing
  local seen = page and page.live_spans
  local now = seen and seen.pass == page.query_pass and seen.now[span]
  return now or ui.note_span(span, span.live())
end

-- An opaque span keeps its own background inside a filled row. A span with a
-- width is a column: it is cut or padded to that many cells, on the side that
-- align leaves free. fill repeats a glyph over the free cells in place of blanks,
-- for bars, tracks and rules.
local fill_glyphs = {}
local function free_cells(n, fill)
  if n < 1 then return "" end
  if not fill then return string.rep(" ", n) end
  local glyph = fill_glyphs[fill]
  if not glyph then
    glyph = { text = ui.text(fill) }
    glyph.size = math.max(1, ui.width(glyph.text))
    fill_glyphs[fill] = glyph
  end
  if glyph.size == 1 then return string.rep(glyph.text, n) end
  return string.rep(glyph.text, math.floor(n / glyph.size)) .. string.rep(" ", n % glyph.size)
end
local function unpack_span(span)
  if type(span) ~= "table" then return ui.text(span) end
  local now = ui.current_span(span)
  if type(now) ~= "table" then now = { now, span[2] } end
  if now[1] == "" and span.width then return free_cells(span.width, span.fill), now[2], span.opaque end
  local text = ui.text(now[1])
  if span.width then
    text = ui.fit_head(text, span.width)
    local spare = span.width - ui.width(text)
    local left = ui.align_offset(span.align, spare)
    text = free_cells(left, span.fill) .. text .. free_cells(spare - left, span.fill)
  end
  return text, now[2], span.opaque
end

-- The text that a span shows, as it is drawn.
function ui.span_text(span) return (unpack_span(span)) end

function ui.measure(spans)
  local n = 0
  for _, span in ipairs(spans) do
    local text = unpack_span(span)
    n = n + ui.width(text)
  end
  return n
end

-- The solid join takes its ink from the preceding fill and its background
-- from the following fill. Later fields use a thin chevron on the terminal.
function ui.statusline(columns, segments, icons, divider)
  local fields, remaining = {}, columns
  for _, segment in ipairs(segments) do
    local label = ui.text(segment.text)
    if label ~= "" then
      local join = #fields > 0 and 1 or 0
      local room = remaining - join
      local size = ui.width(label)
      if room <= 0 or (join > 0 and room < math.min(6, size)) then break end
      local fit = segment.tail and ui.fit_tail or ui.fit_head
      label = fit(label, room)
      fields[#fields + 1] = { label = label, icon = segment.icon, style = segment.style }
      remaining = room - ui.width(label)
      if size > room then break end
    end
  end
  local cap = status_fills[#fields] and remaining > 0
  if cap then remaining = remaining - 1 end
  local left_cap = divider and #fields > 0 and remaining > 0
  if left_cap then remaining = remaining - 1 end
  for _, field in ipairs(fields) do
    local icon = icons ~= false and ui.text(field.icon) or ""
    if icon ~= "" and remaining >= ui.width(icon) + 1 then
      field.label = icon .. " " .. field.label
      remaining = remaining - ui.width(icon) - 1
    end
  end
  local out = {}
  for i, field in ipairs(fields) do
    local fill = status_fills[i]
    if remaining >= 2 then
      field.label = " " .. field.label .. " "
      remaining = remaining - 2
    end
    local ink = ui.style(status_inks[i] or field.style)
    if status_backgrounds[i] then ink = ink .. ";" .. ui.theme[status_backgrounds[i]] end
    out[#out + 1] = ui.paint(ink, field.label)
    if i < #fields or cap then
      local join = icons == false and "›" or fill and "" or ""
      local edge = fill and ui.style{ fg = fill } or ui.theme.muted
      if i < #fields and status_backgrounds[i + 1] then edge = edge .. ";" .. ui.theme[status_backgrounds[i + 1]] end
      out[#out + 1] = ui.paint(edge, join)
    end
  end
  if divider then
    local rule = ui.line(remaining, { string.rep("─", remaining) }, { style = divider })
    local tip = left_cap and ui.paint(status_fills[1] and color(status_fills[1]) or ui.theme.muted,
      icons == false and "‹" or "") or ""
    return rule .. tip .. table.concat(out)
  end
  return table.concat(out) .. string.rep(" ", math.max(0, remaining))
end

function ui.align_offset(align, spare)
  if spare <= 0 then return 0 end
  if align == "right" then return spare end
  if align == "center" then return math.floor(spare / 2) end
  return 0
end

-- Clip before adding SGR. Pad to the entire rectangle so adjacent widgets align.
function ui.line(columns, spans, options)
  if columns <= 0 then return "" end
  local opts = options or {}
  local base = opts.background and ui.style(opts.background)
  local out, used = {}, 0
  for _, span in ipairs(spans) do
    if used >= columns then break end
    local text, style, opaque = unpack_span(span)
    local fitted = ui.fit_head(text, columns - used)
    if fitted ~= "" then
      local code = ui.style(style or opts.style)
      -- Muted ink and the row fill share the same terminal slot.
      if (base == ui.theme.selection or base == ui.theme.selection_inactive)
        and (code == ui.theme.muted or code == ui.theme.divider or code == ui.theme.faint) then
        code = ui.theme.selected_muted
      end
      if opts.bold and code:match("^%d+") ~= "1" then code = "1;" .. code end
      out[#out + 1] = ui.paint(code .. (base and not opaque and ";" .. base or ""), fitted)
      used = used + ui.width(fitted)
    end
    if fitted ~= text then break end
  end
  local left = ui.align_offset(opts.align, columns - used)
  local function pad(n)
    local spaces = string.rep(" ", n)
    return base and n > 0 and esc .. base .. "m" .. spaces .. esc .. "0m" or spaces
  end
  return pad(left) .. table.concat(out) .. pad(columns - used - left)
end

function ui.resolve(value, ...)
  if type(value) == "function" then return value(...) end
  return value
end

function ui.widget(options, methods) return setmetatable(options or {}, { __index = methods }) end

-- Icon registry: one vocabulary of kinds in three sets. Nerd Font glyphs need a
-- patched font; unicode uses symbols that DejaVu Sans Mono and most terminal
-- fonts carry; ascii works anywhere. Use them through ui.Glyph, which knows the room each needs, so text
-- after an icon never jitters. Plugins choose a set with ui.set_icons.
local function encode(code)
  if code < 0x80 then return string.char(code) end
  if code < 0x800 then return string.char(0xC0 + math.floor(code / 64), 0x80 + code % 64) end
  if code >= 0x10000 then
    return string.char(0xF0 + math.floor(code / 262144), 0x80 + math.floor(code / 4096) % 64, 0x80 + math.floor(code / 64) % 64, 0x80 + code % 64)
  end
  return string.char(0xE0 + math.floor(code / 4096), 0x80 + math.floor(code / 64) % 64, 0x80 + code % 64)
end
local icon_sets = { nerd = 1, unicode = 2, ascii = 3 }
ui.icons = {}
-- The spaces that "text" + glyph + "text" puts around a glyph (see ui.Glyph), for each set: { before, after }.
-- A glyph with room of its own joins with none, a big or overhanging one with more. Default: one each side.
ui.icon_space = {}
-- kind = { nerd, unicode, ascii, ... }; a number is a Nerd Font codepoint. Glyphs may be any width: an emoji is
-- two cells, a key name several. Spacing, all optional, in every set unless named for one:
--   before, after        spaces before and after (default 1 and 1; 0 for a glyph that sits tight, like a key cap)
--   nerd_before, nerd_after   the same in the Nerd Font set only, for glyphs it draws wider than their cell
function ui.register_icon(kind, nerd, unicode, ascii, spec)
  local glyphs = { type(nerd) == "number" and encode(nerd) or nerd, unicode, ascii }
  for _, glyph in ipairs(glyphs) do assert(type(glyph) == "string" and glyph ~= "", "Icon " .. kind .. " needs a glyph in every set") end
  spec = spec or {}
  local before, after = spec.before or 1, spec.after or 1
  local nerd_after = spec.nerd_after or after
  ui.icons[kind] = glyphs
  ui.icon_space[kind] = { nerd = { spec.nerd_before or before, nerd_after }, unicode = { before, after }, ascii = { before, after } }
end
for kind, glyphs in pairs({
  codex = { 0xF121, "⌘", "C", nerd_after = 2 }, claude = { 0xF069, "✳", "*", nerd_after = 2 }, shell = { 0xF489, "›", ">" },
  gemini = { 0xF0E7, "✦", "G", nerd_after = 2 }, copilot = { 0xF4B8, "◉", "P", nerd_after = 2 }, opencode = { 0xF1B2, "▣", "O", nerd_after = 2 },
  cursor = { 0xF245, "➤", ">", nerd_after = 2 }, key = { 0xF084, "⚿", "K" }, subscription = { 0xF09D, "▤", "$" },
  aider = { 0xF0D0, "✧", "A", nerd_after = 2 }, crush = { 0xF004, "♥", "H", nerd_after = 2 }, pi = { "π", "π", "p" },
  vibe = { 0xF001, "♫", "V", nerd_after = 2 }, agent = { 0xF007, "♙", "@", nerd_after = 2 },
  project = { 0xF503, "◈", "#" }, lane = { 0xF0DB, "◇", "=" }, task = { 0xF0AE, "▪", "-" },
  comment = { 0xF075, "›", ">" }, progress = { 0xF0E8, "⊞", "+" }, repo = { 0xF401, "⊟", "R" },
  home = { 0xF015, "⌂", "~" }, git = { 0xF1D3, "⋎", "G" },
  github = { 0xF09B, "G", "G" }, gitlab = { 0xF296, "L", "L" }, log = { 0xF489, "≡", ">" },
  branch = { 0xE725, "⋎", "Y" }, commit = { 0xF417, "●", "o" }, folder = { 0xF07B, "▸", "/" },
  merge = { 0xF419, "⋈", "M" }, author = { 0xF007, "♙", "A" }, worktree = { 0xF1BB, "♧", "W" },
  review = { 0xF407, "⇄", "P" }, issue = { 0xF41B, "◉", "I" }, run = { 0xF04B, "▶", ">" },
  folder_open = { 0xF07C, "▾", "/" }, file = { 0xF016, "▫", "-" }, process = { 0xF489, "⚙", ">" },
  link = { 0xF0C1, "↗", "@" }, other = { 0xF1B2, "◇", "?" },
  storage = { 0xF0A0, "▣", "B" }, visible = { 0xF06E, "◉", "v" },
  port = { 0xF1E6, "⇄", ":" }, host = { 0xF233, "⌂", "@" }, ["local"] = { 0xF109, "⌂", "~" },
  remote = { 0xF233, "⇅", "@" }, pin = { 0xF08D, "✦", "*" }, history = { 0xF1DA, "↻", "h" },
  time = { 0xF017, "◷", "t" }, notification = { 0xF0E0, "✉", "!" }, ready = { 0xF10C, "○", "o" },
  success = { 0xF00C, "✓", "+" }, warning = { 0xF071, "▲", "!" }, error = { 0xF057, "✗", "x" },
  info = { 0xF05A, "◉", "i" }, refresh = { 0xF021, "↻", "r" }, close = { 0xF00D, "×", "x" },
  search = { 0xF002, "⌕", "/" }, help = { 0xF059, "?", "?" },
  rocket = { 0xF135, "↑", "^" },
  -- Marks that stand in text: "● 3", "↑2", "└ name". Their glyphs are the same in every set but the plain one.
  dirty = { "●", "*", "*" }, running = { "●", "●", "*" }, ahead = { "↑", "↑", "^" }, behind = { "↓", "↓", "v" },
  tree_mid = { "├", "├", "|" }, tree_last = { "└", "└", "`" }, prompt = { "›", "›", ">" },
  check = { "✓", "✓", "+" }, cross = { "×", "×", "x" }, play = { "▶", "▶", ">" }, diamond = { "◇", "◇", "=" },
  bullseye = { "◉", "◉", "o" }, dot = { "●", "●", "*" }, clock = { "◷", "◷", "t" }, person = { "♙", "♙", "@" },
  stack = { "▤", "▤", "=" }, arrow_up = { "↑", "↑", "^" }, command = { "⌘", "⌘", "^" }, arrow_down = { "↓", "↓", "v" }, arrow_ne = { "↗", "↗", "^" }, arrow_se = { "↘", "↘", "v" },
  diff = { 0xF440, "±", "~" }, pencil = { 0xF044, "✎", "e" }, copy = { 0xF0C5, "⧉", "c" }, clone = { 0xF24D, "❏", "c" },
  move = { 0xF0B2, "→", ">" }, new_folder = { "\243\176\137\151", "⊞", "+" }, trash = { 0xF1F8, "⊗", "d" }, root = { 0xF0E8, "⊤", "/" },
  hidden = { 0xF070, "◌", "h" }, bookmark = { 0xF02E, "★", "*" }, archive = { 0xF1C6, "▥", "z" }, replace = { 0xF079, "⇆", "=" },
  extract = { 0xF019, "⇣", "v" }, mode = { 0xF084, "◇", "m" }, rename = { 0xF246, "✐", "r" }, new_pane = { 0xF2D2, "❐", "+" },
  sort = { 0xF15D, "↕", "s" }, checked = { 0xF046, "☑", "x" }, switch_pane = { 0xF0EC, "⇋", "<" }, level_up = { 0xF148, "↰", "^" },
  open_link = { 0xF08E, "↗", "o" }, files = { 0xF016, "▤", "=" }, plus_circle = { 0xF055, "⊕", "+" }, group = { 0xF0C0, "≡", "g" },
  blocked = { "⊘", "⊘", "/" }, doing = { "◐", "◐", "~" }, reviewing = { "◎", "◎", "o" }, superseded = { "↪", "↪", ">" },
  backlog = { "·", "·", "." }, lane_open = { "◆", "◆", "=" }, alert = { "⚠", "⚠", "!" },
  detach = { "⊖", "⊖", "-" }, total = { "Σ", "Σ", "S" }, requires = { "⇢", "⇢", ">" },
  parent = { "⊢", "⊢", "|" }, path = { "⌁", "⌁", "/" }, plus = { "+", "+", "+" }, prompt_chevron = { "❯", "❯", ">" },
  desktop = { 0xF108, "▭", "D" }, pane = { "▣", "▣", "#" },
  unrequires = { "⇠", "⇠", "<" }, grid = { "▦", "▦", "#" },
  returns = { "↩", "↩", "<" },
  -- Activity, Notes, Browser and Mesh. Nerd variants that equal the unicode one are marks a view always drew as that symbol.
  updown = { "↕", "↕", "|" }, leftright = { "↔", "↔", "-" },
  collapsed = { "▸", "▸", ">" }, expanded = { "▾", "▾", "v" }, idle = { "○", "○", "o" }, jump = { "↗", "↗", "@" },
  pinned = { "★", "★", "*" }, calendar = { 0xF073, "+", "c" }, note = { 0xF249, "◇", "n" }, note_pencil = { 0xF040, "✎", "e" },
  virtual = { "▥", "▥", "=" }, started = { "◴", "◴", "t" },
  cpu = { 0xF4BC, "▦", "C" }, chart = { 0xF201, "▂", "~" }, terminal = { "▣", "▣", ">" },
  gear = { 0xF013, "⚙", "*" }, lang_python = { 0xE73C, "P", "P" }, lang_node = { 0xE718, "N", "N" },
  lang_npm = { 0xE71E, "n", "n" }, lang_git = { 0xE702, "G", "G" }, lang_ruby = { 0xE739, "R", "R" },
  lang_java = { 0xE738, "J", "J" }, lang_docker = { 0xF308, "D", "D" }, lang_vim = { 0xE7C5, "V", "V" },
  tcp = { 0xF0200, "⇄", "T" }, udp = { 0xF05A9, "⇢", "U" }, inspect = { 0xF418, "◈", "#" },
  role_lead = { 0xF005, "★", "*" }, role_review = { 0xF002, "⌕", "?" }, role_test = { 0xF0C3, "✓", "+" },
  role_design = { 0xF1FC, "✎", "~" }, role_build = { 0xF0AD, "⚒", "T" }, capacity = { 0xF0E4, "▤", "=" },
  os_linux = { 0xF17C, "L", "L" }, os_apple = { 0xF179, "M", "M" }, os_windows = { 0xF17A, "W", "W" },
  os_phone = { 0xF10B, "P", "P" }, key_command = { "⌘", "⌘", "⌘" },
  -- Separators, arrows and maths in text: "a · b", "a → b", "≥ 3".
  sep = { "·", "·", "-" }, bullet = { "•", "•", "*" }, arrow_right = { "→", "→", "->" }, arrow_left = { "←", "←", "<-" },
  square = { "■", "■", "#" }, gte = { "≥", "≥", ">=" }, plusminus = { "±", "±", "+-" }, minus = { "−", "−", "-" },
  divide = { "÷", "÷", "/" }, infinity = { "∞", "∞", "inf" },
  -- Keys, as the footers and help write them: "⌃R". They sit tight against the key that follows.
  key_ctrl = { "⌃", "⌃", "^", after = 0 }, key_alt = { "⌥", "⌥", "Alt+", after = 0 }, key_shift = { "⇧", "⇧", "Shift+", after = 0 },
  key_enter = { "↵", "↵", "Enter" }, key_backspace = { "⌫", "⌫", "Bksp" }, key_escape = { "⎋", "⎋", "Esc" },
  -- Emoji that title panes. Two cells wide in every set, which ui.width knows.
  clipboard = { "📋", "📋", "T" }, chart_bar = { "📊", "📊", "#" }, folder_closed = { "📁", "📁", "/" },
  folder_opened = { "📂", "📂", "/" }, memo = { "📝", "📝", "N" }, globe = { "🌐", "🌐", "W" }, spiderweb = { "🕸", "🕸", "W" },
  magnifier = { "🔎", "🔎", "?" }, pushpin = { "📌", "📌", "*" }, page = { "📄", "📄", "-" }, speech = { "💬", "💬", ">" },
  tree = { "🌳", "🌳", "Y" }, pencil_tip = { "✏️", "✏️", "e" }, puzzle = { "🧩", "🧩", "+" }, desktop_pc = { "🖥️", "🖥️", "D" },
  clock_four = { "🕓", "🕓", "t" }, chain = { "🔗", "🔗", "@" }, lock = { "🔒", "🔒", "!" }, shuffle = { "🔀", "🔀", "x" },
  camera = { "📸", "📸", "o" }, scroll = { "📜", "📜", "=" }, chart_up = { "📈", "📈", "^" }, cog = { "⚙️", "⚙️", "*" },
  -- Files: the icon of each kind of file (lib/ui/files.lua) and the fold marks of its tree. The kinds that a
  -- language icon above already draws (lang_python, lang_ruby, lang_java, lang_git, gear, file, folder) are reused.
  ft_lua = { 0xE826, "▫", "-" }, ft_js = { 0xE781, "▫", "-" }, ft_ts = { 0xE8CA, "▫", "-" }, ft_swift = { 0xE755, "▫", "-" },
  ft_rust = { 0xE7A8, "▫", "-" }, ft_go = { 0xE724, "▫", "-" }, ft_c = { 0xE771, "▫", "-" }, ft_cpp = { 0xE7A3, "▫", "-" },
  ft_csharp = { 0xE7B2, "▫", "-" }, ft_php = { 0xE73D, "▫", "-" }, ft_zig = { 0xE8EF, "▫", "-" }, ft_elixir = { 0xE7CD, "▫", "-" },
  ft_shell = { 0xEBCA, "▫", "-" }, ft_html = { 0xE736, "▫", "-" }, ft_css = { 0xE749, "▫", "-" }, ft_json = { 0xEB0F, "▫", "-" },
  ft_lock = { 0xEA75, "▫", "-" }, ft_sql = { 0xEACE, "▫", "-" }, ft_markdown = { 0xE73E, "▫", "-" }, ft_pdf = { 0xF1C1, "▫", "-" },
  ft_word = { 0xF1C2, "▫", "-" }, ft_sheet = { 0xF1C3, "▫", "-" }, ft_slides = { 0xF1C4, "▫", "-" }, ft_image = { 0xF1C5, "▫", "-" },
  ft_audio = { 0xF1C7, "▫", "-" }, ft_video = { 0xF1C8, "▫", "-" }, ft_archive = { 0xF1C6, "▫", "-" }, ft_font = { 0xF031, "▫", "-" },
  ft_docker = { 0xE7B0, "▫", "-" }, ft_make = { 0xEA85, "▫", "-" },
  fold_open = { 0xF47C, "⌄", "v" }, fold_closed = { 0xF460, "›", ">" },
  -- The toolkit itself (lib/ui): powerline segment ends, chevrons of pagers and breadcrumbs, notice marks, the Rex host mark.
  powerline_right = { 0xE0B0, "›", ">", before = 0, after = 0 }, powerline_left = { 0xE0B2, "‹", "<", before = 0, after = 0 },
  chevron_left = { "‹", "‹", "<" }, chevron_right = { "›", "›", ">" }, paste = { 0xF0EA, "⎘", "p" },
  info_mark = { "ℹ", "ℹ", "i" }, cross_mark = { "✗", "✗", "x" }, triangle_up = { "▲", "▲", "!" }, rex_host = { 0xF0E7, "ϟ", "!" },
  image = { 0xF03E, "▨", "I" },
  -- Start menu: the icon of each kind of project, by the files that tell it (rexbackend/start_menu.py detect_kind).
  -- The plain sets have two letters, so they get two spaces like the Nerd Font ones do.
  proj_expo = { 0xE7BA, "rn", "rn", after = 2 }, proj_typescript = { 0xE628, "ts", "ts", after = 2 },
  proj_javascript = { 0xE74E, "js", "js", after = 2 }, proj_rust = { 0xE7A8, "rs", "rs", after = 2 },
  proj_go = { 0xE627, "go", "go", after = 2 }, proj_python = { 0xE73C, "py", "py", after = 2 },
  proj_dotnet = { 0xF031B, "cs", "cs", after = 2 }, proj_swift = { 0xE755, "sw", "sw", after = 2 },
  proj_kotlin = { 0xE634, "kt", "kt", after = 2 }, proj_java = { 0xE738, "jv", "jv", after = 2 },
  proj_ruby = { 0xE739, "rb", "rb", after = 2 }, proj_php = { 0xE73D, "php", "php", after = 2 },
  proj_terraform = { 0xF1062, "tf", "tf", after = 2 }, proj_c = { 0xE61E, "c", "c", after = 2 },
  proj_docker = { 0xF308, "dk", "dk", after = 2 }, proj_docs = { 0xE73E, "md", "md", after = 2 },
  proj_git = { 0xE702, "git", "git", after = 2 },
  -- Start menu, terminal: the text cursor of the search bar, the Tab key and the round ends of the picked agent's pill.
  caret = { "▏", "▏", "|" }, key_tab = { "⇥", "⇥", "Tab" },
  pill_left = { 0xE0B6, " ", " ", before = 0, after = 0 }, pill_right = { 0xE0B4, " ", " ", before = 0, after = 0 },
  -- Mesh interfaces: an interface that a computer offers, below it in the Nodes tab.
  interface = { 0xF12E, "◫", "I" },
}) do ui.register_icon(kind, glyphs[1], glyphs[2], glyphs[3], glyphs) end

local icon_set
-- "nerd", "unicode" or "ascii". A plugin's boolean icons option maps true to
-- nerd and false to unicode. REX_UI_ICONS overrides the default (nerd).
function ui.set_icons(set)
  if set == true then set = "nerd" elseif set == false then set = "unicode" end
  assert(set == nil or icon_sets[set], "Expected an icon set: nerd, unicode or ascii")
  icon_set = set
end
function ui.icon_set()
  if icon_set then return icon_set end
  local forced = os and os.getenv and os.getenv("REX_UI_ICONS")
  return icon_sets[forced or ""] and forced or "nerd"
end

-- The bare one-cell glyph for a kind, from the current set or the one given.
function ui.glyph(kind, set)
  local glyphs = assert(ui.icons[kind], "Unknown icon " .. tostring(kind))
  return glyphs[icon_sets[set or ui.icon_set()] or 1]
end

-- Reserve one visible space after a glyph that overhangs its cell in a
-- Nerd Font. Unicode and ASCII icons stay one cell wide.
function ui.padded_icon(kind, set)
  set = set or ui.icon_set()
  return ui.glyph(kind, set) .. (set == "nerd" and "  " or " ")
end

function ui.icon(kind, set)
  if kind == "visible" then return ui.padded_icon(kind, set) end
  return ui.glyph(kind, set) .. " "
end
