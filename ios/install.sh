#!/bin/zsh
# Builds, then copies i4thin.deb to the iPhone 4 over USB. On the phone, open it
# in Filza and tap Install: the app must run outside the sandbox to reach the
# hardware video decoder, so it cannot be installed as an ordinary app.
set -euo pipefail
cd ${0:a:h}
./build.sh
# The virtual iPhone also shows up as a device, so pick the one with a 40-character id.
udid=$(idevice_id -l | grep -E '^[0-9a-f]{40}$' | head -1 || true)
[[ -n $udid ]] || { print -u2 "No iPhone found. Unplug it, plug it in again and unlock it."; exit 1 }
(cd build && printf 'mkdir /Downloads\nrm /Downloads/i4thin.deb\nput i4thin.deb /Downloads/i4thin.deb\nls /Downloads\nexit\n' | afcclient -u $udid)
print "Copied. On the iPhone: Filza > /var/mobile/Media/Downloads > i4thin.deb > Install"
