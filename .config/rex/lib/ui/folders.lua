local ui = ...

-- Choose one folder on the machine the viewer runs on. The dialog opens on the
-- parent with opts.path selected, so Enter takes the folder it started from.
-- A path that can't be read, such as a removed worktree, starts at home. The
-- dialog shows at once and reads its folders in the background.
--   opts: title, verb, path, source_block, listing, icons, show_hidden,
--   validate(path) -> path | nil, message; accepted(path).
-- listing is the provider of ui.file_view, for the folders of another place.
-- Returns the dialog page. With the older list_dir, which blocks, it can also
-- return nil and a message.
function ui.pick_folder(owner, opts)
  local dialog
  local function view(path)
    return ui.file_view{
      folders = true, path = path, source_block = opts.source_block, list_dir = opts.list_dir, icons = opts.icons,
      listing = opts.listing, host = owner.host, above = true, otherwise = os.getenv("HOME"),
      -- A start inside a dot folder has to stay visible in its parent.
      show_hidden = opts.show_hidden or (path or ""):find("/%.[^/]") ~= nil,
    }
  end
  local files, err = view(opts.path)
  if not files then files = view(os.getenv("HOME")) end
  if not files then return nil, err or "Cannot read this folder" end
  local browse = files.handle
  if opts.list_dir then browse(files, "backspace") end

  local function dismiss()
    if owner.pages[#owner.pages] == dialog then owner:pop() end
  end
  local function choose()
    local entry = files:current()
    if not entry then return true end
    local path, problem = entry.path, nil
    if opts.validate then path, problem = opts.validate(path) end
    if path == nil then
      dialog:notify(problem or "Choose another folder", "warning")
      return true
    end
    dismiss()
    if opts.accepted then opts.accepted(path) end
    return true
  end
  function files:handle(key, ...)
    if key == "open" then return choose() end
    -- A press also returns its release and drag handlers. Double-click opens.
    return browse(self, key, ...)
  end

  local target = ui.rows(function(w)
    local entry = files:current()
    return { { { entry and ui.fit_tail(files:display_path(entry.path), w) or "", "muted" } } }
  end, { height = 1 })
  dialog = ui.app{
    host = owner.host, card_title = opts.title or "Choose folder", close_hint = false, footer_lines = 2,
    counter = function() return files:counter() end,
    message = function() return files.message end,
    body = ui.column{ files, target }, focus = files, search = files,
    keys = { ["\8"] = "hidden", ["[104;5u"] = "hidden" },
    hints = function()
      local hints = { { "↵", opts.verb or "Choose", "success", action = "open", priority = 0 },
        { "→", "Expand", action = "right", priority = 1 }, { "⌫", "Up", action = "backspace", priority = 1 },
        { "Ctrl+H", "Hidden", checked = files.show_hidden, action = "hidden", priority = 2 } }
      if files:query() and files:query() ~= "" then hints[#hints + 1] = ui.clear_filter_hint
      else hints[#hints + 1] = { "Esc", "Cancel", "key", action = "quit", priority = 0 } end
      return hints
    end,
    on_layout = function(_, _, h) target.hidden = h < 6 end,
    on_key = function(_, key)
      if key == "hidden" then
        files:set_show_hidden(not files.show_hidden)
        return true
      end
      return false
    end,
  }
  return owner:card(dialog, function(_, cw, h)
    if not opts.max_width then cw = math.min(cw, 76) end
    local border = h >= 7 and cw >= 24
    return cw, math.min(h - (border and 2 or 0), 20), border
  end, opts)
end
