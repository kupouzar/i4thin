#include <stddef.h>
// Connects with a standard WireGuard .conf and pings `target` through the tunnel `count`
// times. Blocks; writes one line saying how it went. Returns the number of replies.
int wg_test(const char *conf, const char *target, int count, char *out, size_t size);
// Starts carrying a local port to target:port through the tunnel (once; later calls return the
// same). Returns the port on 127.0.0.1, or 0 with the reason in `why`.
int wg_proxy_start(const char *conf, const char *target, int port, char *why, size_t size);
int wg_proxy_up(void);                    // the VPN server has answered
