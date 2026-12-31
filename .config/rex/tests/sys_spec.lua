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
