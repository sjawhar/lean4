#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* A `realpath` of the path that REALPATH_SWAP names, while that path is a link, resolves it as libc does, then puts a
   new directory of mode 0700 in the link's place before it returns: a caller that checks the path after it resolved
   it checks that directory, while the real path that it holds names the link's target. Every other call is libc's. */
char *realpath(const char *path, char *resolved) {
  static char *(*real)(const char *, char *);
  if (!real) real = (char *(*)(const char *, char *))dlsym(RTLD_NEXT, "realpath");
  const char *swap = getenv("REALPATH_SWAP");
  struct stat st;
  if (!swap || !path || strcmp(path, swap) != 0 || lstat(path, &st) != 0 || !S_ISLNK(st.st_mode))
    return real(path, resolved);
  char *r = real(path, resolved);
  if (unlink(path) == 0) mkdir(path, 0700);
  return r;
}

/* What a caller built with `_FORTIFY_SOURCE` calls for `realpath` with a buffer of a known size. */
char *__realpath_chk(const char *path, char *resolved, size_t resolvedlen) {
  (void)resolvedlen;
  return realpath(path, resolved);
}
