// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Prepend a virtual header file to a byte stream, preserving binary input.
#include <stdio.h>
#include <stdlib.h>

static int copy(FILE *input) {
    unsigned char buf[4096];
    size_t n;
    while ((n = fread(buf, 1, sizeof buf, input)))
        if (fwrite(buf, 1, n, stdout) != n) return 1;
    return ferror(input) != 0;
}

int main(int argc, char **argv) {
    if (argc != 2) {
        fputs("usage: filter HEADER\n", stderr);
        return 2;
    }
    FILE *header = fopen(argv[1], "rb");
    if (!header) {
        perror(argv[1]);
        return 1;
    }
    const char *label = getenv("LABEL");
    if (label) printf("%s\n", label);
    if (copy(header) || fclose(header)) return 1;
    return copy(stdin) || fflush(stdout);
}
