/* Copyright (c) 2026 Theorem Labs. All rights reserved.
   LINUX-2856: pause a stamp file's writer immediately before it opens the file's lock (`writeStampChanges`,
   Build/StampStore.lean), so that another process can change the file before the writer reads and merges it.
   STAMPS_HOLD names a control file holding `<pid> <stamp file>`, the file as `realpath` gives it. The process whose
   pid that is, at its first `open` of `<stamp file>.lock` while the control file names it, writes `<control>.reached`
   (its pid), waits for `<control>.go` to exist (it exits with status 99 where it does not within 120 s), removes the
   control file, and opens the lock. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

typedef int (*open_fn)(const char *, int, ...);

static open_fn real(const char *name) {
    return (open_fn)dlsym(RTLD_NEXT, name);
}

static int ends_with(const char *s, const char *suffix) {
    size_t n = strlen(s), k = strlen(suffix);
    return n >= k && !strcmp(s + n - k, suffix);
}

/* `path` with its directory as `realpath` gives it, in `out`; 0 where the directory cannot be resolved. */
static int resolve(const char *path, char *out) {
    char dir[PATH_MAX], real_dir[PATH_MAX];
    const char *base = strrchr(path, '/');
    if (!base) {
        if (!getcwd(dir, sizeof dir)) return 0;
        base = path;
    } else {
        size_t n = (size_t)(base - path);
        if (n >= sizeof dir) return 0;
        memcpy(dir, path, n);
        dir[n] = 0;
        if (n == 0) strcpy(dir, "/");
        base++;
    }
    if (!realpath(dir, real_dir)) return 0;
    return snprintf(out, PATH_MAX, "%s/%s", real_dir, base) < PATH_MAX;
}

static void hold(const char *path) {
    const char *ctl = getenv("STAMPS_HOLD");
    if (!ctl || !ends_with(path, ".stamps.lock")) return;
    open_fn open_ = real("open");
    int fd = open_(ctl, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return;
    char text[PATH_MAX + 32];
    ssize_t n = read(fd, text, sizeof text - 1);
    close(fd);
    if (n <= 0) return;
    text[n] = 0;
    long pid;
    char file[PATH_MAX], lock[PATH_MAX + 8], want[PATH_MAX];
    if (sscanf(text, "%ld %4095s", &pid, file) != 2 || pid != (long)getpid()) return;
    snprintf(lock, sizeof lock, "%s.lock", file);
    if (!resolve(path, want) || strcmp(want, lock)) return;
    char reached[PATH_MAX + 16], go[PATH_MAX + 16];
    snprintf(reached, sizeof reached, "%s.reached", ctl);
    snprintf(go, sizeof go, "%s.go", ctl);
    fd = open_(reached, O_CREAT | O_WRONLY | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0) _exit(98);
    char line[32];
    int len = snprintf(line, sizeof line, "%ld\n", pid);
    if (write(fd, line, (size_t)len) != len) _exit(98);
    close(fd);
    struct stat st;
    struct timespec tick = {0, 10000000};
    for (int i = 0; stat(go, &st) != 0; i++) {
        if (i >= 12000) _exit(99);
        nanosleep(&tick, NULL);
    }
    unlink(ctl);
}

static mode_t mode_of(int flags, va_list ap) {
    return (flags & O_CREAT) || (flags & O_TMPFILE) == O_TMPFILE ? (mode_t)va_arg(ap, int) : 0;
}

int open(const char *path, int flags, ...) {
    va_list ap;
    va_start(ap, flags);
    mode_t mode = mode_of(flags, ap);
    va_end(ap);
    hold(path);
    return real("open")(path, flags, mode);
}

int open64(const char *path, int flags, ...) {
    va_list ap;
    va_start(ap, flags);
    mode_t mode = mode_of(flags, ap);
    va_end(ap);
    hold(path);
    return real("open64")(path, flags, mode);
}
