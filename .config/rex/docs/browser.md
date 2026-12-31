# Browser

Opens web pages in [Terminal Browser](https://terminal-browser.sh/) beside the pane. **Ctrl+Space B** shows or hides this tab's browser and **Ctrl+Space U** opens the URL picker, with pinned and recent addresses.

## Parts

| Part | Runtime | Role |
|---|---|---|
| `init.lua` | Rex | Actions, keeping the browser pane attached to its tab (minimise and restore) |
| `viewer.lua` | Rex | The URL picker, opening tabs through `terminal-browser`, port forwards for SSH panes |
| `backend/rexbackend/browser.py` | Python [backend](backend.md) | Address history in SQLite (`$XDG_STATE_HOME/rex/browser.sqlite3`) |

## Placement

```mermaid
flowchart LR
  v["viewer.lua (picker)"] -->|"python3 backend browser &lt;op&gt;"| h[("browser.sqlite3")]
  v -->|"terminal-browser new-tab"| tb["Terminal Browser"]
  v -->|"plain ssh pane: ui.host.forward (ssh -O forward)"| fw["localhost:port on the SSH host"]
```

| Placement | Picker runs | Browser runs | localhost means |
|---|---|---|---|
| Local | here | here | this machine |
| Rex host | there | there (the backend arrives in the bundle) | that host |
| Plain SSH | here | here | the SSH host, through a forward on the pane's own connection, cancelled when no tab shows it |
| Container on this machine | here | here | refused, since this browser can't reach it |

The picker follows the direct host of the pane, the one its badge shows. It doesn't look for an `ssh` or a container started inside an SSH session. From there localhost means the first SSH host.

## Opening a page

An open runs in the background, one at a time. For an address that means the machine itself, such as `localhost`, `127.0.0.1` or `0.0.0.0`, the picker looks the work pane up again and opens nothing if it is on another host than the one shown. After making a forward it checks once more, and a page that does not open takes its forward with it. **Esc** stops an open until the page is asked for.

Once the page is open the address is saved. If that fails, the picker stays and **Enter** only saves the address. Without an answer from the browser the page may be open, so the picker says so and leaves it to you to open it again. **Open on** followed by this computer's name in Actions skips the work pane's host. **External browser** refuses the localhost of an SSH pane, because the picker can't tell when that page closes and its forward can go.

A small process ends each forward when no browser tab shows its port. It waits through failed looks and gives up after six in a row.

## History store

The address history is the `browser` module of the [Python backend](backend.md), run through `dot.backend` where the picker runs. History stays local to the machine whose browser is used.

Changes run in the background in the order they were asked for. `pin` and `unpin` name the wanted state, so repeating one changes nothing. A change whose reply was lost can still arrive later: a late `remove` deletes an address that was added again meanwhile, and a late `add` brings a removed one back.

## Listeners

The picker reads the servers listening on the work pane's machine every 10 seconds, separately for each machine. When `ss` or `lsof` fails or is missing, the heading says so and the last rows stay.
