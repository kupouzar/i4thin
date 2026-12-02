#!/bin/zsh
# Makes the virtual iPhone at the iPhone 4's 640 x 960, and a copy for experiments:
#   ./setup-vm.sh <iPhone14,6 restore IPSW> <cloudOS IPSW>
# Both images come from Apple and are not part of this project: download them yourself
# (see README.md). It takes a while and needs about 70 GB.
set -euo pipefail
cd ${0:a:h}
source ./lib.sh
(( $# == 2 )) || { print -u2 "usage: setup-vm.sh <iPhone IPSW> <cloudOS IPSW>"; exit 2 }
iphone=${1:a} cloudos=${2:a}
C=/Applications/vphone-launchpad.app/Contents/MacOS/vphone-launchpad-cli
[[ -x $C ]] || { print -u2 "vphone-launchpad is not in /Applications"; exit 1 }
H() { python3 -I tools/hc.py $1 $2 300 >/dev/null || true }

"$C" vm list | grep -q "\"$I4_VM\"" && { print -u2 "$I4_VM exists already"; exit 1 }
# --no-template keeps everything (no trimmed services, accounts on). If this stops halfway,
# "$C vm create $I4_VM --from installCFW" carries on where it was.
caffeinate -i "$C" vm create $I4_VM --device iPhone14,6 --iphone-source $iphone --cloudos-source $cloudos --cpu 4 --memory 4096 --no-template
"$C" vm stop $I4_VM || true

# The iPhone 4's screen: 640 x 960 at 2x. The hardware keyboard stays off, or the on-screen one never shows.
P=~/.vphone/machines/$I4_VM/config.plist
plutil -replace screenConfig.width -integer 640 $P
plutil -replace screenConfig.height -integer 960 $P
plutil -replace hardwareKeyboardEnabled -bool NO $P

# The first boot at the new size: caches from the old one squash the boot logo and blank the icons.
"$C" vm start $I4_VM --headless --wait --timeout 600
H $I4_VM '{"t":"rpc","method":"files.remove","params":{"path":"/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache/Library/Caches/com.apple.MobileGestalt.plist"}}'
H $I4_VM '{"t":"rpc","method":"files.remove","params":{"path":"/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.lsd.iconscache/Library/Caches/com.apple.IconsCache","recursive":true}}'
"$C" vm stop $I4_VM

# A copy with its own identity for trying things out (tools/bench.sh uses it).
"$VPHONE_CLI" vm clone $I4_VM $I4_DEV_VM --new-identity
print "Made $I4_VM and $I4_DEV_VM. Next: ./build-all.sh"
