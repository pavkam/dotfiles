# Start menu

Opens a repository, a command or a recent agent session from a new shell. The README covers [setup and use](../../../README.md#start-menu).

## Parts

| Part | Runtime | Role |
|---|---|---|
| `shell/start-menu.zsh` | Zsh | Decides when to open, runs the viewer or the terminal menu, then acts on the choice |
| `viewer.lua` | Rex | The menu in the shell's own pane, built on [lib/ui](../lib/ui/README.md) |
| `items.lua` | Pure Lua | The groups and their order, which rows to list and what a search finds, in ranked order |
| `cat.lua` | Rex | The animated cat in tall panes |
| `backend/rexbackend/start_menu.py` | Python [backend](backend.md) | The menu section of config.yaml, repository and session scans, the scan cache, remembered choices |
| `backend/rexbackend/glyphs.py` | Python backend | Reads the glyph registry of `lib/ui/theme.lua` for the terminal menu |
| `backend/rexbackend/settings.py` | Python backend | Reads `~/.dotfiles/config.yaml`, shared by every tool |
| `shell/start-menu.py` | Python | The terminal menu for shells outside Rex, on the same backend module |

Home and the dotfiles checkout come from the backend, not from the settings. They stay on top of the folders and don't count towards `repositories.count`.

## Groups of your own

`menu.groups` (and `menu.items`, which make one group called Shortcuts) hold the entries. The backend answers with `pinned` (Home) and `groups`, each with an `id`, `title`, `icon`, `position` (`top` above the folders, `bottom` below the sessions) and `items`. An item has `name`, `description`, `icon`, `color` (a 256-colour number, named in the settings), `tag`, `cwd`, `run` and, for the terminal menu, `key`. The viewer draws the groups in this order: top groups, folders, sessions, bottom groups. Each group is a list section, so digits, search and arrows treat them as one list. Two groups can sit side by side from 120 cells and three from 168 (`items.columns_from`); `items.plan` counts every entry of every group before it adds repositories. An item's `icon` is a name from the registry (`folder`, `rocket` …) or a glyph to show as it is; the backend passes it on as written and each menu resolves it. The viewer writes no symbol into a string: it takes them from `ui.glyphs` (`G.codex + title`, `G.dirty + n`), so a glyph that overhangs its cell in a Nerd Font brings its own space (see [lib/ui](../lib/ui/README.md)). The terminal menu lists the top groups first, as pinned rows, and shows the description under the name.

## Symbols: one table

Every symbol of the menu is a kind of the glyph registry in `lib/ui/theme.lua`: its Nerd Font, unicode and ascii variants and the room around it. Nothing else keeps a table of symbols.

- The backend sends no glyph. A repository comes with its `kind` (`python`, `rust` … from `detect_kind`) and a 256-colour `color`. The viewer draws `G["proj_" .. kind]` and falls back to `proj_git`. The project kinds `proj_expo` … `proj_git` are in the registry, with two-letter markers (`rn`, `ts`, `py` …) in the unicode and ascii sets.
- `glyphs.py` parses the registry with the standard library (no Lua needed): `glyphs.text(kind, set)` is the bare glyph, `glyphs.pad` the glyph and its room, `glyphs.join(kind, text, set)` glyph, room and text, `glyphs.between(kind, left, right, set)` a separator between two texts. `tests/test_glyphs.py` checks every kind and its spacing against what Lua makes of the registry.
- The terminal menu writes no symbol in code. `icons: true` draws the Nerd Font set and `icons: false` the unicode set, as the Rex viewer does, because the marks it always drew (`❯`, `↑`, `├`, `●`) are unicode. Only box drawing, the cat and prose punctuation (`…`) stay in its source. `tests/test_glyph_lint.py` fails on any other symbol in `shell/start-menu.py` or `start_menu.py`, also when it is spelled as `"\uf002"`.
- A symbol the menu needs and the registry lacks is appended to `theme.lua` with a kind of its own (`caret`, `key_tab`, `pill_left`, `pill_right`), never written into a string.

## From choice to shell

A viewer can't change the shell's folder, so the shell does it:

1. `start-menu` runs `rex do viewer.lua` in its own pane when `REX_BLOCK` is set and tmux isn't in between. It passes the path of a result file.
2. The viewer paints at once, reads the last scan (`list`) and then a fresh one (`scan`) in the background. Keys pressed before the first rows wait for them. A failed scan keeps the rows and says why. If `list` fails, the viewer ends with its error.
3. On a choice it sends `{agent, choice}` to `pick` and ignores further keys until the reply. `pick` saves the agent for that repository (worktrees share their repository's) and as the last one used, and prints the folder, the command and, for menus that opened by themselves, `close`. The viewer writes those lines to the result file and closes. If saving fails, it stays open and writes no file. Leaving for the shell after choosing another agent saves that choice before the viewer ends.
4. The shell changes folder and runs the command. Without a result file it stays at the prompt.

If the viewer can't run, the shell opens the terminal menu instead. The reason is in `${XDG_STATE_HOME:-~/.local/state}/start-menu/rex.log`.
