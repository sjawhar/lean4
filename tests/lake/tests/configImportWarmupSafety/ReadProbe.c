#define _GNU_SOURCE
#include <lean/lean.h>
#include <dirent.h>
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
#include <unistd.h>

enum { MODULES = 19, PARTS = 5, SLOTS = MODULES * PARTS, TASKS = 16384, HELD = 8 };
static const char *suffixes[PARTS] = {".olean", ".olean.server", ".olean.private", ".ir.sig", ".ir"};
static char paths[SLOTS][PATH_MAX];
static const char *artifact_root, *sysroot, *log_path;
static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t changed = PTHREAD_COND_INITIALIZER;
static pthread_once_t resolved = PTHREAD_ONCE_INIT;
static size_t (*real_fread)(void *, size_t, size_t, FILE *);
static ssize_t (*real_read)(int, void *, size_t);
static int (*real_clock)(clockid_t, struct timespec *);
static int (*real_open)(const char *, int, ...);
static lean_object *(*real_as_task)(lean_object *, lean_object *);
static uint8_t (*real_task_state)(lean_object *);
static _Thread_local unsigned in_fread, loading, in_probe, read_since_clock;
static _Thread_local struct timespec last_clock;
static lean_object *tasks[TASKS];
static unsigned task_count, dedicated_priority, gate_open, root_done, active, baseline_fds, joining;
static _Atomic unsigned armed;
static struct {
    uint64_t calls[SLOTS], bytes[SLOTS], before_import_bytes[SLOTS], normal[SLOTS];
    uint64_t started, ended, max_request, peak_reads, peak_fds;
    uint64_t normal_reads, late_reads, spawned, peak_tasks, nondedicated;
    unsigned barrier_seen, gate_timeout, normal_started, active_at_import, fds_at_import, tasks_at_import;
    unsigned active_at_return, fds_at_return, tasks_at_return, total_fds_at_return;
    unsigned active_after_join, fds_after_join, tasks_after_join, total_fds_after_join;
    unsigned returned_while_held, task_overflow;
} observed;
/* The direct case has no gate: one module's source and then its parts, and the slot of each open descriptor. */
enum { FILES = PARTS + 1, DESCRIPTORS = 1024 };
static char direct_paths[FILES][PATH_MAX];
static int direct_slots[DESCRIPTORS];
static unsigned direct_fds;
static _Atomic unsigned direct;
static struct { uint64_t opens[FILES], reads[FILES], bytes[FILES], replaced[FILES]; } direct_observed;

static void resolve(void) {
    real_fread = dlsym(RTLD_NEXT, "fread");
    real_read = dlsym(RTLD_NEXT, "read");
    real_open = dlsym(RTLD_NEXT, "open");
    real_clock = dlsym(RTLD_NEXT, "clock_gettime");
    real_as_task = dlsym(RTLD_NEXT, "lean_io_as_task");
    real_task_state = dlsym(RTLD_NEXT, "lean_io_get_task_state");
    if (!real_fread || !real_read || !real_open || !real_clock || !real_as_task || !real_task_state) abort();
}

/*
 * Lake reads an artifact whole only when its first read took as long as a device takes. Every
 * timed read here appears to take a second, whatever this machine's page cache holds.
 */
int clock_gettime(clockid_t id, struct timespec *now) {
    pthread_once(&resolved, resolve);
    if (!armed || id != CLOCK_MONOTONIC) return real_clock(id, now);
    if (read_since_clock) {
        *now = last_clock;
        now->tv_sec += 1;
    } else if (real_clock(id, now)) return -1;
    read_since_clock = 0;
    last_clock = *now;
    return 0;
}

static int under(const char *path, const char *root) {
    if (!root) return 0;
    size_t n = strlen(root);
    return !strncmp(path, root, n) && path[n] == '/';
}

static int is_artifact(const char *path) {
    if (!under(path, artifact_root) && !under(path, sysroot)) return 0;
    size_t n = strlen(path);
    for (unsigned i = 0; i < PARTS; ++i) {
        size_t m = strlen(suffixes[i]);
        if (n > m && !strcmp(path + n - m, suffixes[i])) return 1;
    }
    return 0;
}

static int descriptor_path(int fd, char *path) {
    char link[64];
    snprintf(link, sizeof(link), "/proc/self/fd/%d", fd);
    ssize_t n = readlink(link, path, PATH_MAX - 1);
    if (n < 0) return 0;
    path[n] = '\0';
    return 1;
}

static int fixture(const char *path) {
    for (unsigned i = 0; i < SLOTS; ++i)
        if (!strcmp(path, paths[i])) return (int)i;
    return -1;
}

static unsigned descriptors(int artifacts_only, int except) {
    DIR *dir = opendir("/proc/self/fd");
    if (!dir) abort();
    unsigned total = 0;
    struct dirent *entry;
    while ((entry = readdir(dir))) {
        char *end, path[PATH_MAX];
        long fd = strtol(entry->d_name, &end, 10);
        if (!*entry->d_name || *end || fd < 0 || fd > INT_MAX ||
            fd == dirfd(dir) || fd == except) continue;
        if (!artifacts_only || (descriptor_path((int)fd, path) && is_artifact(path))) ++total;
    }
    closedir(dir);
    return total;
}

static unsigned unfinished_tasks(void) {
    unsigned total = 0;
    for (unsigned i = 0; i < task_count; ++i)
        if (lean_io_get_task_state_core(tasks[i]) != LEAN_TASK_STATE_FINISHED) ++total;
    return total;
}

static void release_gate(void) {
    gate_open = 1;
    pthread_cond_broadcast(&changed);
}

/* The deadlock guard can only fail a case: no elapsed time ever satisfies the barrier. */
static void wait_changed(struct timespec *until) {
    int rc = pthread_cond_timedwait(&changed, &mutex, until);
    if (rc == ETIMEDOUT) {
        observed.gate_timeout = 1;
        release_gate();
    } else if (rc) abort();
}

static struct timespec deadline(void) {
    struct timespec result;
    if (clock_gettime(CLOCK_REALTIME, &result)) abort();
    result.tv_sec += 60;
    return result;
}

LEAN_EXPORT lean_object *safety_probe_enter(lean_object *priority) {
    pthread_once(&resolved, resolve);
    artifact_root = getenv("SAFETY_ARTIFACT_ROOT");
    sysroot = getenv("SAFETY_SYSROOT");
    log_path = getenv("SAFETY_LOG");
    if (!artifact_root || !sysroot || !log_path) abort();
    for (unsigned module = 0; module < MODULES; ++module) {
        char name[32];
        if (module < 17) snprintf(name, sizeof(name), "Safe%02u", module);
        else snprintf(name, sizeof(name), "%s", module == 17 ? "SafeModule" : "SafeLeaf");
        for (unsigned part = 0; part < PARTS; ++part) {
            int n = snprintf(paths[module * PARTS + part], PATH_MAX, "%s/%s%s",
                artifact_root, name, suffixes[part]);
            if (n < 0 || n >= PATH_MAX) abort();
        }
    }
    pthread_mutex_lock(&mutex);
    dedicated_priority = (unsigned)lean_unbox(priority);
    baseline_fds = descriptors(0, -1);
    armed = 1;
    pthread_mutex_unlock(&mutex);
    loading = 1;
    return lean_box(0);
}

LEAN_EXPORT uint32_t safety_probe_barrier(void) {
    pthread_mutex_lock(&mutex);
    struct timespec until = deadline();
    while (!(joining && active >= HELD && active == unfinished_tasks()) &&
            !root_done && !observed.normal_started && !observed.gate_timeout)
        wait_changed(&until);
    unsigned reached = joining && active >= HELD && active == unfinished_tasks() &&
        !observed.gate_timeout && !observed.normal_started;
    observed.barrier_seen = reached;
    if (!reached) release_gate();
    pthread_mutex_unlock(&mutex);
    return reached;
}

LEAN_EXPORT lean_object *safety_probe_release(void) {
    pthread_mutex_lock(&mutex);
    release_gate();
    pthread_mutex_unlock(&mutex);
    return lean_box(0);
}

LEAN_EXPORT lean_object *safety_probe_return(void) {
    pthread_mutex_lock(&mutex);
    observed.returned_while_held = active && !gate_open;
    observed.active_at_return = active;
    observed.fds_at_return = descriptors(1, -1);
    observed.tasks_at_return = unfinished_tasks();
    observed.total_fds_at_return = descriptors(0, -1);
    root_done = 1;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&mutex);
    loading = 0;
    return lean_box(0);
}

/* Only the spawn is observed: the loader's own action, priority and task object are untouched. */
LEAN_EXPORT lean_object *lean_io_as_task(lean_object *action, lean_object *priority) {
    pthread_once(&resolved, resolve);
    pthread_mutex_lock(&mutex);
    unsigned track = armed && loading && !observed.normal_started;
    if (track) {
        ++observed.spawned;
        if (lean_unbox(priority) != dedicated_priority) ++observed.nondedicated;
        uint64_t live = unfinished_tasks() + 1;
        if (live > observed.peak_tasks) observed.peak_tasks = live;
    }
    pthread_mutex_unlock(&mutex);
    lean_object *task = real_as_task(action, priority);
    if (track) {
        pthread_mutex_lock(&mutex);
        if (task_count == TASKS) {
            observed.task_overflow = 1;
        } else {
            lean_inc(task);
            tasks[task_count++] = task;
        }
        pthread_mutex_unlock(&mutex);
    }
    return task;
}

LEAN_EXPORT uint8_t lean_io_get_task_state(lean_object *task) {
    pthread_once(&resolved, resolve);
    pthread_mutex_lock(&mutex);
    if (armed && loading && !observed.normal_started && task_count) {
        joining = 1;
        pthread_cond_broadcast(&changed);
    }
    pthread_mutex_unlock(&mutex);
    return real_task_state(task);
}

LEAN_EXPORT lean_object *safety_probe_direct_enter(b_lean_obj_arg source, b_lean_obj_arg olean) {
    pthread_once(&resolved, resolve);
    const char *path = lean_string_cstr(olean);
    int stem = (int)(strlen(path) - strlen(suffixes[0]));
    snprintf(direct_paths[0], PATH_MAX, "%s", lean_string_cstr(source));
    for (unsigned part = 0; part < PARTS; ++part)
        snprintf(direct_paths[part + 1], PATH_MAX, "%.*s%s", stem, path, suffixes[part]);
    for (unsigned i = 0; i < DESCRIPTORS; ++i) direct_slots[i] = -1;
    direct_fds = descriptors(0, -1);
    direct = 1;
    return lean_box(0);
}

/* A file `<path>.fifo` takes the path after every check of it, just before the system opens it. */
static int direct_open(const char *path, int flags, mode_t mode) {
    char replacement[PATH_MAX + 8];
    int slot = FILES - 1;
    while (slot >= 0 && strcmp(path, direct_paths[slot])) --slot;
    snprintf(replacement, sizeof(replacement), "%s.fifo", path);
    unsigned replaced = slot >= 0 && !rename(replacement, path);
    int fd = real_open(path, flags, mode);
    int saved_errno = errno;
    pthread_mutex_lock(&mutex);
    if (replaced) ++direct_observed.replaced[slot];
    if (fd >= 0 && slot >= 0) ++direct_observed.opens[slot];
    if (fd >= 0 && fd < DESCRIPTORS) direct_slots[fd] = slot;
    pthread_mutex_unlock(&mutex);
    errno = saved_errno;
    return fd;
}

int open(const char *path, int flags, ...) {
    pthread_once(&resolved, resolve);
    mode_t mode = 0;
    if ((flags & O_CREAT) || (flags & O_TMPFILE) == O_TMPFILE) {
        va_list args;
        va_start(args, flags);
        mode = va_arg(args, mode_t);
        va_end(args);
    }
    if (direct) return direct_open(path, flags, mode);
    int result = real_open(path, flags, mode);
    int saved_errno = errno;
    if (!in_probe && result >= 0 && armed && is_artifact(path)) {
        in_probe = 1;
        pthread_mutex_lock(&mutex);
        if (!observed.normal_started) {
            unsigned count = descriptors(1, -1);
            if (count > observed.peak_fds) observed.peak_fds = count;
        }
        pthread_mutex_unlock(&mutex);
        in_probe = 0;
    }
    errno = saved_errno;
    return result;
}

size_t fread(void *ptr, size_t size, size_t count, FILE *stream) {
    pthread_once(&resolved, resolve);
    int saved_errno = errno;
    char path[PATH_MAX];
    unsigned watch = armed && !in_probe && size && count &&
        descriptor_path(fileno(stream), path) && is_artifact(path);
    int index = watch ? fixture(path) : -1;
    if (watch) {
        pthread_mutex_lock(&mutex);
        ++observed.started;
        if (++active > observed.peak_reads) observed.peak_reads = active;
        uint64_t request = count > UINT64_MAX / size ? UINT64_MAX : count * size;
        if (request > observed.max_request) observed.max_request = request;
        if (index >= 0) ++observed.calls[index];
        if (observed.normal_started) ++observed.late_reads;
        pthread_cond_broadcast(&changed);
        struct timespec until = deadline();
        while (!gate_open) wait_changed(&until);
        pthread_mutex_unlock(&mutex);
    }
    errno = saved_errno;
    ++in_fread;
    size_t result = real_fread(ptr, size, count, stream);
    --in_fread;
    read_since_clock = armed;
    saved_errno = errno;
    if (watch) {
        pthread_mutex_lock(&mutex);
        --active;
        ++observed.ended;
        if (index >= 0) observed.bytes[index] += (uint64_t)result * size;
        pthread_cond_broadcast(&changed);
        pthread_mutex_unlock(&mutex);
    }
    int fd = direct ? fileno(stream) : -1;
    if (fd >= 0 && fd < DESCRIPTORS) {
        pthread_mutex_lock(&mutex);
        int slot = direct_slots[fd];
        if (slot >= 0) {
            ++direct_observed.reads[slot];
            direct_observed.bytes[slot] += (uint64_t)result * size;
        }
        pthread_mutex_unlock(&mutex);
    }
    errno = saved_errno;
    return result;
}

/* CompactedRegion reads its header with read(2); the advisory reader uses Handle.read, that is fread. */
ssize_t read(int fd, void *ptr, size_t count) {
    pthread_once(&resolved, resolve);
    int saved_errno = errno;
    char path[PATH_MAX];
    if (armed && !in_fread && !in_probe && count && descriptor_path(fd, path) && is_artifact(path)) {
        in_probe = 1;
        pthread_mutex_lock(&mutex);
        ++observed.normal_reads;
        int index = fixture(path);
        if (index >= 0) ++observed.normal[index];
        if (!observed.normal_started) {
            observed.normal_started = 1;
            observed.active_at_import = active;
            observed.fds_at_import = descriptors(1, fd);
            observed.tasks_at_import = unfinished_tasks();
            memcpy(observed.before_import_bytes, observed.bytes, sizeof(observed.bytes));
            release_gate();
        }
        pthread_mutex_unlock(&mutex);
        in_probe = 0;
    }
    errno = saved_errno;
    return real_read(fd, ptr, count);
}

static void array(int fd, const char *name, uint64_t *values, unsigned count) {
    dprintf(fd, "\"%s\":[", name);
    for (unsigned i = 0; i < count; ++i)
        dprintf(fd, "%s%llu", i ? "," : "", (unsigned long long)values[i]);
    dprintf(fd, "],");
}

LEAN_EXPORT lean_object *safety_probe_direct_return(void) {
    unsigned fds = descriptors(0, -1);
    direct = 0;
    int fd = real_open(getenv("SAFETY_LOG"), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (fd < 0) abort();
    dprintf(fd, "{");
    array(fd, "opens", direct_observed.opens, FILES);
    array(fd, "reads", direct_observed.reads, FILES);
    array(fd, "bytes", direct_observed.bytes, FILES);
    array(fd, "replaced", direct_observed.replaced, FILES);
    dprintf(fd, "\"fds_before\":%u,\"fds_after\":%u}\n", direct_fds, fds);
    if (close(fd)) abort();
    return lean_box(0);
}

LEAN_EXPORT lean_object *safety_probe_joined(void) {
    pthread_mutex_lock(&mutex);
    observed.active_after_join = active;
    observed.fds_after_join = descriptors(1, -1);
    observed.tasks_after_join = unfinished_tasks();
    observed.total_fds_after_join = descriptors(0, -1);
    int fd = real_open(log_path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (fd < 0) abort();
    dprintf(fd, "{");
    array(fd, "calls", observed.calls, SLOTS);
    array(fd, "bytes", observed.bytes, SLOTS);
    array(fd, "before_import_bytes", observed.before_import_bytes, SLOTS);
    array(fd, "normal", observed.normal, SLOTS);
#define U(name) dprintf(fd, "\"" #name "\":%llu,", (unsigned long long)observed.name)
    U(started); U(ended); U(max_request); U(peak_reads); U(peak_fds);
    U(normal_reads); U(late_reads); U(spawned); U(peak_tasks); U(nondedicated);
    U(barrier_seen); U(gate_timeout); U(normal_started); U(active_at_import); U(fds_at_import); U(tasks_at_import);
    U(active_at_return); U(fds_at_return); U(tasks_at_return); U(total_fds_at_return);
    U(active_after_join); U(fds_after_join); U(tasks_after_join); U(total_fds_after_join);
    U(returned_while_held); U(task_overflow);
#undef U
    dprintf(fd, "\"baseline_fds\":%u}\n", baseline_fds);
    if (close(fd)) abort();
    armed = 0;
    unsigned recorded = task_count;
    task_count = 0;
    pthread_mutex_unlock(&mutex);
    for (unsigned i = 0; i < recorded; ++i) lean_dec(tasks[i]);
    return lean_box(0);
}
