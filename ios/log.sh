#!/bin/zsh
# Prints the app's diagnostic log from the iPhone.
udid=$(idevice_id -l | grep -E '^[0-9a-f]{40}$' | head -1)
t=$(mktemp -d)
printf 'get /i4thin.log %s/log.txt\nexit\n' $t | afcclient -u $udid >/dev/null 2>&1
tail -${1:-60} $t/log.txt 2>/dev/null; rm -rf $t
