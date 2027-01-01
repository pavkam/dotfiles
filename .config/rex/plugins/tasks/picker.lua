-- A short list in a card over the board, for choosing one thing: the project or
-- lane to merge into, or the agent that leads a lane. The rows are read when
-- the card opens, and the board stays mounted behind it.
--   opts: title, verb, empty (text for no rows), fetch(exec) -> { items } or nil, reason,
--   choose(item); each item has label, and may have detail, icon, search, style.
return function(ui, owner, opts)
  local G = ui.glyphs
  local list, width
  list = ui.list{
    open_on_click = true, wheel_select = true, scrollbar = true, loading = true, center_empty = true,
    empty = opts.empty or "Nothing to choose",
    search_text = function(item) return (item.search or item.label) .. " " .. (item.detail or "") end,
    draw_item = function(item, w, selected, focus)
      return ui.list_row(w, { label = item.label, detail = item.detail, icon = item.icon, style = item.style },
        selected, focus)
    end,
    on_open = function(_, item)
      owner:pop()
      opts.choose(item)
    end,
  }
  local rows = 4
  local dialog = ui.app{
    host = owner.host, card_title = opts.title, body = list, focus = list, search = list,
    icons = owner.icons, show_search = true, close_hint = false, footer_lines = 1, footer_divider = false,
    hints = function()
      local hints = {}
      if list:current() then hints[1] = { tostring(G.key_enter), opts.verb or "Choose", "success", action = "open" } end
      hints[#hints + 1] = list.query ~= "" and ui.clear_filter_hint or { "Esc", "Cancel", "muted", action = "quit" }
      return hints
    end,
  }
  owner:card(dialog, function(_, w, h)
    local border = w >= 18 and h >= 5
    return math.min(w, width or 40), math.min(h - (border and 2 or 0), rows + 2), border
  end, { max_width = 72, min_height = 6, max_height = "60%" })
  -- Each card reads its own rows: the board and the roster change between two cards.
  owner.picks = (owner.picks or 0) + 1
  dialog:observe("pick", { key = { "tasks", "pick", owner.picks }, keep = 0, stale = math.huge,
    fetch = function(exec) return opts.fetch(exec) end }, function(found, state)
    list.loading = false
    if state.error or not found then
      list.empty = ui.readable_error(state.error or "Could not read the list")
      return
    end
    local items = found.items or {}
    width = 32
    for _, item in ipairs(items) do
      width = math.max(width, ui.width(item.label) + ui.width(item.detail or "") + 14)
    end
    rows = #items
    list:set_items(items)
  end)
  return dialog
end
