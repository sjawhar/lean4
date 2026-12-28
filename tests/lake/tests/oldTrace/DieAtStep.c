/*
Ends Lake just before its DIE_AT_STEP-th change to a file whose path contains DIE_IN. Each removal, rename, link and
opening to write is a change. The processes that Lake starts inherit the library and are left alone.
*/
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void step(const char *path) {
    static int steps;
    const char *in = getenv("DIE_IN"), *at = getenv("DIE_AT_STEP");
    if (!in || !at || strcmp(program_invocation_short_name, "lake") || !strstr(path, in)) return;
    if (__atomic_add_fetch(&steps, 1, __ATOMIC_SEQ_CST) != atoi(at)) return;
    dprintf(2, "ended before the change of %s\n", path);
    kill(getpid(), SIGKILL);
}

#define REAL(result, name, ...) \
    static result (*real)(__VA_ARGS__); \
    if (!real) real = dlsym(RTLD_NEXT, #name)

#define OPEN(name) \
    int name(const char *path, int flags, ...) { \
        REAL(int, name, const char *, int, ...); \
        va_list rest; \
        va_start(rest, flags); \
        int mode = va_arg(rest, int); \
        va_end(rest); \
        if (flags & (O_WRONLY | O_RDWR)) step(path); \
        return real(path, flags, mode); \
    }
OPEN(open)
OPEN(open64)

int unlink(const char *path) { REAL(int, unlink, const char *); step(path); return real(path); }
int remove(const char *path) { REAL(int, remove, const char *); step(path); return real(path); }
int rename(const char *from, const char *to) { REAL(int, rename, const char *, const char *); step(to); return real(from, to); }
int link(const char *from, const char *to) { REAL(int, link, const char *, const char *); step(to); return real(from, to); }
