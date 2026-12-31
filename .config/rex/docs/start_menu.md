# Start menu

Opens a repository, a command or a recent agent session from a new shell. The README covers [setup and use](../../../README.md#start-menu).

## Parts

| Part | Runtime | Role |
|---|---|---|
| `shell/start-menu.zsh` | Zsh | Decides when to open, runs the viewer or the terminal menu, then acts on the choice |
| `viewer.lua` | Rex | The menu in the shell's own pane, built on [lib/ui](../lib/ui/README.md) |
| `items.lua` | Pure Lua | Which rows to list and what a search finds, in ranked order |
| `cat.lua` | Rex | The animated cat in tall panes |
| `backend/rexbackend/start_menu.py` | Python [backend](backend.md) | Config, repository and session scans, the scan cache, remembered choices |
| `shell/start-menu.py` | Python | The terminal menu for shells outside Rex, on the same backend module |

Home and the dotfiles checkout come from the backend, not from the settings. They stay on top and don't count towards `repositories.count`.

## From choice to shell

A viewer can't change the shell's folder, so the shell does it:

1. `start-menu` runs `rex do viewer.lua` in its own pane when `REX_BLOCK` is set and tmux isn't in between. It passes the path of a result file.
2. The viewer paints at once, reads the last scan (`list`) and then a fresh one (`scan`) in the background. Keys pressed before the first rows wait for them. A failed scan keeps the rows and says why. If `list` fails, the viewer ends with its error.
3. On a choice it sends `{agent, choice}` to `pick` and ignores further keys until the reply. `pick` saves the agent for that repository (worktrees share their repository's) and as the last one used, and prints the folder, the command and, for menus that opened by themselves, `close`. The viewer writes those lines to the result file and closes. If saving fails, it stays open and writes no file. Leaving for the shell after choosing another agent saves that choice before the viewer ends.
4. The shell changes folder and runs the command. Without a result file it stays at the prompt.

If the viewer can't run, the shell opens the terminal menu instead. The reason is in `${XDG_STATE_HOME:-~/.local/state}/start-menu/rex.log`.
