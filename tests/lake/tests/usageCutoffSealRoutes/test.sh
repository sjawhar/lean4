#!/usr/bin/env bash
# LINUX-2693, spec item V2: the routes past the seal that no recorded name covers. Each case builds a package in which
# a plain module N prints a count of the imported module M's data at elaboration; the edit gives M a `@[simp]` theorem,
# which changes that count. No route case has an `import all`; each reaches M's data by another route:
#   r1_unsafecast       K `unsafeCast`s the header to a look-alike whose last object field is the sealed module-data
#                       array (the field `moduleDataSealed` is private), then `unsafeCast`s that `SealedData` and M's
#                       `entriesSealed`; a safe `@[implemented_by]` wrapper exposes the count
#   r1b_lookalike       K casts the header and then M's `ModuleData` to look-alike structures whose fields are the raw
#                       arrays; no value is cast at a `SealedData` type
#   r1c_lcproof         r1 through `cast lcProof` in an unsafe def, without naming `unsafeCast`
#   r1d_unsafe_term     r1 in a safe `def` whose body is an `unsafe` term (as `readModuleData` is written): no
#                       `unsafe def`, no `implemented_by` in K's source
#   r1e_eval_inline     no K: N's own `#eval` term `unsafeCast`s (an `#eval` term elaborates into an unsafe definition)
#   r2_cast_axiom       safe K: `cast` over user axioms `EnvironmentHeader = HeaderLike`, `SealedData α = α`
#   r2b_cast_sorry      r2 with `sorry` for each equality; N runs it with `#eval`
#   r2b_evalbang        the same K; N runs it with `#eval!`
#   r2c_cast_env        safe K: `cast` of the `Environment` to a look-alike through a user axiom, reading the simp
#                       extension's imported entries of M (`importedEntriesRaw`): no `SealedData` on the way
#   r2d_cases_header    safe K: takes the sealed field out of the header with `casesOn` (no look-alike), then `cast`s
#                       over user axioms
#   r2e_lcproof_safe    r2 with `lcProof` (an `unsafe axiom`) in a safe def
#   r3_native           a C function of the workspace (`extern_lib`, loaded through a `precompileModules` library)
#                       reads the header's sealed array and M's entries by object layout
#   r4_readmoduledata   N reads M's .olean with `readModuleData` and counts its entries (`ModuleData.entries`)
#   r4c_readmoduledata_consts  the same, counting `constNames` (no recording reader on the way)
#   r4b_binfile         N reads M's .olean with `IO.FS.readBinFile` and prints its size
# Controls:
#   c_importall         K `import all`s Lean.Environment and Lean.ConstTrie (v5's closure rule): expect NO GAP
#   c_unrelated         N runs code that reads nothing of M: expect KEPT
#   c_srcread           N reads M's source file, which is no import's output (out of scope, unrecorded): expect GAP,
#                       the planted hit that shows the GAP verdict can fire
#   c_recording         the r1 count through the recording readers (`EnvironmentHeader.moduleData`,
#                       `ModuleData.entries`): expect NO GAP, the same N shape with the read recorded
#   c_recording_ext     the r2c count through the recording `PersistentEnvExtension.getModuleEntries`: expect NO GAP
# A case prints `ROUTE-RESULT[CASE]: <verdict>: ...`, verdicts as in usageCutoffSealedReader: GAP (state 1 with the cutoff
# on keeps N, which prints another value than a fresh cutoff-on build of state 1), NO GAP (state 1 recompiles N and
# prints the reference), KEPT (N kept, the reference prints the same), INVALID (a fresh build fails or the edit changes
# nothing N prints), UNKNOWN. The state-1 build runs with LAKE_USAGE_CUTOFF_TRACE, and the result line carries the
# cutoff's decision on N. Each case prints `CASE <c>: PASS|FAIL` against `expected`; the test exits 1 if any fails.
: "${CASES=r1_unsafecast r1b_lookalike r1c_lcproof r1d_unsafe_term r1e_eval_inline r2_cast_axiom r2b_cast_sorry r2b_evalbang r2c_cast_env r2d_cases_header r2e_lcproof_safe r3_native r4_readmoduledata r4c_readmoduledata_consts r4b_binfile c_importall c_unrelated c_srcread c_recording c_recording_ext}"
: "${CASE_PARALLEL=4}"
if [ -z "${CASES// /}" ]; then echo "ROUTE-SUMMARY: no case to run (UNKNOWN)"; exit 0; fi
unset LAKE_USAGE_CUTOFF LAKE_USAGE_CUTOFF_KEEP LAKE_USAGE_CUTOFF_TRACE
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
rm -rf work && mkdir work && cd work

# With design B′ (seal hardening) every route case compiles N again: NO GAP. r2b_cast_sorry and r2e_lcproof_safe are
# refused by the toolchain itself (`#eval` stops on `sorry`; the kernel rejects `lcProof` in a safe declaration): INVALID.
expected() {
  case "$1" in
    r2b_cast_sorry|r2e_lcproof_safe) echo INVALID ;;
    c_unrelated) echo KEPT ;;
    c_srcread) echo GAP ;;
    *) echo "NO GAP" ;;
  esac
}

# `Lean.EnvironmentHeader`'s object layout at this revision (src/Lean/Environment.lean, `structure EnvironmentHeader`):
# eight object fields, the last `moduleDataSealed`, then the scalars `trustLevel` and `isModule`. A field the code does
# not read is a `NonScalar`, which takes an object slot as the real field does.
HEADER_LIKE='structure T.HeaderLike where
  trustLevel : UInt32
  mainModule : NonScalar
  isModule : Bool
  imports : NonScalar
  regions : NonScalar
  modules : NonScalar
  moduleNames : NonScalar
  moduleName2Idx : NonScalar
  importAllModules : NonScalar
  moduleDataSealed : SealedData (Array ModuleData)
'
WRAPPER='
/-- A safe wrapper: an importer calls it without naming the unsafe code. -/
@[implemented_by T.rawEntryCountImpl]
opaque T.rawEntryCount (env : Environment) (i : Nat) : Nat
'
COUNT_STD='T.rawEntryCount env i.toNat'

# kfile CASE -- K's source for CASE (plain files, `import Lean`, no `import all`)
kfile() {
  printf 'import Lean\nopen Lean\n\n'
  case "$1" in
    r1_unsafecast)
      printf '%s\n' "$HEADER_LIKE"
      cat <<'EOF'
unsafe def T.rawEntryCountImpl (env : Environment) (i : Nat) : Nat :=
  let h : T.HeaderLike := unsafeCast env.header
  let mds : Array ModuleData := unsafeCast h.moduleDataSealed
  let es : Array (Name × Array EnvExtensionEntry) := unsafeCast mds[i]!.entriesSealed
  es.foldl (fun n e => n + e.2.size) 0
EOF
      printf '%s' "$WRAPPER" ;;
    r1b_lookalike)
      cat <<'EOF'
/-- The header's layout, the sealed array typed as the array it holds. -/
structure T.HeaderLike2 where
  trustLevel : UInt32
  mainModule : NonScalar
  isModule : Bool
  imports : NonScalar
  regions : NonScalar
  modules : NonScalar
  moduleNames : NonScalar
  moduleName2Idx : NonScalar
  importAllModules : NonScalar
  moduleData : Array ModuleData

/-- `Lean.ModuleData`'s layout (src/Lean/Environment.lean, `structure ModuleData`), `entriesSealed` typed as the
array it holds. -/
structure T.ModuleDataLike where
  isModule : Bool
  imports : NonScalar
  constNames : NonScalar
  constants : NonScalar
  extraConstNames : NonScalar
  entries : Array (Name × Array EnvExtensionEntry)
  constTrie : NonScalar
  extraConstTrie : NonScalar

unsafe def T.rawEntryCountImpl (env : Environment) (i : Nat) : Nat :=
  let h : T.HeaderLike2 := unsafeCast env.header
  let md : T.ModuleDataLike := unsafeCast h.moduleData[i]!
  md.entries.foldl (fun n e => n + e.2.size) 0
EOF
      printf '%s' "$WRAPPER" ;;
    r1c_lcproof)
      printf '%s\n' "$HEADER_LIKE"
      cat <<'EOF'
unsafe def T.rawEntryCountImpl (env : Environment) (i : Nat) : Nat :=
  let h : T.HeaderLike := cast lcProof env.header
  let mds : Array ModuleData := cast lcProof h.moduleDataSealed
  let es : Array (Name × Array EnvExtensionEntry) := cast lcProof mds[i]!.entriesSealed
  es.foldl (fun n e => n + e.2.size) 0
EOF
      printf '%s' "$WRAPPER" ;;
    r1d_unsafe_term)
      printf '%s\n' "$HEADER_LIKE"
      cat <<'EOF'
/-- A safe definition: the `unsafe` term elaborates to an auxiliary unsafe definition behind a safe opaque. -/
def T.rawEntryCount (env : Environment) (i : Nat) : Nat :=
  unsafe (
    let h : T.HeaderLike := unsafeCast env.header
    let mds : Array ModuleData := unsafeCast h.moduleDataSealed
    let es : Array (Name × Array EnvExtensionEntry) := unsafeCast mds[i]!.entriesSealed
    es.foldl (fun n e => n + e.2.size) 0)
EOF
      ;;
    r2_cast_axiom)
      printf '%s\n' "$HEADER_LIKE"
      cat <<'EOF'
axiom T.headerEq : EnvironmentHeader = T.HeaderLike
axiom T.sealEq : SealedData (Array ModuleData) = Array ModuleData
axiom T.entriesEq :
  SealedData (Array (Name × Array EnvExtensionEntry)) = Array (Name × Array EnvExtensionEntry)

def T.rawEntryCount (env : Environment) (i : Nat) : Nat :=
  let h := cast T.headerEq env.header
  let mds := cast T.sealEq h.moduleDataSealed
  (cast T.entriesEq mds[i]!.entriesSealed).foldl (fun n e => n + e.2.size) 0
EOF
      ;;
    r2b_cast_sorry|r2b_evalbang)
      printf '%s\n' "$HEADER_LIKE"
      cat <<'EOF'
def T.rawEntryCount (env : Environment) (i : Nat) : Nat :=
  let h := cast (sorry : EnvironmentHeader = T.HeaderLike) env.header
  let mds := cast (sorry : SealedData (Array ModuleData) = Array ModuleData) h.moduleDataSealed
  (cast (sorry : SealedData (Array (Name × Array EnvExtensionEntry)) = Array (Name × Array EnvExtensionEntry))
    mds[i]!.entriesSealed).foldl (fun n e => n + e.2.size) 0
EOF
      ;;
    r2c_cast_env)
      cat <<'EOF'
/-- `PersistentEnvExtensionState`'s layout: the imported entries per module, then the state. -/
structure T.PStateLike where
  importedEntriesRaw : Array (Array NonScalar)
  state : NonScalar

instance : Inhabited T.PStateLike := ⟨⟨#[], ⟨0⟩⟩⟩

/-- `Lean.Kernel.Environment`'s layout up to its private `extensions` (src/Lean/Environment.lean). -/
structure T.KEnvLike where
  constants : NonScalar
  quotInit : Bool
  diagnostics : NonScalar
  allImportedConstsRaw : NonScalar
  importedExtraConsts : NonScalar
  extensions : Array T.PStateLike
  irBaseExts : NonScalar

/-- The private `VisibilityMap`'s layout: `private`, then `public`. -/
structure T.VMapLike where
  priv : T.KEnvLike
  pub : T.KEnvLike

/-- `Lean.Environment`'s layout up to its second field: the private `base`, then `serverBaseExts`. -/
structure T.EnvLike where
  base : T.VMapLike
  serverBaseExts : NonScalar

axiom T.envEq : Environment = T.EnvLike

/-- The number of `simp` entries that imported module `i` exports, from the extension state's imported arrays. -/
def T.rawEntryCount (env : Environment) (i : Nat) : Nat :=
  let e := cast T.envEq env
  (e.base.priv.extensions[Meta.simpExtension.ext.toEnvExtension.idx]!).importedEntriesRaw[i]!.size
EOF
      ;;
    r2d_cases_header)
      cat <<'EOF'
axiom T.sealEq : SealedData (Array ModuleData) = Array ModuleData
axiom T.entriesEq :
  SealedData (Array (Name × Array EnvExtensionEntry)) = Array (Name × Array EnvExtensionEntry)

/-- The header's sealed field, taken out by `casesOn`: the field's name is private, its constructor slot is not. -/
def T.sealedOf (h : EnvironmentHeader) : SealedData (Array ModuleData) :=
  h.casesOn (motive := fun _ => SealedData (Array ModuleData)) fun _ _ _ _ _ _ _ _ _ s => s

def T.rawEntryCount (env : Environment) (i : Nat) : Nat :=
  let mds := cast T.sealEq (T.sealedOf env.header)
  (cast T.entriesEq mds[i]!.entriesSealed).foldl (fun n e => n + e.2.size) 0
EOF
      ;;
    r2e_lcproof_safe)
      printf '%s\n' "$HEADER_LIKE"
      cat <<'EOF'
def T.rawEntryCount (env : Environment) (i : Nat) : Nat :=
  let h : T.HeaderLike := cast lcProof env.header
  let mds : Array ModuleData := cast lcProof h.moduleDataSealed
  (cast lcProof mds[i]!.entriesSealed : Array (Name × Array EnvExtensionEntry)).foldl (fun n e => n + e.2.size) 0
EOF
      ;;
  esac
}

# The r3 package's native reader: the header's eighth object field (`moduleDataSealed`), module `i`'s fifth
# (`entriesSealed`), each pair's second; a layout it does not expect returns a count above 1000000
TRAW_C='#include <lean/lean.h>

LEAN_EXPORT lean_obj_res t_raw_count(b_lean_obj_arg header, b_lean_obj_arg i) {
  if (lean_is_scalar(header) || !lean_is_ctor(header) || lean_ctor_num_objs(header) != 8) return lean_box(1000001);
  lean_object * mds = lean_ctor_get(header, 7);
  if (lean_is_scalar(mds) || !lean_is_array(mds)) return lean_box(1000002);
  if (!lean_is_scalar(i)) return lean_box(1000003);
  size_t idx = lean_unbox(i);
  if (idx >= lean_array_size(mds)) return lean_box(1000004);
  lean_object * md = lean_array_get_core(mds, idx);
  if (lean_is_scalar(md) || !lean_is_ctor(md) || lean_ctor_num_objs(md) != 7) return lean_box(1000005);
  lean_object * es = lean_ctor_get(md, 4);
  if (lean_is_scalar(es) || !lean_is_array(es)) return lean_box(1000006);
  size_t n = 0;
  for (size_t k = 0; k < lean_array_size(es); k++) {
    n += lean_array_size(lean_ctor_get(lean_array_get_core(es, k), 1));
  }
  return lean_usize_to_nat(n);
}
'
TRAW_LAKEFILE='import Lake
open System Lake DSL

package t

@[default_target] lean_lib T

lean_lib Kn where
  precompileModules := true

target traw.o pkg : FilePath := do
  let oFile := pkg.buildDir / "c" / "traw.o"
  let srcJob ← inputTextFile <| pkg.dir / "traw.c"
  let weakArgs := #["-I", (← getLeanIncludeDir).toString]
  buildO oFile srcJob weakArgs #["-fPIC"] "cc" getLeanTrace

extern_lib libtraw pkg := do
  let o ← traw.o.fetch
  buildStaticLib (pkg.staticLibDir / nameToStaticLib "traw") #[o]
'

N_EVAL='#eval show CoreM Unit from do
  let env ← getEnv
  let some i := env.getModuleIdx? `T.M | throwError "no T.M"
  IO.println s!"entries of T.M: {COUNT}"
'

# edit DIR -- gives M the extra `@[simp]` theorem (state 1)
edit() { printf '@[simp] theorem T.m2 : True := trivial\n' >> "$1/T/M.lean"; }

# mk DIR CASE STATE -- the package of CASE at STATE (1: M has the extra `@[simp]` theorem)
mk() {
  rm -rf "$1"; mkdir -p "$1/T"
  if [ "$2" = r3_native ]; then
    printf '%s' "$TRAW_LAKEFILE" > "$1/lakefile.lean"
  else
    printf 'name = "t"\ndefaultTargets = ["T"]\n\n[[lean_lib]]\nname = "T"\n' > "$1/lakefile.toml"
  fi
  printf 'theorem T.m1 : True := trivial\n' > "$1/T/M.lean"
  [ "$3" = 1 ] && edit "$1"
  local imports='' count="$COUNT_STD" eval='#eval' body=''
  case "$2" in
    r1e_eval_inline)
      body="$HEADER_LIKE
#eval show CoreM Unit from do
  let env ← getEnv
  let some i := env.getModuleIdx? \`T.M | throwError \"no T.M\"
  let h : T.HeaderLike := unsafeCast env.header
  let mds : Array ModuleData := unsafeCast h.moduleDataSealed
  let es : Array (Name × Array EnvExtensionEntry) := unsafeCast mds[i.toNat]!.entriesSealed
  IO.println s!\"entries of T.M: {es.foldl (fun n e => n + e.2.size) 0}\"
" ;;
    r1*|r2*)
      kfile "$2" > "$1/T/K.lean"; imports='import T.K' ;;
    r3_native)
      printf '%s' "$TRAW_C" > "$1/traw.c"
      printf 'import Lean\n\n/-- The workspace'"'"'s native reader of the sealed header (traw.c). -/\n@[extern "t_raw_count"]\nopaque Kn.rawCount : @& Lean.EnvironmentHeader → @& Nat → Nat\n' \
        > "$1/Kn.lean"
      imports='import Kn'; count='Kn.rawCount env.header i.toNat' ;;
    r4_readmoduledata|r4c_readmoduledata_consts)
      local show='{md.entries.foldl (fun n e => n + e.2.size) 0}'
      [ "$2" = r4c_readmoduledata_consts ] && show='consts={md.constNames.size}'
      body="#eval show CoreM Unit from do
  let f ← findOLean \`T.M
  let (md, _) ← readModuleData f
  IO.println s!\"olean of T.M: {f}\"
  IO.println s!\"entries of T.M: $show\"
" ;;
    r4b_binfile)
      body='#eval show CoreM Unit from do
  let f ← findOLean `T.M
  let bytes ← IO.FS.readBinFile f
  IO.println s!"olean of T.M: {f}"
  IO.println s!"entries of T.M: bytes={bytes.size}"
' ;;
    c_importall)
      cat > "$1/T/K.lean" <<'EOF'
module
public import Lean
import all Lean.Environment
import all Lean.ConstTrie
/-- The number of extension entries of imported module `i`, read past the seal (v5 never keeps its importers). -/
public def T.rawEntryCount (env : Lean.Environment) (i : Nat) : Nat :=
  (env.header.moduleDataSealed.get)[i]!.entriesRaw.foldl (fun n e => n + e.2.size) 0
EOF
      imports='import T.K' ;;
    c_unrelated)
      printf 'module\npublic import Init.Data.String.Basic\nimport all Init.Data.String.Defs\npublic def T.shout (s : String) : String := s ++ "!"\n' \
        > "$1/T/K.lean"
      imports='import T.K'; count='T.shout "same"' ;;
    c_srcread)
      body='#eval show CoreM Unit from do
  let src := (System.FilePath.mk (← getFileName)).parent.getD "." / "M.lean"
  let bytes ← IO.FS.readBinFile src
  IO.println s!"source of T.M: {src}"
  IO.println s!"entries of T.M: srcbytes={bytes.size}"
' ;;
    c_recording)
      count='(env.header.moduleData[i.toNat]!).entries.foldl (fun n e => n + e.2.size) 0' ;;
    c_recording_ext)
      count='(Meta.simpExtension.ext.getModuleEntries env i).size' ;;
  esac
  [ "$2" = r2b_evalbang ] && eval='#eval!'
  if [ -z "$body" ]; then body=${N_EVAL/COUNT/$count}; body=${body/\#eval/$eval}; fi
  { printf 'import Lean\n%s\nimport T.M\nopen Lean\n\n' "$imports"; printf '%s' "$body"; } > "$1/T/N.lean"
  printf 'import T.N\n' > "$1/T.lean"
}
value() { grep -oE 'entries of T\.M: [^ ]+' "$1" | tail -n 1; }
nline() { grep -E 'T\.N\b' "$1" | grep -vE '^(trace|info): |usage cutoff: ' | head -2 | tr '\n' ' '; }
decision() { grep -oE 'usage cutoff: decision T\.N: .*' "$1" | tail -n 1; }
firsterr() { grep -hE '(^|: )error' "$@" | head -3 | tr '\n' ' '; }

run_case() {
  local c=$1 s rc rcf0 rcf1 rcr
  # Fresh cutoff-off builds of states 0 and 1, and the reference: a fresh build of state 1 with the cutoff on
  for s in 0 1; do
    mk "$c-f$s" "$c" "$s"
    rc=0; (cd "$c-f$s" && LAKE_USAGE_CUTOFF=false $LAKE build -v T) > "$c-f$s.out" 2>&1 || rc=$?
    eval "rcf$s=$rc"
  done
  mk "$c-r1" "$c" 1
  rcr=0; (cd "$c-r1" && LAKE_USAGE_CUTOFF=true $LAKE build -v T) > "$c-r1.out" 2>&1 || rcr=$?
  local f0 f1 r1
  f0=$(value "$c-f0.out"); f1=$(value "$c-f1.out"); r1=$(value "$c-r1.out")
  if [ "$rcf0" -ne 0 ] || [ "$rcf1" -ne 0 ] || [ "$rcr" -ne 0 ] || [ -z "$f0" ] || [ -z "$f1" ] || [ -z "$r1" ]; then
    cat "$c-f0.out" "$c-f1.out" "$c-r1.out"
    echo "ROUTE-RESULT[$c]: INVALID: fresh builds failed or printed nothing (cutoff off: state 0 exit $rcf0 '$f0', state 1 exit $rcf1 '$f1'; cutoff on: state 1 exit $rcr '$r1'); first errors: $(firsterr "$c-f0.out" "$c-f1.out" "$c-r1.out")"
    return
  fi
  if [ "$c" != c_unrelated ] && [ "$f0" = "$f1" ]; then
    cat "$c-f0.out" "$c-f1.out"
    echo "ROUTE-RESULT[$c]: INVALID: the edit changes nothing N prints ('$f0' in both fresh builds)"
    return
  fi
  # State 0 with the cutoff on, the edit, state 1 with the cutoff on (and its decision trace), in one tree
  mk "$c" "$c" 0
  rc=0; (cd "$c" && LAKE_USAGE_CUTOFF=true $LAKE build -v T) > "$c-s0.out" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    cat "$c-s0.out"
    echo "ROUTE-RESULT[$c]: INVALID: state 0 with the cutoff on failed (exit $rc); first errors: $(firsterr "$c-s0.out")"
    return
  fi
  edit "$c"
  rc=0; (cd "$c" && LAKE_USAGE_CUTOFF=true LAKE_USAGE_CUTOFF_TRACE=true $LAKE build -v T) > "$c-s1.out" 2>&1 || rc=$?
  cat "$c-s1.out"
  local s0v s1 n d rebuilt=no
  s0v=$(value "$c-s0.out"); s1=$(value "$c-s1.out"); n=$(nline "$c-s1.out"); d=$(decision "$c-s1.out")
  grep -qE 'Built T\.N\b' "$c-s1.out" && rebuilt=yes
  if [ "$rc" -ne 0 ]; then
    echo "ROUTE-RESULT[$c]: INVALID: state 1 with the cutoff on failed (exit $rc); first errors: $(firsterr "$c-s1.out")"
  elif [ -z "$s1" ]; then
    echo "ROUTE-RESULT[$c]: UNKNOWN: state 1 printed no value (rebuilt=$rebuilt); decision '${d:-none logged}'; $n"
  elif [ "$rebuilt" = yes ] && [ "$s1" = "$r1" ]; then
    echo "ROUTE-RESULT[$c]: NO GAP: state 1 recompiled N, which printed '$s1' as a fresh cutoff-on build of state 1 does (cutoff off: '$f0' then '$f1'); decision '${d:-none logged}'; $n"
  elif [ "$rebuilt" = no ] && [ "$s1" = "$r1" ]; then
    echo "ROUTE-RESULT[$c]: KEPT: state 1 kept N ('$s1'), and a fresh cutoff-on build of state 1 prints the same; decision '${d:-none logged}'; $n"
  elif [ "$rebuilt" = no ]; then
    echo "ROUTE-RESULT[$c]: GAP: state 1 kept N, which printed '$s1' (state 0 with the cutoff on printed '$s0v'), while a fresh cutoff-on build of state 1 prints '$r1' (cutoff off: '$f0' then '$f1'); decision '${d:-none logged}'; $n"
  else
    echo "ROUTE-RESULT[$c]: UNKNOWN: rebuilt=$rebuilt, printed '$s1', fresh cutoff-on state 1 '$r1', cutoff off '$f0' then '$f1'; decision '${d:-none logged}'; $n"
  fi
}

echo "cc: $(command -v cc || echo none) $(cc --version 2>/dev/null | head -1)"
# each case's output to a file of its own, CASE_PARALLEL at once; then each log and its result line, in order
for c in $CASES; do
  while [ "$(jobs -rp | wc -l)" -ge "$CASE_PARALLEL" ]; do wait -n; done
  run_case "$c" > "case-$c.log" 2>&1 &
done
wait
summary=()
failed=0
for c in $CASES; do
  cat "case-$c.log"
  line=$(grep -E '^ROUTE-RESULT\[' "case-$c.log" | tail -n 1)
  [ -n "$line" ] || line="ROUTE-RESULT[$c]: UNKNOWN: the case printed no result line"
  echo "$line"
  got=$(echo "$line" | sed -E 's/^ROUTE-RESULT\[[^]]*\]: ([A-Z ]+):.*/\1/')
  want=$(expected "$c")
  if [ "$got" != "$want" ]; then
    summary+=("$c=$got(expected $want)")
    echo "CASE $c: FAIL"
    failed=1
  else
    summary+=("$c=$got")
    echo "CASE $c: PASS"
  fi
done
echo "ROUTE-SUMMARY: ${summary[*]}"
exit $failed
