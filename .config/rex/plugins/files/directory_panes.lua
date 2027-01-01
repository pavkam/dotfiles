-- Directory panes advertise their current location under their native Rex block
-- ID. Resolve membership and labels against Rex before offering a destination.
local M = {}

local launch = [[
set -eu
umask 077
root=${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/rex-files-panes-$(id -u)
mkdir -m 700 "$root" 2>/dev/null || { [ -d "$root" ] && [ ! -L "$root" ] && [ -O "$root" ]; }
chmod 700 "$root"
clean() {
  rm -f "$1/state" "$1/owner" "$1/.writing" "$1/.pending" "$1"/event-*
  rmdir "$1" 2>/dev/null || :
}
# A server killed without delivering HUP may leave a dead viewer's records.
for file in "$root"/*/owner; do
  [ -f "$file" ] || continue
  read -r owner < "$file" || continue
  case "$owner" in ''|*[!0-9]*) continue;; esac
  if ! kill -0 "$owner" 2>/dev/null; then clean "${file%/owner}"; fi
done
case "$REX_BLOCK" in block:*) ;; *) echo 'Files needs a Rex block' >&2; exit 1;; esac
id=${REX_BLOCK#block:}
case "$id" in ''|*[!0-9a-fA-F-]*) exit 1;; esac
[ "${#id}" -eq 36 ]
dir="$root/$id"
mkdir "$dir"
trap 'clean "$dir"' EXIT
trap 'exit 1' HUP INT TERM
printf '%s\n' "$$" > "$dir/owner"
export REX_FILES_PANES="$root"
"$@"
]]

function M.command(argv)
  local command = { "sh", "-c", launch, "rex-files" }
  for _, word in ipairs(argv) do command[#command + 1] = word end
  return command
end

local function read(path)
  local file = io.open(path, "rb")
  if not file then return nil end
  local text = file:read("*a")
  file:close()
  return text
end

local function write(tmp, path, text)
  local file, err = io.open(tmp, "wb")
  if not file then return nil, err end
  local ok, failure = file:write(text)
  local closed, close_err = file:close()
  if not ok or not closed then os.remove(tmp); return nil, failure or close_err end
  local moved, move_err = os.rename(tmp, path)
  if not moved then os.remove(tmp) end
  return moved, move_err
end

local function uuid(id)
  if type(id) ~= "string" then return nil end
  local value = id:match("^block:([%x%-]+)$")
  if value and #value == 36 then return value end
end

function M.new(host, fs, ui, open)
  local root = os.getenv("REX_FILES_PANES")
  local me = uuid(host.block_id)
  local G = ui.glyphs
  local base_label = G.folder_closed + "Files"
  local panes = { id = host.block_id, label = base_label, open = open }
  if not root or not me then
    -- A viewer run directly from a shell can still open managed native panes.
    panes.list = function() return {} end
    panes.publish = function() return true end
    panes.relabel = function() end
    panes.waiting = function() return false end
    panes.get = function() return nil, "This directory is outside a managed Files pane" end
    panes.focus, panes.notify = panes.get, panes.get
    return panes
  end
  local own = root .. "/" .. me
  local tmp = own .. "/.writing"
  local seq = 0
  -- A label that this pane has given itself, also before a reload. Any other one
  -- is the user's.
  local own_label = { start = base_label + G.sep + "", finish = " " .. G.sep + me:sub(-8) }
  function own_label.is(label)
    return label == base_label or label:sub(1, #own_label.start) == own_label.start
      and label:sub(-#own_label.finish) == own_label.finish
  end
  local unavailable = "This Files pane is no longer available"

  -- exec: that of the read or write that asks, to wait in the background. The
  -- blocking way is for the start of a viewer, before it has drawn anything.
  local function command(exec, argv)
    local result, err = (exec or host.exec)(argv, { timeout = 8, stdin = "" })
    if result and result.ok then return result.stdout end
    return nil, err or (result and result.stderr:match("%S[^\r\n]*")) or "Could not read Rex panes"
  end
  local function call(exec, method, args)
    if not exec then return host.call(method, args or {}) end
    local data, err = command(exec, { "rex", "--autostart=false", "--timeout", "5s", "api", "call", method,
      args and host.json.encode(args) })
    if not data then return nil, err end
    local ok, reply = pcall(host.json.decode, data)
    if not ok or type(reply) ~= "table" then return nil, "Could not read Rex panes" end
    return reply
  end

  -- Resolve the complete set in one request. A block keeps its ID when renamed
  -- or moved to another tab/session, so never persist its placement.
  local function resolve(ids, exec, names)
    if #ids == 0 then return {} end
    local response, err = call(exec, "target.resolve", { kinds = { "block" }, queries = ids })
    if not response then return nil, err end
    -- Session names tell otherwise identical panes apart in the pickers.
    local session_names = {}
    local listing = names and call(exec, "session.list")
    for _, session in ipairs(listing and listing.sessions or {}) do
      session_names[session.session_id] = session.label
    end
    local items = {}
    for _, row in ipairs(response.results or {}) do
      local block = row.target
      if row.status == "resolved" and block and block.window_id and block.block_id == row.query then
        local raw = read(root .. "/" .. uuid(block.block_id) .. "/state")
        local saved = raw and host.json.decode(raw)
        local loc = saved and fs.parse(saved.address)
        if loc then
          items[#items + 1] = { id = block.block_id, label = block.label, loc = loc, session_id = block.session_id,
            window_id = block.window_id, marks = saved.marks or 0, work_block = saved.work_block,
            session_name = session_names[block.session_id] }
        end
      end
    end
    return items
  end

  -- Returns the pane, or nil, a reason, and true if Rex says that it is gone.
  function panes.get(id, exec)
    if not uuid(id) then return nil, unavailable end
    local items, err = resolve({ id }, exec)
    if items and items[1] then return items[1] end
    return nil, err or unavailable, not err
  end

  -- The other panes, and after nil this one. names adds the name of each one's
  -- session, for a picker.
  function panes.list(exec, names)
    local found, err = command(exec, { "ls", "-1", root })
    if not found then return nil, err end
    local ids = {}
    for key in found:gmatch("[^\n]+") do
      local id = "block:" .. key
      if uuid(id) then ids[#ids + 1] = id end
    end
    local items, problem = resolve(ids, exec, names)
    if not items then return nil, problem end
    local others, asking = {}, nil
    for _, item in ipairs(items) do
      if item.id == host.block_id then asking = item else others[#others + 1] = item end
    end
    return others, nil, asking
  end

  local function state(loc, marks)
    local address, err = fs.format(loc)
    if not address then return nil, err end
    local saved = assert(host.json.encode{ address = address, marks = marks, work_block = host.args.work_block })
    return write(tmp, own .. "/state", saved)
  end
  -- Written at once, because another pane can ask right away.
  panes.set_marks = state
  function panes.publish(loc) return state(loc, 0) end

  -- Names the pane after its folder, unless the user has named it. A later
  -- folder can cancel this at any point. The look in the background shows that
  -- Rex answers. Then the label is checked again and set without a wait between.
  function panes.relabel(loc, exec)
    local label = own_label.start .. ui.fit_head(ui.display(loc.path:match("[^/]+$") or "/"), 32) .. own_label.finish
    if not panes.get(host.block_id, exec) then return end
    local block = panes.get(host.block_id)
    if not block then return end
    if not own_label.is(block.label or "") then
      panes.label = block.label
      return
    end
    panes.label = label
    if label ~= block.label then
      host.call("session.set_block_label", { session_id = block.session_id, block_id = host.block_id, label = label })
    end
  end

  function panes.focus(id, exec)
    local item, err = panes.get(id, exec)
    if not item then return nil, err end
    if item.session_id == host.session_id then
      local ok, failure = ui.focus_pane(host, id)
      return ok and true or nil, failure
    end
    local result, failure = command(exec, { "rex", "focus", "-s", item.session_id, id })
    return result and true or nil, failure
  end

  -- Tells a pane that list or get has just found.
  function panes.notify(id, kind, from, to, marks)
    if not uuid(id) then return nil, unavailable end
    local source, dest = fs.format(from), fs.format(to)
    if not source or not dest or (kind ~= "compare" and kind ~= "refresh") then
      return nil, "Invalid directory update"
    end
    local dir = root .. "/" .. uuid(id)
    seq = seq + 1
    local name = ("event-%012d-%s-%012d"):format(os.time(), me, seq)
    local event = assert(host.json.encode{ kind = kind, marks = marks, from = source, to = dest,
      source_id = host.block_id })
    if not write(tmp, dir .. "/" .. name, event) then return nil, unavailable end
    local flag, flag_err = io.open(dir .. "/.pending", "a")
    if not flag then return nil, flag_err end
    return flag:close()
  end

  -- Events of other panes. A file stays until its event has been taken over, so
  -- a read that fails or is cancelled, and a viewer that reloads, lose nothing.
  local signals, listed, retry = 1, 0, 0

  -- Whether events may be there. Cheap enough for every tick.
  function panes.waiting()
    if os.remove(own .. "/.pending") then signals, retry = signals + 1, 0 end
    return signals ~= listed and os.time() >= retry
  end

  -- The events in the order they came, oldest first. Call done(event) once it was
  -- handled, or later() to get the ones that are left again, if need be after a pause.
  function panes.events(exec)
    local seen = signals
    local found, err = command(exec, { "ls", "-1", own })
    if not found then
      retry = os.time() + 2
      return nil, err
    end
    listed = seen
    local names, events = {}, {}
    for name in found:gmatch("[^\n]+") do
      if name:match("^event%-%d+%-%x[%x%-]+$") then names[#names + 1] = name end
    end
    table.sort(names)
    for _, name in ipairs(names) do
      local path = own .. "/" .. name
      local data = read(path)
      local ok, e = pcall(host.json.decode, data or "")
      local from, to
      if ok and type(e) == "table" and uuid(e.source_id) and (e.kind == "compare" or e.kind == "refresh") then
        from, to = fs.parse(e.from), fs.parse(e.to)
      end
      if from and to then
        events[#events + 1] = { source_id = e.source_id, kind = e.kind, marks = e.marks, from = from, to = to,
          path = path }
      else
        os.remove(path)
      end
    end
    return events
  end
  function panes.done(event) os.remove(event.path) end
  function panes.later(pause) signals, retry = signals + 1, pause and os.time() + 2 or 0 end
  return panes
end

return M
