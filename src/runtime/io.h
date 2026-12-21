/*
Copyright (c) 2019 Microsoft Corporation. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.

Author: Leonardo de Moura
*/
#pragma once
#include <errno.h>
#include <stdio.h>
#include <string>
#include <lean/lean.h>

namespace lean {
inline lean_obj_res io_result_mk_ok(lean_obj_arg a) { return lean_io_result_mk_ok(a); }
inline lean_obj_res io_result_mk_error(lean_obj_arg e) { return lean_io_result_mk_error(e); }
LEAN_EXPORT lean_obj_res io_result_mk_error(char const * msg);
LEAN_EXPORT lean_obj_res io_result_mk_error(std::string const & msg);
inline lean_obj_res decode_io_error(int errnum, b_lean_obj_arg fname) { return lean_decode_io_error(errnum, fname); }
inline lean_obj_res decode_uv_error(int errnum, b_lean_obj_arg fname) { return lean_decode_uv_error(errnum, fname); }
inline lean_obj_res io_result_mk_uv_error(int errnum) { return io_result_mk_error(decode_uv_error(errnum, nullptr)); }
inline lean_obj_res io_result_mk_enomem() { return io_result_mk_error(decode_io_error(ENOMEM, nullptr)); }
LEAN_EXPORT lean_obj_res mk_embedded_nul_error(b_lean_obj_arg str);
LEAN_EXPORT lean_obj_res io_wrap_handle(FILE * hfile);
/* The read record of a compile (`IO.startReadRecord`, see io.cpp): records `path` as read, or the program `cmd` that a
   spawn runs (with the child's working directory `cwd`, or null); all do nothing unless the record was started. Every
   runtime primitive that opens, reads, stats, lists or loads a path for Lean code calls `lean_io_record_read` just
   before it, and `lean_io_record_opened` just after an `open` of the path gave `fd`, so that no public API reads a path
   the record does not see. */
extern "C" LEAN_EXPORT void lean_io_record_read(char const * path);
extern "C" LEAN_EXPORT void lean_io_record_opened(char const * path, int fd);
extern "C" LEAN_EXPORT void lean_io_record_spawn(char const * cmd, char const * cwd);
void initialize_io();
void finalize_io();
}
