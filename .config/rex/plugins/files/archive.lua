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

-- pcall for a function whose steps yield to the dialog. Rex runs Lua 5.1, where
-- nothing can yield through pcall itself.
local function guarded(fn, ...)
  local thread = coroutine.create(fn)
  local results = { coroutine.resume(thread, ...) }
  while coroutine.status(thread) ~= "dead" do
    results = { coroutine.resume(thread, coroutine.yield()) }
  end
  return results[1], results[2], results[3], results[4]
end

-- With work, an operation, the steps run on its exec. After its cancellation
-- only cleaning up does. The results are those of operations.lua.
function M.attach(fs, ops)
  local function step(work, loc, args, options)
    if work and work.cancelled then return nil, "Cancelled" end
    return fs.backend_run(loc, args, options, work and work.exec)
  end

  local function staged(loc, template, work, callback)
    local raw, err, lost = step(work, loc, { "archive", "stage", template or "" })
    if lost then
      return nil, err .. ". An empty folder .rex-archive.… may remain in "
        .. (template and fs.format{ host = loc.host, path = template } or "the temporary folder there"), "staged"
    end
    if not raw then return nil, err end
    local path = raw:match("^(/.*%.rex%-archive%.[%w]+)\n$")
    if not path then return nil, "Cannot identify archive scratch directory" end
    local stage = { host = loc.host, path = path }
    local called, ok, failure, state = guarded(callback, stage)
    if not called then failure, ok, state = tostring(ok), nil, nil end
    -- A step whose answer got lost can still be reading or writing in there.
    if state then return nil, failure .. ". A private folder remains at " .. fs.format(stage), state end
    local removed, cleanup, unanswered = ops.with(work).discard(stage)
    if removed then return ok, failure end
    -- A lost answer can hide that the folder is gone.
    local remains = unanswered and "may remain" or "remains"
    local left = "A private folder " .. remains .. " at " .. fs.format(stage) .. " (" .. tostring(cleanup) .. ")"
    return ok, failure and failure .. ". " .. left or left
  end

  function ops.members(loc, exec)
    return fs.backend_run(loc, { "archive", "members", loc.path }, nil, exec)
  end

  function ops.archive(sources, dst, work)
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
    return staged(first, nil, work, function(stage)
      local archive = sub(stage, "files.tar.gz")
      local args = { "archive", "pack", dir, archive.path }
      for _, name in ipairs(names) do args[#args + 1] = name end
      local result, err, lost = step(work, first, args, { timeout = 3600 })
      if not result then return nil, err, lost and "staged" end
      return ops.with(work).move(archive, dst)
    end)
  end

  function ops.extract(src, dst, work)
    local dir = parent(dst.path)
    if not dir then return nil, "Choose a new directory for the extracted files" end
    if work and work.cancelled then return nil, "Cancelled" end
    local exec = work and work.exec
    local ok, err, lost = fs.run(src, { "test", "-f", src.path }, nil, exec)
    if not ok then return nil, lost and err or "Choose a regular archive file" end
    return staged(dst, dir, work, function(stage)
      local input, run = src, ops.with(work)
      local state
      if src.host ~= dst.host then
        -- The copy primitive preserves symbolic links. Resolving a copied link
        -- on a different host could open an unrelated archive there.
        local link, why, unknown = fs.run(src, { "test", "-L", src.path }, nil, exec)
        if link then return nil, "Choose the archive itself for cross-host extraction" end
        if unknown then return nil, why end
        input = sub(stage, "input")
        ok, err, state = run.copy(src, input)
        if not ok then return nil, err, state end
      end
      local contents = sub(stage, "contents")
      if work and work.cancelled then return nil, "Cancelled" end
      ok, err, lost = fs.run(dst, { "mkdir", contents.path }, nil, exec)
      if not ok then return nil, err, lost and "staged" end
      ok, err, lost = step(work, dst, { "archive", "unpack", input.path, contents.path }, { timeout = 3600 })
      if not ok then return nil, err, lost and "staged" end
      return run.move(contents, dst)
    end)
  end
end

return M
