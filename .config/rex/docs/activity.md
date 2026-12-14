# Activity

A system monitor for the machine a pane is on. **Ctrl+Space A** opens tabs for Overview, Processes, Ports, CPU, Memory, Network, Cycles, Events and Wall. Agents use `activity_processes`, `activity_ports` and `activity_signal`.

## Parts

| Part | Runtime | Role |
|---|---|---|
| `init.lua` | Rex | Actions, choosing the pane's machine (`ui.host.where`), agent calls |
| `viewer.lua` | Rex | Tabs and charts. Samples come from one `sh` script per interval (Linux: `/proc`; macOS: `ps`, `netstat`, `top`) and `nettop` on macOS |
| `processes.lua` | Rex → sh | The pane's process tree or the busiest processes, open files, signals |
| `ports.lua` | Rex → sh | Listening ports, and Rex port forwards (`rex forward ls/new/close`) |
| `agent.lua` | Rex | Plain tables for the agent actions |

## Placement today

```mermaid
flowchart LR
  v["viewer.lua"] -->|"local: /bin/sh -c &lt;sample script&gt;"| here["this machine"]
  v -->|"ssh: ui.host.command → ssh … sh -c &lt;sample script&gt;"| box["SSH host"]
  v -->|"rex forward …"| rex["Rex server"]
```

| Placement | Viewer runs | Samples come from |
|---|---|---|
| Local | here | local `sh` scripts |
| Rex host | there | that host's `sh` scripts |
| Plain SSH | here | `sh` scripts over SSH, every interval |

A remote host needs only `sh` and its usual tools (`ps`, `ss`/`netstat`, `/proc`).

## Planned

The samplers become the `activity` package of the [Python backend](backend.md). One request per interval returns everything a tab needs, and the blob is sent once per host instead of a script on every refresh.
