-- dot.backend over SSH from a viewer: every step must leave the input loop free.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")

describe("Remote backend in a page", function()
  local backend, host, page, jobs, blob_path, old_rex, old_mux
  local where = { kind = "ssh", id = "ssh:box", ssh = { dest = "box", argv = {} } }

  -- What a command is for. The words after "--" are one quoted shell line.
  local function step(argv)
    local line = table.concat(argv, " ")
    if line:find("build.py", 1, true) then return "build" end
    if line:find("-O check", 1, true) then return "master" end
    -- boot.py travels with every request and names both words, so look at the end.
    if line:find("'%-%-install'$") then return "install" end
    if line:find("'%-%-check'$") then return "check" end
    return "request"
  end
  local function steps()
    local out = {}
    for i, job in ipairs(jobs) do out[i] = job.step end
    return table.concat(out, " ")
  end
  -- Answers the job that runs now, which must be the expected step.
  local function answer(expected, result)
    local job = jobs[#jobs]
    assert.equal(expected, job.step)
    assert.is_nil(job.result, expected .. " was already answered")
    job.result = result
    page:poll_read()
  end
  local ok = { ok = true, code = 0, stdout = "", stderr = "" }
  local missing = { ok = false, code = 75, stdout = "", stderr = "motd\nrex-backend-missing\n" }
  local function built()
    return { ok = true, code = 0, stdout = ("a"):rep(64) .. " " .. blob_path .. "\n", stderr = "" }
  end

  before_each(function()
    package.loaded["dot.backend"] = nil
    backend = require("dot.backend")
    backend.locate = function() return root .. "/backend" end
    blob_path = os.tmpname()
    local file = assert(io.open(blob_path, "w"))
    file:write("blob") file:close()
    jobs, old_rex, old_mux = {}, rawget(_G, "rex"), ui.host.mux_dir
    local function blocked(argv) error("This would block the viewer: " .. step(argv), 0) end
    local start = function(argv, options)
      local job = { argv = argv, options = options or {}, step = step(argv) }
      function job:running() return self.result == nil and not self.killed end
      function job:wait() return self.result end
      function job:kill() self.killed = true end
      jobs[#jobs + 1] = job
      return job
    end
    host = { exec = setmetatable({ start = start }, { __call = function(_, argv) return blocked(argv) end }) }
    _G.rex = host
    ui.host.reset()
    -- The private socket folder is made once per process, on this machine.
    ui.host.mux_dir = function() return "/tmp/mux" end
    page = ui.app{ host = host, body = ui.label{ text = "x" } }
  end)
  after_each(function()
    ui.host.mux_dir = old_mux
    _G.rex = old_rex
    os.remove(blob_path)
    package.loaded["dot.backend"] = nil
  end)

  local result, problem, answers
  local function read(args, opts)
    result, problem, answers = nil, nil, 0
    page:read_async(backend.request({ host = ui.host, where = where }, "notes", args or { "list" }, opts), nil,
      function(value, err) result, problem, answers = value, err, answers + 1 return true end, true)
  end

  it("builds, looks for a master and asks, one job at a time", function()
    read({ "list" }, { timeout = 9, stdin = "in" })
    assert.equal("build", steps())
    assert.is_true(page.loading)
    answer("build", built())
    answer("master", { ok = false, code = 255, stdout = "", stderr = "" })
    assert.equal(0, answers)
    assert.same({ timeout = 9, stdin = "in" }, jobs[3].options)
    assert.is_truthy(table.concat(jobs[3].argv, " "):find("ControlPath=/tmp/mux", 1, true))
    answer("request", { ok = true, code = 0, stdout = "notes", stderr = "" })
    assert.equal("notes", result.stdout)
    assert.is_nil(page.pending_read)
    assert.is_nil(page.loading)
    read()
    assert.equal("build master request request", steps())
  end)

  it("uploads a missing backend once and asks again", function()
    read({ "add" }, { stdin = "a note" })
    answer("build", built()) answer("master", ok)
    answer("request", missing)
    assert.equal("blob", jobs[4].options.stdin)
    answer("install", ok)
    assert.equal("a note", jobs[5].options.stdin)
    answer("request", missing)
    assert.equal("build master request install request", steps())
    assert.equal(1, answers)
    assert.is_nil(result)
    assert.equal("The Rex backend could not be installed on that host", problem)
  end)

  it("knows the answer that boot.py really gives", function()
    local empty = os.tmpname()
    os.remove(empty)
    local function run(redirect)
      local pipe = assert(io.popen(("XDG_CACHE_HOME=%s python3 %s/backend/boot.py %s notes add %s; echo $?")
        :format(empty, root, ("a"):rep(64), redirect)))
      local text = pipe:read("*a")
      pipe:close()
      return text:match("^(.-)(%d+)\n$")
    end
    local stderr, code = run("2>&1 >/dev/null")
    read({ "add" })
    answer("build", built()) answer("master", ok)
    answer("request", { ok = false, code = tonumber(code), stdout = run("2>/dev/null"), stderr = stderr })
    assert.equal("install", jobs[4].step)
  end)

  it("never repeats a request that may have run", function()
    local failures = {
      { ok = false, code = 75, stdout = "", stderr = "the plugin's own exit" },
      { ok = false, code = 75, stdout = "", stderr = "peer said: rex-backend-missing\n" },
      { ok = false, code = 75, stdout = "", stderr = "rex-backend-missing\nCannot save\n" },
      { ok = false, code = 75, stdout = "saved", stderr = "rex-backend-missing\n" },
      { ok = false, code = 1, stdout = "", stderr = "rex-backend-missing\n" },
      { ok = false, code = 255, stdout = "", stderr = "Connection closed by box" },
      { ok = false, timed_out = true, stdout = "", stderr = "" },
    }
    for i, failure in ipairs(failures) do
      read({ "add" })
      if i == 1 then answer("build", built()) answer("master", ok) end
      answer("request", failure)
      assert.equal(1, answers)
      assert.equal(failure, result)
    end
    assert.equal("build master" .. (" request"):rep(#failures), steps())
  end)

  it("reports a failed build and tries it again", function()
    read()
    answer("build", { ok = false, code = 1, stdout = "", stderr = "no python3" })
    assert.is_nil(result)
    assert.equal("Cannot build the Rex backend: no python3", problem)
    read()
    answer("build", built()) answer("master", ok)
    answer("request", ok)
    assert.equal(ok, result)
  end)

  it("reports a failed upload without asking again", function()
    read()
    answer("build", built()) answer("master", ok) answer("request", missing)
    answer("install", { ok = false, code = 1, stdout = "", stderr = "No space left" })
    assert.equal("No space left", problem)
    assert.equal("build master request install", steps())
  end)

  it("drops the rest when the page closes or reads something else", function()
    read()
    answer("build", built())
    page:cancel_read()
    assert.is_true(jobs[2].killed)
    page:poll_read()
    assert.equal("build master", steps())
    assert.equal(0, answers)
  end)

  it("prepares a command through the given exec too", function()
    local argv
    page:read_async(function(exec)
      argv = assert(backend.command(backend.through({ host = ui.host, where = where }, exec), "notes", { "list" }))
      return exec(argv, {})
    end, nil, function(value) result = value return true end, true)
    answer("build", built()) answer("master", ok) answer("check", missing) answer("install", ok)
    answer("request", ok)
    assert.equal(ok, result)
  end)

  it("starts from the main loop when an effect asks for the read", function()
    page:effect("refresh", function() read() end)
    assert.equal("", steps())
    page:poll_read()
    assert.equal("build", steps())
  end)

  it("shows an error in a step as a failed read", function()
    page:read_async(function() error("broken", 0) end, nil, function(value, err) result, problem = value, err end, true)
    assert.is_nil(result)
    assert.equal("broken", problem)
  end)

  it("keeps a local request at one command", function()
    page:read_async(backend.request({}, "notes", { "list" }), nil, function(value) result = value end, true)
    answer("request", ok)
    assert.equal(ok, result)
    assert.equal("python3", jobs[1].argv[1])
  end)
end)
