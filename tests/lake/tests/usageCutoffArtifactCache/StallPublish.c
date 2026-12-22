/* Test-only scheduling for `usageCutoffArtifactCache`: stops a Lake process while it publishes a compile's outputs, after
   the `.olean` and before the usage-cutoff records. The gate fires on the first rename whose target is named
   `$PUBLISH_GATE_NAME` (e.g., `A.usepack`), before the rename. It writes the target to `$PUBLISH_GATE.ready`, then waits
   until `$PUBLISH_GATE.go` exists (at most 90 seconds), so that the test can kill the process there. It changes no file. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

static _Atomic int fired = 0;

static int named(const char *path, const char *base) {
  size_t n = strlen(path), b = strlen(base);
  return n >= b && strcmp(path + n - b, base) == 0 && (n == b || path[n - b - 1] == '/');
}

static void gate(const char *target) {
  const char *base = getenv("PUBLISH_GATE"), *name = getenv("PUBLISH_GATE_NAME");
  if (!base || !name || !target || !named(target, name) || atomic_exchange(&fired, 1)) return;
  char ready[4096], go[4096];
  if (snprintf(ready, sizeof(ready), "%s.ready", base) >= (int)sizeof(ready) ||
      snprintf(go, sizeof(go), "%s.go", base) >= (int)sizeof(go)) return;
  int saved = errno;
  int fd = open(ready, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
  if (fd < 0) { errno = saved; return; }
  (void)!write(fd, target, strlen(target));
  close(fd);
  struct timespec start, now, nap = {0, 10000000};
  clock_gettime(CLOCK_MONOTONIC, &start);
  while (access(go, F_OK)) {
    nanosleep(&nap, NULL);
    clock_gettime(CLOCK_MONOTONIC, &now);
    if (now.tv_sec - start.tv_sec > 90) break;
  }
  errno = saved;
}

int rename(const char *from, const char *to) {
  gate(to);
  int (*real)(const char *, const char *) = (int (*)(const char *, const char *))dlsym(RTLD_NEXT, "rename");
  return real(from, to);
}

int renameat(int fd1, const char *from, int fd2, const char *to) {
  gate(to);
  int (*real)(int, const char *, int, const char *) =
    (int (*)(int, const char *, int, const char *))dlsym(RTLD_NEXT, "renameat");
  return real(fd1, from, fd2, to);
}

int renameat2(int fd1, const char *from, int fd2, const char *to, unsigned int flags) {
  gate(to);
  int (*real)(int, const char *, int, const char *, unsigned int) =
    (int (*)(int, const char *, int, const char *, unsigned int))dlsym(RTLD_NEXT, "renameat2");
  return real(fd1, from, fd2, to, flags);
}
