// How fast this phone can do WireGuard's work: ChaCha20-Poly1305 on packet-sized pieces,
// and the Curve25519 operation of a handshake. Uses wireguard-lwip's plain C routines.
#include <stdio.h>
#include <string.h>
#include <sys/time.h>
#include "crypto.h"
static double now(void) { struct timeval t; gettimeofday(&t, NULL); return t.tv_sec + t.tv_usec / 1e6; }
void wg_bench(char *out, size_t size) {
    static uint8_t plain[1420], sealed[1420 + 16], key[32] = { 1, 2, 3 };
    const int packets = 2000;                       // 2.8 MB each way
    double t = now();
    for (int i = 0; i < packets; i++) wireguard_aead_encrypt(sealed, plain, sizeof plain, NULL, 0, i, key);
    double seal = now() - t;
    t = now();
    int bad = 0;
    for (int i = 0; i < packets; i++) bad += !wireguard_aead_decrypt(plain, sealed, sizeof sealed, NULL, 0, packets - 1, key);
    double open = now() - t;
    uint8_t secret[32] = { 5 }, point[32] = { 9 }, result[32];
    t = now();
    for (int i = 0; i < 10; i++) { secret[1] = i; wireguard_x25519(result, secret, point); }
    double shake = (now() - t) / 10;
    double mbit = packets * 1420 * 8 / 1e6;
    snprintf(out, size, "WireGuard on this phone: decrypt %.0f Mbit/s, encrypt %.0f Mbit/s, key exchange %.0f ms%s",
             mbit / open, mbit / seal, shake * 1000, bad ? " (CHECK FAILED)" : "");
}
