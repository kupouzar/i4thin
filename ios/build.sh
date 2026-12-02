#!/bin/zsh
# Builds build/i4thin.ipa (armv7, iOS 7) with the Command Line Tools and the
# iPhoneOS 9.3 SDK (github.com/theos/sdks, fetched by build-all.sh).
set -euo pipefail
cd ${0:a:h}
source ../lib.sh
SDK=${SDK:-$I4_ROOT/third_party/iPhoneOS9.3.sdk}
APP=build/Payload/i4thin.app
rm -rf build; mkdir -p $APP
host=${I4_HOST:-$(scutil --get LocalHostName).local}
( umask 077; print -r -- "#define I4_HOST \"$host\"
#define I4_PORT \"8100\"
#define I4_KEY \"$(<../bridge/.client-key)\"
#define I4_LAN_IP \"$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null)\"
#define I4_VPN_MAC \"$I4_VPN_MAC\"" > build/config.h )
flags=(-target armv7-apple-ios7.0 -isysroot $SDK)
xcrun clang $flags -fno-objc-arc -O2 -fblocks -Wall -Wno-deprecated-declarations -Ibuild -c main.m -o build/main.o
xcrun clang $flags -fno-objc-arc -O2 -fblocks -Wall -Wno-deprecated-declarations -c wifi.m -o build/wifi.o
# Flat namespace: this SDK places some symbols in other libraries than iOS 7 does.
# WireGuard (vpn/tunnel.c on third_party's wireguard-lwip and lwIP, BSD licences) and its speed test.
W=../vpn/third_party/wireguard-lwip/src
L=../vpn/third_party/lwip/src
wgobjects=()
for f in ../vpn/bench.c ../vpn/tunnel.c $W/wireguard.c $W/wireguardif.c $W/crypto.c $W/crypto/refc/*.c \
    $L/core/{def,inet_chksum,init,ip,mem,memp,netif,pbuf,raw,sys,tcp,tcp_in,tcp_out,timeouts,udp}.c $L/core/ipv4/{icmp,ip4,ip4_addr,ip4_frag}.c; do
  o=build/wg-${f:t:r}.o
  xcrun clang $flags -O3 -w -I../vpn -I../vpn/port -I$W -I$L/include -c $f -o $o
  wgobjects+=$o
done
xcrun clang $flags build/main.o build/wifi.o $wgobjects -o $APP/i4thin -lobjc -Wl,-flat_namespace -Wl,-U,_memset -Wl,-U,_memchr -Wl,-U,_memcmp -Wl,-U,_memcpy -Wl,-U,_memmove -Wl,-U,_strchr -Wl,-U,_strncmp -Wl,-U,_strcmp \
  -framework Foundation -framework CoreGraphics -framework UIKit -framework QuartzCore -framework OpenGLES -framework CoreVideo -framework CoreMedia -framework AudioToolbox -framework AVFoundation -framework MediaPlayer -framework CoreLocation -framework CoreMotion -framework ImageIO
cp Info.plist $APP/
swift launch.swift $APP/Default@2x.png
swift icon/make.swift $APP
codesign -f -s - --digest-algorithm=sha1,sha256 --entitlements entitlements.plist $APP
(cd build && zip -qry i4thin.ipa Payload)
xcrun clang $flags -fno-objc-arc -fblocks -Os -Wall -dynamiclib tweak/home.m -o build/i4thinhome.dylib -Wl,-flat_namespace -Wl,-U,_memset \
  -install_name /Library/MobileSubstrate/DynamicLibraries/i4thinhome.dylib -lobjc -framework Foundation -framework UIKit
codesign -f -s - --digest-algorithm=sha1,sha256 build/i4thinhome.dylib
python3 -I mkdeb.py
print "Built build/i4thin.ipa"
