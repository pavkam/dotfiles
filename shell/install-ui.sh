#!/bin/bash
# Inline output only. Leave stdin, the cursor and the scrollback to the installer.
# This also has to work before Python is installed, including on macOS Bash 3.2.

# shell.cat in config.yaml hides the cat unless DOTFILES_CAT says otherwise. Only ask Python when the
# file exists, since a Mac without developer tools answers python3 with an install dialog.
if [[ -z ${DOTFILES_CAT+x} ]]; then
  ui_repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." 2>/dev/null && pwd)
  if [[ -f ${DOTFILES_CONFIG:-$ui_repo/config.yaml} ]] && command -v python3 >/dev/null 2>&1; then
    [[ $(python3 "$ui_repo/.config/rex/backend" settings get shell.cat 2>/dev/null) == false ]] && DOTFILES_CAT=0
  fi
  unset ui_repo
fi

ui_stages=("Preflight & backups" "System packages" "Developer tools" "Zsh & plugins"
           "Dotfiles & settings" "Editors" "Go tools")
ui_step=0
ui_tick=0
ui_rich=0
ui_pad=
ui_reset='' ui_accent='' ui_blue='' ui_green='' ui_gold='' ui_red='' ui_grey='' ui_title='' ui_clear=''
if [[ -t 1 && -n $TERM && $TERM != dumb && $TERM != linux && -z $NO_COLOR ]]; then
  ui_rich=1
  # Non-interactive Bash 3.2 doesn't populate COLUMNS, even in a terminal.
  ui_cols=
  trap 'ui_cols=' WINCH
  ui_reset=$'\033[0m'
  ui_accent=$'\033[38;5;141m'
  ui_blue=$'\033[38;5;110m'
  ui_green=$'\033[38;5;108m'
  ui_gold=$'\033[38;5;179m'
  ui_red=$'\033[38;5;203m'
  ui_grey=$'\033[38;5;244m'
  ui_title=$'\033[1;38;5;252m'
  ui_clear=$'\r\033[K'
fi

ui_layout() {
  if (( ui_rich )) && [[ -z $ui_cols ]]; then
    local size
    size=$(stty size 2>/dev/null </dev/tty) || size=${COLUMNS:-80}
    ui_cols=${size##* }
  fi
  ui_width=$(( ${ui_cols:-80} - 4 ))
  ui_pad=' '
  if (( ui_width > 78 )); then
    printf -v ui_pad '%*s' "$(( (ui_width - 78) / 2 + 1 ))" ''
    ui_width=78
  fi
  # Keep the column the header was drawn in: printed rows can't move, so a resize after
  # the start must not shift later rows. Move left only when the old margin no longer fits.
  if [[ -z ${ui_pad_start+x} ]]; then
    ui_pad_start=$ui_pad
  elif (( ${#ui_pad_start} + ui_width + 3 <= ${ui_cols:-80} )); then
    ui_pad=$ui_pad_start
  fi
}

ui_row() {
  local art=${3:-}
  [[ ${DOTFILES_CAT:-1} == 0 ]] && art=
  printf '%s%s│%s   %s%-*s%s%s   %s│%s\n' "$ui_pad" "$ui_grey" "$ui_reset" \
    "$1" "$((ui_width - 6 - ${#art}))" "$2" "$ui_reset$ui_accent" "$art" "$ui_grey" "$ui_reset"
}

ui_start() {
  local mode=$1 heading=$2 platform=$OSTYPE rule
  case $OSTYPE in
    darwin*) platform=macOS ;;
    linux*) platform=Linux ;;
  esac
  ui_total=${#ui_stages[@]}
  ui_start_time=$SECONDS
  ui_layout
  if (( !ui_rich || ui_width < 52 )); then
    printf 'Dotfiles %s  /  %s\n%s\n' "$mode" "$platform" "$heading"
    if [[ $mode == install ]]; then
      printf 'Back up your home first. Replaced files go to ~/.dotfiles.backup.\n'
    fi
    return
  fi

  local top
  printf -v top '%*s' "$((ui_width - 14 - ${#mode}))" ''
  printf -v rule '%*s' "$ui_width" ''
  printf '\n%s%s╭─%s dotfiles · %s %s%s╮%s\n' "$ui_pad" "$ui_grey" "$ui_accent" "$mode" \
    "$ui_grey" "${top// /─}" "$ui_reset"
  ui_row '' '' '  /\_/\    ,'
  ui_row "$ui_title" "$heading" ' ( o.o )  / '
  local summary="$platform  /  $ui_total stages"
  if (( ui_total == 1 )); then summary="$platform  /  ${ui_stages[0]% configuration}"; fi
  ui_row "$ui_blue" "$summary" '  (")(")_/  '
  if [[ $mode != repair ]]; then
    ui_row '' ''
    ui_row "$ui_gold" 'Back up your home before installing.'
    ui_row "$ui_grey" 'Replaced files go to ~/.dotfiles.backup.'
  fi
  printf '%s%s╰%s╯%s\n\n' "$ui_pad" "$ui_grey" "${rule// /─}" "$ui_reset"
}

ui_meter() {
  local filled=$1 bars track
  local n=$((14 * filled / ui_total))
  printf -v bars '%*s' "$n" ''
  printf -v track '%*s' "$((14 - n))" ''
  printf '%s%s%s%s%s' "$ui_accent" "${bars// /━}" "$ui_grey" "${track// /─}" "$ui_reset"
}

# Render only on activity. No background writer can paint over sudo or chsh.
ui_activity() {
  (( ui_rich && ui_step )) || return 0
  ui_layout
  local face='' name=${ui_stages[ui_step-1]} detail=$1 room
  local eyes=('o.o' 'o.o' '-.-' '^.^' '^.^' 'o.o' 'o.o' 'o.-')
  if [[ ${DOTFILES_CAT:-1} != 0 ]] && (( ui_width >= 60 )); then
    face="(=${eyes[ui_tick % 8]}=)  "
    ui_tick=$((ui_tick + 1))
  fi
  printf '%s%s  %s%02d%s  ' "$ui_clear" "$ui_pad" "$ui_blue" "$ui_step" "$ui_reset"
  if (( ui_width >= 52 )); then
    ui_meter "$((ui_step - 1))"
    printf '  %s%s%s' "$ui_accent" "$face" "$ui_reset"
    room=$((ui_width - 24 - ${#face}))
  else
    room=$((ui_width - 8))
  fi
  (( room > 0 )) || return 0
  if (( ${#name} + 10 < room )) && [[ -n $detail ]]; then
    printf '%s%s%s  ' "$ui_title" "$name" "$ui_reset$ui_blue"
    room=$((room - ${#name} - 2))
  else
    detail=$name
  fi
  if (( ${#detail} > room )); then detail="${detail:0:room-1}…"; fi
  printf '%s%s' "$detail" "$ui_reset"
}

ui_completed() {
  (( ui_step && ui_rich )) || return 0
  local elapsed=$((SECONDS - ui_step_time)) name=${ui_stages[ui_step-1]}
  ui_layout
  if (( elapsed < 1 )); then elapsed='<1'; fi
  printf '%s%s  %s✓%s  %-*s%s%3ss%s\n' "$ui_clear" "$ui_pad" "$ui_green" "$ui_reset" \
    "$((ui_width - 11))" "$name" "$ui_grey" "$elapsed" "$ui_reset"
}

ui_next() {
  ui_completed
  ui_step=$((ui_step + 1))
  ui_step_time=$SECONDS
  if (( ui_rich )); then
    ui_activity ''
  else
    printf '[%d/%d] %s\n' "$ui_step" "$ui_total" "${ui_stages[ui_step-1]}"
  fi
}

ui_notice() {
  printf '%s%s  %s%s%s  %s\n' "$ui_clear" "$ui_pad" "$1" "$2" "$ui_reset" "$3"
}

ui_finish() {
  local result=$1 warnings=$2
  ui_completed
  printf '\n%s  ' "$ui_pad"
  if (( ui_rich && ui_width >= 52 )); then
    ui_meter "$ui_total"
    printf '  '
  fi
  printf '%s%s%s  %s%ds%s' "$ui_title" "$result" "$ui_reset" "$ui_blue" "$((SECONDS - ui_start_time))" "$ui_reset"
  if (( ui_rich && ui_width >= 52 )) && [[ ${DOTFILES_CAT:-1} != 0 ]]; then
    printf '  %s(=-.-=) zZ%s' "$ui_accent" "$ui_reset"
  fi
  printf '\n'
  if (( warnings )); then
    local plural=s
    if (( warnings == 1 )); then plural=; fi
    ui_notice "$ui_gold" '!' "$warnings warning$plural in ~/.dotfiles.log"
  elif [[ $result != 'Preview complete' ]]; then
    ui_notice "$ui_grey" '↳' 'Log at ~/.dotfiles.log'
  fi
}

ui_preview() {
  local sample
  ui_start preview 'No changes will be made'
  for sample in 'Checking Git' 'Checking packages' 'Selecting Node.js' 'Updating plugins' \
                'Building the bat cache' 'Linking Neovim settings' 'Checking Go tools'; do
    ui_next
    ui_activity "$sample"
    if (( ui_rich )); then sleep 0.55; fi
  done
  ui_finish 'Preview complete' 0
}
