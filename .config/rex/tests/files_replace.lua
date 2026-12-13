-- rex do .config/rex/tests/files_replace.lua [ssh=test-host]
local modules = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") .. "/plugins/files/"
local fs = dofile(modules .. "location.lua")
local ops = dofile(modules .. "operations.lua").new(fs)
local function temp(host)
  local path = assert(fs.run({ path = "/", host = host }, { "mktemp", "-d" })):gsub("\n$", "")
  assert(path:sub(1, 1) == "/")
  return { path = path, host = host }
end
local function at(dir, name) return { host = dir.host, path = dir.path .. "/" .. name } end
local function put(loc, value)
  assert(fs.run(loc, { "sh", "-ec", [[printf %s "$2" > "$1"]], "test", loc.path, value }))
end
local function read(loc) return assert(fs.run(loc, { "cat", loc.path })) end
local left, right = temp(), temp(rex.args.ssh)
local source, target, other = at(left, "source"), at(right, "target"), at(right, "other")
local function cases()
  put(source, "new")
  put(target, "old")
  assert(not ops.copy(source, target) and read(target) == "old")
  assert(ops.replace(source, target))
  assert(read(target) == "new" and read(source) == "new")
  assert(not ops.replace(source, source))
  assert(not ops.replace(source, other))
  assert(not ops.replace(left, target))
  assert(not ops.replace(source, right))
  put(other, "linked data")
  assert(ops.remove(target))
  assert(fs.run(target, { "ln", "-s", other.path, target.path }))
  assert(ops.replace(source, target))
  assert(read(other) == "linked data" and read(target) == "new")
  assert(not fs.run(target, { "test", "-L", target.path }))
  assert(ops.remove(target))
  assert(fs.run(target, { "ln", "-s", right.path, target.path }))
  assert(ops.replace(source, target) and read(target) == "new")
  local run, changed = fs.run, false
  fs.run = function(loc, args, opts)
    if not changed and args[1] == "sh" and args[3]:find('previous=$1', 1, true) then
      changed = true
      assert(run(target, { "mv", other.path, target.path }))
    end
    return run(loc, args, opts)
  end
  local ok, err = ops.replace(source, target)
  fs.run = run
  assert(changed and not ok and err:find("changed", 1, true))
  assert(read(target) == "linked data" and #assert(fs.list(right)) == 1)

  -- Exercise the no-hard-link publication path without mounting a test disk.
  local racing = false
  fs.run = function(loc, args, opts)
    if args[1] == "sh" and args[3]:find("publish() {", 1, true) then
      local shim = [[ln() { if [ "$1" = -P ]; then return 1; fi; command ln "$@"; }]]
      if racing then
        shim = shim .. "\n" .. [[
          mv() {
            if [ "$1" = -n ]; then printf rival > "${3%/}/${2##*/}"; fi
            command mv "$@"
          }
        ]]
      end
      args[3] = shim .. "\n" .. args[3]
    end
    return run(loc, args, opts)
  end
  assert(ops.copy(source, other) and read(other) == "new")
  local renamed = at(right, "renamed")
  assert(ops.move(other, renamed) and read(renamed) == "new")
  assert(not fs.run(other, { "test", "-e", other.path }))
  racing = true
  assert(not ops.copy(source, other) and read(other) == "rival")
  fs.run = run
end
local ok, err = pcall(cases)
local cleaned_left = ops.remove(left)
local cleaned_right = ops.remove(right)
assert(ok, err)
assert(cleaned_left and cleaned_right)
return "Explicit replacement, preserved source, symlink destination and competing change checks passed"
