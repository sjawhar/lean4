/* Copyright (c) 2026 Theorem Labs. All rights reserved.
   LINUX-2856: STAMPS_PROBE names a control file containing `<pid> <stamp path> <mode>`.
   Only that process and path are affected. Modes: order records lstat/read ordering; metadata fails one lstat;
   lock refuses the writer's lock open; rename fails one rename. `<control>.hit` acknowledges the selected operation.
   Order delays the first lstat before recording it, allowing an already-scheduled asynchronous read to run first.
   An lstat is any libc call that libuv's uv_fs_lstat may make: Lean's shared library can bind libuv inside itself
   (-Bsymbolic), where only those libc calls can be interposed. A failed one returns -1 with errno EACCES. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

typedef int (*open_fn)(const char *, int, ...);

static open_fn next_open(void) {
    return (open_fn)dlsym(RTLD_NEXT, "open");
}

static int normalized(const char *path, char *out) {
    char dir[PATH_MAX], resolved[PATH_MAX];
    const char *base = strrchr(path, '/');
    if (!base) {
        if (!getcwd(dir, sizeof dir)) return 0;
        base = path;
    } else {
        size_t n = (size_t)(base - path);
        if (n >= sizeof dir) return 0;
        memcpy(dir, path, n);
        dir[n] = 0;
        if (!n) strcpy(dir, "/");
        base++;
    }
    return realpath(dir, resolved) && snprintf(out, PATH_MAX, "%s/%s", resolved, base) < PATH_MAX;
}

static int selected(const char *path, const char *suffix, char *mode) {
    const char *ctl = getenv("STAMPS_PROBE");
    if (!ctl) return 0;
    int fd = next_open()(ctl, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    char text[PATH_MAX + 64];
    ssize_t n = read(fd, text, sizeof text - 1);
    close(fd);
    if (n <= 0) return 0;
    text[n] = 0;
    long pid;
    char file[PATH_MAX], wanted[PATH_MAX + 16], actual[PATH_MAX];
    if (sscanf(text, "%ld %4095s %15s", &pid, file, mode) != 3 || pid != (long)getpid()) return 0;
    snprintf(wanted, sizeof wanted, "%s%s", file, suffix);
    return normalized(path, actual) && !strcmp(actual, wanted);
}

static int mark(const char *suffix, const char *text, int exclusive) {
    char file[PATH_MAX + 16];
    snprintf(file, sizeof file, "%s%s", getenv("STAMPS_PROBE"), suffix);
    int fd = next_open()(file, O_CREAT | O_WRONLY | O_CLOEXEC | (exclusive ? O_EXCL : O_APPEND), 0600);
    if (fd < 0) return 0;
    size_t n = strlen(text);
    if (write(fd, text, n) != (ssize_t)n) _exit(98);
    close(fd);
    return 1;
}

#define NEXT(name) ((__typeof__(&name))dlsym(RTLD_NEXT, #name))

/* An lstat of `path`, relative to `dirfd`, as the control selects it: 1 where it must fail (`metadata`). */
static int lstat_fails(int dirfd, const char *path) {
    char at[PATH_MAX + 32], mode[16];
    int saved = errno;
    if (!path || !*path) return 0;
    if (dirfd != AT_FDCWD && path[0] != '/') {
        if (snprintf(at, sizeof at, "/proc/self/fd/%d/%s", dirfd, path) >= (int)sizeof at) return 0;
        path = at;
    }
    int match = selected(path, "", mode);
    if (match && !strcmp(mode, "order")) {
        if (mark(".stat", "stat\n", 1)) usleep(500000);
        mark(".events", "stat\n", 0);
        mark(".hit", "order\n", 1);
    }
    if (match && !strcmp(mode, "metadata") && mark(".hit", "metadata\n", 1)) {
        errno = EACCES;
        return 1;
    }
    errno = saved;
    return 0;
}

/* As glibc's and musl's do, this reads six arguments whatever the call takes, and forwards them all. */
long syscall(long number, ...) {
    long a[6];
    va_list ap;
    va_start(ap, number);
    for (int i = 0; i < 6; i++) a[i] = va_arg(ap, long);
    va_end(ap);
#ifdef SYS_statx
    if (number == SYS_statx && ((int)a[2] & AT_SYMLINK_NOFOLLOW) && lstat_fails((int)a[0], (const char *)a[1]))
        return -1;
#endif
#ifdef SYS_newfstatat
    if (number == SYS_newfstatat && ((int)a[3] & AT_SYMLINK_NOFOLLOW) && lstat_fails((int)a[0], (const char *)a[1]))
        return -1;
#endif
    return NEXT(syscall)(number, a[0], a[1], a[2], a[3], a[4], a[5]);
}

int lstat(const char *path, struct stat *buf) {
    return lstat_fails(AT_FDCWD, path) ? -1 : NEXT(lstat)(path, buf);
}

int fstatat(int dirfd, const char *path, struct stat *buf, int flags) {
    if ((flags & AT_SYMLINK_NOFOLLOW) && lstat_fails(dirfd, path)) return -1;
    return NEXT(fstatat)(dirfd, path, buf, flags);
}

#ifdef STATX_TYPE
int statx(int dirfd, const char *path, int flags, unsigned int mask, struct statx *buf) {
    if ((flags & AT_SYMLINK_NOFOLLOW) && lstat_fails(dirfd, path)) return -1;
    return NEXT(statx)(dirfd, path, flags, mask, buf);
}
#endif

#ifdef __GLIBC__
int __lxstat(int ver, const char *path, struct stat *buf);
int __lxstat64(int ver, const char *path, struct stat64 *buf);
int __fxstatat(int ver, int dirfd, const char *path, struct stat *buf, int flags);
int __fxstatat64(int ver, int dirfd, const char *path, struct stat64 *buf, int flags);

int lstat64(const char *path, struct stat64 *buf) {
    return lstat_fails(AT_FDCWD, path) ? -1 : NEXT(lstat64)(path, buf);
}

int fstatat64(int dirfd, const char *path, struct stat64 *buf, int flags) {
    if ((flags & AT_SYMLINK_NOFOLLOW) && lstat_fails(dirfd, path)) return -1;
    return NEXT(fstatat64)(dirfd, path, buf, flags);
}

int __lxstat(int ver, const char *path, struct stat *buf) {
    return lstat_fails(AT_FDCWD, path) ? -1 : NEXT(__lxstat)(ver, path, buf);
}

int __lxstat64(int ver, const char *path, struct stat64 *buf) {
    return lstat_fails(AT_FDCWD, path) ? -1 : NEXT(__lxstat64)(ver, path, buf);
}

int __fxstatat(int ver, int dirfd, const char *path, struct stat *buf, int flags) {
    if ((flags & AT_SYMLINK_NOFOLLOW) && lstat_fails(dirfd, path)) return -1;
    return NEXT(__fxstatat)(ver, dirfd, path, buf, flags);
}

int __fxstatat64(int ver, int dirfd, const char *path, struct stat64 *buf, int flags) {
    if ((flags & AT_SYMLINK_NOFOLLOW) && lstat_fails(dirfd, path)) return -1;
    return NEXT(__fxstatat64)(ver, dirfd, path, buf, flags);
}
#endif

static int before_open(const char *path) {
    char mode[16];
    if (selected(path, "", mode) && !strcmp(mode, "order")) mark(".events", "read\n", 0);
    if (selected(path, ".lock", mode) && !strcmp(mode, "lock")) {
        mark(".hit", "lock\n", 1);
        errno = EACCES;
        return 1;
    }
    return 0;
}

int open(const char *path, int flags, ...) {
    va_list ap;
    va_start(ap, flags);
    mode_t mode = (flags & O_CREAT) || (flags & O_TMPFILE) == O_TMPFILE ? (mode_t)va_arg(ap, int) : 0;
    va_end(ap);
    if (before_open(path)) return -1;
    return next_open()(path, flags, mode);
}

int open64(const char *path, int flags, ...) {
    va_list ap;
    va_start(ap, flags);
    mode_t mode = (flags & O_CREAT) || (flags & O_TMPFILE) == O_TMPFILE ? (mode_t)va_arg(ap, int) : 0;
    va_end(ap);
    if (before_open(path)) return -1;
    return ((open_fn)dlsym(RTLD_NEXT, "open64"))(path, flags, mode);
}

int rename(const char *from, const char *to) {
    char mode[16];
    if (selected(to, "", mode) && !strcmp(mode, "rename") && mark(".hit", "rename\n", 1)) {
        errno = EIO;
        return -1;
    }
    return ((int (*)(const char *, const char *))dlsym(RTLD_NEXT, "rename"))(from, to);
}
