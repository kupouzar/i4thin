// Runs the app's tunnel test against test/server.c: client <profile.conf>
#include <stdio.h>
#include "tunnel.h"
int main(int argc, char **argv) {
    static char conf[4096];
    FILE *f = fopen(argv[1], "r");
    if (!f) return 2;
    fread(conf, 1, sizeof conf - 1, f);
    char out[300];
    int n = wg_test(conf, "10.9.0.1", 5, out, sizeof out);
    puts(out);
    return n ? 0 : 1;
}
