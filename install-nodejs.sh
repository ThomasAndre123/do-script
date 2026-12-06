#!/usr/bin/env bash
set -eo pipefail

default_nvm_dir="${XDG_CONFIG_HOME:+$XDG_CONFIG_HOME/nvm}"
export NVM_DIR="${NVM_DIR:-${default_nvm_dir:-$HOME/.nvm}}"

if [[ ! -s $NVM_DIR/nvm.sh ]]; then
    if ! command -v curl >/dev/null; then
        printf 'Error: curl is required to install nvm.\n' >&2
        exit 1
    fi
    mkdir -p -- "$NVM_DIR"
    curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.41.0/install.sh | bash
fi

. "$NVM_DIR/nvm.sh" --no-use
nvm install 26

node --version
npm --version
