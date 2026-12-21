/*
Copyright (c) 2026 Lean FRO, LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.

Author: Julia M. Himmel
*/

/*
Compiles all of mimalloc (`static.c`) together with the runtime's small-object allocation entry
point in a single translation unit so that mimalloc's allocation fast path inlines into it:
compiled Lean code reaches the allocator, including the heartbeat update, with a single call.
`static.c` must come first so that mimalloc's headers configure themselves from this variant's
`MI_*` flags (see `add_mimalloc_variant` in `CMakeLists.txt`) before `lean/mimalloc.h` is seen.
*/
#include <static.c>

// mimalloc's `atomic.h` already defined `_Atomic` for C++; `lean.h` redefines it identically
#undef _Atomic

#include <lean/lean.h>
#include "runtime/alloc.h"
#include "runtime/debug.h"

/* The initial cache value is mimalloc's read-only empty theap — the same sentinel mimalloc uses
   for its own default-theap thread-local: its free-page lookup always misses, routing allocations
   into the generic path, which handles an uninitialized theap. This keeps the fast path free of
   an initialization check while threads that skip `lean_mi_theap_cache_init` stay correct. The
   sentinel is internal to mimalloc but part of this translation unit. */
#ifdef _MSC_VER
extern "C" __declspec(thread) lean_runtime_tls lean_g_tls = { 0, (mi_theap_t*)&_mi_theap_empty };
#else
extern "C" __thread lean_runtime_tls lean_g_tls = { 0, (mi_theap_t*)&_mi_theap_empty };
#endif

extern "C" void lean_mi_theap_cache_init(void) {
    lean_g_tls.mi_theap_default = mi_theap_get_default();
}

extern "C" LEAN_EXPORT LEAN_ATTR_MALLOC lean_object * lean_alloc_small_object_core(unsigned sz) {
    lean_runtime_tls * tls = &lean_g_tls;
    tls->heartbeat++;
    lean_assert(sz > 0 && sz % LEAN_OBJECT_SIZE_DELTA == 0 && sz <= MI_SMALL_SIZE_MAX);
    /* Feeding the cached theap into mimalloc saves the load of mimalloc's own thread-local: the
       heartbeat update and the theap read share one TLS address computation. */
    void * mem = mi_theap_malloc_small(tls->mi_theap_default, sz);
    if (LEAN_UNLIKELY(mem == NULL)) lean_internal_panic_out_of_memory();
    lean_object * o = (lean_object *)mem;
    /* `m_cs_sz` must be the exact (aligned) requested size, not mimalloc's potentially larger
       block size: `lean_small_object_size` and `leangz` rely on it. */
    o->m_cs_sz = sz;
    return o;
}

/* The usage recorder's heap (`lean --usage`, LINUX-2693 and LINUX-4034's c-heartbeats): between
   `lean_usage_heap_enter` and `lean_usage_heap_leave`, this thread's Lean objects, small and large,
   come from its theap of this heap instead of its default theap. The recorders allocate there and
   keep there what they record, so a compile with recording on hands its own objects the same
   blocks, in the same order, as one with recording off: addresses decide work wherever a cache or
   a hash map is keyed by an object's address, and with it the heartbeats the work counts. Nested
   calls stay in the heap until the outermost leave.

   The heap allocates only in an arena of its own, so it takes no pages from the arenas the
   compile's heap uses, which would move the compile's later pages. `initialize_alloc` makes it at
   startup with recording on or off alike: the reservation is address space only, committed as the
   recorders use it, and reserving it later would move the compile's later arenas. Where the
   reservation fails, the heap shares the compile's arenas. */
static constexpr size_t usage_arena_size = size_t(64) << 30;
static mi_heap_t * g_usage_heap = nullptr;

extern "C" void lean_usage_heap_init(void) {
    if (g_usage_heap) return;
    mi_arena_id_t arena;
    if (mi_reserve_os_memory_ex(usage_arena_size, /* commit */ false, /* allow_large */ false, /* exclusive */ true,
                                &arena) == 0)
        g_usage_heap = mi_heap_new_in_arena(arena);
    if (!g_usage_heap) g_usage_heap = mi_heap_new();
}

static mi_heap_t * usage_heap() {
    // `initialize_alloc` makes it; a host that skips that gets it on first use
    if (LEAN_UNLIKELY(g_usage_heap == nullptr)) lean_usage_heap_init();
    return g_usage_heap;
}

struct usage_heap_tls {
    unsigned depth;
    mi_theap_t * theap;
    mi_theap_t * saved_lean;
    mi_theap_t * saved_mi;
};
static thread_local usage_heap_tls g_usage_heap_tls = { 0, nullptr, nullptr, nullptr };

extern "C" LEAN_EXPORT void lean_usage_heap_enter(void) {
    usage_heap_tls & t = g_usage_heap_tls;
    if (t.depth++ > 0) return;
    if (t.theap == nullptr) t.theap = mi_heap_theap(usage_heap());
    t.saved_lean = lean_g_tls.mi_theap_default;
    lean_g_tls.mi_theap_default = t.theap;
    t.saved_mi = mi_theap_set_default(t.theap);
}

extern "C" LEAN_EXPORT void lean_usage_heap_leave(void) {
    usage_heap_tls & t = g_usage_heap_tls;
    lean_assert(t.depth > 0);
    if (--t.depth > 0) return;
    lean_g_tls.mi_theap_default = t.saved_lean;
    mi_theap_set_default(t.saved_mi);
}

extern "C" LEAN_EXPORT bool lean_usage_heap_owns(void const * p) {
    return mi_heap_of(p) == usage_heap();
}
