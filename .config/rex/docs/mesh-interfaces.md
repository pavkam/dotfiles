# Mesh interfaces

A computer can offer **interfaces** to the mesh: a program of its own that describes the methods it has and carries them out. Other computers and agents find the interface through Mesh and call it. A download machine offers a `downloads` tool with `fetch`, a build machine a `build` tool with `run`, and nobody needs ssh, a port or a new daemon for it.

```sh
mesh interfaces                                  # every interface of every linked computer
mesh interface laptop downloads                  # the methods of one, with their parameters
mesh call laptop downloads.fetch url=https://example.org/a.iso name=a.iso
mesh call-status 7c1f...                         # what a long call is doing; --logs, or: mesh call --cancel 7c1f...
```

There is no separate description to keep in step with the code. `config.yaml` names the **tool** (a command). Every computer of the mesh can call it (see *Access*). The tool answers `--schema` with its own description and runs a call when Mesh starts it with `--call METHOD`.

## What it is not

- **Not a shell.** Mesh starts the tool with an argument list and never through `sh`. A call's parameters are not arguments at all: they go to the tool as JSON on standard input.
- **Not a way to change a computer's settings.** The tools come from files on that computer and the config names them. No call can add, change or widen one.

## The tool

A tool is any program: a script, a binary, a Python file with `[python3, tool.py]`. It speaks two things.

**`TOOL --schema`** prints one JSON object on standard output and exits 0, within 10 seconds and at most 256 KiB:

```json
{"protocol": 1, "interface": "downloads", "version": 1,
 "description": "Download files onto this computer",
 "vars": ["dir"],
 "methods": {
   "fetch": {"description": "Download a URL into the downloads folder as NAME",
             "params": {"url":  {"type": "url", "schemes": ["https", "http"], "required": true},
                        "name": {"type": "string", "pattern": "^[A-Za-z0-9._-]{1,80}$", "required": true}},
             "timeout": 3600},
   "list":  {"description": "The files already downloaded", "timeout": 10}}}
```

**`TOOL --call METHOD`** runs one call. Mesh writes one JSON object to standard input and closes it:

```json
{"call": "a3f...", "method": "fetch",
 "params": {"url": "https://example.org/a.iso", "name": "a.iso"},
 "vars": {"dir": "/home/alex/Downloads/mesh"},
 "caller": {"address": "builder@laptop", "host": "laptop", "human": false}}
```

`vars` holds only the variables the schema lists. `caller` of the user at this computer is `{"address": "human", "host": null, "human": true}`, and of the user at another computer `{"address": "human@laptop", "host": "laptop", "human": true}`.

The tool does its work and **prints one JSON value on standard output**. That is the contract:

| The tool ends with | Mesh sends back |
|---|---|
| exit 0 and valid JSON | `{"ok": true, "result": <the JSON>}` |
| exit 0 and anything else | `{"ok": false, "error": {"code": "invalid_output", "message": ...}}` |
| another exit code and valid JSON | `{"ok": false, "error": {"code": "failed", "message": ..., "detail": <the JSON>}, "exit": N}`. `message` is the JSON's own `message` when it is a string, else "the tool failed with exit code N" |
| another exit code and no JSON | `{"ok": false, "error": {"code": "failed", "message": <the last line of standard error>}, "exit": N}` |

`exit` is in the reply only with `failed`; a process that the system ended has a negative exit and the message "the tool was ended by signal N". Other error codes: `refused` (an unknown interface or method, bad or too large parameters, a busy method or computer, a call ID in use), `timeout`, `cancelled`, `lost`, `result_too_large` and `limit` (the tool was killed for more than 256 MiB of output). More than 256 KiB on standard output is `result_too_large` on exit 0 (it is not read as JSON) and counts as no JSON on another exit code.

Standard error is never part of the reply; it goes to the call's log. The tool runs in its own empty scratch folder, with `PATH`, `HOME`, `LANG` and `TMPDIR` and `MESH_CALL` (the call ID), `MESH_METHOD` and `MESH_INTERFACE`, and nothing else from the daemon, the Rex session or the caller. Mesh validates the parameters against the schema before it starts the tool, and the tool should check what it needs again: the schema is a contract, not a guard for code that does not read it.

`mesh interface check TOOL...` runs a tool's `--schema`, validates it the way the daemon will, and prints what is wrong or what the tool offers. `mesh call --dry-run` checks a call against the destination's schema without starting the tool, and answers `status: ready` with the validated `params` (a `path` relative to its root, never the folder of this computer).

### Schema fields

| Field | Meaning |
|---|---|
| `protocol` | Must be `1` |
| `interface`, `version`, `description` | The interface. Names are lowercase letters, digits, `-` and `_`, at most 32. `description` is one printable line of at most 256 characters. All three are public |
| `vars` | Names of local values the tool needs from `config.yaml` (below). The interface is not offered until the config has them |
| `methods.NAME` | One method. Same name rules, at most 32 methods |
| `description` | One line for `mesh interface` |
| `params.NAME` | A typed, validated parameter (below). A method without `params` takes none |
| `timeout` | Seconds before the process group is killed. Default 60, at most 86400 |
| `max_running` | Calls of this method that may run at once (default 1, at most 8). More are refused, not queued. Any other field in a method, such as `mode`, is refused as a mistake of the schema |

### Parameters

| `type` | Accepts | Extra fields |
|---|---|---|
| `string` | One line of printable text that does not start with `-` | `pattern`, `min_length`, `max_length` (default 1024), `allow_dash` |
| `text` | Several lines | `max_length` (default 65536) |
| `integer`, `number` | A whole or decimal number | `min`, `max` |
| `boolean` | `true` or `false` | |
| `enum` | One of `values` | `values` (required) |
| `url` | An absolute URL | `schemes` (default `[https]`), `hosts` (allowed host names, optional) |
| `path` | A path on this computer | `root` (required: the folder it must stay inside), `must_exist`. Resolved with symlinks; a path that leaves `root` is refused |

A `string` starts with no dash unless it says `allow_dash: true`, so that a tool that puts a value into its own command line is not handed an option. `text` and `path` (resolved under its root) may. Limits such as `min`, `max` and `default` are JSON values of the right type. Every parameter also takes `required` (default false), `default` and `description`. An unknown parameter, a missing required one or a value of the wrong type is refused before the tool starts, with the name of the parameter. Values reach the tool as JSON of the right type, after defaults and after `path` resolution (a `path` arrives as the resolved absolute path).

### Local values

`vars` in the config entry belong to the computer (a folder, a tool's name, a switch). A value is a string, a whole number, `true` or `false` (a boolean reaches the tool as a JSON boolean). The caller can neither see nor change them, and no parameter can stand in for one. The tool receives the ones that its schema lists in `vars`, and nothing else from the entry.

## Offering a tool: `config.yaml`

```yaml
mesh:
  autostart: true                          # see Starting at login
  interfaces:
    - command: ~/.dotfiles/.config/rex/plugins/mesh/interfaces/downloads
      vars: {dir: ~/Downloads/mesh}
    - command: [python3, ~/Work/tools/build.py]
      methods: [run, status]               # offer only some of the methods
```

| Field | Meaning |
|---|---|
| `command` | The tool: one program, or a list that starts with the program and holds its fixed arguments. A string is one program and is never split at spaces. `~` at the start of an element is this home. The program is looked up on the daemon's PATH, unless it has a slash, and then it must be absolute. It cannot start with `-` |
| `methods` | Offer only these. Default: all |
| `vars` | Values for the tool's `vars` |

An entry takes these three keys and no others: a key such as `callers`, `direct` or `max_per_hour` is refused like any unknown key. A mistake in one entry (tool missing, `--schema` failing or invalid, a variable missing) keeps that interface out and is reported by `mesh status`, `mesh interfaces` and `dot config check`. It never stops the daemon or the other interfaces. The daemon asks for the schema again when the config or the tool's files change (the program and every argument that is a file), so an edit takes effect within a few seconds, and `mesh interfaces --reload` forces it. Reading a schema runs the tool, so the daemon does it in a worker thread and asks an unchanged tool (same command, same program and argument files) only once.

An interface name twice, or more than 16 entries, is refused.

## Calls are messages

A call is a special **message** on the mesh, and so is its answer. They use the same machinery as mail: a message has an ID, travels along the routes whatever the number of computers in between, is stored and retried until the next hop has it, and shows in the Traffic tab. The recipient is a computer's `call@HOST` system member (like `fleet@HOST`), which takes no mail: its daemon handles these messages itself.

1. **Request.** `mesh call laptop downloads.fetch url=... name=...` makes a `call` message from the caller (`agent@host`, or the system member of the caller's computer for the user, who is `human`) to `call@laptop`. It carries the call ID, the caller's address, the interface, the method and the parameters, and nothing else.
2. **Accept.** The destination's daemon takes the message's sender as the caller, validates the parameters against the schema, applies its limits, and records the call in the audit before anything starts.
3. **Run.** It starts `TOOL --call METHOD` (above).
4. **Reply.** When the tool ends, the destination sends a `reply` message to the sender of the request: the JSON of the table above, with the call ID, the interface, the method, the seconds it took, and `ok`. The reply is stored and retried like mail until the caller's computer has it.
5. **Delivery.** If a command is waiting for the call on the caller's computer, it gets the reply and prints it. Otherwise the reply arrives in the caller's inbox as an ordinary message from `call@HOST`, with the JSON as its content, and `mesh inbox` and `mesh watch` show it.

A call of an agent on this very computer takes the same path without the network.

### Blocking and not blocking

```sh
mesh call laptop downloads.fetch url=https://example.org/a.iso name=a.iso          # waits for the reply
mesh call laptop downloads.fetch url=... name=a.iso --timeout 600                  # waits at most 10 minutes
mesh call laptop downloads.fetch url=... name=a.iso --async                        # returns the call ID at once
mesh call --result CALL_ID                                                         # the reply, if it has come
```

By default `mesh call` **blocks**: it prints the reply and ends with exit code 0 for `ok`, 3 for an error of the tool or the call, and 4 when it gave up waiting (the call is still running: the ID is printed, and the reply will arrive as mail). The wait is the method's `timeout` plus 30 seconds unless `--timeout N` says otherwise. `--async` prints `{"call": ID, "status": "sent"}` and returns; the reply comes as a message. A waiting command that is interrupted (Ctrl+C) does not cancel the call: its reply is then delivered as mail. `mesh call --cancel CALL_ID` kills it.

`mesh call` takes parameters as `name=value` words, or one JSON object with `--json -` on standard input. `--id ID` makes a call safe to repeat: the same ID from the same caller with the same parameters returns the first call's reply (for seven days) and never starts a second process; the same ID with other parameters is refused. `--dry-run` checks the parameters against the destination and prints the validated parameters, without starting the tool.

`mesh call-status CALL_ID` shows a call that runs: state, times, the last lines of its log; `--logs` prints up to 1 MiB of it. These go to the computer that runs the call as requests of the same kind, and a call ID is the only handle: whoever has it may ask for the status or cancel it.

### Limits

A reply's JSON is at most 256 KiB; a bigger result becomes `{"code": "result_too_large"}` and the whole output stays in the log. The log keeps the newest 1 MiB. Parameters are at most 64 KiB as JSON, and a bigger call is `refused`. A computer runs 16 calls at once and a method `max_running`. Calls and logs are kept seven days. When the daemon stops it ends the calls it runs. A call that a crash or a stop left running is marked `lost` when the daemon next starts, and its caller is told then (the reply carries the call ID, so a caller can tell a second delivery of it from a new reply).

## Access

Every computer in the mesh can call every interface that another computer offers. Mesh adds no access control on top of Rex: whoever can reach a computer through Rex can already run commands on it. Offer what you would offer your own computers, and never put secrets in parameters: they are in the audit record.

## The registry

Every computer keeps a **registry** of the interfaces offered by the mesh, and every computer can read all of it from anywhere, without knowing where things are.

- **Registering.** When the daemon finds a new tool in the config, it runs `--schema`, validates it, and announces the interface to the mesh: a `registry` announcement from this computer, carrying the public description (names, versions, descriptions, methods, parameters: no command and no `vars`) and a revision number. The announcement travels over the same routes as the route table, so every linked computer learns of it within seconds, also those that are only reachable through others. A computer that joins later gets the whole registry from its neighbours while they exchange tables.
- **Changing.** A tool whose files change, or whose config entry changes, is read again; when its schema differs the computer announces a new revision. Consumers replace the old entry.
- **Unregistering.** When an entry leaves the config, or its tool stops answering `--schema` validly, the computer announces the new list, which no longer holds it. Every computer that hears removes it from its registry at once. When a computer itself goes away (its route is withdrawn), its interfaces stay in the registry marked *offline* and a call to them fails fast with `unavailable`; they return when the computer does.
- **Asking.** `mesh interfaces` lists the registry of the computer it runs on: no round trip, so it is as fast on a laptop in a train as on the computer that offers them, and it shows every interface with its computer and whether it is online. `--refresh` asks each computer directly (a read-only request over the mesh) and repairs the local copy.
- **Consistency.** Each announcement carries a revision and is the complete list of that computer, so a lost announcement is healed by the next and by the table exchange; an announcement is valid only from the computer it names.

```sh
mesh interfaces                       # every interface of every computer: name, computer, description, online
mesh interfaces laptop                # one computer
mesh interface laptop downloads       # methods, parameters, types, defaults, timeouts
mesh interface check TOOL [ARG...]    # does this tool speak the protocol? (no daemon needed)
```

## Details that this version fixes

Where the text above is silent, or this version chose:

- **Who sends what.** An agent's call is a message from the agent to `call@HOST`. The user's call is a message from the system member `call@HERE` of the caller's own computer, which names `human` as the caller in its content, and the reply comes back to that system member. The destination answers to the sender of the message and does not check the caller that the request names.
- **IDs.** The ID of a call is 32 hexadecimal digits that the caller's computer chooses. `--id ID` is a key of the caller for retries: the same key with the same request is the same call, and it is looked up on the caller's computer, so it also works for `--result`, `--cancel` and `call-status` (which need no HOST: the caller's table knows it). A destination that receives the same call message twice answers it twice with the same reply message.
- **Questions about a call** (`call-status`, `--cancel`) are requests of the same kind with an `action`, answered the same way. A status with a whole log is cut to 200 KiB to fit a reply.
- **The registry in the table.** The complete public list of a computer travels in the route entry of that computer, at most 256 KiB, and a frame carries at most 8 MiB of them: a computer that does not fit is left out of that frame and its neighbours keep what they know. (Details by a separate read keyed by revision would save bytes, but a table frame of a normal mesh is far from the limit, and one exchange heals everything.) The revision is the time in milliseconds, raised by one for each change, so it also grows across a restart. A neighbour's announcement replaces what is known only with a higher revision; `mesh interfaces --refresh` accepts what the computer itself says, so it also repairs a computer whose clock went back. The registry is kept in memory: after a restart this computer knows the computers that are online at once, and only them.
- **A reply for nobody.** A caller that left (not in the roster for two minutes) gets no reply; the reply stays in the outbox of the destination until it expires like any message (ten minutes of retries).
- **A crash between receiving and accepting.** A call message is acknowledged before the destination has run it, so a destination that dies in between forgets the call, and the caller, who waits, gives up after its timeout with exit 4. From the moment the invoker has accepted it, the call survives as described (`lost`).
- **Commands.** `mesh job` is gone. `mesh call-status CALL_ID` shows a running call, and `mesh call --cancel CALL_ID` stops it. Exit code 4 prints `{"call": ID, "status": "waiting"}`. `mesh call --result` prints the same, with `status: waiting`, while no reply has come.
- **The user.** A command outside every coding agent and without `--agent` is `human`, the user of this computer: the rule that `mesh fleet`, `mesh machines` and the overview already use. An agent, or a command with `--agent`, proves itself as for every other command and must have joined. The user has no mailbox: the reply waits in the table of calls for `--result`.
- **`mesh calls`.** Anyone who can run it sees every call the computer received.
- **`mesh interfaces`.** Every interface this computer offers is listed, and the interface of another computer is what it published, with `online`. The user of this computer also sees the tool's command and variable names.

## Audit

Each computer keeps a record of every call it received: time, caller, interface, method, the parameters (values longer than 200 characters are cut), the verdict (`allowed`, or why it was refused), exit code and duration. `mesh calls` lists the last 200, or `--since`, `--caller` and `--interface` narrow them. The record is kept seven days.

## Starting at login

Interfaces are only useful while the daemon runs, so Mesh can start with the computer's login.

```sh
mesh autostart status        # enabled, disabled or unsupported here, and what is installed
mesh autostart on            # install and start the login item
mesh autostart off           # remove it
mesh autostart on --linger   # Linux: also start at boot, without a login
```

- **macOS:** a LaunchAgent, `~/Library/LaunchAgents/org.dotfiles.mesh.plist`, loaded with `launchctl bootstrap gui/UID` (or `load`). It runs the daemon in the foreground at login and restarts it only after a failure (`KeepAlive` with `SuccessfulExit` false). A clean stop (`mesh stop`) is not undone: the next login starts it again. Its output goes to `login.log` in the Mesh state folder.
- **Linux:** a systemd user unit, `~/.config/systemd/user/mesh.service`, wanted by `default.target`, restarted on failure. `mesh autostart on --linger` also runs `loginctl enable-linger`, so that a headless computer with no login session starts it at boot; `off --linger` runs `disable-linger`. The unit says `KillMode=process`, and the plist `AbandonProcessGroup`, so that a Rex server that the login entry had to start does not end with Mesh.
- **The login entry** is `mesh daemon --login`, a hidden option of the daemon. It returns 0 at once when a daemon already serves the socket. Otherwise it runs one plain `rex whoami` (with autostart, as every `rex` command does, unlike the daemon's own calls) until Rex answers, every two seconds for up to two minutes, and looks at the socket again. Then it clears the `stopped` marker, as `mesh start` does, so that a computer that someone stopped yesterday is reachable after a restart, and runs the daemon in the foreground. It exits 0 after a clean stop (`mesh stop`, SIGTERM) and with an error when Rex never came or the daemon crashed, so that the service manager retries later.
- **One daemon.** A daemon that an agent starts on demand and the supervised one cannot both run: the daemon lock lets one of them win, and the entry that loses the race finds the socket served and exits 0.
- **On never stops a daemon.** `mesh autostart on` does not restart or stop a daemon that runs, and writes a changed file without reloading a running item (it applies at the next start). A daemon that was already running stays unsupervised until the next login. `off` unloads the item, which stops a daemon that it supervises; `mesh start` brings that back.
- **Only for the account's own session.** Mesh refuses to touch launchd or systemd when `HOME` is not the home folder that the manager belongs to, so a script with a borrowed `HOME` never changes a real login item. `status` then says `unsupported`, with the reason.
- **Status.** `mesh autostart status` prints `state` (`enabled`, `disabled` or `unsupported`), `supported`, `installed`, `enabled`, `running` (the supervisor runs the daemon), `file`, `current` (the file is what this version would write), `linger` on Linux and `configured` (`mesh.autostart`). `mesh status` carries `autostart` with the state where this computer supports it.
- The installer turns it on when `mesh.autostart` is true (default true) and off when it is false, does nothing on a computer that cannot, and says what it did only when something changed.

## Parts

| Module | Role |
|---|---|
| `mesh/interfaces.py` | Reads the `config.yaml` entries, asks each tool for its `--schema`, validates it, keeps the catalog, and checks parameters |
| `mesh/invoke.py` | Runs a method (`TOOL --call METHOD`, parameters on stdin) and packages its JSON or its failure: process group, limits, logs, cancel, receipts, audit |
| `mesh/calls.py` | Both ends of a call: the caller's table and waiting commands, the destination's run and reply |
| `mesh/offers.py`, `mesh/network.py` | The catalog of this computer, its announcements, and the registry that the route table carries |
| `mesh/notice.py`, `mesh/content.py` | The system member `call@HOST` and the words of its messages; the `call` and `reply` kinds of content |
| `mesh/autostart.py` | The LaunchAgent and the systemd unit |
| `mesh/cli.py`, `human.py` | `interfaces`, `interface`, `call`, `call-status`, `calls`, `autostart` |
| plugin `mesh` | The Nodes pane counts each computer's interfaces. The **Interfaces** tab lists every computer's interfaces and methods, opens a form for a method's parameters, runs the call without blocking the pane (`mesh call --async`, then `--result` every second) and shows the reply, with a cancel action |

Tests: `backend/tests/test_mesh_interfaces.py` (tools, schemas, entries, parameters), `test_mesh_invoke.py` (execution and jobs), `test_mesh_calls.py` (calls, replies, blocking, on the rig and between two directories, and the registry across rig computers, with and without a relay), `test_mesh_autostart.py`.
