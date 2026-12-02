#!/bin/zsh
# Builds ios7.ipa and video.ipa, two icons for the virtual iPhone that act on i4thin. Put one in with:
#   python3 -I ../tools/install_ipa.py "$PWD/ios7.ipa" i4
set -euo pipefail
cd ${0:a:h}
one() {  # name, title, bundle id, compiler flag, icon argument
  local APP=build/$1/Payload/$1.app
  rm -rf build/$1; mkdir -p $APP
  python3 -I stubs.py build/$1
  xcrun clang -target arm64-apple-ios14.0 -isysroot ../third_party/iPhoneOS9.3.sdk -fobjc-arc -fblocks -fno-objc-msgsend-selector-stubs -Wno-arc-performSelector-leaks -Os ${=4} -c main.m -o build/$1/main.o
  xcrun clang -target arm64-apple-ios14.0 -isysroot ../third_party/iPhoneOS9.3.sdk -nostdlib build/$1/main.o build/$1/{UIKit,Foundation,CoreFoundation,objc,System}.tbd -o $APP/$1
  sed -e "s|<string>iOS 7</string>|<string>$2</string>|g" -e "s|local.i4thin.ios7|$3|" -e "s|<string>ios7</string>|<string>$1</string>|" Info.plist > $APP/Info.plist
  swift icon.swift $APP ${=5}
  codesign -f -s - $APP
  (cd build/$1 && zip -qry $1.ipa Payload)
  mv build/$1/$1.ipa $1.ipa
  print "Built ios7/$1.ipa"
}
one ios7 "iOS 7" local.i4thin.ios7 "" ""
one video "Video" local.i4thin.video "-DVIDEO" "sliders"
