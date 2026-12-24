/*
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
*/
#pragma once
#include <lean/lean.h>

/* The host files that run a compile (`runtimeDigest`, `doc/dev/usage-trace.md` C3): measured once at startup, before
   any plugin loads (`lean_runtime_digest_startup`), and bound again after each load of the library `path`
   (`lean_runtime_after_load`). */
extern "C" LEAN_EXPORT void lean_runtime_digest_startup();
extern "C" LEAN_EXPORT void lean_runtime_after_load(char const * path);
/* The import loader mapped module data (an `.olean`, which the read record binds as an `mmap`) at `start` (`mapped`
   true), or is about to unmap it (false): the end-of-compile scan leaves such a mapping out without opening its file. */
extern "C" LEAN_EXPORT void lean_runtime_module_data(void const * start, bool mapped);
