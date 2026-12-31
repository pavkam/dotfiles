-- From the checkout: rex do "$PWD/.config/rex/tests/files_location.lua"
-- Add ssh=authority (e.g. user@alias:2200) to repeat it over SSH.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or ".config/rex"
local module = root .. "/plugins/files/location.lua"
local fs = dofile(module)
local ui = dofile(root .. "/lib/ui.lua")

local function eq(actual, expected)
  assert(actual == expected, ("expected %q, got %q"):format(tostring(expected), tostring(actual)))
end

local function fails(value, reason)
  assert(value == nil and type(reason) == "string" and reason ~= "", "expected an error")
  assert(not reason:find("[%z\1-\31\127]"), "terminal control byte in error")
  return reason
end

local function paths(entries)
  local result = {}
  for _, e in ipairs(entries) do
    eq(e.name, e.path:match("[^/]+$"))
    eq(type(e.is_dir), "boolean")
    eq(type(e.size), "number")
    eq(type(e.mtime), "number")
    eq(type(e.mode), "string")
    assert(not result[e.path], "duplicate entry")
    result[e.path] = e
  end
  return result
end

local uri = assert(fs.parse("ssh://me@dev-box/root%20dir"))
eq(uri.host, "me@dev-box")
eq(uri.path, "/root dir")
eq(fs.format(uri), "ssh://me@dev-box/root%20dir")
eq(fs.parse("../x", uri).path, "/x")
eq(fs.parse("/absolute", uri).host, uri.host)
eq(fs.parse("file:///local%20path", uri).host, nil)
eq(fs.parse("ssh://me@dev-box/").path, "/")
for _, example in ipairs({
  { "alias:1", "alias", "1" },
  { "user@alias:65535", "user@alias", "65535" },
  { "user@[::1]:2200", "user@::1", "2200" },
  { "[2001:db8::1]", "2001:db8::1" },
  { "[::ffff:127.0.0.1]", "::ffff:127.0.0.1" },
  { "[fe80::1%25en0]", "fe80::1%en0" },
}) do
  local url = "ssh://" .. example[1] .. "/test"
  local loc = assert(fs.parse(url))
  eq(loc.host, example[1])
  eq(fs.format(loc), url)
  local argv = assert(fs.command(loc, { "pwd" }))
  eq(argv[#argv - 1], example[2])
  eq(argv[#argv - 2], "--")
  if example[3] then eq(argv[#argv - 4], "-p"); eq(argv[#argv - 3], example[3]) end
end
for _, bad in ipairs({ "ssh://-unexpected-option/x", "ssh://me@-host/x", "ssh://host name/x",
  "ssh://u@alias@second/x", "ssh://host/%00", "ssh://host/%Q3", "file://host/foreign",
  "ssh://host:0/x", "ssh://host:65536/x", "ssh://host:port/x", "ssh://host:/x",
  "ssh://::1/x", "ssh://[::1/x", "ssh://[abc]/x", "ssh://[::1::2]/x",
  "ssh://[::1]junk/x", "ssh://[::ffff:999.0.0.1]/x" }) do
  fails(fs.parse(bad))
end
fails(fs.command({ host = "-option", path = "/" }, { "true" }))
fails(fs.command(uri, { "true", "x\0y" }))
fails(fs.list({ path = "relative" }))
fails(fs.search(uri, "\0", false))
local pane = assert(fs.command(uri, { "editor", "/odd ' file" }, true))
eq(pane[1], "ssh")
eq(pane[2], "-tt")

local uncommon = "-type []?* \\ ' $user \n\27]0;false title\7\n"
local unicode = "雪🎵\194\155\127"
local deep_name = string.rep("level/", 36) .. unicode

local function check_async(loc)
  local view = ui.list{ id_of = function(row) return row.path end }
  local job -- of the search that reads now
  local host = setmetatable({ exec = { start = function(...)
    job = rex.exec.start(...)
    return job
  end } }, { __index = rex })
  view.source_search = { title = "Search files", fetch = function(exec, query)
    local rows, err = fs.search(loc, query, false, exec)
    return rows and { items = rows }, err
  end }
  local app = ui.app{ body = view, search = view, host = host }
  local count
  app:effect("count", function(exec) count = assert(fs.count_files(loc, exec)) end)
  eq(count, nil)
  for _ = 1, 600 do
    app:poll_work()
    if count then break end
    rex.exec({ "sleep", "0.05" })
  end
  eq(count.total, 1031) -- Includes both hidden trees, skips links, loops and the FIFO.
  eq(count.complete, true)
  app:handle("text", "/")
  local source = app.source
  app:handle("text", "many/")
  app:poll_work(source.due)
  assert(source:reading() and job)
  app:handle("clear")
  assert(not source:reading())
  app:handle("text", "雪🎵")
  eq(source.field.value, "雪🎵")
  -- A command that has ended is collected with the next pass.
  local function finish()
    app:poll_work(source.due)
    for _ = 1, 600 do
      if not source:reading() then return end
      job:wait(30)
      app:poll_work()
    end
  end
  finish()
  assert(source.ready, source.message)
  eq(#source.results.items, 1)
  eq(source:current().path, loc.path .. "/" .. deep_name)
  app:handle("clear")
  app:handle("text", "many/")
  finish()
  eq(#source.results.items, 1025)
  app:handle("refresh")
  app:poll_work()
  assert(source:reading())
  app:handle("quit")
  assert(not source:reading())
  eq(app.source, nil)
end

local setup = [[
set -eu
cd "$1"
mkdir 'Mixed Folder' .hidden .git empty blocked
mkdir -p "${3%/*}" many
printf deeper > "$3"
i=1
while [ "$i" -le 1025 ]; do : > "many/$i-$4"; i=$((i+1)); done
printf '%s' abc > "$2"
touch 'Mixed Folder/Report' .hidden/Report .git/Report plain
ln -s 'Mixed Folder' 'dir link'
ln -s plain 'file link'
ln -s 'absent' 'broken link'
ln -s "./$2" 'unusual link'
ln -s . 'self link'
mkfifo pipe
]]

local function check(host)
  local origin = { host = host, path = "/" }
  local dir = assert(fs.run(origin, { "mktemp", "-d", "/tmp/files-location.XXXXXXXX" })):gsub("\n$", "")
  assert(dir:match("^/tmp/files%-location%.%w+$"), "unexpected fixture path")
  local loc = { host = host, path = dir }
  local function child(name) return { host = host, path = dir .. "/" .. name } end
  local function cases()
    local home = assert(fs.run(origin, { "sh", "-c", [[printf '%s' "$HOME"]] }))
    eq(assert(fs.parse("~", loc)).path, home)
    if host then
      eq(assert(fs.parse("ssh://" .. host)).path, home)
      eq(assert(fs.parse("ssh://" .. host .. "/~/nested")).path, home .. "/nested")
      eq(assert(fs.parse("ssh://" .. host .. "/%7E/nested")).path, "/~/nested")
    end
    assert(fs.run(loc, { "sh", "-c", setup, "sh", dir, uncommon, deep_name, string.rep("x", 112) }))
    local odd = child(uncommon)
    local formatted = fs.format(odd)
    assert(not formatted:find("[%z\1-\31\127]"))
    eq(assert(fs.parse(formatted)).path, odd.path)
    eq(assert(fs.run(odd, { "cat", odd.path })), "abc")
    eq(assert(fs.run(loc, { "cat" }, { stdin = "bytes\0here", timeout = 10 })), "bytes\0here")
    local all, err, resolved = fs.list(loc)
    assert(all, err)
    eq(resolved.path, dir)
    local indexed = paths(all)
    local item = assert(indexed[odd.path])
    eq(item.kind, "file")
    eq(item.size, 3)
    eq(item.is_dir, false)
    assert(item.mtime > 0)
    eq(indexed[child("Mixed Folder").path].kind, "directory")
    eq(indexed[child("Mixed Folder/Report").path], nil)
    eq(indexed[child("dir link").path].kind, "link")
    eq(indexed[child("dir link").path].is_dir, true)
    eq(indexed[child("file link").path].is_dir, false)
    eq(indexed[child("broken link").path].kind, "link")
    eq(indexed[child("broken link").path].is_dir, false)
    eq(indexed[child("pipe").path].kind, "other")
    eq(#assert(fs.list(child("empty"))), 0)
    eq(#assert(fs.list(child("dir link"))), 1)
    eq(#assert(fs.list(child("many"))), 1025)
    local deep = assert(fs.search(loc, unicode, true))
    eq(#deep, 1)
    check_async(loc)
    eq(deep[1].name, unicode)
    eq(deep[1].path, child(deep_name).path)
    eq(assert(fs.run(loc, { "cat", deep[1].path })), "deeper")
    local deep_uri = assert(fs.format(child(deep_name)))
    eq(assert(fs.parse(deep_uri)).path, deep[1].path)
    assert(not deep_uri:find("\194\155", 1, true))
    if assert(fs.run(loc, { "uname", "-s" })) == "Linux\n" then
      local invalid_utf8 = "raw-\255-byte"
      assert(fs.run(loc, { "touch", child(invalid_utf8).path }))
      local raw = assert(fs.search(loc, "raw-", false))
      eq(#raw, 1)
      eq(raw[1].name, invalid_utf8)
      eq(assert(fs.parse(assert(fs.format(child(invalid_utf8))))).path, child(invalid_utf8).path)
    end

    -- Capture a real exec response. Replay missing prefixes, suffixes, whole
    -- records and individual filename bytes at the synchronous transport seam.
    local reader, wire = dofile(module)
    reader.backend_run = function(...)
      wire = assert(fs.backend_run(...))
      return wire
    end
    local one = child("Mixed Folder")
    eq(#assert(reader.list(one)), 1)
    local row = assert(wire:find("Report", 1, true))
    local footer = assert(wire:find("end 1 ", row, true))
    for _, damaged in ipairs({ wire:sub(2), wire:sub(1, -2), wire:sub(1, footer - 1),
      "files\0" .. wire:sub(footer), wire:sub(1, row - 1) .. wire:sub(row + 1) }) do
      reader.backend_run = function() return damaged end
      fails(reader.list(one))
    end
    reader.backend_run = function(endpoint, args, opts)
      local short = assert(fs.backend_run(endpoint, args, opts)):sub(1, 256)
      eq(#short, 256)
      return short
    end
    fails(reader.list(child("many")))

    local found = assert(fs.search(loc, "rEPoRt", false))
    eq(#found, 1)
    eq(found[1].path, child("Mixed Folder/Report").path)
    eq(#assert(fs.search(loc, "REPORT", true)), 2)
    eq(#assert(fs.search(loc, "xed foldeR/re", false)), 1)
    for _, q in ipairs({ "[", "]", "?", "*", "\\", uncommon }) do
      local literal = assert(fs.search(loc, q, false))
      eq(#literal, 1)
      eq(literal[1].path, odd.path)
    end
    eq(#assert(fs.search(child("empty"), "", true)), 0)
    local properties = assert(fs.info(odd))
    eq(properties.size, 3)
    assert(properties.octal and properties.atime and properties.ctime)
    properties = assert(fs.info(child("unusual link")))
    eq(properties.target, "./-type []?* \\ ' $user %0A%1B]0;false title%07%0A")
    assert(not properties.target:find("\27", 1, true))
    eq(assert(fs.info(child("broken link"))).target, "absent")

    local missing = child("missing\27[2J")
    local absent = fails(fs.list(missing))
    local not_dir = fails(fs.list(child("plain")))
    assert(absent ~= not_dir)
    fails(fs.info(missing))
    fails(fs.search(missing, "", false))
    fails(fs.run(loc, { "sh", "-c", "exit 9" }))
    if assert(fs.run(loc, { "id", "-u" })) ~= "0\n" then
      assert(fs.run(loc, { "chmod", "000", child("blocked").path }))
      fails(fs.list(child("blocked")))
      fails(fs.search(loc, "", true))
    end
  end
  local ok, detail = xpcall(cases, debug.traceback)
  assert(fs.run(loc, { "chmod", "-R", "u+rwx", dir }))
  assert(fs.run(loc, { "rm", "-rf", dir }))
  assert(ok, detail)
end

check(nil)
if rex.args.ssh then check(rex.args.ssh) end
return rex.args.ssh and "Local and SSH location checks passed" or "Local location checks passed"
