# Activity

A system monitor for the machine a pane is on. **Ctrl+Space A** opens tabs for Overview, Processes, Ports, CPU, Memory, Network, Cycles, Events and Wall. Agents use `activity_processes`, `activity_ports` and `activity_signal`.

## Parts

| Part | Runtime | Role |
|---|---|---|
| `init.lua` | Rex | Actions, choosing the pane's machine (`ui.host.where`), agent calls |
| `viewer.lua` | Rex | Tabs and charts, parsing one `activity sample` round per interval; `nettop` on this Mac |
| `processes.lua` | Rex | The pane's process tree or all your processes from one `activity pass` per refresh; signals |
| `ports.lua` | Rex | Listening ports from `activity ports`, mapping editor, confirmation and removal |
| `forward.lua` | Rex | Routes a remote sidebar's request to the viewing Mac and starts the native Rex tunnel there |
| `agent.lua` | Rex | Plain tables for the agent actions, from `activity ps` and `activity listeners` |
| `backend/rexbackend/activity.py` | pane's machine | Every reading: `/proc` on Linux, stock tools as argument lists on macOS |

## Placement

All work on the pane's machine is the `activity` module of the [Python backend](backend.md), run through `dot.backend`: one process per refresh, never a shell.

```mermaid
flowchart LR
  v["viewer.lua · processes.lua · ports.lua · agent.lua"] --> r["dot.backend"]
  r -->|"local: python3 &lt;backend&gt; activity …"| here["this machine"]
  r -->|"Rex host: backend in the bundle"| rexhost["host B"]
  r -->|"ssh: boot.py + SHA-named zipapp"| box["SSH host"]
  v -->|"nettop (this Mac only)"| here
  v -->|"kill (signals)"| here & box
```

| Command | Answers | Linux | macOS and others |
|---|---|---|---|
| `sample <interval> <network> <wide>` | one dashboard round | `/proc` twice, 100 ms apart, so the first round has rates; `ss -tanpH` for connections | `top -l 2` in the background while `sysctl`, `vm_stat`, `netstat`, `ioreg` and `ps` run |
| `pass <scope> <root> <uid> <known> <again> <metrics> [<cwd> <previous> <shared> <any>]` | one Processes refresh | the pane's tree, command lines, folders and metrics from `/proc` | `ps` for the tree and command lines, `lsof` for folders |
| `ports <system> <session> [remote]` | listeners and this session's forwards | `ss -H -lntup`, else `lsof` | `lsof -F`, else `ss` |
| `ps`, `listeners` | the agent snapshots | `ps`; `ss` or `lsof` | the same |

- Replies are the sectioned text the viewers already parse (`@@name` lines between sections), so a whole tab arrives in one reply.
- Over SSH the `session` scope finds the pane's own shell: an interactive shell under `sshd` whose `SSH_CONNECTION` carries the local ssh client's port, else the newest one, keeping the shell chosen before while it qualifies.
- Signals stay a direct `kill` argv (through the remote login shell over SSH): one word list with nothing to parse, so routing it through the backend would only add a Python start to an interactive key press.
- `nettop` describes only this Mac and can take seconds, so it remains its own job on its own cadence.

| Placement | Viewer runs | Readings come from |
|---|---|---|
| Local | here | `python3 <backend> activity …` from the checkout |
| Rex host | there | the backend folder carried in the Rex bundle |
| Plain SSH | here | the SHA-named zipapp, shipped once per host, one request per interval |

A remote host needs only `python3` and its usual tools (`ps`, `ss` or `lsof`; `/proc` on Linux).

### Port mappings

For a local session, Ports runs `rex forward new -L` directly. For another Rex host, the opening action passes the server name and viewing app's client ID and label to the bundled sidebar. On Save the sidebar calls `activity_forward` on that Mac over Rex. Both computers must list each other as Rex hosts. The action checks the client ID and starts `rex -S HOST forward open --url-only` on loopback in the original remote session.

Rex returns the actual port, including when it chooses one automatically. The sidebar retires an old mapping only when the new one is proven to be its own: by the process that opened a local forward, or by the port the viewing Mac confirmed. Without proof both stay open and the sidebar says so. Closing the sidebar leaves the tunnel running. Unmap closes its block in the remote session.

## Cadence

Every recurring reading is a [query](../lib/ui/README.md#queries) of the page that shows it, keyed by the machine it comes from. The dashboard samples every interval (at least every 2 s over SSH). Processes, Ports and process details refresh every 2 s. All of them read five times less often after 15 s without keys and every 30 s while hidden, and wait longer after each failure. A new round starts only when the previous one has finished.

- Rates, histories and events are built in `viewer.lua` from the rounds in order. Another machine starts them afresh.
- A failure keeps the last readings of this machine and names the reason. The readings of another machine leave the screen, so nothing outdated can be acted on.
- On macOS, `top` and `nettop` measure for a while. The divider treats that as waiting. It moves for the first round, for **Ctrl+R** and for a reading that is slow.
