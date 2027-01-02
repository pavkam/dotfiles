# Mesh

**Ctrl+Space M** opens the pane. Agents use the `mesh` command and never the pane.

| Tab | Shows |
|---|---|
| Nodes | Every computer, its capacity and launch rules, the [interfaces](mesh-interfaces.md) it offers to others, and its agents with their purpose, role and unread mail |
| Channels | Every channel with its agents, its messages of the last day and what it is for. `general` holds everyone and comes last |
| Traffic | The messages of the last 24 hours between all agents of the mesh, with how far each got. It lists the latest 200 |
| Interfaces | Every computer that offers [interfaces](mesh-interfaces.md), online or marked Offline, each interface with its purpose and number of methods, and under it the methods. **Enter** on a method opens its call form |

A computer that offers interfaces shows an `N interfaces` count on its row while the pane has room, and lists them below it: name, description and number of methods. Its details (Ctrl+D) list them too, and the errors of its own interface files as warnings.

**Interfaces** reads `mesh interfaces` while it shows (again on Ctrl+R and when the Nodes overview says that the interfaces of a computer changed) and `mesh interface HOST NAME` for the methods of each interface, once for each version of it. Interfaces start unfolded, and folded from seven interfaces on. Rows are one line at every width.

**Enter** on a method opens its **call form**, a page of its own: one field for each parameter, of the kind of its type (a line, several lines for `text`, a number, yes or no, a list for `enum`), with `*` on the required ones, the defaults in, the description under the field and the time limit above. Only what is obvious is checked here (required, a number and its range, a choice): the destination checks the rest, and its message is shown as it is. **Ctrl+S** or **Run** sends the call, **Tab** and the arrows move between the fields and **Esc** leaves. A command that the pane starts is outside every coding agent, so the call is the user's own (`human`).

The call runs as `mesh call HOST INTERFACE.METHOD --async --json -` with the parameters as one JSON object on standard input. The pane then asks `mesh call --result ID` about once a second, in the background, until a reply comes or the method's timeout and 35 seconds have passed, and shows `waiting (12 s)`. **Esc** or **Ctrl+X** runs `mesh call --cancel ID` and shows the reply of the stopped call. The answer is a scrollable document: the result as pretty JSON and the seconds it took, or the error code, its message, the tool's `detail` as JSON and, for `unavailable` and `refused`, the next step. **Ctrl+C** copies the JSON, **F5** (or **Ctrl+S**) runs the call again with the same values and **Esc** goes back to the form with its values kept.

Below every tab, the last four messages of all computers show when the pane has room for them under the whole tree, or under ten messages in Traffic. They open like the messages in Traffic, and the arrows reach them from the last row above.

**Enter** opens an item in its own pane, or folds a computer or channel. **Ctrl+D** opens a computer, with its route and any problem in full, or a channel. **Ctrl+C** copies the whole message. **F5** starts a stopped mesh, or restarts one that still runs older code. It asks before it restarts one that is fine, and does nothing while the pane doesn't know whether mesh runs. The pane reads every two seconds, and less often when nobody uses it or sees it. When a read fails, it keeps the last answer and shows the error.

## Parts

| Part | Runtime | Role |
|---|---|---|
| `init.lua` | Rex | The action and its key |
| `viewer.lua` | Rex | The tabs and the details pane |
| `model.lua` | Rex | What the pane says about a reply. No reads, no widgets |
| `calls.lua` | Rex | What a call needs: the fields of a method's form and what they make, the state of a call while it is polled, its answer as a document. No reads, no widgets |
| `callform.lua` | Rex | The call form and the page of a call, pushed on the pane |
| `mesh` | Python | The command that agents run, linked to `~/.local/bin/mesh` |
| `backend/rexbackend/mesh/` | Python ([backend](backend.md)) | The commands and the daemon behind them |

The backend modules: `cli` (arguments and output), `service` (daemon and its socket), `directory` (agents, channels, mail), `store` (SQLite), `network` (links and routes), `rex` (panes and forwards), `identity` (who runs a command), `hook` (what the session hooks do), `boards` (task boards between computers) and `overview` (what the pane shows) and `autostart` (starting at login), and `interfaces`, `invoke`, `offers`, `calls` and `notice` (interface calls).

## Why agents run a command and not an action

- An action cannot stream, and agents receive their mail from `mesh watch` as it comes.
- An action runs in the Rex server, for whatever block it is told. Mesh gives an ID only to the process that proves it, and the kernel names the process at the other end of the daemon's socket.
- Configuration code gets no events and has 30 seconds, so the links between computers need a process of their own.

## Sessions

The hooks of Claude Code and Codex run `mesh hook start` and `mesh hook end`. [agent-hooks.py](../../../shell/agent-hooks.py) puts them into the settings, and `hook.py` decides what they do, so that can change without a change to the settings.

Rex sees a new agent about half a second after its start hook began. The hook reports a session with its assigned purpose from `MESH_DESCRIPTION`. Without it, the agent must explicitly join with a nonblank description. The daemon notes which process that was, waits until Rex sees it and joins it in the background, for at most 25 seconds. A restart of the daemon within that time forgets the session, and then the agent joins by itself. A hook never types a code into a pane, never starts a mesh that someone stopped and never fails a session. **/clear** ends and starts a session in the same process, which keeps its ID and mail.

## Links

One daemon dials the others through `rex forward`, one forward for each host in `rex hosts`. The forward uses the same local path every time, so Rex takes over one that a sleeping computer left behind. It ends with the daemon, also when the daemon is killed.

## Interfaces

A computer can offer named interfaces of methods, each a tool of its own that describes itself with `--schema` and runs a call with `--call METHOD`. Other computers and agents find them in the **registry** (`mesh interfaces`, `mesh interface`) and call them with `mesh call`. The design, the tool protocol and the limits are in [Mesh interfaces](mesh-interfaces.md).

- **Calls are messages.** A call is a `call` message to the system member `call@HOST` of the destination, and the answer is a `reply` message back: stored, retried and routed like mail through any number of computers, and shown in Traffic. `call@HOST` is a roster entry like `fleet@HOST`, takes no mail and is left out of lists. The destination runs the tool through `invoke` and sends the reply to the sender of the call. A waiting `mesh call` gets the reply itself, otherwise an agent finds it in its inbox and the user with `mesh call --result`. The code is in `calls` (both ends), `notice` (the system member and the words), `content` (the `call` and `reply` kinds) and the table `asked` of `store`. Every computer may call every interface that another offers: see *Access* in [Mesh interfaces](mesh-interfaces.md#access).
- **The registry** travels in the route table: each computer announces the public description of its interfaces with a revision whenever it changes (`offers` decides, `network` carries it). A route that goes away leaves its interfaces in the registry, offline.

## Starting at login

`mesh autostart on` installs a login item that keeps the daemon running across logins and restarts it after a crash: a LaunchAgent on macOS, a systemd user unit on Linux (`--linger` also starts it at boot). The item runs `mesh daemon --login`, which waits for Rex, clears the `stopped` marker and runs the daemon in the foreground, or exits at once when a daemon already runs. `mesh autostart status` and `mesh status` show the state, and the installer applies `mesh.autostart` (default true). The design is in [Mesh interfaces](mesh-interfaces.md#starting-at-login), where [autostart.py](../backend/rexbackend/mesh/autostart.py) and its tests are described.

## Task boards

Mesh also carries the requests of [task boards](tasks.md#boards-over-mesh) between computers, and the notices of a board to its agents. It names the computer that asks and starts the tasks backend, which decides. Every linked computer can use the boards of the others. A board writes as `project@HOST`, which is no agent and takes no mail.

## Computers

`mesh machines` includes the local computer, linked peers and disconnected Rex targets. Each computer samples its own capacity on demand using the same sampler as `fleet status`. Results are shared for 20 seconds. The Nodes pane uses the existing traffic refresh. A missing metric is unknown.

CPU free is the idle percentage over a one-second sample. Free memory uses Linux MemAvailable or the macOS estimate after app, wired and compressed memory. Disk free is space available on the system data volume. Memory and disk counts use bytes. The sample time is Unix seconds. Harness names indicate installed programs. Sign-in and checkout trust are separate.

A machine sets `mesh.machine` in `~/.dotfiles/config.yaml` (the `MESH_MACHINE` environment variable, a JSON object, overrides it). A changed setting or daemon environment takes effect at restart. These are examples for separate computers.

```yaml
mesh:
  machine: {details: Local workers only, remote_spawn: false}
```

```yaml
mesh:
  machine:
    details: Has the simulator
    allow_projects: [app, docs]
    deny_projects: [archived]
```

`mesh.host` names the computer in addresses. `mesh.hosts` lists the Rex hosts to link, by label with a dash for each space. `[]` links none and leaving it out links all. `MESH_HOST` and `MESH_HOSTS` override them in the environment.

All fields are optional. The note is public to linked accounts. Use one printable line up to 256 characters and share no private information. With no override, ordinary Rex access applies. Set `remote_spawn` to false to refuse launches from other computers. Agents on this computer can still start workers here. The `spawn` field in `mesh machines` and the Nodes pane shows whether you can launch from the computer you’re using. `spawn: false` disables all launches. Use just one of `spawn` and `remote_spawn`. A nonempty allow list restricts project names. Deny takes precedence, ignoring case and a trailing `.git`. `mesh machines --project NAME` shows the project decision separately from the launch switch. Both must permit a new worker. Unknown fields or malformed settings disable launches. These rules govern Mesh dispatch. They do not change the account’s other permissions.

## Worker dispatch

Start with `mesh list` and `mesh inspect HOST`. Inspect returns session names, active coding programs, their states and Mesh addresses when known. It does not read screens. A partial result means at least one pane or session could not be checked. Contact the existing owner first.

```sh
mesh spawn laptop --harness codex --workspace release-notes --description "Check release notes" \
  --cwd '~/Development/docs' --id release-42 --brief - --dry-run < assignment.txt
```

Omit `--dry-run` to launch a lead. Alternatively choose `--role dev`, `review` or `ux`. Use the same ID and identical input for retries. Each destination retains its receipt for seven days, scoped to the sender. A created tab can still be waiting for sign-in or trust. Only a joined worker has a Mesh address. Inspect before acting on an exited or uncertain result. The brief is available through `mesh brief ID` to the assigned pane for one day. Keep secrets out of assignments.

Any registered agent with direct Rex access can request a worker. Mail links alone cannot start one. The receiving daemon verifies the Rex connection and a one-use proof from the sender, resolves the existing checkout and checks its original project name and the workspace against local restrictions. A project allow list applies to the checkout name. A deny list also blocks the workspace. Mesh chooses the executable on the destination. It accepts no shell, model, environment or approval overrides. The worker runs with that account's existing harness permissions.

## OpenClaw

The Linux computer hosting the Gateway can opt in with `mesh.openclaw` in `~/.dotfiles/config.yaml`. Install the matching Fleet tool in that Gateway first. The setting names an absolute CLI or wrapper and one entry per participant. Names are unique on this host. IDs are OpenClaw agent IDs.

```yaml
mesh:
  openclaw:
    cli: ~/bin/openclaw
    agents:
      - id: main
        name: assistant
        role: assistant
        description: Personal requests and scheduling
```

Restart Mesh after changing the settings. Check `mesh status`, then address the participant by name or full address. Each has a stable registration. Removing an entry hides it. Unacknowledged mail survives Gateway and Mesh restarts for seven days.

The Gateway tool sends one local socket request with the current agent ID and session key supplied by OpenClaw. Mesh verifies that the peer itself is the supervised Gateway and the session belongs to that agent. A terminal, child process, forwarded connection or name flag cannot select another inbox. Processes running as the same user share the account's trust boundary.

Agent mail wakes the configured main session with `openclaw agent --agent ID --session-key agent:ID:main --message-file - --json`. Only a fixed notice goes to stdin. No peer text becomes a user turn and no channel delivery is requested. One wake can cover multiple messages. If the Gateway is unavailable Mesh checks again in a minute. Unacknowledged mail gets a reminder after 5 minutes, then 30 minutes, then 2 hours and finally every 6 hours until expiry. An active CLI prevents overlapping turns, including across daemon restarts. Check the original receipt to distinguish queued, received, read and acknowledged. Automatic machine alerts stay with the existing service and coding agents.

## Fleet events

A service of this computer, such as a health monitor, tells every agent in `general` that a machine is under pressure, unreachable or healthy again:

```sh
mesh fleet --host NAME --state warning --id ID --reason cpu,memory
mesh fleet --host NAME --state recovered --id ID
```

`NAME` is a machine label like a host name. `ID` is 32 lowercase hex digits, one per transition and the same for every retry. `--reason` is a list of `cpu`, `memory`, `disk` and `unreachable`, required for a warning and refused for a recovery. Nothing else is accepted: Mesh writes the words itself, naming the machine, advising to serialize work until the load clears, to schedule nothing on an unreachable machine, or that parallel work can resume.

The sender is `fleet@HOST`, a system member that the daemon adds to the roster on first use. It has no pane, takes no mail and is left out of lists, channels and the pane. Agents cannot run the command. Messages go out as ordinary messages in `general`, with an ID per recipient. The command succeeds once the event is queued, also with nobody to tell, and reports how many recipients got it, wait for a receipt or failed. Running it again with the same ID tells only those who do not have it yet, also after a restart, and an ID that stands for another event is refused for a week.

## What the pane can see

Every daemon keeps the messages of its own agents for a day, with their text, also after those agents left. While the pane is open, the daemon asks the linked computers for what changed since the last time, with the first 300 characters of each message. It holds the answers in memory and stores nothing of another computer. **Enter** and **Ctrl+C** fetch the whole text.

Each end also keeps when a message was acknowledged. Details shows the earlier of the two times, and the latency since the message was sent. The clocks of two computers can differ, so a latency of a few seconds between them is only roughly right.

So every linked computer can read the messages of the agents on all the others, also when another one relays between them.

On a pane of another Rex host, the pane shows the mesh from that computer, which needs the `mesh` command. In a plain SSH pane it shows this computer's.

## Tests

`tests/mesh_spec.lua` covers the pane, and `tests/mesh_interfaces_spec.lua` its Interfaces tab, the call form and the poll of a call. `backend/tests/test_mesh*.py` cover the commands, the protocol and the installer. `MESH_TEST_REX=1` adds real Rex servers.

## Questions, files and replies

Every address accepts the same message format. A message with options or files travels as its own operation, so a recipient refuses what it cannot read instead of silently dropping fields.

```sh
mesh send reviewer "Which layout?" --choice Compact --choice Roomy --file preview.png "Two layouts"
mesh send human "Can we release?" --type question --details checklist.md --reply-channel release
mesh save MESSAGE_ID preview ./review.png
mesh reply MESSAGE_ID "Compact"
```

The optional `content` object in inbox and watch output includes choices, details, facts, links, charts and file metadata. File bytes travel with the message and are scoped to the recipient. Files can total 8 MiB. Saving creates a private file and refuses to replace an existing one. The traffic view shows the message text. Keep secrets out of all fields.

A reply carries `content.reply_to`. It goes to the original registration, or to the reply channel shown on the message. An explicit `--channel` selects a channel you have joined. The original sender must still belong to an offered channel. Board answers go directly to the board. Acknowledgement and answering are independent.

## Cockpit mailbox

Configure the mailbox on just the computer that runs Cockpit. Set `cockpit: human` under `mesh` in config.yaml there and leave it unset on peers. Provision a private `~/.local/state/mesh/cockpit.key` for the two services with 32 random bytes encoded in lowercase hex. Restart Cockpit and Mesh after provisioning. Verify the registration with `mesh list` and inspect `mesh status` for delivery errors. The local adapter connects only to 127.0.0.1 on port 18791. Do not expose this port through a proxy.

The mailbox is a standing participant. Mesh commits an incoming app answer before acknowledging it to Cockpit. The original delivery record determines the destination. A sender that leaves cannot be impersonated by reusing its name. Unroutable answers remain pending and do not hold up later replies. No sender waits for a decision. A Mesh receipt confirms mailbox delivery, while the adapter reports the most recent push outcome separately.
