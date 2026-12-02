#!/bin/zsh
# Starts the VM (API on loopback only) and the bridge; Control-C stops both.
# The app connects to port 8100, Safari to 8099. --sleep-after N (default 60) is how long video
# runs on after the virtual screen goes off. Extra arguments go to i4bridge, e.g. ./run.sh --listen 0.0.0.0 to serve the iPhone 4 over Wi-Fi.
set -euo pipefail
cd ${0:a:h}
source ../lib.sh
VM=$I4_VM
export VPHONE_API_TOKEN=$(openssl rand -hex 24)
V="$VPHONE_CLI"
# A VM left running from an earlier run has a token this run does not know.
"$V" vm stop $VM
# A different port each run, so one still held from the last run does not matter.
port=$(( 20000 + RANDOM % 20000 ))
while nc -z 127.0.0.1 $port 2>/dev/null; do (( port++ )); done
"$V" vm launch $VM --detach --api-listen 127.0.0.1:$port
trap '[[ -n ${store:-} ]] && kill $store 2>/dev/null; [[ -n ${repo:-} ]] && kill $repo 2>/dev/null; "$V" vm stop $VM' EXIT
trap 'exit 130' INT TERM HUP
python3 -I ../layout/apply.py $VM || print -u2 "home screen layout not applied"
[[ -t 1 && -f .client-key ]] && print "On the iPhone 4: http://$(ipconfig getifaddr en0 || ipconfig getifaddr en1):8099/?k=$(<.client-key)"
# The app store page for the virtual iPhone (store/README.txt).
python3 -I ../store/store.py $VM &
store=$!
# Updates for the iPhone 4 app over Wi-Fi: a Cydia source (repo/repo.py prints its address).
python3 -I ../repo/repo.py &
repo=$!
# Which address on the VM network is this VM's: the bridge listens to no other.
guest=$(python3 -I ../tools/hc.py $VM '{"t":"rpc","method":"device.network","params":{}}' 2000 | grep -o 'en0 192\.168\.64\.[0-9]*' | head -1 | cut -d' ' -f2) || true
./i4bridge ${guest:+--guest-ip $guest} --vphone 127.0.0.1:$port "$@" --listen $I4_LISTEN 2>&1 | tee bridge.log
