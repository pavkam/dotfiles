-- The comment editor: one comment per intended post, whatever happens to replies.
-- The real viewer runs against a fake Rex host whose board knows request IDs.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")
local ui = dofile(tasks.root .. "/lib/ui.lua")

describe("The comment editor", function()
  local page, host, board, sent, hold

  -- What the board does with a write. mode: nil, "lost before", "lost after",
  -- "older" (no request IDs) or the text of a refusal.
  local function answer(request)
    if request.op == "list" and board.unread then return { ok = false, stderr = "Board is away" } end
    if request.op == "list" then return { ok = true, stdout = { items = board.comments } } end
    local lost = { ok = false, stderr = "" }
    if board.older and request.request_id then
      return { ok = false, stderr = "Unknown field for create: request_id"
        .. (request.request_since and ", request_since" or "") }
    end
    if board.mode == "lost before" then return lost end
    local known
    for _, comment in ipairs(board.comments) do known = known or comment.request_id == request.request_id end
    if not known and request.request_since and request.request_since < (board.dropped or 0) then
      return { ok = false, stderr = "Too many comments since the first try. Check them before you post again." }
    end
    if board.mode and board.mode ~= "lost after" then return { ok = false, stderr = board.mode } end
    local row
    for _, comment in ipairs(board.comments) do
      if request.request_id and comment.request_id == request.request_id then row = comment end
    end
    local reply
    if row and row.deleted then
      reply = { id = row.id, kind = "comment", parent = 8, deleted = 1, repeated = true,
        same_text = row.description == request.description }
    elseif row then
      reply = { id = row.id, kind = "comment", parent = 8, description = row.description, repeated = true,
        same_text = row.description == request.description }
    else
      row = { id = 40 + #board.comments, description = request.description, request_id = request.request_id }
      board.comments[#board.comments + 1] = row
      reply = { id = row.id, kind = "comment", parent = board.parent or 8, description = row.description }
    end
    return board.mode == "lost after" and lost or { ok = true, stdout = reply }
  end

  local function frame(w, h)
    for _ = 1, 3 do page:poll_work() end
    local lines = page:frame(w or 80, h or 14)
    for i, line in ipairs(lines) do lines[i] = line:gsub("\27%[[%d;]*m", "") end
    return table.concat(lines, "\n")
  end
  local function write(text)
    page:handle("text", text)
    return frame()
  end
  local function post(mode)
    board.mode = mode
    page:handle(page:binding("F2"))
    return frame()
  end
  local function texts()
    local found = {}
    for _, row in ipairs(board.comments) do found[#found + 1] = row.description end
    return found
  end
  local function open()
    page = tasks.launch(ui, host, { store = "store", source_block = "fixture", board = "local",
      comment_target = { id = 8, kind = "task", title = "Release", icon = "○", color = "text",
        revision = 20 } })
    return frame()
  end

  before_each(function()
    board, sent, hold = { comments = {} }, {}, false
    host = { session_id = "test", block_id = "block:editor-1",
      json = { encode = function(value) return value end, decode = function(value) return value end },
      session = { list_blocks = function() return { blocks = {} } end },
      block = { call = function() return {} end }, call = function() return {} end,
      exec = { start = function(_, options)
        local request, result = options.stdin, nil
        sent[#sent + 1] = request
        return { running = function() return hold end, kill = function() error("A post must not be cancelled") end,
          wait = function()
            result = result or answer(request)
            return result
          end }
      end } }
  end)

  it("posts once and closes, and says so while it runs", function()
    open()
    write("Ship it")
    hold = true
    assert.matches("Posting…", post())
    page:handle(page:binding("F2"))
    frame()
    assert.are.equal(1, #sent)
    hold = false
    frame()
    assert.is_true(page.closed)
    assert.are.same({ "Ship it" }, texts())
    assert.matches("^%x+$", sent[1].request_id)
    assert.are.equal(32, #sent[1].request_id)
  end)

  it("never posts twice when the reply was lost, whether the comment had arrived or not", function()
    for _, mode in ipairs({ "lost before", "lost after" }) do
      board.comments, page = {}, nil
      open()
      write("Ship it")
      local screen = post(mode)
      assert.matches("Post not confirmed", screen)
      assert.matches("Ship it", screen)
      assert.matches("Post not confirmed", post(mode))
      assert.is_nil(page.closed)
      post()
      assert.is_true(page.closed)
      assert.are.same({ "Ship it" }, texts())
    end
  end)

  it("says when an earlier version had arrived, and posts the new text only on request", function()
    open()
    write("Ship it")
    post("lost after")
    write(" now")
    local screen = post()
    assert.matches("Posted before as #40", screen)
    assert.matches("Ship it now", screen)
    assert.are.same({ "Ship it" }, texts())
    post()
    assert.is_true(page.closed)
    assert.are.same({ "Ship it", "Ship it now" }, texts())
  end)

  it("does not say that nothing was posted when only the second try was refused", function()
    open()
    write("Ship it")
    post("lost after")
    local screen = post("No matching item #8")
    assert.not_matches("Not posted", screen)
    assert.matches("Post not confirmed · No matching item", screen)
    assert.matches("Ship it", screen)
    assert.are.equal(1, #board.comments)
  end)

  it("does not bring back a comment that was deleted meanwhile", function()
    open()
    write("Ship it")
    post("lost after")
    board.comments[1].deleted = true
    local screen = post()
    assert.matches("then deleted", screen)
    assert.matches("Ship it", screen)
    assert.are.equal(1, #board.comments)
    post()
    assert.are.equal(2, #board.comments)
  end)

  it("keeps the draft after a refusal, and posts equal text again from a new editor", function()
    open()
    write("Done")
    assert.matches("Not posted · No matching item", post("No matching item #8"))
    assert.matches("Done", frame())
    post()
    open()
    write("Done")
    post()
    assert.are.same({ "Done", "Done" }, texts())
  end)

  it("keeps the draft when the reply is about something else", function()
    open()
    write("Ship it")
    board.parent = 9
    assert.matches("Post not confirmed", post())
    assert.is_nil(page.closed)
    post()
    assert.are.equal(1, #board.comments)
  end)

  it("posts to an older board without an ID, and asks before it tries again", function()
    board.older = true
    open()
    write("Ship it")
    -- The refusal is no write, and the next try goes without the ID. Its reply is lost.
    assert.matches("Post not confirmed", post("lost after"))
    assert.are.equal(2, #sent)
    assert.is_nil(sent[2].request_id)
    local screen = post("lost after")
    assert.matches("Post again", screen)
    assert.matches("#40 has the same text", screen)
    assert.are.equal("list", sent[3].op)
    page:handle("cancel")
    assert.matches("Ship it", frame())
    assert.are.equal(1, #board.comments)
    -- The person may still want it twice.
    post()
    page:handle("accelerator", "p")
    frame()
    assert.is_true(page.closed)
    assert.are.equal(2, #board.comments)
  end)

  it("says when the first try is not on an older board, and does not post when that can't be read", function()
    board.older = true
    open()
    write("Ship it")
    post("lost before")
    board.unread = true
    assert.matches("Can't check the comments · Board is away", post())
    assert.are.equal(0, #page.pages)
    assert.are.equal(0, #board.comments)
    board.unread = nil
    assert.matches("not there so far", post())
    page:handle("accelerator", "p")
    frame()
    assert.are.same({ "Ship it" }, texts())
  end)

  it("asks when the board has forgotten so many requests that it can't know a repeat", function()
    open()
    write("Ship it")
    post("lost after")
    assert.is_nil(sent[1].request_since)
    -- Many newer posts later the board has dropped the request, but not the comment.
    board.comments[1].request_id, board.dropped = "dropped", 50
    assert.matches("#40 has the same text", post())
    assert.are.equal(20, sent[2].request_since)
    assert.are.equal(1, #board.comments)
    page:handle("cancel")
    assert.matches("Post again", post())
    assert.are.equal(1, #board.comments)
    page:handle("accelerator", "p")
    frame()
    assert.is_true(page.closed)
    assert.are.equal(2, #board.comments)
    assert.are_not.equal(sent[1].request_id, sent[#sent].request_id)
    assert.is_nil(sent[#sent].request_since)
  end)

  it("finds an earlier version when the draft was edited, and posts the new text only on request", function()
    for _, older in ipairs({ true, false }) do
      board.comments, board.older, board.dropped = {}, older, nil
      open()
      write("Ship it")
      post("lost after")
      if not older then board.comments[1].request_id, board.dropped = "dropped", 50 end
      write(" now")
      assert.matches("#40 is an earlier version", post())
      page:handle("cancel")
      assert.matches("Ship it now", frame())
      -- Going back to the first text finds that one.
      for _ = 1, 4 do page:handle("backspace") end
      assert.matches("#40 has the same text", post())
      page:handle("cancel")
      write("!")
      post()
      page:handle("accelerator", "p")
      frame()
      assert.is_true(page.closed)
      assert.are.same({ "Ship it", "Ship it!" }, texts())
    end
  end)

  it("keeps its answers whole in a narrow pane", function()
    open()
    write("Ship it")
    board.mode = "lost after"
    frame(24, 9)
    page:handle(page:binding("F2"))
    assert.matches("Not confirmed · F2", frame(24, 9))
    write(" now")
    board.mode = nil
    frame(24, 9)
    page:handle(page:binding("F2"))
    assert.matches("Old text is #40", frame(24, 9)) -- so this one isn't posted yet
  end)

  it("does not take a board for an older one after a try without an answer", function()
    open()
    write("Ship it")
    post("lost after")
    -- Another computer answers now, with an older version.
    board.older = true
    assert.matches("Post not confirmed", post())
    assert.are.equal(2, #sent)
    assert.matches("Post again", post())
    assert.are.same({ "Ship it" }, texts())
    for _, request in ipairs(sent) do assert.is_true(request.op == "list" or request.request_id ~= nil) end
  end)
end)
