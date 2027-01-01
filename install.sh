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
RUSTUP_INSTALL_URL="https://sh.rustup.rs"
CLAUDE_CODE_INSTALL_URL="https://claude.ai/install.sh"
TERMINAL_BROWSER_INSTALL_URL="https://terminal-browser.sh/install"
LEAF_INSTALL_URL="https://leaf.dipxsy.app"
LEAF_FORMULA="deepanshumishraa/tap/leaf"

# shellcheck source=shell/install-ui.sh
. "$DOTFILES_DIR/shell/install-ui.sh" || exit 1

function list_sections() {
  cat <<'EOF'
  packages  System packages via Homebrew, Pacman, or APT
  tools     Python shims, Node.js, Rust, and standalone developer tools
  npm       Global npm packages managed by these dotfiles
  shell     Zsh configuration, Oh My Zsh, and plugins
  config    Shared Git, terminal, and other application settings
  ssh       Shared SSH defaults
  rex       Rex plugins, configuration, and terminfo
  skills    Shared agent skills and instructions
  editors   Neovim and VS Code settings, plus VS Code extensions
  go        Go tools managed by these dotfiles
EOF
}

function usage() {
  cat <<EOF
Usage: $0 [--sections NAME[,NAME...] ...] [--skip-packages] [--update | --no-update]
       $0 --help | --list-sections | --preview | --update-only
       $0 --rex-only | --skills-only | --ssh-only

With no options, fast-forward main if it has an upstream and run the full setup.
Selected sections use the local checkout unless --update is given.
--skip-packages applies configuration and skips package, runtime, plugin, and extension installs.

Sections:
EOF
  list_sections
}

function usage_error() {
  printf '%s\n' "$1" >&2
  usage >&2
  exit 2
}

function pull_checkout() {
  git -C "$DOTFILES_DIR" pull --ff-only
}

# These entry points leave the previous installation log alone.
case "$1" in
  -h|--help) usage; exit 0 ;;
  --list-sections)
    [ "$#" -eq 1 ] || usage_error "--list-sections takes no other options."
    list_sections
    exit 0
    ;;
  --preview)
    [ "$#" -eq 1 ] || usage_error "--preview takes no other options."
    ui_preview
    exit $?
    ;;
  --update-only)
    [ "$#" -eq 1 ] || usage_error "--update-only takes no other options."
    pull_checkout
    exit $?
    ;;
esac

section_groups=("packages" "tools npm" "shell" "config ssh rex skills" "editors" "go")
requested_sections=()
skip_packages=0
update_mode=auto
legacy_section=

function add_sections() {
  local name
  local names=()
  case "$1" in
    ''|,*|*,|*,,*|*[[:space:]]*) usage_error "Expected section names separated by commas or spaces." ;;
  esac
  IFS=, read -r -a names <<<"$1"
  for name in "${names[@]}"; do
    case " ${section_groups[*]} " in
      *" $name "*) requested_sections+=("$name") ;;
      *) usage_error "Unknown section '$name'." ;;
    esac
  done
}

install_args=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    --sections)
      shift
      [[ $# -gt 0 && $1 != -* ]] || usage_error "--sections needs at least one section name."
      while [[ $# -gt 0 && $1 != -* ]]; do
        add_sections "$1"
        shift
      done
      continue
      ;;
    --sections=*) add_sections "${1#*=}" ;;
    --skip-packages) skip_packages=1 ;;
    --update|--no-update)
      [[ $update_mode == auto || $update_mode == "$1" ]] ||
        usage_error "--update and --no-update cannot be combined."
      update_mode=$1
      ;;
    --rex-only|--skills-only|--ssh-only)
      [ "${#install_args[@]}" -eq 1 ] || usage_error "$1 takes no other options."
      legacy_section=${1#--}
      legacy_section=${legacy_section%-only}
      requested_sections+=("$legacy_section")
      ;;
    *) usage_error "Unknown option '$1'." ;;
  esac
  shift
done

function is_package_section() {
  case "$1" in packages|tools|npm|go) return 0 ;; esac
  return 1
}

full_install=0
if (( ${#requested_sections[@]} == 0 && !skip_packages )); then
  full_install=1
elif (( skip_packages )); then
  for section in "${requested_sections[@]}"; do
    if is_package_section "$section"; then
      usage_error "--skip-packages cannot be combined with section '$section'."
    fi
  done
fi

function section_enabled() {
  if (( skip_packages )) && is_package_section "$1"; then
    return 1
  fi
  [[ ${#requested_sections[@]} -eq 0 || " ${requested_sections[*]} " == *" $1 "* ]]
}

# Keep the last installation log when refreshing only skill links.
if ! : >>"$LOG_FILE" || { [[ $legacy_section != skills ]] && ! : >"$LOG_FILE"; }; then
  printf 'Cannot write the installation log to %s.\n' "$LOG_FILE" >&2
  exit 1
fi

function log() {
  printf '[%s] %s\n' "$(date '+%d/%m/%Y %H:%M:%S')" "$1" >>"$LOG_FILE"
}

function stage() {
  ui_next
  log "[$ui_step/$ui_total] ${ui_stages[ui_step-1]}"
}

function finish() {
  # Subshells also write warnings, so count them in the shared log.
  local warnings
  warnings=$(grep -c '^\[[^]]*\] Warning: ' "$LOG_FILE")
  log "$1"
  ui_finish "$1" "${warnings:-0}"
}

function err() {
  log "Error: $1"
  ui_notice "$ui_red" '✗' "$1"
  ui_notice "$ui_grey" '↳' "Stopped during ${ui_stages[ui_step-1]}. See ~/.dotfiles.log."
  exit 1
}

function warn() {
  log "Warning: $1"
  ui_notice "$ui_gold" '!' "$1"
}

function roll() {
  log "$1"
  ui_activity "${2:-$1}"
}

# Run command with output redirected to log file
function run() {
  # sudo can prompt on /dev/tty even when command output is logged. Normally sudo_up_front
  # has already asked, so this only matters if the password could not be kept fresh.
  if [[ $1 == sudo && $ui_rich == 1 ]] && ! sudo -n true 2>/dev/null; then printf '\n'; fi
  "$@" 1>>"$LOG_FILE" 2>>"$LOG_FILE"
}

# Ask for the sudo password once, under the header card and before any progress line, then
# keep it fresh in the background so package installs never stop to ask mid-stage.
function sudo_up_front() {
  local reason
  if [[ $OSTYPE == linux* ]] && section_enabled packages; then
    reason='System packages'
  elif lua_tools_need_sudo; then
    reason='The Rex Lua tools'
  else
    return 0
  fi
  command -v sudo >/dev/null || return 0
  if ! sudo -n true 2>/dev/null; then
    ui_notice "$ui_blue" '›' "$reason need your password."
    sudo -v -p "$ui_pad     Password: " || err "sudo is needed to install $(tr '[:upper:]' '[:lower:]' <<<"$reason")."
    # Tidy up the question and the password line now that it is answered.
    if (( ui_rich )); then printf '\033[1A\033[K\033[1A\033[K'; fi
  fi
  ( while kill -0 "$$" 2>/dev/null && sudo -n -v 2>/dev/null; do sleep 50; done ) >/dev/null 2>&1 &
  sudo_keeper=$!
  trap 'kill "$sudo_keeper" 2>/dev/null' EXIT
}

# The Rex step installs luarocks and the Lua headers itself when they're missing (see
# install_lua_rock_tools), which needs sudo on Linux.
function lua_tools_need_sudo() {
  section_enabled rex && [[ $OSTYPE == linux* ]] && command -v lua >/dev/null || return 1
  command -v luarocks >/dev/null || return 0
  [ -f /etc/debian_version ] || return 1
  local version
  version=$(lua -e 'io.write((_VERSION:match("%d+%.%d+")))') || return 1
  ! debian_package_installed "liblua$version-dev"
}

function run_downloaded_installer() (
  local script
  script=$(mktemp "${TMPDIR:-/tmp}/dotfiles-installer.XXXXXX") || return 1
  trap 'rm -f -- "$script"' EXIT
  run curl -fsSL "$1" -o "$script" && run "$2" "$script" "${@:3}"
)

# Keep an existing Rust install. .zshenv adds Cargo's bin folder to PATH, so rustup leaves profiles alone.
function install_rust() {
  export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
  if ! command -v rustup >/dev/null && ! command -v cargo >/dev/null; then
    roll "Installing Rust with rustup..."
    run_downloaded_installer "$RUSTUP_INSTALL_URL" sh -y --no-modify-path || err "Failed to install Rust."
  fi
  if command -v rustup >/dev/null && ! run rustup default; then
    roll "Selecting the stable Rust toolchain..."
    run rustup default stable || err "Failed to set the default Rust toolchain."
  fi
}

function install_terminal_browser() {
  local browser skill_dir
  browser=$(command -v terminal-browser) || browser="${XDG_BIN_HOME:-$HOME/.local/bin}/terminal-browser"
  skill_dir="${AGENT_SKILLS_HOME:-$HOME/.agents/skills}/terminal-browser"
  if [ ! -x "$browser" ]; then
    roll "Installing terminal-browser..."
    TERMINAL_BROWSER_SKIP_SETUP=1 run_downloaded_installer "$TERMINAL_BROWSER_INSTALL_URL" bash </dev/null ||
      err "Failed to install terminal-browser."
  elif [ -f "$skill_dir/SKILL.md" ]; then
    return 0
  fi

  roll "Installing the terminal-browser agent skill..."
  # Setup reads /dev/tty directly and accepts the recommended skill without a controlling terminal.
  run python3 -c '
import subprocess, sys
sys.exit(subprocess.call(sys.argv[1:], start_new_session=True))
' "$browser" setup </dev/null || warn "Terminal Browser setup reported a problem. See ~/.dotfiles.log."
}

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
  [ -z "$1" ] && err "Expected one argument to function."

  local dir_name
  dir_name=$(dirname -- "$1")
  if ! run mkdir -p "$dir_name"; then
    err "Failed to create the directory '$dir_name'."
  fi
}

function link() {
  [ -z "$1" ] && err "Expected at least one argument to function."

  local source_path=$1
  local target_path=${2:-$1}
  local source_full
  case "$source_path" in
    /*) source_full=$source_path ;;
    *) source_full="$DOTFILES_DIR/${source_path#./}" ;;
  esac
  local target_full backup_path
  case "$target_path" in
    "$HOME"/*) target_full=$target_path; backup_path="$BACKUP_DIR/${target_path#"$HOME"/}" ;;
    /*) target_full=$target_path; backup_path="$BACKUP_DIR/external$target_path" ;;
    *) target_full="$HOME/${target_path#./}"; backup_path="$BACKUP_DIR/${target_path#./}" ;;
  esac

  [ ! -e "$source_full" ] && err "The file or directory '$source_full' does not exist."

  roll "Creating a symlink from '$source_full' to '$target_full'..." "Linking ${target_full##*/}"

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
  [ -z "$1" ] && err "Expected one argument to function."

  if command -v "$1" >/dev/null; then
    roll "Command '$1' has been found."
    return 0
  else
    warn "Command '$1' not found."
    return 1
  fi
}

function pull_or_clone_repo() {
  [ -z "$3" ] && err "Expected three arguments to function."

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
    ) || exit 1
  else
    roll "Cloning '$repo_name' repository from '$repo_url'..."
    if ! run git clone "$repo_url" "$target_dir"; then
      err "Failed to clone '$repo_name' git repository."
    fi
    roll "Cloned the '$repo_name' repository into '$target_dir'."
  fi
}

function is_package_installed() {
  [ -z "$2" ] && err "Expected two arguments to function."
  run $1 "$2"
}

function debian_package_installed() {
  [ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null)" = installed ]
}

function install_packages() {
  [ -z "$2" ] && err "Expected two arguments to function."

  roll "Installing packages: $2" "Installing missing packages"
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
  run mkdir -p "$HOME/.ssh/config.d" "$HOME/.ssh/cm" || err "Failed to create the SSH config directories."
  # ControlMaster sockets let anyone who can open them reuse the login.
  run chmod 700 "$HOME/.ssh/cm" || err "Failed to set SSH socket directory permissions."
  link .ssh/config.d/90-dotfiles.conf
  if ! grep -Eq '^[[:space:]]*Include[[:space:]]+(~/.ssh/)?config\.d/90-dotfiles\.conf[[:space:]]*$' "$config" 2>/dev/null; then
    # Apply shared defaults after this machine's host-specific configuration.
    printf '\nHost *\n    Include ~/.ssh/config.d/90-dotfiles.conf\n' >>"$config" || err "Failed to update '$config'."
  fi
  run chmod 600 "$config" || err "Failed to set SSH config permissions."
)

function configure_agent_skills() {
  # Shared skills live in ~/.agents/skills; agents that read their own folder get a link too.
  local skill name dir old_link
  local skill_dirs=(.agents .claude .cursor .codex .gemini .config/opencode)
  for skill in "$DOTFILES_DIR"/.agents/skills/*/; do
    [ -f "$skill/SKILL.md" ] || continue
    name=$(basename -- "$skill")
    for dir in "${skill_dirs[@]}"; do
      if [[ $dir == .agents || $dir == .claude || -d "$HOME/$dir" ]]; then
        link ".agents/skills/$name" "$dir/skills/$name"
      fi
    done
  done

  # Retire only renamed skills' old links created by this checkout, after their replacements exist.
  local renamed old new
  local renamed_skills=(low-disk-space:computer-hygiene rex-tasks:projects)
  for renamed in "${renamed_skills[@]}"; do
    old=${renamed%%:*} new=${renamed#*:}
    for dir in "${skill_dirs[@]}"; do
      old_link="$HOME/$dir/skills/$old"
      if [[ -L $old_link && ! -e $old_link &&
            $(readlink "$old_link") == "$DOTFILES_DIR/.agents/skills/$old" &&
            "$HOME/$dir/skills/$new" -ef "$DOTFILES_DIR/.agents/skills/$new" ]]; then
        run unlink "$old_link" || err "Failed to retire '$old_link'."
      fi
    done
  done

  # Upstream manages the terminal-browser skill but omits OpenCode.
  local browser_skill="${AGENT_SKILLS_HOME:-$HOME/.agents/skills}/terminal-browser"
  local opencode_skill="$HOME/.config/opencode/skills/terminal-browser"
  if [ -d "$HOME/.config/opencode" ] && [ -f "$browser_skill/SKILL.md" ] &&
    [ ! -e "$opencode_skill" ] && [ ! -L "$opencode_skill" ]; then
    link "$browser_skill" "$opencode_skill"
  fi
}

# busted runs the plugin specs (`busted` from .config/rex) and goes to ~/.luarocks.
# The plugins themselves need no rocks: work on a pane's machine runs in the
# Python backend (.config/rex/backend).
DEV_LUA_ROCKS=(busted)

# luarocks and the Lua headers busted's C modules compile against. The packages
# section installs them too; this keeps `install.sh --rex-only` self-sufficient.
function install_lua_rock_tools() {
  local version=$1
  if [[ $(uname -s) == Darwin ]]; then
    command -v luarocks >/dev/null && return 0
    command -v brew >/dev/null || err "Homebrew is needed to install luarocks."
    roll "Installing luarocks..."
    run brew install --formula luarocks || err "Failed to install luarocks."
  elif [ -f /etc/debian_version ]; then
    local -a missing=()
    debian_package_installed luarocks || missing+=(luarocks)
    debian_package_installed "liblua$version-dev" || missing+=("liblua$version-dev")
    [ "${#missing[@]}" -eq 0 ] && return 0
    roll "Installing ${missing[*]}..."
    run sudo apt-get install -y "${missing[@]}" || err "Failed to install ${missing[*]}."
  elif command -v pacman >/dev/null; then
    # Arch's lua package ships its headers.
    command -v luarocks >/dev/null && return 0
    roll "Installing luarocks..."
    run sudo pacman -S --needed --noconfirm luarocks || err "Failed to install luarocks."
  else
    command -v luarocks >/dev/null || err "Install luarocks and the Lua $version headers to install Lua rocks."
  fi
}

function install_lua_rocks() {
  command -v lua >/dev/null || { warn "Lua is missing; skipping Lua rocks."; return 0; }
  local version rock
  version=$(lua -e 'io.write((_VERSION:match("%d+%.%d+")))') || err "Failed to read the Lua version."
  install_lua_rock_tools "$version"
  local -a dev_tree=(--lua-version "$version" --local)
  for rock in "${DEV_LUA_ROCKS[@]}"; do
    if ! luarocks "${dev_tree[@]}" show "$rock" >/dev/null 2>&1; then
      roll "Installing Lua rock $rock for Lua $version..."
      run luarocks "${dev_tree[@]}" install "$rock" || err "Failed to install Lua rock '$rock'."
    fi
  done
}

function configure_rex() (
  umask 077
  install_lua_rocks
  local config="${REX_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/rex/init.lua}"
  local config_dir bootstrap
  case "$config" in
    /*) ;;
    *) config="$PWD/$config" ;;
  esac
  config_dir=$(dirname -- "$config")
  link .config/rex/lib/dot "$config_dir/lib/dot"
  link .config/rex/backend "$config_dir/backend"
  link .config/rex/lib/ui "$config_dir/lib/ui"
  link .config/rex/lib/ui.lua "$config_dir/lib/ui.lua"
  link .config/rex/lib/sidebar.lua "$config_dir/lib/sidebar.lua"
  local plugin
  for plugin in files notes browser tasks activity tmux agent_usage mesh start_menu; do
    link ".config/rex/plugins/$plugin" "$config_dir/plugins/$plugin"
  done
  for plugin in processes ports; do
    local old_link="$config_dir/plugins/$plugin"
    if [[ -L $old_link && $(readlink "$old_link") == "$DOTFILES_DIR/.config/rex/plugins/$plugin" ]]; then
      run unlink "$old_link" || err "Failed to retire '$old_link'."
    fi
  done
  link .config/rex/sidebars.lua "$config_dir/sidebars.lua"
  link .config/rex/dotfiles.lua "$config_dir/dotfiles.lua"

  if [[ $(uname -s) == Darwin ]] && ! defaults read com.superlogical.rex Workspace.terminalOptionKeyBehavior >/dev/null 2>&1; then
    run defaults write com.superlogical.rex Workspace.terminalOptionKeyBehavior -string leftActsAsAlt ||
      warn "Could not set Left Option to send Alt in Rex. See '$LOG_FILE'."
  fi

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

function detect_platform() {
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
}

function install_packages_section() {
  # Base packages (same name across all distros)
  BASE_PACKAGES=(
    git mc make diffutils less ripgrep bat tree gcc
    automake binutils bc bash bzip2 cmake coreutils curl
    dialog htop llvm lz4 perl ruby wget zip fzf ncdu
    tmux neovim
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
      fd go lua luarocks pyenv python bind bluez-tools zsh-completions protobuf docker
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

    roll "Checking packages..."
    packages_to_install=$(check_and_collect_packages "pacman -Q" "${PACKAGES[@]}")
    if [ "$packages_to_install" != "" ]; then
      install_packages "sudo pacman -S --noconfirm" "$packages_to_install"
      roll "Packages installed successfully"
    else
      roll "All packages already installed"
    fi
  elif [ "$DISTRO_DEBIAN" != "" ]; then
    roll "This is a Debian-based distribution '$DISTRO_DEBIAN'. Checking installed packages..."

    # CGO tools need libc headers on minimal images too.
    DEBIAN_PACKAGES=(
      fd-find golang-go global lua5.3 liblua5.3-dev luarocks mono-runtime python3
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

    roll "Checking packages..."
    packages_to_install=$(check_and_collect_packages "debian_package_installed" "${PACKAGES[@]}")
    if [ "$packages_to_install" != "" ]; then
      install_packages "sudo apt-get install -y" "$packages_to_install"
      roll "Packages installed successfully"
    else
      roll "All packages already installed"
    fi

  elif [ "$DISTRO_DARWIN" != "" ]; then
    roll "This is Mac. Checking installed packages using brew..."
    command -v brew &>/dev/null || err "Can only proceed if 'homebrew' is installed already."

    roll "Updating Homebrew..."
    if ! run brew update; then
      err "Failed to prepare 'brew' for our needs."
    fi

    # Brew packages
    roll "Checking brew packages..."
    DARWIN_PACKAGES=(
      fd gnu-sed go global lua luarocks bind nvm pyenv pyenv-virtualenv python
      yarn grep jq moreutils buf
      zsh-completions protobuf actionlint gh helm kind gitleaks virtualenv shellcheck
    )
    PACKAGES=("${BASE_PACKAGES[@]}" "${DARWIN_PACKAGES[@]}")

    roll "Checking packages..."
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

    roll "Checking Homebrew casks..."
    packages_to_install=$(check_and_collect_packages "brew list --cask" "${DARWIN_CASK_PACKAGES[@]}")
    if [ "$packages_to_install" != "" ]; then
      install_packages "brew install --cask" "$packages_to_install"
    else
      roll "All brew cask packages already installed."
    fi
  else
    err "This platform is not supported by the installer."
  fi
}

function install_tools_section() {
  local pyenv_checkout installed_node linux_arch gitleaks_arch
  local kind_binary actionlint_version gitleaks_version actionlint_release gitleaks_release helm_archive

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

  install_rust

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

  if [ -n "$DISTRO_DARWIN$linux_arch" ]; then
    install_terminal_browser
  fi
}

function check_dependencies() {
  # Check all required dependencies are installed
  CORE_DEPENDENCIES_CHECK=(git vim nvim zsh fzf mc gcc diff make less sed head chsh go tree ln readlink ssh pyenv node npm)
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
}

function configure_shell_plugins() {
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
}

function remove_stale_links() {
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
}

function configure_shared_files() {
  roll "Linking shared settings..."

  link .dir_colors
  link .gitconfig
  link .gitignore.global
  link .gitattributes.global
  link .editorconfig
  link Pipfile
  link .curlrc
  link .wgetrc
  link .nuget/NuGet/NuGet.Config
  link .config/mc
  link .config/htop
  link .config/bat

  if [ -n "$DISTRO_DARWIN" ]; then
    link "./Library/KeyBindings/DefaultKeyBinding.dict"
    link "./Library/LaunchAgents/com.local.KeyRemapping.plist"
    load_keyboard_remapping || warn "Could not load the numpad remap. See '$LOG_FILE'."
  fi

  link .aws/cli/alias
}

function configure_bat() {
  local bat_command=bat
  if [ "$DISTRO_DEBIAN" != "" ] && ! command -v bat >/dev/null; then
    bat_command=batcat
  fi
  command -v "$bat_command" >/dev/null || return 0
  roll "Setting up bat..."
  if ! run "$bat_command" cache --build; then
    warn "Failed to build the bat cache. See '$LOG_FILE'."
  fi
  roll "Bat ready to use!"
}

function install_editor_extensions() {
  if check_installed "code"; then
    roll "Installing VS Code extensions..."
    # Individual extensions may be unavailable (e.g. when `code` is a
    # VSCodium shim that uses Open VSX instead of the Microsoft Marketplace,
    # or when an extension has been renamed/removed). Don't abort the whole
    # installer for that — just warn and move on.
    while IFS= read -r extension || [ -n "$extension" ]; do
      case "$extension" in ''|\#*) continue ;; esac
      roll "Installing $extension..."
      run code --install-extension "$extension" </dev/null || warn "Failed to install VS Code extension '$extension'."
    done <"$DOTFILES_DIR/vs-extensions.txt"

    roll "Finished installing VS Code extensions."
  else
    warn "VS Code not installed. Skipping extension installation."
  fi
}

function install_go_section() {
  # Prepare go stuff, if installed
  if command -v go &>/dev/null; then
    roll "Installing go packages..."
    export GOPATH="${GOPATH:-$HOME/.go}"

    GO_PACKAGES=(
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
      roll "Installing go package: $go_package ..." "Installing $go_command..."
      if ! run go install -v "$go_package"; then
        err "Failed to install go package: $go_package"
      fi
    done

    roll "Finished installing go packages..."
  fi
}

function install_npm_section() {
  # Standalone runs use the same default Node as the full installer when it exists.
  if ! section_enabled tools; then
    # shellcheck source=shell/nvm.sh
    . "$DOTFILES_DIR/shell/nvm.sh"
    if dotfiles_load_nvm && [ "$(nvm version default)" != N/A ]; then
      run nvm use --silent default || err "Failed to select the default Node.js version."
    fi
  fi
  command -v npm >/dev/null || err "npm is unavailable. Install Node.js or run --sections tools,npm."

  if ! run npm list -g --depth=0 editorconfig; then
    roll "Installing npm packages ..."
    run npm install -g editorconfig || err "Failed to install npm packages."
  fi
}

function install_shell_section() {
  local config_file local_config_file config_name

  if (( !skip_packages )); then
    configure_shell_plugins
  fi

  link .zshrc
  link .zshenv
  link .zprofile
  link .zshrc.p10k

  # Create local configuration files if they don't exist
  for config_file in .zshrc.local .zshenv.local; do
    local_config_file="$HOME/$config_file"
    if [ ! -f "$local_config_file" ]; then
      config_name="${config_file%.local}"
      printf "# Place all your personalized '%s' commands in this file.\n" "$config_name" >"$local_config_file" ||
        err "Failed to create '$local_config_file'."
      roll "Created $local_config_file file to hold personalized commands."
    fi
  done
}

function configure_settings() {
  # One local file, config.yaml, holds every setting of this computer. Older places (menu.yaml, exports in
  # ~/.zshenv.local, mesh/openclaw.json, rex/task-boards.json) are moved into it, and kept in the backup.
  if ! command -v python3 &>/dev/null; then
    warn "Skipping settings: python3 is missing."
    return 0
  fi
  local migrated
  migrated="$(python3 "$DOTFILES_DIR/.config/rex/backend" settings migrate 2>&1)" ||
    { warn "Could not move the older settings into config.yaml: $migrated"; return 0; }
  case $migrated in
    Updated*) roll "$migrated" ;;
  esac
  if [ ! -f "$DOTFILES_DIR/config.yaml" ]; then
    roll "No config.yaml yet: copy config.example.yaml to $DOTFILES_DIR/config.yaml to set up the start menu and the rest."
  fi
  python3 "$DOTFILES_DIR/.config/rex/backend" settings refresh || true
}

function install_config_section() {
  if (( full_install )); then
    remove_stale_links
  fi
  configure_settings
  configure_shared_files
  configure_bat
}

function install_editors_section() {
  link .config/nvim "${XDG_CONFIG_HOME:-$HOME/.config}/nvim"
  if [ "$DISTRO_DARWIN" = "" ]; then
    link .config/Code/User/settings.json
    link .config/Code/User/keybindings.json
  else
    link .config/Code/User/settings.json "./Library/Application Support/Code/User/settings.json"
    link .config/Code/User/keybindings.json "./Library/Application Support/Code/User/keybindings.json"
  fi

  if (( !skip_packages )); then
    install_editor_extensions
  fi
}

function install_ssh_section() {
  configure_ssh || err "Failed to configure SSH."
}

function install_rex_section() {
  configure_rex || err "Failed to configure Rex."
  # The commands are part of the plugins, and agents need them right after an update.
  configure_mesh || err "Failed to set up mesh."
  configure_project || err "Failed to set up the project command."
  configure_fleet || err "Failed to set up the fleet command."
}

function configure_agent_instructions() {
  # Agents load the shared instructions through a SessionStart hook, so their own
  # instruction files (CLAUDE.md, AGENTS.md) stay local and untouched.
  link .agents/instructions .agents/instructions
  if [ -d "$HOME/.config/opencode" ]; then
    link .config/opencode/plugins/instructions.ts
  fi
}

function configure_notify() {
  # The server's address stays local: notify.server in config.yaml.
  if ! command -v python3 &>/dev/null; then
    warn "Skipping notify: python3 is missing."
    return 0
  fi
  link shell/notify.py .local/bin/notify
  link .agents/hooks/notify
  if [ -d "$HOME/.config/opencode" ]; then
    link .config/opencode/plugins/notify.ts
  fi
}

function configure_mesh() {
  # Peer names stay private. Joining an agent or a link from another computer starts the daemon.
  if ! command -v python3 &>/dev/null; then
    warn "Skipping mesh: python3 is missing."
    return 0
  fi
  link .config/rex/plugins/mesh/mesh .local/bin/mesh
  # A running daemon keeps its old code, which may not know what the new commands and hooks ask for.
  # Agents and their mail stay, and those that watch their mail wait for it.
  local mesh="$HOME/.local/bin/mesh"
  if "$mesh" status 2>/dev/null | grep -q '"warning"'; then
    roll "Restarting mesh with its new code..." "Restarting mesh"
    { run "$mesh" stop && run "$mesh" start; } || warn "Could not restart mesh. Run 'mesh stop' and 'mesh start'."
  fi
}

function configure_project() {
  # The task board for agents. It uses the Tasks plugin and the running mesh.
  if ! command -v python3 &>/dev/null; then
    warn "Skipping the project command: python3 is missing."
    return 0
  fi
  link .config/rex/plugins/tasks/project .local/bin/project
}

function configure_fleet() {
  # The state of this computer and every host in Rex. It needs nothing installed on the hosts.
  if ! command -v python3 &>/dev/null; then
    warn "Skipping the fleet command: python3 is missing."
    return 0
  fi
  link shell/fleet.py .local/bin/fleet
}

function configure_memory() {
  # On a new computer mem tells the first agent to ask for the address of the shared memory.
  if ! command -v python3 &>/dev/null; then
    warn "Skipping agent memory: python3 is missing."
    return 0
  fi
  link shell/mem.py .local/bin/mem
}

function update_agent_hooks() {
  local agent=$1 settings=$2 backup suffix=0 done
  backup="$BACKUP_DIR/${settings#"$HOME"/}"
  while [ -e "$backup" ]; do
    suffix=$((suffix + 1))
    backup="$BACKUP_DIR/${settings#"$HOME"/}.$suffix"
  done
  roll "Checking the hooks in '$settings'..." "Hooks of ${settings##*/}"
  if ! done=$(python3 "$DOTFILES_DIR/shell/agent-hooks.py" "$agent" "$settings" "$backup" 2>>"$LOG_FILE"); then
    warn "Could not update the hooks in '$settings'. See '$LOG_FILE'."
    return 0
  fi
  [ -n "$done" ] || return 0
  log "Hooks in '$settings': $done."
  ui_notice "$ui_blue" '›' "Hooks in ~${settings#"$HOME"}: $done."
  # Codex runs a new or changed hook only after the user has reviewed it.
  [ "$agent" != codex ] || warn "Codex asks you to review its hooks the next time it starts. Accept them there."
}

function configure_agent_hooks() {
  # What sessions run: the shared instructions, notify and mesh. shell/agent-hooks.py lists the hooks and brings
  # older ones up to date, so a change there reaches every computer with the next run.
  if ! command -v python3 &>/dev/null; then
    warn "Skipping the agent hooks: python3 is missing."
    return 0
  fi
  update_agent_hooks claude "$HOME/.claude/settings.json"
  [ ! -d "$HOME/.codex" ] || update_agent_hooks codex "$HOME/.codex/hooks.json"
  [ ! -d "$HOME/.cursor" ] || update_agent_hooks cursor "$HOME/.cursor/hooks.json"
}

function install_skills_section() {
  configure_agent_skills || err "Failed to link agent skills."
  configure_agent_instructions || err "Failed to set up shared agent instructions."
  configure_notify || err "Failed to set up notify."
  configure_mesh || err "Failed to set up mesh."
  configure_project || err "Failed to set up the project command."
  configure_memory || err "Failed to set up agent memory."
  configure_fleet || err "Failed to set up the fleet command."
  # Last, because the hooks run what the steps above link.
  configure_agent_hooks || err "Failed to set up the agent hooks."
}

function update_checkout() {
  local branch current_revision
  roll "Checking for the latest version of these .dotfiles..."
  if [[ $update_mode == auto ]]; then
    branch=$(git -C "$DOTFILES_DIR" branch --show-current)
    if [[ $branch != main ]]; then
      warn "Skipping the update of dotfiles. The current branch is not 'main'."
      return 0
    fi
    if ! git -C "$DOTFILES_DIR" rev-parse --verify '@{upstream}' >/dev/null 2>&1; then
      warn "Skipping the update of this checkout. The main branch has no upstream."
      return 0
    fi
  fi

  current_revision=$(git -C "$DOTFILES_DIR" rev-parse HEAD) || err "Could not read the dotfiles revision."
  run pull_checkout || err "Could not fast-forward the dotfiles checkout. Resolve it in $DOTFILES_DIR and retry."
  if [[ $(git -C "$DOTFILES_DIR" rev-parse HEAD) != "$current_revision" ]]; then
    warn "A new version of the dotfiles has been pulled. Re-running the installer..."
    DOTFILES_INSTALL_UPDATED=1 exec "$BASH" "$DOTFILES_SCRIPT_PATH" "${install_args[@]}"
  fi
}

# Build the progress display from the same groups used to dispatch each section.
all_stage_names=("${ui_stages[@]}")
ui_stages=()
active_groups=()
preflight=0
if (( full_install )) || [[ $update_mode == --update && ${DOTFILES_INSTALL_UPDATED:-0} != 1 ]]; then
  preflight=1
  ui_stages+=("${all_stage_names[0]}")
fi
for group_index in "${!section_groups[@]}"; do
  active_group=()
  read -r -a group_members <<<"${section_groups[group_index]}"
  for section in "${group_members[@]}"; do
    if section_enabled "$section"; then
      active_group+=("$section")
    fi
  done
  if (( ${#active_group[@]} )); then
    active_groups+=("${active_group[*]}")
    ui_stages+=("${all_stage_names[group_index+1]}")
  fi
done

result='Sections applied'
case "$legacy_section" in
  rex)
    ui_stages=("Rex configuration")
    ui_start repair 'Repairing Rex links'
    result='Rex ready'
    ;;
  ssh)
    ui_stages=("SSH defaults")
    ui_start repair 'Repairing SSH defaults'
    result='SSH ready'
    ;;
  skills)
    ui_stages=("Agent skills")
    ui_start repair 'Refreshing agent skills'
    result='Agent skills ready'
    ;;
  *)
    if (( full_install )); then
      ui_start install 'Setting up your terminal'
      result='Setup complete'
    else
      ui_start install 'Applying selected sections'
    fi
    ;;
esac

sudo_up_front

if (( preflight )); then
  stage
  roll "Checking for basic dependencies..."
  if (( full_install )); then
    for utility in sudo git; do
      command -v "$utility" >/dev/null || err "The core utility '$utility' is not installed."
    done
  fi
  if [[ ${DOTFILES_INSTALL_UPDATED:-0} != 1 && ( $update_mode == --update || ( $update_mode == auto && $full_install == 1 ) ) ]]; then
    update_checkout
  fi

  if (( full_install )); then
    roll "Ensuring backup directory '$BACKUP_DIR' exists..."
    run mkdir -p "$BACKUP_DIR" || err "Failed to create the backup directory '$BACKUP_DIR'."
  fi
fi

if section_enabled packages || section_enabled tools || section_enabled npm ||
   section_enabled config || section_enabled editors || section_enabled go; then
  detect_platform
fi

for group in "${active_groups[@]}"; do
  stage
  read -r -a group_members <<<"$group"
  for section in "${group_members[@]}"; do
    "install_${section}_section" || err "Failed to apply section '$section'."
  done
  if (( full_install )) && [[ $group == 'tools npm' ]]; then
    check_dependencies
  fi
done

if [[ $legacy_section == skills ]]; then
  log "$result"
  ui_finish "$result" 0
else
  finish "$result"
fi
