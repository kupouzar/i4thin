#!/bin/zsh
# Frame rate through a bridge binary with a test VM that is kept moving: bench.sh <binary> [seconds]
set -u
cd ${0:a:h}/../bridge
source ../lib.sh
export VPHONE_API_TOKEN=$(openssl rand -hex 24)
V="$VPHONE_CLI"
"$V" vm launch $I4_DEV_VM --headless --detach --api-listen 127.0.0.1:8790 >/dev/null || exit 1
./$1 --vphone 127.0.0.1:8790 --port 8097 --app-port 8101 --no-usb > /tmp/i4bench.$$ 2>&1 &
b=$!
sleep 12
secs=${2:-20}
( for i in {1..60}; do
    python3 -I ../tools/hc.py $I4_DEV_VM '{"t":"rpc","method":"input.swipe","params":{"from":[280,250],"to":[30,250],"seconds":0.6}}' 20 >/dev/null 2>&1
    python3 -I ../tools/hc.py $I4_DEV_VM '{"t":"rpc","method":"input.swipe","params":{"from":[30,250],"to":[280,250],"seconds":0.6}}' 20 >/dev/null 2>&1
  done ) &
m=$!
python3 -I ../tools/apptest.py 8101 .client-key $secs
kill $m; grep '\[app\] [0-9]' /tmp/i4bench.$$; kill $b; rm /tmp/i4bench.$$
"$V" vm stop $I4_DEV_VM >/dev/null
