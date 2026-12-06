# Dotfiles

## For agents

If you are an agent working in this repository, read and follow the root [AGENTS.md](AGENTS.md) before making changes.

## Setup

These dotfiles set up Zsh with Oh My Zsh, Powerlevel10k, and `fzf`. They use stock Vim and default tmux, and provide settings for Cursor, VS Code, Git, Docker, and terminal utilities such as `bat`, `htop`, and Midnight Commander.

The installer also sets up development tools including Claude Code, GitHub CLI, Helm, kind, Actionlint, Gitleaks, virtualenv, and Leaf. [Shared Rex configuration](.config/rex/dotfiles.lua)

In Rex, press **Ctrl+Space** and then **F** for Files, **P** for Processes, or **O** for Ports. Use **F1** in any sidebar to see its shortcuts. Processes uses `ps`. Ports uses `lsof` or Linux's `ss` to list listeners.

## Install

The installer supports macOS with Homebrew, Arch-based Linux with Pacman, and Debian-based Linux with APT. Have `git` and `sudo` available before starting.

```sh
git clone git@github.com:pavkam/dotfiles.git ~/.dotfiles
cd ~/.dotfiles
./install.sh
```

Review the installer before running it. It installs missing packages and links the shared configuration. Existing files replaced by symlinks go into `~/.dotfiles.backup`, and the installer writes its log to `~/.dotfiles.log`. [Installer](install.sh)

The Linux upstream binaries used by the installer target x86-64 and ARM64. Leaf also requires glibc 2.35 or later on Linux.

## Local configuration

| Area | Where to keep machine-specific settings |
| --- | --- |
| Zsh | Put environment variables and paths in `~/.zshenv.local`. Put interactive shell aliases and functions in `~/.zshrc.local`. |
| SSH | Keep host aliases, identity settings, and credentials in your local SSH setup. The installer includes the shared defaults after your existing config. |
| Rex | Keep host settings and machine-specific plugins in your local `init.lua` or load a private `local.lua` with `require("local")`. The installer links the shared sidebar plugins and generates terminfo locally when Rex is available. |

Pyenv shims select Python versions, and Zsh activates project environments named `.venv`, `venv`, or `.virtualenv`. NVM uses the nearest `.nvmrc` or the default Node.js version. Run `nvm install` inside a project when its required version is missing.

On macOS, the keypad maps `8`, `4`, `2`, and `6` to Up, Left, Down, and Right. A LaunchAgent applies the mapping at login. [Key remapping](Library/LaunchAgents/com.local.KeyRemapping.plist)
