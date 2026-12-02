#!/bin/zsh
set -euo pipefail
cd ${0:a:h}
swiftc -O -swift-version 5 main.swift audio.swift usb.swift haptics.swift mic.swift camera.swift -o i4bridge.new -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist
codesign -f -s - --identifier local.i4bridge i4bridge.new
mv i4bridge.new i4bridge        # rename: a running bridge keeps its old copy
