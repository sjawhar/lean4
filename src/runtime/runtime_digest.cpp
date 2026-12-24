/*
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
*/
#include <algorithm>
#include <chrono>
#include <climits>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <set>
#include <string>
#include <tuple>
#include <utility>
#include <vector>
#include <fcntl.h>
#include <sys/stat.h>
#if defined(__linux__)
#include <unistd.h>
#include <sys/mman.h>
#include <sys/sysmacros.h>
#endif
#include "runtime/runtime_digest.h"
#include "runtime/io.h"
#include "runtime/object.h"
#include "runtime/thread.h"
#ifndef LEAN_EMSCRIPTEN
#define OPENSSL_SUPPRESS_DEPRECATED
#include <openssl/sha.h>
#endif

/*
`runtimeDigest` (`doc/dev/usage-trace.md`, C3): the SHA-256 of the text `lean-runtime-digest 1\n` followed by one line
`<path>\t<SHA-256 of the file's bytes, 64 lowercase hex digits>\n` per file mapped into the `lean` process at startup,
before any plugin loads, that lies outside the toolchain directory (the dynamic loader, the host's shared libraries,
mapped data such as the locale archive), sorted by path. Each file is read through a descriptor opened by its path whose
file is the mapping's (`open_matched`); a mapping that matches no file at its path leaves the process with no digest.
Every startup hashes again: no cache could tell a file rewritten in place from the one hashed.

Every object mapped after startup (by a load, `lean_runtime_after_load`, or found by the end-of-compile sweep,
`lean_runtime_sweep`), inside the toolchain or not, is bound by its exact bytes as a read-record row (`loadedObjects`),
since the loader can pull in any library a loaded one needs. Linux only: elsewhere there is no digest.
*/
namespace lean {
namespace {
typedef unsigned long long ull;

struct mapping {
    std::string path;
    ull dev;
    ull ino;
};

struct file_stamp {
    ull dev = 0, ino = 0, size = 0;
    long long msec = 0, mnsec = 0, csec = 0, cnsec = 0;
    bool operator==(file_stamp const & o) const {
        return dev == o.dev && ino == o.ino && size == o.size && msec == o.msec && mnsec == o.mnsec &&
            csec == o.csec && cnsec == o.cnsec;
    }
};

struct runtime_state {
    bool measured = false;
    bool digest_ok = false;
    std::string unmatched;
    unsigned char digest[32];
    ull nanos = 0;
    std::string toolchain;
    std::vector<std::pair<std::string, file_stamp>> startup;
    std::set<std::pair<ull, ull>> known;
    std::vector<std::vector<std::string>> loaded;
    bool loaded_ok = true;
};

mutex & state_mutex() { static mutex m; return m; }
runtime_state & state() { static runtime_state s; return s; }

#if defined(__linux__)
file_stamp stamp_of(struct stat const & st) {
    file_stamp s;
    s.dev = static_cast<ull>(st.st_dev);
    s.ino = static_cast<ull>(st.st_ino);
    s.size = static_cast<ull>(st.st_size);
    s.msec = st.st_mtim.tv_sec;
    s.mnsec = st.st_mtim.tv_nsec;
    s.csec = st.st_ctim.tv_sec;
    s.cnsec = st.st_ctim.tv_nsec;
    return s;
}

/* The state of a file as the read record writes it (`read_state` in io.cpp). */
std::string state_of(struct stat const & st) {
    char buf[160];
    snprintf(buf, sizeof(buf), "%s:%lld:%lld.%09ld:%lld.%09ld", S_ISREG(st.st_mode) ? "file" : "other",
             (long long)st.st_size, (long long)st.st_mtim.tv_sec, (long)st.st_mtim.tv_nsec,
             (long long)st.st_ctim.tv_sec, (long)st.st_ctim.tv_nsec);
    return buf;
}

/* The file-backed mappings of this process, each (device, inode, path) once. */
bool read_maps(std::vector<mapping> & out) {
    FILE * f = fopen("/proc/self/maps", "re");
    if (!f) return false;
    char * line = nullptr;
    size_t cap = 0;
    std::set<std::tuple<ull, ull, std::string>> seen;
    while (getline(&line, &cap, f) > 0) {
        char devs[32];
        ull ino = 0;
        int pos = 0;
        if (sscanf(line, "%*s %*s %*s %31s %llu %n", devs, &ino, &pos) < 2 || ino == 0 || pos <= 0) continue;
        std::string path(line + pos);
        while (!path.empty() && (path.back() == '\n' || path.back() == ' ')) path.pop_back();
        if (path.empty() || path[0] != '/') continue;
        unsigned maj = 0, min = 0;
        if (sscanf(devs, "%x:%x", &maj, &min) != 2) continue;
        ull dev = static_cast<ull>(makedev(maj, min));
        if (seen.insert(std::make_tuple(dev, ino, path)).second) out.push_back(mapping{path, dev, ino});
    }
    free(line);
    fclose(f);
    return true;
}

/* The real path of the toolchain directory: the parent of the directory of the running executable. */
std::string toolchain_dir() {
    char real[PATH_MAX];
    if (!realpath("/proc/self/exe", real)) return std::string();
    std::string p(real);
    for (int i = 0; i < 2; i++) {
        size_t slash = p.find_last_of('/');
        if (slash == std::string::npos) return std::string();
        p = p.substr(0, slash);
    }
    return p.empty() ? std::string("/") : p;
}

bool under(std::string const & dir, std::string const & path) {
    if (dir.empty()) return false;
    if (dir == "/") return true;
    return path.size() > dir.size() && path.compare(0, dir.size(), dir) == 0 && path[dir.size()] == '/';
}

/* A file opened by its path for a mapping, with its `fstat`; `fd` is -1 when it is not the mapped object. */
struct opened {
    int fd = -1;
    struct stat st;
};

/* The (device, inode) that `/proc/self/maps` gives the mapping starting at each address of `starts`, (0, 0) for none. */
bool identities_at(std::vector<ull> const & starts, std::vector<std::pair<ull, ull>> & out) {
    out.assign(starts.size(), std::make_pair(0ULL, 0ULL));
    FILE * f = fopen("/proc/self/maps", "re");
    if (!f) return false;
    char * line = nullptr;
    size_t cap = 0;
    while (getline(&line, &cap, f) > 0) {
        ull start = 0, ino = 0;
        char devs[32];
        unsigned maj = 0, min = 0;
        if (sscanf(line, "%llx-%*x %*s %*s %31s %llu", &start, devs, &ino) < 3) continue;
        if (sscanf(devs, "%x:%x", &maj, &min) != 2) continue;
        for (size_t i = 0; i < starts.size(); i++)
            if (starts[i] == start) out[i] = std::make_pair(static_cast<ull>(makedev(maj, min)), ino);
    }
    free(line);
    fclose(f);
    return true;
}

/*
Opens each mapping's file by its path, keeping the descriptor only if its file is the mapped object. The kernel names a
mapping by the device and inode of the file it maps; on overlayfs, as in most containers, those are the underlying
file's, which `fstat` through the overlay does not give. So a file whose `fstat` gives other ones is mapped once more,
one page, and is the mapped object only if the kernel names that mapping as it names the first.
*/
std::vector<opened> open_matched(std::vector<mapping> const & ms) {
    static char const deleted[] = " (deleted)";
    size_t dl = sizeof(deleted) - 1;
    size_t page = static_cast<size_t>(sysconf(_SC_PAGESIZE));
    std::vector<opened> out(ms.size());
    std::vector<size_t> probed;
    std::vector<ull> starts;
    for (size_t i = 0; i < ms.size(); i++) {
        mapping const & m = ms[i];
        if (m.path.size() >= dl && m.path.compare(m.path.size() - dl, dl, deleted) == 0) continue;
        int fd = open(m.path.c_str(), O_RDONLY | O_CLOEXEC);
        if (fd == -1) continue;
        if (fstat(fd, &out[i].st) != 0 || !S_ISREG(out[i].st.st_mode)) {
            close(fd);
            continue;
        }
        out[i].fd = fd;
        if (static_cast<ull>(out[i].st.st_dev) == m.dev && static_cast<ull>(out[i].st.st_ino) == m.ino) continue;
        void * probe = out[i].st.st_size > 0 ? mmap(nullptr, page, PROT_READ, MAP_PRIVATE, fd, 0) : MAP_FAILED;
        if (probe == MAP_FAILED) {
            close(fd);
            out[i].fd = -1;
            continue;
        }
        probed.push_back(i);
        starts.push_back(static_cast<ull>(reinterpret_cast<uintptr_t>(probe)));
    }
    if (probed.empty()) return out;
    std::vector<std::pair<ull, ull>> ids;
    bool read = identities_at(starts, ids);
    for (size_t k = 0; k < probed.size(); k++) {
        size_t i = probed[k];
        munmap(reinterpret_cast<void *>(static_cast<uintptr_t>(starts[k])), page);
        if (!read || ids[k] != std::make_pair(ms[i].dev, ms[i].ino)) {
            close(out[i].fd);
            out[i].fd = -1;
        }
    }
    return out;
}

/* The SHA-256 of the bytes of `fd` from its start, as 64 lowercase hex digits; empty if a read fails. */
std::string sha256_hex(int fd) {
#ifdef LEAN_EMSCRIPTEN
    return std::string();
#else
    SHA256_CTX ctx;
    SHA256_Init(&ctx);
    std::vector<unsigned char> buf(1 << 20);
    ssize_t n;
    while ((n = read(fd, buf.data(), buf.size())) > 0) SHA256_Update(&ctx, buf.data(), static_cast<size_t>(n));
    if (n < 0) return std::string();
    unsigned char md[SHA256_DIGEST_LENGTH];
    SHA256_Final(md, &ctx);
    char hex[2 * SHA256_DIGEST_LENGTH + 1];
    for (size_t i = 0; i < SHA256_DIGEST_LENGTH; i++) snprintf(hex + 2 * i, 3, "%02x", md[i]);
    return std::string(hex, 2 * SHA256_DIGEST_LENGTH);
#endif
}

/* The bytes of `fd` from its start as a read record's `read`: `<count>:<FNV-1a 64, 16 hex digits>` (io.cpp's `fnv1a`);
empty if a read fails. */
std::string fnv_read(int fd) {
    uint64_t h = 0xcbf29ce484222325ULL;
    ull count = 0;
    std::vector<unsigned char> buf(1 << 20);
    ssize_t n;
    while ((n = read(fd, buf.data(), buf.size())) > 0) {
        for (ssize_t i = 0; i < n; i++) { h ^= buf[i]; h *= 0x100000001b3ULL; }
        count += static_cast<ull>(n);
    }
    if (n < 0) return std::string();
    char out[64];
    snprintf(out, sizeof(out), "%llu:%016llx", count, (unsigned long long)h);
    return out;
}

/* Whether the file of `fd` is module data (`CompactedRegion.read` maps it; the read record binds it as an `mmap`). */
bool is_module_data(int fd) {
    char head[5];
    ssize_t n = pread(fd, head, sizeof(head), 0);
    return n == static_cast<ssize_t>(sizeof(head)) && memcmp(head, "olean", sizeof(head)) == 0;
}

/* Binds each object mapped since the last scan, with the state's mutex held. */
void scan_new(runtime_state & s) {
    std::vector<mapping> maps;
    if (!read_maps(maps)) {
        s.loaded_ok = false;
        return;
    }
    std::vector<mapping> fresh;
    for (mapping const & m : maps)
        if (s.known.insert(std::make_pair(m.dev, m.ino)).second) fresh.push_back(m);
    std::vector<opened> files = open_matched(fresh);
    for (size_t i = 0; i < fresh.size(); i++) {
        mapping const & m = fresh[i];
        int fd = files[i].fd;
        if (fd == -1) {
            s.loaded.push_back({m.path, "mapping", "c", "unmatched", "", "", "0", ""});
            s.loaded_ok = false;
            continue;
        }
        if (is_module_data(fd)) {
            close(fd);
            continue;
        }
        std::string read = fnv_read(fd);
        close(fd);
        if (read.empty()) {
            s.loaded.push_back({m.path, "mapping", "c", "unmatched", "", "", "0", ""});
            s.loaded_ok = false;
            continue;
        }
        struct stat const & st = files[i].st;
        s.loaded.push_back({m.path, "dlopen", "c", state_of(st), std::to_string(static_cast<ull>(st.st_dev)),
                            std::to_string(static_cast<ull>(st.st_ino)), "0", read});
    }
}
#endif
}

extern "C" LEAN_EXPORT void lean_runtime_digest_startup() {
#if defined(__linux__)
    lock_guard<mutex> lock(state_mutex());
    runtime_state & s = state();
    if (s.measured) return;
    s.measured = true;
    auto start = std::chrono::steady_clock::now();
    s.toolchain = toolchain_dir();
    std::vector<mapping> maps;
    if (!read_maps(maps)) {
        s.unmatched = "/proc/self/maps";
        return;
    }
    std::vector<mapping> outside;
    for (mapping const & m : maps) {
        s.known.insert(std::make_pair(m.dev, m.ino));
        if (!under(s.toolchain, m.path)) outside.push_back(m);
    }
    std::vector<opened> files = open_matched(outside);
    std::vector<std::pair<std::string, std::string>> lines;
    for (size_t i = 0; i < outside.size(); i++) {
        mapping const & m = outside[i];
        int fd = files[i].fd;
        if (fd == -1) {
            if (s.unmatched.empty()) s.unmatched = m.path;
            continue;
        }
        std::string sha = sha256_hex(fd);
        close(fd);
        if (sha.empty()) {
            if (s.unmatched.empty()) s.unmatched = m.path;
            continue;
        }
        s.startup.emplace_back(m.path, stamp_of(files[i].st));
        lines.emplace_back(m.path, sha);
    }
    if (s.toolchain.empty() && s.unmatched.empty()) s.unmatched = "/proc/self/exe";
    std::sort(lines.begin(), lines.end());
    std::string text = "lean-runtime-digest 1\n";
    for (auto const & l : lines) text += l.first + "\t" + l.second + "\n";
#ifndef LEAN_EMSCRIPTEN
    SHA256(reinterpret_cast<unsigned char const *>(text.data()), text.size(), s.digest);
#endif
    s.digest_ok = s.unmatched.empty();
    s.nanos = static_cast<ull>(std::chrono::duration_cast<std::chrono::nanoseconds>(
        std::chrono::steady_clock::now() - start).count());
#endif
}

extern "C" LEAN_EXPORT void lean_runtime_after_load() {
#if defined(__linux__)
    lock_guard<mutex> lock(state_mutex());
    if (state().measured) scan_new(state());
#endif
}

/* `Lean.ModuleUsage.runtimeDigestOrUnmatched : IO (Except String ByteArray)`: the digest measured at startup, or the
first mapping that could not be matched (or why there is none). */
extern "C" LEAN_EXPORT obj_res lean_runtime_digest_get(obj_arg) {
    lock_guard<mutex> lock(state_mutex());
    runtime_state & s = state();
    if (!s.measured) return io_result_mk_ok(mk_except_err(mk_string("the runtime digest was not measured at startup")));
    if (!s.digest_ok) return io_result_mk_ok(mk_except_err(mk_string(s.unmatched)));
    object * r = lean_alloc_sarray(1, 32, 32);
    memcpy(lean_sarray_cptr(r), s.digest, 32);
    return io_result_mk_ok(mk_except_ok(r));
}

/* `Lean.ModuleUsage.runtimeSweepOk : IO Bool`: binds the objects mapped since the last scan; whether every object
mapped after startup matched its file and every file of the startup digest still has its stamp. */
extern "C" LEAN_EXPORT obj_res lean_runtime_sweep(obj_arg) {
#if defined(__linux__)
    lock_guard<mutex> lock(state_mutex());
    runtime_state & s = state();
    if (!s.measured || !s.digest_ok) return io_result_mk_ok(box(0));
    scan_new(s);
    bool ok = s.loaded_ok;
    for (auto const & f : s.startup) {
        struct stat st;
        if (stat(f.first.c_str(), &st) != 0 || !(stamp_of(st) == f.second)) {
            ok = false;
            break;
        }
    }
    return io_result_mk_ok(box(ok ? 1 : 0));
#else
    return io_result_mk_ok(box(0));
#endif
}

/* `Lean.ModuleUsage.loadedObjects : IO (Array (Array String))`: the read-record rows of the objects bound after
startup, after a scan for any mapped since the last one. */
extern "C" LEAN_EXPORT obj_res lean_runtime_loaded_objects(obj_arg) {
    lock_guard<mutex> lock(state_mutex());
    runtime_state & s = state();
#if defined(__linux__)
    if (s.measured) scan_new(s);
#endif
    object * arr = array_mk_empty();
    for (auto const & row : s.loaded) {
        object * r = array_mk_empty();
        for (auto const & field : row) r = lean_array_push(r, mk_string(field));
        arr = lean_array_push(arr, r);
    }
    return io_result_mk_ok(arr);
}

/* `Lean.ModuleUsage.runtimeDigestNanos : IO Nat`: how long the startup measurement took. */
extern "C" LEAN_EXPORT obj_res lean_runtime_digest_nanos(obj_arg) {
    lock_guard<mutex> lock(state_mutex());
    return io_result_mk_ok(lean_uint64_to_nat(state().nanos));
}
}
