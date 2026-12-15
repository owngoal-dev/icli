#include <stdio.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc != 2) return 64;
    FILE *out = fopen(argv[1], "w");
    if (!out || fprintf(out, "%d %d\n", ICLI_DAEMON_VERSION, getpid()) < 0 || fclose(out) != 0) return 1;
    for (;;) pause();
}
