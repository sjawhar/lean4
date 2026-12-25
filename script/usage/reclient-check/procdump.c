/*
 * procdump: the action the reclient checks send to a worker.
 *
 * It prints what the kernel recorded for this process at exec time, so the
 * result depends on no tool of the worker image (the runner image has no
 * python3, and a shell or `env` could add or drop variables of its own):
 *
 *   argv <hex of /proc/self/cmdline>
 *   environ <hex of /proc/self/environ>
 *   hash <path> <sha256 hex>|absent      (one per --procdump-hash=PATH)
 *
 * Options it acts on (all other arguments are only recorded):
 *   --procdump-hash=PATH   also print the SHA-256 of PATH
 *   --procdump-out=PATH    also write the same text to PATH (a declared output)
 *   --procdump-exit=N      exit with N after printing
 *
 * Build: gcc -static -O2 -o procdump procdump.c
 */
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static const uint32_t K[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2};

typedef struct {
  uint32_t h[8];
  uint64_t len;
  unsigned char buf[64];
  size_t used;
} sha256;

#define ROR(x, n) (((x) >> (n)) | ((x) << (32 - (n))))

static void sha256_block(sha256 *s, const unsigned char *p) {
  uint32_t w[64], a, b, c, d, e, f, g, h;
  for (int i = 0; i < 16; i++)
    w[i] = (uint32_t)p[4 * i] << 24 | (uint32_t)p[4 * i + 1] << 16 | (uint32_t)p[4 * i + 2] << 8 | p[4 * i + 3];
  for (int i = 16; i < 64; i++) {
    uint32_t s0 = ROR(w[i - 15], 7) ^ ROR(w[i - 15], 18) ^ (w[i - 15] >> 3);
    uint32_t s1 = ROR(w[i - 2], 17) ^ ROR(w[i - 2], 19) ^ (w[i - 2] >> 10);
    w[i] = w[i - 16] + s0 + w[i - 7] + s1;
  }
  a = s->h[0]; b = s->h[1]; c = s->h[2]; d = s->h[3];
  e = s->h[4]; f = s->h[5]; g = s->h[6]; h = s->h[7];
  for (int i = 0; i < 64; i++) {
    uint32_t t1 = h + (ROR(e, 6) ^ ROR(e, 11) ^ ROR(e, 25)) + ((e & f) ^ (~e & g)) + K[i] + w[i];
    uint32_t t2 = (ROR(a, 2) ^ ROR(a, 13) ^ ROR(a, 22)) + ((a & b) ^ (a & c) ^ (b & c));
    h = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
  }
  s->h[0] += a; s->h[1] += b; s->h[2] += c; s->h[3] += d;
  s->h[4] += e; s->h[5] += f; s->h[6] += g; s->h[7] += h;
}

static void sha256_init(sha256 *s) {
  static const uint32_t h0[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                                 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
  memcpy(s->h, h0, sizeof h0);
  s->len = 0;
  s->used = 0;
}

static void sha256_update(sha256 *s, const unsigned char *p, size_t n) {
  s->len += n;
  while (n > 0) {
    size_t take = 64 - s->used < n ? 64 - s->used : n;
    memcpy(s->buf + s->used, p, take);
    s->used += take;
    p += take;
    n -= take;
    if (s->used == 64) {
      sha256_block(s, s->buf);
      s->used = 0;
    }
  }
}

static void sha256_final(sha256 *s, unsigned char out[32]) {
  uint64_t bits = s->len * 8;
  unsigned char pad = 0x80, zero = 0, lenbuf[8];
  sha256_update(s, &pad, 1);
  while (s->used != 56) sha256_update(s, &zero, 1);
  for (int i = 0; i < 8; i++) lenbuf[i] = (unsigned char)(bits >> (56 - 8 * i));
  sha256_update(s, lenbuf, 8);
  for (int i = 0; i < 8; i++) {
    out[4 * i] = (unsigned char)(s->h[i] >> 24);
    out[4 * i + 1] = (unsigned char)(s->h[i] >> 16);
    out[4 * i + 2] = (unsigned char)(s->h[i] >> 8);
    out[4 * i + 3] = (unsigned char)s->h[i];
  }
}

typedef struct {
  char *data;
  size_t len, cap;
} text;

static void put(text *t, const char *p, size_t n) {
  if (t->len + n + 1 > t->cap) {
    t->cap = (t->len + n + 1) * 2;
    t->data = realloc(t->data, t->cap);
    if (!t->data) exit(70);
  }
  memcpy(t->data + t->len, p, n);
  t->len += n;
  t->data[t->len] = 0;
}

static void puts_(text *t, const char *s) { put(t, s, strlen(s)); }

static void put_hex(text *t, const unsigned char *p, size_t n) {
  static const char digits[] = "0123456789abcdef";
  for (size_t i = 0; i < n; i++) {
    char two[2] = {digits[p[i] >> 4], digits[p[i] & 15]};
    put(t, two, 2);
  }
}

/* Reads a whole file; returns -1 (errno set) when it cannot be opened or read. */
static long read_all(const char *path, text *into) {
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  if (fd < 0) return -1;
  char chunk[65536];
  for (;;) {
    ssize_t n = read(fd, chunk, sizeof chunk);
    if (n < 0) {
      if (errno == EINTR) continue;
      close(fd);
      return -1;
    }
    if (n == 0) break;
    put(into, chunk, (size_t)n);
  }
  close(fd);
  return (long)into->len;
}

static void record_proc(text *out, const char *label, const char *path) {
  text raw = {0};
  puts_(out, label);
  if (read_all(path, &raw) < 0) {
    puts_(out, " unreadable\n");
  } else {
    puts_(out, " ");
    put_hex(out, (const unsigned char *)raw.data, raw.len);
    puts_(out, "\n");
  }
  free(raw.data);
}

static void record_hash(text *out, const char *path) {
  int fd = open(path, O_RDONLY | O_CLOEXEC);
  puts_(out, "hash ");
  put_hex(out, (const unsigned char *)path, strlen(path));
  if (fd < 0) {
    puts_(out, errno == ENOENT ? " absent\n" : " unreadable\n");
    return;
  }
  sha256 s;
  sha256_init(&s);
  unsigned char chunk[65536], digest[32];
  for (;;) {
    ssize_t n = read(fd, chunk, sizeof chunk);
    if (n < 0 && errno == EINTR) continue;
    if (n < 0) {
      close(fd);
      puts_(out, " unreadable\n");
      return;
    }
    if (n == 0) break;
    sha256_update(&s, chunk, (size_t)n);
  }
  close(fd);
  sha256_final(&s, digest);
  puts_(out, " ");
  put_hex(out, digest, 32);
  puts_(out, "\n");
}

static int write_all(int fd, const char *p, size_t n) {
  while (n > 0) {
    ssize_t w = write(fd, p, n);
    if (w < 0 && errno == EINTR) continue;
    if (w <= 0) return -1;
    p += w;
    n -= (size_t)w;
  }
  return 0;
}

int main(int argc, char **argv) {
  text out = {0};
  const char *out_path = NULL;
  int exit_code = 0;
  record_proc(&out, "argv", "/proc/self/cmdline");
  record_proc(&out, "environ", "/proc/self/environ");
  for (int i = 1; i < argc; i++) {
    if (strncmp(argv[i], "--procdump-hash=", 16) == 0) record_hash(&out, argv[i] + 16);
    else if (strncmp(argv[i], "--procdump-out=", 15) == 0) out_path = argv[i] + 15;
    else if (strncmp(argv[i], "--procdump-exit=", 16) == 0) exit_code = atoi(argv[i] + 16);
  }
  if (write_all(1, out.data, out.len) != 0) return 71;
  if (out_path) {
    int fd = open(out_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0 || write_all(fd, out.data, out.len) != 0) return 72;
    close(fd);
  }
  return exit_code;
}
