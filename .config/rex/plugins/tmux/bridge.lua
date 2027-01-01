-- Rex owns the local terminal. tmux owns the remote PTY and its lifetime.
local ui = ...
local M = {}
local quote = ui.host.quote
local G = ui.glyphs -- every symbol comes from the toolkit's table, never as a character in a string
M.glyphs = G

-- SSH-only machines need no entry in Rex's synced server list.
function M.local_hosts(decode)
  local base = os.getenv("XDG_CONFIG_HOME") or (os.getenv("HOME") .. "/.config")
  local file, err, code = io.open(base .. "/rex/tmux-hosts.json", "r")
  if not file then
    if code == 2 or (err or ""):lower():find("no such file", 1, true) then return {} end
    return {}, err
  end
  local data = file:read("*a")
  file:close()
  local ok, hosts = pcall(decode, data)
  if not ok or type(hosts) ~= "table" then return {}, "Invalid tmux-hosts.json" end
  for label, addr in pairs(hosts) do
    if type(label) ~= "string" or not label:find("%S") or not ui.host.destination(addr) then
      return {}, "Expected a label and SSH address in tmux-hosts.json"
    end
  end
  return hosts
end

function M.hosts(inventory, local_hosts)
  local items, seen = {}, {}
  local function add(label, addr)
    if addr and ui.host.destination(addr) and not seen[addr] then
      seen[addr] = true
      items[#items + 1] = { id = addr, label = label or addr }
    end
  end
  for label, addr in pairs(local_hosts or {}) do add(label, addr) end
  for _, host in ipairs(inventory.hosts or {}) do
    for _, url in ipairs(host.endpoints or {}) do
      add(host.label, url:match("^ssh://([^/]+)/?$"))
    end
  end
  table.sort(items, function(a, b) return a.label < b.label end)
  return items
end

function M.inventory()
  local inventory, err = rex.call("hosts.list", {})
  local extra, problem = M.local_hosts(rex.json.decode)
  return M.hosts(inventory or {}, extra), problem or err
end

local function ssh(addr, cmd, interactive)
  local dest, port = ui.host.destination(addr)
  assert(dest, "Expected an SSH host or user@host[:port]")
  local opts = { "-oStrictHostKeyChecking=yes", "-oServerAliveInterval=10", "-oServerAliveCountMax=3",
    "-oForwardAgent=no" }
  if interactive then
    -- A shared SSH master would own the keepalive policy and reconnect timing.
    opts[#opts + 1] = "-S"
    opts[#opts + 1] = "none"
    opts[#opts + 1] = "-oBatchMode=yes"
    opts[#opts + 1] = "-oConnectTimeout=6"
  end
  local where = { ssh = { dest = dest, port = port, argv = opts } }
  local script = [[export PATH="$HOME/.local/bin:/opt/homebrew/bin:$PATH" LC_ALL=C.UTF-8 TERM=xterm-256color
command -v tmux >/dev/null || { echo "Install tmux on this host" >&2; exit 127; }
]] .. cmd
  return assert(ui.host.command(where, { "sh", "-c", script }, { interactive = interactive, mux = false }))
end

-- IDs are local to a tmux server. Include its PID so a stale selection
-- won't silently attach to a newly started server's first pane.
local format = "#{pid}/#{session_id}:#{window_id}.#{pane_id}\t#{window_index}.#{pane_index}\t"
  .. "#{session_attached} #{window_active} #{pane_active} #{pane_width}x#{pane_height}\t#{pane_current_command}\t#{session_name}"
function M.list(addr)
  return ssh(addr, [[out=$(tmux list-panes -a -F ]] .. quote(format) .. [[ 2>&1) || {
  case "$out" in
    "no server running on "*|"error connecting to "*" (No such file or directory)") exit 0 ;;
    *) printf '%s\n' "$out" >&2; exit 1 ;;
  esac
}
printf '%s\n' "$out"]])
end

function M.parse(output)
  local rows = {}
  for line in output:gmatch("[^\n]+") do
    local id, index, clients, window, active, size, cmd, name =
      line:match("^(%d+/%$%d+:@%d+%.%%%d+)\t(%d+%.%d+)\t(%d+) (%d) (%d) (%d+x%d+)\t([^\t]*)\t(.+)$")
    if id then
      rows[#rows + 1] = { id = id, session_id = id:match("^[^:]+"), session = name, index = index, command = cmd,
        clients = tonumber(clients), active = window == "1" and active == "1", size = size,
        label = name .. "  " .. index, detail = cmd }
    end
  end
  return rows
end

function M.valid_name(name)
  return name:match("^[%w_][%w_-]*$") ~= nil
end

function M.create(addr, name)
  assert(M.valid_name(name), "Use letters, digits or underscores, with hyphens after the first character")
  -- Configure only sessions we create. A failed new-session stops the command
  -- sequence, so even a name collision leaves an existing session alone.
  local session = quote(name)
  local set = [[ \; set-option -t ]] .. session .. " "
  return ssh(addr, "exec tmux new-session -d -P -F " .. quote(format) .. " -s " .. session
    .. set .. "status off" .. set .. "prefix None" .. set .. "prefix2 None" .. set .. "mouse off")
end

local function target(addr, id, command, interactive)
  -- Let tmux resolve the current window and pane at attach time.
  local session = interactive and id:match("^%d+/(%$%d+)$")
  if session then
    local check = 'p=' .. quote(session) .. [[; [ "$(tmux display-message -p -t "$p:" '#{pid}/#{session_id}')" = ]] ..
      quote(id) .. [[ ] || { echo 'Session changed. Refresh the list.' >&2; exit 1; }
]]
    return ssh(addr, check .. command, true)
  end
  local pane = id:match("^%d+/(%$%d+:@%d+%.%%%d+)$")
  assert(pane, "Use the pane ID returned by tmux_list")
  local check = 'p=' .. quote(pane) .. [[; [ "$(tmux display-message -p -t "$p" '#{pid}/#{session_id}:#{window_id}.#{pane_id}')" = ]] ..
    quote(id) .. [[ ] || { echo 'Pane changed. Refresh the list.' >&2; exit 1; }
]]
  return ssh(addr, check .. command, interactive)
end

function M.capture(addr, id)
  return target(addr, id, 'exec tmux capture-pane -p -J -t "$p"')
end

function M.send(addr, id, text, enter)
  assert(#text > 0 and not text:find("%c"), "Send a single line of plain text")
  -- tmux parses a trailing semicolon as a command separator even with -l.
  local literal = text:gsub(";$", "\\;")
  return target(addr, id, [[line=$(cat) || exit 1
[ -n "$line" ] || exit 1
exec tmux send-keys -t "$p" -l -- "$line"]] ..
    (enter and [[ \; send-keys -t "$p" Enter]] or "")), literal
end

-- Retry only a lost SSH transport. Detach, shell exit and tmux errors stop.
-- No commands or keystrokes are ever part of this retry loop.
local retry = [[
delay=1
while :; do
  "$@"
  rc=$?
  [ "$rc" -eq 255 ] || exit "$rc"
  printf '\r\nSSH disconnected. Retrying in %ss (Ctrl+C to stop)…\r\n' "$delay"
  sleep "$delay" || exit
  [ "$delay" -ge 16 ] || delay=$((delay * 2))
done]]
function M.attach(addr, id)
  local cmd = { "sh", "-c", retry, "rex-tmux" }
  for _, arg in ipairs(target(addr, id, 'exec tmux attach-session -t "$p"', true)) do
    cmd[#cmd + 1] = arg
  end
  return cmd
end

function M.title(label, session)
  return ui.fit_head(ui.display(label), 48) + G.sep + ui.fit_head(ui.display(session), 72)
end

function M.open_tab(addr, label, session, id)
  local title = M.title(label, session)
  return rex.session.new_window{
    window_label = title, focus = true,
    layout = { block = { label = G.desktop_pc + title, flavor = "com.superlogical.terminal.shell",
      options = { command = M.attach(addr, id) } } },
  }
end

function M.output(result, err)
  if result and result.ok then return result.stdout end
  local message = err or (result and result.stderr) or ""
  return nil, message:match("([^\r\n]+)[\r\n]*$") or "SSH request failed"
end

function M.run(argv, input)
  local result, err = rex.exec(argv, { timeout = 12, stdin = input or "" })
  local text, failure = M.output(result, err)
  if not text then error(failure, 0) end
  return text
end

return M
