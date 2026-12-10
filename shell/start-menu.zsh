# Start menu: a launcher for recent git repositories and custom commands.
# Opens in new interactive shells when its config file exists (in Rex: new tabs
# and sessions only, not splits). Run `start-menu` to open it by hand.
# Config: ${START_MENU_CONFIG:-${XDG_CONFIG_HOME:-~/.config}/start-menu/menu.yaml}
# See shell/start-menu.example.yaml. Set START_MENU_DONE=1 to skip the auto-open.

typeset -g _start_menu_py="${${(%):-%x}:A:h}/start-menu.py"

start-menu() {
  (( $+commands[python3] )) || { print -u2 "start-menu: python3 not found"; return 1; }
  local out
  out="$(python3 "$_start_menu_py" "$@")" || return 0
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

# No tty test here: the terminal may still be attaching while startup files run.
# The zle hook below only fires at a real prompt, so a terminal is there by then.
if [[ -o interactive && -z $START_MENU_DONE ]] &&
   [[ -f ${START_MENU_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/start-menu/menu.yaml} ]] &&
   (( $+commands[python3] )); then
  export START_MENU_DONE=1   # nested shells skip it
  # Start from the first prompt, after the p10k instant prompt has handed back the console.
  _start_menu_init() {
    # A pending dotfiles update offer goes first; open at the prompt after it.
    (( ${+_dotfiles_update_pending} )) && return 0
    add-zle-hook-widget -d line-init _start_menu_init
    python3 "$_start_menu_py" --should-open </dev/null || return 0
    BUFFER=" start-menu --auto"
    zle accept-line
  }
  autoload -Uz add-zle-hook-widget
  zle -N _start_menu_init
  add-zle-hook-widget line-init _start_menu_init
fi
