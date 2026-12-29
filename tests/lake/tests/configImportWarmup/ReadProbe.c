#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <dirent.h>
#include <unistd.h>

enum { FILES = 7, SPECIAL = 6 };
static const char *paths[FILES], *replacement;
static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static pthread_once_t resolved = PTHREAD_ONCE_INIT;
static size_t (*real_fread)(void *, size_t, size_t, FILE *);
static ssize_t (*real_read)(int, void *, size_t);
static int (*real_open)(const char *, int, ...);
static int (*real_clock)(clockid_t, struct timespec *);
static _Thread_local unsigned in_fread, read_since_clock;
static _Thread_local struct timespec last_clock;
static unsigned active[FILES], gate_open, armed;
static time_t read_seconds;
static struct {
    uint64_t calls[FILES], bytes[FILES], before_import_bytes[FILES];
    uint64_t max_request, peak, normal_reads, late_reads, artifact_reads;
    unsigned overlap, gate_timeout, normal_started, active_at_import;
    unsigned extra_fds_at_import, replaced, special_opens;
} observed;

__attribute__((constructor)) static void setup(void) {
    static const char *names[FILES] = {
        "STARTUP_PROBE_A", "STARTUP_PROBE_B", "STARTUP_PROBE_C",
        "STARTUP_PROBE_D", "STARTUP_PROBE_E", "STARTUP_PROBE_FALLBACK", "STARTUP_PROBE_SPECIAL"
    };
    for (unsigned i = 0; i < FILES; ++i) paths[i] = getenv(names[i]);
    replacement = getenv("STARTUP_PROBE_REPLACEMENT");
    gate_open = !getenv("STARTUP_PROBE_GATE");
    const char *source = getenv("STARTUP_PROBE_READS_FROM");
    if (source && strcmp(source, "device") && strcmp(source, "memory")) abort();
    read_seconds = source && !strcmp(source, "device");
    const char *expected = getenv("STARTUP_PROBE_EXE");
    char executable[PATH_MAX];
    ssize_t n = readlink("/proc/self/exe", executable, sizeof(executable) - 1);
    if (n >= 0) executable[n] = '\0';
    armed = getenv("STARTUP_PROBE_LOG") && expected && n >= 0 && !strcmp(expected, executable);
}

static void resolve(void) {
    real_fread = dlsym(RTLD_NEXT, "fread");
    real_read = dlsym(RTLD_NEXT, "read");
    real_open = dlsym(RTLD_NEXT, "open");
    real_clock = dlsym(RTLD_NEXT, "clock_gettime");
    if (!real_fread || !real_read || !real_open || !real_clock) abort();
}

/*
 * Lake times the first read of each artifact. The first clock value after a read on the same
 * thread is therefore the test's to choose: no case depends on this machine's disk or load.
 */
int clock_gettime(clockid_t id, struct timespec *now) {
    pthread_once(&resolved, resolve);
    if (!armed || id != CLOCK_MONOTONIC) return real_clock(id, now);
    if (read_since_clock) {
        *now = last_clock;
        now->tv_sec += read_seconds;
    } else if (real_clock(id, now)) return -1;
    read_since_clock = 0;
    last_clock = *now;
    return 0;
}

static int any_artifact(int fd) {
    char link[64], path[PATH_MAX];
    snprintf(link, sizeof(link), "/proc/self/fd/%d", fd);
    ssize_t n = readlink(link, path, sizeof(path) - 1);
    if (n < 0) return 0;
    path[n] = '\0';
    static const char *suffixes[] = {".olean", ".olean.server", ".olean.private", ".ir.sig", ".ir"};
    for (unsigned i = 0; i < sizeof(suffixes) / sizeof(*suffixes); ++i) {
        size_t length = strlen(suffixes[i]);
        if ((size_t)n > length && !strcmp(path + n - length, suffixes[i])) return 1;
    }
    return 0;
}

static int artifact(int fd) {
    char link[64], path[PATH_MAX];
    snprintf(link, sizeof(link), "/proc/self/fd/%d", fd);
    ssize_t n = readlink(link, path, sizeof(path) - 1);
    if (n < 0) return -1;
    path[n] = '\0';
    for (unsigned i = 0; i < FILES; ++i)
        if (paths[i] && !strcmp(path, paths[i])) return (int)i;
    return -1;
}

static unsigned artifact_fds(int except) {
    DIR *dir = opendir("/proc/self/fd");
    if (!dir) abort();
    unsigned count = 0;
    struct dirent *entry;
    while ((entry = readdir(dir))) {
        char *end;
        long fd = strtol(entry->d_name, &end, 10);
        if (*entry->d_name && !*end && fd >= 0 && fd <= INT_MAX &&
            fd != except && artifact((int)fd) >= 0) ++count;
    }
    closedir(dir);
    return count;
}

/* The replacement takes the path after every check of it, just before the system opens it. */
int open(const char *path, int flags, ...) {
    pthread_once(&resolved, resolve);
    mode_t mode = 0;
    if ((flags & O_CREAT) || (flags & O_TMPFILE) == O_TMPFILE) {
        va_list args;
        va_start(args, flags);
        mode = va_arg(args, mode_t);
        va_end(args);
    }
    if (armed && replacement && paths[SPECIAL] && !strcmp(path, paths[SPECIAL]) && !rename(replacement, path))
        observed.replaced = 1;
    int fd = real_open(path, flags, mode);
    if (fd >= 0 && armed && artifact(fd) == SPECIAL)
        __atomic_add_fetch(&observed.special_opens, 1, __ATOMIC_RELAXED);
    return fd;
}

size_t fread(void *ptr, size_t size, size_t count, FILE *stream) {
    pthread_once(&resolved, resolve);
    int saved_errno = errno;
    int index = armed && size && count ? artifact(fileno(stream)) : -1;
    if (armed && any_artifact(fileno(stream))) __atomic_add_fetch(&observed.artifact_reads, 1, __ATOMIC_RELAXED);
    if (index >= 0) {
        pthread_mutex_lock(&mutex);
        ++active[index];
        ++observed.calls[index];
        unsigned total = 0;
        for (unsigned i = 0; i < FILES; ++i) total += active[i];
        if (total > observed.peak) observed.peak = total;
        uint64_t requested = count > UINT64_MAX / size ? UINT64_MAX : size * count;
        if (requested > observed.max_request) observed.max_request = requested;
        if (observed.normal_started) ++observed.late_reads;
        if (active[0] && active[1]) {
            observed.overlap = 1;
            gate_open = 1;
            pthread_cond_broadcast(&changed);
        }
        if (index < 2 && !gate_open) {
            struct timespec deadline;
            if (clock_gettime(CLOCK_REALTIME, &deadline)) abort();
            deadline.tv_sec += 60;
            while (!gate_open) {
                int rc = pthread_cond_timedwait(&changed, &mutex, &deadline);
                if (rc == ETIMEDOUT) {
                    observed.gate_timeout = gate_open = 1;
                    pthread_cond_broadcast(&changed);
                } else if (rc) abort();
            }
        }
        pthread_mutex_unlock(&mutex);
    }
    errno = saved_errno;
    ++in_fread;
    size_t result = real_fread(ptr, size, count, stream);
    --in_fread;
    read_since_clock = armed;
    saved_errno = errno;
    if (index >= 0) {
        pthread_mutex_lock(&mutex);
        --active[index];
        observed.bytes[index] += (uint64_t)result * size;
        pthread_mutex_unlock(&mutex);
    }
    errno = saved_errno;
    return result;
}

/* CompactedRegion.read uses read(2); Handle.read delegates to the real fread above. */
ssize_t read(int fd, void *ptr, size_t count) {
    pthread_once(&resolved, resolve);
    int saved_errno = errno;
    if (armed && !in_fread && count && artifact(fd) >= 0) {
        pthread_mutex_lock(&mutex);
        ++observed.normal_reads;
        if (!observed.normal_started) {
            observed.normal_started = 1;
            for (unsigned i = 0; i < FILES; ++i) observed.active_at_import += active[i];
            observed.extra_fds_at_import = artifact_fds(fd);
            memcpy(observed.before_import_bytes, observed.bytes, sizeof(observed.bytes));
        }
        pthread_mutex_unlock(&mutex);
    }
    errno = saved_errno;
    return real_read(fd, ptr, count);
}

__attribute__((destructor)) static void finish(void) {
    if (!armed) return;
    pthread_mutex_lock(&mutex);
    int fd = open(getenv("STARTUP_PROBE_LOG"), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (fd < 0) abort();
    dprintf(fd, "{\"calls\":[");
    for (unsigned i = 0; i < FILES; ++i)
        dprintf(fd, "%s%llu", i ? "," : "", (unsigned long long)observed.calls[i]);
    dprintf(fd, "],\"bytes\":[");
    for (unsigned i = 0; i < FILES; ++i)
        dprintf(fd, "%s%llu", i ? "," : "", (unsigned long long)observed.bytes[i]);
    dprintf(fd, "],\"before_import_bytes\":[");
    for (unsigned i = 0; i < FILES; ++i)
        dprintf(fd, "%s%llu", i ? "," : "", (unsigned long long)observed.before_import_bytes[i]);
    unsigned total = 0;
    for (unsigned i = 0; i < FILES; ++i) total += active[i];
    dprintf(fd, "],\"max_request\":%llu,\"peak\":%llu,\"normal_reads\":%llu,"
        "\"late_reads\":%llu,\"artifact_reads\":%llu,\"overlap\":%u,\"gate_timeout\":%u,"
        "\"active_at_import\":%u,\"extra_fds_at_import\":%u,\"replaced\":%u,\"special_opens\":%u,"
        "\"active_at_exit\":%u,\"artifact_fds_at_exit\":%u}\n",
        (unsigned long long)observed.max_request, (unsigned long long)observed.peak,
        (unsigned long long)observed.normal_reads, (unsigned long long)observed.late_reads,
        (unsigned long long)observed.artifact_reads, observed.overlap, observed.gate_timeout, observed.active_at_import,
        observed.extra_fds_at_import, observed.replaced, observed.special_opens, total, artifact_fds(-1));
    if (close(fd)) abort();
    pthread_mutex_unlock(&mutex);
}
