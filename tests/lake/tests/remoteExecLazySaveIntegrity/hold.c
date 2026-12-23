/*
Preloaded into Lake by save_integrity.py (LD_PRELOAD). It holds Lake at one step of a save until the test's writer has
changed the output, so that the writer acts before that step also on a loaded machine, where its thread can wake after
Lake has finished the save.

LAKE_TEST_HOLD_CALL names the call: `rename`, the rename pin's rename of the output (`withPinnedFile`), or `link`, the
link pin's link of its private name into the cache (`withLinkedFile`). LAKE_TEST_HOLD_FROM is the output's path relative
to the tree. The first matching call waits until LAKE_TEST_HOLD_MARKER exists, which the writer makes once it has acted,
for at most LAKE_TEST_HOLD_MS milliseconds; every other call goes straight to libc.
*/
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static atomic_int held;

/* Whether the first `len` bytes of `s` end with the `n` bytes of `suffix`, starting at a path component. */
static int ends_with_component(const char *s, size_t len, const char *suffix, size_t n) {
  return len >= n && strncmp(s + len - n, suffix, n) == 0 && (len == n || n == 0 || s[len - n - 1] == '/');
}

/* `rename` takes the output itself; `link` takes a name `<output>.<suffix>` beside it. */
static int matches(const char *call, const char *from) {
  const char *want = getenv("LAKE_TEST_HOLD_CALL"), *out = getenv("LAKE_TEST_HOLD_FROM");
  if (!want || !out || strcmp(want, call) != 0) return 0;
  if (strcmp(call, "rename") == 0) return ends_with_component(from, strlen(from), out, strlen(out));
  const char *out_base = strrchr(out, '/'), *base = strrchr(from, '/');
  out_base = out_base ? out_base + 1 : out;
  base = base ? base + 1 : from;
  size_t n = strlen(out_base);
  return strncmp(base, out_base, n) == 0 && base[n] == '.' &&
         ends_with_component(from, (size_t)(base - from), out, (size_t)(out_base - out));
}

static void hold(const char *call, const char *from) {
  if (!matches(call, from) || atomic_exchange(&held, 1)) return;
  const char *marker = getenv("LAKE_TEST_HOLD_MARKER"), *ms = getenv("LAKE_TEST_HOLD_MS");
  if (!marker) return;
  long left = ms ? atol(ms) : 30000;
  struct timespec tick = {0, 1000000};
  while (left-- > 0 && access(marker, F_OK) != 0) nanosleep(&tick, NULL);
}

int rename(const char *from, const char *to) {
  static int (*real)(const char *, const char *);
  if (!real) real = (int (*)(const char *, const char *))dlsym(RTLD_NEXT, "rename");
  hold("rename", from);
  return real(from, to);
}

int link(const char *from, const char *to) {
  static int (*real)(const char *, const char *);
  if (!real) real = (int (*)(const char *, const char *))dlsym(RTLD_NEXT, "link");
  hold("link", from);
  return real(from, to);
}

int linkat(int from_dir, const char *from, int to_dir, const char *to, int flags) {
  static int (*real)(int, const char *, int, const char *, int);
  if (!real) real = (int (*)(int, const char *, int, const char *, int))dlsym(RTLD_NEXT, "linkat");
  hold("link", from);
  return real(from_dir, from, to_dir, to, flags);
}
