# VPN (optional)

iOS 7 has no WireGuard, so the i4thin app carries its own: a small userspace WireGuard
([wireguard-lwip](https://github.com/smartalock/wireguard-lwip) on [lwIP](https://savannah.nongnu.org/projects/lwip/)),
used only for the video connection. With "Connect through VPN" on in the app's settings, it
connects to the Mac's address inside your VPN, never by name.

1. Give the Mac and the iPhone 4 each a peer on your WireGuard server. The Mac runs the
   ordinary WireGuard app.
2. Put the phone's profile into `vpn/phone.conf` (see `phone.conf.example`) and the Mac's VPN
   address into `I4_VPN_MAC` in `config.env`.
3. Connect the iPhone 4 by cable once with the app open: the bridge hands it the profile.

`vpn/test/` has a loopback test of the tunnel on the Mac (see the comments in each file).
