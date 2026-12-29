/*
A full disk for chosen files of Lake (or of the program SHORT_PROGRAM). A write to a file whose path contains one of the
comma-separated strings of SHORT_WRITE is taken, as into the stream's buffer, but its last byte never reaches the file,
and the next flush or close of the file fails with ENOSPC: glibc reports a buffered write that the disk refused only
then, and the finalizer of a Lean handle ignores the error of its close. The first such write to each file appends
`short PATH` to the file SHORT_LOG. Other programs, other files, and files opened only to read are left alone.
*/
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define SLOTS 256
static struct { FILE *f; int failed; char path[PATH_MAX]; } slots[SLOTS];
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

static int watched(const char *path) {
    const char *list = getenv("SHORT_WRITE"), *program = getenv("SHORT_PROGRAM");
    if (!list || strcmp(program_invocation_short_name, program ? program : "lake")) return 0;
    char buf[4096], *save;
    snprintf(buf, sizeof buf, "%s", list);
    for (char *s = strtok_r(buf, ",", &save); s; s = strtok_r(NULL, ",", &save))
        if (*s && strstr(path, s)) return 1;
    return 0;
}

static int find(FILE *f) {
    for (int i = 0; i < SLOTS; i++)
        if (slots[i].f == f) return i;
    return -1;
}

static void note(const char *path) {
    const char *log = getenv("SHORT_LOG");
    if (!log) return;
    int fd = open(log, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0644);
    if (fd < 0) return;
    dprintf(fd, "short %s\n", path);
    close(fd);
}

FILE *fdopen(int fd, const char *mode) {
    static FILE *(*real)(int, const char *);
    if (!real) real = dlsym(RTLD_NEXT, "fdopen");
    FILE *f = real(fd, mode);
    if (!f || !strpbrk(mode, "wa+")) return f;
    char link[64], path[PATH_MAX];
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    ssize_t n = readlink(link, path, sizeof path - 1);
    if (n <= 0) return f;
    path[n] = 0;
    if (!watched(path)) return f;
    pthread_mutex_lock(&lock);
    int i = find(NULL);
    if (i >= 0) {
        slots[i].f = f;
        slots[i].failed = 0;
        snprintf(slots[i].path, sizeof slots[i].path, "%s", path);
    }
    pthread_mutex_unlock(&lock);
    return f;
}

size_t fwrite(const void *data, size_t size, size_t n, FILE *f) {
    static size_t (*real)(const void *, size_t, size_t, FILE *);
    if (!real) real = dlsym(RTLD_NEXT, "fwrite");
    char path[PATH_MAX] = "";
    pthread_mutex_lock(&lock);
    int i = f ? find(f) : -1;
    if (i >= 0 && size * n > 0) {
        if (!slots[i].failed) snprintf(path, sizeof path, "%s", slots[i].path);
        slots[i].failed = 1;
    }
    pthread_mutex_unlock(&lock);
    if (i < 0 || size * n == 0) return real(data, size, n, f);
    real(data, 1, size * n - 1, f);
    if (*path) note(path);
    return n;
}

int fflush(FILE *f) {
    static int (*real)(FILE *);
    if (!real) real = dlsym(RTLD_NEXT, "fflush");
    int result = real(f);
    if (!f) return result;
    pthread_mutex_lock(&lock);
    int i = find(f), failed = i >= 0 && slots[i].failed;
    pthread_mutex_unlock(&lock);
    if (!failed) return result;
    errno = ENOSPC;
    return EOF;
}

int fclose(FILE *f) {
    static int (*real)(FILE *);
    if (!real) real = dlsym(RTLD_NEXT, "fclose");
    pthread_mutex_lock(&lock);
    int i = find(f), failed = i >= 0 && slots[i].failed;
    if (i >= 0) slots[i].f = NULL;
    pthread_mutex_unlock(&lock);
    int result = real(f);
    if (!failed) return result;
    errno = ENOSPC;
    return EOF;
}
