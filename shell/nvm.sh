#!/bin/bash
# Shared by the Bash installer and Zsh startup.
dotfiles_load_nvm() {
  export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
  local script
  for script in "$NVM_DIR/nvm.sh" "$NVM_DIR/bin/nvm.sh" \
    "${HOMEBREW_PREFIX:+$HOMEBREW_PREFIX/opt/nvm/nvm.sh}" \
    /usr/share/nvm/nvm.sh /usr/share/nvm/init-nvm.sh; do
    if [ -s "$script" ]; then
      # shellcheck source=/dev/null
      . "$script" --no-use
      return
    fi
  done
  return 1
}
