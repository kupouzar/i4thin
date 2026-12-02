# i4thin

Modern iOS on an iPhone 4. The Mac runs iOS 26 in a virtual iPhone (made with
[vphone](https://github.com/Lakr233/vphone-cli)) at the iPhone 4's own 640 x 960, and a
jailbroken iPhone 4 on iOS 7 shows it and works it like a phone of its own: touch, Home and
volume buttons, ring/silent switch, sound and microphone, camera with flash, flashlight,
vibration, GPS, compass, motion, proximity and light sensors, battery, Wi-Fi bars, brightness.
Video is H.264 at up to 60 frames a second over the cable, Wi-Fi, or a built-in WireGuard VPN.

This is a personal hobby project, not affiliated with Apple or with vphone.

## What you need

- An Apple silicon Mac with the Command Line Tools (`xcode-select --install`), git and python3.
  Xcode is not needed.
- [vphone-launchpad](https://github.com/Lakr233/vphone-cli) installed, with its host setup done
  (it asks you to change some security settings in Recovery; follow its own instructions).
  Built and tested with version 2.19.0.
- Apple's restore images, which you download yourself and must not redistribute:
  the iPhone14,6 (iPhone SE, 3rd generation) iOS 26.6.2 restore IPSW and cloudOS 26.4
  (23E5207q), as vphone's documentation describes.
  Why two: Apple ships no image for a virtual iPhone. cloudOS is the system of Apple's
  Private Cloud Compute servers, and its image happens to contain firmware for Apple's own
  virtual research machines: the boot chain, the device tree, the kernel and the Secure
  Enclave firmware. vphone joins those to the ordinary iPhone image (apps, frameworks,
  SpringBoard) to make an iPhone that boots under macOS's virtualization. Apple serves the
  cloudOS image from its own update servers for Private Cloud Compute security research;
  vphone's firmware documentation (`Documents/*/firmware/` in its repository) lists where to
  get the images.
- An iPhone 4 on iOS 7.1.2, jailbroken, with Cydia (and MobileSubstrate, which Cydia brings).
- Optional: libimobiledevice (`brew install libimobiledevice`) for the USB cable, and a
  WireGuard server for use away from home (see `vpn/README.md`).

## Build

```sh
cp config.example.env config.env        # look through it; the defaults work at home
./setup-vm.sh /path/to/iPhone14,6_26.6.2_23G90_Restore.ipsw /path/to/cloudOS_26.4_23E5207q.ipsw
./build-all.sh
bridge/run.sh
```

`setup-vm.sh` makes the virtual iPhone (`i4`) and a copy for experiments (`i4-dev`).
`build-all.sh` fetches the open source parts it needs into `third_party/` (vphone's guest
component sources, lwIP, wireguard-lwip and the iPhoneOS 9.3 SDK from theos), then builds:

| Folder | What it is |
|---|---|
| `bridge/` | The Mac side: pulls the picture from the virtual iPhone, encodes it for the iPhone 4, carries sound, input and sensors. `run.sh` starts the VM, the bridge, the Cydia source and V Store. |
| `layout/` | Add-ons inside the virtual iPhone (SpringBoard and apps): 640 x 960 home screen, haptics, ringer, brightness, battery, flashlight, sensors, camera, microphone, status bar, Wi-Fi bars. Put in by `layout/apply.py` at every start. |
| `ios/` | The iPhone 4 app (armv7, iOS 7) and its SpringBoard add-on, packaged as `i4thin.deb`. |
| `ios7/` | Two icons for the virtual iPhone: "iOS 7" leaves the app, "Video" opens its video settings. |
| `repo/` | A Cydia source on the Mac, so the iPhone 4 updates i4thin over Wi-Fi. |
| `store/` | V Store, a web page for the virtual iPhone that installs unencrypted IPAs from `store/apps/` and AltStore-style sources. |
| `vpn/` | The userspace WireGuard tunnel the app uses. |
| `tools/` | `hc.py` talks to a VM's control socket; `install_ipa.py` installs an IPA; `bench.sh` measures frame rate. |

## On the iPhone 4

The app has to live in `/Applications` (outside the sandbox) to reach the hardware video
decoder, so it comes as a Cydia package. When `bridge/run.sh` starts, the Cydia source prints
its address (`http://<your Mac>.local:8107/<word>/`); add it in Cydia and install i4thin.
Later builds arrive as Cydia updates.

The first connection should be over the USB cable: the bridge then hands over the VPN profile,
if there is one. Volume Down while there is no picture (or within 5 seconds of opening) opens
the app's settings: address, VPN, Wi-Fi networks, video settings, Exit.

## Good to know

- The bridge key (`bridge/.client-key`) is built into the app: whoever has it can see and
  control the virtual iPhone. Keep the bridge on your home network or the VPN; never forward
  its ports to the internet.
- App Store apps are encrypted and do not run in the virtual iPhone. V Store installs only
  unencrypted IPAs; `store/appstore.py` can download your own App Store purchases with
  [ipatool](https://github.com/majd/ipatool), but they stay encrypted and are not installable.
  Decrypting them is not part of this project.
- vphone restores its own guest libraries whenever a VM connects, so `run.sh` puts the add-ons
  back on every start.
- Experiments belong in `i4-dev`. It shares the VM network with `i4`, so build the add-ons with
  test ports when you use it, or its vibrations and camera reach your phone:
  `I4_FLAGS="-DI4_PORT=8112 -DI4_CAMERA_PORT=8116" I4_MIC_FLAGS=-DI4_MIC_PORT=8113 layout/build.sh`,
  then rebuild without them before your next `run.sh`.

## Licence

MIT (see `LICENSE`). Fetched at build time and under their own licences: vphone (MIT),
lwIP (BSD), wireguard-lwip (BSD), the iPhoneOS SDK stubs from theos. Apple's restore images
and SDKs are Apple's.
