-- Agent-to-agent messages across Rex hosts: address an agent by label or
-- block, deliver without clobbering a draft, hold while it is unreachable,
-- and return a receipt (delivered, queued, held, retry or failed). held: no key
-- reached the pane. retry: keys did, and nothing was sent or left behind.
local M = {}

local terminal = "com.superlogical.terminal"
local hold_for = 24 * 3600
local retry_every = 15

local function state_path()
  local base = os.getenv("XDG_STATE_HOME") or ((os.getenv("HOME") or ".") .. "/.local/state")
  return base .. "/rex/tasks/outbox.json"
end

local function read_json(path)
  local file = io.open(path, "r")
  if not file then return nil end
  local text = file:read("*a")
  file:close()
  local ok, value = pcall(rex.json.decode, text)
  return ok and value or nil
end

local function write_json(path, value)
  require("dot.sys").at():mkdir((path:gsub("/[^/]*$", "")), { parents = true })
  local tmp = path .. ".tmp"
  local file = assert(io.open(tmp, "w"))
  file:write(assert(rex.json.encode(value)))
  file:close()
  assert(os.rename(tmp, path))
end

-- This host's name in qualified block IDs (block:…@origin), as the Tasks
-- transport writes it: rex/task-boards.json "origin", else the short hostname.
function M.origin()
  local config = (os.getenv("XDG_CONFIG_HOME") or ((os.getenv("HOME") or ".") .. "/.config")) .. "/rex/task-boards.json"
  local settings = read_json(config)
  if settings and type(settings.origin) == "string" and settings.origin ~= "" then return settings.origin end
  local name = require("dot.sys").at():hostname()
  return name and name:match("^([^.%s]+)"):lower() or "localhost"
end

-- "block:ID@host" or "block:ID" to block, host (nil when local).
function M.split(target)
  local block, host = target:match("^(block:[%w%-]+)@([%w][%w_.:%-]*)$")
  if block then return block, host end
  if target:match("^block:[%w%-]+$") then return target end
end

local function blocks()
  local sessions = rex.call("session.list", {}) or {}
  local found = {}
  for _, session in ipairs(sessions.sessions or {}) do
    -- Listing blocks needs this connection attached to the session.
    pcall(rex.call, "session.attach", { session_id = session.session_id })
    local ok, listed = pcall(rex.call, "session.list_blocks", { session_id = session.session_id })
    listed = ok and listed or {}
    for _, block in ipairs(listed.blocks or {}) do
      block.session_id = block.session_id or session.session_id
      found[#found + 1] = block
    end
  end
  return found
end

local function find_block(id)
  for _, block in ipairs(blocks()) do
    if block.block_id == id then return block end
  end
end

local function agent_of(block)
  local status = rex.block.call(terminal, "program_status", { block_id = block.block_id, session_id = block.session_id }) or {}
  for _, record in ipairs(status.records or {}) do
    local name = record.effective_app or record.app
    if name == "claude-code" or name == "codex" then
      local owner = record.owner or {}
      return name, record.state, owner.pid, owner.name
    end
  end
end

-- A label on this server, across sessions. Panes running an agent win over
-- leftovers with the same label; several live matches are an error.
function M.local_label(label)
  local matches, live = {}, {}
  for _, block in ipairs(blocks()) do
    if block.label == label then
      matches[#matches + 1] = block
      if agent_of(block) then live[#live + 1] = block end
    end
  end
  if #live == 1 then return live[1] end
  if #live > 1 then return nil, "Several agent panes are labelled " .. label end
  if #matches == 1 then return matches[1] end
  if #matches > 1 then return nil, "Several panes are labelled " .. label end
end

-- The newest board row naming label (agent, owner or pane name) gives its block.
function M.board_label(rows, label)
  local best, version
  for _, row in ipairs(rows or {}) do
    for _, pair in ipairs({ { row.agent, row.block_id }, { row.owner_agent, row.owner_block },
        { row.pane_name, row.block_id }, { row.owner_pane_name, row.owner_block } }) do
      if pair[1] == label and type(pair[2]) == "string" and pair[2]:match("^block:") then
        if not version or (row.version or 0) > version then best, version = pair[2], row.version or 0 end
      end
    end
  end
  return best
end

local function set_style(style, params)
  local codes = {}
  for code in (params .. ";"):gmatch("([^;]*);") do codes[#codes + 1] = code end
  local i = 1
  while i <= #codes do
    local code = codes[i]:find(":") and -1 or tonumber(codes[i]) or 0
    if code == 38 or code == 48 or code == 58 then
      -- Skip the colour's own numbers, so that 38;2;r;g;b is not read as dim.
      i = i + (codes[i + 1] == "2" and 4 or codes[i + 1] == "5" and 2 or 0)
    elseif code == 0 then style.dim, style.inverse = false, false
    elseif code == 2 then style.dim = true
    elseif code == 22 then style.dim = false
    elseif code == 7 then style.inverse = true
    elseif code == 27 then style.inverse = false
    end
    i = i + 1
  end
end

-- One styled row as its text, and as its text without the dim parts. The
-- cursor (inverse) over the first letter of a dim suggestion goes with it.
local function plain_row(line, style)
  local text, typed, cursor = {}, {}, nil
  local i = 1
  while i <= #line do
    local params, final, after = line:match("^\27%[([0-?]*)[ -/]*([@-~])()", i)
    after = after or line:match("^\27%][^\7\27]*\7()", i) or line:match("^\27%][^\7\27]*\27\\()", i)
      or line:match("^\27.()", i)
    if after then
      if final == "m" then set_style(style, params)
      elseif final == "C" then
        local gap = string.rep(" ", tonumber(params) or 1)
        text[#text + 1], typed[#typed + 1] = gap, gap
      end
    else
      local char = line:match("^[^\128-\191][\128-\191]*", i) or line:sub(i, i)
      after = i + #char
      if char ~= "\r" then
        text[#text + 1] = char
        if not style.dim then
          typed[#typed + 1] = cursor
          cursor = nil
          if style.inverse then cursor = char else typed[#typed + 1] = char end
        else
          cursor = nil
        end
      end
    end
    i = after
  end
  typed[#typed + 1] = cursor
  return table.concat(text), table.concat(typed)
end

-- Codex animates braille dots over the blank cells in and around its input.
local function without_dots(text)
  return (text:gsub("\226[\160-\163][\128-\191]", " "))
end

-- The bottom rows of a styled screen: the composer is never far from the end.
-- Blank rows at the end are left out, but count in the total returned last.
local function read_rows(screen, app)
  local lines = {}
  for line in ((screen or "") .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = line end
  local rows, typed, style = {}, {}, {}
  for i = math.max(1, #lines - 200), #lines do
    local row, mine = plain_row(lines[i], style)
    if app == "codex" then row, mine = without_dots(row), without_dots(mine) end
    rows[#rows + 1], typed[#typed + 1] = row, mine
  end
  local total = #rows
  while rows[#rows] and rows[#rows]:match("^%s*$") do rows[#rows], typed[#typed] = nil, nil end
  return rows, typed, total
end

local function is_rule(row)
  return row:find("───", 1, true) == 1 or row:match("^%s*╭─") ~= nil or row:match("^%s*╰─") ~= nil
end

local function chars(text)
  return #(text:gsub("[\128-\191]", ""))
end

local function trim(text)
  return (text:gsub("\194\160", " "):match("^%s*(.-)%s*$"))
end

local function unprompted(row, prompt)
  local bare = row:gsub("^%s*", ""):gsub("^│", ""):gsub("^%s*|?%s*", "")
  if bare:find(prompt, 1, true) == 1 then return bare:sub(#prompt + 1), true end
  return bare, false
end

-- The input box of Claude Code or Codex: the rows between the two lowest
-- rules, so a prompt glyph in the transcript never counts. A long input
-- scrolls and then shows only its end. Returns nil without a box, else
--   text     the visible text, and typed, the part of it that is not dim
--   scrolled whether rows are hidden above, and below, whether any may be below
--   rows     the number of rows shown
--   clipped  whether the pane cuts the box off
--   short    whether it cuts off so much that the end of the input is hidden
local function composer(screen, app)
  local height, cursor = 0, nil
  if type(screen) == "table" then screen, height, cursor = screen.text, screen.height, screen.cursor end
  local rows, bright, total = read_rows(screen, app)
  local prompt = app == "codex" and "›" or "❯"
  local bottom, top
  for i = #rows, 1, -1 do
    if is_rule(rows[i]) then
      if bottom then top = i break end
      bottom = i
    end
  end
  local first, last, scrolled, clipped, below, short, hidden
  if top and bottom > top + 1 then
    -- Claude Code counts the hidden rows on the upper rule and drops the ❯.
    scrolled = app ~= "codex" and rows[top]:find("↑ %d+ more") ~= nil
    hidden = scrolled and tonumber(rows[top]:match("↑ (%d+) more")) or nil
    local _, prompted = unprompted(rows[top + 1], prompt)
    if scrolled or prompted then
      first, last = top + 1, bottom - 1
      below = app ~= "codex" and rows[bottom]:find("↓ %d+ more") ~= nil
    end
  end
  if not first and app == "claude-code" and height >= 10 and bottom and total >= bottom + 3 then
    -- At 10 or 11 rows Claude Code cuts the lower rule off an input that fills
    -- its three rows. With less height or fewer rows in view, the pane may hide
    -- something typed below. A full last row leaves an empty one after it. A
    -- numbered choice is a dialog, not the input.
    scrolled = rows[bottom]:find("↑ %d+ more") ~= nil
    local text, prompted = unprompted(rows[bottom + 1] or "", prompt)
    if scrolled or prompted and not trim(text):find("^%d+%. ") then
      first, last, clipped = bottom + 1, total, true
      -- The rule that would count the rows below is out of view. A paste leaves
      -- the cursor on the last row, so anywhere else means someone moved it.
      below = not cursor or total - height + cursor ~= last
    end
  end
  if not first and app == "claude-code" and height > 0 and height < 10 and bottom then
    -- Below 10 rows Claude Code shows the upper rule and at most the first two
    -- of the last three input rows. At 4 and 5 rows it shows the rule alone.
    scrolled = rows[bottom]:find("↑ %d+ more") ~= nil
    local text, prompted = unprompted(rows[bottom + 1] or "", prompt)
    if scrolled or bottom == total or prompted and not trim(text):find("^%d+%. ") then
      first, last, clipped, short = bottom + 1, total, true, true
    end
  end
  if not first and app == "codex" then
    -- A Codex composer without rules starts at the lowest prompt, however
    -- far up a long input pushes it, and ends at a blank row.
    for i = #rows, 1, -1 do
      local _, prompted = unprompted(rows[i], prompt)
      if prompted then
        first, last = i, i
        while rows[last + 1] and not (is_rule(rows[last + 1]) or rows[last + 1]:match("^%s*$")) do last = last + 1 end
        break
      end
    end
  end
  if not first then return end
  local text, typed, width = {}, {}, 0
  for i = first, last do
    local row, mine = (rows[i] or ""):gsub("│%s*$", ""), (bright[i] or ""):gsub("│%s*$", "")
    if i == first then
      -- Codex marks a scrolled input with an arrow at the end of its first row.
      if app == "codex" and row:find("↑%s*$") then
        scrolled = true
        row, mine = row:gsub("%s*↑%s*$", ""), mine:gsub("%s*↑%s*$", "")
      end
      row, mine = unprompted(row, prompt), unprompted(mine, prompt)
    end
    -- And one at the end of its last row, dim, when more rows follow.
    if i == last and app == "codex" and row:find("↓%s*$") and not mine:find("↓%s*$") then
      below = true
      row = row:gsub("%s*↓%s*$", "")
    end
    text[#text + 1], typed[#typed + 1] = row, mine
    width = math.max(width, chars(trim(row)))
  end
  return { text = trim(table.concat(text, " ")), typed = trim(table.concat(typed, " ")), rows = #text,
    scrolled = scrolled, below = below, clipped = clipped, short = short, hidden = hidden, width = width }
end

-- Whether a Claude Code pane is too short to show the end of the input. What
-- cannot be seen there never stops a message, even if it is someone's draft.
local function hides_input(screen, app)
  if app ~= "claude-code" or screen.height < 1 or screen.height >= 10 then return false end
  local box = composer(screen, app)
  return not box or box.short == true
end

-- Whether a dialog may have the keys in such a pane, where Enter would answer
-- it. The input's upper rule is in view from 4 rows up unless a dialog hides it.
local function may_ask(screen, app, pane)
  local box = composer(screen, app)
  if box and box.rows > 0 then return false end
  if pane.blocked() then return true end
  if box then return false end
  return screen.height >= 4 or screen.text:find("▔▔▔", 1, true) ~= nil or screen.text:find("esc to ", 1, true) ~= nil
end

-- Text in the input that is neither dim nor a placeholder is a draft.
local placeholders = { "^Press up to edit queued messages", '^Try "', "^Type a message" }
function M.has_draft(screen, app)
  local box = composer(screen, app)
  if not box then return app ~= nil end -- Unknown prompt or modal.
  if box.scrolled or box.below then return true end
  if box.typed == "" then return false end
  local text = box.text
  if app == "codex" then return text ~= "Ask Codex to do anything" end
  for _, pattern in ipairs(placeholders) do
    if text:find(pattern) then return false end
  end
  return true
end

local function format_message(message, from, from_block)
  return ("[%s%s] %s"):format(from or "agent", from_block and " " .. from_block or "", message)
end

local function pause(seconds)
  if rex.sleep then rex.sleep(seconds) else rex.exec({ "sleep", tostring(seconds) }) end
end

-- A long paste, or one of several lines, folds into a placeholder that cannot
-- be checked: over 800 characters or two line breaks in Claude Code, over 1000
-- characters in Codex. Pieces below both limits stay readable in the box.
local piece_chars, piece_breaks, most_pieces, most_chars = 350, 2, 60, 10000

-- The most characters one piece may have, so that the box still shows all of
-- it when it scrolls and every character is read once. Claude Code shows half
-- the pane less five rows, at least three, and Codex shows more. Wrapping
-- wastes part of a row. Only a message too long for that gets larger pieces.
local function piece_size(text, size)
  local rows = math.max(3, math.floor(size.rows / 2) - 5)
  local fits = math.floor((rows - 1.5) * math.max(10, size.columns - 4))
  return math.min(piece_chars, math.max(fits, math.ceil(#text / (most_pieces / 2))))
end

local function pieces(text, most)
  local found, from, chars, breaks, i = {}, 1, 0, 0, 1
  while i <= #text do
    local after = i + #(text:match("^[^\128-\191][\128-\191]*", i) or text:sub(i, i))
    chars = chars + 1
    if text:sub(i, i) == "\n" then breaks = breaks + 1 end
    if chars == most or breaks == piece_breaks or after > #text then
      found[#found + 1] = text:sub(from, after - 1)
      from, chars, breaks = after, 0, 0
    end
    i = after
  end
  return found
end

local function squeeze(text, app)
  return ((app == "codex" and without_dots(text) or text):gsub("%s", ""))
end

-- Whether the box holds exactly text. The composer wraps, so spaces do not
-- count, and a scrolled one shows only the end.
local function holds(screen, app, text)
  local box = composer(screen, app) or { text = "" }
  if box.below or box.short then return false end
  local shown, wanted = squeeze(box.text, app), squeeze(text, app)
  if shown == "" then return wanted == "" end
  return shown == (box.scrolled and wanted:sub(-#shown) or wanted)
end

-- How many rows of the box can be deleted because they show nothing but pasted
-- text, or nil. A placeholder may stand for someone else's paste, and a box
-- that is cut off may hide more text below.
local function own_rows(screen, app, text, started)
  local box = composer(screen, app)
  if not box or box.below or box.short or box.clipped and not started and not holds(screen, app, text) then return end
  local shown, wanted = squeeze(box.text, app), squeeze(text, app)
  if shown == "" then return end
  if box.scrolled and wanted:find(shown, 1, true) or wanted:sub(1, #shown) == shown then return box.rows end
end

-- Whether Enter left the message in the box, possibly with more typed after it.
local function unsent(screen, app, text)
  local box = composer(screen, app)
  if not box then return false end
  if box.scrolled or box.below then return true end
  if box.typed == "" then return false end
  local start = squeeze(text, app):sub(1, 40)
  return squeeze(box.text, app):sub(1, #start) == start
end

local delivering = {}

-- Ctrl+U deletes at most one row. Never delete more rows than were just read,
-- and few at once: Claude Code ignores a long burst. Returns true once the
-- input is empty, or nil and why not.
local function remove_own(app, text, pane)
  for i = 1, 40 do
    local rows = own_rows(pane.screen(), app, text, i > 1)
    if not rows then break end
    if not pane.same_agent() then return nil, "The registered agent changed" end
    pane.write(string.rep("\21", math.min(rows, 20)))
    pause(0.2)
    if not M.has_draft(pane.screen(), app) then return true end
  end
end

-- Enter can get lost on its way to the agent. Presses it while the input holds
-- the message alone, at most five times, and looks for up to half a second
-- after each press, longer while the input cannot be read. check(screen) says
-- "sent" once the input is seen empty of the message, "kept" while it holds the
-- message alone, "changed" when anything else is there and "unknown" without a
-- readable input. guard(screen) is true when a dialog may have the keys.
-- Returns the last reading, or "agent", "dialog" or "error" and why, and the
-- number of presses.
local function press_enter(pane, check, guard)
  local seen
  for presses = 0, 4 do
    if not pane.same_agent() then return "agent", nil, presses end
    if pane.blocked() or guard(pane.screen()) then return "dialog", nil, presses end
    local ok, problem = pane.write("\r")
    if not ok and problem then return "error", tostring(problem), presses + 1 end
    for look = 1, 20 do
      seen = check(pane.screen())
      if seen == "sent" or seen == "changed" or seen == "kept" and look >= 5 then break end
      pause(0.1)
    end
    if seen ~= "kept" then return seen, nil, presses + 1 end
  end
  return seen, nil, 5
end

-- Notices this plugin typed and may have left in an input, by block.
local notices_left = {}

-- The file a Mesh notice names. A pane label in the notice may hold ".md" too.
local notice_file = "/%x%x%x%x%x%x%x%x%-%x%x%x%x%x%x%x%x%.md"

-- The line Mesh types to a Codex pane that runs mesh join, squeezed, with x
-- for each hex digit of the code.
local join_line = "[mesh]Runmeshjoin--codexxxxxxxxtoconfirmthatthisisyourpane.Ignorethislineifyoudidnotjustrunmeshjoin."

-- How much of squeezed text matches the start of the join line: its length
-- when all of it does, else nil.
local function join_start(text)
  if #text > #join_line then return end
  for i = 1, #text do
    local want, got = join_line:sub(i, i), text:sub(i, i)
    if want == "x" and i > 23 and i <= 31 then
      if not got:find("^%x$") then return end
    elseif got ~= want then return end
  end
  return #text
end

-- Whether squeezed text is exactly one complete Mesh line: a notice that ends
-- with its file, or the join line.
local function one_notice(text)
  if text:sub(1, 6) ~= "[mesh]" or text:find("[mesh]", 2, true) then return false end
  if join_start(text) == #join_line then return true end
  local _, stop = text:find(notice_file)
  return stop == #text
end

-- Whether squeezed text may be the start of one complete Mesh line, whose end
-- a short pane hides.
local function notice_start(text)
  if text:sub(1, 6) ~= "[mesh]" or text:find("[mesh]", 2, true) then return false end
  if text:find("^%[mesh%]Run") then return join_start(text) ~= nil end
  local _, stop = text:find(notice_file)
  return not stop or stop == #text
end

-- The rows text takes when wrapped at width, never more than it really takes.
local function wrapped_rows(text, width)
  local rows, row = 1, 0
  for word in text:gmatch("%S+") do
    local length = chars(word)
    if row > 0 and row + 1 + length > width then rows, row = rows + 1, 0 end
    row = row == 0 and length or row + 1 + length
    while row > width do rows, row = rows + 1, row - width end
  end
  -- A space after a full last row moves the cursor to an empty one.
  if text:find(" $") and row >= width - 1 then rows = rows + 1 end
  return rows
end

-- An earlier Mesh notice left alone in the input, which would otherwise hold
-- every later one as a draft. Returns its text and, for a short pane, the part
-- in view. Text before or after it makes it a draft. A short pane may hide the
-- end, as it may hide any draft. A scrolled input hides the start, so it must be
-- a notice this plugin left there, and text above would add hidden rows.
local function stuck_notice(screen, app, block_id, pid)
  local box = composer(screen, app)
  if not box or box.below or box.rows == 0 then return end
  local shown = squeeze(box.text, app)
  if squeeze(box.typed, app) ~= shown or shown == "" then return end
  if not box.scrolled then
    if not box.text:find("^%[mesh%] ") then return end
    if box.short then
      if notice_start(shown) then return box.text, shown end
      return
    end
    if one_notice(shown) then return box.text end
    return
  end
  local left = notices_left[block_id]
  if box.short or not box.hidden or not left or left.app ~= app or left.pid ~= pid then return end
  local whole = squeeze(left.text, app)
  if not one_notice(whole) or whole:sub(-#shown) ~= shown then return end
  -- The widest row in view is no wider than the input, so this is no fewer rows.
  if box.hidden + box.rows > wrapped_rows(left.text, box.width) then return end
  return left.text
end

-- Messages left in an input that a pane had become too short to show, by block.
local leftovers = {}

-- Takes such a message out once the whole box is in view again. The first look
-- decides: anything but our own text there belongs to someone else from then on.
local function clear_leftover(block_id, app, pid, pane)
  local left = leftovers[block_id]
  if not left then return end
  if left.app ~= app or left.pid ~= pid then leftovers[block_id] = nil return end
  local screen = pane.screen()
  local box = composer(screen, app)
  if not box or box.clipped or box.below then return end
  leftovers[block_id] = nil
  -- A few words could be someone's own, so ask for more than that, or for all.
  local enough = #squeeze(box.text, app) >= 40 or holds(screen, app, left.text)
  if enough and own_rows(screen, app, left.text) then remove_own(app, left.text, pane) end
end

-- Pastes text into the empty box of a verified agent and submits it. Returns
-- true, or nil and why not. A message that cannot be submitted is taken out
-- again: left behind, it would hold every later message as a draft. Input that
-- someone else added to is neither submitted nor deleted, except in a pane too
-- short to show it: there the message goes out with whatever is in the input.
local function submit(app, text, pane, before)
  local typed, unseen, last = "", false, before
  -- Whether the input of a short pane has something in it. Without a row in
  -- view only the cursor tells, which keeps its column.
  local function filled(screen)
    local box = composer(screen, app)
    if box and (box.scrolled or box.rows > 0) then return box.scrolled or box.typed ~= "" end
    return screen.column ~= before.column
  end
  local function arrived(final)
    last = pane.screen()
    unseen = unseen or hides_input(last, app)
    if unseen then return not final or filled(last) end
    return holds(last, app, typed)
  end
  local function remains(screen)
    local box = composer(screen, app)
    if not box or box.rows == 0 and not box.scrolled then
      return screen.column ~= before.column and screen.column == last.column
    end
    if box.scrolled then return true end
    local shown = squeeze(box.typed, app)
    return shown ~= "" and squeeze(typed, app):find(shown, 1, true) ~= nil or unsent(screen, app, typed)
  end
  local function give_up(reason)
    if not pane.same_agent() then return nil, "The registered agent changed" end
    local removed, problem = remove_own(app, typed, pane)
    -- Nothing was sent and nothing is left, but keys reached the pane.
    if removed then return nil, reason .. ". The message was removed from the input", "retry" end
    if problem then return nil, problem end
    local box = composer(pane.screen(), app)
    if not box or box.clipped or box.below then pane.leave(typed) end
    return nil, reason .. ". Check the draft"
  end
  -- The space closes a completion list that a last word such as @name opens.
  local parts = pieces(text .. " ", piece_size(text, pane.size))
  for i, part in ipairs(parts) do
    if i > 1 and not pane.same_agent() then return nil, "The registered agent changed" end
    typed = typed .. part
    local ok, problem = pane.paste(part)
    if not ok then return give_up(problem) end
    -- Keep Enter out of Codex's paste burst.
    pause(i < #parts and 0.05 or app == "codex" and 1 or 0.5)
    local tries = 0
    while not arrived(i == #parts) do
      tries = tries + 1
      -- Text that fills its last row leaves the cursor where it began.
      if unseen and tries == 10 then
        typed = typed .. " "
        pane.paste(" ")
      end
      if tries > 15 then return give_up("Input changed or paste not visible") end
      pause(0.1)
    end
  end
  -- What Enter did. Only an input seen empty of the message counts as sent. A
  -- short pane shows at most the start of it, and else only the cursor tells.
  local function check(screen)
    local box = composer(screen, app)
    if not unseen then
      if not box then return "unknown" end
      if not M.has_draft(screen, app) then return "sent" end
      return holds(screen, app, typed) and "kept" or "changed"
    end
    if not box or box.rows == 0 and not box.scrolled then
      if not screen.column or not last.column then return "unknown" end
      if remains(screen) then return "kept" end
      -- A moved cursor is no evidence while a dialog may cover the input.
      return may_ask(screen, app, pane) and "unknown" or "sent"
    end
    if box.scrolled then return "kept" end
    if squeeze(box.typed, app) == "" then return "sent" end
    return remains(screen) and "kept" or "changed"
  end
  local result, problem = press_enter(pane, check, function(screen)
    return unseen and hides_input(screen, app) and may_ask(screen, app, pane)
  end)
  if result == "sent" then return true end
  if result == "agent" then return nil, "The registered agent changed" end
  if result == "error" then return give_up(problem) end
  if result == "changed" then return give_up("Input changed after Enter") end
  if result == "kept" then return give_up("The agent did not accept Enter") end
  -- No keys go to a dialog or to a screen that cannot be read.
  if result == "dialog" then return nil, "A dialog opened after Enter, so the message may be in the input" end
  return nil, "The input could not be read after Enter, so whether the message was sent is unknown"
end

-- Delivery to a pane on this server.
function M.deliver_local(block_id, message, from, from_block, codex, expected)
  local block = find_block(block_id)
  if not block then return { status = "failed", reason = "No such pane on this host", block = block_id } end
  local app, state, pid = agent_of(block)
  -- An OSC status can outlive the agent. Verify the registration against
  -- the foreground process immediately before every input operation.
  local function same_agent()
    local current, _, owner, name = agent_of(block)
    if app ~= current or pid ~= owner then return false end
    if not expected then return true end
    if app ~= expected.app or pid ~= expected.pid or not name then return false end
    local process = rex.block.call(terminal, "process", { block_id = block_id, session_id = block.session_id })
    local foreground = process and process.foreground
    return foreground and foreground.pid == pid and foreground.name == name
  end
  local changed = { status = "failed", block = block_id, reason = "The registered agent changed" }
  if expected and not same_agent() then return changed end
  local text = from and format_message(message, from, from_block) or message
  if app == "codex" and codex then
    local ok, result = pcall(codex, block_id, text)
    if ok and result == true then return { status = "queued", block = block_id, app = app } end
    if not ok or result ~= "unregistered" then
      return { status = "failed", block = block_id, reason = "Codex queue unavailable" }
    end
  end
  if app ~= "claude-code" and app ~= "codex" then
    return { status = "failed", block = block_id, reason = "The pane is not running an agent" }
  end
  -- Keep the line breaks while they fit in the time an action has.
  text = text:gsub("\r\n?", "\n")
  local size = rex.block.call(terminal, "size", { block_id = block_id, session_id = block.session_id })
  size = size and size.rows and size.columns and size or { rows = 24, columns = 80 }
  -- Claude Code folds a paste with more breaks than the pane has rows over 10.
  local short = app == "claude-code" and size.rows < 12
  if short or #pieces(text, piece_size(text, size)) > most_pieces then text = text:gsub("%s*\n%s*", " ") end
  if #text > most_chars then
    return { status = "failed", block = block_id, reason = "The message is too long to type. Put it on the task board" }
  end
  local pane = { same_agent = same_agent, size = size }
  function pane.screen()
    local view = rex.block.call(terminal, "format", { block_id = block_id, session_id = block.session_id, format = "vt",
      extra_cursor = true })
    local content = view and view.content or ""
    local cursor, column = content:match("\27%[(%d+);(%d+)H$")
    -- The pane can shrink during a delivery and hide part of the input.
    local now = rex.block.call(terminal, "size", { block_id = block_id, session_id = block.session_id })
    return { text = content, height = now and now.rows or 0, cursor = tonumber(cursor), column = tonumber(column) }
  end
  function pane.blocked()
    local status = rex.block.call(terminal, "program_status", { block_id = block_id, session_id = block.session_id })
    for _, record in ipairs(status and status.records or {}) do
      if record.state == "blocked" then return true end
    end
    return false
  end
  function pane.write(data)
    return rex.block.call(terminal, "write", { block_id = block_id, session_id = block.session_id, data = data })
  end
  function pane.paste(part)
    local ok, result, err = pcall(rex.call, "block.event", { session_id = block.session_id, block_id = block_id,
      event = { type = "paste", payload = { text = part } } })
    if not ok or err then return false, tostring(err or result) end
    return true
  end
  function pane.leave(typed) leftovers[block_id] = { text = typed, app = app, pid = pid } end
  if delivering[block_id] then
    return { status = "held", block = block_id, reason = "Another message is being delivered" }
  end
  if leftovers[block_id] then
    if expected and not same_agent() then return changed end
    delivering[block_id] = true
    pcall(clear_leftover, block_id, app, pid, pane)
    delivering[block_id] = nil
  end
  local shown = pane.screen()
  local hidden = hides_input(shown, app)
  if hidden and may_ask(shown, app, pane) then
    return { status = "held", block = block_id, reason = "A dialog may be open" }
  end
  local stuck, part = stuck_notice(shown, app, block_id, pid)
  if stuck then
    if expected and not same_agent() then return changed end
    local function check(screen)
      local box = composer(screen, app)
      if not box or part and box.rows == 0 then return "unknown" end
      if not M.has_draft(screen, app) or part and squeeze(box.typed, app) == "" then return "sent" end
      if part then return squeeze(box.text, app) == part and "kept" or "changed" end
      return holds(screen, app, stuck) and "kept" or "changed"
    end
    delivering[block_id] = true
    local ok, result, _, presses = pcall(press_enter, pane, check, function(screen)
      return hides_input(screen, app) and may_ask(screen, app, pane)
    end)
    delivering[block_id] = nil
    -- Nothing of this message was typed, so it can always be tried again, but
    -- as soon as Enter has been pressed only at the pace of a typed one.
    if not ok or result ~= "sent" then
      return { status = ok and presses == 0 and "held" or "retry", block = block_id,
        reason = "An earlier notice is stuck in the input (" .. (ok and result or tostring(result)) .. ")" }
    end
    notices_left[block_id] = nil
    shown = pane.screen()
    hidden = hides_input(shown, app)
  end
  if not (hidden and not composer(shown, app)) and M.has_draft(shown, app) then
    return { status = "held", block = block_id, reason = "A draft is in progress" }
  end
  if expected and not same_agent() then return changed end
  delivering[block_id] = true
  local ok, sent, problem, status = pcall(submit, app, text, pane, shown)
  delivering[block_id] = nil
  if not ok then problem, status = tostring(sent), nil end
  if not ok or not sent then
    status = status or "failed"
    if status == "failed" and text:find("^%[mesh%] ") then
      notices_left[block_id] = { text = text .. " ", app = app, pid = pid }
    end
    return { status = status, block = block_id, reason = problem }
  end
  notices_left[block_id] = nil
  return { status = state == "working" and "queued" or "delivered", block = block_id, app = app }
end

-- The Rex address of another host: its label in this server's host list,
-- else an ssh:// address of the same name.
local function address(host)
  local listed = rex.call("hosts.list", {}) or {}
  for _, entry in ipairs(listed.hosts or {}) do
    if entry.label == host then return host end
  end
  return "ssh://" .. host
end

function M.deliver_remote(block_id, host, message, from, from_block)
  local argv = { "rex", "--timeout", "20s", "-S", address(host), "do", "--json", "agent_message",
    "to=" .. block_id, "message=" .. message, "from=" .. (from or "agent") }
  if from_block then argv[#argv + 1] = "from_block=" .. from_block end
  local result, err = rex.exec(argv, { timeout = 30 })
  if not result or not result.ok then
    return { status = "held", block = block_id, host = host,
      reason = ((result and result.stderr or err or ""):match("[^\n]+") or "Host unreachable") }
  end
  local ok, receipt = pcall(rex.json.decode, result.stdout)
  receipt = ok and type(receipt) == "table" and receipt or { status = "delivered" }
  receipt.host = receipt.host or host
  return receipt
end

-- The Tasks master's ssh destination when this host is not the master
-- (REX_TASKS_MASTER, the private task-boards.json, or discovery's cache).
function M.master()
  local env = os.getenv("REX_TASKS_MASTER")
  if env and env ~= "" then return env end
  local home = os.getenv("HOME") or "."
  local state = (os.getenv("XDG_STATE_HOME") or (home .. "/.local/state")) .. "/rex/tasks"
  if read_json(state .. "/master.json") then return nil end -- this host is the master
  local config = read_json((os.getenv("XDG_CONFIG_HOME") or (home .. "/.config")) .. "/rex/task-boards.json")
  if config and type(config.master) == "string" and config.master ~= "" then return config.master end
  local route = read_json(state .. "/route.json")
  if route and not route.none and type(route.master) == "table" and type(route.master.dest) == "string"
      and route.master.dest ~= "self" then
    return route.master.dest
  end
end

local function on_master(master, args, timeout)
  local address = master:match("^ssh://") and master or ("ssh://" .. master)
  local argv = { "rex", "--timeout", "20s", "-S", address, "do", "--json", "agent_message" }
  for _, word in ipairs(args) do argv[#argv + 1] = word end
  local result, err = rex.exec(argv, { timeout = timeout or 30 })
  if not result or not result.ok then return nil, (result and result.stderr or err or ""):match("[^\n]+") end
  local ok, reply = pcall(rex.json.decode, result.stdout)
  return ok and type(reply) == "table" and reply or nil, "Invalid reply from the master"
end

local function waiting(receipt)
  return receipt.status == "held" or receipt.status == "retry"
end

-- Hands a message this host cannot deliver to the master, which retries it
-- and keeps it for the target host to pull.
function M.via_master(item)
  local master = M.master()
  if not master then return nil end
  local args = { "to=" .. item.to, "message=" .. item.message, "from=" .. (item.from or "agent"), "hold_here=true" }
  if item.from_block then args[#args + 1] = "from_block=" .. item.from_block end
  local receipt = on_master(master, args, 40)
  if not receipt or receipt.status == "failed" then return nil end
  if waiting(receipt) then receipt.held_on = master end
  return receipt
end

-- On the master: removes and returns held messages addressed to host.
function M.pull(host)
  local path = state_path()
  local outbox = read_json(path) or { items = {} }
  local keep, taken = {}, {}
  for _, item in ipairs(outbox.items or {}) do
    local _, target = M.split(item.to or "")
    if target == host then taken[#taken + 1] = item else keep[#keep + 1] = item end
  end
  if #taken > 0 then
    outbox.items = keep
    write_json(path, outbox)
  end
  return taken
end

local last_collect = 0
-- On another host: fetches messages the master holds for this host and
-- delivers them here (at most every 30 s unless forced). Returns receipts.
function M.collect(force, codex)
  local now = os.time()
  if not force and now - last_collect < 30 then return {} end
  last_collect = now
  local master = M.master()
  if not master then return {} end
  local reply = on_master(master, { "pull=" .. M.origin() }, 20)
  local receipts = {}
  for _, item in ipairs(reply and reply.items or {}) do
    local block = M.split(item.to or "")
    if block then
      local receipt = M.deliver_local(block, item.message, item.from, item.from_block, codex)
      receipt.id, receipt.to = item.id, item.to
      if waiting(receipt) then
        local path = state_path()
        local outbox = read_json(path) or { items = {} }
        item.to, item.held_at = block, item.held_at or now
        outbox.items[#outbox.items + 1] = item
        write_json(path, outbox)
      end
      receipts[#receipts + 1] = receipt
    end
  end
  return receipts
end

-- Whether a receipt asks to try again later: nothing was sent or left behind.
local function hold(item, receipt)
  local path = state_path()
  local outbox = read_json(path) or { items = {} }
  item.id = item.id or (os.time() .. "-" .. math.random(100000, 999999))
  item.held_at = item.held_at or os.time()
  item.reason = receipt.reason
  outbox.items[#outbox.items + 1] = item
  write_json(path, outbox)
  receipt.id = item.id
  return receipt
end

-- Sends one message. opts: to, message, from, from_block, rows (board rows
-- for label lookup), codex (queue function), no_hold.
function M.send(opts)
  local to, message = opts.to, opts.message
  if type(to) ~= "string" or to == "" then return { status = "failed", reason = "Choose a recipient (to=)" } end
  if type(message) ~= "string" or message == "" then return { status = "failed", reason = "Write a message" } end
  local block, host = M.split(to)
  if not block then
    local pane, problem = M.local_label(to)
    if pane then block = pane.block_id
    elseif problem then return { status = "failed", reason = problem }
    else
      local qualified = M.board_label(type(opts.rows) == "function" and opts.rows() or opts.rows, to)
      if not qualified then return { status = "failed", reason = "No pane or board contact named " .. to } end
      block, host = M.split(qualified)
    end
  end
  if host and host == M.origin() then host = nil end
  local receipt = host and M.deliver_remote(block, host, message, opts.from, opts.from_block)
    or M.deliver_local(block, message, opts.from, opts.from_block, opts.codex)
  receipt.to = to
  local item = { to = block .. (host and "@" .. host or ""), message = message, from = opts.from,
    from_block = opts.from_block }
  -- A host this machine cannot reach may be reachable from the master, and
  -- its agents poll the master: hand the message over instead of keeping it.
  if waiting(receipt) and host and not opts.hold_here and not opts.no_master then
    local relayed = M.via_master(item)
    if relayed then
      relayed.to = to
      return relayed
    end
  end
  if waiting(receipt) and not opts.no_hold then
    item.hold_here = opts.hold_here
    return hold(item, receipt)
  end
  return receipt
end

local last_flush = 0
-- Retries held messages, at most every 15 s unless forced. Returns receipts.
function M.flush(force, codex)
  local now = os.time()
  if not force and now - last_flush < retry_every then return {} end
  last_flush = now
  local path = state_path()
  local outbox = read_json(path)
  if not outbox or not outbox.items or #outbox.items == 0 then return {} end
  local keep, receipts = {}, {}
  for _, item in ipairs(outbox.items) do
    local receipt = M.send({ to = item.to, message = item.message, from = item.from, from_block = item.from_block,
      codex = codex, no_hold = true, hold_here = item.hold_here })
    receipt.id = item.id
    if waiting(receipt) and now - (item.held_at or now) < hold_for then
      item.reason = receipt.reason
      keep[#keep + 1] = item
    elseif not waiting(receipt) then
      receipts[#receipts + 1] = receipt
    end
  end
  outbox.items = keep
  write_json(path, outbox)
  return receipts
end

function M.pending()
  local outbox = read_json(state_path())
  return outbox and outbox.items or {}
end

return M
