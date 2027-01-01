/* Pause only the links used to quarantine or publish the shared entry. Tell the driver when the second reader
 * encounters the held digest lock, so it can release the first reader even when the second cannot yet publish. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

static void gate(const char *name, int wait) {
  int saved = errno;
  char path[PATH_MAX];
  int len = snprintf(path, sizeof(path), "%s/%s", getenv("REPAIR_GATES"), name);
  if (len < 0 || (size_t)len >= sizeof(path) - sizeof(".go")) _exit(90);
  int fd = open(path, O_CREAT | O_WRONLY | O_CLOEXEC, 0644);
  if (fd < 0) _exit(90);
  close(fd);
  if (wait) {
    strcat(path, ".go");
    const struct timespec tick = {0, 10000000};
    for (int i = 0; access(path, F_OK) != 0; ++i) {
      if (i == 6000) {
        fprintf(stderr, "Timed out at shared cache repair gate %s\n", path);
        _exit(90);
      }
      nanosleep(&tick, NULL);
    }
  }
  errno = saved;
}

int link(const char *from, const char *to) {
  int (*real_link)(const char *, const char *) = dlsym(RTLD_NEXT, "link");
  const char *reader = getenv("REPAIR_READER"), *entry = getenv("REPAIR_ENTRY");
  if (!reader || !entry) return real_link(from, to);
  if (strcmp(reader, "first") == 0) {
    if (strcmp(from, entry) == 0 && strstr(to, "/quarantine/")) gate("first.quarantine", 1);
    if (strcmp(to, entry) == 0) gate("first.republish", 1);
  }
  int result = real_link(from, to);
  if (result == 0 && strcmp(reader, "second") == 0 && strcmp(to, entry) == 0)
    gate("second.published", 1);
  return result;
}

int flock(int fd, int operation) {
  int (*real_flock)(int, int) = dlsym(RTLD_NEXT, "flock");
  int result = real_flock(fd, operation);
  int saved = errno;
  const char *reader = getenv("REPAIR_READER"), *lock = getenv("REPAIR_LOCK");
  if (result == -1 && saved == EWOULDBLOCK && (operation & LOCK_NB) &&
      reader && strcmp(reader, "second") == 0 && lock) {
    struct stat actual, target;
    if (fstat(fd, &actual) == 0 && stat(lock, &target) == 0 &&
        actual.st_dev == target.st_dev && actual.st_ino == target.st_ino)
      gate("second.waiting", 0);
  }
  errno = saved;
  return result;
}
