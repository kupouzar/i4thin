// Test peer for the tunnel: the same code, waiting for the other side. It answers pings by itself.
// server <file with "private-key peer-public-key">
#include "tunnel.c"
int main(int argc, char **argv) {
    FILE *f = fopen(argv[1], "r");
    static char key[64], peerKey[64];
    if (!f || fscanf(f, "%63s %63s", key, peerKey) != 2) return 1;
    sock = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in a = {0};
    a.sin_family = AF_INET; a.sin_port = htons(51999);
    if (bind(sock, (struct sockaddr *)&a, sizeof a)) return 2;
    lwip_init();
    ip4_addr_t addr, mask, gw, own, ownMask, none;
    ip4addr_aton("10.255.255.2", &addr); ip4addr_aton("255.255.255.252", &mask); ip4addr_aton("10.255.255.1", &gw);
    netif_add(&wire, &addr, &mask, &gw, NULL, wireInit, ip_input);
    netif_set_default(&wire); netif_set_up(&wire); netif_set_link_up(&wire);
    struct wireguardif_init_data init = {0};
    init.private_key = key; init.listen_port = 51999;
    ip4addr_aton("10.9.0.1", &own); ip4addr_aton("255.255.255.0", &ownMask); ip4_addr_set_zero(&none);
    if (!netif_add(&wg, &own, &ownMask, &none, &init, wireguardif_init, ip_input)) return 3;
    netif_set_up(&wg);
    struct wireguardif_peer peer;
    wireguardif_peer_init(&peer);
    peer.public_key = peerKey;
    ip4_addr_set_zero(ip_2_ip4(&peer.allowed_ip)); ip4_addr_set_zero(ip_2_ip4(&peer.allowed_mask));
    u8_t index;
    if (wireguardif_add_peer(&wg, &peer, &index) != ERR_OK) return 4;
    pump(15000, 51999);
    return 0;
}
