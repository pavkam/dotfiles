-- What this machine tells without running a command.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")
local sys = require("dot.sys")
local new = require("dot.sys.rex").new

describe("The system name", function()
  local open, files, asked
  before_each(function()
    files, asked = {}, 0
    open = stub(io, "open", function(path)
      local text = files[path]
      if not text then return nil end
      return { read = function(_, how) return how == 0 and "" or text end, close = function() end }
    end)
  end)
  after_each(function() open:revert() end)

  local function here(answer)
    return new(sys, { exec = function(argv)
      asked = asked + 1
      assert.same({ "uname", "-s" }, argv)
      return answer
    end })
  end

  it("comes from a file on macOS and Linux", function()
    files["/System/Library/CoreServices/SystemVersion.plist"] = "<plist>"
    assert.equal("Darwin", here():known_sysname())
    files = { ["/proc/sys/kernel/ostype"] = "Linux\n" }
    assert.equal("Linux", here():known_sysname())
    assert.equal("Linux", here():sysname())
    assert.equal(0, asked)
  end)

  it("stays unknown elsewhere until someone asks with a command", function()
    local machine = here({ ok = true, stdout = "FreeBSD\n" })
    assert.is_nil(machine:known_sysname())
    assert.equal(0, asked)
    assert.equal("FreeBSD", machine:sysname())
    assert.equal("FreeBSD", machine:known_sysname())
    assert.equal(1, asked)
  end)
end)

describe("A backend for another Rex", function()
  local old_rex, open, module
  local function host(name)
    local calls = {}
    return { calls = calls, exec = function(argv)
      calls[#calls + 1] = argv[1]
      return { ok = true, stdout = name .. "\n" }
    end }
  end
  before_each(function()
    old_rex, _G.rex = rawget(_G, "rex"), host("default")
    -- In Rex a weak table keeps everything.
    local weak = setmetatable
    _G.setmetatable = function(value) return value end
    local ok, loaded = pcall(dofile, tasks.root .. "/lib/dot/sys.lua")
    _G.setmetatable = weak
    assert(ok, loaded)
    module = loaded
    -- No file tells anything, so each one has to ask its own Rex.
    open = stub(io, "open", function() return nil end)
  end)
  after_each(function()
    open:revert()
    _G.rex = old_rex
  end)

  it("asks only its own, and shares nothing it found", function()
    local one, two = host("one"), host("two")
    local first, second = module.bind(one), module.bind(two)
    assert.equal("one", first:sysname())
    assert.is_nil(first:known_hostname())
    assert.same({ "uname" }, one.calls, "Only a file may answer that")
    assert.equal("one", first:hostname())
    assert.equal("one", first:known_hostname())
    assert.equal("two", second:sysname())
    assert.equal("two", second:hostname())
    assert.equal("one", first:sysname())
    assert.equal("default", module.at():sysname())
    assert.same({ "uname", "hostname" }, one.calls)
    assert.same({ "uname", "hostname" }, two.calls)
    assert.same({ "uname" }, _G.rex.calls)
  end)

  it("is the shared one for the default Rex", function()
    assert.equal(module.at(), module.bind(_G.rex))
    assert.equal(module.at(), module.bind())
    assert.not_equal(module.at(), module.bind(host("other")))
    module.bind(_G.rex):sysname()
    module.at():sysname()
    assert.same({ "uname" }, _G.rex.calls)
  end)

  it("leaves with its host, and does not change it", function()
    local gone = setmetatable({}, { __mode = "k" })
    for i = 1, 20 do
      local other = host("host " .. i)
      local before = {}
      for name, value in pairs(other) do before[name] = value end
      module.bind(other):sysname()
      assert.same(before, other)
      assert.is_nil(getmetatable(other))
      gone[other] = true
    end
    collectgarbage()
    collectgarbage()
    assert.is_nil(next(gone))
  end)
end)

describe("A message after the viewer has closed", function()
  local function report(lines)
    local out = {}
    sys.report(lines, { write = function(_, ...) for _, text in ipairs({ ... }) do out[#out + 1] = text end end })
    return table.concat(out)
  end

  it("cannot control the terminal, and still names the path", function()
    assert.equal("Not deleted\nCheck /x/\\x1b]0;title\\x07\\x0afile\n",
      report({ "Not deleted", "Check /x/\27]0;title\7\nfile" }))
    -- The one-byte form of an escape sequence, alone and as UTF-8, and DEL.
    assert.equal("\\x9b2J \\xc2\\x9b2J \\x7f\n", report({ "\1552J \194\1552J \127" }))
  end)

  it("keeps other languages and marks broken bytes", function()
    assert.equal("/x/été 日本 🌳\n", report({ "/x/été 日本 🌳" }))
    assert.equal("a\\xffb \\xe6\\x97\n", report({ "a\255b \230\151" }))
  end)
end)
