-- Exact destinations, including dangling links, belong to their existing owner.
local timeout = { timeout = 3600 }

local function entry(loc)
  if type(loc) ~= "table" or type(loc.path) ~= "string" or loc.path:sub(1, 1) ~= "/"
      or loc.path:find("%z") then return nil, "Expected an absolute path" end
  local path = loc.path:gsub("/+$", "")
  local parent, name = path:match("^(.*)/([^/]+)$")
  if not name or name == "." or name == ".." then return nil, "Select a named entry, outside the filesystem root" end
  return { host = loc.host, path = path, parent = parent == "" and "/" or parent, name = name }
end

local function child(dir, name)
  return dir:gsub("/+$", "") .. "/" .. name
end

-- Every step on a host is one "files op" request to the backend there
-- (backend/rexbackend/files/ops.py). This module orders the steps across
-- hosts and decides what to roll back.
local function new(fs, work)
  local exec = work and work.exec
  local function op(loc, ...)
    local step = ...
    if work and work.cancelled and step ~= "discard" then return nil, "Cancelled" end
    return fs.backend_run(loc, { "op", ... }, timeout, exec)
  end
  local function run(loc, argv)
    if work and work.cancelled then return nil, "Cancelled" end
    return fs.run(loc, argv, timeout, exec)
  end
  local function display(loc, path) return fs.format({ host = loc.host, path = path }) end

  local function temp(loc, refuse_existing)
    local output, err = op(loc, "temp", loc.parent, loc.name, refuse_existing and "new" or "hold")
    if not output then return nil, err end
    local name = output:match("^(%.rex%-files%.[a-zA-Z0-9]+)\n?$")
    if not name then return nil, "Invalid temporary directory reply" end
    return child(loc.parent, name), name
  end

  -- Extracted directories can be read-only. Only directory modes change in
  -- this private staging tree, never the mode of a hardlinked regular file.
  local function discard(loc, path) return op(loc, "discard", path, loc.parent) end

  local function clean_result(loc, stage, ok, err)
    local cleaned, cleanup_err = discard(loc, stage)
    if not cleaned then return nil, (err or "Operation completed") .. ". Check " .. display(loc, stage) .. " (" .. cleanup_err .. ")" end
    return ok, err
  end

  local function copy_to_stage(src, dst, stage)
    local supported, err = op(src, "check-types", src.path)
    if not supported then return nil, err end
    local incoming = child(stage, "incoming")
    local prepared
    prepared, err = run(dst, { "mkdir", incoming, child(stage, "out") })
    if not prepared then return nil, err end
    local copied
    if src.host == dst.host then
      copied, err = op(src, "copy-local", src.parent, src.name, incoming)
    else
      -- Each end's backend speaks tar on stdin/stdout. Both commands start
      -- here, so both SSH clients use this host's OpenSSH config, and the
      -- archive goes directly between their file descriptors.
      local pack, unpack
      pack, err = fs.backend_command(src, { "op", "tar-pack", src.parent, src.name }, exec)
      if not pack then return nil, err end
      unpack, err = fs.backend_command(dst, { "op", "tar-unpack", incoming }, exec)
      if not unpack then return nil, err end
      local args = { "op", "pipe", tostring(#pack) }
      for _, word in ipairs(pack) do args[#args + 1] = word end
      for _, word in ipairs(unpack) do args[#args + 1] = word end
      if work and work.cancelled then return nil, "Cancelled" end
      copied, err = fs.backend_run({ path = "/" }, args, timeout, exec)
    end
    if not copied then return nil, err end
    local payload = child(child(stage, "out"), dst.name)
    local extracted = child(incoming, src.name)
    local checked
    checked, err = op(dst, "check-types", extracted) -- catches a type change during packing
    if not checked then return nil, err end
    local renamed
    renamed, err = run(dst, { "mv", extracted, payload })
    if not renamed then return nil, err end
    return payload
  end

  local function digest(loc, dir, name)
    local output, err = op(loc, "fingerprint", dir, name)
    if not output then return nil, err end
    local hash = output:match("^(%x+)\n?$")
    if not hash or #hash ~= 64 then return nil, "Incomplete move verification" end
    return hash
  end

  local function finish_move(src, dst, payload, expected)
    local staged_dir = payload:match("^(.*)/")
    local dest_hash, err = digest(dst, staged_dir, dst.name)
    if not dest_hash then return nil, err end
    -- A replacement at the source name during verification belongs to its
    -- creator. Only remove the detached original after verified publication.
    local hold
    hold, err = temp(src, false)
    if not hold then return nil, err end
    local held = child(hold, src.name)
    local moved
    moved, err = op(src, "detach", src.path, held, expected, src.parent)
    if not moved then
      local empty = fs.run(src, { "rmdir", hold }, timeout, exec)
      return nil, err .. (empty and "" or (". Check source at " .. display(src, held)))
    end
    local held_id, failure = op(src, "identity", held)
    if held_id and held_id:gsub("\n$", "") == expected then
      local source_hash
      source_hash, failure = digest(src, hold, src.name)
      if source_hash == dest_hash then
        local committed
        committed, failure = op(dst, "publish", payload, dst.parent)
        if committed then
          local removed, remove_err = discard(src, hold)
          if removed then return true end
          return nil, "Destination verified. Remaining source at " .. display(src, held) .. ": " .. remove_err
        end
      end
    end
    -- Cancellation may stop verification after detach. Recovery must always
    -- be allowed to publish the original back to its vacant name.
    local restored = fs.backend_run(src, { "op", "publish", held, src.parent }, timeout, exec)
    local why = failure or "Source changed during copy"
    if not restored then return nil, why .. ". Check for the original at " .. display(src, held) end
    return clean_result(src, hold, nil, why == "Cancelled" and why or why .. ". Original restored")
  end

  local function transfer(from, to, move)
    local src, err = entry(from)
    if not src then return nil, err end
    local dst
    dst, err = entry(to)
    if not dst then return nil, err end
    local stage, marker = temp(dst, true)
    if not stage then return nil, marker end
    -- A random destination directory also marks a physical descendant reached
    -- through a symlinked parent, a second SSH alias, or a shared mount.
    local id
    id, err = op(src, "inspect", src.path, marker, src.parent, move and "volume" or "")
    if not id then return clean_result(dst, stage, nil, err) end
    id = id:gsub("\n$", "")

    if move and src.host == dst.host then
      local same
      same, err = op(src, "same-device", src.path, stage)
      if not same then return clean_result(dst, stage, nil, err) end
      if work and work.cancelled then return clean_result(dst, stage, nil, "Cancelled") end
      if same == "yes\n" then
        -- Keep same-volume renames on the original inode. If rollback cannot
        -- reclaim its old name, preserve the original in the private stage.
        local moved, fail = op(dst, "rename-publish", src.path, dst.parent, stage, src.name, dst.name, src.parent)
        if not moved then
          local empty = fs.run(dst, { "rmdir", child(stage, "out"), child(stage, "back"), stage }, timeout, exec)
          return nil, empty and fail or (fail .. ". Check the original and " .. display(dst, stage))
        end
        if moved == "restored\n" then return clean_result(dst, stage, nil, "Destination unavailable. Original restored") end
        return clean_result(dst, stage, true)
      end
    end
    local payload
    payload, err = copy_to_stage(src, dst, stage)
    if not payload then return clean_result(dst, stage, nil, err) end
    local committed
    if move then
      committed, err = finish_move(src, dst, payload, id)
    else
      committed, err = op(dst, "publish", payload, dst.parent)
    end
    return clean_result(dst, stage, committed and true or nil, err)
  end

  local ops = {}
  function ops.copy(src, dst, progress)
    if progress then return new(fs, progress).copy(src, dst) end
    return transfer(src, dst, false)
  end
  function ops.move(src, dst, progress)
    if progress then return new(fs, progress).move(src, dst) end
    return transfer(src, dst, true)
  end

  -- Replacing is a separate command. Keep the old entry in place throughout
  -- the transfer, and compare its identity again before the final rename.
  function ops.replace(from, to)
    local src, err = entry(from)
    if not src then return nil, err end
    local dst
    dst, err = entry(to)
    if not dst then return nil, err end
    if src.host == dst.host and src.path == dst.path then return nil, "Source and destination are the same file" end
    local before, failure = op(dst, "snapshot", dst.path)
    if not before then return nil, failure end
    local source_ok
    source_ok, failure = op(src, "check-file", src.path)
    if not source_ok then return nil, failure end
    local stage, marker = temp(dst, false)
    if not stage then return nil, marker end
    if src.name == dst.name then
      -- The same directory can be reached via different SSH aliases or mounts.
      local visible, check_err = op(src, "shared", child(src.parent, marker))
      if not visible or visible == "shared\n" then
        return clean_result(dst, stage, nil, check_err or "Source and destination are the same file")
      end
    end
    local payload
    payload, failure = copy_to_stage(src, dst, stage)
    if not payload then return clean_result(dst, stage, nil, failure) end
    local replaced
    replaced, failure = op(dst, "replace-commit", before:gsub("\n$", ""), payload, dst.parent, dst.name)
    return clean_result(dst, stage, replaced and true or nil, failure)
  end

  function ops.mkdir(loc)
    local dst, err = entry(loc)
    if not dst then return nil, err end
    local output, failure = run(dst, { "mkdir", dst.path })
    if not output then return nil, failure end
    return true
  end

  function ops.touch(loc)
    local dst, err = entry(loc)
    if not dst then return nil, err end
    local stage, failure = temp(dst, true)
    if not stage then return nil, failure end
    local output
    output, failure = op(dst, "touch", child(stage, dst.name), dst.parent)
    return clean_result(dst, stage, output and true or nil, failure)
  end

  function ops.chmod(loc, mode)
    local src, err = entry(loc)
    if not src then return nil, err end
    if type(mode) ~= "string" or not mode:match("^[0-7][0-7][0-7][0-7]?$") then
      return nil, "Enter three or four octal digits (0–7)"
    end
    -- The backend sets exactly these bits on the selected inode, never
    -- through a symbolic link (lchmod, an O_PATH descriptor, or SFTP).
    local output, failure = op(src, "chmod", src.path, mode, src.parent)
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
    local stage, failure = temp(dst, true)
    if not stage then return nil, failure end
    local output
    output, failure = op(dst, "symlink", target.path, child(stage, dst.name), dst.parent)
    return clean_result(dst, stage, output and true or nil, failure)
  end

  function ops.remove(loc)
    local src, err = entry(loc)
    if not src then return nil, err end
    local removed, failure = op(src, "remove", src.path, src.parent)
    if not removed then return nil, failure end
    return true
  end

  return ops
end

return { new = new }
