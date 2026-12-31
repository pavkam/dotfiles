-- Reads the rows of one tab as one snapshot, in batches of up to 100. A longer
-- list continues where it ends. When the board changed between two batches the
-- read starts once more from the top.
--
--   ask(cursor, limit) returns a reply of the board, or nil and an error.
--   opts.rows    how many rows are wanted
--   opts.prefix  a snapshot to continue: { items, revision, watch_revision, next_cursor }
--   opts.first   the first reply, when a wait for news has brought it already
--   opts.anchor  returns the ID of the selected row. New rows ahead of it can push
--                it just beyond the end, so the read looks opts.step rows farther.
return function(ask, opts)
  local prefix, target, first, anchor = opts.prefix, opts.rows, opts.first, opts.anchor
  local items, snapshot, cursor, restarted = {}, prefix, prefix and prefix.next_cursor, false
  for i, item in ipairs(prefix and prefix.items or {}) do items[i] = item end
  -- A continuation leaves the selection where it is.
  local search = anchor ~= nil and not prefix
  while true do
    local reply, problem = first, nil
    first = nil
    if not reply then reply, problem = ask(cursor, math.min(100, target - #items)) end
    if not reply then return nil, problem end
    if reply.deleted then return reply end
    if snapshot and (reply.revision ~= snapshot.revision or reply.watch_revision ~= snapshot.watch_revision) then
      if restarted then return nil, "Board changed while loading. Scroll or refresh to retry." end
      items, snapshot, cursor, restarted, search = {}, nil, nil, true, anchor ~= nil
    else
      local batch, next_cursor = reply.items or {}, reply.next_cursor
      if next_cursor and (#batch == 0 or cursor == next_cursor) then return nil, "Invalid continuation cursor" end
      for _, item in ipairs(batch) do items[#items + 1] = item end
      snapshot, cursor = reply, next_cursor
      if cursor and #items >= target and search then
        search = false
        local id, found = anchor(), false
        for _, item in ipairs(items) do found = found or item.id == id end
        if id and not found then target = target + opts.step end
      end
      if not cursor or #items >= target then break end
    end
  end
  local page = {}
  for name, value in pairs(snapshot) do page[name] = value end
  -- News belongs to the reply that brought it, not to the rows.
  page.items, page.activity = items, nil
  return page
end
