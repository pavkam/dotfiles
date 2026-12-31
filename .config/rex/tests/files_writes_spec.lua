-- Every write of Files with real files in a folder of its own: with an answer lost
-- at each step, and cancelled before each step.
-- Runs real commands for over a minute. Run with: busted (from .config/rex)
local here = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local modules = here .. "/plugins/files/"

local function quoted(argv)
  local words = {}
  for i, word in ipairs(argv) do words[i] = "'" .. tostring(word):gsub("'", "'\\''") .. "'" end
  return table.concat(words, " ")
end

describe("Writes of Files", function()
  local root, rex_before, pcall_before, count
  local fs, ops

  local function exec(argv)
    local out, err = root .. "/.out", root .. "/.err"
    local _, _, code = os.execute(quoted(argv) .. " >" .. quoted{ out } .. " 2>" .. quoted{ err } .. " </dev/null")
    local function read(path)
      local source = assert(io.open(path, "rb"))
      local text = source:read("*a")
      source:close()
      os.remove(path)
      return text
    end
    return { ok = code == 0, code = code, stdout = read(out), stderr = read(err) }
  end
  local function sh(script, ...)
    local result = exec({ "sh", "-ec", script, "sh", ... })
    assert(result.ok, result.stderr)
    return result.stdout
  end

  setup(function()
    root = io.popen("mktemp -d"):read("*l")
    rex_before, pcall_before, count = _G.rex, _G.pcall, 0
    _G.rex = { exec = exec }
    fs = assert(loadfile(modules .. "location.lua"))()
    ops = assert(loadfile(modules .. "operations.lua"))().new(fs)
    assert(loadfile(modules .. "archive.lua"))().attach(fs, ops)
  end)
  teardown(function()
    _G.rex = rex_before
    assert(root:match("^/.+/tmp%.[%w]+$"))
    os.execute("rm -rf " .. quoted{ root })
  end)

  -- Rex runs Lua 5.1, where a step cannot yield through pcall.
  local function pcall_of_rex(fn, ...)
    local thread = coroutine.create(fn)
    local results = { coroutine.resume(thread, ...) }
    if coroutine.status(thread) ~= "dead" then return false, "attempt to yield across a C-call boundary" end
    return results[1], results[2], results[3]
  end

  -- The step in a command.
  local reads = { identify = true, inspect = true, ["check-types"] = true, ["same-device"] = true, fingerprint = true,
    identity = true, ["check-file"] = true, snapshot = true, shared = true, members = true, test = true }
  local function step_of(argv)
    for i, word in ipairs(argv) do
      if word == "op" or word == "archive" and argv[i - 1] == "files" then return argv[i + 1] end
    end
    return argv[1]
  end

  -- Runs one operation as a dialog does. fault(i, step) says what happens to
  -- step i: "lost" runs it and loses the answer, "gone" loses it before it runs.
  -- across: as if source and destination were on two volumes.
  local function operate(fault, run, across)
    local steps, sent = {}, {}
    local work = {}
    function work.exec(argv)
      coroutine.yield()
      local name = step_of(argv)
      steps[#steps + 1] = name
      if not reads[name] then
        local words = quoted(argv)
        assert(not sent[words], "Sent twice: " .. name)
        sent[words] = true
      end
      local what = fault and fault(#steps, name, work, argv)
      if type(what) == "table" then return what end
      if what == "gone" then return nil, "timed out" end
      local result = exec(argv)
      if what == "lost" then return { ok = false, code = 255, stdout = "", stderr = "" } end
      if across and name == "same-device" then result.stdout = "no\n" end
      return result
    end
    local thread = coroutine.create(function() return run(work) end)
    local results
    repeat
      _G.pcall = pcall_of_rex
      results = { coroutine.resume(thread) }
      _G.pcall = pcall_before
      assert(results[1], results[2])
    until coroutine.status(thread) == "dead"
    return { ok = results[2], err = results[3], state = results[4], steps = steps }
  end

  local function folder()
    count = count + 1
    local dir = root .. "/" .. count
    sh('mkdir "$1" "$1/to"; printf content >"$1/item"; printf old >"$1/old"', dir)
    return dir
  end
  local function identified(path)
    local found = assert(fs.identify({ { path = path } }))[1]
    return { path = path, identity = assert(found.identity, path) }
  end
  -- Every file and link below dir with its content, private folders included.
  local function contents(dir)
    local found = {}
    local list = [[cd "$1"; find . -type f -exec sh -c 'for f; do
      printf "%s=%s\n" "$f" "$(tr -d "\000\n" <"$f")"; done' sh {} +]]
    for line in sh(list, dir):gmatch("[^\n]+") do
      local path, text = line:match("^%./(.-)=(.*)$")
      if path then found[path] = text end
    end
    return found
  end
  local function private(dir)
    return sh('cd "$1"; find . -name ".rex-*" -prune -print', dir):gsub("^%./", ""):gsub("\n$", "")
  end
  -- Whether every file is in a private folder.
  local function left_only(found)
    for path in pairs(found) do if not path:find("^%.rex%-") then return false end end
    return true
  end
  local function holds(found, text)
    for _, value in pairs(found) do if value == text then return true end end
    return false
  end

  local function new(dir, name) return { path = dir .. "/to/" .. (name or "new") } end
  local cases = {
    copy = { run = function(dir, work) return ops.copy({ path = dir .. "/item" }, new(dir), work) end,
      done = { item = "content", ["to/new"] = "content", old = "old" } },
    move = { run = function(dir, work, item) return ops.move(item, new(dir), work) end,
      done = { ["to/new"] = "content", old = "old" } },
    ["move between volumes"] = { run = function(dir, work, item) return ops.move(item, new(dir), work) end,
      done = { ["to/new"] = "content", old = "old" }, across = true },
    replace = { run = function(dir, work, _, old) return ops.replace({ path = dir .. "/item" }, old, work) end,
      done = { item = "content", old = "content" }, replaces = true },
    remove = { run = function(_, work, item) return ops.remove(item, nil, work) end,
      done = { old = "old" }, removes = true },
    touch = { run = function(dir, work) return ops.touch(new(dir), nil, work) end,
      done = { item = "content", old = "old", ["to/new"] = "" } },
    archive = { run = function(dir, work)
        return ops.archive({ { path = dir .. "/item" } }, new(dir, "a.tgz"), work)
      end,
      done = { item = "content", old = "old" }, made = "to/a.tgz" },
    extract = { run = function(dir, work) return ops.extract({ path = dir .. "/a.tgz" }, new(dir), work) end,
      -- Without the variable, tar on macOS packs extended attributes as a file ._item.
      before = function(dir) sh('cd "$1"; COPYFILE_DISABLE=1 tar -czf a.tgz item', dir) end,
      done = { item = "content", old = "old", ["to/new/item"] = "content" }, made = "a.tgz" },
  }
  local function start(case, fault)
    local dir = folder()
    if case.before then case.before(dir) end
    local item, old = identified(dir .. "/item"), identified(dir .. "/old")
    local before = contents(dir)
    local result = operate(fault, function(work) return case.run(dir, work, item, old) end, case.across)
    return result, dir, contents(dir), before
  end
  local function without(found, name)
    local copy = {}
    for path, text in pairs(found) do if path ~= name then copy[path] = text end end
    return copy
  end

  for name, case in pairs(cases) do
    describe(name, function()
      local steps

      it("works on the executor of a dialog and leaves nothing private behind", function()
        local result, dir, after = start(case)
        assert(result.ok, result.err)
        assert.is_nil(result.err)
        assert.same(case.done, without(after, case.made))
        if case.made then assert(after[case.made]) end
        assert.equal("", private(dir))
        steps = result.steps
      end)

      it("never loses content when an answer is lost, and says what is not confirmed", function()
        for i = 1, #steps do
          -- Losing the answer of a step that only looks is the same either way.
          for _, what in ipairs(reads[steps[i]] and { "gone" } or { "lost", "gone" }) do
            local result, dir, after = start(case, function(n) return n == i and what or nil end)
            local label = ("%s %s %d %s · %s"):format(name, what, i, steps[i], tostring(result.err))
            local complete = true
            for path, text in pairs(case.done) do complete = complete and after[path] == text end
            if result.ok then assert(complete, label)
            else
              -- Only a change that may have happened is "Not confirmed".
              local unsure = result.err:find("Not confirmed", 1, true) ~= nil
              assert(unsure == (result.state == "unsure"), label)
              if not unsure then
                assert(after.item == "content" and after.old == "old", label)
                assert(left_only(contents(dir .. "/to")), label)
              end
            end
            if not case.removes then assert(holds(after, "content"), label) end
            if case.removes and what == "gone" then assert(after.item == "content", label) end
            if not case.replaces then assert(after.old == "old", label) end
            local left = private(dir)
            if left ~= "" then
              for path in left:gmatch("[^\n]+") do
                local leaf = path:match("[^/]+$")
                assert(result.err and (result.err:find(leaf, 1, true) or result.err:find(".rex-archive.…", 1, true)),
                  label .. " leaves " .. path)
              end
            end
          end
        end
      end)

      it("changes nothing when it is cancelled before the change, and cleans up", function()
        for i = 1, #steps do
          local result, dir, after, before = start(case, function(n, _, work)
            if n == i then work.cancelled = true end
          end)
          local label = ("%s cancelled at %d %s · %s"):format(name, i, steps[i], tostring(result.err))
          assert.equal("", private(dir), label)
          if result.ok then
            for path, text in pairs(case.done) do assert(after[path] == text, label) end
          else
            assert.equal("Cancelled", result.err, label)
            assert.same(before, after, label)
          end
        end
      end)
    end)
  end

  it("refuses an item that was replaced since the question", function()
    for _, name in ipairs({ "move", "remove", "replace" }) do
      local dir = folder()
      local item, old = identified(dir .. "/item"), identified(dir .. "/old")
      sh('cd "$1"; rm item old; printf other >item; printf other >old', dir)
      local result = operate(nil, function(work) return cases[name].run(dir, work, item, old) end)
      assert(not result.ok and result.err:find("hanged", 1, true), name .. " · " .. tostring(result.err))
      assert.same({ item = "other", old = "other" }, contents(dir))
      assert.equal("", private(dir))
    end
  end)

  it("names no private folder that the refused step has removed itself", function()
    local dir = folder()
    local item = identified(dir .. "/item")
    local result = operate(function(_, step, _, argv)
      if step ~= "rename-publish" then return nil end
      for _, word in ipairs(argv) do
        if word:find("/.rex-files.", 1, true) then sh('rmdir "$1"', word) end
      end
      return { ok = false, code = 1, stdout = "", stderr = "No space left on device" }
    end, function(work) return ops.move(item, { path = dir .. "/to/new" }, work) end)
    assert.is_nil(result.ok)
    assert.equal("No space left on device", result.err)
    assert.equal("content", contents(dir).item)
    assert.equal("", private(dir))
  end)

  it("says that something may remain only when the answer to the cleanup is lost", function()
    local full = { ok = false, code = 1, stdout = "", stderr = "No space left on device" }
    local refused = { ok = false, code = 1, stdout = "", stderr = "Permission denied" }
    local why = { lost = "files failed (exit 255)", gone = "The host did not answer in time",
      refused = "Permission denied" }
    for _, case in ipairs({
      { name = "copy", refused = "A private folder remains at DIR/to/PRIVATE",
        lost = "A private folder may remain at DIR/to/PRIVATE" },
      { name = "move between volumes", refused = "Moved. The original also remains at DIR/PRIVATE/item",
        lost = "Moved. The original may also remain at DIR/PRIVATE/item" },
      { name = "move between volumes", publish = full,
        refused = "No space left on device. Original restored. A private folder remains at DIR/PRIVATE",
        lost = "No space left on device. Original restored. A private folder may remain at DIR/PRIVATE" },
      { name = "extract", refused = "A private folder remains at DIR/to/PRIVATE",
        lost = "A private folder may remain at DIR/to/PRIVATE", folder = "/.rex-archive." },
    }) do
      for how, reason in pairs(why) do
        -- Only the first publish and the first cleanup of that folder go wrong.
        local first = { publish = case.publish, discard = how == "refused" and refused or how }
        local result, dir = start(cases[case.name], function(_, step, _, argv)
          local place = case.folder or "/.rex-files."
          if step == "discard" and not table.concat(argv, " "):find(place, 1, true) then return nil end
          local what = first[step]
          first[step] = nil
          return what
        end)
        local said = result.err:gsub(dir, "DIR"):gsub("%.rex%-%l+%.%w+", "PRIVATE")
        assert.equal((case[how] or case.lost) .. " (" .. reason .. ")", said)
        assert.equal(how == "lost", private(dir) == "")
      end
    end
  end)

  it("handles two hard links to one file in one operation", function()
    for _, name in ipairs({ "remove", "move", "chmod" }) do
      local dir = folder()
      sh('ln "$1/item" "$1/twin"', dir)
      local one, two = identified(dir .. "/item"), identified(dir .. "/twin")
      local result = operate(nil, function(work)
        local to = name == "chmod" and "600" or nil
        local ok, err = ops[name](one, to or name == "move" and { path = dir .. "/to/one" } or nil, work)
        if not ok then return ok, err end
        return ops[name](two, to or name == "move" and { path = dir .. "/to/two" } or nil, work)
      end)
      assert(result.ok, name .. " · " .. tostring(result.err))
      assert.equal("", private(dir))
    end
  end)

  it("tells a changed mode after a lost answer, and never sends it again", function()
    local dir = folder()
    local item = identified(dir .. "/item")
    local result = operate(function(_, step) return step == "chmod" and "lost" end,
      function(work) return ops.chmod(item, "600", work) end)
    assert(result.ok, result.err)
    item = identified(dir .. "/item")
    result = operate(function(_, step) return step == "chmod" and "gone" end,
      function(work) return ops.chmod(item, "640", work) end)
    assert.equal("unsure", result.state)
    assert(result.err:find(dir .. "/item", 1, true))
  end)
end)
