-- Build into a private directory and publish only after tar has finished.
-- Both publication and cross-host transfers use the normal file operations.
-- Scratch, packing and unpacking are "files archive" backend requests on
-- the host that owns the files (backend/rexbackend/files/archive.py).
local M = {}
local function parent(path)
  local dir = path:match("^(.*)/[^/]+$")
  return dir == "" and "/" or dir
end

local function sub(loc, name)
  return { host = loc.host, path = loc.path:gsub("/$", "") .. "/" .. name }
end

function M.attach(fs, ops)
  local function staged(loc, template, callback)
    local raw, err = fs.backend_run(loc, { "archive", "stage", template or "" })
    if not raw then return nil, err end
    local path = raw:match("^(/.*%.rex%-archive%.[%w]+)\n$")
    if not path then return nil, "Cannot identify archive scratch directory" end
    local stage = { host = loc.host, path = path }
    local called, ok, failure = pcall(callback, stage)
    if not called then failure, ok = tostring(ok), nil end
    local removed, cleanup = ops.remove(stage)
    if not removed then
      -- A failed extraction can leave read-only directories in our scratch.
      -- Change only those directory modes, without following extracted links.
      fs.backend_run(stage, { "op", "unlock", stage.path })
      removed, cleanup = ops.remove(stage)
    end
    if not removed then
      return nil, (failure or (ok and "Archive completed" or "Archive failed")) ..
        " · scratch remains at " .. fs.format(stage) .. " · " .. tostring(cleanup)
    end
    return ok, failure
  end

  function ops.members(loc)
    return fs.backend_run(loc, { "archive", "members", loc.path })
  end

  function ops.archive(sources, dst)
    if #sources == 0 then return nil, "Select at least one file or directory" end
    local first = sources[1]
    local dir = parent(first.path)
    if not dir or not (dst.path:match("%.tar%.gz$") or dst.path:match("%.tgz$")) then
      return nil, "Choose files and a .tar.gz or .tgz destination"
    end
    for _, src in ipairs(sources) do
      if src.host ~= first.host then return nil, "Choose entries from one host" end
      while dir ~= "/" and src.path:sub(1, #dir + 1) ~= dir .. "/" do
        dir = parent(dir)
      end
    end
    local names = {}
    local prefix = dir:gsub("/$", "") .. "/"
    for _, src in ipairs(sources) do
      names[#names + 1] = "./" .. src.path:sub(#prefix + 1)
    end
    return staged(first, nil, function(stage)
      local archive = sub(stage, "files.tar.gz")
      local args = { "archive", "pack", dir, archive.path }
      for _, name in ipairs(names) do args[#args + 1] = name end
      local result, err = fs.backend_run(first, args, { timeout = 3600 })
      if not result then return nil, err end
      return ops.move(archive, dst)
    end)
  end

  function ops.extract(src, dst)
    local dir = parent(dst.path)
    if not dir then return nil, "Choose a new directory for the extracted files" end
    local ok, err = fs.run(src, { "test", "-f", src.path })
    if not ok then return nil, err or "Choose a regular archive file" end
    return staged(dst, dir, function(stage)
      local input = src
      if src.host ~= dst.host then
        -- The copy primitive preserves symbolic links. Resolving a copied link
        -- on a different host could open an unrelated archive there.
        if fs.run(src, { "test", "-L", src.path }) then return nil, "Choose the archive itself for cross-host extraction" end
        input = sub(stage, "input")
        local copied, failure = ops.copy(src, input)
        if not copied then return nil, failure end
      end
      local contents = sub(stage, "contents")
      local created, failure = ops.mkdir(contents)
      if not created then return nil, failure end
      local result
      result, failure = fs.backend_run(dst, { "archive", "unpack", input.path, contents.path }, { timeout = 3600 })
      if not result then return nil, failure end
      return ops.move(contents, dst)
    end)
  end
end

return M
