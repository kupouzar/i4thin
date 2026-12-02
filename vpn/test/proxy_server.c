// Test peer with a TCP service inside the tunnel: echoes what it gets, then sends 4 MB of a
// known pattern. proxy_server <keys file>
#include "tunnel.c"
#include "lwip/tcp.h"
static size_t sent_, want = 4 << 20;
static void more(struct tcp_pcb *pcb) {
    static uint8_t chunk[1300];
    while (sent_ < want && tcp_sndbuf(pcb) >= sizeof chunk && tcp_sndqueuelen(pcb) < TCP_SND_QUEUELEN - 4) {
        for (size_t i = 0; i < sizeof chunk; i++) chunk[i] = (uint8_t)((sent_ + i) * 7);
        size_t n = want - sent_ < sizeof chunk ? want - sent_ : sizeof chunk;
        if (tcp_write(pcb, chunk, n, TCP_WRITE_FLAG_COPY) != ERR_OK) break;
        sent_ += n;
    }
    tcp_output(pcb);
}
static err_t more_(void *a, struct tcp_pcb *pcb, u16_t n) { more(pcb); return ERR_OK; }
static err_t got(void *a, struct tcp_pcb *pcb, struct pbuf *p, err_t e) {
    if (!p) { tcp_close(pcb); return ERR_OK; }
    uint8_t line[64]; u16_t n = pbuf_copy_partial(p, line, sizeof line, 0);
    tcp_recved(pcb, p->tot_len); pbuf_free(p);
    tcp_write(pcb, line, n, TCP_WRITE_FLAG_COPY);
    more(pcb);
    return ERR_OK;
}
static err_t accepted(void *a, struct tcp_pcb *pcb, err_t e) { tcp_bind_netif(pcb, &wg); sent_ = 0; tcp_recv(pcb, got); tcp_sent(pcb, more_); return ERR_OK; }
int main(int argc, char **argv) {
    FILE *f = fopen(argv[1], "r"); static char key[64], peerKey[64];
    if (!f || fscanf(f, "%63s %63s", key, peerKey) != 2) return 1;
    sock = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in a = {0}; a.sin_family = AF_INET; a.sin_port = htons(51999);
    if (bind(sock, (struct sockaddr *)&a, sizeof a)) return 2;
    lwip_init();
    ip4_addr_t addr, mask, gw, own, ownMask, none;
    ip4addr_aton("10.255.255.2", &addr); ip4addr_aton("255.255.255.252", &mask); ip4addr_aton("10.255.255.1", &gw);
    netif_add(&wire, &addr, &mask, &gw, NULL, wireInit, ip_input); netif_set_default(&wire); netif_set_up(&wire); netif_set_link_up(&wire);
    struct wireguardif_init_data init = {0}; init.private_key = key; init.listen_port = 51999;
    ip4addr_aton("10.9.0.1", &own); ip4addr_aton("255.255.255.0", &ownMask); ip4_addr_set_zero(&none);
    if (!netif_add(&wg, &own, &ownMask, &none, &init, wireguardif_init, ip_input)) return 3;
    wg.mtu = 1364; netif_set_up(&wg); netif_set_link_up(&wg);      // as the answering side it would not by itself
    struct wireguardif_peer peer; wireguardif_peer_init(&peer); peer.public_key = peerKey;
    ip4_addr_set_zero(ip_2_ip4(&peer.allowed_ip)); ip4_addr_set_zero(ip_2_ip4(&peer.allowed_mask));
    u8_t index; if (wireguardif_add_peer(&wg, &peer, &index) != ERR_OK) return 4;
    struct tcp_pcb *l = tcp_new(); tcp_bind(l, IP_ADDR_ANY, 8100); tcp_bind_netif(l, &wg); l = tcp_listen(l); tcp_bind_netif(l, &wg); tcp_accept(l, accepted);
    for (;;) { pump(1000, 51999); }
}
