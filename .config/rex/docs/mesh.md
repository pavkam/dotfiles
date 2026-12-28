# Mesh

**Ctrl+Space M** opens the pane. Agents use the `mesh` command and never the pane.

| Tab | Shows |
|---|---|
| Nodes | Every computer, how it is reached, and its agents with their role and unread mail |
| Channels | Every channel with its agents, its messages of the last day and what it is for |
| Traffic | The messages of the last 24 hours that this computer sent, received or passed on, with how far each got. It lists the latest 200 |

**Enter** opens an item in its own pane, or folds a computer. **Ctrl+D** opens a computer, with its route and any problem in full. **Ctrl+C** copies the whole message. **F5** starts a stopped mesh, or restarts one that still runs older code. The pane reads every two seconds, and less often when nobody uses it or sees it.

## Parts

| Part | Runtime | Role |
|---|---|---|
| `init.lua` | Rex | The action and its key |
| `viewer.lua` | Rex | The tabs and the details pane |
| `model.lua` | Rex | What the pane says about a reply. No reads, no widgets |
| `mesh` | Python | The command that agents run, linked to `~/.local/bin/mesh` |
| `backend/rexbackend/mesh/` | Python ([backend](backend.md)) | The commands and the daemon behind them |

The backend modules: `cli` (arguments and output), `service` (daemon and its socket), `directory` (agents, channels, mail), `store` (SQLite), `network` (links and routes), `rex` (panes and forwards), `identity` (who runs a command) and `overview` (what the pane shows).

## Why agents run a command and not an action

- An action cannot stream, and agents receive their mail from `mesh watch` as it comes.
- An action runs in the Rex server, for whatever block it is told. Mesh gives an ID only to the process that proves it, and the kernel names the process at the other end of the daemon's socket.
- Configuration code gets no events and has 30 seconds, so the links between computers need a process of their own.

## Links

One daemon dials the others through `rex forward`, one forward for each host in `rex hosts`. The forward uses the same local path every time, so Rex takes over one that a sleeping computer left behind. It ends with the daemon, also when the daemon is killed.

## What the pane can see

The daemon keeps who wrote to whom, when, and how far it got, for a day. The text stays in the mailboxes. It is gone when the agents at both ends have left, and a computer that only passes a message on never stores it. A message between two other computers with their own link does not show here.

On a pane of another Rex host, the pane shows the mesh from that computer, which needs the `mesh` command. In a plain SSH pane it shows this computer's.

## Tests

`tests/mesh_spec.lua` covers the pane. `backend/tests/test_mesh*.py` cover the commands, the protocol, earlier releases and the installer. `MESH_TEST_REX=1` adds real Rex servers.
