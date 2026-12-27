-- Agent messages: pure parts of plugins/tasks/messages.lua. Runs under Rex, Lua 5.1+ or LuaJIT.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
rex = rex or { json = { decode = function() end, encode = function() return "{}" end } }
local M = assert(loadfile(root .. "/plugins/tasks/messages.lua"))()
local checks = 0
local function eq(actual, expected, context)
  checks = checks + 1
  assert(actual == expected, (context or "check") .. " expected " .. tostring(expected) .. ", got " .. tostring(actual))
end

local block, host = M.split("block:01a2-ff@rigrex")
eq(block, "block:01a2-ff") eq(host, "rigrex")
block, host = M.split("block:01a2-ff")
eq(block, "block:01a2-ff") eq(host, nil)
eq(M.split("agent-x"), nil, "a label is not a block")
eq(M.split("block:01a2@-oProxyCommand"), nil, "a host must not look like an option")

local nb = "\194\160"
local line = "────────"
local function boxed(prompt) return line .. "\n" .. prompt .. "\n" .. line end
eq(M.has_draft("output\n" .. boxed("❯" .. nb) .. "\n  status line"), false, "empty prompt")
eq(M.has_draft(boxed("❯" .. nb .. "Press up to edit queued messages")), false, "placeholder")
eq(M.has_draft('╭──────╮\n│ ❯ Try "fix the tests" │\n╰──────╯'), false, "suggestion placeholder")
eq(M.has_draft(boxed("❯" .. nb .. "half-typed thought")), true, "a draft")
eq(M.has_draft("╭──────╮\n│ ❯ refactor the parser │\n╰──────╯"), true, "a boxed draft")
eq(M.has_draft("no prompt here"), false, "no prompt row")

local rows = {
  { agent = "agent-x", block_id = "block:old@rigrex", version = 3 },
  { agent = "agent-x", block_id = "block:new@rigrex", version = 9 },
  { owner_agent = "agent-y", owner_block = "block:y@aelita", version = 5 },
  { pane_name = "Writer", block_id = "block:w", version = 2 },
}
eq(M.board_label(rows, "agent-x"), "block:new@rigrex", "the newest row wins")
eq(M.board_label(rows, "agent-y"), "block:y@aelita", "claim owners count")
eq(M.board_label(rows, "Writer"), "block:w", "pane names count")
eq(M.board_label(rows, "nobody"), nil)

eq(M.send({ to = "", message = "x" }).status, "failed")
eq(M.send({ to = "agent-x", message = "" }).status, "failed")

eq(M.has_draft("› Ask Codex to do anything\n─────\nstatus", "codex"), false)
eq(M.has_draft("› Ask Codex to do anything  \n      \nmodel and cwd", "codex"), false)
eq(M.has_draft("› my draft\n─────", "codex"), true)
eq(M.has_draft("permission dialog", "codex"), true)

-- A queue receipt never causes a second paste. A terminal submission needs
-- a visible, unchanged prompt on both sides of the delay.
local file = assert(io.open(root .. "/plugins/tasks/messages.lua"))
local source = file:read("*a")
file:close()
local function trial(app, change, receipt)
  local steps = {}
  local prompt = app == "codex" and "› " or "❯ "
  local input = change == "draft" and "unfinished" or ""
  local pid = 5
  local host = { block = {} }
  function host.call(method, args)
    if method == "session.list" then return { sessions = { { session_id = "s" } } } end
    if method == "session.list_blocks" then return { blocks = { { block_id = "block:t" } } } end
    if method == "block.event" then
      eq(args.event.type, "paste")
      steps[#steps + 1] = "paste"
      input = args.event.payload.text
      eq(input, "[lead] Ready for review ")
      return true
    end
  end
  function host.block.call(_, method, args)
    if method == "program_status" then
      return { records = { { app = app, state = "working", owner = { pid = pid } } } }
    elseif method == "format" then
      return { content = "────────\n" .. prompt .. input .. "\n────────\nstatus" }
    elseif method == "write" then
      eq(args.data, "\r")
      steps[#steps + 1] = "enter"
      input = ""
      return true
    end
  end
  function host.sleep(seconds)
    if seconds < 0.5 then return end
    eq(seconds, app == "codex" and 1 or 0.5)
    steps[#steps + 1] = "wait"
    if change == "edit" then input = input .. " new text"
    elseif change == "wrapped" then input = "[lead] Ready\n  for review"
    elseif change == "replace" then pid = 6 end
  end
  local plugin = assert((loadstring or load)("local rex = ...\n" .. source))(host)
  local result = plugin.deliver_local("block:t", "Ready for review", "lead", nil, function() return receipt end)
  return result.status .. ":" .. table.concat(steps, "/")
end
for _, app in ipairs({ "codex", "claude-code" }) do
  eq(trial(app, nil, "unregistered"), "queued:paste/wait/enter")
  eq(trial(app, "wrapped", "unregistered"), "queued:paste/wait/enter")
  eq(trial(app, "draft", "unregistered"), "held:")
  eq(trial(app, "edit", "unregistered"), "failed:paste/wait")
  eq(trial(app, "replace", "unregistered"), "failed:paste/wait")
end
eq(trial("codex", nil, true), "queued:")
eq(trial("codex", nil, false), "failed:")

print("Passed " .. checks .. " agent message checks")
