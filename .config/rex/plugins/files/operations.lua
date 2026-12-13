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

local function shell(script, ...)
  return { "sh", "-ec", script, "files", ... }
end

local function quote_argv(argv)
  local words = {}
  for i, arg in ipairs(argv) do words[i] = "'" .. arg:gsub("'", "'\\''") .. "'" end
  return table.concat(words, " ")
end

local present = [[
exists() { [ -L "$1" ] || [ -e "$1" ]; }
]]
local device = [[
if stat -c '%d' / >/dev/null 2>&1; then
  style=-c
else
  style=-f
fi
dev() { stat "$style" '%d' "$1"; }
identity() { stat "$style" '%d:%i' "$1"; }
]]
local volume_check = [[
check_volume() (
  cd -P "$2"
  # Linux bind mounts may share the enclosing filesystem's device number.
  # mountinfo includes both file and directory mounts in this namespace.
  if [ -r /proc/self/mountinfo ]; then
    MOUNT_TREE=${PWD%/}/${1##*/} LC_ALL=C awk '
      {
        path=$5
        gsub(/\\040/, " ", path); gsub(/\\011/, "\t", path)
        gsub(/\\012/, "\n", path); gsub(/\\134/, sprintf("%c", 92), path)
        root=ENVIRON["MOUNT_TREE"]
        if (path == root || index(path, root "/") == 1) {
          print "Tree contains a mount point" > "/dev/stderr"; exit 1
        }
      }
    ' /proc/self/mountinfo
    return $?
  fi
  root_dev=$(dev "$2/.")
  [ "$(dev "$1")" = "$root_dev" ] || { echo 'Refusing a mount point' >&2; return 1; }
  find -P "$1" -xdev -exec sh -ec '
    style=$1 root_dev=$2; shift 2
    devices=$(stat "$style" "%d" "$@")
    for device in $devices; do
      [ "$device" = "$root_dev" ] || { echo "Tree contains a mount point" >&2; exit 1; }
    done
  ' files "$style" "$root_dev" {} +
)
]]
-- A random destination directory also marks a physical descendant reached
-- through a symlinked parent, a second SSH alias, or a shared mount.
local inspect = present .. device .. [[
p=$1
exists "$p" || { echo 'Source no longer exists' >&2; exit 1; }
if [ ! -L "$p" ] && [ "$p" -ef / ]; then echo 'Refusing filesystem root' >&2; exit 1; fi
]]
local transfer_source = [[
bad=$(find -P "$p" -name "$2" -print -quit)
[ -z "$bad" ] || { echo 'Source contains the destination directory' >&2; exit 1; }
identity "$p"
]]
local copy_types = [[
bad=$(find -P "$1" ! -type f ! -type d ! -type l -print -quit)
[ -z "$bad" ] || { echo 'Cannot transfer a special file' >&2; exit 1; }
]]
-- Use pax attributes on macOS so a real ._name remains a file on both
-- platforms. Apple's default AppleDouble reader consumes such entries.
local tar_command = [[
unset TAR_OPTIONS
if [ "$(uname -s)" = Darwin ]; then
  export COPYFILE_DISABLE=1
  if [ "$1" = -cf ]; then exec /usr/bin/tar --no-mac-metadata --xattrs "$@"; fi
  exec /usr/bin/tar "$@" --options '!mac-ext' --no-mac-metadata --xattrs
fi
exec tar "$@"
]]

-- The operand has the final basename and the target is its existing parent.
-- Prefer exclusive hard-link creation; volumes such as exFAT support rename
-- but have no hard links. For directories reserve the name with mkdir.
local publish = [[
publish() {
  payload=$1 parent=$2
  if [ -L "$payload" ] || { [ -e "$payload" ] && [ ! -d "$payload" ]; }; then
    if ln -P "$payload" "$parent/" 2>/dev/null; then return 0; fi
    dest=${parent%/}/${payload##*/}
    if [ -e "$dest" ] || [ -L "$dest" ]; then echo 'Destination already exists' >&2; return 1; fi
    mv -n "$payload" "$parent/" || return 1
    # BSD and GNU mv can report success even when -n skipped an entry.
    if [ -e "$payload" ] || [ -L "$payload" ]; then echo 'Destination already exists' >&2; return 1; fi
  elif [ -d "$payload" ]; then
    dest=${parent%/}/${payload##*/}
    (umask 077 && mkdir "$dest") || return 1
    mv "$payload" "$parent/" || { rmdir "$dest"; return 1; }
  else
    echo 'Missing or unsupported transfer payload' >&2; return 1
  fi
}
]]

-- Hash name, type, permissions, file contents and literal symlink target.
-- find batches its arguments. Only fixed-width hashes enter the line sort.
-- The digest is compared across OSes, so inode numbers and readdir order
-- must not contribute. Keep the final newline of a link target significant.
local hash_batch = [[
set -e
algorithm=$1 style=$2
shift 2
hash() { if [ "$algorithm" = sha256sum ]; then sha256sum; else shasum -a 256; fi; }
for path do
  if [ -L "$path" ]; then
    type=link; data=$(readlink -n "$path" && printf .)
  elif [ -f "$path" ]; then
    type=file; data=$(hash < "$path"); data=${data%% *}
    if [ -s "$path/..namedfork/rsrc" ]; then
      fork=$(hash < "$path/..namedfork/rsrc"); data=$data:${fork%% *}
    fi
  elif [ -d "$path" ]; then
    type=dir; data=
  else
    echo 'File type changed during move' >&2; exit 1
  fi
  # Linux always reports 0777 for a symlink. Its target bytes are portable.
  if [ "$type" = link ]; then mode=
  elif [ "$style" = gnu ]; then mode=$(stat -c '%a' "$path")
  else bits=$(stat -f '%Op' "$path"); mode=$(printf '%o' "$((0$bits & 07777))"); fi
  relative=${path#"$root"}
  printf '%s\0' "$relative" "$type" "$mode" "$data" | hash
done
]]
local fingerprint = [[
set -eo pipefail
export LC_ALL=C
cd "$1"
export root="./$2"
if command -v sha256sum >/dev/null; then algorithm=sha256sum; else algorithm=shasum; fi
if stat -c '%d' / >/dev/null 2>&1; then style=gnu; else style=bsd; fi
find -P "$root" -exec sh -c "$3" files "$algorithm" "$style" {} + | sort | {
  if [ "$algorithm" = sha256sum ]; then sha256sum; else shasum -a 256; fi
}
]]

local function new(fs)
  local function run(loc, argv) return fs.run(loc, argv, timeout) end
  local function display(loc, path) return fs.format({ host = loc.host, path = path }) end

  local function temp(loc, refuse_existing)
    local output, err = run(loc, shell(present .. [[
      cd "$1"
      if [ "$3" = new ] && exists "./$2"; then echo 'Destination already exists' >&2; exit 1; fi
      mktemp -d .rex-files.XXXXXXXXXX
    ]], loc.parent, loc.name, refuse_existing and "new" or "hold"))
    if not output then return nil, err end
    local name = output:match("^(%.rex%-files%.[a-zA-Z0-9]+)\n?$")
    if not name then return nil, "Invalid temporary directory reply" end
    return child(loc.parent, name), name
  end

  local function discard(loc, path)
    -- Extracted directories can be read-only. Only change directory modes in
    -- this private staging tree, never the mode of a hardlinked regular file.
    return run(loc, shell(device .. volume_check .. [[
      check_volume "$1" "$2"
      find -P "$1" -xdev -type d -exec chmod u+rwx '{}' \;
      find -P "$1" -xdev -depth -delete
    ]], path, loc.parent))
  end

  local function clean_result(loc, stage, ok, err)
    local cleaned, cleanup_err = discard(loc, stage)
    if not cleaned then return nil, (err or "Operation completed") .. ". Check " .. display(loc, stage) .. " (" .. cleanup_err .. ")" end
    return ok, err
  end

  local function copy_to_stage(src, dst, stage)
    local supported, err = run(src, shell(copy_types, src.path))
    if not supported then return nil, err end
    local incoming = child(stage, "incoming")
    local prepared
    prepared, err = run(dst, { "mkdir", incoming, child(stage, "out") })
    if not prepared then return nil, err end
    local pack = shell(tar_command, "-cf", "-", "-C", src.parent, "./" .. src.name)
    local unpack = shell(tar_command, "-xkpf", "-", "-C", incoming)
    local runner = dst
    if src.host ~= dst.host then
      -- Both SSH clients run on the local host and use its OpenSSH config.
      -- The archive goes directly between their file descriptors.
      pack, err = fs.command(src, pack, false)
      if not pack then return nil, err end
      unpack, err = fs.command(dst, unpack, false)
      if not unpack then return nil, err end
      runner = { path = "/" }
    end
    local pipeline = quote_argv(pack) .. " | " .. quote_argv(unpack)
    local copied
    copied, err = run(runner, { "bash", "-o", "pipefail", "-c", pipeline })
    if not copied then return nil, err end
    local payload = child(child(stage, "out"), dst.name)
    local extracted = child(incoming, src.name)
    local checked
    checked, err = run(dst, shell(copy_types, extracted)) -- catches a type change during packing
    if not checked then return nil, err end
    local renamed
    renamed, err = run(dst, { "mv", extracted, payload })
    if not renamed then return nil, err end
    return payload
  end

  local function digest(loc, dir, name)
    local output, err = run(loc, { "bash", "-c", fingerprint, "files", dir, name, hash_batch })
    if not output then return nil, err end
    local hash = output:match("^(%x+) %s*%-\n?$")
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
    moved, err = run(src, shell(device .. volume_check .. [[
      id=$(identity "$1"); [ "$id" = "$3" ] || { echo 'Source changed during copy' >&2; exit 1; }
      check_volume "$1" "$4"
      mv "$1" "$2"
    ]], src.path, held, expected, src.parent))
    if not moved then
      local empty = run(src, { "rmdir", hold })
      return nil, err .. (empty and "" or (". Check source at " .. display(src, held)))
    end
    local held_id, failure = run(src, shell(device .. 'identity "$1"', held))
    if held_id and held_id:gsub("\n$", "") == expected then
      local source_hash
      source_hash, failure = digest(src, hold, src.name)
      if source_hash == dest_hash then
        local committed
        committed, failure = run(dst, shell(publish .. 'publish "$1" "$2"', payload, dst.parent))
        if committed then
          local removed, remove_err = discard(src, hold)
          if removed then return true end
          return nil, "Destination verified. Remaining source at " .. display(src, held) .. ": " .. remove_err
        end
      end
    end
    local restored = run(src, shell(publish .. 'publish "$1" "$2"', held, src.parent))
    local why = failure or "Source changed during copy"
    if not restored then return nil, why .. ". Check for the original at " .. display(src, held) end
    return clean_result(src, hold, nil, why .. ". Original restored")
  end

  local function transfer(from, to, move)
    local src, err = entry(from)
    if not src then return nil, err end
    local dst
    dst, err = entry(to)
    if not dst then return nil, err end
    local stage, marker = temp(dst, true)
    if not stage then return nil, marker end
    local id
    local preflight = move and (volume_check .. 'check_volume "$1" "$3"\n') or ""
    id, err = run(src, shell(inspect .. preflight .. transfer_source, src.path, marker, src.parent))
    if not id then return clean_result(dst, stage, nil, err) end
    id = id:gsub("\n$", "")

    if move and src.host == dst.host then
      local same
      same, err = run(src, shell(device .. [[
        a=$(dev "$1"); b=$(dev "$2")
        if [ "$a" = "$b" ]; then echo yes; else echo no; fi
      ]], src.path, stage))
      if not same then return clean_result(dst, stage, nil, err) end
      if same == "yes\n" then
        -- Keep same-volume renames on the original inode. If rollback cannot
        -- reclaim its old name, preserve the original in the private stage.
        local moved, fail = run(dst, shell(publish .. [[
          mkdir "$3/out" "$3/back"
          target=$3/out/$5
          mv "$1" "$target"
          if publish "$target" "$2"; then exit 0; fi
          mv "$target" "$3/back/$4" && publish "$3/back/$4" "$6" || exit 1
          echo restored
        ]], src.path, dst.parent, stage, src.name, dst.name, src.parent))
        if not moved then
          local empty = run(dst, { "rmdir", child(stage, "out"), child(stage, "back"), stage })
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
      committed, err = run(dst, shell(publish .. 'publish "$1" "$2"', payload, dst.parent))
    end
    return clean_result(dst, stage, committed and true or nil, err)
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
    local file_check = [[
      [ -f "$1" ] || [ -L "$1" ] || { echo 'Choose an existing file or symbolic link' >&2; exit 1; }
    ]]
    local snapshot = device .. "snapshot() {\n" .. file_check .. [[
      if [ "$style" = -c ]; then stat -c '%d:%i:%s:%y:%z' "$1"
      else stat -f '%d:%i:%z:%m:%c' "$1"; fi
    }
    ]]
    local before, failure = run(dst, shell(snapshot .. 'snapshot "$1"', dst.path))
    if not before then return nil, failure end
    local source_ok
    source_ok, failure = run(src, shell(file_check, src.path))
    if not source_ok then return nil, failure end
    local stage, marker = temp(dst, false)
    if not stage then return nil, marker end
    if src.name == dst.name then
      -- The same directory can be reached via different SSH aliases or mounts.
      local visible, check_err = run(src, shell('if [ -d "$1" ]; then echo shared; fi', child(src.parent, marker)))
      if not visible or visible == "shared\n" then
        return clean_result(dst, stage, nil, check_err or "Source and destination are the same file")
      end
    end
    local payload
    payload, failure = copy_to_stage(src, dst, stage)
    if not payload then return clean_result(dst, stage, nil, failure) end
    local replaced
    replaced, failure = run(dst, shell(snapshot .. [[
      previous=$1 payload=$2 parent=$3 name=$4
      current=$(snapshot "$parent/$name")
      [ "$current" = "$previous" ] || { echo 'Destination changed during copy' >&2; exit 1; }
      [ -f "$payload" ] || [ -L "$payload" ] || { echo 'Source type changed during copy' >&2; exit 1; }
      mv -f "$payload" "$parent/"
    ]], before:gsub("\n$", ""), payload, dst.parent, dst.name))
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
    output, failure = run(dst, shell(publish .. [[
      : > "$1"
      publish "$1" "$2"
    ]], child(stage, dst.name), dst.parent))
    return clean_result(dst, stage, output and true or nil, failure)
  end

  function ops.chmod(loc, mode)
    local src, err = entry(loc)
    if not src then return nil, err end
    if type(mode) ~= "string" or not mode:match("^[0-7][0-7][0-7][0-7]?$") then
      return nil, "Enter three or four octal digits (0–7)"
    end
    -- Five digits explicitly clear omitted set-ID bits on GNU directories.
    local exact = string.rep("0", 5 - #mode) .. mode
    local output, failure = run(src, shell(inspect .. [[
      [ ! -L "$1" ] || { echo 'Cannot change permissions on a symbolic link' >&2; exit 1; }
      if [ "$(uname -s)" = Darwin ]; then exec /bin/chmod -h "$2" "$1"; fi
      if chmod --help 2>/dev/null | grep -q -- '--no-dereference'; then
        exec chmod --no-dereference "$2" "$1"
      fi
      # Older GNU chmod always follows its pathname. Pin the selected inode
      # before changing it, even if somebody replaces the original name.
      selected=$(identity "$1")
      if [ -d "$1" ]; then
        cd -P "$1" 2>/dev/null || { echo lsetstat; exit 0; }
        [ "$(identity .)" = "$selected" ] || { echo 'Directory changed' >&2; exit 1; }
        exec chmod "$2" .
      fi
      cd "$3"
      hold=$(mktemp -d .rex-files.XXXXXXXXXX 2>/dev/null) || hold=$(mktemp -d)
      trap 'if [ -e "$hold/item" ] || [ -L "$hold/item" ]; then unlink "$hold/item"; fi; rmdir "$hold"' EXIT
      ln -P "$1" "$hold/item" 2>/dev/null || { echo lsetstat; exit 0; }
      [ ! -L "$hold/item" ] && [ "$(identity "$hold/item")" = "$selected" ] ||
        { echo 'File changed before setting permissions' >&2; exit 1; }
      chmod "$2" "$hold/item"
    ]], src.path, exact, src.parent))
    if not output then return nil, failure end
    if output == "lsetstat\n" then
      -- On older GNU systems OpenSSH's lsetstat can change a locked directory
      -- without entering it, or a file on a filesystem without hard links.
      if src.name:find("[\r\n]") then return nil, "Cannot safely set permissions on this entry with the host's chmod" end
      local literal = src.name:gsub('([\\"])', '\\%1')
      local batch = 'chmod -h ' .. mode .. ' "./' .. literal .. '"\n'
      output, failure = run(src, shell([[
        cd "$1"
        [ ! -L "./$2" ] || { echo 'Cannot change permissions on a symbolic link' >&2; exit 1; }
        for server in /usr/lib/openssh/sftp-server /usr/libexec/openssh/sftp-server /usr/lib/ssh/sftp-server; do
          if [ -x "$server" ]; then printf %s "$3" | sftp -D "$server" -b -; exit $?; fi
        done
        echo 'No no-follow chmod or local OpenSSH SFTP server is available for this entry' >&2; exit 1
      ]], src.parent, src.name, batch))
      if not output then return nil, failure end
    end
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
    output, failure = run(dst, shell(publish .. [[
      ln -s "$1" "$2"
      publish "$2" "$3"
    ]], target.path, child(stage, dst.name), dst.parent))
    return clean_result(dst, stage, output and true or nil, failure)
  end

  function ops.remove(loc)
    local src, err = entry(loc)
    if not src then return nil, err end
    local removed, failure = run(src, shell(inspect .. volume_check .. [[
      check_volume "$1" "$2"
      find -P "$1" -xdev -depth -delete
    ]], src.path, src.parent))
    if not removed then return nil, failure end
    return true
  end

  return ops
end

return { new = new }
