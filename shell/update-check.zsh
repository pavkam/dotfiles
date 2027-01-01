# Dotfiles update check. New interactive shells look for new commits upstream in
# the background, at most once per DOTFILES_UPDATE_INTERVAL seconds (a day by
# default), without delaying startup. When the check finds some, the next shell
# offers to pull and rerun the installer at its first prompt. Answering "n"
# snoozes the offer for DOTFILES_UPDATE_SNOOZE seconds (two days by default); no
# answer within 10 seconds skips it for this shell only.
# Set shell.update_check: false in ~/.dotfiles/config.yaml to turn it off (shell.update_interval and
# shell.update_snooze set the timings). config.zsh exports them as the DOTFILES_UPDATE_* variables.
# Run dot help for manual updates.
# State lives in ${XDG_STATE_HOME:-~/.local/state}/dotfiles.

zmodload zsh/datetime

typeset -g _dotfiles_update_repo=${DOTFILES_UPDATE_REPO:-${${(%):-%x}:A:h:h}}
typeset -g _dotfiles_update_state=${DOTFILES_UPDATE_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles}

dot() {
  emulate -L zsh
  local installer="$_dotfiles_update_repo/install.sh" mode
  case ${1:-help} in
    help|-h|--help)
      print -r -- 'dot update                   Fast-forward the dotfiles checkout
dot install [SECTION ...]    Apply the local checkout
dot upgrade [SECTION ...]    Fast-forward, then apply the selected sections
dot sections                 List installer sections
dot config [show|check|edit|get KEY|path]
                             Settings of this computer (config.yaml)

Install and upgrade apply all sections by default. Add --skip-packages
to apply configuration without installing packages, Zsh plugins, or editor extensions.'
      ;;
    sections) shift; bash "$installer" --list-sections "$@" ;;
    config)
      shift
      case ${1:-show} in
        edit) ${EDITOR:-vi} "${DOTFILES_CONFIG:-$HOME/.dotfiles/config.yaml}" ;;
        *) python3 "$_dotfiles_update_repo/.config/rex/backend" settings "${@:-show}" ;;
      esac
      ;;
    update) shift; bash "$installer" --update-only "$@" ;;
    install|upgrade)
      mode=--no-update
      [[ $1 == upgrade ]] && mode=--update
      shift
      case $1 in
        -h|--help) dot help ;;
        ''|-*) bash "$installer" "$mode" "$@" ;;
        *) bash "$installer" "$mode" --sections "$@" ;;
      esac
      ;;
    *)
      print -ru2 -- "Unknown dot command '$1'. Run 'dot help'."
      return 2
      ;;
  esac
}

# Runs in the background: records the upstream commit when it is ahead of HEAD.
_dotfiles_update_check() {
  emulate -L zsh
  local repo=$_dotfiles_update_repo state=$_dotfiles_update_state upstream behind
  # Same rules as the installer's self-update: only main, only with an upstream.
  [[ $(git -C $repo branch --show-current) == main ]] || return 0
  git -C $repo rev-parse --verify -q '@{upstream}' >/dev/null || return 0
  # Never wait on a password, passphrase or host key prompt nobody can see.
  GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND=${GIT_SSH_COMMAND:-ssh}' -o BatchMode=yes -o ConnectTimeout=10' \
    git -C $repo fetch --quiet --no-tags || return 0
  upstream=$(git -C $repo rev-parse '@{upstream}') || return 0
  behind=$(git -C $repo rev-list --count HEAD..$upstream) || return 0
  if (( behind > 0 )); then
    print -r -- $upstream >| $state/available.$$ && command mv -f $state/available.$$ $state/available
  else
    command rm -f $state/available
  fi
}

_dotfiles_update_snooze() {
  print -r -- $(( EPOCHSECONDS + ${DOTFILES_UPDATE_SNOOZE:-172800} )) >| $_dotfiles_update_state/snooze-until
}

# The UI uses /dev/tty so the log and the answer stay separate from screen output.
typeset -g _dotfiles_update_ui=${${(%):-%x}:A:h}/start-menu.py

_dotfiles_update_prompt() {
  emulate -L zsh
  local count=$1 log=$2 snooze=${DOTFILES_UPDATE_SNOOZE:-172800}
  if (( $+commands[python3] )) && [[ $TERM != (dumb|linux) && -t 1 ]] &&
     reply=$(python3 "$_dotfiles_update_ui" --update-offer "$count" "$snooze" "$3" <<< "$log"); then
    return 0
  fi

  # Plain fallback for small panes and machines without Python.
  [[ -n $WIDGET ]] && zle -I
  [[ $3 == --preview ]] && print -r -- "Preview only"
  print -P "%B%F{cyan}Dotfiles update%f%b"
  print -r -- "$log"
  print -n "Pull and install? [y/N]  10s "
  # Read in a subshell so the active line editor doesn't retain the keystroke.
  reply=$(read -s -t 10 -k 1 key && print -rn -- "$key") || reply=later
  print
  [[ $reply == $'\e' ]] && reply=later
  return 0
}

dotfiles-update-preview() {
  emulate -L zsh
  local reply log
  log=$(git -C "$_dotfiles_update_repo" --no-pager log -1 --format='%h %s') || return 1
  _dotfiles_update_prompt 1 "$log" --preview
}

# Only an explicit yes authorizes the pull. Leave the note for the next shell on timeout or Esc.
_dotfiles_update_offer() {
  emulate -L zsh
  local repo=$_dotfiles_update_repo state=$_dotfiles_update_state reply count log
  local claimed=$state/available.offer.$$
  command mv $state/available $claimed 2>/dev/null || return 1
  if git -C $repo merge-base --is-ancestor "$(<$claimed)" HEAD 2>/dev/null; then
    command rm -f $claimed
    return 1
  fi
  count=$(git -C $repo rev-list --count 'HEAD..@{upstream}' 2>/dev/null)
  log=$(git -C $repo --no-pager log --format='%h %s' -n 5 'HEAD..@{upstream}' 2>/dev/null)
  if [[ -z $log || -z $count ]]; then
    command mv $claimed $state/available 2>/dev/null
    return 1
  fi
  _dotfiles_update_prompt "$count" "$log"
  if [[ $reply == later ]]; then
    command mv $claimed $state/available 2>/dev/null
    return 1
  fi
  command rm -f $claimed
  [[ $reply == [yY] ]] && return 0
  _dotfiles_update_snooze
  return 1
}

# dotfiles-update: pull the dotfiles and rerun the installer.
dotfiles-update() {
  emulate -L zsh
  local repo=$_dotfiles_update_repo state=$_dotfiles_update_state offer=${_dotfiles_update_pending:-0}
  unset _dotfiles_update_pending   # lets the start menu open at the next prompt
  if [[ $1 == --offer ]]; then
    _dotfiles_update_offer || return 0
    offer=1
  fi

  print -P "%F{cyan}→%f Pulling $repo ..."
  if ! git -C $repo pull --ff-only; then
    (( offer )) && _dotfiles_update_snooze
    print -P "%F{red}✗%f Could not pull the dotfiles. Resolve it in $repo, then run dotfiles-update."
    return 1
  fi
  command rm -f $state/available
  print -P "%F{cyan}→%f Running the installer ..."
  if [[ -n $DOTFILES_UPDATE_INSTALLER ]]; then
    eval "$DOTFILES_UPDATE_INSTALLER"
  else
    bash "$repo/install.sh" --no-update
  fi
  if (( $? )); then
    print -P "%F{red}✗%f The installer failed. See ~/.dotfiles.log."
    return 1
  fi
  print -P "%F{green}✓%f Dotfiles updated. Starting a fresh shell ..."
  # At the first prompt the start menu has not opened yet, so let the new shell open it.
  (( offer )) && unset START_MENU_DONE
  if [[ -o login ]]; then exec zsh -l; else exec zsh; fi
}

if [[ -o interactive && ${DOTFILES_UPDATE_CHECK:-1} != 0 && -e $_dotfiles_update_repo/.git ]] &&
   (( $+commands[git] )); then
  () {
    local state=$_dotfiles_update_state value
    [[ -d $state ]] || command mkdir -p $state 2>/dev/null || return 0

    # Snoozed: neither check nor ask.
    [[ -r $state/snooze-until ]] && value=$(<$state/snooze-until)
    (( EPOCHSECONDS < ${value:-0} )) && return 0

    value=
    [[ -r $state/last-check ]] && value=$(<$state/last-check)
    if (( EPOCHSECONDS - ${value:-0} >= ${DOTFILES_UPDATE_INTERVAL:-86400} )); then
      # Stamp first, so shells opening together run one check.
      print -r -- $EPOCHSECONDS >| $state/last-check
      _dotfiles_update_check </dev/null &>/dev/null &!
    fi

    [[ -r $state/available ]] || return 0

    # Ask at the first prompt, once the instant prompt has handed back the console.
    typeset -g _dotfiles_update_pending=1
    _dotfiles_update_init() {
      add-zle-hook-widget -d line-init _dotfiles_update_init
      # Dismiss straight into the launcher without echoing a synthetic command.
      if ! _dotfiles_update_offer; then
        unset _dotfiles_update_pending
        return 0
      fi
      BUFFER=" dotfiles-update"
      zle accept-line
    }
    autoload -Uz add-zle-hook-widget
    zle -N _dotfiles_update_init
    add-zle-hook-widget line-init _dotfiles_update_init
  }
fi
