import Lean
import Lean.Util.ModuleUsage

/-! LINUX-2676 W-0: Classify string externs by argument type and exercise byte reads in the interpreter. -/

open Lean Elab Command

private inductive ReadClass where
  | range | whole | none
  deriving Repr

private def classes : List (ReadClass × List String) := [
  (.none, ["lean_string_utf8_at_end", "lean_string_length", "lean_string_utf8_byte_size",
    "lean_string_isempty", "lean_string_mark_linear", "lean_string_propagate_mark",
    "lean_substring_isempty", "lean_substring_extract", "lean_source_watch_start",
    "lean_source_watch_start_frontend", "lean_source_watch_defer_trivia"]),
  (.range, ["lean_string_utf8_get", "lean_string_utf8_get_fast", "lean_string_utf8_get_opt",
    "lean_string_utf8_get_bang", "lean_string_utf8_next", "lean_string_utf8_next_fast",
    "lean_string_utf8_prev", "lean_string_get_byte_fast", "lean_string_uget_byte_fast",
    "lean_string_is_valid_pos", "lean_string_utf8_extract", "lean_string_utf8_extract_fast",
    "lean_string_utf8_set", "lean_string_memcmp", "lean_slice_hash", "lean_slice_dec_lt",
    "lean_substring_tostring", "lean_substring_get", "lean_substring_prev", "lean_substring_front",
    "lean_substring_beq", "lean_substring_drop", "lean_substring_all", "lean_substring_takewhile",
    "lean_string_nextwhile", "lean_string_front", "lean_string_posof", "lean_string_offsetofpos",
    "lean_string_isprefixof", "lean_string_contains", "lean_string_any"]),
  -- The unnoted readers are private to parser trivia and the frontend's record walk.
  (.none, ["lean_source_watch_get_unnoted", "lean_source_watch_next_unnoted",
    "lean_source_watch_get_byte_unnoted"]),
  (.range, ["lean_source_watch_note_trivia"]),
  (.whole, ["lean_string_to_utf8", "lean_string_data", "lean_string_hash", "lean_string_dec_eq",
    "lean_string_dec_lt", "lean_string_compare", "lean_string_append", "lean_string_push",
    "lean_string_pushn", "lean_string_foldl", "lean_string_capitalize", "lean_string_trim",
    "lean_string_drop", "lean_string_dropright", "lean_string_intercalate",
    "lean_io_prim_handle_put_str", "lean_io_getenv", "lean_io_timeit", "lean_io_allocprof",
    "lean_panic_fn_borrowed", "lean_dbg_trace", "lean_dbg_trace_if_shared",
    "lean_profileit", "lean_internal_enable_debug", "lean_idbg_client_loop",
    "lean_dynlib_get", "lean_dynlib_load_recorded", "lean_run_mod_init_core",
    "lean_mk_antiquot_formatter", "lean_mk_antiquot_parenthesizer",
    "lean_cadical_solver_is_valid_option", "lean_cadical_solver_is_preprocessing_option",
    "lean_cadical_solver_is_valid_long_option", "lean_cadical_solver_get", "lean_cadical_solver_set",
    "lean_cadical_solver_set_long_option", "lean_cadical_solver_is_valid_configuration",
    "lean_cadical_solver_configure", "lean_cadical_solver_limit", "lean_cadical_solver_is_valid_limit",
    "lean_uv_dns_get_info", "lean_uv_pton_v4", "lean_uv_pton_v6", "lean_uv_set_process_title",
    "lean_uv_chdir", "lean_uv_os_getenv", "lean_uv_os_setenv", "lean_uv_os_unsetenv",
    "lean_windows_get_next_transition", "lean_llvm_create_module", "lean_llvm_write_bitcode_to_file",
    "lean_llvm_add_function", "lean_llvm_get_named_function", "lean_llvm_add_global",
    "lean_llvm_get_named_global", "lean_llvm_build_global_string", "lean_llvm_const_string",
    "lean_llvm_append_basic_block_in_context", "lean_llvm_build_call2", "lean_llvm_build_alloca",
    "lean_llvm_build_gep2", "lean_llvm_build_inbounds_gep2",
    "lean_llvm_build_load2", "lean_llvm_build_sext", "lean_llvm_build_zext",
    "lean_llvm_build_sext_or_trunc", "lean_llvm_build_ptr_to_int", "lean_llvm_build_mul",
    "lean_llvm_build_add", "lean_llvm_build_sub", "lean_llvm_build_not", "lean_llvm_build_icmp",
    "lean_llvm_print_module_to_file", "lean_llvm_create_memory_buffer_with_contents_of_file",
    "lean_llvm_get_target_from_triple", "lean_llvm_create_target_machine",
    "lean_llvm_target_machine_emit_to_file", "lean_llvm_create_string_attribute"])
]

private partial def takesString : Expr → Bool
  | .forallE _ domain body _ =>
    let head := domain.cleanupAnnotations.getAppFn
    head.isConstOf ``String || head.isConstOf ``String.Slice || head.isConstOf ``Substring.Raw || takesString body
  | .mdata _ body => takesString body
  | _ => false

set_option maxHeartbeats 0 in
run_cmd do
  let env ← getEnv
  let mut errors : Array String := #[]
  for (name, info) in env.constants do
    if isExtern env name && takesString info.type then
      match getExternNameFor env `c name with
      | none =>
        errors := errors.push s!"{name} has no classified C symbol"
      | some sym =>
        let count := classes.foldl (fun n (_, symbols) => n + symbols.count sym) 0
        unless count == 1 do
          errors := errors.push s!"{name} ({sym}) needs exactly one read class (found {count})"
  unless errors.isEmpty do
    let sorted := errors.qsort (· < ·)
    throwError "W-0 inventory:\n{"\n".intercalate sorted.toList}"
  liftIO <| IO.println "W-0: classified String, String.Slice and Substring.Raw externs"

private def offsets (bytes : ByteArray) : List Nat :=
  (List.range (8 * bytes.size)).filter fun i =>
    (bytes[i / 8]! &&& ((1 : UInt8) <<< UInt8.ofNat (i % 8))) != 0

@[noinline] private def sampleIO (source name : String) (read : IO α) (want : List Nat) : IO α := do
  -- At r22 these declarations are absent. That is a missing watch seam, not
  -- evidence that any of the byte assertions below failed.
  ModuleUsage.startSourceWatch source ""
  let result ← read
  let (bitmap, flags) ← ModuleUsage.stopSourceWatch
  let got := offsets bitmap
  unless got == want && flags == 0 do
    throw <| IO.userError s!"W-0 {name}: bytes {got}, expected {want}, flags {flags}"
  IO.println s!"{name}: {got}"
  return result

@[noinline] private def sample [BEq α] (source name : String)
    (read : Unit → α) (value : α) (want : List Nat) : IO Unit := do
  -- Fetch the callback inside the watch so the compiler cannot evaluate it before the watch starts.
  let readRef ← IO.mkRef read
  let result ← sampleIO source name (do
    let read ← readRef.get
    pure (read ())) want
  unless result == value do
    throw <| IO.userError s!"W-0 {name}: unexpected result of the primitive"

set_option linter.deprecated false in
#eval show IO Unit from do
  let input ← IO.mkRef "xé😀z"
  let source ← input.get
  let other := String.ofList source.toList
  if ptrEq source other then throw <| IO.userError "W-0: test strings share storage"
  let pos : String.Pos.Raw := ⟨1⟩
  let wide : String.Pos.Raw := ⟨3⟩
  let stop : String.Pos.Raw := ⟨7⟩
  let slice := source.slice! (source.pos! pos) (source.pos! stop)
  let smaller := other.slice! (other.pos! pos) (other.pos! wide)
  let raw : Substring.Raw := ⟨source, pos, stop⟩
  let otherRaw : Substring.Raw := ⟨other, pos, stop⟩
  let allBytes := List.range 8
  let sliceBytes := [1, 2, 3, 4, 5, 6]
  let digest := hash "é😀"
  sample source "lean_string_utf8_at_end" (fun _ => pos.atEnd source) false []
  sample source "lean_string_length" (fun _ => source.length) 4 []
  sample source "lean_string_utf8_byte_size" (fun _ => source.utf8ByteSize) 8 []
  sample source "lean_string_isempty" (fun _ => String.Internal.isEmpty source) false []
  sample source "lean_string_utf8_get" (fun _ => pos.get source) 'é' [1, 2]
  sample source "lean_string_utf8_get_opt" (fun _ => wide.get? source) (some '😀') [3, 4, 5, 6]
  sample source "lean_string_utf8_get_bang" (fun _ => wide.get! source) '😀' [3, 4, 5, 6]
  sample source "lean_string_utf8_next" (fun _ => (wide.next source).byteIdx) 7 [3]
  sample source "lean_string_utf8_prev" (fun _ => (stop.prev source).byteIdx) 3 [3, 4, 5, 6]
  sample source "lean_string_is_valid_pos" (fun _ => pos.isValid source) true [1]
  sample source "lean_string_utf8_extract" (fun _ => pos.extract source stop) "é😀" sliceBytes
  sample source "lean_string_hash" (fun _ => hash source) (hash other) allBytes
  sample source "lean_string_dec_eq" (fun _ => decide (source = other)) true allBytes
  sample source "lean_string_dec_lt" (fun _ => decide (source < other)) false allBytes
  sample source "lean_string_compare" (fun _ => compare source other) .eq allBytes
  sample source "lean_string_append" (fun _ => "p" ++ source) "pxé😀z" allBytes
  sample source "lean_string_to_utf8" (fun _ => source.toByteArray.data) other.toByteArray.data allBytes
  sample source "lean_string_push" (fun _ => source.push '!') "xé😀z!" allBytes
  sample source "lean_string_pushn" (fun _ => String.Internal.pushn source '!' 2) "xé😀z!!" allBytes
  sample source "lean_string_foldl" (fun _ => String.Internal.foldl String.push "" source) "xé😀z" allBytes
  sample source "lean_string_capitalize" (fun _ => String.Internal.capitalize source) "Xé😀z" allBytes
  sample source "lean_string_trim" (fun _ => String.Internal.trim source) "xé😀z" allBytes
  sample source "lean_string_drop" (fun _ => String.Internal.drop source 1) "é😀z" allBytes
  sample source "lean_string_dropright" (fun _ => String.Internal.dropRight source 1) "xé😀" allBytes
  sample source "lean_string_intercalate" (fun _ => String.Internal.intercalate source ["p", "q"]) "pxé😀zq" allBytes
  sample source "lean_string_front" (fun _ => String.Internal.front source) 'x' [0]
  sample source "lean_string_any" (fun _ => String.Internal.any source (· == 'x')) true [0]
  sample source "lean_string_contains" (fun _ => String.Internal.contains source 'x') true [0]
  sample source "lean_string_isprefixof" (fun _ => String.Internal.isPrefixOf "x" source) true [0]
  sample source "lean_string_nextwhile" (fun _ => (String.Internal.nextWhile source (· == 'x') 0).byteIdx) 1 [0, 1, 2]
  sample source "lean_string_utf8_set" (fun _ => String.Pos.Raw.set source pos 'E') "xE😀z" allBytes
  sample source "lean_string_memcmp" (fun _ => String.Pos.Raw.substrEq source pos other pos 2) true [1, 2]
  sample source "lean_slice_hash" (fun _ => hash slice) digest sliceBytes
  sample source "lean_slice_dec_lt" (fun _ => decide (slice < smaller)) false [1, 2]
  sample source "lean_substring_isempty" (fun _ => Substring.Raw.Internal.isEmpty raw) false []
  sample source "lean_substring_get" (fun _ => Substring.Raw.Internal.get raw 0) 'é' [1, 2]
  sample source "lean_substring_prev" (fun _ => (Substring.Raw.Internal.prev raw ⟨2⟩).byteIdx) 0 [1, 2]
  sample source "lean_substring_front" (fun _ => Substring.Raw.Internal.front raw) 'é' [1, 2]
  sample source "lean_substring_tostring" (fun _ => Substring.Raw.Internal.toString raw) "é😀" sliceBytes
  sample source "lean_substring_extract" (fun _ => (Substring.Raw.Internal.extract raw 0 ⟨2⟩).bsize) 2 []
  sample source "lean_substring_beq" (fun _ => Substring.Raw.Internal.beq raw otherRaw) true [1, 2, 3, 4, 5, 6, 7]
  sample source "lean_substring_takewhile" (fun _ => (Substring.Raw.Internal.takeWhile raw (· == 'é')).bsize)
    2 sliceBytes
  sample source "lean_substring_drop" (fun _ => (Substring.Raw.Internal.drop raw 1).bsize) 4 [1]
  sample source "lean_substring_all" (fun _ => Substring.Raw.Internal.all raw (· != 'z')) true [1, 2, 3, 4, 5, 6, 7]
  sample source "unwatched String.get" (fun _ => pos.get other) 'é' []
  IO.FS.withTempFile fun handle _ =>
    sampleIO source "lean_io_prim_handle_put_str" (handle.putStr source) allBytes

private def checkLinebreak (map : FileMap) (trailingSource : String)
    (start stop : Nat) (expected : Bool) : IO Unit := do
  let env ← mkEmptyEnvironment
  let ctx := Parser.InputContext.mk map.source "<linebreak>" (fileMap := map)
  let p : String.Pos.Raw := ⟨start⟩
  let leading : Substring.Raw := ⟨trailingSource, p, p⟩
  let trailing : Substring.Raw := ⟨trailingSource, p, ⟨stop⟩⟩
  let stx := Syntax.atom (.original leading p trailing p) ""
  let s := (Parser.mkParserState ctx.inputString).pushSyntax stx
  let pmctx : Parser.ParserModuleContext := { env, options := {} }
  let plain := (Parser.checkLinebreakBefore).fn.run ctx pmctx (Parser.getTokenTable env) s
  let observe : Parser.Parser := ⟨{}, fun c s =>
    if c.savedPos?.isSome == expected then s else s.mkError "wrong saved position"⟩
  let positioned := (Parser.withPositionAfterLinebreak observe).fn.run ctx pmctx (Parser.getTokenTable env) s
  unless (!plain.hasError) == expected && !positioned.hasError do
    throw <| IO.userError s!"linebreak: wrong result for [{start}, {stop})"

#eval show IO Unit from do
  let internal := FileMap.ofString "x\ny"
  checkLinebreak internal internal.source 0 1 false
  checkLinebreak internal internal.source 1 2 true
  checkLinebreak internal internal.source 2 3 false
  let final := FileMap.ofString "x\n"
  checkLinebreak final final.source 1 2 true
  checkLinebreak final final.source 2 2 false
  let noNewline := FileMap.ofString "xy"
  checkLinebreak noNewline noNewline.source 1 2 false
  ModuleUsage.startSourceWatch final.source ""
  try
    checkLinebreak noNewline final.source 1 2 true
  finally
    let (bitmap, _) ← ModuleUsage.stopSourceWatch
    unless (offsets bitmap).contains 1 do
      throw <| IO.userError "linebreak: did not record the aliased trailing string read"
  checkLinebreak final noNewline.source 1 2 false
