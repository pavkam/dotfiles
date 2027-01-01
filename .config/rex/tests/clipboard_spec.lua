-- The clipboard's pictures and the base64 that carries them, against a fake system.
-- Run with: busted (from .config/rex)
local clipboard = require("dot.tools.clipboard")

describe("Clipboard pictures", function()
  local png = "\137PNG\r\n\26\n\0\0\0\rIHDR\0\0\0\2\0\0\0\3"

  -- A machine with these programs and variables, and the answers its commands give.
  local function machine(options)
    local fake = { runs = {} }
    local programs, env, answers = options.programs or {}, options.env or {}, options.answers or {}
    function fake:which(name) return programs[name] end
    function fake:getenv(name) return env[name] end
    function fake:run(argv, run_options)
      self.runs[#self.runs + 1] = { argv = argv, timeout = run_options and run_options.timeout }
      for _, answer in ipairs(answers) do
        if answer.match(argv) then return answer.result end
      end
      return { ok = false, code = 1, stdout = "", stderr = "unexpected " .. argv[1] }
    end
    return fake
  end
  local function command(name, nth)
    return function(argv) return argv[1] == name and (nth == nil or argv[nth] ~= nil) end
  end
  local function pipeline(tool)
    return function(argv) return argv[1] == "sh" and argv[3]:find("^" .. tool) ~= nil end
  end

  describe("base64", function()
    it("round-trips every length and every byte", function()
      for length = 0, 9 do
        local bytes = ("abcdefghi"):sub(1, length)
        assert.equal(bytes, clipboard.base64_decode(clipboard.base64_encode(bytes)))
      end
      local all = {}
      for byte = 0, 255 do all[#all + 1] = string.char(byte) end
      local bytes = table.concat(all)
      assert.equal(bytes, clipboard.base64_decode(clipboard.base64_encode(bytes)))
    end)

    it("agrees with the standard encoding", function()
      assert.equal("", clipboard.base64_encode(""))
      assert.equal("Zg==", clipboard.base64_encode("f"))
      assert.equal("Zm8=", clipboard.base64_encode("fo"))
      assert.equal("Zm9v", clipboard.base64_encode("foo"))
      assert.equal("Zm9vYg==", clipboard.base64_encode("foob"))
      assert.equal("Zm9vYmE=", clipboard.base64_encode("fooba"))
      assert.equal("Zm9vYmFy", clipboard.base64_encode("foobar"))
    end)

    it("ignores line breaks and refuses what is no base64", function()
      assert.equal("foobar", clipboard.base64_decode("Zm9v\nYmFy\n"))
      assert.equal("foobar", clipboard.base64_decode("Zm9v YmFy"))
      assert.is_nil(clipboard.base64_decode("Zm9v*YmFy"))
      assert.is_nil(clipboard.base64_decode("Zm=9v"))
      assert.is_nil(clipboard.base64_decode("Zm9vY"))
    end)

    it("counts the bytes of base64 text", function()
      for length = 0, 9 do
        local bytes = ("abcdefghi"):sub(1, length)
        assert.equal(length, clipboard.base64_size(clipboard.base64_encode(bytes)))
      end
      assert.equal(6, clipboard.base64_size("Zm9v\nYmFy\n"))
    end)
  end)

  describe("on a Mac", function()
    it("reads the pasteboard through JXA and hands over PNG", function()
      local fake = machine{ programs = { ["/usr/bin/osascript"] = "/usr/bin/osascript" }, answers = {
        { match = command("/usr/bin/osascript"),
          result = { ok = true, stdout = clipboard.base64_encode(png) .. "\n" } } } }
      local data, kind, size = clipboard.read_image_base64(fake)
      assert.equal(clipboard.base64_encode(png), data)
      assert.equal("image/png", kind)
      assert.equal(#png, size)
      assert.same({ "/usr/bin/osascript", "-l", "JavaScript", "-e", clipboard.image_script }, fake.runs[1].argv)
      assert.is_true(fake.runs[1].timeout <= 20)
      local bytes, type = clipboard.read_image(fake)
      assert.equal(png, bytes)
      assert.equal("image/png", type)
    end)

    it("converts a TIFF to PNG in the script, and knows no picture from empty output", function()
      assert.matches("NSPasteboardTypeTIFF", clipboard.image_script, 1, true)
      assert.matches("NSBitmapImageFileTypePNG", clipboard.image_script, 1, true)
      local fake = machine{ programs = { ["/usr/bin/osascript"] = "/usr/bin/osascript" }, answers = {
        { match = command("/usr/bin/osascript"), result = { ok = true, stdout = "\n" } } } }
      assert.same({ nil, "No image on the clipboard" }, { clipboard.read_image(fake) })
    end)

    it("reports what osascript said when it fails", function()
      local fake = machine{ programs = { ["/usr/bin/osascript"] = "/usr/bin/osascript" }, answers = {
        { match = command("/usr/bin/osascript"), result = { ok = false, stdout = "", stderr = "not allowed" } } } }
      assert.same({ nil, "not allowed" }, { clipboard.read_image(fake) })
    end)
  end)

  describe("on Wayland", function()
    local function wayland(listing, data)
      return machine{ programs = { ["wl-paste"] = "/usr/bin/wl-paste", sh = "/bin/sh" },
        env = { WAYLAND_DISPLAY = "wayland-1", DISPLAY = ":0" }, answers = {
          { match = command("wl-paste"), result = listing },
          { match = pipeline("wl%-paste"), result = data } } }
    end

    it("lists the types, reads PNG through base64 and keeps the bytes whole", function()
      local fake = wayland({ ok = true, stdout = "text/plain\nimage/jpeg\nimage/png\n" },
        { ok = true, stdout = clipboard.base64_encode(png) })
      local bytes, kind = clipboard.read_image(fake)
      assert.equal(png, bytes)
      assert.equal("image/png", kind)
      assert.same({ "wl-paste", "--list-types" }, fake.runs[1].argv)
      assert.same({ "sh", "-c", 'wl-paste --type "$1" | base64 | tr -d "\\n"', "sh", "image/png" }, fake.runs[2].argv)
    end)

    it("takes the first other picture when there is no PNG, and never an SVG", function()
      local fake = wayland({ ok = true, stdout = "image/svg+xml\nimage/webp\nimage/jpeg\n" },
        { ok = true, stdout = clipboard.base64_encode("RIFF") })
      local _, kind = clipboard.read_image(fake)
      assert.equal("image/webp", kind)
      fake = wayland({ ok = true, stdout = "image/svg+xml\n" }, { ok = true, stdout = "" })
      assert.same({ nil, "No image on the clipboard" }, { clipboard.read_image(fake) })
      assert.equal(1, #fake.runs)
    end)

    it("says there is no picture for text only and for an empty clipboard", function()
      assert.same({ nil, "No image on the clipboard" },
        { clipboard.read_image(wayland({ ok = true, stdout = "text/plain\n" }, { ok = true, stdout = "" })) })
      assert.same({ nil, "No image on the clipboard" },
        { clipboard.read_image(wayland({ ok = false, stdout = "", stderr = "Nothing is copied" }, nil)) })
    end)

    it("says so when the picture cannot be read", function()
      local fake = wayland({ ok = true, stdout = "image/png\n" }, { ok = true, stdout = "" })
      assert.same({ nil, "Cannot read the image from the clipboard" }, { clipboard.read_image(fake) })
    end)
  end)

  describe("on X11", function()
    local function x11(targets, data)
      return machine{ programs = { xclip = "/usr/bin/xclip" }, env = { DISPLAY = ":0" }, answers = {
        { match = command("xclip"), result = targets },
        { match = pipeline("xclip"), result = data } } }
    end

    it("checks the targets first, then reads the picture through base64", function()
      local fake = x11({ ok = true, stdout = "TARGETS\nimage/png\nUTF8_STRING\n" },
        { ok = true, stdout = clipboard.base64_encode(png) })
      local bytes, kind = clipboard.read_image(fake)
      assert.equal(png, bytes)
      assert.equal("image/png", kind)
      assert.same({ "xclip", "-selection", "clipboard", "-t", "TARGETS", "-o" }, fake.runs[1].argv)
      assert.same({ "sh", "-c", 'xclip -selection clipboard -t "$1" -o | base64 | tr -d "\\n"', "sh", "image/png" },
        fake.runs[2].argv)
      for _, run in ipairs(fake.runs) do assert.is_true(run.timeout <= 20) end
    end)

    it("says there is no picture for text only, and when the clipboard is empty", function()
      assert.same({ nil, "No image on the clipboard" },
        { clipboard.read_image(x11({ ok = true, stdout = "TARGETS\nUTF8_STRING\n" }, nil)) })
      assert.same({ nil, "No image on the clipboard" },
        { clipboard.read_image(x11({ ok = false, stdout = "", stderr = "Error: target TARGETS not available" }, nil)) })
    end)
  end)

  it("has no clipboard on a host without a desktop or without the tools", function()
    assert.same({ nil, "No clipboard on this host" }, { clipboard.read_image(machine{}) })
    assert.same({ nil, "No clipboard on this host" },
      { clipboard.read_image(machine{ env = { DISPLAY = ":0" } }) })
    assert.same({ nil, "No clipboard on this host" },
      { clipboard.read_image(machine{ programs = { ["wl-paste"] = "/usr/bin/wl-paste" } }) })
  end)

  it("picks PNG first, else the first picture, and no SVG", function()
    assert.equal("image/png", clipboard.pick_image_type("image/jpeg\nimage/png\n"))
    assert.equal("image/jpeg", clipboard.pick_image_type("text/plain\nimage/jpeg\nimage/gif\n"))
    assert.is_nil(clipboard.pick_image_type("image/svg+xml\ntext/html\n"))
    assert.is_nil(clipboard.pick_image_type(nil))
  end)
end)
