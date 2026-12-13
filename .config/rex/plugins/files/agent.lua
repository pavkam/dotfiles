-- Files for agents: list, inspect, copy and move local or SSH locations and
-- return plain tables for rex do --json. Relative paths resolve against the
-- work pane's directory on the machine it is on (ssh included).
local M = {}

local function basename(path) return path:match("([^/]+)/*$") or path end

local function record(fs, loc, entry)
  return {
    name = entry.name, location = fs.format({ host = loc.host, path = entry.path }),
    kind = entry.kind, size = entry.size, mtime = entry.mtime, mode = entry.mode,
  }
end

-- base(): the work pane's location, or nil and a reason.
function M.new(fs, ops, base)
  local api = {}

  -- A location from text: ssh://host/path or file:///path name the machine;
  -- absolute, ~/ and relative paths are on the work pane's machine (relative
  -- ones from its directory). Without a pane, absolute paths are local.
  function api.resolve(text)
    if text == nil or text == "" then
      local loc, err = base()
      if not loc then return nil, err end
      return loc
    end
    if text:match("^%a[%w+.-]*://") then return fs.parse(text) end
    local anchor, err = base()
    if not anchor then
      if text:match("^/") then return fs.parse(text) end
      return nil, err
    end
    return fs.parse(text, anchor)
  end

  local function sources(text)
    local list = {}
    for line in tostring(text or ""):gmatch("[^\n]+") do
      line = line:match("^%s*(.-)%s*$")
      if line ~= "" then list[#list + 1] = line end
    end
    return list
  end

  function api.list(args)
    local loc, err = api.resolve(args.path)
    if not loc then return nil, err end
    local entries, failure, resolved = fs.list(loc)
    if not entries then return nil, failure end
    loc = resolved or loc
    local rows = {}
    for _, entry in ipairs(entries) do
      if args.hidden or entry.name:sub(1, 1) ~= "." then rows[#rows + 1] = record(fs, loc, entry) end
    end
    table.sort(rows, function(a, b)
      if (a.kind == "directory") ~= (b.kind == "directory") then return a.kind == "directory" end
      return a.name < b.name
    end)
    return { location = fs.format(loc), host = loc.host or "local", path = loc.path, count = #rows, entries = rows }
  end

  -- Metadata for one entry, read from its parent's listing.
  function api.info(args)
    local loc, err = api.resolve(args.path)
    if not loc then return nil, err end
    local parent = loc.path:match("^(.*)/[^/]+/*$")
    if not parent then return nil, "Choose an entry inside a directory" end
    local entries, failure = fs.list({ host = loc.host, path = parent == "" and "/" or parent })
    if not entries then return nil, failure end
    local name = basename(loc.path)
    for _, entry in ipairs(entries) do
      if entry.name == name then return record(fs, loc, entry) end
    end
    return nil, "No such file or directory: " .. fs.format(loc)
  end

  -- Copy or move each source into the destination directory. With one
  -- source, name sets the new name. Existing names are never overwritten.
  local function transfer(args, method)
    local list = sources(args.from)
    if #list == 0 then return nil, "Pass from=<path> (one per line for several)" end
    local dir, err = api.resolve(args.to)
    if not dir then return nil, err end
    if args.name and #list > 1 then return nil, "name works with a single source" end
    local results, done = {}, 0
    for _, text in ipairs(list) do
      local src, problem = api.resolve(text)
      local row = { from = text }
      if src then
        local dst = { host = dir.host, path = dir.path:gsub("/+$", "") .. "/" .. (args.name or basename(src.path)) }
        row.from, row.to = fs.format(src), fs.format(dst)
        local ok, failure = ops[method](src, dst)
        row.ok, row.error = ok and true or false, not ok and (failure or "Failed") or nil
      else
        row.ok, row.error = false, problem
      end
      if row.ok then done = done + 1 end
      results[#results + 1] = row
    end
    return { ok = done == #results, completed = done, total = #results, results = results }
  end
  function api.copy(args) return transfer(args, "copy") end
  function api.move(args) return transfer(args, "move") end

  return api
end

return M
