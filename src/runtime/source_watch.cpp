/*
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
*/
#include <cerrno>
#include <cstring>
#include <mutex>
#include <optional>
#include <sys/stat.h>
#include <uv.h>
#include <vector>
#include "runtime/io.h"
#include "runtime/source_watch.h"
#include "runtime/utf8.h"

#ifdef _WIN32
static std::atomic<lean_object *> lean_source_watch_current{nullptr};
extern "C" LEAN_EXPORT lean_object * lean_source_watch_target() {
    return lean_source_watch_current.load(std::memory_order_relaxed);
}
#else
extern "C" {
LEAN_EXPORT std::atomic<lean_object *> lean_source_watch_current{nullptr};
}
#endif

namespace lean {
namespace {
struct file_identity {
    uint64_t device;
    uint64_t inode;
    bool operator==(file_identity const &) const = default;
};

std::mutex g_watch_mutex;
// Protected by g_watch_mutex, including updates to the atomic target and
// access to the owned String and ByteArray. The fast path never dereferences the target.
lean_object * g_bitmap = nullptr;
std::atomic<bool> g_production{false};
struct trivia_scan {
    size_t start, stop, observed;
};
std::vector<trivia_scan> g_trivia;
size_t g_size = 0;
uint32_t g_flags = 0;
std::optional<file_identity> g_file, g_symlink;
size_t g_opaque_loads = 0;
bool g_opaque_loaded = false;

constexpr uint32_t reason_bit(source_watch_reason reason) {
    return static_cast<uint32_t>(reason);
}

std::optional<file_identity> file_id(int status, uv_fs_t & req) {
    std::optional<file_identity> id;
    if (status == 0) id = file_identity{req.statbuf.st_dev, req.statbuf.st_ino};
    uv_fs_req_cleanup(&req);
    return id;
}

void set_source_file(b_lean_obj_arg path) {
    char const * name = lean_string_cstr_raw(path);
    size_t size = lean_string_size(path) - 1;
    if (size == 0 || std::memchr(name, 0, size)) return;
    uv_fs_t req;
#ifndef LEAN_WINDOWS
    int status = uv_fs_lstat(nullptr, &req, name, nullptr);
    bool is_link = status == 0 && S_ISLNK(req.statbuf.st_mode);
    g_file = file_id(status, req);
    if (!is_link) return;
    g_symlink = g_file;
#endif
    g_file = file_id(uv_fs_stat(nullptr, &req, name, nullptr), req);
}

void note_file(std::optional<file_identity> const & id) {
    if (id && (id == g_file || id == g_symlink))
        g_flags |= reason_bit(source_watch_reason::own_file);
}
}

static lean_obj_res start_watch(b_lean_obj_arg source, b_lean_obj_arg path, bool production) {
    std::lock_guard lock(g_watch_mutex);
    if (g_bitmap) return io_result_mk_error("a source watch is already active");

    g_size = lean_string_size(source) - 1;
    size_t bytes = g_size / 8 + (g_size % 8 != 0);
    g_bitmap = lean_alloc_sarray(1, bytes, bytes);
    std::memset(lean_sarray_cptr(g_bitmap), 0, bytes);
    g_flags = g_opaque_loaded || g_opaque_loads ? reason_bit(source_watch_reason::opaque_library) : 0;
    set_source_file(path);

    // The watching thread may differ from the stopping thread, and the extra
    // reference also prevents in-place string updates during the watch.
    lean_mark_mt(source);
    lean_inc_ref(source);
    g_production.store(production, std::memory_order_relaxed);
    lean_source_watch_current.store(source, std::memory_order_relaxed);
    return lean_io_result_mk_ok(lean_box(0));
}

extern "C" LEAN_EXPORT lean_obj_res lean_source_watch_start(b_lean_obj_arg source, b_lean_obj_arg path) {
    return start_watch(source, path, false);
}

extern "C" LEAN_EXPORT lean_obj_res lean_source_watch_start_frontend(b_lean_obj_arg source, b_lean_obj_arg path) {
    return start_watch(source, path, true);
}

static void note_range(size_t begin, size_t end);

// The frontend passes ordered, disjoint comment ranges. Both endpoints must match.
static bool replayed(trivia_scan const & scan, b_lean_obj_arg comments) {
    size_t lo = 0, hi = lean_array_size(comments);
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        lean_object * range = lean_array_get_core(comments, mid);
        size_t start = lean_unbox(lean_ctor_get(range, 0));
        if (start < scan.start) lo = mid + 1;
        else if (scan.start < start) hi = mid;
        else return lean_unbox(lean_ctor_get(range, 1)) == scan.stop;
    }
    return false;
}

static lean_obj_res stop_watch(bool production, b_lean_obj_arg comments) {
    lean_object * source;
    lean_object * bitmap;
    uint32_t flags;
    {
        std::lock_guard lock(g_watch_mutex);
        if (!g_bitmap) return io_result_mk_error("no source watch is active");
        if (g_production.load(std::memory_order_relaxed) != production)
            return io_result_mk_error("this source watch belongs to the frontend");
        if (production) {
            for (auto const & scan : g_trivia)
                if (!replayed(scan, comments)) note_range(scan.start, scan.observed);
            g_trivia.clear();
        }
        source = lean_source_watch_current.exchange(nullptr, std::memory_order_relaxed);
        bitmap = g_bitmap;
        flags = g_flags;
        g_bitmap = nullptr;
        g_file.reset();
        g_symlink.reset();
    }
    lean_dec_ref(source);
    lean_object * pair = lean_alloc_ctor(0, 2, 0);
    lean_ctor_set(pair, 0, bitmap);
    lean_ctor_set(pair, 1, lean_box_uint32(flags));
    return lean_io_result_mk_ok(pair);
}

extern "C" LEAN_EXPORT lean_obj_res lean_source_watch_stop() {
    return stop_watch(false, nullptr);
}

extern "C" LEAN_EXPORT lean_obj_res lean_source_watch_stop_frontend(b_lean_obj_arg comments) {
    return stop_watch(true, comments);
}

extern "C" LEAN_EXPORT uint8_t lean_source_watch_defer_trivia(b_lean_obj_arg source) {
    return lean_source_watch_matches(source) && g_production.load(std::memory_order_relaxed);
}

static void note_range(size_t begin, size_t end) {
    if (end > g_size) end = g_size;
    if (begin >= end) return;
    uint8_t * bytes = lean_sarray_cptr(g_bitmap);
    size_t first = begin / 8;
    size_t last = (end - 1) / 8;
    unsigned low = 0xffu << (begin % 8);
    unsigned high = 0xffu >> (7 - (end - 1) % 8);
    if (first == last) {
        bytes[first] |= low & high;
    } else {
        bytes[first] |= low;
        std::memset(bytes + first + 1, 0xff, last - first - 1);
        bytes[last] |= high;
    }
}

extern "C" LEAN_EXPORT lean_obj_res lean_source_watch_note_trivia(
    b_lean_obj_arg source, b_lean_obj_arg begin, b_lean_obj_arg stop, b_lean_obj_arg observed,
    uint8_t replayable, lean_obj_arg result) {
    std::lock_guard lock(g_watch_mutex);
    if (lean_source_watch_target() == source && lean_is_scalar(begin)) {
        size_t start = lean_unbox(begin);
        size_t end = lean_is_scalar(observed) ? lean_unbox(observed) : g_size;
        if (replayable && g_production.load(std::memory_order_relaxed) && lean_is_scalar(stop))
            g_trivia.push_back({start, lean_unbox(stop), end});
        else
            note_range(start, end);
    }
    return result;
}

extern "C" LEAN_EXPORT void lean_source_watch_note_range_cold(b_lean_obj_arg source, size_t begin, size_t end) {
    std::lock_guard lock(g_watch_mutex);
    if (lean_source_watch_target() == source) note_range(begin, end);
}

extern "C" LEAN_EXPORT void lean_source_watch_note_utf8(b_lean_obj_arg source, size_t i, size_t limit, unsigned char c) {
    if (i >= limit) return;
    size_t width = get_utf8_first_byte_opt(c).value_or(1);
    // A truncated sequence only inspects its lead byte. The bitmap excludes the terminating NUL.
    lean_source_watch_note_range_cold(source, i, i + (width <= limit - i ? width : 1));
}

static void note_reason(source_watch_reason reason) {
    std::lock_guard lock(g_watch_mutex);
    if (g_bitmap) g_flags |= reason_bit(reason);
}

void source_watch_note_reason(source_watch_reason reason) {
    if (lean_source_watch_target()) note_reason(reason);
}

extern "C" LEAN_EXPORT void lean_source_watch_note_opaque_cold() {
    note_reason(source_watch_reason::opaque_library);
}

void source_watch_note_compacted(b_lean_obj_arg source) {
    if (!lean_source_watch_matches(source)) return;
    std::lock_guard lock(g_watch_mutex);
    if (lean_source_watch_target() == source) {
        g_flags |= reason_bit(source_watch_reason::compacted);
        note_range(0, g_size);
    }
}

void source_watch_note_file(uint64_t device, uint64_t inode) {
    if (!lean_source_watch_target()) return;
    std::lock_guard lock(g_watch_mutex);
    note_file(file_identity{device, inode});
}

void source_watch_note_fd(int fd) {
    if (fd < 0 || !lean_source_watch_target()) return;
    std::lock_guard lock(g_watch_mutex);
    if ((!g_file && !g_symlink) || (g_flags & reason_bit(source_watch_reason::own_file))) return;
    int saved_errno = errno;
    uv_fs_t req;
    note_file(file_id(uv_fs_fstat(nullptr, &req, fd, nullptr), req));
    errno = saved_errno;
}

void source_watch_note_path(char const * path) {
    if (!lean_source_watch_target()) return;
    std::lock_guard lock(g_watch_mutex);
    if ((!g_file && !g_symlink) || (g_flags & reason_bit(source_watch_reason::own_file))) return;
    int saved_errno = errno;
    uv_fs_t req;
    note_file(file_id(uv_fs_stat(nullptr, &req, path, nullptr), req));
    errno = saved_errno;
}

source_watch_opaque_load::source_watch_opaque_load() {
    std::lock_guard lock(g_watch_mutex);
    ++g_opaque_loads;
    if (g_bitmap) g_flags |= reason_bit(source_watch_reason::opaque_library);
}

source_watch_opaque_load::~source_watch_opaque_load() {
    std::lock_guard lock(g_watch_mutex);
    --g_opaque_loads;
    g_opaque_loaded |= m_loaded;
}
}
