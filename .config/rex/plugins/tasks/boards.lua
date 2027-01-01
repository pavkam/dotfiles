-- The boards this machine knows, in a card over the open one. Rows come from
-- the store ("tasks --boards"): active boards first, then the start menu's
-- other repositories.
--   opts: command (argv, options of the read), current() -> the open board's
--   root and computer, choose(root, computer), folder() to pick another folder, title.
return function(ui, owner, opts)
  local dialog
  -- Tasks draws its own geometric vocabulary, so it always takes the unicode icon set.
  local function glyph(kind) return ui.glyphs[kind]:text("unicode") end
  local G = ui.glyphs
  -- The same repository can have a board on several computers.
  local function key(board) return (board.board or "") .. ":" .. board.repository end
  local function open(board)
    local root, computer = opts.current()
    return board.repository == root and board.board == computer
  end
  local function count(board)
    -- A master host holds this board, so only it knows the number.
    if board.host then return "On " .. board.host end
    if board.board then return board.projects .. " on " .. board.board end
    if board.projects == 0 then return "None" end
    return board.projects .. (board.projects == 1 and " project" or " projects")
  end
  local function joined(notes)
    local text = notes[1] or ""
    for i = 2, #notes do text = text + G.sep + notes[i] end
    return text
  end
  local list = ui.table{
    wheel_select = true, center_empty = true, loading = true, empty = { title = "No boards found",
      actions = { { G.key_ctrl + "O", "Choose a folder" } } },
    id_of = key,
    search_text = function(board) return board.name .. " " .. board.path .. " " .. (board.board or "") end,
    columns = {
      { title = "Board", value = function(board) return board.name end, min = 10, weight = 2,
        format = function(name, board)
          return { { open(board) and glyph("running") .. " " or "  ", "success" }, { name, board.active and "text" or "muted" } }
        end },
      { title = "Projects", value = count, min = 9, fit = 12,
        style = function(board) return board.active and "accent" or "faint" end },
      { title = "Changed", value = function(board) return board.changed or 0 end, min = 8, fit = 12, min_columns = 52,
        format = function(at, _, width)
          return at > 0 and ui.timestamp(os.date("!%Y-%m-%dT%H:%M:%SZ", at), { width = width }) or ""
        end, style = "muted" },
      { title = "Folder", key = "path", min = 16, weight = 3, tail = true, min_columns = 64, style = "muted" },
    },
    on_open = function(_, board)
      owner:pop()
      if not open(board) then opts.choose(board.repository, board.board) end
    end,
  }
  local about = ui.rows(function(w)
    local board = list:current()
    if not board then return { "" } end
    local notes = { board.path }
    if board.board then notes[2] = "on " .. board.board end
    if board.agent then notes[#notes + 1] = "this pane's agent works here"
    elseif board.picked then notes[#notes + 1] = "picked for this pane"
    elseif board.here then notes[#notes + 1] = "this pane's folder" end
    if open(board) then notes[#notes + 1] = "open now" end
    -- A narrow card shows the path here only, so the notes give way first.
    while #notes > 1 and ui.width(joined(notes)) > w do table.remove(notes) end
    return { { { ui.fit_tail(joined(notes), w), "muted" } } }
  end, { height = 1 })
  local rows = 6
  dialog = ui.app{
    host = owner.host, card_title = opts.title or "Open a board", close_hint = false, footer_lines = 2,
    counter = function() return #list.rows > 0 and list:counter() or "" end,
    body = ui.column{ list, about }, focus = list, search = list,
    keys = { ["\15"] = "folder", ["[111;5u"] = "folder" },
    hints = function()
      local hints = {}
      if list:current() then hints[1] = { tostring(G.key_enter), "Open", "success", action = "open", priority = 0 } end
      hints[#hints + 1] = { "Ctrl+O", "Choose folder", short = "Folder", action = "folder", priority = 1 }
      hints[#hints + 1] = list.query ~= "" and ui.clear_filter_hint or { "Esc", "Close", "key", action = "quit", priority = 0 }
      return hints
    end,
    on_layout = function(_, _, h) about.hidden = h < 6 end,
    on_key = function(_, key)
      if key ~= "folder" then return false end
      owner:pop()
      opts.folder()
      return true
    end,
  }
  owner:card(dialog, function(_, cw, h)
    cw = math.min(cw, 92)
    local border = h >= 7 and cw >= 24
    return cw, math.min(h - (border and 2 or 0), math.max(rows, 6) + 6), border
  end)
  local argv, options = opts.command()
  local none, chosen = list.empty, false
  -- Read when the card opens and on Ctrl+R.
  dialog:observe("boards", { key = { "boards", argv }, keep = 0, stale = math.huge, fetch = function(exec, context)
    return ui.search_json(exec, argv, options, context.host)
  end }, function(found, state)
    list.loading = false
    if state.error then
      list.empty = { title = state.error, actions = { { G.key_ctrl + "O", "Choose a folder" } } }
      if #list.items > 0 then dialog:notify(state.error, "warning") end
      return
    end
    local items = found.items
    rows, list.empty = #items, none
    list:set_items(items)
    if chosen then return end
    chosen = true
    -- Start on the first other board, which is what the card was opened for.
    for i, board in ipairs(items) do
      if board.active and not open(board) then list:select(i) break end
    end
  end)
  return dialog
end
