# Dotfiles

## For agents

If you are an agent working in this repository, read and follow the root [AGENTS.md](AGENTS.md) before making changes.

## Setup

These dotfiles set up Zsh with Oh My Zsh, Powerlevel10k, and `fzf`. They use stock Vim and default tmux, and provide settings for VS Code, Git, Docker, and terminal utilities such as `bat`, `htop`, and Midnight Commander.

The installer also sets up development tools including Claude Code, GitHub CLI, Helm, kind, Actionlint, Gitleaks, virtualenv, Leaf, and [terminal-browser](https://terminal-browser.sh/). [Shared Rex configuration](.config/rex/dotfiles.lua)

In Rex, press **Ctrl+Space** and then **F** for Files, **P** for Processes, or **O** for Ports. Use **F1** in any sidebar to see its shortcuts. **Ctrl+R** refreshes Files, Processes, Ports, Notes and the browser picker. A short sweep at the left of the footer divider shows refresh activity. Processes uses `ps`. Ports uses `lsof` or Linux's `ss` to list listeners.

Click a row to select it. **Double-click** runs its **Enter** action, including on a second line or preview. The browser picker opens an address on a single click.

Type to filter **Ports**, **Files and Git**, **Notes**, **Processes**, the current **Tasks** page or **F1** help. The query appears at the top right. **↑/↓** move through matches, **←/→** edit the query and **Enter** opens the selection. **Esc** or **Ctrl+U** clears the filter. Press **Esc** again to dismiss help or close the focused pane. Closing a detail pane returns focus to its parent.

In Ports, select a TCP listener and press **Enter** to edit its **Mapped port** cell. In a pane too narrow for that column, the port field moves above the target address and keeps the value you typed. Enter a port number and press **Enter** to save, or **Esc** to cancel. Use **0** for an automatic port. With an empty filter, **Backspace** removes the selected mapping immediately. **Delete** asks for confirmation. When filtering, **Backspace** edits the query and **Ctrl+D** prompts to remove the mapping. Each forward has its own row, including mappings whose listener has stopped. Click a column heading to sort, or use **Ctrl+T** for the next column and **Ctrl+B** to reverse its order.

Processes follows the foreground process and its children. Each entry takes two lines. The first shows the process and CPU usage. The second puts the command with its full executable path beside the working directory and resident memory. The chart shows up to 24 recent CPU samples. Full height represents 100% CPU, and the numeric reading can go higher. The selected process shows its local start time and elapsed time when space permits.

Click either line to select the process. Click a disclosure arrow or use **←/→** to fold and expand the tree. **Enter** opens live details in a focused Rex pane below the tree, including the wrapped command, working directory, CPU time, memory, owner, terminal, parent and children. **Space** also works with an empty filter. Scroll with **↑/↓** or **PgUp/PgDn**. **Ctrl+R** refreshes immediately and **Esc** closes the details pane. In either pane, **Ctrl+X** requests TERM and **Ctrl+K** requests KILL for the selected child process. Press **y** to confirm or **n** to cancel. Processes uses `lsof` for executable paths and working directories and can fall back to `/proc` on Linux. It masks common sensitive command options, but other arguments may still be visible when sharing your screen.

In a Git working tree, Files adds **Git Log**, **Worktrees** and **Branches** across the top. Click a tab or press **Tab** or **Shift+Tab**. **Ctrl+Enter** makes a selected directory the Files root. **Ctrl+G** returns to the source terminal’s directory. Outside a working tree, Files shows just the file browser.

- **Files** marks changed entries and their parent folders.
- **Git Log** shows a commit graph. **Enter** opens the commit in a pane below. **Overview** separates the message from the changed files and their line counts. Click **Diff** or press **Tab** to read the patch in that same pane. Drag or hold **Shift** with the arrow keys to select text. **Ctrl+A** selects the whole tab. **Ctrl+C** copies the selection, or the commit ID when nothing is highlighted. **Ctrl+V** sends the same text to the work pane. Each tab remembers its selection and scroll position. **Ctrl+L** in the graph loads 100 more commits.
- **Worktrees** shows the folder, branch and commit on one line. A check marks the checkout open in Files. Worktrees at that checkout’s commit show **HEAD**. Others show a short commit ID. **Enter** opens a pane with the selected worktree as its working directory. Its tabs are **Files**, **Git Log**, and **Branches**. **Ctrl+L** opens its Rex Git Log starting at the selected commit.
- **Branches** groups local and remote branches by name. Use **←/→** to fold or expand groups. **Enter** on a branch opens its history in a Rex Git Log pane below.

Each new pane takes focus. **Esc** closes it and returns to the parent’s selection. If a filter is active, the first **Esc** clears it. Git views are read-only. Type to filter the loaded entries, **Ctrl+U** to clear, **Ctrl+Y** to copy a commit ID, path or branch name, and **Ctrl+R** to refresh.

Across Files, Notes, Processes, Ports, Agent Tasks and the browser address picker, **Ctrl+C** copies the highlighted text or selected item. Files copies a full path, a branch name or a full commit SHA. Other views copy the note body, PID, listening address, task reference or URL. **Ctrl+V** copies the same value and pastes it into the terminal that opened the viewer, then focuses it for editing. You press **Enter** yourself. Nested panes remember the original terminal. If several destinations fit, type a pane label, program name or block ID in the picker and press **Enter**. The footer labels this shortcut **⌃V To pane**.

On macOS, press **Alt+Space** and search for **Add Note**. Choose **Add Note…** to type the body, **Add Note from Clipboard** to use copied text, or **Add Note from Selection** to use selected terminal text. **Ctrl+Space** then **Enter** captures only the selection. All three commands ask for a title. Press **Enter** to keep **Unnamed**, type a title of your own, or press **Esc** to cancel. **Ctrl+Space** then **N** toggles Notes. Notes needs `python3` and stores notes on each machine.

Notes shows up to two lines of body text under each title. A calendar marks the creation date and a pencil marks the last edit. The list shows the latest date when space is tight or both events happened on the same day. Open a note to see local dates and times. A dash means the creation date was never recorded. Editing an older note starts tracking its updates.

Press **Enter** or double-click a title or preview to open the editor in a pane below Notes. The list keeps its filter and selection and updates when you save. The first line is the title. Press **↓** or click below the divider to edit the body. **↑** from the first body row returns to the title. **Enter** adds a line in the body. **Ctrl+S** saves in place, **Esc** saves and closes the editor pane, and **Ctrl+Z** undoes the last edit. With no selection, press **Ctrl+X** twice to discard edits and reload the saved note in place.

In Notes, **Ctrl+C** copies the body from the list or editor, including unsaved edits. If you highlight text, it copies only that selection. An empty body leaves the clipboard unchanged. **Ctrl+P** is also available as an alias for **Ctrl+V**.

In Notes, the browser address field and Ports, drag with the mouse or use **Shift+arrows** to select text. **Ctrl+A** selects the active field. **Ctrl+C** copies and **Ctrl+X** cuts. Type or paste to replace the selection. **Backspace** and **Delete** remove it. **Ctrl+Z** restores the last edit and its selection.

## Install

The installer supports macOS with Homebrew, Arch-based Linux with Pacman, and Debian-based Linux with APT. Have `git` and `sudo` available before starting.

```sh
git clone git@github.com:pavkam/dotfiles.git ~/.dotfiles
cd ~/.dotfiles
./install.sh
```

Review the installer before running it. It installs missing packages and links the shared configuration. Existing files replaced by symlinks go into `~/.dotfiles.backup`, and the installer writes its log to `~/.dotfiles.log`. [Installer](install.sh)

Run `./install.sh --preview` to see the seven stages with sample activity. This leaves your files and last install log alone. During installation, each completed stage shows its elapsed time. Warnings stay in the terminal and the log. Set `DOTFILES_CAT=0` to hide the cat or `NO_COLOR=1` for plain output.

The Linux upstream binaries used by the installer target x86-64 and ARM64. Leaf also requires glibc 2.35 or later on Linux.

If Rex reports `module sidebars not found`, update the checkout and repair the Rex links on the machine running the Rex server.

```sh
git -C ~/.dotfiles pull --ff-only &&
  ~/.dotfiles/install.sh --rex-only &&
  rex config check &&
  rex config reload
```

To refresh shared skills after an update, run `~/.dotfiles/install.sh --skills-only`. This links [computer-hygiene](.agents/skills/computer-hygiene/SKILL.md) and retires this checkout's obsolete `low-disk-space` links without reinstalling packages. Restart an agent session if it still lists the old name.

## Agent Tasks in Rex

For [one project across multiple Rex servers](.config/rex/plugins/tasks/README.md#work-across-rex-servers), name the hosts and the work. The agent uses `task_project` to connect the hosts, set up one shared board and return a lane and handoff for each remote agent.

Press **Ctrl+Space** then **T** to browse projects, lanes, tasks and their history. The board updates as agents claim work, resolve prerequisites and leave comments. Registered Codex peers can queue a message directly to another pane while its user is typing. [Agent workflow](.agents/skills/rex-tasks/SKILL.md) · [Task tracker API and shortcuts](.config/rex/plugins/tasks/README.md)

## Terminal Browser in Rex

Press **Ctrl+Space** then **B** to open the address picker. Enter a URL, domain or port such as `3000`. Press the same shortcut to hide or restore the browser with its tabs intact. Each local Rex tab gets its own browser pane.

Press **Ctrl+Space** then **U** to open another URL in a new browser tab. Type to filter history, then press **↓** and **Enter** or click a result. With the address field focused, **Ctrl+C** copies what you typed. After **↓**, it copies the highlighted URL. **Ctrl+P** toggles a pin, **Ctrl+D** removes the highlighted address, and **Ctrl+X** with no selected text asks before clearing unpinned entries. Press **F1** for help. **Esc** clears the address first, then closes the picker.

The [browser plugin](.config/rex/plugins/browser/init.lua) uses Python 3 and Terminal Browser. It keeps pins and the 50 most recent distinct addresses opened through the picker or `rex do browser_url url=example.org` in `${XDG_STATE_HOME:-~/.local/state}/rex/browser.sqlite3`. History is shared across local Rex tabs. It retains paths, strips queries and fragments, and rejects embedded credentials. Browsing within a page does not add entries to the picker.

Ask an agent to “Use rex-browser to open localhost:3000 and check the sign-in form.” The shared [rex-browser skill](.agents/skills/rex-browser/SKILL.md) covers pane placement and targeting. Terminal Browser supplies its own `terminal-browser` skill for driving a page. Run `terminal-browser setup` to refresh it after adding an agent, then start a fresh agent session.

From a Rex shell, open your app alongside the current pane and list its browser key and tab ID.

```sh
rex split -b "$REX_BLOCK" --split=right --focus=false --label media-browser -- terminal-browser open http://localhost:3000
terminal-browser ls
```

## Neovim

Run `nvim` for the plugin-free keyboard setup. Left and Right cross line breaks. In Normal mode, Up and Down follow wrapped screen rows, and a numeric prefix moves by whole lines. Page Up and Page Down move a windowful and center the cursor.

| Keys | Action |
| --- | --- |
| Shift + arrows, Home, End, Page Up or Page Down | Start or extend a Visual selection. A plain arrow ends it. |
| `\` / Alt+A | Select the word under the cursor / select the entire buffer from Normal mode. |
| Tab / Shift+Tab | Indent / dedent. A highlighted range stays selected. |
| J / K in Visual mode | Move the selected lines down / up. |
| Backspace or Alt+X in Visual mode | Cut the selection. In Normal mode, Alt+X cuts the line. |
| `y` / `p` in Visual mode | Copy / replace the selection. Lowercase `p` keeps the copied text for the next paste. Yanks use the system clipboard when available. |
| F12 | Switch between Insert and Normal mode. |
| Ctrl+S / Alt+S | Save. Ctrl+S also saves from Insert mode. |
| Ctrl+Z / Ctrl+Y in Normal mode | Undo / redo. |
| Alt+Left / Alt+Right in Normal mode | Go back / forward in the jump list. |

The installer links the [Neovim config](.config/nvim/init.lua) under `${XDG_CONFIG_HOME:-~/.config}/nvim` and backs up an existing configuration directory.

## Local configuration

| Area | Where to keep machine-specific settings |
| --- | --- |
| Zsh | Put environment variables and paths in `~/.zshenv.local`. Put interactive shell aliases and functions in `~/.zshrc.local`. |
| SSH | Keep host aliases, identity settings, and credentials in your local SSH setup. The installer includes the shared defaults after your existing config. |
| Rex | The installer adds `require("dotfiles")` to the local `init.lua`, links the shared keybindings and plugins, and generates terminfo when Rex is available. Keep host settings in `init.lua` or a private `local.lua` loaded with `require("local")`. Run `leaf rex install` on each Rex machine to add Leaf to the command palette. |
| Agent skills | The installer links each skill in [.agents/skills](.agents/skills) into `~/.agents/skills`, `~/.claude/skills`, and, when those tools are installed, `~/.cursor/skills`, `~/.codex/skills`, `~/.gemini/skills` and `~/.config/opencode/skills`. It also links the bundled Terminal Browser skill into OpenCode if missing. Keep private or project-specific skills in those folders directly. |
| Updates | New interactive shells check for dotfiles updates in the background, at most once a day. When there are new commits, the next shell asks at its first prompt whether to pull and rerun the installer. Press `y` to install, `n` or Enter to snooze for two days, or Esc to ask again in the next shell. The 10-second countdown defaults to asking again. Run `dotfiles-update-preview` to try the prompt with the latest local commit without changing anything. Run `dotfiles-update` to update at any time. Set `DOTFILES_UPDATE_CHECK=0` in `~/.zshenv.local` to turn the check off, or set `DOTFILES_UPDATE_INTERVAL` and `DOTFILES_UPDATE_SNOOZE` (in seconds) to change the timings. It only checks `main` with an upstream, and keeps its state in `~/.local/state/dotfiles`. [Update check](shell/update-check.zsh) |
| Start menu | Create `~/.config/start-menu/menu.yaml` to show a launcher in new interactive shells (in Rex, new tabs only). It lists recently changed Git repositories, opened with the coding agent picked in its toggle (remembered between runs), plus your own commands. Type to fuzzy-search every repository it found. The tab closes when the agent exits (set `close_on_exit: false` to keep it). Icons need a Nerd Font. Copy [the example](shell/start-menu.example.yaml) to start. Run `start-menu` to open it by hand. Set `export DOTFILES_CAT=0` in `~/.zshenv.local` to hide the animated ASCII cat in both the launcher and update prompt. |

Pyenv shims select Python versions, and Zsh activates project environments named `.venv`, `venv`, or `.virtualenv`. NVM uses the nearest `.nvmrc` or the default Node.js version. Run `nvm install` inside a project when its required version is missing.

On macOS, the keypad maps `8`, `4`, `2`, and `6` to Up, Left, Down, and Right. A LaunchAgent applies the mapping at login. [Key remapping](Library/LaunchAgents/com.local.KeyRemapping.plist)
