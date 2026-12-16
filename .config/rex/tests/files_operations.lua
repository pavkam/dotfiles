-- rex --timeout 10m do "$PWD/.config/rex/tests/files_operations.lua"
-- Optional: first=ssh-alias second=another-alias ssh_config=/absolute/config
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or ".config/rex"
-- The plugins load dot.* from lib/, as the toolkit arranges in a Rex session.
package.path = root .. "/lib/?.lua;" .. package.path
local fs = dofile(root .. "/plugins/files/location.lua")
local operations = dofile(root .. "/plugins/files/operations.lua")
local first, second = rex.args.first or "files-one", rex.args.second or "files-two"
local real_command = fs.command
local real_ssh = rex.args.first ~= nil

-- Default suite exercises both quoted remote command boundaries in local
-- POSIX shells. Supplying SSH aliases uses the actual OpenSSH transport.
fs.command = function(loc, argv, interactive)
  local command, err = real_command(loc, argv, interactive)
  if not command or not loc.host then return command, err end
  assert(command[1] == "ssh" and command[2] == "-T")
  if not real_ssh then return { "sh", "-c", command[#command] } end
  if rex.args.ssh_config then
    table.insert(command, 2, rex.args.ssh_config)
    table.insert(command, 2, "-F")
  end
  return command
end
local ops = operations.new(fs)
local dirs = {}
local function fixture(host)
  local loc = { host = host, path = "/" }
  local dir = assert(fs.run(loc, { "mktemp", "-d", "/tmp/files-operations.XXXXXXXX" })):gsub("\n$", "")
  assert(dir:match("^/tmp/files%-operations%.%w+$"))
  dirs[#dirs + 1] = { host = host, path = dir }
  return function(name) return { host = host, path = dir .. "/" .. name } end
end
local function success(value, err) assert(value == true, err or "expected success") end
local function refused(value, err) assert(value == nil and type(err) == "string" and err ~= "", "expected refusal") end
local function command(loc, cmd) return assert(fs.run(loc, { cmd, loc.path })) end
local function bytes(loc, contents)
  assert(fs.run(loc, { "sh", "-c", 'cat > "$1"', "files", loc.path }, { stdin = contents, timeout = 20 }))
end
local function check_absent(loc)
  assert(fs.run(loc, { "sh", "-ec", '[ ! -e "$1" ] && [ ! -L "$1" ]', "files", loc.path }))
end
local function raw(loc, argv) return assert(fs.run(loc, argv)) end
local function mode(loc)
  local bits = raw(loc, { "sh", "-ec", [[
    if stat -c %a / >/dev/null 2>&1; then stat -c %a "$1"; else stat -f %Op "$1"; fi
  ]], "files", loc.path })
  return string.format("%o", tonumber(bits, 8) % 4096)
end

local function permissions_and_links(at)
  local file, dir, link = at("mode file '\n"), at("mode dir"), at("exact link")
  bytes(file, "keep")
  success(ops.mkdir(dir))
  local child = at("mode dir/child")
  bytes(child, "child")
  success(ops.chmod(child, "600"))
  success(ops.chmod(file, "000")); assert(mode(file) == "0")
  success(ops.chmod(file, "0640")); assert(mode(file) == "640")
  success(ops.chmod(dir, "1750")); assert(mode(dir) == "1750")
  success(ops.chmod(dir, "700")); assert(mode(dir) == "700")
  assert(mode(child) == "600")
  local locked, neighbor = at("lock[ab]"), at("locka")
  success(ops.mkdir(locked)); success(ops.mkdir(neighbor))
  success(ops.chmod(neighbor, "711"))
  success(ops.chmod(locked, "000")); assert(mode(locked) == "0")
  success(ops.chmod(locked, "750")); assert(mode(locked) == "750")
  assert(mode(neighbor) == "711")
  for _, invalid in ipairs({ 644, "64", "788", "00644", "u+x", "644\n" }) do
    refused(ops.chmod(file, invalid))
  end
  assert(mode(file) == "640")
  success(ops.symlink(file, link)); assert(raw(link, { "readlink", "-n", link.path }) == file.path)
  refused(ops.chmod(link, "777")); assert(mode(file) == "640")
  refused(ops.symlink(dir, link)); refused(ops.symlink(link, file))
  assert(command(file, "cat") == "keep")
  refused(ops.symlink(file, dir)); check_absent(at("mode dir/mode file '\n"))
  local dirlink = at("to directory")
  success(ops.symlink(dir, dirlink)); refused(ops.symlink(file, dirlink))
  refused(ops.chmod(dirlink, "777")); assert(mode(dir) == "700")
  local dangling = at("exact dangling link")
  success(ops.symlink(at("missing"), dangling))
  refused(ops.symlink(file, dangling)); refused(ops.chmod(dangling, "644"))
  check_absent(at("missing"))

  local before = fs.backend_run
  local raced = at("racing directory")
  local inserted = false
  fs.backend_run = function(loc, args, opts)
    if not inserted and args[1] == "op" and args[2] == "symlink" then
      inserted = true
      raw(raced, { "mkdir", raced.path })
    end
    return before(loc, args, opts)
  end
  refused(ops.symlink(file, raced))
  fs.backend_run = before
  assert(inserted and raw(raced, { "find", raced.path, "!", "-path", raced.path, "-print" }) == "")
end

local function test()
  local here, a, b = fixture(nil), fixture(first), fixture(second)
  permissions_and_links(here)
  permissions_and_links(a)
  refused(ops.symlink(here("mode file '\n"), a("cross host")))
  refused(ops.symlink(a("mode dir"), b("between hosts")))
  check_absent(a("cross host")); check_absent(b("between hosts"))
  local tree = here("source [*]'tree")
  local unusual = "- $*'\nbytes"
  local data = string.rep("\0\255\128hello\r\n", 32768)
  success(ops.mkdir(tree))
  success(ops.mkdir(here("source [*]'tree/empty")))
  local leaf = here("source [*]'tree/" .. unusual)
  bytes(leaf, data)
  bytes(here("source [*]'tree/._ordinary"), "literal file")
  local target = here("source [*]'tree/link")
  raw(target, { "ln", "-s", "./" .. unusual, target.path })
  local dangling = here("source [*]'tree/dangling")
  raw(dangling, { "ln", "-s", "missing\n\n", dangling.path })
  -- Simulate cancellation while the local tar pipeline is active. Its staged
  -- result must be discarded instead of being published after the command exits.
  local progress, staging = {}, nil
  function progress.exec(argv, options)
    local result, err = rex.exec(argv, options)
    if argv[5] == "copy-local" then
      staging = argv[#argv]:match("^(.*)/incoming$")
      progress.cancelled = true
    end
    return result, err
  end
  local cancelled = here("cancelled")
  local ok, err = ops.copy(tree, cancelled, progress)
  assert(not ok and err == "Cancelled" and staging, err)
  check_absent(cancelled)
  check_absent({ path = staging })
  assert(raw(leaf, { "cat", leaf.path }) == data)

  local routes = { here("local copy"), a("upload"), a("same host"), b("two endpoints"), here("download") }
  local last = tree
  for _, dst in ipairs(routes) do
    success(ops.copy(last, dst))
    assert(raw(dst, { "cat", dst.path .. "/" .. unusual }) == data)
    assert(raw(dst, { "cat", dst.path .. "/._ordinary" }) == "literal file")
    assert(raw(dst, { "readlink", "-n", dst.path .. "/link" }) == "./" .. unusual)
    local actual = raw(dst, { "readlink", "-n", dst.path .. "/dangling" })
    assert(actual == "missing\n\n", ("%q -> %q"):format(dst.path, actual))
    raw(dst, { "test", "-d", dst.path .. "/empty" })
    refused(ops.copy(last, dst))
    last = dst
  end
  local from = a("same host")
  local renamed = a("new name")
  success(ops.move(from, renamed)); check_absent(from)
  local moved = b("moved tree")
  success(ops.move(renamed, moved)); check_absent(renamed)
  assert(raw(moved, { "cat", moved.path .. "/" .. unusual }) == data)
  local link = b("renamed dangling")
  success(ops.move(b("moved tree/dangling"), link))
  success(ops.move(link, here("dangling download"))); check_absent(link)
  assert(raw(here("dangling download"), { "readlink", "-n", here("dangling download").path }) == "missing\n\n")
  success(ops.move(target, a("link upload"))); check_absent(target)
  assert(raw(a("link upload"), { "readlink", "-n", a("link upload").path }) == "./" .. unusual)

  local textfile = here("new file")
  success(ops.touch(textfile))
  assert(command(textfile, "cat") == "")
  bytes(textfile, "keep")
  refused(ops.touch(textfile)); refused(ops.mkdir(textfile)); refused(ops.move(tree, textfile))
  assert(command(textfile, "cat") == "keep")
  local symlink = here("directory link")
  raw(symlink, { "ln", "-s", tree.path, symlink.path })
  refused(ops.copy(tree, here("directory link/recursive")))
  refused(ops.move(tree, here("source [*]'tree/empty/recursive")))
  refused(ops.copy(tree, symlink)); refused(ops.copy(tree, dangling))
  success(ops.remove(symlink)); check_absent(symlink)
  assert(command(leaf, "cat") == data)
  for _, bad in ipairs({ "/", "////", "/tmp/..", "" }) do
    refused(ops.remove({ path = bad })); refused(ops.copy({ path = bad }, here("invalid")))
  end
  local pipe = here("source [*]'tree/fifo")
  raw(pipe, { "mkfifo", pipe.path })
  refused(ops.copy(tree, a("special"))); check_absent(a("special"))
  refused(ops.move(tree, a("special"))); check_absent(a("special"))
  local renamed_pipe = here("renamed fifo")
  success(ops.move(pipe, renamed_pipe)); check_absent(pipe)
  raw(renamed_pipe, { "test", "-p", renamed_pipe.path })
  success(ops.remove(renamed_pipe)); check_absent(renamed_pipe)
  raw(pipe, { "mkfifo", pipe.path })
  local sock = here("socket")
  raw(sock, { "perl", "-MSocket", "-e",
    'my $s; socket($s, AF_UNIX, SOCK_STREAM, 0) && bind($s, sockaddr_un($ARGV[0])) or die $!', sock.path })
  local socket_in_tree = here("source [*]'tree/socket")
  success(ops.move(sock, socket_in_tree)); check_absent(sock)
  raw(socket_in_tree, { "test", "-S", socket_in_tree.path })
  success(ops.move(tree, here("renamed special tree"))); check_absent(tree)
  success(ops.remove(here("renamed special tree"))); check_absent(here("renamed special tree"))

  -- Model the mountinfo visible to the command's namespace, including a
  -- same-device bind mount and escaped pathname bytes. No mount privilege.
  local guarded = here("mount guard\\\t\n")
  local mtab = here("mountinfo")
  success(ops.mkdir(guarded))
  raw(guarded, { "touch", guarded.path .. "/keep", guarded.path .. "/mounted-file" })
  local physical = raw(guarded, { "sh", "-ec", 'cd -P "$1"; printf %s "$PWD"', "files", guarded.path })
  local mount_path = (physical .. "/mounted-file"):gsub("\\", "\\134"):gsub(" ", "\\040")
    :gsub("\t", "\\011"):gsub("\n", "\\012")
  local record = "12 1 0:1 / " .. mount_path .. " rw - tmpfs tmpfs rw\n"
  bytes(mtab, record)
  local run_before = fs.backend_run
  local simulate_late_mount = false
  fs.backend_run = function(loc, args, opts)
    if not loc.host and args[1] == "op" then
      if simulate_late_mount and args[2] == "detach" then bytes(mtab, record) end
      local seam = { "op", "--mountinfo=" .. mtab.path }
      for i = 2, #args do seam[#seam + 1] = args[i] end
      args = seam
    end
    return run_before(loc, args, opts)
  end
  local removed, mount_err = ops.remove(guarded)
  assert(not removed and mount_err:find("mount point", 1, true), mount_err)
  raw(guarded, { "test", "-f", guarded.path .. "/keep" })
  bytes(mtab, "")
  simulate_late_mount = true
  local moved_mount, late_err = ops.move(guarded, a("mounted move"))
  fs.backend_run = run_before
  assert(not moved_mount and late_err:find("mount point", 1, true), late_err)
  raw(guarded, { "test", "-f", guarded.path .. "/keep" })
  check_absent(a("mounted move"))

  -- Poison the environment independently at both endpoints. GNU tar would
  -- silently omit this file during packing or unpacking.
  local command_before = fs.command
  local tar_tree = a("tar options")
  success(ops.mkdir(tar_tree))
  bytes(a("tar options/must-keep"), "payload")
  fs.command = function(loc, argv, interactive)
    local inherited = { "env", "TAR_OPTIONS=--exclude=must-keep" }
    for _, word in ipairs(argv) do inherited[#inherited + 1] = word end
    return command_before(loc, inherited, interactive)
  end
  success(ops.copy(tar_tree, b("tar copy")))
  assert(command(b("tar copy/must-keep"), "cat") == "payload")
  success(ops.move(b("tar copy"), a("tar move")))
  fs.command = command_before
  assert(command(a("tar move/must-keep"), "cat") == "payload")
  check_absent(b("tar copy"))

  -- Fail the producer after sending a complete archive. A successful tar
  -- reader must not publish the payload or authorize removal of the source.
  local function packs(argv)
    for _, word in ipairs(argv) do if word == "tar-pack" then return true end end
  end
  fs.command = function(loc, argv, interactive)
    if loc.host == first and packs(argv) then
      local wrapped = { "sh", "-c", '"$@"; exit 9', "files" }
      for _, word in ipairs(argv) do wrapped[#wrapped + 1] = word end
      return command_before(loc, wrapped, interactive)
    end
    return command_before(loc, argv, interactive)
  end
  refused(ops.move(a("upload"), b("interrupted")))
  fs.command = command_before
  check_absent(b("interrupted"))
  assert(raw(a("upload"), { "cat", a("upload").path .. "/" .. unusual }) == data)

  -- Interpose a real conflicting entry after transfer, at publication time.
  local original_run = fs.backend_run
  local race = b("race winner")
  local raced = false
  fs.backend_run = function(loc, argv, opts)
    if not raced and argv[1] == "op" and argv[2] == "publish" then
      raced = true
      raw(race, { "mkdir", race.path })
      bytes({ host = race.host, path = race.path .. "/winner" }, "winner")
    end
    return original_run(loc, argv, opts)
  end
  refused(ops.copy(a("upload"), race))
  fs.backend_run = original_run
  assert(raced and raw(race, { "cat", race.path .. "/winner" }) == "winner")
  check_absent({ host = race.host, path = race.path .. "/" .. unusual })

  -- Interrupt a cross-host Move after detach, with the original already
  -- outside its old path. Cancellation must not block restoration or cleanup.
  do
    local original, sink = a("cancel move"), b("never published")
    bytes(original, "still here")
    local work, held, stage = { exec = rex.exec }, nil, nil
    fs.backend_run = function(loc, argv, options, exec)
      local value, err = original_run(loc, argv, options, exec)
      if argv[2] == "detach" and value then
        held = argv[4]:match("^(.*)/[^/]+$")
        work.cancelled = true
      elseif argv[2] == "temp" and loc.host == second and value then
        stage = loc.parent .. "/" .. value:gsub("\n$", "")
      end
      return value, err
    end
    local ok, err = ops.move(original, sink, work)
    fs.backend_run = original_run
    assert(not ok and err == "Cancelled" and held and stage, err)
    assert(command(original, "cat") == "still here")
    check_absent(sink)
    check_absent({ host = first, path = held })
    check_absent({ host = second, path = stage })
  end

  -- Mutate in place after copying. Roll back the source without publishing.
  local changed = a("changed during move")
  bytes(changed, "before")
  local altered = false
  fs.backend_run = function(loc, argv, opts)
    if not altered and argv[1] == "op" and argv[2] == "detach" then
      altered = true
      bytes(changed, "after")
    end
    return original_run(loc, argv, opts)
  end
  local snapshot = b("snapshot")
  refused(ops.move(changed, snapshot))
  fs.backend_run = original_run
  assert(altered and command(changed, "cat") == "after")
  check_absent(snapshot)

  -- Create a new entry at the old source name after the original is detached.
  -- Only the original belongs to this move.
  local replaced = false
  fs.backend_run = function(loc, argv, opts)
    if not replaced and loc.host == first and argv[1] == "op" and argv[2] == "fingerprint" then
      replaced = true
      bytes(changed, "replacement")
    end
    return original_run(loc, argv, opts)
  end
  success(ops.move(changed, snapshot))
  fs.backend_run = original_run
  assert(replaced and command(changed, "cat") == "replacement" and command(snapshot, "cat") == "after")

  success(ops.remove(b("two endpoints"))); check_absent(b("two endpoints"))
  for _, dir in ipairs(dirs) do
    assert(raw(dir, { "find", dir.path, "-name", ".rex-files.*", "-print", "-quit" }) == "")
  end
end

local ok, err = xpcall(test, debug.traceback)
for _, dir in ipairs(dirs) do
  assert(fs.run(dir, { "find", dir.path, "-depth", "-delete" }))
end
assert(ok, err)
return { result = "passed", transport = real_ssh and "OpenSSH" or "local SSH command boundaries" }
