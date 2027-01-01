# ---------------------------------------------------------------------------
# | pavkam's zsh setup. Nothing interesting to see here, please move along! |
# | Parts of this file are based on "Manjaro-zsh-config" and others parts,  |
# | are based on many samples found all over the Internet!                  |
# |                                                                         |
# | I apologize in advance if I did not mention the sources explicitly      |
# ---------------------------------------------------------------------------

# Decide on terminal features before the instant prompt starts: it redirects
# stdout until the prompt is ready, so later `-t 1` checks would fail.
_dotfiles_rich_tty=0
if [[ -t 0 && -t 1 && "$TERM" != (dumb|linux) && -z "$MC_SID" ]]; then
  _dotfiles_rich_tty=1
fi

# Settings from config.yaml that the shell scripts read as variables.
source "${${(%):-%x}:A:h}/shell/config.zsh"

# Start menu for new shells (only when config.yaml has a menu section). Loaded
# first: it opens before the first prompt, so the instant prompt is skipped when it will.
source "${${(%):-%x}:A:h}/shell/start-menu.zsh"

# Powerlevel10k shows the prompt while the interactive setup finishes.
if (( _dotfiles_rich_tty && ! _start_menu_soon )) &&
      [[ -r "${XDG_CACHE_HOME:-$HOME/.cache}/p10k-instant-prompt-${(%):-%n}.zsh" ]]; then
    source "${XDG_CACHE_HOME:-$HOME/.cache}/p10k-instant-prompt-${(%):-%n}.zsh"
fi

# Oh My Zsh initializes completion and fzf once.
export ZSH="${ZSH:-$HOME/.oh-my-zsh}"
zstyle ':omz:update' mode disabled
plugins=(git z docker zsh-autosuggestions zsh-history-substring-search sdk vscode)
(( _dotfiles_rich_tty )) && plugins+=(fzf)
plugins+=(zsh-syntax-highlighting)

if (( _dotfiles_rich_tty )); then
  export ZSH_THEME="powerlevel10k/powerlevel10k"
else
  export ZSH_THEME="clean"
fi

source "$ZSH/oh-my-zsh.sh"

if [[ "$ZSH_THEME" == powerlevel10k/* && -r "$HOME/.zshrc.p10k" ]]; then
  source "$HOME/.zshrc.p10k"
fi

if (( $+commands[pyenv] )); then
    eval "$(pyenv init - --no-rehash --no-push-path zsh)"
    if (( $+commands[pyenv-virtualenv-init] )) ||
        [[ -x "$PYENV_ROOT/plugins/pyenv-virtualenv/bin/pyenv-virtualenv-init" ]]; then
        eval "$(pyenv virtualenv-init -)"
    fi
fi

[[ -r "$SDKMAN_DIR/bin/sdkman-init.sh" ]] && source "$SDKMAN_DIR/bin/sdkman-init.sh"

# Helper function to check if a command exists
has_cmd() { command -v "$1" &>/dev/null; }

# Other settings and general options
export EDITOR='vim'
export MANPAGER='less -X'
# Note: LESS_TERMCAP_md is set below in the "Color man pages" section
export ZSH_AUTOSUGGEST_BUFFER_MAX_SIZE=20
export ZSH_AUTOSUGGEST_HIGHLIGHT_STYLE='fg=8'

setopt correct
setopt extendedglob
setopt nocaseglob
setopt rcexpandparam
setopt nocheckjobs
setopt numericglobsort
setopt nobeep
setopt appendhistory
setopt histignorealldups
setopt autocd
setopt inc_append_history

zstyle ':completion:*' matcher-list 'm:{a-zA-Z}={A-Za-z}'
zstyle ':completion:*' list-colors "${(s.:.)LS_COLORS}"
zstyle ':completion:*' rehash true
zstyle ':completion:*' accept-exact '*(N)'
zstyle ':completion:*' use-cache on
zstyle ':completion:*' cache-path ~/.zsh/cache

HISTFILE=~/.zhistory
HISTSIZE=10000
SAVEHIST=10000
WORDCHARS=${WORDCHARS//\/[&.;]}

# Keys
bindkey -e
bindkey '^[[7~' beginning-of-line
bindkey '^[[H' beginning-of-line

if [[ "${terminfo[khome]}" != "" ]]; then
  bindkey "${terminfo[khome]}" beginning-of-line
fi

bindkey '^[[8~' end-of-line
bindkey '^[[F' end-of-line

if [[ "${terminfo[kend]}" != "" ]]; then
  bindkey "${terminfo[kend]}" end-of-line
fi

bindkey '^[[2~' overwrite-mode
bindkey '^[[3~' delete-char
bindkey '^[[C'  forward-char
bindkey '^[[D'  backward-char
bindkey '^[Oc' forward-word
bindkey '^[Od' backward-word
bindkey '^[[1;5D' backward-word
bindkey '^[[1;5C' forward-word
bindkey '^H' backward-kill-word

# Color man pages
local _reset=$'\E[0m'
export LESS_TERMCAP_mb=$'\E[01;32m'
export LESS_TERMCAP_md=$'\E[01;32m'
export LESS_TERMCAP_me=$_reset
export LESS_TERMCAP_se=$_reset
export LESS_TERMCAP_so=$'\E[01;47;34m'
export LESS_TERMCAP_ue=$_reset
export LESS_TERMCAP_us=$'\E[01;36m'
export LESS=-R

# bind UP and DOWN arrow keys to history substring search
zmodload zsh/terminfo

[[ -n "$terminfo[kcuu1]" ]] && bindkey "$terminfo[kcuu1]" history-substring-search-up
[[ -n "$terminfo[kcud1]" ]] && bindkey "$terminfo[kcud1]" history-substring-search-down
bindkey '^[[A' history-substring-search-up
bindkey '^[[B' history-substring-search-down

# Arch/Manjaro-specific feature. Offer to install missing package if command is not found.
if [[ -r /usr/share/zsh/functions/command-not-found.zsh ]]; then
    source /usr/share/zsh/functions/command-not-found.zsh
    export PKGFILE_PROMPT_INSTALL_MISSING=1
fi

function title {
  emulate -L zsh
  setopt prompt_subst

  [[ "$EMACS" == *term* ]] && return

  : ${2=$1}

  case "$TERM" in
    xterm*|putty*|rxvt*|konsole*|ansi|mlterm*|alacritty|st)
      print -Pn "\e]2;${2:q}\a"
      print -Pn "\e]1;${1:q}\a"
      ;;
    screen*)
      print -Pn "\ek${1:q}\e\\"
      ;;
    *)
    if [[ -n "$terminfo[fsl]" ]] && [[ -n "$terminfo[tsl]" ]]; then
      echoti tsl
      print -Pn "$1"
      echoti fsl
    fi
      ;;
  esac
}

ZSH_THEME_TERM_TAB_TITLE_IDLE="%15<..<%~%<<" #15 char left truncated pwd
ZSH_THEME_TERM_TITLE_IDLE="%n@%m:%~"

# Runs before showing the prompt
function mzc_termsupport_precmd {
  [[ "${DISABLE_AUTO_TITLE:-}" == true ]] && return
  title $ZSH_THEME_TERM_TAB_TITLE_IDLE $ZSH_THEME_TERM_TITLE_IDLE
}

# Runs before executing the command
function mzc_termsupport_preexec {
  [[ "${DISABLE_AUTO_TITLE:-}" == true ]] && return

  emulate -L zsh
  local -a cmdargs
  cmdargs=("${(z)2}")
  if [[ "${cmdargs[1]}" = fg ]]; then
    local job_id jobspec="${cmdargs[2]#%}"
    case "$jobspec" in
      <->)
        job_id=${jobspec} ;;
      ""|%|+)
        job_id=${(k)jobstates[(r)*:+:*]} ;;
      -)
        job_id=${(k)jobstates[(r)*:-:*]} ;;
      [?]*)
        job_id=${(k)jobtexts[(r)*${(Q)jobspec}*]} ;;
      *)
        job_id=${(k)jobtexts[(r)${(Q)jobspec}*]} ;;
    esac

    if [[ -n "${jobtexts[$job_id]}" ]]; then
      1="${jobtexts[$job_id]}"
      2="${jobtexts[$job_id]}"
    fi
  fi

  local CMD=${1[(wr)^(*=*|sudo|ssh|mosh|rake|-*)]:gs/%/%%}
  local LINE="${2:gs/%/%%}"

  title '$CMD' '%100>...>$LINE%<<'
}

autoload -U add-zsh-hook

# Inherit manual environments and select the nearest project environment on directory changes.
autoload-python-venv() {
    [[ -z "$CONDA_PREFIX" ]] || return 0
    [[ -z "$VIRTUAL_ENV" || "$VIRTUAL_ENV" == "$_dotfiles_auto_venv" ]] || return 0

    local dir="$PWD" name candidate=""
    while [[ "$dir" != / ]]; do
        for name in .venv venv .virtualenv; do
            if [[ -f "$dir/$name/pyvenv.cfg" && -r "$dir/$name/bin/activate" ]]; then
                candidate="$dir/$name"
                break 2
            fi
        done
        # A nested project declares its own Python version instead of inheriting an outer venv.
        [[ -f "$dir/.python-version" || "$dir" == "$HOME" ]] && break
        dir=${dir:h}
    done

    [[ "$candidate" != "$VIRTUAL_ENV" ]] || return 0
    if [[ -n "$VIRTUAL_ENV" ]] && (( $+functions[deactivate] )); then
        deactivate
    fi
    _dotfiles_auto_venv=""
    if [[ -n "$candidate" ]] && source "$candidate/bin/activate"; then
        _dotfiles_auto_venv="$VIRTUAL_ENV"
    fi
    return 0
}

# Load the full manager on first use, including when a project has an .nvmrc.
source "${${(%):-%x}:A:h}/shell/nvm.sh"
nvm() {
    unfunction nvm
    dotfiles_load_nvm || return 127
    nvm "$@"
}

_dotfiles_use_default_node() {
  [[ -r "$NVM_DIR/alias/default" ]] || return 0
  _dotfiles_use_installed_node || nvm use --silent default
}

load-nvmrc() {
  local dir="$PWD" nvmrc_path="" previous=${_dotfiles_nvmrc-uninitialized}
  while true; do
    if [[ -f "$dir/.nvmrc" ]]; then
      nvmrc_path="$dir/.nvmrc"
      break
    fi
    [[ "$dir" != / ]] || break
    dir=${dir:h}
  done
  [[ "$nvmrc_path" != "$previous" ]] || return 0
  _dotfiles_nvmrc="$nvmrc_path"

  if [[ -n "$nvmrc_path" ]]; then
    if ! nvm use --silent; then
      print -u2 -r -- "Node.js version from $nvmrc_path is unavailable. Run nvm install."
      _dotfiles_use_default_node
    fi
  elif [[ "$previous" != uninitialized || ! -x "$NVM_BIN/node" ]]; then
    _dotfiles_use_default_node
  fi
  return 0
}

add-zsh-hook precmd mzc_termsupport_precmd
add-zsh-hook preexec mzc_termsupport_preexec
add-zsh-hook chpwd autoload-python-venv

add-zsh-hook chpwd load-nvmrc
load-nvmrc
autoload-python-venv

# aliases
alias ls='ls --color'
alias cp='cp -iv'
alias mkdir='mkdir -pv'
alias mv='mv -iv'
alias rm='rm -rf --'
alias df='df -h'
alias free='free -m'
alias decolorize='sed -r "s/\\x1B\\[([0-9]{1,3}(;[0-9]{1,2})?)?[mGK]//g"'
alias cd..='cd ..'
alias sudo='sudo '
alias map='xargs -n1'
alias reload='exec ${SHELL} -l'
alias ts='date -d @1639018800 "+%F %T"'
alias h='cat $HOME/.zhistory | sed -n "s|.*;\(.*\)|\1|p" | grep -v quickies_menu | tail -10'

# VIM stuff
alias vi=vim
alias vim=vim
alias :qa=exit
alias :q=exit

# fzf stuff
if has_cmd fzf; then
    FD_EXE=""
    for cmd in fdfind fd; do
        has_cmd $cmd && FD_EXE=$cmd && break
    done

    export BAT_PAGER="less -R"

    PREVIEW_CAT="cat"
    for cmd in bat batcat; do
        has_cmd $cmd && PREVIEW_CAT="$cmd --style=numbers --color=always" && break
    done

    if [ "$FD_EXE" != "" ]; then
        FD_OPTIONS="--follow --hidden --exclude .git --exclude node_modules"
        export FZF_DEFAULT_COMMAND="git ls-files --cached --others --exclude-standard | $FD_EXE --type f --type l $FD_OPTIONS"
        export FZF_CTRL_T_COMMAND="$FD_EXE $FD_OPTIONS"
        export FZF_ALT_C_COMMAND="$FD_EXE --type d $FD_OPTIONS"
    else
        export FZF_DEFAULT_COMMAND="git ls-files --cached --others --exclude-standard | find"
        export FZF_CTRL_T_COMMAND="find"
        export FZF_ALT_C_COMMAND="find"
    fi

    export FZF_COMPLETION_TRIGGER='**'

    export FZF_DEFAULT_OPTS="
        --layout=reverse
        --info=inline
        --height=80%
        --preview '([[ -f {} ]] && (bat --style=numbers --color=always {} || cat {})) || ([[ -d {} ]] && (tree -C {} | less)) || echo {} 2> /dev/null | head -200'
        --color=dark
        --color=fg:-1,bg:-1,hl:#5fff87,fg+:-1,bg+:-1,hl+:#ffaf5f
        --color=info:#af87ff,prompt:#5fff87,pointer:#ff87d7,marker:#ff87d7,spinner:#ff87d7
        --prompt='∼ ' --pointer='▶' --marker='✓'
        --bind '?:toggle-preview'
        --bind 'ctrl-y:execute-silent(echo {+} | xclip -selection clipboard)'
        --bind 'alt-enter:execute(clear && open {+})'
    "

    function fzf_compgen_path() {
        fd . "$1"
    }

    function _fzf_compgen_dir() {
        fd --type d . "$1"
    }

    function fif() {
        if [ ! "$#" -gt 0 ]; then
            echo " Need a string to search for!";
            return 1;
        fi

        rg --files-with-matches --no-messages "$1" | fzf $FZF_PREVIEW_WINDOW --preview "rg --ignore-case --pretty --context 10 '$1' {}"
    }

    unalias z &> /dev/null
    function z() {
        [ $# -gt 0 ] && zshz "$*" && return
        cd "$(zshz -l 2>&1 | fzf --height 40% --nth 2.. --reverse --inline-info +s --tac --query "${*##-* }" | sed 's/^[0-9,.]* *//')"
    }
fi

# Helper aliases and functions

epoch() {
  if [ "$1" = "" ]; then
    date '+%s'
  else
    date -d @$1 '+%F %T'
  fi
}

if [ "$JOURNAL_ROOT" != "" ]; then
    journal() {
        local DATE=$(date +%Y-%m-%d)
        local FILE="$JOURNAL_ROOT/$DATE.md"

        if [ ! -f "$FILE" ]; then
            echo "# Diary entry for [$DATE]\n\n---\n*Until next time, Mr. Diary...*" > "$FILE"
        fi

        vim "$FILE"
    }
fi


# And now define all other goodies.

if has_cmd dig; then
    alias ip='dig +short myip.opendns.com @resolver1.opendns.com'
fi

if has_cmd xdg-open; then
  function open() {
    if [ $# -eq 0 ]; then
      xdg-open .;
    else
      xdg-open "$@";
    fi;
  }
fi

###-begin-npm-completion-###
#
# npm command completion script
#
# Installation: npm completion >> ~/.bashrc  (or ~/.zshrc)
# Or, maybe: npm completion > /usr/local/etc/bash_completion.d/npm
#

if type complete &>/dev/null; then
  _npm_completion () {
    local words cword
    if type _get_comp_words_by_ref &>/dev/null; then
      _get_comp_words_by_ref -n = -n @ -n : -w words -i cword
    else
      cword="$COMP_CWORD"
      words=("${COMP_WORDS[@]}")
    fi

    local si="$IFS"
    if ! IFS=$'\n' COMPREPLY=($(COMP_CWORD="$cword" \
                           COMP_LINE="$COMP_LINE" \
                           COMP_POINT="$COMP_POINT" \
                           npm completion -- "${words[@]}" \
                           2>/dev/null)); then
      local ret=$?
      IFS="$si"
      return $ret
    fi
    IFS="$si"
    if type __ltrim_colon_completions &>/dev/null; then
      __ltrim_colon_completions "${words[cword]}"
    fi
  }

  complete -o default -F _npm_completion npm
elif type compdef &>/dev/null; then
  _npm_completion() {
    local si=$IFS
    compadd -- $(COMP_CWORD=$((CURRENT-1)) \
                 COMP_LINE=$BUFFER \
                 COMP_POINT=0 \
                 npm completion -- "${words[@]}" \
                 2>/dev/null)
    IFS=$si
  }

  compdef _npm_completion npm
elif type compctl &>/dev/null; then
  _npm_completion () {
    local cword line point words si
    read -Ac words
    read -cn cword
    let cword-=1
    read -l line
    read -ln point
    si="$IFS"
    if ! IFS=$'\n' reply=($(COMP_CWORD="$cword" \
                       COMP_LINE="$line" \
                       COMP_POINT="$point" \
                       npm completion -- "${words[@]}" \
                       2>/dev/null)); then

      local ret=$?
      IFS="$si"
      return $ret
    fi
    IFS="$si"
  }
  compctl -K _npm_completion npm
fi
###-end-npm-completion-###


# Import the local configuration, if any.
if [ -f "$HOME/.zshrc.local" ]; then
  source "$HOME/.zshrc.local"
fi

# Background check for dotfiles updates; offers to update at the first prompt.
source "${${(%):-%x}:A:h}/shell/update-check.zsh"

# Little helper, loaded on first use: generating its alias takes over a second.
if has_cmd thefuck; then
    fuck() {
        unfunction fuck
        local alias_script
        # Some packaged releases fail on Python 3.12+, which removed the imp module.
        if ! alias_script=$(thefuck --alias 2>/dev/null); then
            print -u2 "thefuck is installed but does not run."
            return 1
        fi
        eval "$alias_script"
        fuck "$@"
    }
fi

# AWS
if has_cmd awsume; then
    alias awsume=". awsume"
fi

# Mac-specific stuff
if [ $IS_ARM64_DARWIN -eq 1 ]; then
    if [ $DARWIN_HAS_BREW -eq 0 ]; then
        alias brew='/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'
    fi

  alias x64="arch --x86_64"
  if [ -x "/usr/local/Homebrew/bin/brew" ]; then
    alias x64-brew='arch --x86_64 /usr/local/Homebrew/bin/brew'
  else
    alias x64-brew='arch --x86_64 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/master/install.sh)"'
  fi
fi

# Kubernetes
if has_cmd kubectl; then
    kpods () {
        if [ "$1" != "" ]; then
            kubectl get pods -n $1
        else
            kubectl get pods --all-namespaces
        fi
    }

    kpod () {
        if [ "$2" != "" ]; then
            pods $2 | sed -n "s/^\($1[[:alnum:],-]\{1,\}\)[[:space:]]\{1,\}.\{1,\}$/\1/p"
        else
            pods | sed -n "s/^.\{1,\}[[:space:]]\{1,\}\($1[[:alnum:],-]\{1,\}\)[[:space:]]\{1,\}.\{1,\}$/\1/p"
        fi
    }
fi
export PATH=$PATH:$HOME/.maestro/bin
