/*
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
*/
#pragma once
#include <lean/lean.h>

namespace lean {
// The nonzero bits in the UInt32 returned by lean_source_watch_stop.
enum class source_watch_reason : uint32_t {
    compacted      = 1u << 0,
    own_file       = 1u << 1,
    process        = 1u << 2,
    opaque_library = 1u << 3,
};

void source_watch_note_reason(source_watch_reason reason);
void source_watch_note_compacted(b_lean_obj_arg source);

// Use the caller's stat if it has one. Only use the path check for APIs that
// do not expose the opened descriptor (e.g. LLVM's file buffer reader).
LEAN_EXPORT void source_watch_note_file(uint64_t device, uint64_t inode);
LEAN_EXPORT void source_watch_note_fd(int fd);
LEAN_EXPORT void source_watch_note_path(char const * path);

// An unchecked library can execute code before the loader returns. A watch
// overlapping the load is opaque, and a successful load affects future watches.
class source_watch_opaque_load {
    bool m_loaded = false;
public:
    LEAN_EXPORT source_watch_opaque_load();
    source_watch_opaque_load(source_watch_opaque_load const &) = delete;
    source_watch_opaque_load & operator=(source_watch_opaque_load const &) = delete;
    LEAN_EXPORT ~source_watch_opaque_load();
    void loaded() { m_loaded = true; }
};
}
