# Dotfiles

Hi! This is my terminal setup for macOS and Linux: the shell, the editor settings, the command-line tools, and a growing pile of sidebars for Rex, where I work alongside coding agents. One script installs the lot on a fresh machine.

[![Rex with a list of agent sessions on the left, a coding agent at work in the middle, and the Agent Tasks board on the right showing a project split into lanes and tasks](docs/images/agent-tasks.png)](docs/images/agent-tasks.png)

*Several agents sharing one project. The [Agent Tasks](#agent-tasks) board on the right shows who is working on what, what's waiting, and what's blocked. Click for full size.*

## What's inside

- **Shell:** Zsh with Oh My Zsh, Powerlevel10k and `fzf`, plus an optional [start menu](#start-menu) that gets you into a repository quickly.
- **Rex:** [shared keybindings](.config/rex/dotfiles.lua), sidebars for [files and Git, Activity and notes](#rex-sidebars), a [task board for agents](#agent-tasks), an [agent usage dashboard](#agent-usage) and a [browser](#browser).
- **Editors:** a small, plugin-free [Neovim](#neovim) setup, stock Vim, and VS Code settings.
- **Tools:** Rust, Claude Code, GitHub CLI, Helm, kind, Actionlint, Gitleaks, virtualenv, Leaf and [terminal-browser](https://terminal-browser.sh/).
- **Everyday settings:** Git, `bat`, `htop` and Midnight Commander. Standalone tmux sessions keep their own settings.

There's also a cat. You can [turn it off](#start-menu), but why would you?

## Install

You'll need `git` and `sudo`, and one of:

- macOS with Homebrew
- Arch-based Linux with Pacman
- Debian-based Linux with APT

```sh
git clone git@github.com:pavkam/dotfiles.git ~/.dotfiles
cd ~/.dotfiles
./install.sh
```

Have a look through [install.sh](install.sh) before you run it. It installs missing packages and links the shared configuration into your home folder. Any file it replaces with a link is moved to `~/.dotfiles.backup` first, and the log goes to `~/.dotfiles.log`.

Just curious? `./install.sh --preview` plays through the seven stages with sample activity and leaves your files and last install log alone. During a real install, each stage shows how long it took, and warnings stay in both the terminal and the log. Set `NO_COLOR=1` for plain output or `shell.cat: false` in `~/.dotfiles/config.yaml` to hide the cat.

On Linux, the upstream binaries target x86-64 and ARM64, and Leaf needs glibc 2.35 or later.

### Staying up to date

New shells check for updates in the background, at most once a day. If there's something new, the next shell asks whether to install it:

- `y` pulls the changes and reruns the installer.
- `n` or Enter snoozes the question for two days.
- Esc, or letting the 10-second countdown run out, asks again in the next shell.

The `dot` command is available in Zsh.

```sh
dot update                       # Pull the checkout only
dot install rex                  # Apply Rex config from the local checkout
dot upgrade rex npm editors      # Pull, then apply only those sections
dot upgrade --skip-packages      # Pull and apply configuration only
dot sections                     # List every section
```

`dot upgrade` without arguments pulls and runs the full setup. It installs missing managed tools using the same rules as `install.sh`. The `rex` section refreshes the shared plugins and configuration. Rex itself is updated through its own installer or package manager.

From any shell, use `./install.sh --sections rex,npm,editors` for the same local setup as `dot install rex npm editors`. A selected run requires only the tools its sections use. For example, `npm` uses your existing Node.js, and `./install.sh --sections tools,npm` sets up Node.js first. `--skip-packages` skips system packages, runtimes, CLI tools, npm and Go tools, Zsh plugins, and editor extensions.

`dotfiles-update` still pulls, runs the full setup, and starts a fresh shell. Use `dotfiles-update-preview` to try the prompt.

To turn the check off, set `shell.update_check: false` in `~/.dotfiles/config.yaml`. `shell.update_interval` and `shell.update_snooze` change the timings, in seconds. The [update check](shell/update-check.zsh) only looks at `main` with an upstream, and keeps its state in `~/.local/state/dotfiles`.

### If something looks off

If Rex says `module sidebars not found`, update the checkout and repair the links on the machine running the Rex server:

```sh
git -C ~/.dotfiles pull --ff-only &&
  ~/.dotfiles/install.sh --sections rex &&
  rex config check &&
  rex config reload
```

If an agent can't see the shared skills after an update, run `~/.dotfiles/install.sh --sections skills`. It links skills such as [computer-hygiene](.agents/skills/computer-hygiene/SKILL.md) without reinstalling packages. Restart the agent session if it still doesn’t list them.

## Rex sidebars

Everything starts with **Ctrl+Space**. Let go, then press:

| Key | Action |
| --- | --- |
| **A** | Toggle Activity |
| **B** | [Toggle Terminal Browser](#browser) |
| **U** | [Open URL](#browser) |
| **F** | Open Files |
| **G** | Open Git Log |
| **M** | [Toggle Mesh](#agent-messaging) |
| **Enter** | Open New Note from Selection |
| **N** | Toggle Notes |
| **T** | [Toggle Tasks](#agent-tasks) |

Files, Activity, Notes, Mesh and Agent Tasks open as full-height columns on the right of the current tab. Files opens a new column each time. For Activity, Notes, Mesh and Tasks, the shortcut focuses a matching open sidebar. Use it again from the sidebar to close it and return to the previous pane. Use **Alt+Space** and choose [**Tmux Session…**](#tmux-over-ssh) for remote sessions.

The bottom bar starts with **⌃P Actions** (**F1** in diffs) and prioritizes the current view’s main commands. Click **Actions** or press **F1** to search commands and shortcuts by name or key. The menu uses up to half the pane height. Scroll the entire menu with the wheel or scrollbar. Use **Tab** and **Shift+Tab** to switch groups. The bar keeps labels short at every width. Look for **Send** in the bar and **Send to work pane** in Actions. **Enter** runs a command and **Esc** clears the search or closes the menu. **F10** also opens Actions.

**Ctrl+D Details** opens a separate pane in Files. In Notes and Activity Processes it toggles the inline preview. It starts off. Rex remembers each view’s setting across refreshes, resizing and reopening. Other toggles, including filters, sampling and the Wall legend, are also saved locally under `${XDG_STATE_HOME:-~/.local/state}/rex/toggles`. When a preview cannot fit, **Actions** shows **Needs more space**. The preview returns when the pane grows.

**F2** saves, **F3** previews the selection, **F4** edits, **F5** runs and **F6** builds or generates where those actions apply. In **Actions** and the bottom bar, a green shortcut key means the toggle is on and amber means it’s off. Click the key or label to switch it.

The sidebars share the same habits:

- **Type** to filter, including on Tasks pages and in **Actions**. Your query appears at the top right. **↑/↓** move through matches, **←/→** edit the query and **Enter** opens the selection.
- **Alt + an underlined letter** activates the marked tab or control. Use the displayed key or click a footer action. In Activity, **Alt+P** opens Ports and **Alt+R** opens Processes. On macOS, the installer sets **Left Option** to send Alt if you haven't chosen an Option Key behavior in Rex. **Right Option** still types symbols in that configuration.
- **/** searches the source behind the list. It starts with your current filter and updates a quarter of a second after you pause typing. Use **↑/↓** and **Enter** to open a result, **Load more** for the next page, and **Esc** to restore your filter and selection. Tasks searches the board behind the current tab. Ports, Processes, Notes and the browser picker search listeners and mappings, processes, saved notes and address history.
- Click a row to select it or **double-click** to open it. Drag to move through rows or mark a range in Files. Second lines and previews count too. Actions and the browser picker open items on a single click.
- **Esc** clears the filter. Press it again to close the help or the pane and go back to where you were. New panes take focus when they open. **Ctrl+U** also clears the filter.
- **Ctrl+C** copies the highlighted text or the selected item.
- **Ctrl+V** copies it and pastes it into a work pane in the same tab. If several panes qualify, choose one from the picker. You still press **Enter** yourself to submit.
- **Ctrl+R** refreshes the current tab. In the Notes list use **Actions → Refresh**. A short sweep at the left of the footer divider shows it working.

Editing a sidebar? Save its local Lua code or a [shared toolkit](.config/rex/lib/ui/README.md#live-reload) module and the open pane updates within a couple of seconds. A broken save leaves the working view open. Fix it and save again. Reload waits for open dialogs, drafts and operations.

The details for each one are tucked away below.

<details>
<summary><strong>Files and Git</strong></summary>

**Ctrl+Space → F** opens Files. **Ctrl+Space → G** opens Files directly on Git Log, or switches to Git Log in the current Files pane. Outside a Git working tree, the shortcut shows a notice and leaves the layout unchanged.

Outside a Git repository the directory header replaces the tab strip. **Files** lists the directory as an expandable tree. Mark files and use file operations at any depth. In a Git repository, the same pane includes Git Log, Worktrees, Branches and a GitHub or GitLab tab when available. **Tab** and **Shift+Tab** switch views and preserve the directory’s marks, cursor and filter. The header starts with the host and shortens a long path from the middle. File sizes line up on the right. The directory summary distinguishes folders, files, links, other entries, size and the visible count with icons and color. Listings at least 80 columns wide also show color-coded permissions and the age of each change. The ages update while you browse. Sorting uses the exact modification time.

Files follows the folder and host of the work pane that opened it. The status row shows the directory counts and the selected item with its file or folder icon. Navigating to another directory pauses following. Choose **Ctrl+P → Resume following** to return to the work pane’s current location.

In detail panes, the footer keeps **Ctrl+P Actions**, **Esc Close** and **Ctrl+R Refresh** where supported. Drag or use **Shift+arrows** to select text.

Every Files tab starts with **Ctrl+P Actions** and **Esc Close**. In Files, the remaining commands are **Copy**, **Send**, **Search**, **Refresh**, **Open**, **Info**, **Details**, **View**, **Edit** and **Hidden**. Git tabs put **Search** before **Copy** and **Send**, followed by **Refresh**, **Open** and the filters. Arrow keys, **Tab**, **Shift+Tab**, **Space** and **F8 Delete** still work in Files. Find their shortcuts in **Ctrl+P Actions**.

All Files tabs use the full pane width. At 50 columns or fewer each entry takes one line and the tab strip labels only the active tab. Wider panes show extra information in each row.

The summary above the shortcuts shows totals on the left and the selected item on the right. It stacks on narrow panes. Git Log counts loaded commits, authors and merges. Worktrees flags detached, locked and prunable checkouts. Branches counts local and remote refs. GitHub and GitLab count reviews, issues and runs or pipelines. A **+** means more entries are available. **Shown** counts entries left after filtering or folding groups. Press **/** to search and see the match count.

**Ctrl+D Details** opens a separate pane and leaves the listing in place. In **Files** it opens Properties. In **Worktrees** it includes the branch and commit. In **Branches** it is an alias for **Enter** and opens the selected branch’s Git Log. In **Git Log** it opens the selected commit. In **GitHub** or **GitLab** it opens the selected activity.

In **Files**, **Enter** opens files or expands and collapses folders. **F3 View** previews the selected file or shows folder details. **Ctrl+H** toggles hidden entries and **Ctrl+R** refreshes the listing. **F4** edits. Use **Space** to mark entries. Press **Ctrl+P** for transfers, sorting and other commands. Their direct shortcuts work even when the bottom bar has no room for them.

**F8** reviews every marked path, including filtered or folded entries, or the current entry if nothing is marked. Use **↑/↓** and **Enter** to inspect a path or browse folder contents before permanent deletion. **Cancel** is selected by default.

**Ctrl+G** opens Properties for the selected file, directory or symbolic link. The pane shows the full path, link target when applicable, size and exact timestamps in the viewer’s local time zone, including files on SSH hosts. **Permissions** appears below **Timestamps**. The octal mode, UID and GID line up beside the symbolic mode, owner and group. Names come from the host that owns the file. **Ctrl+C** copies the path or the text you select. **Ctrl+R** refreshes the properties.

For directories, **Files** shows **Counting…** while the host counts regular files in this folder and its subfolders, including hidden files. It skips symlinks and special files. **Incomplete** means some entries couldn’t be read. **Unavailable** means the scan failed. Refreshing restarts the count and closing Properties cancels it.

**Alt+N** opens another Files pane at the current location. **Alt+W** chooses a pane to focus, including one in another Rex tab or session. Rex labels each pane with the directory name and a short block ID. **→** expands a folder or selects its first child. **←** folds it or selects its parent. **Ctrl+Enter** makes a folder the root, and **Backspace** goes up one directory. **F4** edits a file and **Ctrl+G Properties** opens its properties in a separate pane. Each action confirms itself on the line above the footer, for example “Previewing install.sh →” or “Copied /home/…/docs”.

Marked entries have a yellow check beside the name. **Esc** dismisses an active filter or dialog first, then clears marks. With no marks left, **Esc** closes the pane. The status bar shows directory counts and the combined size of its immediate regular files. It also shows the current entry or the number and file size of marked entries, including marks inside folded folders or hidden by a filter.

Use **F2** to enter a path on the active host, an SSH address such as `ssh://user@alias/path`, or `file:///path` to return to the Rex server's filesystem. An SSH address without a path opens the remote home directory. OpenSSH uses the viewer host's SSH configuration, known hosts and agent or key authentication. Directory browsing and transfers use noninteractive SSH. For a remote preview, the manager streams a temporary copy to Leaf on the viewer host and removes it when the pane closes. A built-in text and hex reader shows the first 32 KiB when Leaf is unavailable. **F4** edits the original file on its host.

In **F2** and Files destination prompts, type part of a path to see suggestions. Use **↑/↓** to choose one and **Tab** or a click to fill it in. **Enter** submits. Type `ssh://` for SSH aliases, then complete directories after the host's slash. Use `ssh://alias/~/` to browse from the remote home. **Shift+Tab** reaches the buttons.

| Key | Files action |
| --- | --- |
| **Space / Insert** | Mark an entry and advance. File operations use the marks or the current entry. |
| **Shift + navigation or click** | Mark a range of visible entries. Keep holding Shift to extend or shrink the range with arrows, Home, End, Page Up, Page Down or another click. |
| **F5 / F6** | Copy or move marked items or the current entry. Choose an existing pane by label, block ID, host or directory. For either operation, **Alt+N** in the chooser enters a local or SSH path directly. With no other Files panes the destination field opens immediately. For an existing name, choose **Copy As** or **Replace file** in Actions. |
| **F7 / F8** | Create a new folder, or delete selected entries and their contents. |
| **Ctrl+N / Ctrl+E** | Create a file or rename the current entry. |
| **Type / /** | Filter the listing or find paths recursively. |
| **Ctrl+S / Ctrl+H** | Sort by name, size or time, or toggle hidden entries. |
| **Alt+O / Alt+L** | Switch to Git Log or create a symbolic link from Files. |
| **Ctrl+Y** | Revisit directory history. Choose **Hotlist** in Actions for saved directories. |
| **F9** | Use the selected folder as the root. |
| **F1 / Ctrl+P / F10** | Open all actions, including Copy As, permissions, symbolic links and archive creation or extraction. |
| **F11** | Choose a Files pane to compare against. Review existing marks before replacing them with differences in name, kind, size or modification time. |

Copy, Copy As and Move keep the selected files beside the destination in one dialog. Choosing a Files pane locks its destination and starts on Cancel. Entering a path offers Tab completion. At 50 columns or less the list sits above the field. **From** shows the shared folder once. Use Page Up, Page Down or the wheel to review items beyond the visible count. The meter counts selected items and each file shows its own result. **■ Cancel** or **Esc** stops the queue at the next safe step. Completed items stay at their destinations. If cancellation interrupts a move during verification, Files restores the original before closing the dialog. If its old name is taken, the error identifies the recovery path.

Transfers stream through `tar` using Bash. Moves between filesystems or hosts verify the copy with `sha256sum` or `shasum` before removing the source. Archive creation writes a gzip-compressed tar file. In the extraction review, **F3 Members** lists the archive contents before you confirm. Extraction writes to a new directory and uses the destination host's tar program. With `bsdtar`, ZIP files can be extracted there too. The Files manager stores saved directories on the viewer host under `${XDG_STATE_HOME:-~/.local/state}/rex/files/places`.

The **Open Files Tree & Git** palette action also opens **Files**. The Git views are read-only.

**Ctrl+C** copies the selected path, commit ID, branch name or URL. **Ctrl+V** sends it to the work pane. **Ctrl+Y** also copies in Git views.

**F7 Merge commits** applies to Git Log and its branch and worktree logs. **Ctrl+M Merged** in Branches and Worktrees controls branches already merged into the current HEAD. **F7** also toggles Merged. Each filter starts on. The current branch, current worktree and detached worktrees stay visible. On GitHub and GitLab the filter applies to merged reviews.

- **Files** shows Git status in the first column. Changed files and their parent folders line up at every tree depth.
- **Git Log** opens immediately and loads the commit graph in the background. Use **/** to search commit messages on the active ref or across all refs.
  - **Enter** opens a commit in a pane below. Its **Overview** shows the message, changed files and line counts. **Diff** or **Tab** shows the whole patch.
  - In **Overview**, press **↓** to reach **Changed files**. Click a file or use **↑/↓** to select it. **Enter** or a double-click opens its diff in a pane below. With no file selected, **Enter** opens the whole commit diff there. **Esc** closes the diff pane.
  - Drag or hold **Shift** with the arrow keys to select text. **Ctrl+A** selects the whole tab. **Ctrl+C** copies the selection or the full commit SHA in **Overview**. **Ctrl+V** sends the same text. **Ctrl+Y** copies the commit ID. Each tab remembers its selection and scroll position.
  - In a diff pane or the **Diff** tab, **Ctrl+C** copies the patch and **Ctrl+P** or **Ctrl+V** sends it. Selected text takes precedence. **F1** opens Actions.
  - **Ctrl+L** in the graph loads 100 older commits. In search, use **More matches** to continue. **Ctrl+G** returns to Files from a Git tab.
- **Worktrees** shows each folder, branch and commit on one line.
  - A check marks the checkout open in Files. Worktrees at the same commit show **HEAD**. Others show a short commit ID.
  - **Enter** opens a Files pane named for the worktree folder and branch or detached commit. It stays rooted at that checkout and omits the Worktrees tab. **Ctrl+L** opens its Rex Git Log at the selected commit.
- **Branches** groups local and remote branches by name. **←/→** fold and expand groups. **Enter** opens a branch's history in a pane below.
- **GitHub** or **GitLab** appears when the checkout has a matching remote and the host has `gh` or `glab`. Files uses the CLI’s existing sign-in. For a self-hosted service, set `GH_HOST` or `GITLAB_HOST` to the remote’s hostname.
  - Expand a group for pull or merge requests, open issues, or CI runs. Each group starts with 30 entries. Choose **↓ Load more** to append a page, or **Ctrl+R** to return to the newest entries. **Enter** on a run opens a pane below with its branch, commit and checks, failures first.
  - **Ctrl+M Merged** (**F7**) includes merged reviews. **Ctrl+A Active** (**F8**) hides closed reviews and leaves the Merged setting unchanged. Both filters are clickable in the footer. Open and draft reviews stay visible. Review searches and **Load more** skip pages containing only hidden states.
  - Type to filter loaded entries. **/** searches reviews, issues and CI runs together from anywhere in the tree. Find a run by name, branch, SHA, run number or status. Try `passed build` to match words across fields.
  - GitHub pull request details list workflow runs for the head and merge commits, the PR’s commits and its changed files. Select a row with **↑/↓** and press **Enter**, or double-click it. Runs open checks and logs. Commits open the Git Log commit viewer, with a GitHub overview for commits missing locally. Files open the PR-wide patch for that path in a pane below. **Esc** closes that pane. Choose **Load more** for the next page.
  - GitHub run details show the workflow ID and the run number in the header, with the repository, branch and commit below. Paths in the title are highlighted.
  - Inside a run, **Enter** folds or expands a GitHub check. Open a step for its log, **All output** for the combined job log, or a GitLab job for its trace. **Esc** returns to the checks. **Ctrl+R** reloads the current view. Logs show up to the last 2,000 lines or 128,000 characters. When GitHub omits step names, the viewer marks timestamp matches as approximate.
  - **Ctrl+O** opens the selected record on the web. Drag or use **Shift+arrows** to select detail text, then **Ctrl+C** to copy.

Git Log marks commits with matching reviews, CI results, and open issues referenced by number in the subject. Branches and Worktrees also show open reviews for their tracked source branch. **Ctrl+O Related ↓** opens loaded matches below. Use **/** to search the provider or **Ctrl+R** to refresh even when there are no loaded matches. In a linked record, **Ctrl+O Web ↗** opens its page and **Actions → Copy URL** copies the link. **Commit Overview** looks up reviews and CI for that exact commit, including older history. It also resolves the first eight local issue references in the commit message, including closed issues.

</details>

<details>
<summary><strong>Activity</strong></summary>

**Ctrl+Space → A** opens one monitor per Rex tab. Use **Tab** and **Shift+Tab**, or click a tab name, to move between views, including **Processes** and **Ports**.

Activity opens on **Overview** on Linux and macOS. Its cards lead to CPU, memory and network charts, plus cycle counters on macOS. **CPU** lists the busiest processes and **Memory** lists the largest. Move with the arrows or scroll to see more. **Home** resumes following the top process.

Click once to select a row. **Enter** or a double-click opens the same process pane from **Overview**, **Processes**, either ranked list, or an event or connection with a visible PID. The pane combines live charts with the command, working directory, resource usage, ancestry and connections. **Esc** closes it.

**F5** pauses or resumes sampling. On **Wall**, **F6** generates a new pattern, **F7** toggles the legend and **F8** cycles focus.

#### Processes

This follows the foreground process and its children; the badge under the tabs names the scope and counts its processes. **F7** switches to **All processes**, every process you own, busiest branches first. Each one takes two lines: the process and its CPU usage, then the full command, working directory and resident memory. **Ctrl+D** previews the selection beside a wide tree or below a narrower one when there is enough height.

When the pane runs `ssh`, Processes follows it: the tree starts at the pane's shell on the remote machine, the badge names that machine, and signals run there. Entering or leaving ssh starts a fresh tree.

Each row shows the state, a CPU meter and value, resident memory and a sparkline of the last 24 samples; the preview keeps up to 60. Full height is 100% of one core, though the number can go higher. The status row drops whole fields when narrow: Elapsed first, then Started, then Sampled.

- **←/→** or a click on the arrow folds and expands the tree.
- **Enter** opens a details pane below with the wrapped command, working directory, CPU time, memory, owner, terminal, parent and children. Scroll with **PgUp/PgDn** or use **Shift+arrows** or the mouse to select text. The sample stays steady while text is selected. **Ctrl+C** copies that selection or, with nothing highlighted, the PID.
- **Ctrl+X** asks the selected child process to stop (TERM). **Ctrl+K** forces it (KILL). Both work in the tree and the details pane, and wait for **Ctrl+Y** to confirm or **Esc** to cancel.

Each refresh is one background pass of `ps` with `/proc` on Linux, or `lsof` elsewhere, for executable paths and working directories, run on whichever machine the pane is on. Common sensitive options are masked, but other arguments may still be visible, so take care when sharing your screen.

#### Ports

Select a TCP listener and press **F4** to edit its **Mapped port**. Type a port number, or **0** for an automatic one, then **F2** to save or **Esc** to cancel. In a narrow pane, the port field moves above the target address and keeps what you typed.

On a remote Rex host, the editor names the Mac that will listen. For example, if you map a remote web server on port `5180` to `2222`, open `http://127.0.0.1:2222/` on the Mac where you opened Activity. The tunnel stays up when you close Activity. Saving an existing port again moves a mapping left on the wrong machine to this Mac.

The two machines need to know each other in Rex. The remote host uses the viewing Mac's Rex client label to find it in `rex hosts`. If that route is missing, Activity reports the problem and leaves the current mapping alone.

To remove a mapping:

- **Backspace** removes it immediately when the filter is empty. While you're filtering, it edits the query.
- **Delete** asks first.
- **Ctrl+D** asks first, and works while you're filtering.

Each forward has its own row, even when its listener has stopped. Click a column heading to sort, or use **Ctrl+T** for the next column and **Ctrl+B** to reverse the order. Listeners come from `lsof`, or `ss` on Linux.

Your own listeners come first. Sockets of other users show **—** as their process, because reading their owner needs sudo; the badge counts them. **F7** shows only your listeners and mappings. In an ssh pane, Ports lists the remote machine's listeners; mapping them is not available yet.

</details>

<details>
<summary><strong>Notes</strong></summary>

Notes works on macOS and Linux and needs `python3`. **Folder** and **Home** share one scrolling list. Empty sections stay hidden. Use the arrow keys to move between notes or search both sections at once.

- **Folder** opens in the work pane’s current directory and follows directory changes. Notes creates `.rex/notes.json` there on the first save. In a Git checkout, the folder heading and editor show whether Git tracks the notes file (**Versioned**), can add it (**Not versioned**) or excludes it (**Ignored**). Notes leaves ignore rules unchanged.
- **Home** keeps the existing personal list under `$XDG_DATA_HOME/rex/notes.json` (usually `~/.local/share/rex/notes.json`). Hosts that share a [Tasks master](#agent-tasks) use its Home list. Home stays available when the work directory is unknown or is `/`.

**Ctrl+H** starts a Home note. **Ctrl+R** starts a note in the work pane’s current directory, including a subdirectory of a repo. Both open a new editor pane immediately. Type the title, press **Enter** and write the body. The first save creates the note. **Esc** closes an empty draft without creating a file.

**Ctrl+E** renames the selected note while keeping its body intact. Open editors keep their original save location when you change directories.

For quick capture to **Home**, press **Alt+Space** and search for **Add Note**.

- **Add Note…** lets you type the body.
- **Add Note from Clipboard** reads the system clipboard on the Rex server. If it has no text, Notes asks the pane for the most recent text a program copied there (OSC 52). Rex keeps that copy for about a minute.
- **Open New Note from Selection** copies the current terminal selection when the Rex app and server share the same Mac clipboard. **Ctrl+Space** then **Enter** does the same. On other hosts, copy the text and paste it into **Add Note…**.

Each asks for a title. Type one, press **Enter** to keep **Unnamed**, or **Esc** to cancel. Saving keeps focus in the terminal. At 50 columns or fewer, open the list yourself with **Ctrl+Space → N**.

Notes shows up to two lines of body text under each title. **Ctrl+D** switches to a preview beside the list or below it in narrower panes. A calendar marks creation and a pencil marks the last edit. Times less than 24 hours old show their age. Older entries show the viewer’s local date, with the time alongside it in wider editor panes. The list shows the latest timestamp when space is tight or both events fall on the same local day. A dash means the creation date was never recorded.

**Enter** or a double-click opens the editor below the list, which keeps its filter and selection and updates when you save. The first line is the title.

- **↓**, or a click below the divider, moves from the title to the body. **↑** from the first body row goes back. **Enter** adds a line in the body.
- **F2** saves. **Esc** saves and closes.
- **Ctrl+Z** undoes the last edit.
- **Ctrl+X** twice, with nothing selected, discards your edits and reloads the saved note. **Ctrl+P → Discard changes** asks first.
- In the list, **F8** or **Ctrl+P → Delete note** asks for confirmation by title. **Delete** does the same when the filter is empty.
- **Ctrl+C** copies the selection, or the whole body if nothing is highlighted, including unsaved edits. An empty body leaves the clipboard alone.

</details>

<details>
<summary><strong>Copying, pasting and editing text</strong></summary>

With nothing highlighted, **Ctrl+C** copies whatever makes sense for the selected row:

| Sidebar | Copies |
| --- | --- |
| Files and Git | Full path, branch name or full commit SHA |
| Notes | Note body |
| Activity · Overview or Processes | PID |
| Activity · Ports | Listening address |
| Mesh | Computer, agent address, channel name or message |
| Agent Tasks | Task reference |
| Browser picker | URL |

**Ctrl+V** sends the same value from any of these views. A single eligible work pane receives the paste immediately. With multiple destinations the picker puts the original pane first. Type a pane label, program name or block ID and press **Enter**. The confirmation clears after five seconds.

In Notes, Ports and the browser address field, drag or use **Shift+arrows** to select text. **Ctrl+A** selects the field, **Ctrl+C** copies and **Ctrl+X** cuts. Type or paste to replace the selection, or remove it with **Backspace** or **Delete**. **Ctrl+Z** restores the last edit and its selection.

</details>

### tmux over SSH

Press **Alt+Space** and choose **Tmux Session…**. Type a host or session name, then press **Enter** to switch to its active terminal in a new Rex tab, such as **Lab · main**. Each session appears once with its last known command and attachment status. **Esc** dismisses the picker.

- **New session…** lists all configured hosts, including those with no sessions. Choose a host, type a name and press **Enter** to create and open it. Rex hides the tmux status bar and disables both prefix keys and mouse handling for sessions it creates. Existing sessions keep their settings.
- The first lookup waits up to one second for hosts to respond. Later openings show locally cached listings immediately and refresh all hosts in parallel for the next opening. **Refresh sessions** waits up to two seconds for fresh results across all hosts and reopens the native picker with an empty filter. The cache lives under `$XDG_CACHE_HOME/rex/tmux` (default `~/.cache/rex/tmux`) and contains no terminal output or keystrokes.
- Close the tab to detach. On SSH failure the tab retries after 1, 2, 4, 8 and then 16 seconds between attempts. **Ctrl+C** during the wait cancels. A remote reboot ends tmux sessions.

The picker combines Rex SSH endpoints with the private file `~/.config/rex/tmux-hosts.json`. For an SSH-only machine, add an entry such as `{"Lab": "user@devbox:2222"}` and refresh. Local labels take priority for identical addresses. Keep this file out of Git. Each host needs tmux on the login PATH or in `~/.local/bin`, a verified SSH host key and noninteractive SSH login. No remote Rex installation is needed.

For automation, use the SSH address and the full pane ID from the list. Quote the ID because it contains a dollar sign. Refresh it if the tmux server restarts.

```sh
rex do tmux_list host=devbox --json
rex do tmux_capture host=devbox pane='1234/$0:@0.%0' --json
rex do tmux_send host=devbox pane='1234/$0:@0.%0' text='pwd' enter=true --json
```

Omit `enter=true` to type without submitting. Input is sent once. Reconnecting only reattaches the terminal.

### Agent Usage

Open the Rex command palette with **Alt+Space** and choose **Agent Usage**. Rex lists Codex, Claude Code, OpenCode and Cursor when it finds them on the pane’s host. Each agent’s history and allowance appear independently. When one can’t be refreshed, its last answer stays with the reason and its time. The footer divider shows when reads are in progress.

**Today**, **7 days** (including today) and **Month** follow the host’s local calendar. Select a row to see the last seven days. **Enter**, **Ctrl+D** or a double-click opens a separate Rex pane with allowance gauges, daily totals over 30 days, hourly activity and a comparison with the previous week through the same time of day. Click a chart for a value, use **Ctrl+C** to copy exact counts or **Esc** to close the pane. **Ctrl+R** refreshes the current pane.

- **Codex** uses local sessions and the Codex app server. Compressed sessions need Python 3.14+ or the `zstd` command.
- **Claude Code** uses local sessions and Claude’s own `/usage` report. A recent report for the current account can be reused for up to a minute. The gauges show only the limits and reset times Claude reports.
- **OpenCode** reads its local message store. OpenCode Go provides limits through its configured Go key or `OPENCODE_GO_API_KEY`. Other providers manage their own allowances.
- **Cursor** counts distinct requests with locally tracked code edits. For a broader history, save a Cursor usage export to `${XDG_CONFIG_HOME:-~/.config}/rex/cursor-usage.csv`. The export takes precedence and shows tokens when it includes a `Total Tokens` column, otherwise events. Its totals cover only the exported date range. The CLI reports the plan name. Remaining limits are in Cursor Settings.

Codex and Claude scans cache usage counts, timestamps and fingerprints of sessions under `${XDG_CACHE_HOME:-~/.cache}/rex/agent-usage`. Message text stays out of the cache.

## Agent Tasks

Press **Ctrl+Space** then **T** to open the directory’s projects, lanes and tasks in one tree. When the pane’s agent works in another folder, its board opens instead. Press **F3** to switch to another board on this machine or to pick a folder. Select a row in **Progress** to set the project for the **Details**, **Comments** and **Artifacts** tabs. Use **←/→** to fold or expand and **Enter** to open a lane or task. The board lives in `.tasks/` on the Rex server running the agent pane. Each project, lane and task has a numbered directory and a JSON file. Comments are Markdown files with YAML front matter. Linked Git worktrees share the main checkout’s board by default. The Lua actions and viewer use a Python store on the board host.

**Details** puts relations and recent activity below the full-width description. Tasks have **File scopes** and **Artifacts** tabs. Use **Ctrl+B Block** on a task in Progress or Details. **Ctrl+D** opens **Decide** for a blocked task or a question and **Comment** otherwise. **F4** also works. **F9 Decisions** or **Tasks: Decisions** opens a separate pane of [questions for you](.config/rex/plugins/tasks/README.md#questions-for-you). Press **Enter** to open a request. Type an option's number, select it with **Space** or write an answer. Move between questions with **Tab** and **Shift+Tab**, then press **Ctrl+S Save** or **F2** to return the task to the lead.

An agent can hold a task in progress, in review or blocked for one hour each by default. The board shows the time beside the limit, such as `◷ 48m / 1h`, in amber from 80% and in red once it is over. It then alerts the owner, ten minutes later the lead, and after ten more minutes without a change it returns the task to the queue and tells both. To change the hour, select a project or lane, press **Ctrl+P** and choose **Set project time limits** or **Set lane time limits**. Lanes use the project’s limits unless they have their own. Read more under [Time limits](.config/rex/plugins/tasks/README.md#time-limits).

[Development teams](.config/rex/plugins/tasks/README.md#development-teams) share one lead, a roster of named panes, bounded work in progress and an independent review on each submission. The lead assigns specialists, answers questions and integrates reviewed work. Tasks pause for a user decision on the third return by default. Ten-minute lead check-ins run only while there’s work to coordinate. Ordinary projects keep direct claiming and completion, which also suits a team that lands first and reviews in bulk.

Agents on different machines can work on one project over [Mesh](#agent-messaging), without SSH. `project list` shows the projects of the repository on every computer, and an ID such as `12@hub` works from all of them ([details](.config/rex/plugins/tasks/README.md#work-across-computers)).

Agents work on the board with the `project` command, from any folder of the repository. It prints JSON, and every handoff also sends a [Mesh](#agent-messaging) message to whoever has to know: the lead hears about a question or a submission, a reviewer about work to review and a member about its role or an answer. `install.sh --sections rex` and `install.sh --sections skills` both link it.

```sh
project list
project show 12                                        # lanes, team and mesh addresses
project claim 12
project submit 14 1a2b3c4 --evidence "Index tests passed"
project --help
```

Read more in the [projects skill](.agents/skills/projects/SKILL.md) and the [board's guide and API](.config/rex/plugins/tasks/README.md).

## Browser

This is a real browser in a pane beside your terminal. Press **Ctrl+Space** then **B** and enter a URL, a domain or just a port, such as `3000`. The same shortcut hides it and brings it back with its tabs intact. Each local Rex tab gets its own browser pane.

**Ctrl+Space** then **U** opens or focuses the address picker for a new browser tab. **B** after **Ctrl+Space** dismisses an open picker first. Type to filter your history, then press **↓** and **Enter**, or click a result.

You can also ask an agent: "Use rex-browser to open localhost:3000 and check the sign-in form."

<details>
<summary><strong>Picker shortcuts, history and agent setup</strong></summary>

- **Ctrl+C** copies what you typed, or the highlighted URL once you've pressed **↓**.
- **F2** pins or unpins an address.
- **Ctrl+D** removes the highlighted address.
- **Ctrl+X**, with no text selected, asks before clearing everything that isn't pinned.
- **Esc** clears the address first, then closes the picker.

The [browser plugin](.config/rex/plugins/browser/init.lua) uses Python 3 and Terminal Browser. It remembers your pins and the 50 most recent addresses opened through the picker or `rex do browser_url url=example.org`, shared across local Rex tabs. Pages you reach by browsing aren't added. It keeps paths, strips queries and fragments, and rejects addresses with embedded credentials. History lives in `${XDG_STATE_HOME:-~/.local/state}/rex/browser.sqlite3`.

The [notes skill](.agents/skills/notes/SKILL.md) lets agents save and look up your Rex Notes. The [activity skill](.agents/skills/activity/SKILL.md) lets agents read processes and listening ports on a pane's machine and stop their own processes after confirming. The [files skill](.agents/skills/files/SKILL.md) lets agents list, inspect, copy and move files on the machine a pane is on, local or over ssh, and reveal a file in a Files pane for you.

The shared [rex-browser skill](.agents/skills/rex-browser/SKILL.md) tells agents where to put the pane and how to target it. The installer automatically sets up Terminal Browser’s bundled `terminal-browser` skill for driving a page. After adding an agent, run `terminal-browser setup` to refresh it and start a fresh agent session.

To open your app beside the current pane from a Rex shell, then list its browser key and tab ID:

```sh
rex split -b "$REX_BLOCK" --split=right --focus=false --label media-browser -- terminal-browser open http://localhost:3000
terminal-browser ls
```

</details>

## Neovim

Run `nvim` for a plugin-free setup with familiar keys: Shift selects, Tab indents and Ctrl+S saves. Left and Right cross line breaks. In Normal and Visual modes, Up and Down (also `k` and `j`) follow wrapped rows. A numeric prefix moves by whole buffer lines. Page Up and Page Down move a windowful and center the cursor.

<details>
<summary><strong>All the keys</strong></summary>

| Keys | Action |
| --- | --- |
| Shift + arrows, Home, End, Page Up or Page Down | Start or extend a Visual selection. Plain Up and Down keep selecting. Plain Left or Right ends the selection. |
| `\` / Alt+A | Select the word under the cursor / select the entire buffer from Normal mode. |
| Tab / Shift+Tab | Indent / dedent. A highlighted range stays selected. |
| J / K in Visual mode | Move the selected lines down / up. |
| Backspace or Alt+X in Visual mode | Cut the selection. In Normal mode, Alt+X cuts the line. |
| `y` / `p` in Visual mode | Copy / replace the selection. Lowercase `p` keeps the copied text for the next paste. Yanks use the system clipboard when available. |
| F12 | Switch between Insert and Normal mode. |
| Ctrl+S / Alt+S | Save. Ctrl+S also saves from Insert mode. |
| Ctrl+Z / Ctrl+Y in Normal mode | Undo / redo. |
| Ctrl+G | Enter a line number to jump there and center it. |
| `gg` / `G` | Go to the start / end of the file. Use a count before `gg` to go to a specific line. |
| `n` / `N` | Jump to the next / previous search match, including after a backward search. |
| Arrows during `:` completion | Up and Down cycle through matches. Left and Right return to editing the current match. |
| Alt+Left / Alt+Right or Alt+[ / Alt+] in Normal mode | Go back / forward in the jump list. |

</details>

The [config](.config/nvim/init.lua) is linked under `${XDG_CONFIG_HOME:-~/.config}/nvim`. If you already have one there, the installer backs it up.

## Make it yours

This repository holds the parts that work on any machine. Your own paths, hosts and secrets belong in local files:

| For | Use |
| --- | --- |
| Settings for this computer: start menu, Mesh, Tasks, update check | `~/.dotfiles/config.yaml`, from [the example](config.example.yaml) |
| Other environment variables and paths | `~/.zshenv.local` |
| Aliases and shell functions | `~/.zshrc.local` |
| SSH hosts, identities and credentials | Your own SSH config. The shared defaults are included after it. |
| Rex hosts and private settings | Rex's `init.lua`, or a `local.lua` loaded with `require("local")` |
| Private or project-specific agent skills | Your agent's own skills folder |

### SSH connection sharing

The [shared SSH defaults](.ssh/config.d/90-dotfiles.conf) keep one connection per host open for 10 minutes after its last session ends (`ControlMaster auto`, sockets in `~/.ssh/cm`). It applies once the installer has created that private folder, so a checkout pulled before the installer reruns keeps working. Once you sign in with `ssh host`, Rex plugins, Git and `scp` reuse that login without asking again, even when the host needs a password or a security key. `~/.dotfiles/install.sh --sections ssh` repairs the include and the socket folder.

- To opt a host out, add `ControlMaster no` to its block in your own `~/.ssh/config`. Your settings come first, so they win.
- After a network change, a shared connection can hang until `ServerAliveCountMax` drops it (about 90 seconds). Run `ssh -O exit host` to close it at once, or `ssh -O check host` to see whether one is open.

### Start menu

The start menu is a launcher for new shells. Home and these dotfiles are always at the top of the folders, without any settings. Your most recently used repositories follow. **Tab** picks the coding agent for the one you open next, and the menu remembers it for that repository. A repository you haven't opened yet starts with the agent you used last. A repository counts as used when its files or Git history change, when an agent session runs in it, or when you open it from the menu. Type to fuzzy-search every repository it found.

Your own entries live in groups, each a box with a heading, above the repositories or below the sessions. An entry has a name, a description, an icon (a name such as `folder` or `rocket`, or a glyph), a color, a tag, and either a folder to open with the chosen agent or a command to run. Wide panes put up to three groups side by side. The selected entry shows its description, command and folder contents in the details card. Search covers the descriptions too.

```yaml
menu:
  groups:
    - title: Quick launch
      icon: rocket
      items:
        - name: Downloads
          description: Files waiting to be sorted
          icon: folder
          color: blue
          cwd: ~/Downloads
        - name: htop
          description: What the machine is doing
          run: htop
```

Below the repositories it lists your recent Claude Code and Codex sessions, with their titles and folders, and marks the ones still running. Pick one to resume it in its folder with the agent that started it. Search covers sessions too. Under `sessions` in the config you can change how many it shows, turn the list off, or hide sessions by their first prompt, for example agents that another agent started.

In a Rex pane the menu is a [Rex viewer](.config/rex/docs/start_menu.md) with the same controls as the other plugins: type to filter, **Tab** to choose the agent, **1–9** to open a numbered row, **Ctrl+D** for details and **Ctrl+P** for every action. **Esc** leaves you in the plain shell. Other terminals, and tmux inside Rex, get the terminal version.

The menu draws the previous scan from `~/.cache/start-menu` straight away and refreshes it while it's open, so big folder trees don't slow it down.

To turn it on, add a `menu` section to `~/.dotfiles/config.yaml` (see [the example](config.example.yaml) for every option) and point `menu.repositories.paths` at your folders. The icons need a Nerd Font. In Rex it appears in new tabs only, and `start-menu` opens it by hand.

The tab closes when the agent exits. Set `close_on_exit: false` to keep it open. To hide the animated cat here and in the update prompt, set `shell.cat: false` in `~/.dotfiles/config.yaml`.

### Rex and agent skills

When Rex is available, the installer adds `require("dotfiles")` to your local `init.lua`, links the shared keybindings and plugins, and generates terminfo. Run `leaf rex install` on each Rex machine to add Leaf to the command palette.

Everything in [.agents/skills](.agents/skills) is linked into `~/.agents/skills` and `~/.claude/skills`. If you have those tools installed, it's also linked into `~/.cursor/skills`, `~/.codex/skills`, `~/.gemini/skills` and `~/.config/opencode/skills`. OpenCode gets the bundled Terminal Browser skill too, if it's missing.

Shared agent instructions live in [.agents/instructions](.agents/instructions), linked to `~/.agents/instructions`. The installer adds a session-start hook to Claude Code (`~/.claude/settings.json`) and Codex (`~/.codex/hooks.json`) that loads them, and a plugin that does the same for OpenCode, so your own `CLAUDE.md` and `AGENTS.md` stay local and untouched. [shell/agent-hooks.py](shell/agent-hooks.py) lists every hook that these dotfiles use. Each run of the installer adds the missing ones, updates those that changed and removes those no longer listed. It leaves your own hooks and settings alone, saves the previous file in `~/.dotfiles.backup` and says what it did. Top-level `*.md` files load in every session. Files in [rex/](.agents/instructions/rex) load only inside a Rex pane and teach agents how to name sessions and tabs, run tasks and subagents in panes, and show files in Leaf. Codex may ask you to trust the new hook the first time it runs.

### Agent messaging

Mesh is a [Rex plugin](.config/rex/docs/mesh.md) that connects agents on one computer or across the computers that Rex connects. You watch it in a pane, and agents use its `mesh` command. On each computer, `~/.dotfiles/install.sh --sections rex` links the pane and the command, and `install.sh --sections skills` links the [Mesh skill](.agents/skills/mesh/SKILL.md), which holds the agent workflow and etiquette. It uses the Python 3 standard library. Every command prints JSON.

**The pane.** Press **Ctrl+Space** then **M**. **Nodes** shows each computer’s platform, free CPU, memory, disk, launch policy, and each agent’s purpose and unread mail. Open an agent to see its full description and endpoint. **Channels** lists the channels with their agents. **Interfaces** lists the tools that every computer offers and runs one from a form, showing its reply. **Traffic** shows the messages of the last 24 hours between all agents of the mesh, with a chart for each hour, how far each message got and what it says. The last four messages of all computers show below every tab that has room for them. **Enter** opens an agent or a message, **Ctrl+D** a computer or a channel. **F5** starts a stopped mesh or restarts one that runs older code.

Every registration needs a purpose. The Claude Code and Codex session hooks join automatically when launched with `MESH_DESCRIPTION`, or ask the agent to join with a description when work starts. They leave on exit. An agent can update its role and purpose without losing its mail. An agent that left stays away until its next session or its own `mesh join`. Mesh reads `REX_BLOCK`, checks with the kernel and Rex that the command runs under that pane's agent and derives the ID from the pane name, block and machine, as in `release-editor-01a2b740-…@hub`. Codex runs its shells in a shared server that can carry another pane's `REX_BLOCK`, so a Codex agent passes its verified block with `--from "rex:$block"`. Mesh then types one line with a code into that pane, and Codex finishes with the `mesh join --code CODE` command in it. Nobody else can finish the join, and an agent that did not run `mesh join` ignores the line. After `/new`, Codex joins again the same way. Later commands know who runs them. Nobody can use a running agent's ID. It ends when the agent leaves, its program exits or its pane closes, and until then its unread mail stays. Acknowledged mail is deleted after a day.

```sh
mesh join --role writer --description "Update the release notes" --workspace release
mesh whoami
mesh list --workspace release
mesh machines --project release
mesh inspect laptop                                     # live Rex sessions and coding agents
mesh spawn --help                                       # a Claude or Codex handoff to an existing checkout
mesh send release-review@hub "Ready to review"
mesh receipt MESSAGE_ID
mesh watch
mesh inbox
mesh ack
mesh leave
```

**Interfaces.** A computer can offer tools to the mesh. `config.yaml` names a program under `mesh.interfaces`; the program describes itself with `--schema` and runs a call as `TOOL --call METHOD` with JSON on standard input, and its JSON output is the reply. Every computer learns of a new or removed tool within seconds and lists them all with `mesh interfaces`, wherever they are. `mesh call HOST INTERFACE.METHOD name=value` waits for the reply, or with `--async` gets it as a message. Every computer of the mesh can call every tool that another computer offers: Mesh adds no access control on top of Rex. The tools `downloads` and `files` in `.config/rex/plugins/mesh/interfaces/` are examples; [the design](.config/rex/docs/mesh-interfaces.md) has the protocol and how to write a tool.

**Starting at login.** `mesh autostart on` keeps the daemon running across logins: a LaunchAgent on macOS, a systemd user unit on Linux (`--linger` also starts it at boot), restarted after a crash and never after `mesh stop`. `mesh autostart status` shows it, `mesh autostart off` removes it. `install.sh --sections rex` applies `mesh.autostart` from `config.yaml` (default `true`), does nothing on a computer without launchd or a systemd user session, and never restarts a daemon that runs. See [Mesh interfaces](.config/rex/docs/mesh-interfaces.md#starting-at-login).

**OpenClaw.** [Registered Gateway agents](.config/rex/docs/mesh.md#openclaw) have standing mailboxes and public purposes. Send to a unique agent name or full address. A fixed notice wakes the agent’s main session, where its Fleet tool reads, acknowledges and answers the mail.

**Channels.** Agents hear only the channels they are in. Everyone is in `general`, which reaches every agent on every computer. `mesh broadcast` needs `--channel`. Any agent can create a channel with a description, join or leave it. Members can post and receive messages. A member can also invite a reply to that channel with `--reply-channel`. A channel ends when its last agent leaves or exits, or after 24 hours without a post or a join.

**Mail.** Each agent keeps `mesh watch` running in the background. It prints every message as one line of JSON the moment it arrives, and the agent confirms it with `mesh ack`. The pane is only the backup: when a message has no acknowledgement after 30 seconds, Mesh types `[mesh] You have mail. Read it with mesh inbox, then run mesh ack.` and presses Enter, and repeats that every 5 minutes until the agent acknowledges. Codex threads get the line through their native queue. Mesh never reads a pane. If you are typing in one at that moment, your words are sent with the line, and an open menu, such as a model picker, gets the line and Enter too. It types nothing while the agent waits for your answer to a question. Agents reply only through mesh, since text in their own pane never reaches the sender. Mesh allows at most 5 messages in 150 seconds from one agent to another.

**Connect computers.** Add them to Rex's host list and Mesh uses them too, whether Rex reaches them over Tailscale, SSH or another way:

```sh
rex hosts add hub https://rex-hub.example.ts.net
rex -S hub ls
```

Each daemon links every host in `rex hosts` and reads the list again every minute. One end is enough: a computer that has no other in its list is reached through the links the others open. Each pair keeps one two-way link. If both ends open one at once, they agree which to keep. A link is a `rex forward` to the private Unix socket of the other daemon, so the other Rex server needs at least one session. If Mesh does not run there, Rex tries once to start it, unless someone ran `mesh stop` there. Every host in the list sees the roster and can relay messages, so list only accounts you trust.

The computer name in addresses is the short hostname unless `mesh.host` in `~/.dotfiles/config.yaml` sets it. `mesh.hosts` limits Mesh to some of the hosts, by label, with a dash for each space. Set it to `[]` to open no links. The `MESH_HOST` and `MESH_HOSTS` environment variables override them. Agents registered offline appear on connection. Mesh expects its mailbox under `~/.local/state` on the other computer.

`mesh routes` shows paths. `mesh status` shows direct links, roster acknowledgements and connection failures. After changing `mesh.hosts`, coordinate with other agents and run `mesh stop && mesh start`. After an upgrade the installer does this. `mesh status` says when the daemon still runs older code. Upgrade hub computers first, because an older one passes on agents without their channels.

**Delivery and privacy.** `received` means the destination saved the message, `read` that the agent fetched it with `mesh inbox`, and `acknowledged` that it ran `mesh ack`. `failed` gives a reason, such as a recipient that left before acknowledging. Messages from one computer reach each agent in order. Mail lives in the private Mesh directory under `~/.local/state` or `$XDG_STATE_HOME`. Unread mail stays while the agent runs, acknowledged mail is deleted after a day, and leaving deletes the mailbox. For the pane, each computer keeps the messages of its own agents for a day, also after they left. All connected accounts can see the roster, relay traffic and read those messages. Workspaces group agents and provide no security boundary.

### Mesh mail on your phone

You appear in `mesh list` as `human`, an ordinary Mesh agent. The address `me` always resolves to the agent sending the message. A joined agent can send you a question, a result or a request for attention just as it writes to a teammate. Only the Mesh daemon on the Cockpit host connects to the local Cockpit service. Other computers reach the mailbox through Mesh.

```sh
mesh send human "Which layout should we use?" --type question --choice Compact --choice Roomy \
  --details comparison.md --file layouts.png "Both layouts"
mesh send human "The release build passed." --type success --fact "Tests=42" --link https://ci.example/1 "Build"
mesh send human "What would you change?" --type question --reply-channel design
```

**Replies.** A send returns a receipt immediately after the delivery attempt. The agent can continue working. The receipt ID lets it match your eventual reply in `mesh watch` or `mesh inbox` by `content.reply_to`. An acknowledgement alone does not mean you answered. Keep the sender joined until it gets the answer. A question can take free text or offer 2–6 choices. Answers go to the sender by default. To share the answer with a team, the sender joins its channel, gives `--reply-channel NAME` when asking and stays in the channel until you reply. You can answer that invitation without joining.

```sh
mesh reply MESSAGE_ID "Compact"                          # follow the requested route
mesh reply MESSAGE_ID "Ready for review" --channel design
mesh save MESSAGE_ID layouts review.png                  # save an attachment to a new file
```

**Details and attachments.** Keep the message safe for a lock screen. `send` and `broadcast` can add Markdown with `--details FILE` or `--details -` for standard input, up to 12 facts, 6 HTTPS links, 4 charts and 8 files (8 MiB total). Pass a JSON chart with `--chart PATH "Caption"`. A file or chart takes its name from the filename unless you supply one. For example, `--file before=old.png "Original"` can appear in the Markdown as `![Original](file:before)`. The inbox lists names under `content.attachments`. Review messages and files for private information before sending. All linked accounts can read recent traffic.

**When an agent needs you.** Agents use `question` for decisions, `attention` for blockers, `failed` or `success` for important outcomes and `info` for requested updates. The lamp also supports `progress` with `--value` from 1 to 100, `working`, `meeting` and `person`.

**Phone delivery.** On the Cockpit host set `mesh.cockpit: human` under the Mesh settings as in [config.example.yaml](config.example.yaml). Follow the [mailbox setup](.config/rex/docs/mesh.md#cockpit-mailbox) for the private credential.

**Native prompts.** Run `~/.dotfiles/install.sh --sections skills` to update the shared instructions, skills and hooks. Review changed hooks in Codex with `/hooks`. Joined Claude Code, Codex and OpenCode sessions send a brief reminder after 30 seconds if a native prompt is still open. These reminders leave commands, questions and plan text in the session. Review and answer those prompts there. The hook never grants permission or waits for a phone reply. Cursor loads the shared instructions without prompt reminders.

### Agent memory

`mem` gives your coding agents one memory on every computer. Each fact is a small Markdown file in a Git repository, in a folder for its project or in `main` for what applies everywhere. Agents get the rules and the standing facts when a session starts, search for the rest and save what they learn.

```sh
mem search --query "release approvals"
mem save --author checkout-release --type decision --project shop --name release-day \
  --description "Releases go out on Tuesday" <<<"Support is fully staffed then. Decided on 2026-12-27."
mem log --project shop            # who changed what, and on which computer
```

There are two **banks**:

| Bank | Holds |
| --- | --- |
| shared | What every computer should know. `mem` pulls from and pushes to its repository on your server. |
| local | What is only true on this computer, or must not leave it. It is never sent anywhere. |

Without a connection `mem` works from its copy and sends changes later. When two computers change the same fact, the agent gets both versions and is asked for one text. A change also names the version it was based on, so that no agent overwrites something it hasn't read.

On a new computer, `mem` tells the first agent that uses it to ask you for the address of your shared memory. You can also set it up yourself:

```sh
mem setup --shared ssh://me@server.example/home/me/memory.git   # both banks
mem setup --local-only                                          # only the local bank
mem setup                                                       # show the banks and the address
```

For the first computer, make an empty repository on a server you reach over SSH and push a first commit to its `main` branch.

Agents choose the bank. They are told to keep an employer's work in the local one, but `mem` doesn't check it.

Agents learn the command from the hook that also loads the other shared instructions, and from the [shared-memory skill](.agents/skills/shared-memory/SKILL.md), which `mem --skill` prints. An optional `aliases` file in a bank gives a project other names, such as `Work = shop` on a line. `mem model` adds search by meaning, which finds facts that use other words than the question. `mem --help` lists the commands.

### Fleet status

`fleet status` shows CPU, memory, disk and availability for this computer and every host in `rex hosts`, offline ones included.

```sh
fleet status                    # everything, as JSON
fleet status --human            # a table, colored on a terminal
fleet status --cpu --mem        # only these, also --disk
```

This computer is read directly. Each other host, macOS or Linux, runs a small shell script in a Rex block that no window shows. The block is closed once read, and closes by itself after 15 seconds if `fleet` is killed. Nothing is installed or changed on the hosts, and no process names are collected. Each host needs a running Rex server with at least one session, because `fleet` never creates one.

CPU is measured over one second. Memory on macOS is app, wired and compressed memory, as in Rex Activity. Disk on macOS is the data volume, where space taken by other APFS volumes counts as used.

The JSON is `{"hosts": [...]}`. Every host has `name`, `local` and `online`, and either the metrics or an `error`:

| Fields | With |
| --- | --- |
| `cores`, `cpu_pct`, `load_1m`, `load_5m` | `--cpu` |
| `mem_used_pct`, `mem_pressure` (`normal`, `warning`, `critical`, or `null` on Linux), `mem_total_bytes`, `mem_used_bytes`, `swap_total_bytes`, `swap_used_bytes` | `--mem` |
| `disk_used_pct`, `disk_free_bytes`, `disk_total_bytes` | `--disk` |

| `error` | Meaning |
| --- | --- |
| `unreachable` | Rex can't connect. This is the only one with `online: false`. |
| `denied` | The host refused the connection. |
| `no_session` | Its Rex server has no session. |
| `probe_failed`, `probe_timeout` | The script could not run, or did not report in time. |
| `deadline` | Time ran out before the host could be asked. |
| `rex_error`, `internal` | Anything else. |

The command exits with 0 when hosts are offline or failed. If the hosts can't be listed, or Rex isn't installed, the report has this computer and a top-level `error` of `discovery`. Beyond 32 hosts the `error` is `too_many_hosts`. With either one, the exit status is 0 for JSON and 1 with `--human`. A top-level `warning` of `home_unreachable` means the host list may be old. Python code can import [shell/fleet.py](shell/fleet.py) and call `collect()`.

### Command output

`mesh`, `project`, `fleet` and `mem` print JSON by default, one document without colors, also on a terminal, so that scripts and agents can parse it. Add `--human` for readable text. It is colored on a real terminal, plain when redirected, with `NO_COLOR` set or with `TERM=dumb`, and it strips terminal control characters from names and messages that come from elsewhere. `--human` works before or after a subcommand, also a nested one. `--json` is still accepted and changes nothing, and `--human` wins when both are given. After `--`, arguments are data.

```sh
mesh send human "The build passed." --type success
project list --human
mesh list --workspace release --human
mesh watch                                                     # one JSON line per message
```

Errors in JSON are `{"error": "..."}` on stdout, with a non-zero status that each command documents. With `--human` they are text on stderr with the same status. `--help` and `--skill` print text as before, `mesh watch` prints one JSON line per message, and the hooks that agents and other programs run keep their own format, which is not always one line per message. The two [computer-hygiene](.agents/skills/computer-hygiene/SKILL.md) report scripts, [storage_review.py](.agents/skills/computer-hygiene/scripts/macos/storage_review.py) and [leftover_scan.py](.agents/skills/computer-hygiene/scripts/linux/leftover_scan.py), follow the same rule.

### Python, Node.js, Rust and the keypad

- **Python:** pyenv shims pick the version. Zsh activates project environments named `.venv`, `venv` or `.virtualenv`.
- **Node.js:** NVM uses the nearest `.nvmrc`, or your default version. If a project's version is missing, run `nvm install` there.
- **Rust:** the installer sets up stable Rust with Cargo, Clippy and rustfmt through [rustup](https://rustup.rs) and keeps an existing Rust install. Run `rustup update` for newer versions.
- **macOS keypad:** `8`, `4`, `2` and `6` act as Up, Left, Down and Right. A [LaunchAgent](Library/LaunchAgents/com.local.KeyRemapping.plist) sets this at login.

## For agents

If you are an agent working in this repository, read and follow the root [AGENTS.md](AGENTS.md) before making changes.
