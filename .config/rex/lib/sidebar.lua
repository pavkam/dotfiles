local sidebar = { terminal = "com.superlogical.terminal" }

function sidebar.is_terminal(block)
  return block and block.creator_name == sidebar.terminal
end

function sidebar.source(ctx, message)
  local state, err = rex.session.list_blocks{}
  if not state then error(err, 0) end
  for _, block in ipairs(state.blocks or {}) do
    if block.block_id == ctx.block_id and block.placement == "placed" then
      return block, state.blocks
    end
  end
  error(message, 0)
end

function sidebar.has_status(block_id, status)
  if not block_id then return false end
  local result = rex.block.call(sidebar.terminal, "program_status", { block_id = block_id })
  for _, record in ipairs(result and result.records or {}) do
    if record.id == status.id and record.app == status.app then return true end
  end
  return false
end

function sidebar.new(opts)
  local pane = { status = opts.status }
  local open_by_tab, previous = {}, {}

  function pane.find(source, blocks)
    for _, block in ipairs(blocks) do
      if block.window_id == source.window_id and block.placement == "placed" and sidebar.is_terminal(block) then
        local id = block.block_id
        if id == open_by_tab[source.window_id] or sidebar.has_status(id, opts.status) then return id end
      end
    end
  end

  function pane.open(ctx, source, args, options)
    options = options or {}
    args = args or {}
    args.work_block = source.block_id
    local result, err = opts.ui.open_pane(rex, {
      anchor = source.block_id, position = opts.full_height and "column" or "right",
      ratio = opts.ratio, focus = options.focus, cwd = options.cwd,
      label = opts.ui.pane_title(opts.label, options.detail),
      command = opts.ui.command(opts.viewer, args, ctx.server),
    })
    if not result then error(err, 0) end
    open_by_tab[source.window_id] = result.block_ids[1]
    previous[result.block_ids[1]] = source.block_id
    return result
  end

  function pane.toggle(ctx, source, id)
    if source.block_id == id then return pane.close(ctx, source, id) end
    local ok, err = opts.ui.focus_pane(rex, id)
    if not ok then error(err or "Cannot focus " .. opts.label, 0) end
    previous[id] = source.block_id
    return { block_id = id }
  end

  function pane.close(ctx, source, id)
    local result, err = opts.ui.close_pane(rex, id, ctx.session_id)
    if not result then error(err, 0) end
    local prior = previous[id]
    open_by_tab[source.window_id], previous[id] = nil, nil
    if prior and prior ~= id then
      local current = rex.session.list_blocks{}
      for _, block in ipairs(current and current.blocks or {}) do
        if block.block_id == prior and block.placement == "placed" and block.window_id == source.window_id then
          opts.ui.focus_pane(rex, prior)
          break
        end
      end
    end
    return { closed = id }
  end

  return pane
end

return sidebar
