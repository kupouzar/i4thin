#!/bin/zsh
# Installs an IPA (or TIPA) into the running virtual iPhone: ./install-ipa.sh App.ipa [vm]
# vphone signs it itself, so no Apple ID is needed. App Store downloads are encrypted
# and will not run; the script refuses those.
set -euo pipefail
source ${0:a:h}/lib.sh
[[ $# -ge 1 ]] || { print -u2 "usage: install-ipa.sh <file.ipa> [vm]"; exit 2 }
exec python3 -I ${0:a:h}/tools/install_ipa.py ${1:a} ${2:-$I4_VM}
