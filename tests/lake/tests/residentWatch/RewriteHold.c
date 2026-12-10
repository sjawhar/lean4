/* Copyright (c) 2026 Theorem Labs. All rights reserved.
   LINUX-2856: pause a record rewrite immediately before rename, while its flock remains held.
   WATCH_REWRITE names the record; WATCH_REWRITE_READY receives the temporary path; WATCH_REWRITE_GATE is a FIFO.
   WATCH_PUSH_ENTRY/WATCH_PUSH_LINKED mark the push's successful return link, before its record flush. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void mark(const char *file, const char *text) {
    if (!file) return;
    int fd = open(file, O_CREAT | O_WRONLY | O_TRUNC, 0600);
    if (fd < 0) _exit(98);
    if (write(fd, text, strlen(text)) < 0) _exit(98);
    close(fd);
}

static void pause_rewrite(const char *from, const char *to) {
    const char *record = getenv("WATCH_REWRITE"), *gate = getenv("WATCH_REWRITE_GATE");
    static int paused;
    if (paused || !record || !gate || strcmp(to, record)) return;
    paused = 1;
    int fd = open(gate, O_RDWR);
    if (fd < 0) _exit(98);
    mark(getenv("WATCH_REWRITE_READY"), from);
    struct pollfd p = {fd, POLLIN, 0};
    if (poll(&p, 1, 120000) != 1) _exit(99);
    char c;
    if (read(fd, &c, 1) != 1) _exit(98);
    close(fd);
}

int rename(const char *from, const char *to) {
    pause_rewrite(from, to);
    return ((int (*)(const char *, const char *))dlsym(RTLD_NEXT, "rename"))(from, to);
}

static void linked(const char *from, const char *to, int result) {
    const char *entry = getenv("WATCH_PUSH_ENTRY");
    if (!result && entry && !strcmp(to, entry) && strstr(from, "/quarantine/"))
        mark(getenv("WATCH_PUSH_LINKED"), "linked\n");
}

int link(const char *from, const char *to) {
    int result = ((int (*)(const char *, const char *))dlsym(RTLD_NEXT, "link"))(from, to);
    linked(from, to, result);
    return result;
}

int uv_fs_link(void *loop, void *req, const char *from, const char *to, void *cb) {
    int result = ((int (*)(void *, void *, const char *, const char *, void *))dlsym(RTLD_NEXT, "uv_fs_link"))(
        loop, req, from, to, cb);
    if (!cb) linked(from, to, result);
    return result;
}
