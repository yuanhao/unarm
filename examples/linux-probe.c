// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Yuanhao Li
// Exercise Linux calls that libc can issue for ordinary static file readers.
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

#define CHECK(condition) do { if (!(condition)) return __LINE__; } while (0)
int main(int argc, char **argv) {
    if (argc == 1) {
        printf("%s\n", getenv("HOME") ? getenv("HOME") : "unset");
        return 0;
    }
    if (!strcmp(argv[1], "clock")) {
        struct timespec ts;
        CHECK(clock_gettime(CLOCK_MONOTONIC, &ts) == 0);
        printf("%ld %ld\n", (long)ts.tv_sec, ts.tv_nsec);
        return 0;
    }
    if (!strcmp(argv[1], "pages")) {
        unsigned char *p = mmap(NULL, 12288, PROT_READ | PROT_WRITE,
                                MAP_ANONYMOUS | MAP_PRIVATE, -1, 0);
        CHECK(p != MAP_FAILED);
        p[4095] = 42;
        CHECK(mprotect(p + 8192, 4096, PROT_NONE) == 0);
        printf("%p\n", p);
        return 0;
    }
    char buf[32] = {0};
    struct stat s;
    CHECK(getcwd(buf, sizeof buf) && !strcmp(buf, "/"));
    CHECK(access("/dir/file", R_OK) == 0);
    CHECK(access("/dir/file", W_OK) == -1 && errno == EACCES);
    CHECK(stat("/dir/file", &s) == 0 && S_ISREG(s.st_mode) && s.st_size == 6);
    CHECK(open("/dir/file", O_WRONLY | O_TRUNC) == -1 && errno == EROFS);
    CHECK(open("/etc/passwd", O_RDONLY) == -1 && errno == ENOENT);
    CHECK(open("../dir/file", O_RDONLY) == -1 && errno == ENOENT);
    int fd = open("/dir/file", O_RDONLY);
    int other = openat(AT_FDCWD, "./dir/file", O_RDONLY | O_CLOEXEC);
    CHECK(fd >= 3 && other >= 3 && fd != other);
    struct stat t;
    CHECK(fstat(fd, &t) == 0 && t.st_ino == s.st_ino && t.st_size == 6);
    CHECK(lseek(fd, -1, SEEK_SET) == -1 && errno == EINVAL);
    CHECK(lseek(fd, -3, SEEK_END) == 3);
    CHECK(pread(fd, buf, 2, 1) == 2 && !memcmp(buf, "bc", 2));
    CHECK(lseek(fd, 0, SEEK_CUR) == 3);
    CHECK(read(fd, buf, sizeof buf) == 3 && !memcmp(buf, "def", 3));
    CHECK(read(fd, buf, 1) == 0);
    CHECK(write(fd, buf, 1) == -1 && errno == EBADF);
    CHECK(close(fd) == 0);
    CHECK(read(fd, buf, 1) == -1 && errno == EBADF);
    CHECK(close(fd) == -1 && errno == EBADF);
    void *readonly = mmap(NULL, 4096, PROT_READ, MAP_ANONYMOUS | MAP_PRIVATE, -1, 0);
    CHECK(readonly != MAP_FAILED);
    CHECK(read(other, readonly, 1) == -1 && errno == EFAULT);
    struct iovec vec[] = {{buf, 2}, {buf+2, 8}};
    CHECK(readv(other, vec, 2) == 6 && !memcmp(buf, "abcdef", 6));
    CHECK(close(other) == 0);
    CHECK(lseek(0, 0, SEEK_SET) == -1 && errno == ESPIPE);
    CHECK(readv(0, vec, 2) == 5 && !memcmp(buf, "input", 5));
    CHECK(read(0, buf, sizeof buf) == 0);
    CHECK(close(0) == 0);
    CHECK(read(0, buf, 1) == -1 && errno == EBADF);
    puts("ok");
    return 0;
}
