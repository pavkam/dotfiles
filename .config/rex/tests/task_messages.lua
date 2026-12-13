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
eq(M.has_draft("output\n❯" .. nb .. "\n  status line"), false, "empty prompt")
eq(M.has_draft("❯" .. nb .. "Press up to edit queued messages\n"), false, "placeholder")
eq(M.has_draft('│ ❯ Try "fix the tests" │'), false, "suggestion placeholder")
eq(M.has_draft("❯" .. nb .. "half-typed thought\n"), true, "a draft")
eq(M.has_draft("│ ❯ refactor the parser │\n"), true, "a boxed draft")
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

print("Passed " .. checks .. " agent message checks")
