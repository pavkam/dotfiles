# Dotfiles

## For agents

If you are an agent working in this repository, read and follow the root [AGENTS.md](AGENTS.md) before making changes.

## Setup

These dotfiles set up Zsh with Oh My Zsh, Powerlevel10k, and `fzf`. They use stock Vim and default tmux, and provide settings for VS Code, Git, Docker, and terminal utilities such as `bat`, `htop`, and Midnight Commander.

The installer also sets up development tools including Claude Code, GitHub CLI, Helm, kind, Actionlint, Gitleaks, virtualenv, and Leaf. [Shared Rex configuration](.config/rex/dotfiles.lua)

In Rex, press **Ctrl+Space** and then **F** for Files, **P** for Processes, or **O** for Ports. Use **F1** in any sidebar to see its shortcuts. Processes uses `ps`. Ports uses `lsof` or Linux's `ss` to list listeners.

On macOS, press **Ctrl+Space** then **Enter** to save the terminal selection or clipboard text, and **Ctrl+Space** then **N** to toggle Notes. Notes needs `python3` and stores notes on each machine.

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

## Local configuration

| Area | Where to keep machine-specific settings |
| --- | --- |
| Zsh | Put environment variables and paths in `~/.zshenv.local`. Put interactive shell aliases and functions in `~/.zshrc.local`. |
| SSH | Keep host aliases, identity settings, and credentials in your local SSH setup. The installer includes the shared defaults after your existing config. |
| Rex | The installer adds `require("dotfiles")` to the local `init.lua`, links the shared keybindings and plugins, and generates terminfo when Rex is available. Keep host settings in `init.lua` or a private `local.lua` loaded with `require("local")`. Run `leaf rex install` on each Rex machine to add Leaf to the command palette. |
| Agent skills | The installer links each skill in [.agents/skills](.agents/skills) into `~/.agents/skills`, `~/.claude/skills`, and, when those tools are installed, `~/.cursor/skills`, `~/.codex/skills` and `~/.config/opencode/skills`. Keep private or project-specific skills in those folders directly, not in this repository. |
| Updates | New interactive shells check for dotfiles updates in the background, at most once a day. When there are new commits, the next shell asks at its first prompt whether to pull and rerun the installer. Press `y` to install, `n` or Enter to snooze for two days, or Esc to ask again in the next shell. The 10-second countdown defaults to asking again. Run `dotfiles-update-preview` to try the prompt with the latest local commit without changing anything. Run `dotfiles-update` to update at any time. Set `DOTFILES_UPDATE_CHECK=0` in `~/.zshenv.local` to turn the check off, or set `DOTFILES_UPDATE_INTERVAL` and `DOTFILES_UPDATE_SNOOZE` (in seconds) to change the timings. It only checks `main` with an upstream, and keeps its state in `~/.local/state/dotfiles`. [Update check](shell/update-check.zsh) |
| Start menu | Create `~/.config/start-menu/menu.yaml` to show a launcher in new interactive shells (in Rex, new tabs only). It lists recently changed Git repositories, opened with the coding agent picked in its toggle (remembered between runs), plus your own commands. Type to fuzzy-search every repository it found. The tab closes when the agent exits (set `close_on_exit: false` to keep it). Icons need a Nerd Font. Copy [the example](shell/start-menu.example.yaml) to start. Run `start-menu` to open it by hand. Set `export DOTFILES_CAT=0` in `~/.zshenv.local` to hide the animated ASCII cat in both the launcher and update prompt. |

Pyenv shims select Python versions, and Zsh activates project environments named `.venv`, `venv`, or `.virtualenv`. NVM uses the nearest `.nvmrc` or the default Node.js version. Run `nvm install` inside a project when its required version is missing.

On macOS, the keypad maps `8`, `4`, `2`, and `6` to Up, Left, Down, and Right. A LaunchAgent applies the mapping at login. [Key remapping](Library/LaunchAgents/com.local.KeyRemapping.plist)
