// Goes through the app's proxy to proxy_server and checks what comes back.
#include <arpa/inet.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include "tunnel.h"
static double now(void) { struct timeval t; gettimeofday(&t, NULL); return t.tv_sec + t.tv_usec / 1e6; }
int main(int argc, char **argv) {
    static char conf[4096]; FILE *f = fopen(argv[1], "r"); if (!f) return 2; fread(conf, 1, sizeof conf - 1, f);
    char why[200] = "";
    int port = wg_proxy_start(conf, "10.9.0.1", 8100, why, sizeof why);
    if (!port) { puts(why); return 1; }
    for (int round = 1; round <= 2; round++) {                 // twice: reconnecting must work
        int s = socket(AF_INET, SOCK_STREAM, 0);
        struct sockaddr_in a = {0}; a.sin_family = AF_INET; a.sin_port = htons(port); a.sin_addr.s_addr = inet_addr("127.0.0.1");
        struct timeval tv = { 10, 0 }; setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
        if (connect(s, (struct sockaddr *)&a, sizeof a)) { puts("no local connect"); return 1; }
        double t = now();
        send(s, "hello", 5, 0);
        static unsigned char buf[8192]; size_t total = 0, bad = 0, want = 4 << 20; char echo[6] = {0}; size_t e = 0;
        while (total < want) {
            ssize_t n = recv(s, buf, sizeof buf, 0);
            if (n <= 0) break;
            ssize_t i = 0;
            while (e < 5 && i < n) echo[e++] = buf[i++];
            for (; i < n; i++, total++) bad += buf[i] != (unsigned char)(total * 7);
        }
        printf("round %d: echo %s, %zu of %zu bytes, %zu wrong, %.0f Mbit/s\n", round, echo, total, want, bad, total * 8 / 1e6 / (now() - t));
        close(s);
        if (total != want || bad) return 1;
    }
    return 0;
}
