/*
Copyright (c) 2026 Lean FRO. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.

Author: Sami Jawhar
*/
#include <lean/lean.h>
#if !defined(LEAN_WINDOWS) && !defined(LEAN_EMSCRIPTEN)
#include <cstring>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include "runtime/io.h"
#endif

/* Lake.EarlyReads.openRegular? (path : @& FilePath) : BaseIO (Option IO.FS.Handle) */
extern "C" LEAN_EXPORT lean_obj_res lake_open_regular(b_lean_obj_arg path) {
#if defined(LEAN_WINDOWS) || defined(LEAN_EMSCRIPTEN)
    // Neither has an open that is sure not to wait.
    return lean_box(0);
#else
    char const * name = lean_string_cstr(path);
    if (strlen(name) != lean_string_size(path) - 1) return lean_box(0);
    // Opening a FIFO, even for a moment, would let a writer go on that waits for its reader.
    struct stat info;
    if (stat(name, &info) != 0 || !S_ISREG(info.st_mode)) return lean_box(0);
    // Another file can take the path after `stat`, so the open must not wait either, and only the
    // descriptor tells what it opened.
    int fd = open(name, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY);
    if (fd == -1) return lean_box(0);
    FILE * stream = nullptr;
    if (fstat(fd, &info) == 0 && S_ISREG(info.st_mode)) stream = fdopen(fd, "r");
    if (!stream) {
        close(fd);
        return lean_box(0);
    }
    lean_object * some = lean_alloc_ctor(1, 1, 0);
    lean_ctor_set(some, 0, lean::io_wrap_handle(stream));
    return some;
#endif
}
