-- Notes agent API: add through the backend, list with word filters, read by ID.
-- Run with rex do (real rex.exec and rex.json) on a temporary Notes file.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local checks = 0
local function check(ok, msg) checks = checks + 1 assert(ok, msg) end
local dir = assert(rex.exec({ "mktemp", "-d" })).stdout:gsub("%s+$", "")
local path = dir .. "/notes.json"
package.path = root .. "/lib/?.lua;" .. package.path
local backend = require("dot.backend")
local function run(op, stdin) return backend.run({ exec = rex.exec }, "notes", { path, op }, { stdin = stdin or "", timeout = 5 }) end
local api = dofile(root .. "/plugins/notes/agent.lua").new(run, rex.json.decode)
check(api.list({}).count == 0, "No file means no notes")
check(not api.add({ text = "  " }), "Refuse an empty note")
local first = api.add({ title = "Deploy\tsteps", text = "1. build\n2. ship" })
check(first.saved and first.id and first.title == "Deploy steps", "Title on the first line")
local second = api.add({ text = "Port map\n3000 web, 5432 db" })
local listed = api.list({})
check(listed.count == 2 and listed.notes[1].title == "Port map" and listed.notes[2].preview:find("build", 1, true),
  "Newest first with a preview")
local found = api.list({ query = "SHIP deploy" })
check(found.count == 1 and found.notes[1].id == first.id, "Every word must match")
local read = api.read({ id = second.id })
check(read.text == "Port map\n3000 web, 5432 db", "Read the full text")
check(not api.read({ id = "nope" }), "Unknown IDs are errors")
rex.exec({ "rm", "-rf", dir })
print("Notes actions passed (" .. checks .. " checks)")
