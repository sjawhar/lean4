/*
Appends to the file LINK_LOG a line for each hard link that Lake (or the program LINK_PROGRAM) makes from a path that
contains LINK_FROM: `ok FROM` if it succeeded, `ENOENT FROM` if no file had the name, and `errno N FROM` for another
error. The processes that Lake starts inherit the library and are left alone.
*/
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void note(const char *from, int result, int err) {
    const char *in = getenv("LINK_FROM"), *log = getenv("LINK_LOG"), *program = getenv("LINK_PROGRAM");
    if (!program) program = "lake";
    if (!in || !log || strcmp(program_invocation_short_name, program) || !strstr(from, in)) return;
    int fd = open(log, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0644);
    if (fd < 0) return;
    if (result == 0) dprintf(fd, "ok %s\n", from);
    else if (err == ENOENT) dprintf(fd, "ENOENT %s\n", from);
    else dprintf(fd, "errno %d %s\n", err, from);
    close(fd);
}

int link(const char *from, const char *to) {
    static int (*real)(const char *, const char *);
    if (!real) real = dlsym(RTLD_NEXT, "link");
    int result = real(from, to), err = errno;
    note(from, result, err);
    errno = err;
    return result;
}

int linkat(int fromdir, const char *from, int todir, const char *to, int flags) {
    static int (*real)(int, const char *, int, const char *, int);
    if (!real) real = dlsym(RTLD_NEXT, "linkat");
    int result = real(fromdir, from, todir, to, flags), err = errno;
    note(from, result, err);
    errno = err;
    return result;
}
