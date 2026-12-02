# Sources of the tunnel, relative to vpn/ (sourced by ios/build.sh and the host test).
W=third_party/wireguard-lwip/src; L=third_party/lwip/src
SOURCES=(bench.c tunnel.c $W/wireguard.c $W/wireguardif.c $W/crypto.c $W/crypto/refc/{blake2s,chacha20,chacha20poly1305,poly1305-donna,x25519}.c
  $L/core/{def,inet_chksum,init,ip,mem,memp,netif,pbuf,raw,sys,tcp,tcp_in,tcp_out,timeouts,udp}.c $L/core/ipv4/{icmp,ip4,ip4_addr,ip4_frag}.c)
INCLUDES=(-I. -Iport -I$W -I$L/include)
