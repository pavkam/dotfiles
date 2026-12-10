# Dotfiles update check. New interactive shells look for new commits upstream in
# the background, at most once per DOTFILES_UPDATE_INTERVAL seconds (a day by
# default), without delaying startup. When the check finds some, the next shell
# offers to pull and rerun the installer at its first prompt. Answering "n"
# snoozes the offer for DOTFILES_UPDATE_SNOOZE seconds (two days by default); no
# answer within 10 seconds skips it for this shell only.
# Set DOTFILES_UPDATE_CHECK=0 to turn it off. Run dotfiles-update to update now.
# State lives in ${XDG_STATE_HOME:-~/.local/state}/dotfiles.

zmodload zsh/datetime

typeset -g _dotfiles_update_repo=${DOTFILES_UPDATE_REPO:-${${(%):-%x}:A:h:h}}
typeset -g _dotfiles_update_state=${DOTFILES_UPDATE_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/dotfiles}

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

# dotfiles-update: pull the dotfiles and rerun the installer.
# dotfiles-update --offer: ask first (used at the first prompt when an update is waiting).
dotfiles-update() {
  emulate -L zsh
  local repo=$_dotfiles_update_repo state=$_dotfiles_update_state offer=0 claimed reply count
  [[ $1 == --offer ]] && offer=1
  unset _dotfiles_update_pending   # lets the start menu open at the next prompt

  if (( offer )); then
    # Claim the note so other shells opening now don't ask too.
    claimed=$state/available.offer.$$
    command mv $state/available $claimed 2>/dev/null || return 0
    # Pulled by hand since the check: nothing to offer.
    if git -C $repo merge-base --is-ancestor "$(<$claimed)" HEAD 2>/dev/null; then
      command rm -f $claimed
      return 0
    fi
    count=$(git -C $repo rev-list --count 'HEAD..@{upstream}' 2>/dev/null)
    print -P "%F{blue}%B⬆ Dotfiles update available%b%f (${count:-new} new commit(s)):"
    git -C $repo --no-pager log --oneline --no-decorate -n 5 'HEAD..@{upstream}' 2>/dev/null | sed 's/^/  /'
    print -n "Pull and run the installer now? [y/N] (10s) "
    if ! read -s -t 10 -k 1 reply; then
      print "\nNo answer. You'll be asked again in the next shell."
      command mv $claimed $state/available 2>/dev/null
      return 0
    fi
    [[ $reply == $'\n' ]] && print || print -r -- $reply
    if [[ $reply != [yY] ]]; then
      command rm -f $claimed
      _dotfiles_update_snooze
      print "Skipped. You won't be asked again for $(( ${DOTFILES_UPDATE_SNOOZE:-172800} / 3600 )) hours. Run dotfiles-update to update sooner."
      return 0
    fi
    command rm -f $claimed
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
    bash $repo/install.sh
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
      BUFFER=" dotfiles-update --offer"
      zle accept-line
    }
    autoload -Uz add-zle-hook-widget
    zle -N _dotfiles_update_init
    add-zle-hook-widget line-init _dotfiles_update_init
  }
fi
