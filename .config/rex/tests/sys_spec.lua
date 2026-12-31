-- What this machine tells without running a command.
-- Run with: busted (from .config/rex)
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
