# My personal `dotfiles`

Inside these `dotfiles` you will be able to find the following setup:

* General setup for Unix utilities including `mc`, `htop`, `wget`, `less`, and more,
* `tmux` with its default configuration,
* Claude Code via Anthropic's native installer,
* `actionlint`, `gh`, `helm`, `kind`, `gitleaks`, `virtualenv`, and `leaf`,
* `vscode` and its plugins,
* `fzf` and additional settings,
* `zsh`, including `oh-my-zsh`, `powerline` and plugins,
* `git` defaults and aliases,
* `.editorconfig` with tons of settings for `JetBrains` IDEs.
* other stuff...

# Noteworthy things

* The `dotfiles` were initially developed on **Manjaro Linux** and will tentatively install all dependencies on **Arch** (and related) distributions,
* Currently, I use `macOS` and `Homebrew` setups primarily during my day-to-day so the installer is mostly tailored toward that goal,
* My workflow is deeply influenced by `fzf` as well so a lot of commands will pipe output through the fuzzy finder,
* The installer uses stock Vim.

# Screens

![image](https://user-images.githubusercontent.com/7327309/147490417-8197f664-31df-45fe-87b4-74ae495cee19.png)
![image](https://user-images.githubusercontent.com/7327309/147490587-126afbd3-d68b-464d-b8e5-6abd6cb1a1dc.png)

# Installation

## Full

The following command will download and install the dotfiles:
```sh
git clone git@github.com:pavkam/dotfiles.git ~/.dotfiles && cd ~/.dotfiles && ./install.sh
```
> Please review the installer before running it.

On Linux, the upstream binary installs target x86-64 and ARM64. Leaf also requires glibc 2.35 or later.

Zsh uses pyenv shims for Python selection and activates a project's `.venv`, `venv`, or `.virtualenv`. NVM selects the nearest `.nvmrc` or the default Node.js version. Run `nvm install` inside a project when its required version is missing.

The installer adds shared SSH defaults after your existing `~/.ssh/config` entries. Keep host aliases, identity files, and credentials in your local SSH setup.

Rex loads the shared keybindings from `dotfiles.lua` through its local `init.lua`. Keep personal host settings and plugins in `init.lua` or import a private `local.lua` with `require("local")`. When Rex is installed, the installer also generates its terminfo entry locally.

On macOS, the keypad maps `8`, `4`, `2`, and `6` to Up, Left, Down, and Right. A LaunchAgent applies the mapping at login.
