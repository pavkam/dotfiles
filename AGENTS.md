# Agent guide

## Maintain the shared setup

- Start with `git status --short`. Preserve existing local edits, backups, and unrelated changes.
- Add settings that are intentionally shared and useful on a fresh machine. Prefer small, reviewed configuration files and portable paths. Keep project-specific settings in the project that uses them.
- Use `install.sh` as the source of truth for packages and installation paths. Reuse its linking and backup logic for managed files. When adding or removing a tool, check its installer entries, configuration links, shell hooks, and README references together.
- Keep the package list tied to tools the setup uses. For local package cleanup, check installed dependents and actual usage before removing software.
- Keep startup files lightweight. Put interactive shell behavior in `.zshrc` and keep `.zshenv` focused on environment setup needed by scripts as well as interactive shells.
- Keep README examples and screenshots aligned with the current setup. Review screenshots for private data and remove outdated images when the setup changes.
- Put agent guidance that should reach every machine in `.agents/instructions` (Rex-only rules under `rex/`), which agents load through a session-start hook. Keep personal guidance in each agent's local `CLAUDE.md` or `AGENTS.md`.
- Build Rex viewers from the [shared UI toolkit](.config/rex/lib/ui/README.md). Keep data and actions in the plugin and reusable layout, styling, selection and hit testing in the component. Check a narrow and a wide pane, mouse and keyboard selection, and copied text when changing a reader.
- Order available footer hints as Ctrl+P Actions, Tab to switch views, / to search, arrows to navigate, Enter to open, Esc to dismiss and core actions. Prioritize Actions, Close and Refresh where available. Keep text selection shortcuts in Actions only. Group shortcuts and secondary actions by purpose in the shared Actions menu. Use one scrolling list with a scrollbar on overflow. Give each action a full name for Actions and a compact name for the bar at every width. Omit Show from bar captions. Shift+Tab switches views in reverse. F1 and Ctrl+P open the same Actions menu. Use Ctrl+D for Details. Files opens Details in separate Rex panes and keeps every list full width. Other viewers can use opt-in previews. Preserve view toggles with `ui.preferences` on the viewer host. Use F2 to save, F3 to view, Ctrl+R to refresh, Ctrl+H to toggle hidden files, F4 to edit, F5 to run and F6 to build or generate where supported. Pass `checked` to the shared shortcut renderer for every toggle. In Actions and footers, color the shortcut key green when on and amber when off. Omit state dots and keep the key and caption clickable. Files tabs use their own footer order. Start with Actions and Close, then Copy, Send, Search, Refresh, Open, Info, Details, View, Edit and Hidden. Git tabs put Search before Copy and Send, then Refresh, Open and filters. Keep routine movement, Tab, Space and file deletion in Actions. Keep Actions descriptions short and limit the menu to half the pane height, including borders and footer. Keep function keys in numeric order within core actions and align wrapped action captions in columns across up to three rows.

## Finish an install on a machine

`install.sh` links the shared files, but some tools need local configuration that only an agent on that machine can fill in. After running the installer:

- Set up the start menu. Find the folders that hold this machine's git repositories (for example `~/Work` or `~/Development`, and checkouts under hidden folders such as `~/.dotfiles`, which the search skips unless listed directly). Write them under `menu.repositories.paths` in `~/.dotfiles/config.yaml`, starting from [the example](config.example.yaml) (or let `dot config migrate` move the older settings in), and exclude bulky build folders. Keep this file local, git ignores it: its paths belong to the machine. Check that `python3 .config/rex/backend start_menu scan` lists the expected repositories.
- Check that every coding agent installed on the machine sees the shared skills. When an installed agent reads skills from a folder that `configure_agent_skills` in `install.sh` does not link, add that folder to the installer and the README rather than linking it by hand.
- Open a new interactive shell and confirm the start menu appears.

## PII and machine-specific settings

Share reusable settings such as keybindings, formatting rules, themes, and tool defaults. Keep credentials, private keys, account details, personal identifiers, internal hostnames and URLs, device IDs, and absolute paths into a user's home directory in local configuration. Keep generated files, caches, histories, logs, plugin downloads, and session state local too.

- Use `~/.dotfiles/config.yaml` for every per-machine setting the tools read (start menu, Mesh, Tasks, notify, update check), `~/.zshenv.local` for other local environment variables and paths, and `~/.zshrc.local` for local aliases and functions. Add new settings there, with a line in `config.example.yaml`, rather than new environment variables or JSON files.
- Keep private SSH hosts and identity settings in the account's own SSH config. The repository's SSH fragment is for shared defaults.
- Keep the Rex entrypoint, hosts, and machine-specific plugins local. Share portable keybindings through `.config/rex/dotfiles.lua`.
- For an app with a mixed settings file, extract only the reviewed portable settings. Use its local override or include mechanism when available. Keep the original local file and its contents out of Git.

Review the exact files and diff intended for sharing. Check comments, examples, screenshots, and generated artifacts for personal information as well as credentials. When reporting a finding, identify the affected file and setting using redacted values.

## Repair and verify

1. Reproduce the issue at its normal entry point. For install problems, check the relevant platform branch, the destination link, and `~/.dotfiles.log`. Use `~/.dotfiles.backup` when restoring a replaced file.
2. Fix the shared source or installer when the issue affects fresh installs. Use the local override for a machine-specific issue. Preserve neighboring settings and user data.
3. If an issue involves private data in a shared file, move the private value into local configuration and verify the shared copy still works. If a credential was published, flag it for rotation. Get authorization before rewriting history or force-pushing.
4. Run checks that cover the change. Use `bash -n install.sh` for installer syntax, `zsh -n` for changed Zsh files, and `git diff --check` for the diff. For installer changes, exercise a fresh setup and a rerun in an isolated environment when practical. Test macOS-only behavior on macOS and Linux package paths on the relevant distro.
5. Before publishing, inspect the staged paths and diff for private data and unrelated changes. Report the checks that ran and any behavior still unverified.
