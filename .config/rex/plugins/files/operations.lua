-- Exact destinations, including dangling links, belong to their existing owner.
local timeout = { timeout = 3600 }

local function entry(loc)
  if type(loc) ~= "table" or type(loc.path) ~= "string" or loc.path:sub(1, 1) ~= "/"
      or loc.path:find("%z") then return nil, "Expected an absolute path" end
  local path = loc.path:gsub("/+$", "")
  local parent, name = path:match("^(.*)/([^/]+)$")
  if not name or name == "." or name == ".." then return nil, "Select a named entry, outside the filesystem root" end
  return { host = loc.host, path = path, parent = parent == "" and "/" or parent, name = name,
    identity = loc.identity }
end

local function child(dir, name)
  return dir:gsub("/+$", "") .. "/" .. name
end

-- A name for a private folder, chosen here so that it is known even when the
-- answer that it was made gets lost. The backend refuses a name that exists.
local letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
local function private_name()
  local source, bytes = io.open("/dev/urandom", "rb"), nil
  if source then
    bytes = source:read(10)
    source:close()
  end
  local name = {}
  for i = 1, 10 do
    local n = bytes and bytes:byte(i) or math.random(0, 255)
    name[i] = letters:sub(n % #letters + 1, n % #letters + 1)
  end
  return ".rex-files." .. table.concat(name)
end

local function inode(identity) return identity and identity:match("^%d+:%d+") end

-- Every step on a host is one "files op" request to the backend there
-- (backend/rexbackend/files/ops.py). This module orders the steps across
-- hosts and decides what to roll back. With work, an operation, they run on
-- its exec, and after its cancellation only cleaning up and putting back do.
--
-- An operation returns true and maybe a note, or nil, the reason and a state:
--   "unsure"  the answer to the step that changes the item got lost, and a look
--             did not settle it. The reason starts with "Not confirmed".
--   "staged"  nothing has changed, but a step may still use the private folder
-- No step is ever sent again, and no folder is emptied that a step may still use.
local function new(fs, work)
  local exec = work and work.exec
  local function always(loc, ...) return fs.backend_run(loc, { "op", ... }, timeout, exec) end
  local function op(loc, ...)
    if work and work.cancelled then return nil, "Cancelled" end
    return always(loc, ...)
  end
  local function run(loc, argv)
    if work and work.cancelled then return nil, "Cancelled" end
    return fs.run(loc, argv, timeout, exec)
  end
  local function display(loc, path) return fs.format({ host = loc.host, path = path }) end
  local function not_confirmed(err, loc, ...)
    local places = {}
    for i, path in ipairs({ ... }) do places[i] = display(loc, path) end
    return "Not confirmed: " .. err .. ". Check " .. table.concat(places, " and ")
  end

  local function look(loc, ...)
    local locs, unknown = {}, {}
    for i, path in ipairs({ ... }) do locs[i], unknown[i] = { host = loc.host, path = path }, {} end
    return fs.identify(locs, exec) or unknown
  end
  -- A step that changes what others see. After a lost answer one look can show
  -- that it was done. It can never show that the step did not run.
  local function commit(done, loc, ...)
    local output, err, lost = op(loc, ...)
    if output or not lost then return output, err end
    if done() then return "" end
    return nil, err, true
  end
  -- Nobody else uses the private folder, so a payload that is gone from there
  -- has got its final name. fresh: the step itself makes the payload.
  local function published(loc, payload, dest, fresh)
    return function()
      local found = look(loc, payload, dest)
      local here, there = found[1], found[2]
      if not there.identity then return false end
      return here.missing == true and not fresh or inode(here.identity) == inode(there.identity)
    end
  end

  -- What the question showed. Another hard link of an item that this operation
  -- has changed already has a new ctime, and new permissions after chmod.
  local handled = work and (work.handled or {}) or {}
  if work then work.handled = handled end
  local function key(src) return (src.host or "") .. "\n" .. inode(src.identity) end
  local function confirmed(src)
    if not src.identity then return nil end
    local seen = handled[key(src)]
    if not seen then return src.identity end
    local fields = {}
    for field in src.identity:gmatch("[^:]+") do fields[#fields + 1] = field end
    fields[7] = "-"
    if seen.mode then fields[4] = "-" end
    return table.concat(fields, ":")
  end
  local function changing(src, mode)
    if not src.identity then return end
    local seen = handled[key(src)] or {}
    handled[key(src)], seen.mode = seen, seen.mode or mode
  end

  local function temp(loc, refuse_existing)
    local name = private_name()
    local output, err, lost = op(loc, "temp", loc.parent, loc.name, refuse_existing and "new" or "hold", name)
    if output then return child(loc.parent, name), name end
    if lost then
      return nil, err .. ". A private folder may remain at " .. display(loc, child(loc.parent, name)), "staged"
    end
    return nil, err
  end

  -- Extracted directories can be read-only. Only directory modes change in
  -- this private staging tree, never the mode of a hardlinked regular file.
  local function discard(loc, path) return always(loc, "discard", path, loc.parent) end
  -- After a discard that did not succeed. A lost answer can hide that it did.
  local function folder_left(loc, path, err, lost)
    local remains = lost and "may remain" or "remains"
    return "A private folder " .. remains .. " at " .. display(loc, path) .. " (" .. err .. ")"
  end

  -- state: "busy" when the lost step changes the item, "staged" when it only
  -- fills this folder, "held" when it uses another one that err names already.
  local function clean_result(loc, stage, ok, err, state)
    if state == "busy" then return nil, not_confirmed(err, loc, loc.path, stage), "unsure" end
    if state == "staged" then
      return nil, err .. ". A private folder remains at " .. display(loc, stage), "staged"
    end
    if state == "held" then state = "staged" end
    local cleaned, cleanup_err, lost = discard(loc, stage)
    if cleaned then return ok, err, state end
    local note = folder_left(loc, stage, cleanup_err, lost)
    return ok, err and err .. ". " .. note or note, state
  end

  local function copy_to_stage(src, dst, stage)
    local supported, err = op(src, "check-types", src.path)
    if not supported then return nil, err end
    local incoming = child(stage, "incoming")
    local prepared, lost
    prepared, err, lost = run(dst, { "mkdir", incoming, child(stage, "out") })
    if not prepared then return nil, err, lost and "staged" end
    local copied
    if src.host == dst.host then
      copied, err, lost = op(src, "copy-local", src.parent, src.name, incoming)
    else
      -- Each end's backend speaks tar on stdin/stdout. Both commands start
      -- here, so both SSH clients use this host's OpenSSH config, and the
      -- archive goes directly between their file descriptors.
      local pack, unpack_there
      pack, err = fs.backend_command(src, { "op", "tar-pack", src.parent, src.name }, exec)
      if not pack then return nil, err end
      unpack_there, err = fs.backend_command(dst, { "op", "tar-unpack", incoming }, exec)
      if not unpack_there then return nil, err end
      local args = { "op", "pipe", tostring(#pack) }
      for _, word in ipairs(pack) do args[#args + 1] = word end
      for _, word in ipairs(unpack_there) do args[#args + 1] = word end
      if work and work.cancelled then return nil, "Cancelled" end
      copied, err, lost = fs.backend_run({ path = "/" }, args, timeout, exec)
    end
    if not copied then return nil, err, lost and "staged" end
    local payload = child(child(stage, "out"), dst.name)
    local extracted = child(incoming, src.name)
    local checked
    checked, err = op(dst, "check-types", extracted) -- catches a type change during packing
    if not checked then return nil, err end
    local renamed
    renamed, err, lost = run(dst, { "mv", extracted, payload })
    if not renamed then return nil, err, lost and "staged" end
    return payload
  end

  local function digest(loc, dir, name)
    local output, err = op(loc, "fingerprint", dir, name)
    if not output then return nil, err end
    local hash = output:match("^(%x+)\n?$")
    if not hash or #hash ~= 64 then return nil, "Incomplete move verification" end
    return hash
  end

  local function finish_move(src, dst, payload, id, token)
    local staged_dir = payload:match("^(.*)/")
    local dest_hash, err = digest(dst, staged_dir, dst.name)
    if not dest_hash then return nil, err end
    -- A replacement at the source name during verification belongs to its
    -- creator. Only remove the detached original after verified publication.
    local hold, problem, unknown = temp(src, false)
    if not hold then return nil, problem, unknown and "held" end
    local held = child(hold, src.name)
    local moved, lost
    moved, err, lost = commit(function()
      return inode(look(src, held)[1].identity) == id
    end, src, "detach", src.path, held, token or id, src.parent)
    if lost then return nil, not_confirmed(err, src, src.path, held), "unsure" end
    if not moved then
      -- Never discard here: the folder can hold the only copy.
      local empty = fs.run(src, { "rmdir", hold }, timeout, exec)
      return nil, err .. (empty and "" or (". Check source at " .. display(src, held)))
    end
    local held_id, failure = op(src, "identity", held)
    local state
    if held_id and held_id:gsub("\n$", "") == id then
      local source_hash
      source_hash, failure = digest(src, hold, src.name)
      if source_hash == dest_hash then
        local committed
        committed, failure, lost = commit(published(dst, payload, dst.path), dst, "publish", payload, dst.parent)
        if committed then
          local removed, remove_err, unanswered = discard(src, hold)
          if removed then return true end
          return true, "Moved. The original " .. (unanswered and "may also remain" or "also remains")
            .. " at " .. display(src, held) .. " (" .. remove_err .. ")"
        end
        state = lost and "busy" or nil
      end
    end
    -- Cancellation may stop verification after detach. Recovery must always
    -- be allowed to publish the original back to its vacant name.
    local restored, _, gone = always(src, "publish", held, src.parent)
    if gone and published(src, held, src.path)() then restored = "" end
    local why = failure or "Source changed during copy"
    if not restored then return nil, why .. ". Check for the original at " .. display(src, held), state end
    local cleaned, cleanup_err, unanswered = discard(src, hold)
    if why ~= "Cancelled" then why = why .. ". Original restored" end
    if not cleaned then why = why .. ". " .. folder_left(src, hold, cleanup_err, unanswered) end
    return nil, why, state
  end

  local function transfer(from, to, move)
    local src, err = entry(from)
    if not src then return nil, err end
    local dst
    dst, err = entry(to)
    if not dst then return nil, err end
    local token = move and confirmed(src) or nil
    local stage, marker, state = temp(dst, true)
    if not stage then return nil, marker, state end
    -- A random destination directory also marks a physical descendant reached
    -- through a symlinked parent, a second SSH alias, or a shared mount.
    local id
    id, err = op(src, "inspect", src.path, marker, src.parent, move and "volume" or "", token)
    if not id then return clean_result(dst, stage, nil, err) end
    id = id:gsub("\n$", "")
    if move then changing(src) end

    if move and src.host == dst.host then
      local same
      same, err = op(src, "same-device", src.path, stage)
      if not same then return clean_result(dst, stage, nil, err) end
      if work and work.cancelled then return clean_result(dst, stage, nil, "Cancelled") end
      if same == "yes\n" then
        -- Keep same-volume renames on the original inode. If rollback cannot
        -- reclaim its old name, preserve the original in the private stage.
        local moved, fail, lost = commit(function()
          return inode(look(dst, dst.path)[1].identity) == id
        end, dst, "rename-publish", src.path, dst.parent, stage, src.name, dst.name, src.parent, token)
        if lost then return nil, not_confirmed(fail, dst, src.path, dst.path, stage), "unsure" end
        if not moved then
          local empty = fs.run(dst, { "rmdir", child(stage, "out"), child(stage, "back"), stage }, timeout, exec)
          -- rmdir also fails when one of them was never made.
          empty = empty or look(dst, stage)[1].missing
          return nil, empty and fail or (fail .. ". Check the original and " .. display(dst, stage))
        end
        if moved == "restored\n" then
          return clean_result(dst, stage, nil, "Destination unavailable. Original restored")
        end
        return clean_result(dst, stage, true)
      end
    end
    local payload
    payload, err, state = copy_to_stage(src, dst, stage)
    if not payload then return clean_result(dst, stage, nil, err, state) end
    local committed
    if move then
      committed, err, state = finish_move(src, dst, payload, id, token)
    else
      local lost
      committed, err, lost = commit(published(dst, payload, dst.path), dst, "publish", payload, dst.parent)
      state = lost and "busy" or nil
    end
    return clean_result(dst, stage, committed and true or nil, err, state)
  end

  local ops = {}
  function ops.copy(src, dst) return transfer(src, dst, false) end
  function ops.move(src, dst) return transfer(src, dst, true) end

  -- Replacing is a separate command. Keep the old entry in place throughout
  -- the transfer, and compare its identity again before the final rename.
  function ops.replace(from, to)
    local src, err = entry(from)
    if not src then return nil, err end
    local dst
    dst, err = entry(to)
    if not dst then return nil, err end
    if src.host == dst.host and src.path == dst.path then return nil, "Source and destination are the same file" end
    local before, failure = dst.identity
    if not before then
      before, failure = op(dst, "snapshot", dst.path)
      if not before then return nil, failure end
    end
    local source_ok
    source_ok, failure = op(src, "check-file", src.path)
    if not source_ok then return nil, failure end
    local stage, marker, state = temp(dst, false)
    if not stage then return nil, marker, state end
    if src.name == dst.name then
      -- The same directory can be reached via different SSH aliases or mounts.
      local visible, check_err = op(src, "shared", child(src.parent, marker))
      if not visible or visible == "shared\n" then
        return clean_result(dst, stage, nil, check_err or "Source and destination are the same file")
      end
    end
    local payload
    payload, failure, state = copy_to_stage(src, dst, stage)
    if not payload then return clean_result(dst, stage, nil, failure, state) end
    local replaced, lost
    replaced, failure, lost = commit(function()
      local found = look(dst, payload, dst.path)
      return found[1].missing and found[2].identity ~= nil
    end, dst, "replace-commit", before:gsub("\n$", ""), payload, dst.parent, dst.name)
    return clean_result(dst, stage, replaced and true or nil, failure, lost and "busy" or nil)
  end

  function ops.mkdir(loc)
    local dst, err = entry(loc)
    if not dst then return nil, err end
    local output, failure, lost = run(dst, { "mkdir", dst.path })
    if lost then return nil, not_confirmed(failure, dst, dst.path), "unsure" end
    if not output then return nil, failure end
    return true
  end

  function ops.touch(loc)
    local dst, err = entry(loc)
    if not dst then return nil, err end
    local stage, failure, state = temp(dst, true)
    if not stage then return nil, failure, state end
    local payload = child(stage, dst.name)
    local output, lost
    output, failure, lost = commit(published(dst, payload, dst.path, true), dst, "touch", payload, dst.parent)
    return clean_result(dst, stage, output and true or nil, failure, lost and "busy" or nil)
  end

  function ops.chmod(loc, mode)
    local src, err = entry(loc)
    if not src then return nil, err end
    if type(mode) ~= "string" or not mode:match("^[0-7][0-7][0-7][0-7]?$") then
      return nil, "Enter three or four octal digits (0–7)"
    end
    -- The backend sets exactly these bits on the selected inode, never
    -- through a symbolic link (lchmod, an O_PATH descriptor, or SFTP).
    local token = confirmed(src)
    local output, failure, lost = commit(function()
      local now = token and look(src, src.path)[1]
      return now and now.identity and inode(now.identity) == inode(token)
        and now.identity:match("^%d+:%d+:%d+:(%d+):") == tostring(tonumber(mode, 8))
    end, src, "chmod", src.path, mode, src.parent, token)
    if output or lost then changing(src, true) end
    if lost then return nil, not_confirmed(failure, src, src.path), "unsure" end
    if not output then return nil, failure end
    return true
  end

  function ops.symlink(target, link)
    local valid, err = fs.format(target)
    if not valid then return nil, err end
    local dst
    dst, err = entry(link)
    if not dst then return nil, err end
    if target.host ~= dst.host then return nil, "Create the link on the target's host" end
    if target.path == dst.path then return nil, "Choose a new name for the link" end
    local stage, failure, state = temp(dst, true)
    if not stage then return nil, failure, state end
    local payload = child(stage, dst.name)
    local output, lost
    output, failure, lost = commit(published(dst, payload, dst.path, true),
      dst, "symlink", target.path, payload, dst.parent)
    return clean_result(dst, stage, output and true or nil, failure, lost and "busy" or nil)
  end

  -- Deletes the item with loc.identity, or else the one that is there now.
  function ops.remove(loc)
    local src, err = entry(loc)
    if not src then return nil, err end
    if work and work.cancelled then return nil, "Cancelled" end
    if not src.identity then
      local found, problem = fs.identify({ src }, exec)
      if not found then return nil, problem end
      if not found[1].identity then return nil, found[1].problem or "Source no longer exists" end
      src.identity = found[1].identity
    end
    local token, stage = confirmed(src), private_name()
    local held = child(src.parent, stage)
    changing(src)
    local removed, failure, lost = commit(function()
      local found = look(src, src.path, held)
      return found[1].missing and found[2].missing
    end, src, "delete", src.path, src.parent, token, stage)
    if removed then return true end
    if lost then return nil, not_confirmed(failure, src, src.path, held), "unsure" end
    if failure:find("^Deleted%. ") then return true, failure end
    return nil, failure
  end

  -- Empties a private folder of this module or of archive.lua.
  function ops.discard(loc)
    local src, err = entry(loc)
    if not src then return nil, err end
    return discard(src, src.path)
  end

  -- The same operations for one progress dialog, so that they can be cancelled
  -- and never hold up drawing. copy(src, dst, work) is short for with(work).copy(src, dst).
  function ops.with(progress) return progress and new(fs, progress) or ops end
  if not work then
    for _, name in ipairs({ "copy", "move", "replace", "mkdir", "touch", "chmod", "symlink", "remove" }) do
      local plain = ops[name]
      ops[name] = function(first, second, progress)
        if progress then return new(fs, progress)[name](first, second) end
        return plain(first, second)
      end
    end
  end

  return ops
end

return { new = new }
