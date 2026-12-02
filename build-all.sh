#!/bin/zsh
# Builds everything: ./build-all.sh   (run setup-vm.sh first if you have no virtual iPhone yet)
# Fetches what is not in this repository into third_party/ (open source, pinned versions),
# makes the bridge key, and builds the bridge, the guest add-ons, the iPhone 4 app with its
# Cydia package, and the two icon apps for the virtual iPhone. Nothing is installed or started.
set -euo pipefail
cd ${0:a:h}
source ./lib.sh
say() { print -P "%B==> $*%b" }
fail() { print -u2 "error: $*"; exit 1 }

say "Checking this Mac"
[[ $(uname -m) == arm64 ]] || fail "an Apple silicon Mac is needed (vphone runs only there)"
xcrun --find clang >/dev/null 2>&1 || fail "install the Command Line Tools: xcode-select --install"
xcrun --find swiftc >/dev/null 2>&1 || fail "swiftc is missing (Command Line Tools)"
command -v python3 >/dev/null || fail "python3 is missing"
command -v git >/dev/null || fail "git is missing"
[[ -x $VPHONE_CLI ]] || fail "vphone-launchpad $VPHONE_VERSION not found at $VPHONE_BUNDLE: install it, or set VPHONE_VERSION in config.env"
command -v idevice_id >/dev/null || print "note: libimobiledevice (brew install libimobiledevice) is only needed for the USB cable"

say "Fetching sources into third_party/"
mkdir -p third_party
fetch() {  # folder, repository, commit or tag
  if [[ ! -d third_party/$1/.git ]]; then git clone --quiet --filter=blob:none $2 third_party/$1; fi
  git -C third_party/$1 fetch --quiet --tags origin
  git -C third_party/$1 -c advice.detachedHead=false checkout --quiet $3
}
fetch vphone-cli https://github.com/Lakr233/vphone-cli.git 5dfd335a3a39ad7e5d1a24da80fbaa1a6c251aaa   # its guest component sources
fetch lwip https://github.com/lwip-tcpip/lwip.git STABLE-2_2_1_RELEASE
fetch wireguard-lwip https://github.com/smartalock/wireguard-lwip.git cfba916
mkdir -p vpn/third_party
for d in lwip wireguard-lwip; do [[ -e vpn/third_party/$d ]] || ln -s ../../third_party/$d vpn/third_party/$d; done
if [[ ! -d third_party/iPhoneOS9.3.sdk ]]; then             # headers and stubs for the armv7 iOS 7 app
  [[ -d third_party/theos-sdks/.git ]] || git clone --quiet --depth 1 --filter=blob:none --sparse https://github.com/theos/sdks.git third_party/theos-sdks
  git -C third_party/theos-sdks sparse-checkout set iPhoneOS9.3.sdk
  ln -s theos-sdks/iPhoneOS9.3.sdk third_party/iPhoneOS9.3.sdk
fi
# theos's copy leaves out liblaunch, which its libSystem still names: an empty stub is all the linker needs.
L=third_party/iPhoneOS9.3.sdk/usr/lib/system/liblaunch.tbd
[[ -f $L ]] || printf -- '---\narchs: [ armv7, armv7s, arm64 ]\nplatform: ios\ninstall-name: /usr/lib/system/liblaunch.dylib\n...\n' > $L

say "Bridge key"
if [[ ! -f bridge/.client-key ]]; then
  ( umask 077; openssl rand -hex 12 > bridge/.client-key )
  print "made bridge/.client-key: whoever has it can see and control the virtual iPhone. It goes into the app."
fi

say "Bridge (the Mac side)";            bridge/build.sh
say "Guest add-ons (the virtual iPhone)"; layout/build.sh
say "iPhone 4 app and Cydia package";   ios/build.sh
say "Icon apps for the virtual iPhone";  ios7/build.sh

say "Done"
cat <<'T'
Next:
  1. bridge/run.sh                       starts the virtual iPhone and the bridge (Control-C stops both)
  2. On the iPhone 4, in Cydia, add the source the bridge prints (repo/repo.py) and install i4thin.
  3. While the bridge runs, put the icons into the virtual iPhone (once):
       python3 -I tools/install_ipa.py "$PWD/ios7/ios7.ipa" <vm>
       python3 -I tools/install_ipa.py "$PWD/ios7/video.ipa" <vm>
T
