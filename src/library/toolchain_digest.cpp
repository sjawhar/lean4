/*
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
*/
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <memory>
#include <fcntl.h>
#if defined(LEAN_WINDOWS)
#include <io.h>
#else
#include <unistd.h>
#endif
#include "runtime/io.h"
#include "runtime/object.h"
#include "library/toolchain_digest.h"
#include "githash.h"
#ifndef LEAN_EMSCRIPTEN
#define OPENSSL_SUPPRESS_DEPRECATED
#include <openssl/sha.h>
#endif

namespace lean {
static constexpr size_t olean_stamp_marker_len = 20;

/* The stamp this binary writes into an `.olean` header and expects there, after a marker by which the toolchain build
finds it (`STAMP_MARKER` in `script/usage/compiler-digest.py`) and overwrites it with the first 40 hex digits of the
toolchain's `compilerDigest`. Until then it is the build's githash. A program linked from the toolchain's libraries
(an executable that imports modules) carries it too, so it checks headers against the toolchain it was linked from,
wherever it runs. Exported and read through `volatile` so that no compiler folds the build's value into its readers. */
extern "C" {
LEAN_EXPORT char lean_olean_stamp_record[olean_stamp_marker_len + olean_stamp_len + 1] =
    "LEAN_OLEAN_STAMP_V1:" LEAN_GITHASH;
}

void get_olean_stamp(char (&out)[olean_stamp_len]) {
    volatile char const * p = lean_olean_stamp_record + olean_stamp_marker_len;
    for (size_t i = 0; i < olean_stamp_len; i++) out[i] = p[i];
}

/* `Lean.Toolchain.oleanStamp`: the stamp above, without its trailing `\0` padding. */
extern "C" LEAN_EXPORT obj_res lean_toolchain_olean_stamp(obj_arg) {
    char s[olean_stamp_len];
    get_olean_stamp(s);
    return io_result_mk_ok(mk_string(std::string(s, strnlen(s, olean_stamp_len))));
}

/* `Lean.Toolchain.fileSha256`: the SHA-256 of a file's bytes, read in fixed-size chunks. The read is an observation of
the read record (`digest`, with the bytes it read), as `Lean.ModuleUsage.fileDigest`'s is: compile-time code that calls
it gets an exact-byte check of the file. */
extern "C" LEAN_EXPORT obj_res lean_toolchain_file_sha256(b_obj_arg path, obj_arg) {
#ifdef LEAN_EMSCRIPTEN
    lean_internal_panic("lean_toolchain_file_sha256 requires OpenSSL");
#else
    char const * fname = string_cstr(path);
    if (strlen(fname) != lean_string_size(path) - 1) return mk_embedded_nul_error(path);
#if defined(LEAN_WINDOWS)
    int fd = open(fname, O_RDONLY | O_BINARY | O_NOINHERIT);
#else
    int fd = open(fname, O_RDONLY | O_CLOEXEC);
#endif
    if (fd == -1) {
        int e = errno;
        lean_io_record_observe(fname, "digest", nullptr, 0, nullptr);
        return io_result_mk_error(decode_io_error(e, path));
    }
    lean_io_record_fd(fname, "digest", fd, 0);
    FILE * f = fdopen(fd, "rb");
    if (f == nullptr) {
        int e = errno;
        close(fd);
        return io_result_mk_error(decode_io_error(e, path));
    }
    lean_io_record_read_handle(fname, "digest", fd, f);
    constexpr size_t chunk = 1 << 20;
    std::unique_ptr<unsigned char[]> buf(new unsigned char[chunk]);
    SHA256_CTX ctx;
    SHA256_Init(&ctx);
    size_t n;
    while ((n = fread(buf.get(), 1, chunk, f)) > 0) {
        SHA256_Update(&ctx, buf.get(), n);
        lean_io_record_read_bytes(f, buf.get(), n);
    }
    int e = ferror(f) ? errno : 0;
    lean_io_record_read_closed(f);
    fclose(f);
    if (e != 0) return io_result_mk_error(decode_io_error(e, path));
    object * r = lean_alloc_sarray(1, SHA256_DIGEST_LENGTH, SHA256_DIGEST_LENGTH);
    SHA256_Final(lean_sarray_cptr(r), &ctx);
    return io_result_mk_ok(r);
#endif
}
}
