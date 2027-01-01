-- Copy, cut and send against a fake clipboard and fake panes. Every command
-- waits until the test ends it. Nothing here reaches a real clipboard or pane.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:match("^@(.*)/tests/[^/]+$") or "."
local ui = dofile(root .. "/lib/ui.lua")
ui.clipboard_writer = function() return { "pbcopy" } end

describe("The clipboard", function()
  local host, jobs, blocks, clipboard, pasted, page, field, value

  local function pane(id, program)
    blocks[#blocks + 1] = { block_id = id, label = id, placement = "placed", window_id = "tab",
      creator_name = "com.superlogical.terminal", program = program, pid = #blocks + 100, records = {} }
    return blocks[#blocks]
  end

  before_each(function()
    jobs, blocks, clipboard, pasted, value = {}, {}, nil, {}, "the item"
    pane("viewer", "rex")
    host = { args = {}, block_id = "viewer", session_id = "session" }
    host.exec = setmetatable({ start = function(argv, options)
      local job = { argv = argv, text = options.stdin }
      function job.running() return not job.ended end
      function job.kill() job.killed, job.ended = true, true end
      function job.wait() return job.result, job.err end
      jobs[#jobs + 1] = job
      return job
    end }, { __call = function() error("A command on the key path") end })
    host.session = { list_blocks = function() return { blocks = blocks } end, focus_block = function() return {} end }
    host.block = { call = function(_, method, args)
      for _, block in ipairs(blocks) do
        if block.block_id == args.block_id then
          if method == "modes" then return { modes = { { number = 2004, set = false } } } end
          if method == "program_status" then return { records = block.records } end
          if method == "process" then return { foreground = { name = block.program, pid = block.pid } } end
        end
      end
    end }
    host.call = function(method, args)
      assert.are.equal("block.event", method)
      pasted[#pasted + 1] = { args.block_id, args.event.payload.text }
      return {}
    end
    field = ui.field{ value = "one two" }
    page = ui.app{ body = field, focus = field, host = host, selection_value = function() return value end }
    page:frame(80, 8)
  end)

  -- End the oldest command that still runs. pbcopy changes the clipboard then.
  local function finish(result, err)
    if not result and not err then result = { ok = true, stdout = "" } end
    for _, job in ipairs(jobs) do
      if job:running() then
        job.ended, job.result, job.err = true, result, err
        if job.argv[1] == "pbcopy" and result then clipboard = job.text end
        break
      end
    end
    page:poll_work(os.clock())
  end
  local function broken() finish(nil, "Timed out") end
  local function pass() page:poll_work(os.clock()) end
  -- A key only asks for the write. The next pass of the run loop starts it.
  local function press(raw)
    local before = #jobs
    page:handle(assert(page:binding(raw)))
    assert.are.equal(before, #jobs)
    pass()
  end
  local function select_word() field.anchor, field.cursor = 4, 7 end
  local function notice() return page.notice and page.notice.text end

  it("gets a copy in the background, and shows it as work", function()
    press("\3")
    assert.are.equal(1, #jobs)
    assert.is_nil(page.notice)
    assert.is_true(page:working())
    finish()
    assert.are.equal("the item", clipboard)
    assert.are.equal("Copied the item", notice())
    assert.is_false(page:working())
  end)

  it("gets a copy whole, also when the viewer is closed at once", function()
    press("\3")
    page:handle("quit")
    assert.is_true(page:holds_close())
    pass()
    assert.is_nil(jobs[1].killed)
    assert.are.equal("Copying… Closes when done", notice())
    finish()
    assert.is_false(page:holds_close())
    assert.is_true(page.closed)
    assert.are.equal("the item", clipboard)
  end)

  it("keeps a viewer open whose last copy failed", function()
    press("\3")
    page:handle("quit")
    assert.is_true(page:holds_close())
    broken()
    assert.is_true(page:holds_close())
    assert.is_nil(page.closed)
    assert.are.equal("Timed out", notice())
  end)

  it("ends with the newest copy, whichever page asked", function()
    press("\3")
    local other = page:push(ui.app{ body = ui.field{}, host = host, selection_value = function() return "newer" end })
    page:handle("copy")
    pass()
    assert.are.equal(1, #jobs, "The second waits for the first")
    finish()
    finish()
    assert.are.equal(2, #jobs)
    assert.are.equal("newer", clipboard)
    assert.are.equal("Copied newer", other.notice.text)
  end)

  it("tells the page on screen about a failed copy", function()
    press("\3")
    local other = page:push(ui.app{ body = ui.field{}, host = host })
    broken()
    assert.are.equal("Timed out", other.notice.text)
    assert.are.equal("error", other.notice.kind)
  end)

  it("gets the whole of a text that must be fetched, or nothing", function()
    value = { text = "the start", load = function(exec)
      local result = exec({ "read" }, {})
      if not result.ok then return nil, "This message is gone" end
      return result.stdout
    end }
    press("\3")
    assert.are.equal("read", jobs[1].argv[1])
    finish({ ok = true, stdout = "the start and the end" })
    finish()
    assert.are.equal("the start and the end", clipboard)
    press("\3")
    finish({ ok = false })
    assert.are.equal("This message is gone", notice())
    press("\22")
    finish({ ok = true, stdout = "" })
    assert.are.equal("Cannot read the text to copy", notice())
    assert.are.equal(4, #jobs)
    assert.are.equal("the start and the end", clipboard)
    assert.are.same({}, pasted)
  end)

  describe("and a cut", function()
    it("take the text after it was copied, as one step to undo", function()
      select_word()
      press("\24")
      assert.are.equal("one two", field.value)
      finish()
      assert.are.equal("two", clipboard)
      assert.are.equal("one ", field.value)
      assert.are.equal("Cut", notice())
      press("\26")
      assert.are.equal("one two", field.value)
      assert.are.equal("two", field:selected_text())
    end)

    it("leave the text when the copy fails, and can be tried again", function()
      select_word()
      press("\24")
      broken()
      assert.are.equal("one two", field.value)
      assert.are.equal("two", field:selected_text())
      assert.are.equal("Timed out", notice())
      press("\24")
      finish()
      assert.are.equal("one ", field.value)
    end)

    local changes = {
      ["typing"] = function() page:handle("text", "x") end,
      ["another selection"] = function() field:handle("select_all") end,
      ["an edit that is taken back"] = function() page:handle("text", "x") press("\26") end,
      ["the same selection made again"] = function() field:handle("left") select_word() end,
      ["a new text from outside"] = function() field:set("one two") select_word() end,
    }
    for name, change in pairs(changes) do
      it("leave the field alone after " .. name, function()
        select_word()
        press("\24")
        change()
        local before = field.value
        finish()
        assert.are.equal(before, field.value)
        assert.are.equal("two", clipboard)
        assert.are.equal("Copied, but not cut: the text was edited meanwhile", notice())
      end)
    end

    it("happen once when the key is pressed twice", function()
      select_word()
      press("\24")
      press("\24")
      finish()
      pass()
      assert.are.equal(1, #jobs)
      assert.are.equal("one ", field.value)
      assert.are.equal("Cut", notice())
    end)

    it("work in both parts of a document and in a table cell", function()
      local text = ui.document{ value = "title\nbody" }
      page = ui.app{ body = text, focus = text, host = host }
      page:frame(40, 8)
      page:handle("select_all")
      press("\24")
      assert.are.equal("title\nbody", text.value)
      finish()
      assert.are.equal("body", clipboard)
      assert.are.equal("title", text.value)
      local grid = ui.list{ columns = { { title = "Port", value = function(row) return row.port end } },
        items = { { id = 1, port = "80" } } }
      page = ui.app{ body = grid, focus = grid, host = host }
      page:frame(40, 8)
      local cell = ui.field{ value = "8080" }
      grid:edit_cell(1, cell)
      page:handle("select_all")
      press("\3")
      finish()
      assert.are.equal("8080", clipboard)
      press("\24")
      finish()
      assert.are.equal("", cell.value)
    end)
  end)

  describe("and a send", function()
    it("paste when the copy has ended, into the only pane", function()
      pane("work", "zsh")
      press("\22")
      assert.are.same({}, pasted)
      finish()
      assert.are.same({ { "work", "the item" } }, pasted)
      assert.are.equal("Copied and pasted", notice())
    end)

    it("still paste when the clipboard fails", function()
      pane("work", "zsh")
      press("\22")
      broken()
      assert.are.same({ { "work", "the item" } }, pasted)
      assert.are.equal("Pasted · clipboard unavailable", notice())
    end)

    it("paste nothing once the viewer closes", function()
      pane("work", "zsh")
      press("\22")
      page:handle("quit")
      assert.is_true(page:holds_close())
      finish()
      assert.are.same({}, pasted)
      assert.are.equal("the item", clipboard)
      assert.is_false(page:holds_close())
    end)

    it("paste nothing once the page that asked is gone", function()
      pane("work", "zsh")
      page:push(ui.app{ body = ui.field{}, host = host, selection_value = function() return "inner" end })
      page:handle("paste_work")
      pass()
      page:pop()
      finish()
      assert.are.same({}, pasted)
      assert.are.equal("Copied, nothing sent", notice())
    end)

    it("paste nothing after the choice of a pane was dismissed or its page closed", function()
      pane("work", "zsh")
      pane("second", "zsh")
      press("\22")
      finish()
      assert.are.equal(1, #page.pages)
      page:handle("quit")
      assert.are.equal("Copied, nothing sent", notice())
      press("\22")
      finish()
      page:pop()
      pass()
      assert.are.same({}, pasted)
    end)

    it("ask again when the pane that was named is gone, also with one left", function()
      local work = pane("work", "zsh")
      page:copy_value("text", { send = true, target = ui.send_target(host) })
      pass()
      work.block_id, work.label = "other", "other"
      finish()
      assert.are.same({}, pasted)
      assert.are.equal(1, #page.pages)
      page:handle("open")
      pass()
      assert.are.same({ { "other", "text" } }, pasted)
    end)

    it("ask again when another program runs in the pane that was named", function()
      local work = pane("work", "claude")
      page:copy_value("text", { send = true, target = ui.send_target(host) })
      pass()
      work.program = "zsh"
      finish()
      assert.are.same({}, pasted)
      assert.are.equal(1, #page.pages)
      work.program = "bash"
      page:handle("open")
      pass()
      assert.are.same({}, pasted)
      assert.are.equal("Another program runs in that pane now. Nothing sent", notice())
    end)

    it("take the pane that was named without a question while it is the same", function()
      pane("work", "zsh")
      page:copy_value("text", { send = true, target = ui.send_target(host) })
      pass()
      finish()
      assert.are.same({ { "work", "text" } }, pasted)
    end)

    it("ask again when the agent that was named was started again", function()
      local work = pane("work", "claude")
      page:copy_value("text", { send = true, target = ui.send_target(host) })
      pass()
      work.pid = 999
      finish()
      assert.are.same({}, pasted)
      assert.are.equal(1, #page.pages)
      work.pid = 1000
      page:handle("open")
      pass()
      assert.are.same({}, pasted, "Nor after the choice")
    end)

    it("ask and paste nothing while another dialog is on screen", function()
      pane("work", "zsh")
      for _, count in ipairs({ 1, 2 }) do
        if count == 2 then pane("second", "zsh") end
        press("\22")
        page:confirm("Delete it?", function() end)
        finish()
        assert.are.equal(1, #page.pages, "Only the question")
        assert.are.equal("Copied, nothing sent", page.pages[1].notice.text)
        page.pages[1]:handle("quit")
        page:pop()
        pass()
        assert.are.same({}, pasted)
        page:notify(nil)
      end
    end)

    it("paste nothing into a pane that could not be checked", function()
      local work = pane("work", "claude")
      work.records = { { app = "claude-code" } }
      local function empty() return {} end
      for _, method in ipairs({ "process", "program_status" }) do
        for _, failure in ipairs({ function() end, function() error("Rex is busy") end, empty }) do
          local call = host.block.call
          host.block.call = function(creator, name, args)
            if name == method and args.block_id == "work" then return failure() end
            return call(creator, name, args)
          end
          if method == "process" or failure ~= empty then
            press("\22")
            finish()
            assert.are.same({}, pasted)
            assert.are.equal(0, #page.pages)
            assert.are.equal("Copied · The work pane could not be checked. Nothing sent", notice())
            -- The pane that is left is not the only one, so it is a question.
            pane("second", "zsh")
            press("\22")
            finish()
            assert.are.same({}, pasted)
            assert.are.equal(1, #page.pages)
            page:handle("quit")
            table.remove(blocks)
          end
          host.block.call = call
        end
      end
      work.pid = nil
      press("\22")
      finish()
      assert.are.same({}, pasted, "An agent without a process ID")
    end)

    it("paste nothing after the choice when the pane can't be checked any more", function()
      pane("work", "claude")
      pane("second", "zsh")
      press("\22")
      finish()
      local call = host.block.call
      host.block.call = function(creator, name, args)
        if name ~= "process" then return call(creator, name, args) end
      end
      page:handle("open")
      pass()
      assert.are.same({}, pasted)
      assert.are.equal("The work pane could not be checked. Nothing sent", notice())
    end)

    it("name a pane after the program that runs, not after an agent that has left", function()
      local work = pane("work", "node")
      work.records = { { app = "claude-code", owner = { pid = work.pid, name = "node" } } }
      local target = ui.send_target(host)
      assert.are.same({ "claude", work.pid }, { target.agent, target.pid })
      pane("second", "zsh")
      press("\22")
      finish()
      assert.is_truthy(table.concat(page:frame(80, 12), "\n"):find(ui.identity_icon("claude") .. "work", 1, true))
      page:handle("quit")
      table.remove(blocks)
      work.program, work.pid = "zsh", 555
      for _, record in ipairs({ work.records[1], { app = "claude-code" } }) do
        work.records = { record }
        target = ui.send_target(host)
        assert.are.same({ "zsh" }, { target.program, target.agent })
      end
    end)

    it("look at the panes and paste as one write, not in the key press", function()
      pane("work", "zsh")
      pane("second", "zsh")
      press("\22")
      finish()
      local list_blocks = host.session.list_blocks
      host.session.list_blocks = function() error("A look at the panes on the key path") end
      page:handle("open")
      assert.is_true(page:working())
      host.session.list_blocks = list_blocks
      pass()
      assert.are.same({ { "work", "the item" } }, pasted)
    end)

    it("paste nothing when the viewer closes right after the choice", function()
      pane("work", "zsh")
      pane("second", "zsh")
      press("\22")
      finish()
      page:handle("open")
      page:handle("quit")
      assert.is_true(page:holds_close())
      pass()
      assert.are.same({}, pasted)
      assert.is_false(page:holds_close())
    end)

    it("name the pane in Actions once the card is open, and keep to it", function()
      local work = pane("work", "claude")
      local list_blocks, looks = host.session.list_blocks, 0
      host.session.list_blocks = function() looks = looks + 1 return list_blocks() end
      local function card()
        return (table.concat(page:frame(100, 40), "\n"):gsub("\27%[[%d;]*m", ""))
      end
      page:handle("palette")
      page:handle("text", "send to")
      local text = card()
      assert.is_truthy(text:find("Send to work pane", 1, true))
      assert.is_nil(text:find("Send to " .. ui.identity_glyph("claude"), 1, true))
      assert.are.equal(0, looks, "Nobody looks at the panes before the card is drawn")
      pass()
      assert.is_true(looks > 0)
      -- The description is wrapped text, which keeps one space where a glyph has room for more.
      assert.is_truthy(card():find("Send to " .. ui.identity_glyph("claude") .. " work", 1, true))
      work.pid = 999
      page:handle("open")
      assert.are.equal(0, #page.pages)
      pass()
      finish()
      assert.are.same({}, pasted, "The agent that was named is another one now")
      assert.are.equal(1, #page.pages)
      page:handle("quit")
      page:handle("palette")
      page:handle("text", "send to")
      card()
      pass()
      card()
      page:handle("open")
      pass()
      finish()
      assert.are.same({ { "work", "the item" } }, pasted)
      -- Ctrl+V alone named nothing, so it is not held to an older card.
      work.pid = 1000
      press("\22")
      finish()
      assert.are.equal(2, #pasted)
    end)

    it("name the pane in the row of a small Actions card, and keep to it", function()
      local work = pane("work", "claude")
      work.label = "inbox-development"
      local function card(w, h) return (table.concat(page:frame(w, h), "\n"):gsub("\27%[[%d;]*m", "")) end
      page:handle("palette")
      page:handle("text", "send")
      local pending = card(24, 9)
      assert.is_truthy(pending:find("Send to", 1, true))
      assert.is_nil(pending:find("inbox", 1, true))
      pass()
      local named = card(24, 9)
      assert.is_truthy(named:find("To " .. ui.identity_icon("claude") .. "inbox-", 1, true), named)
      assert.is_truthy(named:find("⌃V", 1, true) and named:find("❯", 1, true))
      assert.is_nil(named:find("work pane", 1, true))
      assert.is_truthy(card(60, 9):find("Send to " .. ui.identity_icon("claude") .. "inbox-development", 1, true))
      -- With room for the description the row keeps the name of the command.
      local roomy = card(100, 40)
      assert.is_truthy(roomy:find("Send to work pane", 1, true))
      assert.is_truthy(roomy:find("Send to " .. ui.identity_glyph("claude") .. " inbox-development", 1, true))
      assert.are.equal(named, card(24, 9))
      -- The row is found by the same words as before.
      page:handle("text", " to work pane")
      assert.is_truthy(card(24, 9):find("inbox-", 1, true))
      work.pid = 999
      page:handle("open")
      pass()
      finish()
      assert.are.same({}, pasted, "The agent that was named is another one now")
    end)

    it("name no pane in a small Actions card when nothing can be sent", function()
      pane("work", "zsh")
      value = nil
      page:handle("palette")
      page:handle("text", "send")
      page:frame(46, 9)
      pass()
      local text = table.concat(page:frame(46, 9), "\n"):gsub("\27%[[%d;]*m", "")
      assert.is_truthy(text:find("Send to work", 1, true) and text:find("Nothing selected", 1, true), text)
    end)

    it("name a shell in a small Actions card, without its icon where that takes the name's place", function()
      pane("development", "zsh")
      local target = ui.send_target(host)
      local icon = ui.icon("shell")
      assert.are.equal("Send to " .. icon .. "development", ui.send_label(page, target))
      for width, label in pairs({ [40] = "Send to " .. icon .. "development", [16] = "To " .. icon .. "development",
        [12] = "To " .. icon .. "develo…", [9] = "To devel…", [3] = "To …" }) do
        assert.are.equal(label, ui.send_label(page, target, width))
        assert.is_true(ui.width(label) <= math.max(width, 4))
      end
    end)

    it("refuse control characters and several lines without bracketed paste", function()
      pane("work", "zsh")
      for _, text in ipairs({ "a\27[2J", "a\nb" }) do
        value = text
        press("\22")
        finish()
        assert.are.equal(text, clipboard)
      end
      assert.are.same({}, pasted)
    end)
  end)
end)
