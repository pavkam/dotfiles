#!/bin/bash
# ---------------------------------------------------------------------------
# | pavkam's .dotfiles installation script.                                 |
# |                                                                         |
# | No warranties are provided, no responsibility is taken. You're on your  |
# | own! I will recommend you backup your home before trying this script.   |
# ---------------------------------------------------------------------------

# ============================================================================
# Constants and Configuration
# ============================================================================

# Paths
LOG_FILE="$HOME/.dotfiles.log"
BACKUP_DIR="$HOME/.dotfiles.backup"

function resolve_script_path() {
  local script=$1 directory target
  while [ -L "$script" ]; do
    target=$(readlink "$script") || return 1
    case "$target" in
      /*) script=$target ;;
      *) script=$(dirname "$script")/$target ;;
    esac
  done
  directory=$(cd -P -- "$(dirname "$script")" && pwd) || return 1
  printf '%s/%s\n' "$directory" "${script##*/}"
}

DOTFILES_SCRIPT_PATH=$(resolve_script_path "${BASH_SOURCE[0]}") || exit 1
DOTFILES_DIR=${DOTFILES_SCRIPT_PATH%/*}

# Git repositories
OH_MY_ZSH_GIT_REPO="https://github.com/ohmyzsh/ohmyzsh.git"
POWER_LEVEL_10K_GIT_REPO="https://github.com/romkatv/powerlevel10k.git"
ZSH_AUTO_SUGGESTIONS_GIT_REPO="https://github.com/zsh-users/zsh-autosuggestions"
ZSH_HISTORY_SUBSTRING_GIT_REPO="https://github.com/zsh-users/zsh-history-substring-search"
ZSH_SYNTAX_HIGHLIGHTING_GIT_REPO="https://github.com/zsh-users/zsh-syntax-highlighting"
NVM_INSTALL_URL="https://raw.githubusercontent.com/nvm-sh/nvm/v0.41.0/install.sh"
PY_ENV_GIT_REPO="https://github.com/pyenv/pyenv.git"
PY_ENV_VIRTUALENV_GIT_REPO="https://github.com/pyenv/pyenv-virtualenv.git"
CLAUDE_CODE_INSTALL_URL="https://claude.ai/install.sh"
LEAF_INSTALL_URL="https://leaf.dipxsy.app"
LEAF_FORMULA="deepanshumishraa/tap/leaf"

# Colors
if [ -t 1 ] && [ -n "$TERM" ] && [ "$TERM" != dumb ]; then
  RED=$(tput setaf 1)
  GREEN=$(tput setaf 2)
  YELLOW=$(tput setaf 3)
  BLUE=$(tput setaf 4)
  CYAN=$(tput setaf 6)
  NORMAL=$(tput sgr0)
  BOLD=$(tput bold)
  CLEAR_LINE="\r$(tput el)"
fi

# Output state
IS_ROLLING=0

# ============================================================================
# Color Helper Functions
# ============================================================================

function color_red() { echo -n "${RED}$*${NORMAL}"; }
function color_green() { echo -n "${GREEN}$*${NORMAL}"; }
function color_yellow() { echo -n "${YELLOW}$*${NORMAL}"; }
function color_blue() { echo -n "${BLUE}$*${NORMAL}"; }
function color_cyan() { echo -n "${CYAN}$*${NORMAL}"; }
function color_bold() { echo -n "${BOLD}$*${NORMAL}"; }

# ============================================================================
# Setup and Error Handling
# ============================================================================

# Test log file creation
if ! echo -ne "" >"$LOG_FILE" 2>/dev/null; then
  echo "Unable to create a log file in your home directory. This is a minimum requirement."
  exit 1
fi

# Death trap for nested errors
trap "exit 1" TERM
export TOP_PID=$$

function die() {
  [ $IS_ROLLING -eq 1 ] && echo
  echo
  echo "$(color_red "✗ Terminating due to an error! Check '$LOG_FILE' for details.")"

  if [ $$ -eq $TOP_PID ]; then
    exit 1
  else
    kill -s TERM $TOP_PID
  fi
}

# Logging
function log() {
  local timestamp
  timestamp=$(date '+%d/%m/%Y %H:%M:%S')
  echo "[$timestamp] $1" | sed -r "s/\\x1B\\[([0-9]{1,3}(;[0-9]{1,2})?)?[mGK]//g" >>"$LOG_FILE"
}

function log_echo() {
  log "$1"
  echo "$1"
}

function whoops() {
  [ $IS_ROLLING -eq 1 ] && echo

  log_echo "$(color_red "✗ Whoops: $1")"
  die
}

function err() {
  [ $IS_ROLLING -eq 1 ] && echo

  log_echo "$(color_red "✗ Error: $1")"
  die
}

function warn() {
  [ $IS_ROLLING -eq 1 ] && echo

  log_echo "$(color_yellow "⚠ Warning: $1")"
  IS_ROLLING=0
}

function info() {
  [ $IS_ROLLING -eq 1 ] && echo

  log_echo "$1"
  IS_ROLLING=0
}

function roll() {
  log "$1"
  if [ -t 1 ]; then
    echo -ne "${CLEAR_LINE}$(color_cyan "→") $1\r"
    IS_ROLLING=1
  fi
}

function success() {
  [ $IS_ROLLING -eq 1 ] && echo

  log_echo "$(color_green "✓ $1")"
  IS_ROLLING=0
}

# Run command with output redirected to log file
function run() {
  "$@" 1>>"$LOG_FILE" 2>>"$LOG_FILE"
}

function run_downloaded_installer() (
  local script
  script=$(mktemp "${TMPDIR:-/tmp}/dotfiles-installer.XXXXXX") || return 1
  trap 'rm -f -- "$script"' EXIT
  run curl -fsSL "$1" -o "$script" && run "$2" "$script"
)

# Install only the executable from an upstream Linux release.
function install_linux_release() (
  local name=$1 url=$2 checksums_url=$3 member=${4:-}
  if command -v "$name" &>/dev/null || [ -x "$HOME/.local/bin/$name" ]; then
    return 0
  fi

  roll "Installing $name..."
  local work_dir asset checksum program
  work_dir=$(mktemp -d "${TMPDIR:-/tmp}/dotfiles-release.XXXXXX") || return 1
  trap 'rm -f -- "$work_dir/payload" "$work_dir/checksums" "$work_dir/program"; rmdir -- "$work_dir"' EXIT
  asset=${url##*/}
  run curl -fsSL "$url" -o "$work_dir/payload" &&
    run curl -fsSL "$checksums_url" -o "$work_dir/checksums" || return 1
  checksum=$(awk -v asset="$asset" 'NF == 1 || $2 == asset || $2 == "*" asset { print $1; exit }' "$work_dir/checksums")
  printf '%s  %s\n' "$checksum" "$work_dir/payload" | run sha256sum --check || return 1

  program="$work_dir/payload"
  if [ -n "$member" ]; then
    program="$work_dir/program"
    tar -xOzf "$work_dir/payload" "$member" >"$program" 2>>"$LOG_FILE" || return 1
  fi

  run mkdir -p "$HOME/.local/bin" && run install -m 755 "$program" "$HOME/.local/bin/$name"
)

# ============================================================================
# File and Directory Management
# ============================================================================

function force_dir() {
  [ -z "$1" ] && whoops "Expected one argument to function."

  local dir_name
  dir_name=$(dirname -- "$1")
  if ! run mkdir -p "$dir_name"; then
    err "Failed to create the directory '$dir_name'."
  fi
}

function link() {
  [ -z "$1" ] && whoops "Expected at least one argument to function."

  local source_path=$1
  local target_path=${2:-$1}
  local source_full="$DOTFILES_DIR/${source_path#./}"
  local target_full backup_path
  case "$target_path" in
    "$HOME"/*) target_full=$target_path; backup_path="$BACKUP_DIR/${target_path#"$HOME"/}" ;;
    /*) target_full=$target_path; backup_path="$BACKUP_DIR/external$target_path" ;;
    *) target_full="$HOME/${target_path#./}"; backup_path="$BACKUP_DIR/${target_path#./}" ;;
  esac

  [ ! -e "$source_full" ] && whoops "The file or directory '$source_full' does not exist."

  roll "Creating a symlink from '$source_full' to '$target_full'..."

  local has_backup=0
  if [ -L "$target_full" ] && [ "$target_full" -ef "$source_full" ]; then
    return 0
  fi

  if [ -e "$target_full" ] || [ -L "$target_full" ]; then
    local backup_base=$backup_path suffix=0
    while [ -e "$backup_path" ] || [ -L "$backup_path" ]; do
      suffix=$((suffix + 1))
      backup_path="$backup_base.$suffix"
    done
    force_dir "$backup_path"
    run mv "$target_full" "$backup_path" || err "Failed to back up '$target_full'."
    roll "Backed up '$target_full' to '$backup_path'."
    has_backup=1
  fi

  force_dir "$target_full"
  if ! run ln -s "$source_full" "$target_full"; then
    if [ "$has_backup" -eq 1 ] && [ ! -e "$target_full" ] && [ ! -L "$target_full" ]; then
      run mv "$backup_path" "$target_full"
    fi
    err "Failed to link '$target_full'."
  fi
}

function check_installed() {
  [ -z "$1" ] && whoops "Expected one argument to function."

  if command -v "$1" >/dev/null; then
    roll "Command '$1' has been found."
    return 0
  else
    warn "Command '$1' not found."
    return 1
  fi
}

function pull_or_clone_repo() {
  [ -z "$3" ] && whoops "Expected three arguments to function."

  local repo_name=$1
  local target_dir=$2
  local repo_url=$3

  roll "Installing $repo_name using git..."
  if [ -d "$target_dir/.git" ]; then
    roll "$repo_name is already installed. Pulling..."
    (
      cd "$target_dir" || err "Failed to change directory to '$target_dir'."
      if run git pull; then
        roll "Updated the '$repo_name' git repository to the latest version."
      else
        err "Failed to update '$repo_name' git repository."
      fi
    )
  else
    roll "Cloning '$repo_name' repository from '$repo_url'..."
    if ! run git clone "$repo_url" "$target_dir"; then
      err "Failed to clone '$repo_name' git repository."
    fi
    roll "Cloned the '$repo_name' repository into '$target_dir'."
  fi
}

function is_package_installed() {
  [ -z "$2" ] && whoops "Expected two arguments to function."
  run $1 "$2"
}

function debian_package_installed() {
  [ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null)" = installed ]
}

function install_packages() {
  [ -z "$2" ] && whoops "Expected two arguments to function."

  warn "Installing packages: $2"
  # shellcheck disable=SC2086
  if ! run $1 $2; then
    err "Failed to install one or more packages from the list: $2"
  fi
}

function check_and_collect_packages() {
  local check_command=$1
  shift
  local packages_to_install=""

  for package in "$@"; do
    if ! is_package_installed "$check_command" "$package"; then
      packages_to_install="${packages_to_install:+$packages_to_install }$package"
    fi
  done

  echo "$packages_to_install"
}

function check_or_install_zsh() {
  roll "Checking if the current shell is zsh..."
  local shell_name
  shell_name=${SHELL##*/}

  if [ "$shell_name" != "zsh" ]; then
    warn "The current shell ('$shell_name') is not zsh. Setting zsh as default..."
    if [ -t 0 ]; then
      chsh -s "$(command -v zsh)" || warn "Could not set Zsh as the login shell."
    else
      warn "Run 'chsh -s $(command -v zsh)' from a terminal to set Zsh as the login shell."
    fi
  else
    roll "Current shell is already set to zsh."
  fi
}

function configure_ssh() (
  umask 077
  local config="$HOME/.ssh/config"
  run mkdir -p "$HOME/.ssh/config.d" || err "Failed to create the SSH config directory."
  link .ssh/config.d/90-dotfiles.conf
  if ! grep -Eq '^[[:space:]]*Include[[:space:]]+(~/.ssh/)?config\.d/90-dotfiles\.conf[[:space:]]*$' "$config" 2>/dev/null; then
    # Apply shared defaults after this machine's host-specific configuration.
    printf '\nHost *\n    Include ~/.ssh/config.d/90-dotfiles.conf\n' >>"$config" || err "Failed to update '$config'."
  fi
  run chmod 600 "$config" || err "Failed to set SSH config permissions."
)

function configure_agent_skills() {
  # Shared skills live in ~/.agents/skills; agents that read their own folder get a link too.
  local skill name dir
  for skill in "$DOTFILES_DIR"/.agents/skills/*/; do
    [ -f "$skill/SKILL.md" ] || continue
    name=$(basename -- "$skill")
    link ".agents/skills/$name"
    for dir in .claude .cursor .codex .config/opencode; do
      if [ "$dir" = .claude ] || [ -d "$HOME/$dir" ]; then
        link ".agents/skills/$name" "$dir/skills/$name"
      fi
    done
  done
}

function configure_rex() (
  umask 077
  local config="${REX_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/rex/init.lua}"
  local config_dir bootstrap
  case "$config" in
    /*) ;;
    *) config="$PWD/$config" ;;
  esac
  config_dir=$(dirname -- "$config")
  link .config/rex/lib/ui.lua "$config_dir/lib/ui.lua"
  link .config/rex/lib/sidebar.lua "$config_dir/lib/sidebar.lua"
  local plugin
  for plugin in files processes ports notes; do
    link ".config/rex/plugins/$plugin" "$config_dir/plugins/$plugin"
  done
  link .config/rex/sidebars.lua "$config_dir/sidebars.lua"
  link .config/rex/dotfiles.lua "$config_dir/dotfiles.lua"

  if ! grep -Fxq 'require("dotfiles")' "$config" 2>/dev/null; then
    if [ -e "$config" ] && [ ! -f "$config" ]; then
      err "Rex config '$config' must be a file."
    fi
    bootstrap=$(mktemp "$config_dir/.rex-init.XXXXXX") || err "Failed to create a temporary Rex config."
    trap 'rm -f -- "$bootstrap"' EXIT
    {
      printf 'require("dotfiles")\n\n'
      if [ -f "$config" ]; then cat "$config"; fi
    } >"$bootstrap" && run mv "$bootstrap" "$config" || err "Failed to update '$config'."
  fi

  if command -v rex >/dev/null && ! run rex terminfo setup --entry-only; then
    warn "Could not install Rex terminfo. See '$LOG_FILE'."
  fi
)

function load_keyboard_remapping() {
  local label=com.local.KeyRemapping domain
  domain="gui/$(id -u)"
  if launchctl print "$domain" >/dev/null 2>&1; then
    if launchctl print "$domain/$label" >/dev/null 2>&1; then
      run launchctl bootout "$domain/$label" || return 1
    fi
    run launchctl bootstrap "$domain" "$HOME/Library/LaunchAgents/$label.plist"
  fi
}

function has_gui() {
  # Check if system has a graphical environment (GUI/X11/Wayland/macOS)

  # macOS always has GUI on desktop systems
  if [ "$DISTRO_DARWIN" != "" ]; then
    return 0
  fi

  # Check for X11
  if [ -n "$DISPLAY" ]; then
    return 0
  fi

  # Check for Wayland
  if [ -n "$WAYLAND_DISPLAY" ]; then
    return 0
  fi

  # Check if loginctl shows a graphical session (systemd-based systems)
  if command -v loginctl &>/dev/null; then
    if loginctl show-session "$(loginctl --no-legend | awk '{print $1}' | head -1)" -p Type 2>/dev/null | grep -q "Type=wayland\|Type=x11"; then
      return 0
    fi
  fi

  # No GUI detected
  return 1
}

if [ "$#" -gt 0 ]; then
  if [ "$#" -ne 1 ] || [ "$1" != --rex-only ]; then
    printf 'Usage: %s [--rex-only]\n' "$0" >&2
    exit 2
  fi
  configure_rex || err "Failed to configure Rex."
  exit 0
fi

echo
info "$(color_blue "                              MEOW        |\__/,|   (\`\ ")"
info "$(color_blue "                                  MEOW  _.|o o  |_   ) )")"
info ".------------------------------------- $(color_blue "(((")---$(color_blue "(((")------------------------."
info "$(color_bold "| Welcome to pavkam's .dotfiles installer. Hope you enjoy the process!  |")"
info "|                                                                       |"
info "| This installer will perform the following changes:                    |"
info "|   $(color_cyan "→") Installs system dependencies (Arch/Debian/Darwin)                 |"
info "|   $(color_cyan "→") Configures zsh, oh-my-zsh and plugins (powerlevel10k, etc.)       |"
info "|   $(color_cyan "→") Sets up git configuration and global settings                     |"
info "|   $(color_cyan "→") Creates symlinks for all dotfiles and configurations              |"
info "|   $(color_cyan "→") Installs development tools (Go, npm packages, pyenv, nvm)         |"
info "|   $(color_cyan "→") Installs Claude Code                                              |"
info "|   $(color_cyan "→") Configures terminal tools (bat, fzf, ripgrep, etc.)               |"
info "|   $(color_cyan "→") Sets up VS Code extensions (if installed)                         |"
info "|   $(color_cyan "→") Creates backups of existing configurations                        |"
info ":-----------------------------------------------------------------------:"
info "| $(color_yellow "⚠  WARNING: This installer comes with absolutely no guarantees!")       |"
info "| $(color_yellow "⚠  Please backup your home directory for safety reasons.")              |"
info "-------------------------------------------------------------------------"
echo

roll "Checking for basic dependencies..."

CORE_DEPENDENCIES=(sudo git)
for utility in "${CORE_DEPENDENCIES[@]}"; do
  if ! command -v "$utility" >/dev/null; then
    err "The core utility '$utility' is not installed."
  fi
done

# Auto-update code
roll "Checking for the latest version of these .dotfiles..."
(
  cd "$DOTFILES_DIR" || err "Failed to change directory to '$DOTFILES_DIR'."

  current_branch=$(git branch --show-current)

  if [ "$current_branch" != "main" ]; then
    warn "Skipping the update of .dotfiles located at '$DOTFILES_DIR'. The current branch is not 'main'."
    exit 0
  fi

  if ! git rev-parse --verify '@{upstream}' >/dev/null 2>&1; then
    warn "Skipping the update of this checkout. The main branch has no upstream."
    exit 0
  fi

  current_revision=$(git rev-parse HEAD)
  if ! run git pull --ff-only; then
    err "Failed to update the .dotfiles located at '$DOTFILES_DIR'."
  fi

  new_revision=$(git rev-parse HEAD)
  [ "$current_revision" != "$new_revision" ] && exit 2
  exit 0
)

case $? in
  2)
    warn "A new version of the .dotfiles has been pulled. Re-running the install script..."
    exec "$BASH" "$DOTFILES_SCRIPT_PATH" "$@"
    ;;
  1)
    exit 1
    ;;
esac

# Setup the backup directory
roll "Ensuring backup directory '$BACKUP_DIR' exists..."
if [ ! -d "$BACKUP_DIR" ]; then
  run mkdir -p "$BACKUP_DIR" || err "Failed to create the backup directory '$BACKUP_DIR'."
  roll "Created the backup directory '$BACKUP_DIR'."
else
  roll "Backup directory already exists."
fi

# Check dependencies (commands that should be installed)
roll "Checking your GNU/Linux distribution..."

DISTRO_ARCH=""
DISTRO_DEBIAN=""
DISTRO_DARWIN=""
if [ -f /etc/arch-release ]; then
  DISTRO_ARCH="Arch-based Linux"
elif [ -f /etc/debian_version ]; then
  DISTRO_DEBIAN=$(cat /etc/debian_version)
elif [ "$(uname -s)" = Darwin ]; then
  DISTRO_DARWIN=Darwin
fi

# On Darwin, prepend Homebrew's bin so brew-installed tools win over stale
# /usr/local binaries (e.g. an old root-owned Node .pkg shadowing brew's npm).
# Use `brew shellenv` so we pick up the right prefix on both Apple Silicon
# (/opt/homebrew) and Intel (/usr/local).
if [ "$DISTRO_DARWIN" != "" ]; then
  if [ -x /opt/homebrew/bin/brew ]; then
    eval "$(/opt/homebrew/bin/brew shellenv)"
  elif [ -x /usr/local/bin/brew ]; then
    eval "$(/usr/local/bin/brew shellenv)"
  fi
fi

# Base packages (same name across all distros)
BASE_PACKAGES=(
  git mc make diffutils less ripgrep bat tree gcc
  automake binutils bc bash bzip2 cmake coreutils curl
  dialog htop llvm lz4 perl ruby wget zip fzf ncdu
  tmux
)

# GNU/Linux packages (same name on Arch and Debian, but not Darwin)
GNU_LINUX_PACKAGES=(
  zsh sed util-linux vim iproute2
)

if [ "$DISTRO_ARCH" != "" ]; then
  roll "This is an Arch-based distribution '$DISTRO_ARCH'. Checking installed packages..."

  if ! pacman -Si bash >/dev/null 2>&1; then
    run sudo pacman -Syu --noconfirm || err "Failed to initialize the Arch package databases."
  fi

  ARCH_PACKAGES=(
    fd go lua pyenv python bind bluez-tools zsh-completions protobuf docker
    actionlint github-cli helm gitleaks python-virtualenv alsa-lib openssh procps-ng
  )
  for arch_package in yay dotnet-runtime dotnet-sdk mono kind shellcheck thefuck; do
    if pacman -Si "$arch_package" >/dev/null 2>&1; then
      ARCH_PACKAGES+=("$arch_package")
    fi
  done

  # Arch GUI packages (fonts, etc)
  ARCH_GUI_PACKAGES=(
    ttf-noto-nerd ttf-nerd-fonts-symbols-mono
  )

  PACKAGES=("${BASE_PACKAGES[@]}" "${GNU_LINUX_PACKAGES[@]}" "${ARCH_PACKAGES[@]}")

  # Add GUI packages if GUI is detected
  if has_gui; then
    roll "GUI environment detected. Will install GUI packages..."
    PACKAGES=("${PACKAGES[@]}" "${ARCH_GUI_PACKAGES[@]}")
  else
    roll "No GUI environment detected. Skipping GUI packages..."
  fi

  roll "Checking which packages need to be installed..."
  packages_to_install=$(check_and_collect_packages "pacman -Q" "${PACKAGES[@]}")
  if [ "$packages_to_install" != "" ]; then
    install_packages "sudo pacman -S --noconfirm" "$packages_to_install"
    success "Packages installed successfully"
  else
    success "All packages already installed"
  fi
elif [ "$DISTRO_DEBIAN" != "" ]; then
  roll "This is a Debian-based distribution '$DISTRO_DEBIAN'. Checking installed packages..."

  # CGO tools need libc headers on minimal images too.
  DEBIAN_PACKAGES=(
    fd-find golang-go global lua5.3 mono-runtime python3
    bind9-utils bluez apt-utils default-jre procps
    protobuf-compiler gh python3-virtualenv openssh-client shellcheck libc6-dev
  )
  run sudo apt-get update || err "Failed to update apt package lists."
  # Leaf uses the ALSA runtime. Debian and Ubuntu renamed it in newer releases.
  if apt-cache show libasound2t64 >/dev/null 2>&1; then
    DEBIAN_PACKAGES+=(libasound2t64)
  else
    DEBIAN_PACKAGES+=(libasound2)
  fi
  PACKAGES=("${BASE_PACKAGES[@]}" "${GNU_LINUX_PACKAGES[@]}" "${DEBIAN_PACKAGES[@]}")

  roll "Checking which packages need to be installed..."
  packages_to_install=$(check_and_collect_packages "debian_package_installed" "${PACKAGES[@]}")
  if [ "$packages_to_install" != "" ]; then
    install_packages "sudo apt-get install -y" "$packages_to_install"
    success "Packages installed successfully"
  else
    success "All packages already installed"
  fi

elif [ "$DISTRO_DARWIN" != "" ]; then
  roll "This is Mac. Checking installed packages using brew..."
  command -v brew &>/dev/null || err "Can only proceed if 'homebrew' is installed already."

  roll "Preparing brew ..."
  if ! run brew update; then
    err "Failed to prepare 'brew' for our needs."
  fi

  # Brew packages
  roll "Checking brew packages..."
  DARWIN_PACKAGES=(
    fd gnu-sed go global lua bind nvm pyenv pyenv-virtualenv python
    yarn grep jq moreutils buf
    zsh-completions protobuf actionlint gh helm kind gitleaks virtualenv shellcheck
  )
  PACKAGES=("${BASE_PACKAGES[@]}" "${DARWIN_PACKAGES[@]}")

  roll "Checking which packages need to be installed..."
  packages_to_install=$(check_and_collect_packages "brew list --formula" "${PACKAGES[@]}")
  if [ "$packages_to_install" != "" ]; then
    install_packages "brew install --formula" "$packages_to_install"
  else
    roll "All brew packages already installed."
  fi

  if ! run brew list --formula "$LEAF_FORMULA"; then
    roll "Installing leaf..."
    if ! run brew tap deepanshumishraa/tap ||
      ! run brew trust --formula "$LEAF_FORMULA" ||
      ! run brew install --formula "$LEAF_FORMULA"; then
      err "Failed to install $LEAF_FORMULA."
    fi
  fi

  # Codex ships as a cask even though it is a CLI.
  DARWIN_CASK_PACKAGES=(codex)
  if has_gui; then
    DARWIN_CASK_PACKAGES+=(
      temurin font-hack-nerd-font font-symbols-only-nerd-font font-jetbrains-mono
    )
  fi

  roll "Checking which cask packages need to be installed..."
  packages_to_install=$(check_and_collect_packages "brew list --cask" "${DARWIN_CASK_PACKAGES[@]}")
  if [ "$packages_to_install" != "" ]; then
    install_packages "brew install --cask" "$packages_to_install"
  else
    roll "All brew cask packages already installed."
  fi
else
  err "This platform is not supported by the installer."
fi

export PYENV_ROOT="${PYENV_ROOT:-$HOME/.pyenv}"
if [ -x "$PYENV_ROOT/bin/pyenv" ]; then
  export PATH="$PYENV_ROOT/bin:$PATH"
elif [ "$DISTRO_DEBIAN" != "" ] && ! command -v pyenv >/dev/null; then
  pyenv_checkout="$HOME/.local/share/pyenv"
  if [ ! -x "$pyenv_checkout/bin/pyenv" ]; then
    pull_or_clone_repo pyenv "$pyenv_checkout" "$PY_ENV_GIT_REPO"
  fi
  export PATH="$pyenv_checkout/bin:$PATH"
fi
if [ -n "$DISTRO_ARCH$DISTRO_DEBIAN" ] && ! command -v pyenv-virtualenv-init >/dev/null &&
  [ ! -x "$PYENV_ROOT/plugins/pyenv-virtualenv/bin/pyenv-virtualenv-init" ]; then
  pull_or_clone_repo pyenv-virtualenv "$PYENV_ROOT/plugins/pyenv-virtualenv" "$PY_ENV_VIRTUALENV_GIT_REPO"
fi
run pyenv rehash || err "Failed to initialize Python shims."

# shellcheck source=shell/nvm.sh
. "$DOTFILES_DIR/shell/nvm.sh"
if ! dotfiles_load_nvm; then
  roll "Installing nvm..."
  PROFILE=/dev/null run_downloaded_installer "$NVM_INSTALL_URL" bash || err "Failed to install nvm."
  dotfiles_load_nvm || err "Failed to load nvm."
fi

if [ "$(nvm version default)" = N/A ]; then
  installed_node=$(nvm version node)
  if [ "$installed_node" = N/A ]; then
    roll "Installing Node.js LTS with nvm..."
    run nvm install --lts || err "Failed to install Node.js LTS."
    installed_node=$(nvm version node)
  fi
  run nvm alias default "$installed_node" || err "Failed to set the default Node.js version."
fi
run nvm use --silent default || err "Failed to select the default Node.js version."

if [ -n "$DISTRO_ARCH$DISTRO_DEBIAN" ]; then
  case $(uname -m) in
    x86_64) linux_arch=amd64; gitleaks_arch=x64 ;;
    aarch64|arm64) linux_arch=arm64; gitleaks_arch=arm64 ;;
    *) linux_arch="" ;;
  esac

  if [ -n "$linux_arch" ]; then
    kind_binary="https://github.com/kubernetes-sigs/kind/releases/download/v0.33.0/kind-linux-$linux_arch"
    install_linux_release kind "$kind_binary" "$kind_binary.sha256sum" || err "Failed to install kind."
    if [ -n "$DISTRO_DEBIAN" ]; then
      # Use upstream releases for tools whose apt availability varies by release.
      actionlint_version=1.7.12
      gitleaks_version=8.30.1
      actionlint_release="https://github.com/rhysd/actionlint/releases/download/v$actionlint_version"
      gitleaks_release="https://github.com/gitleaks/gitleaks/releases/download/v$gitleaks_version"
      helm_archive="https://get.helm.sh/helm-v4.3.2-linux-$linux_arch.tar.gz"

      install_linux_release actionlint "$actionlint_release/actionlint_${actionlint_version}_linux_$linux_arch.tar.gz" \
        "$actionlint_release/actionlint_${actionlint_version}_checksums.txt" actionlint || err "Failed to install actionlint."
      install_linux_release gitleaks "$gitleaks_release/gitleaks_${gitleaks_version}_linux_$gitleaks_arch.tar.gz" \
        "$gitleaks_release/gitleaks_${gitleaks_version}_checksums.txt" gitleaks || err "Failed to install gitleaks."
      install_linux_release helm "$helm_archive" "$helm_archive.sha256" "linux-$linux_arch/helm" || err "Failed to install helm."
    fi

    if ! command -v leaf &>/dev/null && [ ! -x "$HOME/.local/bin/leaf" ]; then
      if [ -n "$DISTRO_DEBIAN" ] && ! dpkg --compare-versions "$(getconf GNU_LIBC_VERSION | awk '{ print $2 }')" ge 2.35; then
        warn "Skipping leaf. Its Linux binary requires glibc 2.35 or later."
      else
        roll "Installing leaf..."
        run_downloaded_installer "$LEAF_INSTALL_URL" sh || err "Failed to install leaf."
      fi
    fi
  else
    warn "Upstream Linux binaries for these tools are configured for x86_64 and ARM64."
  fi
fi

if [ -n "$DISTRO_ARCH$DISTRO_DEBIAN$DISTRO_DARWIN" ] &&
  ! command -v claude &>/dev/null && [ ! -x "$HOME/.local/bin/claude" ]; then
  roll "Installing Claude Code..."
  run_downloaded_installer "$CLAUDE_CODE_INSTALL_URL" bash || err "Failed to install Claude Code."
fi

# Optional dependencies
if command -v npm &>/dev/null && ! run npm list -g --depth=0 editorconfig; then
  roll "Installing npm packages ..."

  if ! run npm install -g editorconfig; then
    whoops "Failed to install npm packages."
  fi
fi

# Check all required dependencies are installed
CORE_DEPENDENCIES_CHECK=(git vim zsh fzf mc gcc diff make less sed head chsh go tree ln readlink ssh pyenv node npm)
ARCH_DEPENDENCIES=(fd rg bat)
DEBIAN_DEPENDENCIES=(fdfind rg batcat)
if [ "$DISTRO_ARCH" != "" ]; then
  DEPENDENCIES=("${CORE_DEPENDENCIES_CHECK[@]}" "${ARCH_DEPENDENCIES[@]}")
elif [ "$DISTRO_DEBIAN" != "" ]; then
  DEPENDENCIES=("${CORE_DEPENDENCIES_CHECK[@]}" "${DEBIAN_DEPENDENCIES[@]}")
elif [ "$DISTRO_DARWIN" != "" ]; then
  DARWIN_DEPENDENCIES=(fd rg bat)
  DEPENDENCIES=("${CORE_DEPENDENCIES_CHECK[@]}" "${DARWIN_DEPENDENCIES[@]}")
else
  DEPENDENCIES=("${CORE_DEPENDENCIES_CHECK[@]}")
fi

has_missing_dependencies=0
for dependency in "${DEPENDENCIES[@]}"; do
  if ! check_installed "$dependency"; then
    has_missing_dependencies=1
  fi
done

if [ $has_missing_dependencies -eq 1 ]; then
  err "Please install the missing dependencies before continuing the installation!"
else
  roll "All dependencies are installed."
fi

# Setup the shell & Oh-My-Zsh
check_or_install_zsh

oh_my_zsh_dir=${ZSH:-$HOME/.oh-my-zsh}
pull_or_clone_repo "Oh-My-Zsh" "$oh_my_zsh_dir" "$OH_MY_ZSH_GIT_REPO"

power_level_10k_dir=${ZSH_CUSTOM:-$oh_my_zsh_dir/custom}/themes/powerlevel10k
pull_or_clone_repo "Power-level 10K" "$power_level_10k_dir" "$POWER_LEVEL_10K_GIT_REPO"

zsh_autosuggestions_dir=${ZSH_CUSTOM:-$oh_my_zsh_dir/custom}/plugins/zsh-autosuggestions
pull_or_clone_repo "Zsh Auto-Suggestions" "$zsh_autosuggestions_dir" "$ZSH_AUTO_SUGGESTIONS_GIT_REPO"

zsh_history_substring_dir=${ZSH_CUSTOM:-$oh_my_zsh_dir/custom}/plugins/zsh-history-substring-search
pull_or_clone_repo "Zsh History Substring Search" "$zsh_history_substring_dir" "$ZSH_HISTORY_SUBSTRING_GIT_REPO"

zsh_syntax_highlighting_dir=${ZSH_CUSTOM:-$oh_my_zsh_dir/custom}/plugins/zsh-syntax-highlighting
pull_or_clone_repo "Zsh Syntax Highlighting" "$zsh_syntax_highlighting_dir" "$ZSH_SYNTAX_HIGHLIGHTING_GIT_REPO"

# Remove links left behind by configuration these dotfiles no longer ship.
roll "Removing links to retired dotfiles..."
while IFS= read -r -d '' stale_link; do
  case $(readlink "$stale_link") in
    "$DOTFILES_DIR"/*)
      run rm -f -- "$stale_link" || warn "Failed to remove the stale link '$stale_link'."
      ;;
  esac
done < <({
  find "$HOME" -maxdepth 1 -type l ! -exec test -e {} \; -print0
  [ -d "$HOME/.config" ] && find "$HOME/.config" -maxdepth 3 -type l ! -exec test -e {} \; -print0
} 2>/dev/null)

# Create all the symlinks
roll "Creating all symlinks..."

link .dir_colors
link .gitconfig
link .gitignore.global
link .gitattributes.global
link .editorconfig
link Pipfile
link .zshrc
link .zshenv
link .zprofile
link .zshrc.p10k
link .curlrc
link .wgetrc
link .nuget/NuGet/NuGet.Config
link .config/mc
link .config/htop
link .config/bat
link .docker/config.json
link .docker/daemon.json
link .docker/features.json

if [ "$DISTRO_DARWIN" = "" ]; then
  link .config/Code/User/settings.json
  link .config/Code/User/keybindings.json
else
  link .config/Code/User/settings.json "./Library/Application Support/Code/User/settings.json"
  link .config/Code/User/keybindings.json "./Library/Application Support/Code/User/keybindings.json"
  link "./Library/KeyBindings/DefaultKeyBinding.dict"
  link "./Library/LaunchAgents/com.local.KeyRemapping.plist"
  load_keyboard_remapping || warn "Could not load the numpad remap. See '$LOG_FILE'."
fi

configure_ssh || err "Failed to configure SSH."
configure_rex || err "Failed to configure Rex."
configure_agent_skills || err "Failed to link agent skills."
link .aws/cli/alias

roll "Setting up bat..."
bat_command=bat
if [ "$DISTRO_DEBIAN" != "" ] && ! command -v bat >/dev/null; then
  bat_command=batcat
fi
if ! run "$bat_command" cache --build; then
  warn "Failed to build the bat cache. See '$LOG_FILE'."
fi
roll "Bat ready to use!"

if check_installed "code"; then
  roll "Installing VS Code extensions..."
  # Individual extensions may be unavailable (e.g. when `code` is a
  # VSCodium shim that uses Open VSX instead of the Microsoft Marketplace,
  # or when an extension has been renamed/removed). Don't abort the whole
  # installer for that — just warn and move on.
  while IFS= read -r extension || [ -n "$extension" ]; do
    case "$extension" in ''|\#*) continue ;; esac
    run code --install-extension "$extension" </dev/null || warn "Failed to install VS Code extension '$extension'."
  done <"$DOTFILES_DIR/vs-extensions.txt"

  roll "Finished installing VS Code extensions."
else
  warn "VS Code not installed. Skipping extension installation."
fi

# Prepare go stuff, if installed
if command -v go &>/dev/null; then
  roll "Installing go packages..."
  export GOPATH="${GOPATH:-$HOME/.go}"

  GO_PACKAGES=(
    "github.com/pressly/goose/v3/cmd/goose@latest"
    "github.com/incu6us/goimports-reviser/v3@latest"
    "github.com/golang/protobuf/protoc-gen-go@latest"
    "google.golang.org/grpc/cmd/protoc-gen-go-grpc@latest"
    "gotest.tools/gotestsum@latest"
    "github.com/segmentio/golines@latest"
    "github.com/go-delve/delve/cmd/dlv@latest"
  )

  for go_package in "${GO_PACKAGES[@]}"; do
    go_command=${go_package%@*}
    go_command=${go_command##*/}
    if [ -x "${GOBIN:-$GOPATH/bin}/$go_command" ]; then
      continue
    fi
    roll "Installing go package: $go_package ..."
    if ! run go install -v "$go_package"; then
      err "Failed to install go package: $go_package"
    fi
  done

  roll "Finished installing go packages..."
fi

# Create local configuration files if they don't exist
for config_file in .zshrc.local .zshenv.local; do
  local_config_file="$HOME/$config_file"
  if [ ! -f "$local_config_file" ]; then
    config_name="${config_file%.local}"
    echo "# Place all your personalized '$config_name' commands in this file." >"$local_config_file"
    roll "Created $local_config_file file to hold personalized commands."
  fi
done

echo
info "$(color_blue "                                   |\      _,,,---,,_         ")"
info "$(color_blue "                              ZZZzz /,\`.-'\`'    -.  ;-;;,_  ")"
info "$(color_blue "                                   |,4-  ) )-,_. ,\ (  \`'-'  ")"
info "$(color_blue "                                  '---''(_/--'  \`-'\_)       ")"

echo
success "All done! You're good to go!"

echo
