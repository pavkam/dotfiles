# Agent Tasks

A file-backed tracker for projects, lanes and tasks that agents and people share. **Ctrl+Space T** toggles the board for the focused pane's repository. Usage is in [plugins/tasks/README.md](../plugins/tasks/README.md); this page covers the architecture.

The originating pane supplies an optional `pane_program` alongside its agent and pane names. Each event keeps this program type for display after a rename or disconnect. A claim also saves `owner_program` until release. These fields never identify the owner or route messages. For older entries the viewer asks the agent's Rex pane after it has drawn the name. When that says nothing, the name stays without an icon.

## Parts

| Part | Runtime | Role |
|---|---|---|
| `plugins/tasks/init.lua` | Rex | Actions (`open_tasks`, `task_tracker`, `agent_message`, `task_master`…), board resolution, opening panes |
| `plugins/tasks/viewer.lua`, `messages.lua` | Rex | The live board viewer (Progress, History and Ready), record details and agent messages |
| `plugins/tasks/limits.lua` | Rex | The card that edits time limits, and how durations are read and written |
| `plugins/tasks/images.lua` | Rex | Pictures in the viewer: what the clipboard or a pasted path gives, the `attach_image` and `attachment` requests, and the cached copy that Leaf opens (`dot.tools.clipboard` reads the clipboard) |
| `plugins/tasks/store.lua` | Rex | Request deadlines and error messages shared by the viewer and the Tasks API |
| `plugins/tasks/project` | Python | The command that agents run, linked to `~/.local/bin/project` |
| `backend/rexbackend/tasks/` | [Python backend](backend.md) | The store, run as `python3 <backend> tasks …` where the board lives |

The store package, one module per concern:

| Module | Role |
|---|---|
| `__init__` | Handles requests, `--resolve`, `--digest`, `--stdio`, `--peer`, `--mesh`, `--mesh-answer`, `--mark-master` and the reminder clock |
| `engine`, `scheduling`, `coordination`, `timeline`, `values` | Board logic, one locked snapshot per request |
| `restructure` | Merging projects and lanes and compacting a project: items change parent with their IDs, a lane or project is replaced by a structural marker, and events are rewritten or purged |
| `files`, `jsonx` | The board on disk: `.tasks/` JSON documents in the exact bytes the earlier Lua store wrote, a redo journal, symlink-safe paths |
| `attachments`, `clipboard` | Images as artifacts: validation by content, the files in `.tasks/.attachments/`, parts for a link with small requests, and the image on the clipboard of the computer that runs `project attach --clipboard` |
| `repository` | Which board a directory uses, and the repository identity cross-host boards share |
| `boards` | Which board a pane opens, and the boards offered to choose from (`--boards`) |
| `remote` | Boards on other computers over mesh |
| `assignment`, `inquiries` | Mesh task assignments, queued decision questions and verified replies |
| `transport`, `discovery`, `peer` | Boards over SSH, master discovery, Codex peers |
| `reminders` | Deadline clock, one per board, under a `flock` on `.clock-2` |
| `timeouts` | Time limits of blocked, in progress and in review tasks: settings, timers, warnings and the return to todo |
| `system` | Processes from argument lists, atomic writes, `flock(2)` locks |
| `cli` | The `project` command. Finds the caller's pane, calls the `task_tracker` action and tells people through [Mesh](mesh.md) |

## The project command

`project` calls the `task_tracker` action rather than the store, so names, labels, held messages and shared boards work the same for every client. The command adds what an action can't do:

- It proves the caller. It asks the running mesh who runs it, and Mesh asks the kernel. Without a registration it takes `REX_BLOCK`, except in Codex. It never starts Mesh.
- It names the board of its own working folder. The action only knows the folder of the pane.
- It waits longer than the 30 seconds of an action, by asking again.
- It sends the handoff messages after the board has saved the change. A message that fails is reported in `told` and never undoes or repeats the change.

## Data

- **Board:** `.tasks/` at the root of the repository's main worktree (shared by every worktree), or the nearest `.tasks` above the directory outside Git.
- **Registry and state:** `$XDG_STATE_HOME/rex/tasks`. `known.json` there notes the board each agent block last wrote to or a person picked for it, with the pane's directory at that time, and the boards used on this machine. The viewer sends `locate` with its first read and gets the chosen board back as `located`, so finding it costs no extra process. Master boards live in `$XDG_DATA_HOME/rex/tasks/boards`. The `tasks` section of `~/.dotfiles/config.yaml` holds the host identity (`origin`), the master and the ssh config. Lua reads it from the JSON copy that new shells keep in `~/.cache/dotfiles/config.json`.
- **Locks:** `flock(2)` on `.tasks/.lock`, the same lock `flock(1)` and `lockf(1)` take, so older clients can share a board.

## Placement

```mermaid
flowchart TB
  subgraph L["1 · Local pane"]
    la["init.lua / viewer"] -->|"python3 backend tasks …"| ls[("store → .tasks/")]
  end
  subgraph R["2 · Pane on Rex host B"]
    ra["init.lua (your machine)"] -->|"Rex bundle: viewer + backend/"| rv["viewer (on B)"]
    rv -->|"python3 ~/.cache/rex/plugins/&lt;hash&gt;/backend tasks …"| rs[("store on B → B's .tasks/")]
  end
  subgraph S["3 · Plain ssh pane"]
    sa["init.lua"] -->|"dot.backend: ssh box python3 -c boot &lt;sha&gt; tasks --resolve"| sb[("box")]
    sv["viewer (local)"] -->|"python3 backend tasks (proxy)"| sp["transport"]
    sp -->|"ssh box python3 -c boot &lt;sha&gt; tasks --stdio"| ss[("shipped store on box → box's .tasks/")]
  end
```

| Placement | Store runs | Code arrives | Needs on the far side |
|---|---|---|---|
| Local | here | disk | `python3` |
| Rex host | there | Rex bundle (cached by hash) | Rex, `python3` |
| Plain SSH | there (a local store proxies) | zipapp shipped once by SHA (`dot.backend` from Lua, `transport` from the store) | `python3` |
| Board on another computer | there, started by its mesh daemon | disk | Mesh |
| Tasks master | there, over SSH | shipped by the calling store | `python3` |

The local proxy qualifies the far side's block IDs (`block:…@host`) and adds the route the viewer shows. The tab divider shows the route: where the pane runs, a **Mesh** or **SSH** arrow, and the board host.

## Boards over mesh

```mermaid
sequenceDiagram
  participant P as Local store
  participant A as Mesh daemon here
  participant B as Mesh daemon on hub
  participant S as Store on hub
  P->>A: board {host: hub, request}
  A->>B: board {id, request}, over the links between them
  B->>S: tasks --mesh <origin>, request on stdin
  S-->>B: {result} or {error}
  B-->>P: the same, back along the links
```

- Mesh supplies the origin and passes the rest on unread. The store on the hub compares the repository identity in the request with the boards that computer has. Folders in a request are dropped, so a request reaches only existing boards. Every linked computer has access, without a list. With projects in two clones it refuses, because an ID could mean either.
- Board events carry the agent's block as `block:…@origin`. The computer is certain. The block is what the store there says, as on a local board.
- A request has an ID. When a reply is lost, the daemon asks again with the same ID and the hub returns the first result. A daemon that stops first finishes the requests it has. Only one that is killed can forget a request, and then a change can happen twice. The caller gives up after 14 seconds.
- A long poll becomes several of 6 seconds, because one reply over mesh has 12.
- The daemon replies `away` when nothing was sent and `lost` when a change may have happened.
- A reply has to fit one mesh frame of 1 MiB. Images go in parts, see [Attached images](#attached-images).
- `remote.notify` hands notices to the local daemon, which puts them into the agent's Mesh mailbox as `project@<hub>`, at most 10 in five minutes for one agent.

### Task assignments and decisions

The board resolves a Mesh target before acquiring its write lock. It stores the assignment on the task and one outstanding request in `.board.json`. The clock looks up a default recipient of `human` for an unaddressed decision, saves that registration under the lock and sends outside the lock. A retry uses the same message ID, mailbox ID and host. No command waits for a decision.

The CLI inbox and Cockpit's retained notice route both identify the original board and message. Mesh verifies the replying registration and forwards `board-answer` to that host. The board finds the message in its own records, checks the assignee and host, and applies the answer under its lock. A decision must also match both the task version and the coordinator event. The normal decision handoff writes the comment and updates the task together. An ordinary assignment reply only adds a comment. A bounded list of receipts points to comments so a repeated answer can return its original result.

## Requests over SSH

```mermaid
sequenceDiagram
  participant V as Viewer or action (Lua)
  participant P as Local store (python3)
  participant M as Master or ssh host
  V->>P: tasks <block> <agent> [--viewer], request on stdin
  alt local board
    P-->>V: reply
  else ssh pane or master
    P->>M: ssh … python3 -c boot <sha> tasks --stdio (envelope on stdin)
    opt first contact
      M-->>P: exit 75 rex-backend-missing
      P->>M: python3 -c boot <sha> --install (base64 zipapp)
      P->>M: the request, which has not run yet
    end
    alt whole reply
      M-->>P: {protocol, result} or {protocol, error}
      P-->>V: result, block IDs qualified, route added
    else a write without one, unless it surely never arrived
      P-->>V: error: check the board before you repeat a change
    else a read, or a write that never arrived
      P->>P: look for the master once more, ask there
    end
  end
```

- **Protocols:** 2 for ssh panes (the caller names the repository path), 3 for the master (the caller sends its repository identity and the master picks the board). Older peers that speak 1 or 2 are still answered.
- **Unreachable master:** a request goes to a newly found master once. Without one, reads come from this checkout's copy, marked read-only with the time of the last successful sync, and writes fail with "nothing was changed".
- **A lost reply:** a write is sent again only when it surely never ran: ssh is not installed or had no session, by its own log (`ssh -E`, which the other computer can't write to), or the far side named a missing python3 or backend before it ran anything. An exit code alone, such as 75, 127 or 255, proves nothing. After any other end without a whole reply it fails with "Check the board before you repeat a change" and goes nowhere else. The comment editor sends a request ID, so that repeating it by hand makes one comment. The board remembers the last 200 of these.
- A shipped store ships itself onward (a request from an SSH host to the master), so the zipapp carries `boot.py`.

## Attached images

An image is an ordinary artifact of kind `image` with the location `attachment:<stored name>`, and its bytes live outside the journaled documents in `.tasks/.attachments/<16 hex of the SHA-256>-<name>` on the board host. `attach_image` runs under the board lock like every write: it checks the item and version, the magic bytes (PNG, JPEG, GIF, WebP, BMP, TIFF, HEIC; an SVG and the rest are refused), the 20 MiB per image and 200 MiB per board limits, writes the file, and only then adds the artifact, removing a new file when that fails. `files.classify` knows `.attachments` as a directory that is neither an item nor an error, and the scanner refuses it when it is a link. A new board's `.gitignore` of `*` covers it, and the folder has its own.

Files that lose their last reference are named in `Board.swept` by `detach`, `delete` and `compact` and removed after the change has been published (`files.transaction`), so a failed request never loses an image. A compaction also clears files no artifact names and stale uploads older than an hour. Merges only move artifacts. Readers never see the bytes in lists: `artifacts` and `screen` rows carry `attachment: {name, size, mime}`. The `attachment` read returns the bytes, whole or as a slice with `offset` and `length`.

Big images and small links. Over SSH (plain panes and the master) an image is one request in, and one reply out, with `transport.ssh_timeout` growing with its size. One mesh frame and one Rex action (1 MiB of arguments) are smaller than the 28 MB of a 20 MiB image, so `attachments.parts` cuts such a request into `attachment_part` pieces that the board appends to `.attachments/.incoming-<upload>` (a piece may be repeated, one out of order is refused), then finishes with `attach_image` naming the `upload`. `remote.forward` does this for boards on other computers and reassembles a read from slices, and `project attach` and `project attachment` do it toward Rex.

## Restructuring a board

`merge_projects`, `merge_lanes` and `compact` change the shape of a board in one transaction, so they use the same lock, journal and forwarding as any write. Three pieces of the store exist for them:

- **Moved files.** An item keeps its ID when its parent changes. `Board.moved` names the items whose file has to move: `files.collect` deletes the old document and writes the new one in the same journal, and records the new fingerprint, so reading the board never sees a user edit. Comments follow their parent's directory.
- **Edited events.** An event that names the old project, lane or parent is rewritten in place, and `Board.rewritten` makes `collect` write its history batch again. An event that only describes a removed item is purged like the events of a deleted project, and `db.index` is reset so that readers do not see it.
- **Markers.** A removed project, lane or comment leaves the structural marker that `delete` leaves, in `removed_files`, so IDs are never reused and tree cursors stay valid. `event_floor` keeps the revision from going back after a compaction.

A compaction removes every event of the project and then logs one `compacted` event, so History explains itself. Items lose their own events, so the title of a subject comes from the item when the audit has none (`timeline.title_at`).

A lane names its lead in the fields `lead`, `lead_endpoint`, `lead_id` and `lead_host`, the way a task names its assignee, resolved before the transaction by `local_request`. `team.guard` gives a lane lead the lead's rights for tasks of that lane, except integrating and closing. `timeouts.lead_for` picks who hears the second time limit alert.

## Reminder clock

A request that changes reminders, and any wait or poll, makes sure the board's clock runs. A detached `tasks --supervise <board>` takes a non-blocking `flock` on `.tasks/.clock-2` and exits when another clock holds it. The clock sleeps until the next deadline or a change of `.clock`, takes the due steps of [time limits](#time-limits), publishes due reminders to the inbox and delivers notices and requests over Mesh. It exits when no work remains. It commits delivery state before sending and retries an unreachable mailbox or a missing receipt every 30 seconds up to 20 times for reminders. Assignment and decision requests use increasing intervals for about a day. Mesh deduplicates retries by ID.

- **Older clocks** hold `.clock` and know no time limits. One can run beside the new clock until it has no work left. Both mark a delivery under the board lock before they send it, so nothing goes out twice.
- **Updates:** before each tick the clock compares its code on disk with what it runs. After a change it ends and starts the new code.
- **Failures:** after a failed tick, such as a busy lock, it waits 5 seconds, then twice as long each time up to 5 minutes. It gives up after 20 failures in a row, and the next request starts it again. It ends when the board is gone.

## Time limits

`timeouts` in `.board.json` holds one timer per timed task: the event ID that brought it into its effective status, the owner, the start, the limit, the next deadline and the stage with its event and recipient. Every write, tick and delivery rebuilds the list from the items and the audit under the board lock, so file edits, prerequisites and older clients need no hooks. A stage survives only while the status entry, the owner and the passed limit do.

- **Steps:** a tick takes at most one step per task and sets the next deadline 10 minutes after that. An outage never skips a step.
- **Audit:** a warning is an event on the task that raises the board revision and leaves the task's version alone, so reviews of that version stay valid. The return is an ordinary update by `Tasks`, with the usual return count.
- **Messages:** `timeout_notices` is a queue of its own. A warning is checked against its timer before each attempt and dropped when the task has moved on. The message about a return always goes out. Finished entries stay for a week for the inbox.
- **Existing boards** have no timers. The first read, or `tasks --resume <board>`, starts the clock, and long overdue tasks begin with the owner's warning. A read also starts it when an older client left the timers outdated.
- **A copy** that is read while the master is unreachable never starts a clock.
- **Settings** are fields of the project and lane documents, there only when set. `set_limits` is trusted from a viewer only, like `block` and `decide`. Other writes follow the team rules.

## Tests

- `backend/tests/test_tasks_boards.py`: which board a pane opens and the list of boards.
- `backend/tests/test_tasks_cli.py`: the `project` command with the real store and a real mesh daemon, behind a fake `rex`.
- `backend/tests/test_tasks_mesh.py`: one board for agents on two computers, with two real daemons and clones, and what another computer cannot do.
- `backend/tests/test_tasks_assignments.py` covers reservations, decision versions, mailbox identity, retries and phone replies after inbox expiry.
- `backend/tests/test_tasks_timeouts.py`: every step of a time limit at a controlled time, settings and permissions, delivery, and real clocks beside an older one and after an update.
- `backend/tests/test_tasks_attachments.py`: image storage, formats, limits, housekeeping on detach, delete, compact and merge, parts, and the clipboard tools (fakes).
- `backend/tests/test_tasks_restructure.py`: merging, compacting and lane leads on real boards, including the files they leave.
- `backend/tests/test_tasks_*.py`: files and JSON bytes, the engine on historical boards, coordination and reminders (including the detached clock), discovery, repository location and identity.
- `tests/tasks.py`, `tests/task_*.py`: the CLI end to end, with faked `ssh` and `rex` for transport and masters.
- `tests/task_*_e2e.py` on the [SSH rig](testing.md): the master and messages over a real sshd, shipping the backend into each sandbox.
