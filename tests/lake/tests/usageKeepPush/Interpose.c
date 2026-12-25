/* Pauses a Lake process once, right after a `rename` puts a file at a path that ends with `$PROBE_PART` (a part that a
   keep restores from the usage store, `Module.keepFromStore`), so that `test.sh` can change the file before Lake
   publishes the keep (`Module.publishKept`). The pause creates the file named by `$PROBE_READY` and waits until the file
   named by `$PROBE_RELEASE` exists (at most 120 seconds).

   Build: cc -shared -fPIC -o interpose.so Interpose.c -ldl */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int paused;

static int ends_with(const char *s, const char *suffix) {
  size_t n = strlen(s), m = strlen(suffix);
  return n >= m && strcmp(s + n - m, suffix) == 0;
}

int rename(const char *from, const char *to) {
  int rc = ((int (*)(const char *, const char *))dlsym(RTLD_NEXT, "rename"))(from, to);
  const char *part = getenv("PROBE_PART"), *ready = getenv("PROBE_READY"), *release = getenv("PROBE_RELEASE");
  if (rc == 0 && !paused && part && ready && release && ends_with(to, part)) {
    paused = 1;
    int fd = open(ready, O_CREAT | O_WRONLY, 0600);
    if (fd >= 0) close(fd);
    for (int i = 0; i < 120000 && access(release, F_OK) != 0; i++) usleep(1000);
  }
  return rc;
}
