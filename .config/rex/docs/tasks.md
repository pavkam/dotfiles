# Agent Tasks

A file-backed tracker for projects, lanes and tasks that agents and people share. **Ctrl+Space T** toggles the board for the focused pane's repository. Usage is in [plugins/tasks/README.md](../plugins/tasks/README.md); this page covers the architecture.

## Parts

| Part | Runtime | Role |
|---|---|---|
| `init.lua` | Rex | Actions (`open_tasks`, `task_tracker`, `task_project`, `agent_message`, `task_master`…), board resolution, opening panes |
| `viewer.lua`, `messages.lua` | Rex | The board viewer (Progress, Lanes, Tasks, History, Timeline…), and agent messages |
| `store.lua` | plain lua + luaposix | Entry point for actions, viewers and SSH authorities (`--resolve`, `--digest`, `--stdio`, requests on stdin) |
| `engine`, `scheduling`, `coordination`, `timeline`, `task_values` | plain lua | Board logic, one locked snapshot per request |
| `files.lua` | plain lua | The board on disk: `.tasks/` JSON documents, redo journal, symlink-safe paths |
| `transport`, `discovery`, `peer`, `project` | plain lua | Cross-host boards, master discovery, Codex peers, shared projects |
| `reminders.lua`, `reminder_timer.lua` | plain lua / Rex | Deadline clock, one per board, under a `flock` on `.clock` |
| `tasks_system.lua`, `rocks.lua` | plain lua | Process and file layer ([dot.sys](dot-sys.md)), luaposix loading |

## Data

- **Board:** `.tasks/` at the root of the repository's main worktree (shared by every worktree), or the nearest `.tasks` above the directory outside Git.
- **Registry and state:** `$XDG_STATE_HOME/rex/tasks`. Master boards live in `$XDG_DATA_HOME/rex/tasks/boards`. `~/.config/rex/task-boards.json` holds the host identity and board aliases.
- **Locks:** `flock(1)`/`lockf(1)` on `.tasks/.lock` (see [dot.tools.lock](dot-sys.md#tools)).

## Placement today

```mermaid
flowchart TB
  subgraph L["1 · Local pane"]
    la["init.lua"] -->|"lua store.lua --resolve"| ls[("store → .tasks/")]
    lv["viewer (local)"] -->|"lua store.lua &lt;block&gt;, JSON on stdin"| ls
  end
  subgraph R["2 · Pane on Rex host B"]
    ra["init.lua (your machine)"] -->|"Rex bundle: viewer + every tasks/*.lua + lib/dot"| rv["viewer (on B)"]
    rv -->|"lua ~/.cache/rex/plugins/&lt;hash&gt;/store.lua"| rs[("store on B → B's .tasks/")]
  end
  subgraph S["3 · Plain ssh pane"]
    sa["init.lua"] -->|"ssh box sh -c &lt;find repository root&gt;"| sb[("box")]
    sv["viewer (local)"] -->|"lua store.lua (local, proxies)"| sp["transport.lua"]
    sp -->|"ssh box sh -c 'exec lua ~/.config/rex/plugins/tasks/store.lua --stdio'"| ss[("installed store on box → box's .tasks/")]
  end
```

| Placement | Store runs | Code arrives | Needs on the far side |
|---|---|---|---|
| Local | here | disk | — |
| Rex host | there | Rex bundle (cached by hash) | Rex, `lua`, luaposix |
| Plain SSH | there (a local store proxies) | **must be installed** | these dotfiles, `lua`, luaposix |
| Named or shared board | on the Tasks master, over SSH | installed on the master | same as plain SSH |

The tab divider shows the route: where the pane runs, an **SSH** arrow, and the board host.

## Planned

The store moves into the [Python backend](backend.md) as the `tasks` package. All three placements then call `python3 <blob> tasks <op>` on the board's machine, the local proxy step disappears, and only `python3` is required there. The board format and locks stay compatible.
