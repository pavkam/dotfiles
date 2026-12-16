#!/bin/zsh
# ---------------------------------------------------------------------------
# | pavkam's zsh setup. Nothing interesting to see here, please move along! |
# |                                                                         |
# | Parts of this file are based on "manjaro-zsh-config" and others parts,  |
# | are based on many samples found all over the Internet!                  |
# |                                                                         |
# | I apologize in advance if I did not mention the sources explicitly.     |
# ---------------------------------------------------------------------------

if [[ "$OSTYPE" == darwin* ]]; then
    export LANG="${LANG:-en_US.UTF-8}"
else
    export LANG="${LANG:-C.UTF-8}"
fi
export PYTHONIOENCODING="${PYTHONIOENCODING:-UTF-8}"

typeset -gU path fpath
export IS_ARM64_DARWIN=0 IS_DARWIN=0 DARWIN_HAS_BREW=0

if [[ "$OSTYPE" == darwin* ]]; then
    IS_DARWIN=1
    [[ "$CPUTYPE" == arm64 ]] && IS_ARM64_DARWIN=1

    # Standard Homebrew installations have fixed paths. Avoid starting Brew for each Zsh process.
    if (( IS_ARM64_DARWIN )) && [[ -x /opt/homebrew/bin/brew ]]; then
        export HOMEBREW_PREFIX=/opt/homebrew HOMEBREW_CELLAR=/opt/homebrew/Cellar HOMEBREW_REPOSITORY=/opt/homebrew
    elif [[ -x /usr/local/bin/brew ]]; then
        export HOMEBREW_PREFIX=/usr/local HOMEBREW_CELLAR=/usr/local/Cellar HOMEBREW_REPOSITORY=/usr/local/Homebrew
    elif (( $+commands[brew] )); then
        eval "$(brew shellenv zsh 2>/dev/null)"
    fi

    if [[ -n "$HOMEBREW_PREFIX" && -x "$HOMEBREW_PREFIX/bin/brew" ]]; then
        DARWIN_HAS_BREW=1
        path=("$HOMEBREW_PREFIX/bin" "$HOMEBREW_PREFIX/sbin" "${path[@]}")
        fpath=("$HOMEBREW_PREFIX/share/zsh/site-functions" "${fpath[@]}")
        if [[ ":$INFOPATH:" != *":$HOMEBREW_PREFIX/share/info:"* ]]; then
            export INFOPATH="$HOMEBREW_PREFIX/share/info:${INFOPATH:-}"
        fi
        if [[ ":$PKG_CONFIG_PATH:" != *":$HOMEBREW_PREFIX/lib/pkgconfig:"* ]]; then
            export PKG_CONFIG_PATH="$HOMEBREW_PREFIX/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
        fi

        for _brew_tool in gnu-sed grep coreutils; do
            _brew_bin="$HOMEBREW_PREFIX/opt/$_brew_tool/libexec/gnubin"
            [[ -d "$_brew_bin" ]] && path=("$_brew_bin" "${path[@]}")
        done
        for _brew_tool in ruby curl llvm binutils; do
            _brew_bin="$HOMEBREW_PREFIX/opt/$_brew_tool/bin"
            [[ -d "$_brew_bin" ]] && path=("$_brew_bin" "${path[@]}")
        done
        unset _brew_tool _brew_bin
    fi
fi

[[ -d "$HOME/.local/bin" ]] && path=("$HOME/.local/bin" "${path[@]}")
if [[ -x "$HOME/.dotnet/dotnet" ]]; then
    export DOTNET_ROOT="$HOME/.dotnet"
    path=("$HOME/.dotnet" "${path[@]}")
fi
[[ -d "$HOME/.dotnet/tools" ]] && path=("$HOME/.dotnet/tools" "${path[@]}")
[[ -r "$HOME/.zshenv.local" ]] && source "$HOME/.zshenv.local"

[[ -d "${CARGO_HOME:-$HOME/.cargo}/bin" ]] && path=("${CARGO_HOME:-$HOME/.cargo}/bin" "${path[@]}")

export PYENV_ROOT="${PYENV_ROOT:-$HOME/.pyenv}"
for _pyenv_bin in "$HOME/.local/share/pyenv/bin" "$PYENV_ROOT/bin"; do
    [[ -x "$_pyenv_bin/pyenv" ]] && path=("$_pyenv_bin" "${path[@]}")
done
unset _pyenv_bin
# Shims select the Python version in scripts too. Rehashing belongs to installation, not startup.
if (( $+commands[pyenv] )) && [[ -d "$PYENV_ROOT/shims" ]]; then
    path=("$PYENV_ROOT/shims" "${path[@]}")
fi

export SDKMAN_DIR="${SDKMAN_DIR:-$HOME/.sdkman}"
if [[ -z "$JAVA_HOME" && -d "$SDKMAN_DIR/candidates/java/current" ]]; then
    export JAVA_HOME="$SDKMAN_DIR/candidates/java/current"
    path=("$JAVA_HOME/bin" "${path[@]}")
fi

export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"

# Resolve an installed numeric default without sourcing NVM. Named aliases use NVM in .zshrc.
function _dotfiles_use_installed_node() {
    emulate -L zsh
    setopt extendedglob numericglobsort
    [[ -r "$NVM_DIR/alias/default" ]] || return 1
    local version version_dir
    IFS= read -r version <"$NVM_DIR/alias/default" || [[ -n "$version" ]] || return 1
    version=${version#v}
    [[ "$version" == <->(.<->)# ]] || return 1
    local -a installed=("$NVM_DIR"/versions/node/v"$version"(N/) "$NVM_DIR"/versions/node/v"$version".*(N/On))
    for version_dir in "${installed[@]}"; do
        [[ -x "$version_dir/bin/node" ]] || continue
        export NVM_BIN="$version_dir/bin" NVM_INC="$version_dir/include/node"
        path=("$NVM_BIN" "${(@)path:#"$NVM_DIR"/versions/node/*/bin}")
        return 0
    done
    return 1
}

if [[ ! -o interactive && ! -x "$NVM_BIN/node" ]]; then
    _dotfiles_use_installed_node || true
fi

# Lua rocks installed with `luarocks --local` (busted and friends).
[[ -d "$HOME/.luarocks/bin" ]] && path+=("$HOME/.luarocks/bin")

if (( $+commands[go] )); then
    export GOPATH="${GOPATH:-$HOME/.go}"
    [[ -d "$GOPATH/bin" ]] && path+=("$GOPATH/bin")
fi

function _dotfiles_order_path() {
    local entry
    local -a user_paths brew_paths other_paths
    for entry in "${path[@]}"; do
        [[ -n "$entry" ]] || continue
        if [[ "$entry" == "$HOME"/* ]]; then
            user_paths+=("$entry")
        elif [[ -n "$HOMEBREW_PREFIX" && "$entry" == "$HOMEBREW_PREFIX"/* ]]; then
            brew_paths+=("$entry")
        else
            other_paths+=("$entry")
        fi
    done
    path=("${user_paths[@]}" "${brew_paths[@]}" "${other_paths[@]}")
    if [[ -n "$NVM_BIN" && -d "$NVM_BIN" ]]; then
        path=("$NVM_BIN" "${path[@]}")
    fi
    if [[ -n "$VIRTUAL_ENV" && -d "$VIRTUAL_ENV/bin" ]]; then
        path=("$VIRTUAL_ENV/bin" "${path[@]}")
    fi
}

_dotfiles_order_path
