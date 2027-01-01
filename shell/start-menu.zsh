# Start menu: a launcher for recent git repositories, agent sessions and your own entries.
# Opens in new interactive shells when config.yaml has a menu section (in Rex: new tabs
# and sessions only, not splits), before the first prompt is drawn. Run `start-menu`
# to open it by hand. Source this early in .zshrc: `_start_menu_soon` tells the
# instant prompt to stay away, and the Rex check runs while the rest starts up.
# Config: the menu section of ~/.dotfiles/config.yaml, see config.example.yaml.
# Set START_MENU_DONE=1 to skip the auto-open.

typeset -g _start_menu_py="${${(%):-%x}:A:h}/start-menu.py"
typeset -g _start_menu_rex="${${(%):-%x}:A:h:h}/.config/rex"
typeset -g _start_menu_config="${DOTFILES_CONFIG:-${${(%):-%x}:A:h:h}/config.yaml}"

# Run the Rex viewer in this pane and leave the choice in $out. Fails when it couldn't run.
_start_menu_in_rex() {
  local state="${XDG_STATE_HOME:-$HOME/.local/state}/start-menu" rc
  local result="$state/choice-$$" log="$state/rex.log"
  command mkdir -p "$state" && command rm -f "$result" || return 1
  rex do -b "$REX_BLOCK" "$_start_menu_rex/plugins/start_menu/viewer.lua" \
    ui_path="$_start_menu_rex/lib/ui.lua" plugin_dir="$_start_menu_rex/plugins/start_menu/" \
    result="$result" ${1:+auto=true} 2>|"$log"
  rc=$?
  # Only a choice writes the file, so closing the pane leaves nothing behind.
  [[ -f $result ]] && { out="$(<"$result")"; command rm -f "$result"; }
  return rc
}

start-menu() {
  (( $+commands[python3] )) || { print -u2 "start-menu: python3 not found"; return 1; }
  local out
  # In a Rex pane the menu is a Rex viewer. Elsewhere, and if that fails, it draws in the terminal.
  if [[ -n $REX_BLOCK && -z $TMUX ]] && (( $+commands[rex] )) && _start_menu_in_rex "$@"; then
    [[ -n $out ]] || return 0
  else
    out="$(python3 "$_start_menu_py" "$@")" || return 0
  fi
  local -a lines=("${(@f)out}")
  local dir=$lines[1] cmd=$lines[2] close=$lines[3]
  [[ -n $dir ]] && { cd -- "$dir" || return; }
  [[ -n $cmd ]] || return 0
  print -rs -- "$cmd"
  eval "$cmd"
  local rc=$?
  # Close the tab when the agent exits, unless it never ran (126/127), so the error stays visible.
  [[ $close == close ]] && (( rc != 126 && rc != 127 )) && exit $rc
  return $rc
}

typeset -gi _start_menu_soon=0
if [[ -o interactive && -z $START_MENU_DONE ]] &&
   [[ -f $_start_menu_config ]] && (( ${#${(M)${(f)"$(<$_start_menu_config)"}:#menu:*}} )) &&
   (( $+commands[python3] )); then
  export START_MENU_DONE=1   # nested shells skip it
  _start_menu_soon=1
  # Ask now whether to open (in Rex: is this a tab's first pane?); the answer is ready by the first prompt.
  exec {_start_menu_fd}< <(python3 "$_start_menu_py" --should-open </dev/null 2>/dev/null && print yes)

  _start_menu_wanted() {
    local answer
    read -t 3 -u $_start_menu_fd answer
    exec {_start_menu_fd}<&-
    [[ $answer == yes ]]
  }

  # Open before the first prompt is drawn. A pending dotfiles update offer goes first;
  # then the menu opens at the prompt after it.
  _start_menu_precmd() {
    add-zsh-hook -d precmd _start_menu_precmd
    if (( ${+_dotfiles_update_pending} )); then
      zle -N _start_menu_init
      add-zle-hook-widget line-init _start_menu_init
      return
    fi
    _start_menu_wanted && start-menu --auto
  }
  _start_menu_init() {
    (( ${+_dotfiles_update_pending} )) && return 0
    add-zle-hook-widget -d line-init _start_menu_init
    _start_menu_wanted || return 0
    BUFFER=" start-menu --auto"
    zle accept-line
  }
  autoload -Uz add-zsh-hook add-zle-hook-widget
  # Sourced before the prompt theme, so this runs ahead of its hooks and the first
  # prompt reflects a folder picked in the menu.
  add-zsh-hook precmd _start_menu_precmd
fi
