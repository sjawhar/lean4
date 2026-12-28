/* Logs each open of a `.hash` file that truncates it, and whether the file already had contents. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

static void note(const char *path, int flags) {
    const char *log = getenv("OPEN_LOG");
    size_t length = strlen(path);
    if (!log || !(flags & O_TRUNC) || length < 5 || strcmp(path + length - 5, ".hash")) return;
    struct stat status;
    int existed = stat(path, &status) == 0 && status.st_size > 0;
    FILE *stream = fopen(log, "a");
    if (!stream) return;
    fprintf(stream, "%s %s\n", existed ? "rewrite" : "create", path);
    fclose(stream);
}

#define OPEN(name) \
    int name(const char *path, int flags, ...) { \
        static int (*real)(const char *, int, ...); \
        if (!real) real = dlsym(RTLD_NEXT, #name); \
        va_list rest; \
        va_start(rest, flags); \
        int mode = va_arg(rest, int); \
        va_end(rest); \
        note(path, flags); \
        return real(path, flags, mode); \
    }
OPEN(open)
OPEN(open64)
