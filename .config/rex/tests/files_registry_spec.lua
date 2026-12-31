-- How Files panes find and tell each other, with state and event files in a folder
-- of the test and a Rex that answers when told to.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local module = assert(loadfile(root .. "/plugins/files/directory_panes.lua"))()

describe("The registry of Files panes", function()
  local dir, getenv, blocks, asked, answers, calls, fs

  local function block(n) return ("block:00000000-0000-7000-8000-%012d"):format(n) end
  local function folder(n) return dir .. "/" .. block(n):sub(7) end
  local function sh(command) assert(os.execute(command)) end
  local function events_of(n)
    local names = {}
    for name in io.popen("ls -1 '" .. folder(n) .. "'"):lines() do
      if name:match("^event") then names[#names + 1] = name end
    end
    return #names
  end
  -- A table goes through unencoded, by a name that stands for it.
  local json = {}
  function json.encode(value)
    local keys, parts = {}, {}
    for key in pairs(value) do keys[#keys + 1] = key end
    table.sort(keys)
    for _, key in ipairs(keys) do
      local item = value[key]
      parts[#parts + 1] = key .. "=" .. (type(item) == "table" and table.concat(item, ",") or tostring(item))
    end
    return table.concat(parts, "\t")
  end
  function json.decode(text)
    if answers[text] then return answers[text] end
    if text == "broken" then error("Not JSON") end
    local value = {}
    for key, item in text:gmatch("([%w_]+)=([^\t]*)") do value[key] = tonumber(item) or item end
    return value
  end

  -- What Rex says to a method, natively and through its command.
  local function reply(method, queries)
    if method == "target.resolve" then
      local results = {}
      for _, id in ipairs(queries) do
        results[#results + 1] = { query = id, status = blocks[id] and "resolved" or "missing", target = blocks[id] }
      end
      return { results = results }
    end
    return { sessions = { { session_id = "s1", label = "Work" } } }
  end
  local function pane(n)
    sh("mkdir -p '" .. folder(n) .. "'")
    blocks[block(n)] = blocks[block(n)]
      or { block_id = block(n), window_id = "w", session_id = "s1", label = "📁 Files" }
    local host = { block_id = block(n), session_id = "s1", args = {}, json = json }
    function host.call(method, args)
      calls[#calls + 1] = method
      if method == "session.set_block_label" then
        blocks[args.block_id].label = args.label
        return {}
      end
      return reply(method, args.queries)
    end
    function host.exec() error("This would block the viewer") end
    return module.new(host, fs, ui)
  end

  -- An executor that waits before each answer. fault(name) can change it.
  local fault
  local function exec(argv)
    local name = argv[1] == "rex" and argv[7] or argv[1]
    asked[#asked + 1] = name
    coroutine.yield(name)
    local changed = fault and fault(name)
    if changed then return changed end
    if argv[1] == "ls" then
      local pipe = io.popen("ls -1 '" .. argv[3] .. "'")
      local text = pipe:read("*a")
      pipe:close()
      return { ok = true, stdout = text }
    end
    local key, queries = "answer " .. #asked, {}
    for id in (argv[8] or ""):gmatch("block:[%x%-]+") do queries[#queries + 1] = id end
    answers[key] = reply(name, queries)
    return { ok = true, stdout = key }
  end
  local function finish(fn)
    local thread = coroutine.create(fn)
    local results
    repeat
      results = { coroutine.resume(thread) }
      assert(results[1], results[2])
    until coroutine.status(thread) == "dead"
    return results[2], results[3], results[4]
  end
  local function kinds(events)
    local out = {}
    for i, e in ipairs(events) do out[i] = e.kind .. " " .. e.from.path end
    return table.concat(out, ", ")
  end

  before_each(function()
    dir = io.popen("mktemp -d"):read("*l")
    blocks, asked, answers, calls, fault = {}, {}, {}, {}, nil
    local real = os.getenv
    getenv = stub(os, "getenv", function(name) return name == "REX_FILES_PANES" and dir or real(name) end)
    fs = { format = function(loc) return loc.path end, parse = function(text) return text and { path = text } end }
  end)
  after_each(function()
    getenv:revert()
    assert(dir:match("^/.+/tmp%.[%w]+$"))
    os.execute("rm -rf '" .. dir .. "'")
  end)

  it("lists the other panes with one question to Rex, and names sessions only when asked", function()
    local one, two, three = pane(1), pane(2), pane(3)
    one.publish({ path = "/a" })
    two.publish({ path = "/b" })
    two.set_marks({ path = "/b" }, 4)
    three.publish({ path = "/c" })
    blocks[block(3)] = nil -- closed, with its files left behind
    local found = finish(function() return one.list(exec) end)
    assert.same({ "ls", "target.resolve" }, asked)
    assert.equal(1, #found)
    assert.equal("/b", found[1].loc.path)
    assert.equal(4, found[1].marks)
    assert.is_nil(found[1].session_name)
    found = finish(function() return one.list(exec, true) end)
    assert.equal("Work", found[1].session_name)
    assert.same({}, calls)
  end)

  it("says so when Rex or the pane does not answer", function()
    local one = pane(1)
    pane(2).publish({ path = "/b" })
    fault = function(name) if name == "target.resolve" then return { ok = false, stderr = "Rex is away\nmore" } end end
    local found, err, gone = finish(function() return one.get(block(2), exec) end)
    assert.is_nil(found)
    assert.equal("Rex is away", err)
    assert.is_false(gone)
    fault = nil
    blocks[block(2)] = nil
    found, err, gone = finish(function() return one.get(block(2), exec) end)
    assert.is_nil(found)
    assert.truthy(err:find("no longer available", 1, true))
    assert.is_true(gone)
    sh("rm -r '" .. folder(2) .. "'")
    found, err = one.notify(block(2), "refresh", { path = "/a" }, { path = "/b" })
    assert.is_nil(found)
    assert.truthy(err:find("no longer available", 1, true))
  end)

  describe("events", function()
    local one, two
    before_each(function()
      one, two = pane(1), pane(2)
      finish(function() return two.events(exec) end)
    end)
    local function tell(path) assert(one.notify(block(2), "refresh", { path = path }, { path = "/b" })) end
    local function take()
      local events = finish(function() return two.events(exec) end)
      return events
    end

    it("come in order and stay until they were handled", function()
      assert.is_false(two.waiting())
      tell("/1")
      tell("/2")
      assert.is_true(two.waiting())
      local events = take()
      assert.equal("refresh /1, refresh /2", kinds(events))
      assert.equal(2, events_of(2))
      two.done(events[1])
      assert.is_false(two.waiting())
      two.later(true)
      assert.is_false(two.waiting())
      -- The second one has to wait for something, and a third comes.
      two.later()
      tell("/3")
      assert.is_true(two.waiting())
      events = take()
      assert.equal("refresh /2, refresh /3", kinds(events))
      for _, event in ipairs(events) do two.done(event) end
      assert.equal(0, events_of(2))
    end)

    it("survive a read that fails, is cancelled or is overtaken", function()
      tell("/1")
      assert.is_true(two.waiting())
      fault = function(name) if name == "ls" then return { ok = false, stderr = "Busy" } end end
      assert.is_nil(take())
      fault = nil
      -- Not on every tick after a failure, but again.
      assert.is_false(two.waiting())
      local later = os.time() + 3
      local time = stub(os, "time", function() return later end)
      local again = two.waiting()
      time:revert()
      assert.is_true(again)
      -- Cancelled: the read never goes on.
      coroutine.resume(coroutine.create(function() return two.events(exec) end))
      tell("/2")
      assert.is_true(two.waiting())
      -- One that comes after the folder was listed is seen next time.
      local thread = coroutine.create(function() return two.events(exec) end)
      coroutine.resume(thread)
      local _, events = coroutine.resume(thread)
      assert.equal("refresh /1, refresh /2", kinds(events))
      tell("/3")
      assert.is_true(two.waiting())
      assert.equal("refresh /1, refresh /2, refresh /3", kinds(take()))
    end)

    it("signalled during a read are not taken for listed", function()
      tell("/1")
      assert.is_true(two.waiting())
      local thread = coroutine.create(function() return two.events(exec) end)
      coroutine.resume(thread)
      tell("/2")
      assert.is_true(two.waiting())
      coroutine.resume(thread)
      assert.is_true(two.waiting())
    end)

    it("are found by a viewer that has reloaded, and broken ones are dropped", function()
      tell("/1")
      assert.is_true(two.waiting())
      local file = assert(io.open(folder(2) .. "/event-000000000001-00000000-0000-7000-8000-000000000001-1", "w"))
      file:write("broken")
      file:close()
      local reloaded = pane(2)
      assert.is_true(reloaded.waiting())
      local events = finish(function() return reloaded.events(exec) end)
      assert.equal("refresh /1", kinds(events))
      assert.equal(1, events_of(2))
    end)
  end)

  describe("the label", function()
    local one
    local function label() return blocks[block(1)].label end
    local function name(path) finish(function() return one.relabel({ path = path }, exec) end) end
    before_each(function()
      one = pane(1)
      one.publish({ path = "/x" })
    end)

    it("follows the folder, also after a reload", function()
      name("/x/first")
      assert.equal("📁 Files · first · 00000001", label())
      one = pane(1)
      name("/x/second")
      assert.equal("📁 Files · second · 00000001", label())
      assert.equal(label(), one.label)
    end)

    it("never replaces the name a user gave, not even during the look", function()
      local thread = coroutine.create(function() return one.relabel({ path = "/x/first" }, exec) end)
      coroutine.resume(thread)
      blocks[block(1)].label = "Mine"
      assert(coroutine.resume(thread))
      assert.equal("Mine", label())
      assert.equal("Mine", one.label)
      name("/x/second")
      assert.equal("Mine", label())
    end)

    it("is left alone when Rex does not answer", function()
      fault = function() return { ok = false, stderr = "Rex is away" } end
      name("/x/first")
      assert.equal("📁 Files", label())
      assert.same({}, calls)
    end)
  end)
end)
