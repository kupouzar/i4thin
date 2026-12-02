#!/bin/zsh
# Builds our replacement for vphone's libhapticsfix.dylib (loaded into SpringBoard) without Xcode:
# vphone's haptics fix + the home grid + the haptic relay (SpringBoard). For apps: the relay as its
# own libi4haptic.dylib, loaded by vphone's unchanged sign-in library through one added weak load
# command. Rebuilding that library ourselves stopped third-party apps from launching.
set -euo pipefail
cd ${0:a:h}
source ../lib.sh
SDK=$(xcrun --sdk macosx --show-sdk-path)
G=../third_party/vphone-cli/VPhoneGuestComponents
lib() {
  local name=$1; shift
  xcrun clang -target arm64e-apple-ios26.0 -isysroot "$SDK" -Wno-incompatible-sysroot -Os -fblocks -fobjc-arc -dynamiclib -install_name /usr/lib/$name \
    -nostdlib -Wl,-not_for_dyld_shared_cache -Wl,-undefined,dynamic_lookup System.tbd -Wl,-needed_library,objc.tbd "$@" -o $name 2>&1 | grep -v deprecated || true
  codesign -f -s - $name
}
lib libhapticsfix.dylib ${=I4_FLAGS:-} ${=I4_EXTRA:-} i4layout.m haptic.m ringer.m brightness.m battery.m flash.m sensors.m camera.m statusbar.m wifi.m -I$G/VCamCaptured $G/HapticsFix/libhapticsfix.c
lib libi4haptic.dylib -DI4_APPS ${=I4_FLAGS:-} ${=I4_APPEXTRA:-} model.m haptic.m battery.m sensors.m camera.m -I$G/VCamCaptured
python3 -I inject.py "$GUEST_RESOURCES/libsigninfix.dylib" libsigninfix.dylib /usr/lib/libi4haptic.dylib
codesign -f -s - libsigninfix.dylib

# The microphone: vphone's sound plugin with one added weak load of our library (put in a VM by mic.py).
lib libi4mic.dylib ${=I4_MIC_FLAGS:-} mic.m
rm -rf VPhoneVirtIOSound.driver
cp -R "$GUEST_RESOURCES/VPhoneVirtIOSound.driver" .
python3 -I inject.py VPhoneVirtIOSound.driver/VPhoneVirtIOSound VPhoneVirtIOSound.new /usr/lib/libi4mic.dylib
mv VPhoneVirtIOSound.new VPhoneVirtIOSound.driver/VPhoneVirtIOSound
chmod 755 VPhoneVirtIOSound.driver/VPhoneVirtIOSound
codesign -f -s - VPhoneVirtIOSound.driver
