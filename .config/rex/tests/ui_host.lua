-- ui.host: parsing and where() with a fake Rex host. Runs under Rex, Lua 5.1+ or LuaJIT.
-- With REX_SSH_RIG_CONFIG set, under rex do, also resolves a live pane: see the end.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
if not ui.host then assert(loadfile(root .. "/lib/ui/host.lua"))(ui) end
local host = ui.host
-- Remote probes run the backend by SHA; a fixed blob keeps this test free of a build.
require("dot.backend").blob = function() return { sha = string.rep("a", 64), b64_path = "/dev/null" } end
local checks = 0
local function eq(actual, expected, context)
  checks = checks + 1
  assert(actual == expected,
    (context or "check") .. " expected " .. tostring(expected) .. ", got " .. tostring(actual))
end
local function words(list) return table.concat(list, " ") end
local function plainline(line) return (line:gsub("\27%[[%d;]*m", "")) end
local function fits(node, w, h)
  local lines = node:draw(w, h, true)
  assert(#lines <= h, "too many rows")
  for _, line in ipairs(lines) do eq(ui.width(plainline(line)), w, plainline(line)) end
end

do -- Files' location.lua loads this file without the toolkit when nobody passes one
  local alone = {}
  assert(loadfile(root .. "/lib/ui/host.lua"))(alone)
  eq(alone.host.destination("me@box:22"), "me@box")
  local fs = dofile(root .. "/plugins/files/location.lua")
  eq(fs.format({ host = "me@box", path = "/srv" }), "ssh://me@box/srv")
end

do -- argv parsing
  local p = host.parse_ssh_argv({ "ssh", "-F", "/tmp/cfg", "-t", "rigbox", "cd /tmp; exec zsh -l" })
  eq(p.dest, "rigbox")
  eq(p.host, "rigbox")
  eq(words(p.argv), "-F /tmp/cfg", "-t and the remote command are dropped")
  eq(words(p.command), "cd /tmp; exec zsh -l")
  eq(p.config, "/tmp/cfg")

  p = host.parse_ssh_argv({ "ssh", "-p2222", "-J", "bastion", "-oUser=deploy", "-o", "Port 9", "-i", "k", "box" })
  eq(p.port, 2222, "-p wins over -o Port")
  eq(p.user, "deploy")
  eq(p.jump, "bastion")
  eq(words(p.argv), "-p 2222 -J bastion -o User=deploy -o Port 9 -i k")

  p = host.parse_ssh_argv({ "ssh", "-qtA", "-L", "8080:localhost:80", "--", "alice@[::1]", "uptime" })
  eq(p.user, "alice")
  eq(p.host, "::1")
  eq(words(p.argv), "-q -A", "forwards and -t are dropped, bundled flags split")
  eq(words(p.command), "uptime")

  p = host.parse_ssh_argv({ "ssh", "bob@devbox", "-p", "2200" })
  eq(p.user, "bob")
  eq(p.port, 2200, "options after the destination")
  eq(words(p.argv), "-p 2200")

  p = host.parse_ssh_argv({ "ssh", "ssh://carol@[fe80::1]:2022" })
  eq(p.user, "carol")
  eq(p.host, "fe80::1")
  eq(p.port, 2022)
  p = host.parse_ssh_argv({ "ssh", "ssh://dave@example.org:23/ignored" })
  eq(p.host, "example.org")
  eq(p.port, 23)

  p = host.parse_ssh_argv({ "ssh", "-l", "erin", "web", "-t", "top" })
  eq(p.user, "erin")
  eq(words(p.command), "top", "OpenSSH reads options after the destination too")
  p = host.parse_ssh_argv({ "ssh", "web", "ls", "-la" })
  eq(words(p.command), "ls -la", "words after the command belong to it")

  eq(host.parse_ssh_argv({ "ssh", "-V" }), nil)
  eq(host.parse_ssh_argv({ "ssh", "-Z", "box" }), nil, "an unknown option is not ssh")
  eq(host.parse_ssh_argv({ "ssh", "-p" }), nil, "a missing option value")
end

do -- ssh -G, OSC 7 and titles
  local config = host.parse_ssh_config("user alex\nhostname 127.0.0.1\nport 2299\nidentityfile ~/.ssh/a\nidentityfile ~/.ssh/b\ncontrolpath none\n")
  eq(config.hostname, "127.0.0.1")
  eq(config.port, "2299")
  eq(config.identityfile, "~/.ssh/a")
  eq(#config.identityfiles, 2)

  local name, path = host.parse_uri("file://aelita/tmp/My%20Dir/%C3%A9")
  eq(name, "aelita")
  eq(path, "/tmp/My Dir/é")
  eq(select(2, host.parse_uri("file:///srv")), "/srv")
  eq(host.parse_uri("http://x/y"), nil)

  local user, box, cwd = host.parse_title("alex@aelita: /tmp")
  eq(user, "alex") eq(box, "aelita") eq(cwd, "/tmp")
  user, box, cwd = host.parse_title("alex@aelita:~/.dotfiles")
  eq(cwd, "~/.dotfiles")
  user, box, cwd = host.parse_title("web-1:/var/log ")
  eq(user, nil) eq(box, "web-1") eq(cwd, "/var/log")
  eq(host.parse_title("vim README.md"), nil)
end

-- A fake Rex host: block methods answer from tables, exec answers ssh -G.
local function fake(state)
  local execs = 0
  local saved = host.read_argv
  host.read_argv = function(_, pid) return state.argv[pid] end
  return {
    block = { call = function(_, method, args)
      assert(args.block_id == "work")
      local value = state[method]
      if type(value) == "function" then return value() end
      return value
    end },
    exec = function(argv)
      if argv[1] == "python3" and argv[3] == "host" then return { ok = true, stdout = state.port_out or "" } end
      if argv[1] == "ssh" and argv[2] ~= "-G" then
        if argv[#argv] == "'hostname'" then return { ok = true, stdout = state.remote_host or "aelita\n" } end
        state.remote_exec = argv
        return { ok = true, stdout = state.session_out or "" }
      end
      execs = execs + 1
      state.last_exec = argv
      return { ok = true, stdout = state.ssh_g or "" }
    end,
    count = function() return execs end,
    restore = function() host.read_argv = saved end,
  }
end

do -- where(): local, ssh with OSC 7, title fallback, wrapper, exit
  local zsh = { pid = 10, name = "zsh" }
  local state = {
    argv = { [20] = { "ssh", "-F", "/rig/ssh_config", "-t", "rigbox" } },
    process = { child = zsh, foreground = zsh, home = "/home/me" },
    pwd = { pwd = "file://aelita/home/me/src", owner = { pid = 10, name = "zsh" } },
    title = { title = "me@aelita:~/src", owner = { pid = 10, name = "zsh" } },
    list_dir = { path = "/home/me/src" },
    ssh_g = "user me\nhostname 127.0.0.1\nport 2299\ncontrolpath /rig/cm-abc\nproxyjump none\n",
  }
  local rex_host = fake(state)
  local w = host.where(rex_host, "work")
  eq(w.kind, "local") eq(w.cwd, "/home/me/src") eq(w.cwd_source, "osc7")
  state.pwd = {}
  eq(host.where(rex_host, "work").cwd_source, "list_dir")
  state.process.foreground = { pid = 10, name = "zsh", cwd = "/home/me/src" }
  eq(host.where(rex_host, "work").cwd_source, "process", "the directory is not listed only to name it")
  state.process.foreground = zsh

  local ssh = { pid = 20, name = "ssh" }
  state.process = { child = zsh, foreground = ssh, ancestors = { zsh } }
  state.pwd = { pwd = "file://aelita/home/me/src", owner = { pid = 10, name = "zsh" } }
  state.title = { title = "me@aelita:/tmp", owner = { pid = 20, name = "ssh" } }
  w = host.where(rex_host, "work")
  eq(w.kind, "ssh") eq(w.label, "rigbox") eq(w.hostname, "127.0.0.1") eq(w.port, 2299)
  eq(w.id, "ssh:me@127.0.0.1:2299")
  eq(w.cwd, "/tmp", "the local shell's pwd is ignored")
  eq(w.cwd_source, "title")
  eq(w.controlpath, "/rig/cm-abc")
  eq(w.jump, nil)
  eq(words(w.ssh.argv), "-F /rig/ssh_config")
  eq(words(state.last_exec), "ssh -G -F /rig/ssh_config -- rigbox")
  eq(rex_host.count(), 1)

  state.pwd = { pwd = "file://aelita/srv/app", owner = { pid = 20, name = "ssh" } }
  local again = host.where(rex_host, "work", w)
  eq(again.cwd, "/srv/app") eq(again.cwd_source, "osc7")
  eq(rex_host.count(), 1, "the previous result and the cache avoid ssh -G")
  eq(host.same(w, again), false)
  eq(host.same(again, host.where(rex_host, "work", again)), true)

  state.title = { title = "", owner = { pid = 20, name = "ssh" } }
  state.pwd = {}
  w = host.where(rex_host, "work")
  eq(w.cwd, nil) eq(w.cwd_source, "home")

  -- sh -c 'ssh …' leads the foreground group; the title owner names the client.
  state.argv[30] = { "ssh", "web" }
  state.process = { child = zsh, foreground = { pid = 29, name = "dash" }, ancestors = { zsh } }
  state.title = { title = "deploy@web: /var/www", owner = { pid = 30, name = "ssh" } }
  state.ssh_g = "user deploy\nhostname web.internal\nport 22\n"
  w = host.where(rex_host, "work")
  eq(w.kind, "ssh") eq(w.label, "web") eq(w.id, "ssh:deploy@web.internal") eq(w.cwd, "/var/www")

  state.argv[40] = { "mosh-client", "-#", "box", "|", "10.0.0.1", "60001" }
  state.process = { child = zsh, foreground = { pid = 40, name = "mosh-client" }, ancestors = { zsh } }
  state.title = { title = "me@box: /", owner = { pid = 40, name = "mosh-client" } }
  w = host.where(rex_host, "work")
  eq(w.kind, "ssh") eq(w.ssh, nil, "mosh cannot be replayed") eq(w.label, "box") eq(w.cwd, "/")

  state.process = { child = zsh, foreground = zsh }
  state.pwd = { pwd = "file://aelita/home/me", owner = { pid = 10, name = "zsh" } }
  eq(host.where(rex_host, "work").kind, "local", "exit returns to local")

  state.process = nil
  eq(host.where(rex_host, "work").kind, "unreachable")
  eq(host.where(rex_host, nil).kind, "unreachable")
  rex_host.restore()
end

do -- quoting, destinations and command shape
  eq(host.quote("a b"), "'a b'")
  eq(host.quote("it's"), [['it'\''s']])
  eq(host.quote(""), "''")
  eq(host.quote("x\0y"), nil, "NUL is rejected")
  local dest, port = host.destination("me@[fe80::1%25eth0]:2200")
  eq(dest, "me@fe80::1%eth0") eq(port, "2200")
  eq(host.destination("-oProxyCommand=x"), nil)
  eq(host.destination("host:99999"), nil)
  eq(host.destination("bad user@host"), nil)

  local saved_rex = rex
  rex = nil -- no exec: no master check or private mux folder
  host.reset()
  eq(words(assert(host.command(nil, { "ls", "-la" }))), "ls -la", "local argv is unchanged")
  eq(words(assert(host.command({ kind = "local" }, { "pwd" }))), "pwd")
  local argv = assert(host.command({ kind = "ssh", ssh = { argv = { "-F", "/rig/cfg" }, dest = "rigbox" } },
    { "cat", "/tmp/my file" }))
  eq(words(argv), "ssh -T -F /rig/cfg -oBatchMode=yes -oConnectTimeout=5 -- rigbox 'cat' '/tmp/my file'")
  argv = assert(host.command({ kind = "ssh", ssh = { dest = "box", port = "2200" } }, { "vim" }, { interactive = true }))
  eq(words(argv), "ssh -tt -p 2200 -- box 'vim'", "interactive allows prompts")
  argv = assert(host.command({ kind = "ssh", ssh = { dest = "box", port = "2200" } }, { "ls" }))
  eq(words(argv), "ssh -T -oBatchMode=yes -oConnectTimeout=5 -p 2200 -- box 'ls'", "the port stays next to the destination")
  eq(select(2, host.command({ kind = "ssh", ssh = { dest = "b" } }, { "a", "b\0" })), "Invalid command argument")
  eq(select(2, host.command(nil, {})), "Missing command")
  eq(select(2, host.command({ kind = "ssh" }, { "true" })), "This connection cannot run commands")

  -- With exec: a live user master wins, otherwise the private mux folder.
  local calls = {}
  rex = { exec = function(cmd)
    calls[#calls + 1] = table.concat(cmd, " ")
    if cmd[1] == "id" then return { ok = true, stdout = "1001\n" } end
    if cmd[1] == "install" then return { ok = true, stdout = "" } end
    return { ok = cmd[#cmd] == "live", code = 255, stdout = "" }
  end }
  host.reset()
  argv = host.command({ kind = "ssh", ssh = { dest = "cold" } }, { "true" })
  assert(words(argv):find("-oControlMaster=auto -oControlPath=", 1, true), "private master")
  assert(words(argv):find("/rex-ssh-1001/%C -oControlPersist=600", 1, true))
  argv = host.command({ kind = "ssh", ssh = { dest = "live" } }, { "true" })
  eq(words(argv):find("ControlPath", 1, true), nil, "the user's live master is reused")
  local before = #calls
  host.command({ kind = "ssh", ssh = { dest = "live" } }, { "true" })
  eq(#calls, before, "master checks are cached")
  eq(words(host.command({ kind = "ssh", ssh = { dest = "cold" } }, { "true" }, { mux = false })):find("Control", 1, true), nil)
  rex = saved_rex
  host.reset()

  eq(host.classify({ ok = true }), nil)
  eq(host.classify({ ok = false, code = 255, stderr = "alex@127.0.0.1: Permission denied (publickey)." }), "auth")
  eq(host.classify({ ok = false, code = 255, stderr = "Host key verification failed." }), "hostkey")
  eq(host.classify({ ok = false, code = 255, stderr = "ssh: connect to host 127.0.0.1 port 1: Connection refused" }), "refused")
  eq(host.classify({ ok = false, code = 255, stderr = "ssh: connect to host x port 22: Connection timed out" }), "timeout")
  eq(host.classify({ ok = false, code = 255, stderr = "ssh: Could not resolve hostname nope: Name or service not known" }), "resolve")
  eq(host.classify({ ok = false, code = 127, stderr = "sh: 1: git: not found" }), "missing-tool")
  eq(host.classify({ ok = false, code = 1, stderr = "No such file" }), nil, "ordinary failures pass through")
  eq(host.classify(nil, "command timed out"), "timeout")
  local cut = { ok = false, code = -1, timed_out = true, stdout = "", stderr = "" }
  eq(host.classify(cut), "timeout", "the way Rex reports it")
  eq(select(2, host.classify(cut)), "The host did not answer in time")
  cut.stderr = "find: /root: Permission denied"
  eq(host.classify(cut), "timeout", "what the command printed before is no reason")
end

do -- layers: sudo, su, containers and nested sessions
  eq(host.parse_sudo({ "sudo", "-i" }), "root")
  eq(host.parse_sudo({ "/usr/bin/sudo", "-u", "deploy", "-s" }), "deploy")
  eq(host.parse_sudo({ "sudo", "-upostgres", "psql" }), "postgres")
  eq(host.parse_sudo({ "su", "-", "alice" }), "alice")
  eq(host.parse_sudo({ "su", "-c", "id" }), "root")
  eq(host.parse_sudo({ "vim" }), nil)
  local c = host.parse_container({ "docker", "exec", "-it", "-u", "app", "-w", "/srv", "web", "bash" })
  eq(c.name, "web") eq(c.user, "app") eq(c.workdir, "/srv") eq(c.engine, "docker")
  c = host.parse_container({ "podman", "--remote", "exec", "-it", "--user=root", "db", "sh" })
  eq(c.name, "db") eq(c.user, "root")
  eq(host.parse_container({ "docker", "run", "-it", "alpine" }), nil, "run is not an exec into a running container")
  eq(host.layer({ "ssh", "-J", "bastion", "inner" }).dest, "inner")
  eq(host.layer({ "ssh", "inner", "uptime" }), nil, "a remote command is not an interactive hop")
  eq(host.layer({ "sudo", "-i" }).user, "root")

  local function record(pid, ppid, argv) return pid .. " " .. ppid .. "\0" .. table.concat(argv, "\0") .. "\0\1" end
  local text = record(30, 20, { "sudo", "-i" }) .. record(31, 30, { "ssh", "inner" }) .. record(10, 1, { "ssh", "-p", "2", "hop" })
  eq(host.parse_session(text).dest, "hop", "the outermost layer wins")
  eq(host.parse_session(""), nil)
  local _, sessions = host.parse_session(text .. "S 2\1")
  eq(sessions, 2)

  local nested = host.apply_layer({ kind = "ssh", label = "rigbox", id = "ssh:me@1.2.3.4", ssh = { dest = "rigbox" } },
    { kind = "ssh", argv = { "-p", "2200" }, dest = "inner", label = "inner" })
  eq(nested.chain, "rigbox › inner") eq(nested.label, "inner") eq(nested.id, "ssh:me@1.2.3.4>ssh:inner")
  local saved_rex = rex
  rex = nil
  host.reset()
  eq(words(assert(host.command(nested, { "ls", "/a b" }))),
    [[ssh -T -oBatchMode=yes -oConnectTimeout=5 -- rigbox 'ssh' '-T' '-p' '2200' '-oBatchMode=yes' '-oConnectTimeout=5' '--' 'inner' ''\''ls'\'' '\''/a b'\''']],
    "a nested hop runs with that hop's own ssh, quoted twice")
  local boxed = host.apply_layer({ kind = "local", id = "local", label = "Local" },
    host.layer({ "podman", "--remote", "exec", "-it", "--user=root", "db", "sh" }))
  eq(boxed.kind, "container") eq(boxed.label, "db")
  eq(words(assert(host.command(boxed, { "ls" }))), "podman exec -i -u root db ls")
  local remote_box = host.apply_layer({ kind = "ssh", label = "h", id = "ssh:h", ssh = { dest = "h" } },
    { kind = "container", engine = "docker", name = "web", label = "web" })
  eq(remote_box.ssh.dest, "h")
  eq(words(assert(host.command(remote_box, { "pwd" }))),
    "ssh -T -oBatchMode=yes -oConnectTimeout=5 -- h 'docker' 'exec' '-i' 'web' 'pwd'")
  rex = saved_rex
  local su = host.apply_layer({ kind = "ssh", user = "me", label = "h", id = "ssh:me@h" }, { kind = "sudo", user = "root" })
  eq(su.user, "root") eq(su.login_user, "me") eq(su.privileged, true) eq(su.id, "ssh:me@h", "reads keep the login identity")
end

do -- where() with layers
  local zsh = { pid = 10, name = "zsh" }
  local state = {
    argv = { [20] = { "ssh", "-F", "/rig/ssh_config", "-t", "rigbox" },
      [50] = { "docker", "exec", "-it", "-w", "/app", "web", "sh" }, [60] = { "sudo", "-u", "deploy", "-i" } },
    process = { child = zsh, foreground = { pid = 50, name = "docker" }, ancestors = { zsh } },
    pwd = { pwd = "file://aelita/home/me", owner = { pid = 10, name = "zsh" } },
    title = { title = "", owner = { pid = 10, name = "zsh" } },
    ssh_g = "user me\nhostname 127.0.0.1\nport 2299\n",
  }
  local rex_host = fake(state)
  local w = host.where(rex_host, "work")
  eq(w.kind, "container") eq(w.label, "web") eq(w.cwd, "/app") eq(w.chain, "Local › web")
  state.process = { child = zsh, foreground = { pid = 60, name = "sudo" }, ancestors = { zsh } }
  w = host.where(rex_host, "work")
  eq(w.kind, "local") eq(w.user, "deploy") eq(w.privileged, true)

  state.process = { child = zsh, foreground = { pid = 20, name = "ssh" }, ancestors = { zsh } }
  state.title = { title = "me@other: /srv", owner = { pid = 20, name = "ssh" } }
  state.port_out = "8080\n"
  state.session_out = "70 65\0ssh\0-p\0022\0inner\0\1"
  w = host.where(rex_host, "work")
  eq(w.chain, "rigbox › inner") eq(w.label, "inner") eq(w.cwd, "/srv")
  assert(state.remote_exec[#state.remote_exec]:find("^'python3' '%-c' "), "the backend boot runs remotely")
  assert(state.remote_exec[#state.remote_exec]:find("'host' 'session' '8080'", 1, true), "the client port reaches the remote probe")
  state.remote_exec = nil
  local again = host.where(rex_host, "work", w)
  eq(again.chain, "rigbox › inner") eq(state.remote_exec, nil, "an unchanged title skips rediscovery")
  state.title = { title = "me@other: /srv/sub", owner = { pid = 20, name = "ssh" } }
  again = host.where(rex_host, "work", again)
  eq(state.remote_exec, nil, "a cd on the same host waits for the discovery interval")
  eq(again.cwd, "/srv/sub")
  state.title = { title = "me@aelita: /tmp", owner = { pid = 20, name = "ssh" } }
  state.session_out = ""
  w = host.where(rex_host, "work", again)
  eq(w.chain, nil, "leaving the nested session drops the layer") eq(w.label, "rigbox")
  state.port_out = "" -- no socket and no master: cannot tell
  state.title = { title = "me@other: /x", owner = { pid = 20, name = "ssh" } }
  w = host.where(rex_host, "work", w)
  eq(w.confidence, "outer") eq(w.chain, "rigbox › ?", "the title names another host")
  state.title = { title = "me@aelita: /y", owner = { pid = 20, name = "ssh" } }
  w = host.where(rex_host, "work", w)
  eq(w.confidence, "outer") eq(w.chain, nil, "the title names the first hop")
  state.port_out = "8080\n"
  state.title = { title = "root@aelita: /root", owner = { pid = 20, name = "ssh" } }
  w = host.where(rex_host, "work", w)
  eq(w.user, "root") eq(w.login_user, "me") eq(w.privileged, true)
  rex_host.restore()
end

do -- badge and follow
  local plain = function(spans) return spans and spans[1][1] or nil end
  local here = { kind = "local", id = "local", label = "Local" }
  local box = { kind = "ssh", id = "ssh:me@1.2.3.4", label = "rigbox" }
  local nested = { kind = "ssh", id = "x", label = "inner", chain = "rigbox › inner" }
  eq(host.label(here), "Local")
  eq(host.label(box, 30), nil, "hidden below 40 columns")
  eq(host.label(nested, 180), "rigbox › inner")
  eq(host.label(nested, 46), "inner", "narrow panes keep the innermost name")
  eq(host.label({ kind = "ssh", id = "y", label = "web", user = "root", privileged = true }, 90), "root@web")
  eq(host.label({ kind = "local", id = "rex:devbox", label = "devbox", rex = true }), "devbox")
  for _, width in ipairs({ 46, 90, 180 }) do
    local spans = host.badge(nested, width, false)
    assert(ui.width(plain(spans)) <= math.max(16, math.floor(width / 3)) + 4, "badge fits " .. width)
    local rule = ui.rule{ badge = function(w) return host.badge(nested, w, false) end }
    fits(rule, width, 1)
  end
  eq(host.badge(box, 30), nil)
  eq(host.segment(box, 90, false).style, "accent")
  eq(host.segment(here, 90, false).style, "success")
  eq(host.segment({ kind = "unreachable", id = "u", label = "Pane closed" }, 90, false).style, "warning")
  eq(plain(host.badge({ kind = "ssh", id = "z", label = "rigbox", confidence = "outer" }, 90, false)), " ⌂ SSH → rigbox ? ")

  -- How the viewer works: Local, Rex → host (bundled viewer), SSH → host.
  local devbox = { kind = "local", id = "rex:devbox", label = "devbox", rex = true }
  local boxed = { kind = "container", id = "local>container:db", label = "db", chain = "Local › db", via = { { kind = "container" } } }
  local remote_box = { kind = "container", id = "c", label = "web", chain = "rigbox › web", ssh = { dest = "rigbox" },
    via = { { kind = "container" } } }
  eq(host.mode(here), "local") eq(host.mode(box), "ssh") eq(host.mode(devbox), "rex") eq(host.mode(boxed), "local")
  eq(host.mode(remote_box), "ssh") eq(host.mode({ kind = "unreachable" }), nil)
  eq(host.mode({ kind = "local", via = { { kind = "ssh" } } }), "ssh", "a nested hop goes over ssh")
  eq(host.segment(here, 46, false).text, "Local")
  eq(host.segment(box, 46, false).text, "SSH → rigbox", "narrow panes keep the arrow")
  eq(host.segment(devbox, 46, false).text, "Rex → devbox")
  eq(host.segment(devbox, 90, false).style, "info")
  eq(host.segment(boxed, 90, false).text, "Local › db")
  eq(host.segment(remote_box, 180, false).text, "SSH → rigbox › web")
  eq(host.segment(remote_box, 46, false).text, "SSH → web")
  eq(host.segment({ kind = "ssh", id = "l", label = "a-very-long-hostname.example" }, 46, false).text, "a-very-long-hos…",
    "a name too long for the arrow drops the word")
  local function texts(route)
    local out = {}
    for _, s in ipairs(route or {}) do out[#out + 1] = s.text end
    return table.concat(out, " | ")
  end
  eq(texts(host.route(box, 90, { icons = false })), "Local | SSH → rigbox")
  eq(texts(host.route(box, 90, { icons = false, name = "laptop", alias = "boards" })), "laptop | SSH → rigbox  (boards)")
  eq(texts(host.route(box, 90, { icons = false, origin = false })), "SSH → rigbox")
  eq(texts(host.route(host.remote_place("hub", "Mesh → "), 90, { icons = false, name = "laptop", alias = "hub" })), "laptop | Mesh → hub")
  eq(texts(host.route(box, 46, { icons = false, budget = 18 })), "SSH → rigbox", "the origin goes first")
  eq(texts(host.route(here, 90, { icons = false, name = "laptop" })), "Local | laptop")
  eq(texts(host.route(devbox, 90, { icons = false })), "Rex → devbox")
  eq(host.route(box, 30), nil, "hidden below 40 columns")
  eq(host.route(box, 90).mode, nil)
  eq(host.route(box, 90)[2].mode, "ssh")
  eq(host.here().label, "Local") eq(host.mode(host.here()), "local")
  eq(host.mode(host.remote_place("me@web:2200")), "ssh")
  eq(host.segment(host.remote_place("web"), 90, false).text, "SSH → web")
  for _, width in ipairs({ 46, 90, 180 }) do
    local status = ui.status{ icons = false, segments = function(_, w) return host.route(box, w, { icons = false }) end }
    fits(status, width, 1)
  end
  ui.remote = true
  eq(host.mode(here), "rex", "a bundled viewer works beside its data")
  eq(host.here().label, host.local_name())
  ui.remote = nil
end

do -- follow(): look the pane up in the background, notify and reload on a change
  local zsh, ssh = { pid = 10, name = "zsh" }, { pid = 20, name = "ssh" }
  local away = { child = zsh, foreground = ssh, ancestors = { zsh } }
  local state = { pwd = {}, title = {}, list_dir = { path = "/home/me" } }
  state.process = { child = zsh, foreground = zsh }
  local jobs, waited, calls = {}, 0, 0
  local rex_host = {
    block = { call = function(_, method)
      if method == "process" then calls = calls + 1 end
      return state[method]
    end },
    -- A plain call would hold up the viewer.
    exec = setmetatable({ start = function(argv)
      local job = { argv = argv }
      function job:running() return not self.result end
      function job:wait() return self.result end
      function job:kill() self.killed = true end
      jobs[#jobs + 1] = job
      return job
    end }, { __call = function()
      waited = waited + 1
      return { ok = true, stdout = "" }
    end }),
  }
  -- Under rex do the real pane may be hidden, which slows every lookup.
  local argv_of, target, pane_hidden = host.read_argv, "rigbox", ui.pane_hidden
  ui.pane_hidden = function() return false end
  host.read_argv = function() return { "ssh", target } end
  local function new_page()
    return ui.app{ host = rex_host, body = ui.label{ text = "x" }, hints = { ui.close_hint } }
  end
  local clock = 100
  -- One second of the run loop.
  local function pass(page, seconds)
    clock = clock + (seconds or 1)
    ui.refresh_input(page, clock - 1)
    page:poll_work(clock)
  end
  local function answer(name)
    jobs[#jobs].result = { ok = true, stdout = "user me\nhostname " .. name .. "\nport 22\n" }
  end

  local page, changes, moves = new_page(), {}, 0
  eq(host.follow(page, { rex = rex_host, block = "work", on_change = function(_, where, previous)
    changes[#changes + 1] = previous.id .. " to " .. where.id
  end, on_cwd = function() moves = moves + 1 end }).kind, "pending", "nobody waits for the first lookup")
  eq(calls, 0, "follow asks nothing itself") eq(host.ready(page), false)
  page:frame(60, 8)
  eq(calls, 0, "nor does the first frame")
  pass(page) pass(page)
  eq(page.where.id, "local") eq(host.ready(page), true) eq(changes[1], "pending to local")
  changes = {}
  local first = calls
  pass(page) pass(page)
  eq(calls > first, true, "the pane is looked up again") eq(#jobs, 0) eq(#changes, 0)

  -- A page goes to a folder that it looked up itself, between two polls. A cd
  -- back to the folder of the last poll is a move all the same.
  local home = state.list_dir
  moves = 0
  state.list_dir = { path = "/home/me/other" }
  host.found(page, host.where(rex_host, "work"))
  eq(page.where.cwd, "/home/me/other") eq(moves, 0, "the page is there already")
  state.list_dir = home
  pass(page) pass(page)
  eq(page.where.cwd, "/home/me") eq(moves, 1, "the way back is news")
  pass(page) pass(page)
  eq(moves, 1, "and only once") eq(#changes, 0)
  moves = 0
  -- Also before the first lookup has answered.
  local early, went = new_page(), {}
  local function moved(_, where, previous) went[#went + 1] = previous.kind .. " to " .. where.cwd end
  host.follow(early, { rex = rex_host, block = "early", on_change = moved, on_cwd = moved })
  host.found(early, host.where(rex_host, "early"))
  state.list_dir = { path = "/home/me/other" }
  pass(early) pass(early)
  eq(table.concat(went, ", "), "local to /home/me/other")
  state.list_dir = home

  state.process = away
  pass(page) pass(page)
  eq(#jobs, 1, "ssh -G runs in the background") eq(jobs[1].argv[2], "-G")
  eq(page.where.id, "local", "the old place stays while ssh is slow")
  page:frame(60, 8) pass(page, 10)
  eq(#jobs, 1, "a slow lookup never overlaps itself")
  answer("192.0.2.10")
  pass(page) pass(page)
  eq(page.where.id, "ssh:me@192.0.2.10") eq(changes[1], "local to ssh:me@192.0.2.10") eq(#changes, 1)
  eq(plainline(table.concat(page:frame(60, 8), "\n")):find("Now on rigbox", 1, true) ~= nil, true)
  eq(page.pulse_start ~= nil, true, "another machine pulses the divider")
  page.pulse_start = nil
  state.title = { title = "me@rigbox: /srv", owner = ssh }
  pass(page) pass(page)
  eq(page.where.cwd, "/srv") eq(moves, 1) eq(#changes, 1)
  eq(page.pulse_start, nil, "a changed directory leaves the divider still")

  -- A lost pane keeps the place on display, but no action may use it.
  state.process = nil
  pass(page) pass(page)
  eq(page.where.id, "ssh:me@192.0.2.10") eq(host.ready(page), false)
  state.process = away
  pass(page) pass(page)
  eq(host.ready(page), true) eq(#changes, 1, "found again on the same machine")

  -- Another tab on the pane shares the answer. It hears of a move when shown.
  local other, heard = new_page(), 0
  eq(host.follow(other, { rex = rex_host, block = "work", on_change = function() heard = heard + 1 end }).id,
    "ssh:me@192.0.2.10")
  eq(#jobs, 1)
  state.process = { child = zsh, foreground = zsh }
  pass(page) pass(page)
  eq(page.where.id, "local") eq(#changes, 2) eq(heard, 0, "a tab that is not shown does no work")
  eq(host.ready(page), true) eq(host.ready(other), false, "a tab that still shows the old place offers no action")
  pass(other)
  eq(other.where.id, "local") eq(heard, 1) eq(host.ready(other), true)
  -- Nothing outlives the last page, so a new one looks for itself.
  ui.release_queries(page) ui.release_queries(other)
  state.process = away
  local fresh = new_page()
  eq(host.follow(fresh, { rex = rex_host, block = "work" }).kind, "pending")
  ui.release_queries(fresh)

  -- pending: nothing waits, and until the answer the place is unknown.
  target = "slowbox"
  local late, arrived = new_page(), {}
  local function arrive(_, where, previous) arrived[#arrived + 1] = previous.kind .. " to " .. where.id end
  local place = host.follow(late, { rex = rex_host, block = "slow", on_change = arrive })
  eq(place.kind, "pending") eq(host.ready(late), false)
  eq(host.command(late.where, { "kill", "42" }), nil, "a pending host gets no command")
  pass(late)
  eq(#jobs, 2) eq(late.where.kind, "pending") eq(late:working(clock), true, "finding the host is work")
  answer("192.0.2.20")
  pass(late) pass(late)
  eq(late.where.id, "ssh:me@192.0.2.20") eq(arrived[1], "pending to ssh:me@192.0.2.20") eq(#arrived, 1)
  eq(late.notice, nil, "the first answer is no move") eq(host.ready(late), true)
  state.process = nil
  local gone, reports = new_page(), {}
  local function report(_, where) reports[#reports + 1] = where.id end
  host.follow(gone, { rex = rex_host, block = "gone", on_change = report })
  pass(gone) pass(gone)
  eq(gone.where.kind, "unreachable", "a pane that cannot be read does not stay pending") eq(host.ready(gone), false)
  eq(#reports, 1)
  pass(gone) pass(gone)
  eq(#reports, 1, "the same failure is told once")
  state.process = { child = zsh, foreground = zsh }
  pass(gone) pass(gone)
  eq(reports[2], "local", "the first known place is told, whatever came before") eq(#reports, 2)
  eq(host.ready(gone), true) eq(gone.notice, nil, "and is no move")

  -- An answer for a page that closed goes nowhere.
  state.process, target = away, "lastbox"
  local closed, told = new_page(), 0
  host.follow(closed, { rex = rex_host, block = "closed", on_change = function() told = told + 1 end })
  pass(closed)
  local running = jobs[#jobs]
  ui.release_queries(closed)
  running.result = { ok = true, stdout = "" }
  late:poll_work(clock + 1)
  eq(running.killed, true) eq(told, 0) eq(closed.where.kind, "pending")
  eq(waited, 0, "no lookup held up a viewer")
  host.read_argv, ui.pane_hidden = argv_of, pane_hidden
end

do -- A bundled viewer's host name never holds up a frame
  local own = dofile(root .. "/lib/ui.lua")
  own.remote = true
  local job, waited = nil, 0
  local rex_host = { exec = setmetatable({ start = function()
    job = { running = function(self) return not self.result end, wait = function(self) return self.result end,
      kill = function() end }
    return job
  end }, { __call = function() waited = waited + 1 return { ok = true, stdout = "devbox.lan\n" } end }) }
  local page = own.app{ host = rex_host, body = own.label{ text = function() return own.host.here().label end },
    hints = { own.close_hint } }
  local function shown() return plainline(table.concat(page:frame(60, 8), "\n")) end
  eq(shown():find("Rex host", 1, true) ~= nil, true, "a stand-in until the name is known")
  eq(job, nil, "a frame starts nothing")
  page:poll_work(1)
  job.result = { ok = true, stdout = "devbox.lan\n" }
  page:poll_work(2)
  eq(shown():find("devbox", 1, true) ~= nil, true) eq(waited, 0)
  eq(own.host.here().id, "rex", "a late name is no other host")
end

do -- /proc argv reader on Linux
  local file = io.open("/proc/self/cmdline", "rb")
  if file then
    file:close()
    local stat = io.open("/proc/self/stat")
    local pid = tonumber((stat:read("*l") or ""):match("^(%d+)"))
    stat:close()
    local argv = host.read_argv({}, pid)
    eq(type(argv), "table", "read_argv returns a list")
    eq(#argv > 0, true)
  end
end

do -- a place that is not known never becomes this machine
  for _, kind in ipairs({ "pending", "unreachable" }) do
    local place = { kind = kind, id = kind, label = "x" }
    eq(host.known(place), false)
    local argv, problem = host.command(place, { "kill", "-TERM", "42" })
    eq(argv, nil, kind .. " builds no command")
    eq(type(problem), "string")
  end
  eq(host.known(nil), false)
  eq(host.known({ kind = "local" }), true)
  eq(words(host.command(nil, { "kill", "-TERM", "42" })), "kill -TERM 42", "no place is this machine")
end

do -- verify(): a new lookup right before an action
  local zsh, ssh = { pid = 10, name = "zsh" }, { pid = 20, name = "ssh" }
  local state = {
    argv = { [20] = { "ssh", "verifybox" } },
    process = { child = zsh, foreground = ssh, ancestors = { zsh } },
    pwd = {}, title = {}, list_dir = { path = "/home/me" },
    ssh_g = "user me\nhostname 192.0.2.1\nport 22\n",
  }
  local rex_host = fake(state)
  local app = {}
  host.follow(app, { rex = rex_host, block = "work" })
  app.where = host.where(rex_host, "work")
  local agreed = app.where.id
  eq(agreed, "ssh:me@192.0.2.1")
  eq(host.verify(rex_host.exec, app, agreed).id, agreed)

  -- The same words can lead elsewhere now: ssh is asked again, not the cache.
  local asked = rex_host.count()
  state.ssh_g = "user me\nhostname 192.0.2.2\nport 22\n"
  local where, why = host.verify(rex_host.exec, app, agreed)
  eq(where, nil) eq(why, "The pane is on another host now")
  eq(rex_host.count(), asked + 1, "verify never answers from the cache")
  eq(app.where.id, agreed, "verify leaves the shown place alone")
  -- Two at the same time each look for themselves.
  asked = rex_host.count()
  local both = {}
  for i = 1, 2 do
    both[i] = coroutine.create(function()
      return host.verify(function(argv, o) coroutine.yield() return rex_host.exec(argv, o) end, app, "ssh:me@192.0.2.2")
    end)
    assert(coroutine.resume(both[i]))
  end
  for i = 1, 2 do
    local ok, place
    while coroutine.status(both[i]) ~= "dead" do ok, place = coroutine.resume(both[i]) assert(ok, place) end
    eq(place.id, "ssh:me@192.0.2.2")
  end
  eq(rex_host.count(), asked + 2, "simultaneous checks share no answer")
  -- A lookup that fails refuses this action, and later ones work again.
  local failing = function(argv, o)
    if argv[2] == "-G" then return { ok = false, code = 255, stdout = "", stderr = "" } end
    return rex_host.exec(argv, o)
  end
  eq(host.verify(failing, app, "ssh:me@192.0.2.2"), nil, "no answer, no action")
  eq(host.where(rex_host, "work").id, "ssh:me@192.0.2.2", "a failed check keeps the good answer")

  state.process = { child = zsh, foreground = zsh }
  eq(host.verify(rex_host.exec, app, agreed), nil, "back on this machine is another host")
  eq(host.verify(rex_host.exec, app, nil), nil, "no agreed place, no action")
  state.process = nil
  where, why = host.verify(rex_host.exec, app, "local")
  eq(where, nil) eq(why, "The work pane is gone")
  -- A page that follows no pane keeps its own place.
  eq(host.verify(rex_host.exec, { where = { kind = "local", id = "local" } }, "local").id, "local")
  eq(host.verify(rex_host.exec, { where = { kind = "pending", id = "pending" } }, "pending"), nil)
  rex_host.restore()
end

print("Passed " .. checks .. " host checks")
