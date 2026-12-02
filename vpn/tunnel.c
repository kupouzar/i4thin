// WireGuard inside the app: wireguard-lwip on a private lwIP stack. lwIP has two network
// interfaces: "wire", whose packets leave through an ordinary UDP socket of this phone,
// and "wg", the tunnel itself.
#include <arpa/inet.h>
#include <netdb.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include "lwip/init.h"
#include "lwip/icmp.h"
#include "lwip/inet_chksum.h"
#include "lwip/netif.h"
#include "lwip/pbuf.h"
#include "lwip/raw.h"
#include "lwip/timeouts.h"
#include "lwip/ip.h"
#include "lwip/tcp.h"
#include <fcntl.h>
#include <errno.h>
#include <pthread.h>
#include "lwip/prot/ip4.h"
#include "lwip/prot/udp.h"
#include "wireguardif.h"
#include "wireguard-platform.h"
#include "tunnel.h"

// What wireguard-lwip asks of the platform.
static uint64_t millis(void) { struct timeval t; gettimeofday(&t, NULL); return (uint64_t)t.tv_sec * 1000 + t.tv_usec / 1000; }
u32_t sys_now(void) { return (u32_t)millis(); }
uint32_t wireguard_sys_now() { return (uint32_t)millis(); }
void wireguard_random_bytes(void *bytes, size_t size) { arc4random_buf(bytes, size); }
bool wireguard_is_under_load() { return false; }
void wireguard_tai64n_now(uint8_t *out) {
    struct timeval t; gettimeofday(&t, NULL);
    uint64_t s = 0x400000000000000aULL + (uint64_t)t.tv_sec;
    uint32_t n = t.tv_usec * 1000;
    for (int i = 0; i < 8; i++) out[i] = s >> (56 - 8 * i);
    for (int i = 0; i < 4; i++) out[8 + i] = n >> (24 - 8 * i);
}

typedef struct {
    char key[64], peer[64], preshared[64], address[32], endpoint[128], allowed[256];
    int port, keepalive, listen;
} Conf;
static int parse(const char *text, Conf *c) {
    memset(c, 0, sizeof *c);
    c->keepalive = 25;
    const char *p = text;
    while (*p) {
        char line[512]; size_t n = strcspn(p, "\r\n");
        snprintf(line, sizeof line, "%.*s", (int)n, p);
        p += n; p += strspn(p, "\r\n");
        char *eq = strchr(line, '=');
        if (!eq || line[0] == '#') continue;
        *eq = 0;
        char name[64], value[400];
        if (sscanf(line, " %63s", name) != 1 || sscanf(eq + 1, " %399[^\n]", value) != 1) continue;
        for (size_t l = strlen(value); l && value[l - 1] == ' '; l--) value[l - 1] = 0;
        if (!strcasecmp(name, "PrivateKey")) snprintf(c->key, sizeof c->key, "%s", value);
        else if (!strcasecmp(name, "PublicKey")) snprintf(c->peer, sizeof c->peer, "%s", value);
        else if (!strcasecmp(name, "PresharedKey")) snprintf(c->preshared, sizeof c->preshared, "%s", value);
        else if (!strcasecmp(name, "Address")) snprintf(c->address, sizeof c->address, "%.*s", (int)strcspn(value, "/, "), value);
        else if (!strcasecmp(name, "AllowedIPs")) snprintf(c->allowed, sizeof c->allowed, "%s", value);
        else if (!strcasecmp(name, "PersistentKeepalive")) c->keepalive = atoi(value);
        else if (!strcasecmp(name, "ListenPort")) c->listen = atoi(value);
        else if (!strcasecmp(name, "Endpoint")) {
            char *colon = strrchr(value, ':');
            if (colon) { *colon = 0; c->port = atoi(colon + 1); snprintf(c->endpoint, sizeof c->endpoint, "%s", value); }
        }
    }
    return c->key[0] && c->peer[0] && c->address[0] && c->endpoint[0] && c->port;
}
// The prefix that holds our address and every AllowedIPs range: what goes into the tunnel.
static uint32_t tunnelMask(const Conf *c) {
    uint32_t own = ntohl(inet_addr(c->address)); int bits = 32;
    const char *p = c->allowed;
    while (*p) {
        char range[64]; size_t n = strcspn(p, ",");
        snprintf(range, sizeof range, "%.*s", (int)n, p);
        p += n; p += strspn(p, ", ");
        char *slash = strchr(range, '/'); int len = slash ? atoi(slash + 1) : 32;
        if (slash) *slash = 0;
        const char *r = range + strspn(range, " ");
        if (strchr(r, ':')) continue;
        uint32_t a = ntohl(inet_addr(r));
        if (len < bits) bits = len;
        while (bits > 0 && ((a ^ own) >> (32 - bits))) bits--;
    }
    if (bits < 8) bits = 8;             // never take everything: "wire" must keep the way out
    return 0xffffffffu << (32 - bits);
}

static int sock = -1;
static struct netif wire, wg;
// lwIP hands a finished IP/UDP packet to "wire": send its payload from the phone's socket.
static err_t wireOutput(struct netif *n, struct pbuf *p, const ip4_addr_t *to) {
    static uint8_t buf[2048];
    if (p->tot_len > sizeof buf) return ERR_BUF;
    pbuf_copy_partial(p, buf, p->tot_len, 0);
    struct ip_hdr *ip = (struct ip_hdr *)buf;
    int head = IPH_HL(ip) * 4;
    if (IPH_PROTO(ip) != IP_PROTO_UDP || p->tot_len < head + 8) return ERR_OK;
    struct udp_hdr *udp = (struct udp_hdr *)(buf + head);
    struct sockaddr_in a = {0};
    a.sin_family = AF_INET; a.sin_addr.s_addr = ip->dest.addr; a.sin_port = udp->dest;
    sendto(sock, buf + head + 8, p->tot_len - head - 8, 0, (struct sockaddr *)&a, sizeof a);
    return ERR_OK;
}
static err_t wireInit(struct netif *n) { n->name[0] = 'w'; n->name[1] = 'r'; n->mtu = 1500; n->output = wireOutput; return ERR_OK; }
// A datagram from the socket goes back in with the headers lwIP expects.
static void wireInput(const uint8_t *data, int len, const struct sockaddr_in *from, uint16_t ourPort) {
    struct pbuf *p = pbuf_alloc(PBUF_RAW, 28 + len, PBUF_RAM);
    if (!p) return;
    struct ip_hdr *ip = (struct ip_hdr *)p->payload;
    memset(ip, 0, 28);
    IPH_VHL_SET(ip, 4, 5);
    IPH_LEN_SET(ip, lwip_htons(28 + len));
    IPH_TTL_SET(ip, 64);
    IPH_PROTO_SET(ip, IP_PROTO_UDP);
    ip->src.addr = from->sin_addr.s_addr;
    ip->dest.addr = netif_ip4_addr(&wire)->addr;
    IPH_CHKSUM_SET(ip, inet_chksum(ip, 20));
    struct udp_hdr *udp = (struct udp_hdr *)((uint8_t *)p->payload + 20);
    udp->src = from->sin_port; udp->dest = lwip_htons(ourPort); udp->len = lwip_htons(8 + len); udp->chksum = 0;
    memcpy((uint8_t *)p->payload + 28, data, len);
    if (wire.input(p, &wire) != ERR_OK) pbuf_free(p);
}

static int replies; static double times, worst; static uint64_t sentAt[64];
static u8_t pong(void *arg, struct raw_pcb *pcb, struct pbuf *p, const ip_addr_t *from) {
    uint8_t head[1]; pbuf_copy_partial(p, head, 1, 0);
    int ihl = (head[0] & 15) * 4;
    struct icmp_echo_hdr e;
    if (pbuf_copy_partial(p, &e, sizeof e, ihl) != sizeof e || ICMPH_TYPE(&e) != ICMP_ER || e.id != lwip_htons(0x1417)) return 0;
    int seq = lwip_ntohs(e.seqno) & 63;
    double ms = millis() - sentAt[seq];
    replies++; times += ms; if (ms > worst) worst = ms;
    pbuf_free(p);
    return 1;
}
static void ping(struct raw_pcb *pcb, const ip_addr_t *to, int seq) {
    struct pbuf *p = pbuf_alloc(PBUF_IP, sizeof(struct icmp_echo_hdr) + 32, PBUF_RAM);
    if (!p) return;
    struct icmp_echo_hdr *e = (struct icmp_echo_hdr *)p->payload;
    memset(e, 0, p->len);
    ICMPH_TYPE_SET(e, ICMP_ECHO);
    e->id = lwip_htons(0x1417); e->seqno = lwip_htons(seq);
    e->chksum = inet_chksum(e, p->len);
    sentAt[seq & 63] = millis();
    raw_sendto(pcb, p, to);
    pbuf_free(p);
}
// Moves packets and lwIP's clocks for a while.
static void pump(int ms, uint16_t ourPort) {
    uint64_t end = millis() + ms;
    static uint8_t buf[2048];
    while (millis() < end) {
        fd_set set; FD_ZERO(&set); FD_SET(sock, &set);
        struct timeval t = { 0, 10000 };
        if (select(sock + 1, &set, NULL, NULL, &t) > 0) {
            struct sockaddr_in from; socklen_t n = sizeof from;
            ssize_t r = recvfrom(sock, buf, sizeof buf, 0, (struct sockaddr *)&from, &n);
            if (r > 0) wireInput(buf, (int)r, &from, ourPort);
        }
        sys_check_timeouts();
    }
}

// One tunnel per run of the app. lwIP is single-threaded: whoever holds `owner` runs it.
static pthread_mutex_t owner = PTHREAD_MUTEX_INITIALIZER;
static u8_t peerIndex = WIREGUARDIF_INVALID_INDEX;
static const uint16_t wgPort = 51821;
static const char *setup(const char *text) {
    static int done;
    if (done) return NULL;
    Conf c;
    if (!parse(text, &c)) return "the profile is incomplete";
    struct addrinfo hints = {0}, *found = NULL;
    hints.ai_family = AF_INET; hints.ai_socktype = SOCK_DGRAM;
    if (getaddrinfo(c.endpoint, NULL, &hints, &found) || !found) return "cannot look up the server";
    struct in_addr server = ((struct sockaddr_in *)found->ai_addr)->sin_addr;
    freeaddrinfo(found);
    sock = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in any = {0}; any.sin_family = AF_INET; any.sin_port = htons(c.listen);
    if (sock < 0 || bind(sock, (struct sockaddr *)&any, sizeof any)) return "no socket";
    int big = 512 * 1024;
    setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &big, sizeof big);
    lwip_init();
    ip4_addr_t addr, mask, gw;
    ip4addr_aton("10.255.255.2", &addr); ip4addr_aton("255.255.255.252", &mask); ip4addr_aton("10.255.255.1", &gw);
    netif_add(&wire, &addr, &mask, &gw, NULL, wireInit, ip_input);
    netif_set_default(&wire); netif_set_up(&wire); netif_set_link_up(&wire);
    static char key[64]; snprintf(key, sizeof key, "%s", c.key);
    struct wireguardif_init_data init = {0};
    init.private_key = key; init.listen_port = wgPort;
    ip4_addr_t own, ownMask, none;
    ip4addr_aton(c.address, &own); ownMask.addr = htonl(tunnelMask(&c)); ip4_addr_set_zero(&none);
    if (!netif_add(&wg, &own, &ownMask, &none, &init, wireguardif_init, ip_input)) return "the private key was not accepted";
    wg.mtu = 1364;
    netif_set_up(&wg);
    struct wireguardif_peer peer;
    wireguardif_peer_init(&peer);
    static char peerKey[64]; snprintf(peerKey, sizeof peerKey, "%s", c.peer);
    peer.public_key = peerKey;
    static uint8_t preshared[32];
    if (c.preshared[0]) {
        size_t n = sizeof preshared;
        extern bool wireguard_base64_decode(const char *, uint8_t *, size_t *);
        if (wireguard_base64_decode(c.preshared, preshared, &n) && n == 32) peer.preshared_key = preshared;
    }
    peer.keep_alive = c.keepalive;
    ip4_addr_set_zero(ip_2_ip4(&peer.allowed_ip)); ip4_addr_set_zero(ip_2_ip4(&peer.allowed_mask));    // this stack talks only to the Mac
    ip4_addr_set_u32(ip_2_ip4(&peer.endpoint_ip), server.s_addr);
    peer.endport_port = c.port;
    if (wireguardif_add_peer(&wg, &peer, &peerIndex) != ERR_OK || peerIndex == WIREGUARDIF_INVALID_INDEX) return "the server's public key was not accepted";
    wireguardif_connect(&wg, peerIndex);
    done = 1;
    return NULL;
}
static int up(void) { ip_addr_t at; u16_t p; return wireguardif_peer_is_up(&wg, peerIndex, &at, &p) == ERR_OK; }

static int proxyPort;
int wg_test(const char *text, const char *target, int count, char *out, size_t size) {
    if (proxyPort) { snprintf(out, size, "Tunnel: in use for the connection"); return 0; }
    if (pthread_mutex_trylock(&owner)) { snprintf(out, size, "Tunnel test: already running"); return 0; }
    int result = 0;
    uint64_t began = millis();
    const char *why = setup(text);
    if (why) { snprintf(out, size, "Tunnel test: %s", why); goto out; }
    for (int i = 0; i < 160 && !up(); i++) pump(50, wgPort);
    if (!up()) { snprintf(out, size, "Tunnel test: no answer from the server in 8 s (check that it knows this phone's public key, and its port)"); goto out; }
    double shake = millis() - began;
    ip_addr_t to;
    if (!ipaddr_aton(target, &to)) { snprintf(out, size, "Tunnel test: connected in %.0f ms; no Mac address to ping", shake); goto out; }
    struct raw_pcb *pcb = raw_new(IP_PROTO_ICMP);
    raw_recv(pcb, pong, NULL); raw_bind(pcb, IP_ADDR_ANY);
    replies = 0; times = worst = 0;
    for (int i = 1; i <= count; i++) { ping(pcb, &to, i); pump(400, wgPort); }
    pump(1200, wgPort);
    raw_remove(pcb);
    if (replies) snprintf(out, size, "Tunnel test: connected in %.0f ms; Mac %s answered %d of %d pings, %.0f ms on average, worst %.0f", shake, target, replies, count, times / replies, worst);
    else snprintf(out, size, "Tunnel test: connected to the server in %.0f ms, but %s did not answer (is the Mac's WireGuard on, and may peers reach each other?)", shake, target);
    result = replies;
out:
    pthread_mutex_unlock(&owner);
    return result;
}

// MARK: the connection through the tunnel
// A local door: the app connects to 127.0.0.1 as it would to the Mac, and the bytes are
// carried over a TCP connection inside the tunnel. One connection at a time.
static int door = -1, near_ = -1;                 // listening socket, the app's side
static struct tcp_pcb *far_;                      // the Mac's side
static int farOpen, dial_;
static struct pbuf *waiting; static int waitingAt;       // from the Mac, not yet taken by the app
static ip_addr_t macAddress; static uint16_t macPort;
static void dropBoth(void) {
    if (far_) { tcp_arg(far_, NULL); tcp_recv(far_, NULL); tcp_err(far_, NULL); tcp_sent(far_, NULL); if (tcp_close(far_) != ERR_OK) tcp_abort(far_); far_ = NULL; }
    if (near_ >= 0) { close(near_); near_ = -1; }
    if (waiting) { pbuf_free(waiting); waiting = NULL; }
    farOpen = 0; waitingAt = 0; dial_ = 0;
}
// Gives the app what is waiting; the tunnel's window opens only as the app takes it.
static void deliver(void) {
    while (waiting && near_ >= 0) {
        static uint8_t chunk[4096];
        u16_t n = pbuf_copy_partial(waiting, chunk, sizeof chunk, waitingAt);
        ssize_t w = send(near_, chunk, n, 0);
        if (w <= 0) { if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return; dropBoth(); return; }
        waitingAt += w;
        if (far_) tcp_recved(far_, (u16_t)w);
        if (waitingAt >= waiting->tot_len) { pbuf_free(waiting); waiting = NULL; waitingAt = 0; }
    }
}
static err_t fromMac(void *arg, struct tcp_pcb *pcb, struct pbuf *p, err_t err) {
    if (!p) { dropBoth(); return ERR_ABRT == err ? ERR_ABRT : ERR_OK; }
    if (!waiting) { waiting = p; waitingAt = 0; } else pbuf_cat(waiting, p);
    deliver();
    return ERR_OK;
}
static void macGone(void *arg, err_t err) { far_ = NULL; dropBoth(); }
static err_t macReady(void *arg, struct tcp_pcb *pcb, err_t err) { farOpen = 1; return ERR_OK; }
static void *proxy(void *unused) {
    static uint8_t buf[4096];
    pthread_mutex_lock(&owner);                       // from here on this thread runs the tunnel
    for (;;) {
        fd_set r, w; FD_ZERO(&r); FD_ZERO(&w);
        int top = sock > door ? sock : door;
        FD_SET(sock, &r); FD_SET(door, &r);
        int room = far_ && farOpen ? tcp_sndbuf(far_) : 0;
        if (near_ >= 0 && room > 0) { FD_SET(near_, &r); if (near_ > top) top = near_; }
        if (near_ >= 0 && waiting) { FD_SET(near_, &w); if (near_ > top) top = near_; }
        struct timeval t = { 0, 5000 };
        int ready = select(top + 1, &r, &w, NULL, &t);
        if (ready > 0 && FD_ISSET(sock, &r)) {
            static uint8_t datagram[2048];
            for (int i = 0; i < 64; i++) {
                struct sockaddr_in from; socklen_t n = sizeof from;
                ssize_t got = recvfrom(sock, datagram, sizeof datagram, MSG_DONTWAIT, (struct sockaddr *)&from, &n);
                if (got <= 0) break;
                wireInput(datagram, (int)got, &from, wgPort);
            }
        }
        if (ready > 0 && FD_ISSET(door, &r)) {
            int c = accept(door, NULL, NULL);
            if (c >= 0) {
                dropBoth();
                near_ = c; dial_ = 1;
                fcntl(c, F_SETFL, O_NONBLOCK);
                int one = 1; setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
            }
        }
        if (dial_ && near_ >= 0 && up()) {          // not before the tunnel is up: a lost first packet costs seconds
            dial_ = 0;
            far_ = tcp_new();
            if (far_) {
                tcp_bind_netif(far_, &wg);            // only ever through the tunnel
                tcp_nagle_disable(far_);
                tcp_recv(far_, fromMac); tcp_err(far_, macGone);
                if (tcp_connect(far_, &macAddress, macPort, macReady) != ERR_OK) dropBoth();
            } else dropBoth();
        }
        if (near_ >= 0 && far_ && farOpen && ready > 0 && FD_ISSET(near_, &r)) {
            int take = room < (int)sizeof buf ? room : (int)sizeof buf;
            ssize_t n = recv(near_, buf, take, 0);
            if (n > 0) { if (tcp_write(far_, buf, (u16_t)n, TCP_WRITE_FLAG_COPY) == ERR_OK) tcp_output(far_); else dropBoth(); }
            else if (n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK)) dropBoth();
        }
        if (near_ >= 0 && waiting) deliver();
        sys_check_timeouts();
    }
    return unused;
}
int wg_proxy_start(const char *conf, const char *target, int port, char *why, size_t size) {
    static pthread_mutex_t starting = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&starting);
    if (proxyPort) {                                  // the next connection goes to what is asked for now
        ip_addr_t next;
        int result = proxyPort;
        if (ipaddr_aton(target, &next)) { macAddress = next; macPort = port; }
        else { snprintf(why, size, "VPN: not an IP address: %s", target); result = 0; }
        pthread_mutex_unlock(&starting);
        return result;
    }
    pthread_mutex_lock(&owner);                       // a running test finishes first
    const char *problem = !ipaddr_aton(target, &macAddress) ? "the Mac's VPN address is missing or not an IP address" : setup(conf);
    pthread_mutex_unlock(&owner);
    macPort = port;
    struct sockaddr_in a = {0}; a.sin_family = AF_INET; a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t n = sizeof a;
    if (!problem) {
        door = socket(AF_INET, SOCK_STREAM, 0);
        if (door < 0 || bind(door, (struct sockaddr *)&a, sizeof a) || listen(door, 4) || getsockname(door, (struct sockaddr *)&a, &n)) problem = "no local socket";
    }
    pthread_t t;
    if (!problem && pthread_create(&t, NULL, proxy, NULL)) problem = "no thread";
    if (!problem) { pthread_detach(t); proxyPort = ntohs(a.sin_port); }
    else snprintf(why, size, "VPN: %s", problem);
    int result = problem ? 0 : proxyPort;
    pthread_mutex_unlock(&starting);
    return result;
}
int wg_proxy_up(void) { return proxyPort && up(); }
