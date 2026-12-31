# Testing

Tests live in [../tests](../tests). Each one runs in a specific runtime, and its first lines say which.

| Kind | Run with | Examples |
|---|---|---|
| Toolkit and viewers inside Rex | `rex do "$PWD/tests/<name>.lua"` | `ui.lua`, `plugins.lua`, `files_*`, `notes_*`, `ui_bundle.lua`, `ui_read_steps.lua` (coroutines and jobs as Rex runs them), `ui_memory.lua` (memory given back, Linux) |
| The checks of `plugins.lua`, failing also on a Rex call or command inside a frame. `run-all.sh` runs this one | `rex do "$PWD/tests/plugins_io.lua"` | `plugins_io.lua` |
| Pure Lua (plain `lua`/`luajit`) | `lua "$PWD/tests/<name>.lua"` | `ui_host.lua`, `ui_motion.lua`, `ui_query.lua`, `files_watch.lua`, `task_messages.lua` |
| busted specs | `~/.luarocks/bin/busted` from `.config/rex` | `*_spec.lua` |
| Backend (Python) | `python3 -B -m unittest discover -s backend/tests` | each plugin module (`test_tasks_*.py` for the Tasks store), the SSH boot protocol, a reproducible build |
| End to end (Python) | `python3 -B tests/<name>.py` | `tasks.py`, `task_cli.py`, `task_reminders.py` |
| SSH rig (private sshd) | `tests/ssh_rig.py`, then the `*_e2e.py` tests | `task_master_e2e.py`, `task_messages_e2e.py` |
| Screens | `python3 tests/screens.py <plugin> --sizes 46x40,90x28,180x48 --out .tmp/screens` | PNG and text per size |

Run everything with `tests/run-all.sh [lua|py|all]`, which prints one PASS/FAIL line per suite.

Notes:
- A rig folder too deep for macOS socket paths, as in a worktree on an external disk, moves to `/tmp/rexrig-<uid>-<id>` and is deleted when the rig stops.
- Run from `.config/rex` and pass **absolute** paths to `rex do` and `lua`, because tests locate the checkout from their own path.
- Tests that load plugin files without the toolkit add `lib/` to `package.path` themselves, as a Rex session would.
- Fakes inject behaviour through the seams plugins expose: a fake `rex` table (`sys.bind`), `ui.clipboard_writer`, and `watch.new(…, { has_inotify = … })`. Prefer a seam over faking a shell command.

## Planned

The Python end-to-end tests that exercise viewers move to busted specs. Tests of the [Python backend](backend.md) itself stay in Python, next to the backend.
