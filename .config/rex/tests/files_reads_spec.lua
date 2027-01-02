-- Files reads over SSH: the look for a live master, the request and an upload all
-- run on the exec of the read, so nothing holds up a frame.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")

describe("Files reads over SSH", function()
  local fs, host, page, jobs, answers, blob_path, old_rex, old_mux
  local there = { host = "box", path = "/work" }

  -- What a command is for. The words after "--" are one quoted shell line.
  local function step(argv)
    local line = table.concat(argv, " ")
    if line:find("build.py", 1, true) then return "build" end
    if line:find("-O check", 1, true) then return "master" end
    return line:match("'files' '(%a+)'") or "other"
  end
  local function steps()
    local out = {}
    for i, job in ipairs(jobs) do out[i] = job.step end
    return table.concat(out, " ")
  end
  local function settle()
    for _ = 1, 12 do page:poll_work() end
  end

  before_each(function()
    package.loaded["dot.backend"] = nil
    old_rex, old_mux = rawget(_G, "rex"), ui.host.mux_dir
    blob_path = os.tmpname()
    jobs = {}
    answers = { build = { ok = true, code = 0, stdout = ("a"):rep(64) .. " " .. blob_path .. "\n", stderr = "" },
      master = { ok = false, code = 255, stdout = "", stderr = "" } }
    local function start(argv, options)
      local job = { argv = argv, options = options or {}, step = step(argv) }
      function job.running() return false end
      function job:wait() return answers[self.step] or { ok = false, code = 1, stdout = "", stderr = "No answer" } end
      function job.kill() end
      jobs[#jobs + 1] = job
      return job
    end
    host = { exec = setmetatable({ start = start },
      { __call = function(_, argv) error("This would block the viewer: " .. step(argv), 0) end }) }
    _G.rex = host
    ui.host.reset()
    -- The private socket folder is made once per process, on this machine.
    ui.host.mux_dir = function() return "/tmp/mux" end
    fs = assert(loadfile(root .. "/plugins/files/location.lua"))(ui)
    require("dot.backend").locate = function() return root .. "/backend" end
    page = ui.app{ host = host, body = ui.label{ text = "x" } }
  end)
  after_each(function()
    ui.host.mux_dir = old_mux
    _G.rex = old_rex
    os.remove(blob_path)
    package.loaded["dot.backend"] = nil
  end)

  local row = "-rw-r--r-- 7 100 0 0 0\0a.txt\0"
  local listing = "files\0" .. row .. ("end 1 %d\0"):format(#row)

  it("lists a folder without blocking", function()
    answers.list = { ok = true, code = 0, stdout = listing, stderr = "" }
    local entries, resolved
    page:effect("list", function(exec)
      local found, err, loc = fs.list(there, exec)
      entries, resolved = assert(found, err), loc
    end)
    assert.is_nil(entries)
    settle()
    assert.equal("build master list", steps())
    assert.equal(20, jobs[3].options.timeout)
    assert.equal("/work/a.txt", entries[1].path)
    assert.equal(there, resolved)
  end)

  it("says why a folder can't be read", function()
    answers.list = { ok = false, code = 255, stdout = "", stderr = "ssh: connect to host box: Connection refused" }
    local problem
    page:effect("list", function(exec) problem = select(2, fs.list(there, exec)) end)
    settle()
    assert.equal("The host refused the SSH connection", problem)
    page:effect("list", function(exec) problem = select(2, fs.list({ path = "relative" }, exec)) end)
    settle()
    assert.equal("Invalid file location", problem)
  end)

  it("names the host when the connection breaks, and changes no other reason", function()
    local lost = "The connection to box was lost"
    for _, case in ipairs({
      { "", lost }, { "\r\n", lost }, { "client_loop: send disconnect: Broken pipe\r\n", lost },
      { "Connection to box closed by remote host.\r\n", lost }, { "Timeout, server box not responding.\r\n", lost },
      { "Warning: Permanently added 'box' to the list of known hosts.\r\n", lost },
      { "Bad packet length 7.\r\n", lost .. " (Bad packet length 7.)" },
      { "ssh: connect to host box: Connection refused", "The host refused the SSH connection" },
      { "me@box: Permission denied (publickey).",
        "Sign in with ssh in the pane first; viewers never ask for passwords" },
      -- What a backend of another version may still send.
      { "ssh failed (exit 255)\ntar: This does not look like a tar archive\n",
        "ssh failed (exit 255); tar: This does not look like a tar archive", 1 },
      { "/a\nb: No space left on device\n", "/a%0Ab: No space left on device", 1 },
      { "/a: Permission denied\n", "/a: Permission denied", 1 },
    }) do
      answers.list = { ok = false, code = case[3] or 255, stdout = "", stderr = case[1] }
      local problem
      page:effect("list", function(exec) problem = select(2, fs.list(there, exec)) end)
      settle()
      assert.equal(case[2], problem)
    end
  end)

  it("separates what a program says on several lines", function()
    local function reason(argv, stderr, loc)
      local out, why, unsure = fs.run(loc or { path = "/" }, argv, nil, function()
        return { ok = false, code = 1, stdout = "", stderr = stderr }
      end)
      assert.is_nil(out)
      assert.is_false(unsure)
      return why
    end
    assert.equal("mkdir: /a: No space left on device; mkdir: /b: No space left on device",
      reason({ "mkdir" }, "mkdir: /a: No space left on device\nmkdir: /b: No space left on device\n"))
    assert.equal("mv: /a%0Ab: Permission denied", reason({ "mv" }, "mv: /a\nb: Permission denied\n"))
  end)

  it("searches, reads properties and counts without blocking", function()
    answers.search = { ok = true, code = 0, stdout = listing, stderr = "" }
    answers.info = { ok = true, code = 0, stdout = "-rw-r--r-- 7 100 0 0 0\0\0" .. table.concat({ "0644", "", "", "", "", "" }, "\0"), stderr = "" }
    answers.count = { ok = true, code = 0, stdout = "12 complete\n", stderr = "" }
    local found, info, count
    page:effect("search", function(exec) found = assert(fs.search(there, "a", false, exec)) end)
    settle()
    page:effect("info", function(exec) info = assert(fs.info(there, exec)) end)
    settle()
    page:effect("count", function(exec) count = assert(fs.count_files(there, exec)) end)
    settle()
    assert.equal("a.txt", found[1].name)
    assert.equal(7, info.size)
    assert.same({ total = 12, complete = true }, count)
    assert.equal("build master search info count", steps())
  end)

  it("finds the folder of a pane on the exec that it is given", function()
    answers.locate = { ok = true, code = 0, stdout = "/home/me\n", stderr = "" }
    local loc
    page:effect("locate", function(exec)
      loc = assert(fs.locate({ kind = "ssh", id = "ssh:box", label = "box", cwd = "~",
        ssh = { dest = "box", argv = {} } }, exec))
    end)
    settle()
    assert.same({ host = "box", path = "/home/me" }, loc)
    assert.equal("build master locate", steps())
  end)

  it("watches folders by their times without blocking", function()
    answers.mtimes = { ok = true, code = 0, stdout = "100\n", stderr = "" }
    local watch = dofile(root .. "/plugins/files/watch.lua").new(ui, fs, host)
    watch:set("box", { "/work" }, 0)
    for i = 1, 6 do assert.is_nil(watch:poll(i / 10, 2)) end
    assert.equal("build master mtimes", steps())
    answers.mtimes = { ok = true, code = 0, stdout = "101\n", stderr = "" }
    local changed
    for i = 1, 6 do changed = changed or watch:poll(3 + i / 5, 2) end
    assert.is_true(changed["/work"])
    watch:stop()
  end)

  it("looks for the provider without blocking", function()
    answers.hosted = { ok = true, code = 0, stdout = "{}", stderr = "" }
    host.json = { decode = function() return { provider = "GitHub", path = "o/r" } end }
    local hosted = dofile(root .. "/plugins/files/hosted.lua").new(ui, host, fs.backend(there))
    page:effect("detect", function(exec) hosted:detect("/work", "main", exec) end)
    settle()
    assert.equal("GitHub", hosted.project.provider)
    assert.equal("build master hosted", steps())
    assert.equal(5, jobs[3].options.timeout)
  end)

  it("tells a repository without a provider from a failed lookup", function()
    answers.hosted = { ok = true, code = 0, stdout = "{}", stderr = "" }
    host.json = { decode = function() return {} end }
    local hosted = dofile(root .. "/plugins/files/hosted.lua").new(ui, host, fs.backend(there))
    local found, err
    page:effect("detect", function(exec) found, err = hosted:detect("/work", "main", exec) end)
    settle()
    assert.is_false(found)
    answers.hosted = { ok = false, code = 1, stdout = "", stderr = "" }
    page:effect("detect", function(exec) found, err = hosted:detect("/work", "main", exec) end)
    settle()
    assert.is_nil(found)
    assert.truthy(err)
  end)
end)
