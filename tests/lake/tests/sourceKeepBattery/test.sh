#!/usr/bin/env bash
# Edits whose effects a source keep must not hide.
# Every module's compiler outputs must match a clean build at the same path byte for byte.
# The .usage and .usekey must also match byte for byte for a module the source check keeps.
# An importer the existing import check keeps can retain digests from its last compile.
# That check must accept the saved records. After another equivalent edit, the saved records
# must give the same keep-or-build decision as the clean records.
# The setup of a module must not depend on how Lake found `lean`, and must count Lake's own library among the libraries
# that record their source reads only for a `lean` of Lake's githash.
source ../sourceKeep/compare.sh

fixture() {
  local term=$1
  printf '%s\n' 'import T.B' '/-! Use B in a compiled declaration. -/' \
    "def result := $term" > T/A.lean
  printf '%s\n' 'import T.A' '/-! Inspect the compiled result. -/' \
    '#eval IO.println result' > Check.lean
}

observe_value() {
  local expected=$1 log=$2
  observe "$log"
  test "$(cat "$log")" = "$expected"
}

changed_value() {
  local old=$1 new=$2 before=$3 after=$4 reason=${5:-'changed retained bytes'}
  local size
  size=$(wc -c < T/B.lean)
  seed T.A
  observe_value "$before" "$CASE/seed.obs"
  replace_once T/B.lean "$old" "$new"
  test "$(wc -c < T/B.lean)" = "$size"
  build_edit T.A
  check_action Built
  check_action Built A
  check_verdict "$reason"
  check test "$BUILD_RC" = 0
  check observe_value "$after" "$CASE/value.obs"
  compare_fresh T.A
}

string_edit() {
  fixture s
  printf '%s\n' '/-! The comment opener is part of a string. -/' "def s := \"$1\"" > T/B.lean
  changed_value "\"$1\"" "\"$2\"" "$1" "$2"
}

comment_error() {
  fixture s
  printf '%s\n' '/-! Parsing stops if a block comment remains open. -/' \
    'def s := 7' "$1" 'def after := 8' > T/B.lean
  seed T.A
  replace_once T/B.lean "$1" "$2"
  build_edit T.A
  check test "$BUILD_RC" = 1
  check_action Building
  check_no_build A
  check_verdict 'relex at [0-9]+|changed retained bytes'
  check match_pat '^error: T[/\\]B\.lean:[0-9]+:[0-9]+: .*unterminated comment' "$CASE/edit.log"
  compare_fresh T.A
  check match_pat '^error: T[/\\]B\.lean:[0-9]+:[0-9]+: .*unterminated comment' "$CASE/fresh.log"
}

trivia_macro() {
  cat <<'LEAN'
open Lean in
macro "trivia%" x:ident "done" : term => do
  let .original _ _ trailing _ := x.raw.getHeadInfo | Macro.throwError "missing original trivia"
  return quote trailing.toString.trimAscii.toString
LEAN
}

macro_read() {
  fixture s
  if [[ $ROW == S-7 ]]; then
    cat >> lakefile.toml <<'TOML'
[[lean_lib]]
name = "Native"
precompileModules = true
TOML
    { echo 'import Lean'; echo '/-! Compile this trivia reader to native code. -/'; trivia_macro; } > Native.lean
    printf '%s\n' 'import Native' '/-! A native macro reads the trailing trivia of `x`. -/' > T/B.lean
  else
    { echo 'import Lean'; echo '/-! A macro reads the trailing trivia of `x`. -/'; trivia_macro; } > T/B.lean
  fi
  echo 'def s := trivia% x /- red -/ done' >> T/B.lean
  changed_value '/- red -/' '/- tan -/' '/- red -/' '/- tan -/'
  if [[ $ROW == S-7 ]]; then
    check match_pat 'Built .*Native.*(dynlib|shared)|Loading .*Native' "$CASE/seed.log"
  fi
}

file_map_read() {
  fixture s
  cat > T/B.lean <<'LEAN'
-- red
import Lean
/-! An elaborator reads bytes from its own source. -/
open Lean Elab Term in
elab "source%" : term => do
  let input := (← getFileMap).source
  return mkStrLit (String.Pos.Raw.extract input ⟨3⟩ ⟨6⟩)
def s := source%
LEAN
  changed_value '-- red' '-- tan' red tan
}

exit_edit() {
  fixture t
  printf '%s\n' '/-! A stripping regex can confuse string data, comments and `#exit`. -/' \
    'def s := "/-"' '-- exit ' 'def t := "-/"' > T/B.lean
  seed T.A
  observe_value '-/' "$CASE/seed.obs"
  replace_once T/B.lean '-- exit ' '#exit   '
  build_edit T.A
  check_action Built
  check_action Building A
  check test "$BUILD_RC" = 1
  check_verdict 'relex at [0-9]+|changed retained bytes'
  check match_pat '^error: T[/\\]A\.lean:[0-9]+:[0-9]+: [Uu]nknown identifier .*t' "$CASE/edit.log"
  compare_fresh T.A
  check match_pat '^error: T[/\\]A\.lean:[0-9]+:[0-9]+: [Uu]nknown identifier .*t' "$CASE/fresh.log"
}

doc_read() {
  fixture s
  cat > T/B.lean <<'LEAN'
import Lean
/-! Read a docstring from the same module during elaboration. -/
/-- red -/
def documented := 1
open Lean Elab Term in
elab "doc%" : term => do
  let some doc ← findDocString? (← getEnv) ``documented | throwError "missing docstring"
  return mkStrLit doc.trimAscii.toString
def s := doc%
LEAN
  changed_value '/-- red -/' '/-- tan -/' red tan
}

doc_tactic() {
  fixture s
  cat > T/B.lean <<'LEAN'
import Lean
/-! Read a docstring from the same module in a tactic. -/
/-- red -/
def documented := 1
open Lean Elab Tactic in
def s : String := by
  run_tac do
    let some doc ← findDocString? (← getEnv) ``documented | throwError "missing docstring"
    (← getMainGoal).assign (mkStrLit doc.trimAscii.toString)
LEAN
  changed_value '/-- red -/' '/-- tan -/' red tan
}

doc_eval() {
  local size
  fixture s
  cat > T/B.lean <<'LEAN'
import Lean
/-! Print a docstring from the same module with `#eval`. -/
/-- red -/
def documented := 1
open Lean Elab Command in
#eval show CommandElabM Unit from do
  let some doc ← findDocString? (← getEnv) ``documented | throwError "missing docstring"
  IO.println s!"B-doc: {doc.trimAscii}"
def s := "fixed"
LEAN
  size=$(wc -c < T/B.lean)
  seed T.A
  match_text 'B-doc: red' "$CASE/seed.log"
  replace_once T/B.lean '/-- red -/' '/-- tan -/'
  test "$(wc -c < T/B.lean)" = "$size"
  build_edit T.A
  check test "$BUILD_RC" = 0
  check_action Built
  check_verdict 'changed retained bytes'
  check match_text 'B-doc: tan' "$CASE/edit.log"
  check_no_build A
  check observe_value fixed "$CASE/value.obs"
  compare_fresh T.A
}

sorry_move() {
  fixture s
  printf '%s\n' '/-! An importer uses a declaration with a position-bearing sorry. -/' \
    'def s : Nat := sorry' > T/B.lean
  printf '%s\n' 'import T.A' '/-! Observe axioms without evaluating the sorry. -/' \
    '#print axioms result' > Check.lean
  seed T.A
  replace_once T/B.lean 'def s' $'-- Extra line.\ndef s'
  build_edit T.A
  check_action Built
  check_action Built A
  check_verdict length
  check match_text 'declaration uses `sorry`' "$CASE/edit.log"
  compare_fresh T.A
}

header_reader() {
  fixture s
  printf '%s\n' '/-! A deprecated dependency. -/' 'def fromOld := 7' \
    'deprecated_module "source-keep deprecation marker" (since := "2026-01-01")' > T/Old.lean
  printf '%s\n' 'import T.Old -- deprecated_module: ignore' '/-! This header suppresses a warning. -/' \
    'def s := fromOld' > T/B.lean
  seed T.A
  no_match_text 'source-keep deprecation marker' "$CASE/seed.log"
  replace_once T/B.lean 'deprecated_module: ignore' 'deprecated_module: IGNORE'
  build_edit T.A
  check_action Built
  check_verdict 'changed retained bytes'
  check match_pat '^warning: T[/\\]B\.lean:[0-9]+:[0-9]+: source-keep deprecation marker$' "$CASE/edit.log"
  check_no_build A
  check observe_value 7 "$CASE/value.obs"
  compare_fresh T.A
}

metadata_reader() {
  local accessor=$1
  local_row "the compile reads its source file's time, which the service's copy does not keep"
  fixture s
  cat > T/B.lean <<'LEAN'
-- red
import Lean
/-! Save the current module's mtime without opening the file. -/
open Lean Elab Term in
elab "mtime%" : term => do
  let file := System.FilePath.mk (← getFileName)
  let info ← file.ACCESSOR
  return mkStrLit (toString info.modified.sec)
def s := mtime%
LEAN
  replace_once T/B.lean ACCESSOR "$accessor"
  TZ=UTC touch -t 200001010000 T/B.lean
  seed T.A
  observe_value 946684800 "$CASE/seed.obs"
  replace_once T/B.lean '-- red' '-- tan'
  TZ=UTC touch -t 200001020000 T/B.lean
  build_edit T.A
  check_action Built
  check_action Built A
  check_verdict 'whole'
  check observe_value 946771200 "$CASE/value.obs"
  compare_fresh T.A
}

realpath_reader() {
  local_row 'the compile resolves a link in the directory of the local compile'
  local size
  # The watch must identify the resolved file, not just the path passed to Lean.
  fixture s
  cat > red.lean <<'LEAN'
-- red
import Lean
/-! Save the canonical target of a symlink to this source. -/
open Lean Elab Term in
elab "target%" : term => do
  let file ← IO.FS.realPath "source-alias"
  return mkStrLit (file.fileStem.getD "")
def s := target%
LEAN
  ln -s ../red.lean T/B.lean
  ln -s T/B.lean source-alias
  size=$(wc -c < T/B.lean)
  seed T.A
  observe_value red "$CASE/seed.obs"
  # The service can reject symlinked source before it reaches a source verdict.
  # Check the compile's observation directly, regardless of Lake's stamp policy.
  read_record "$LIB/B" u usage > "$CASE/seed.usage"
  check "$PYTHON" - "$CASE/seed.usage" <<'PY'
import json
from pathlib import Path
import sys

record = json.loads(Path(sys.argv[1]).read_text())
assert 'own file' in record['source']['whole'], record['source']
PY
  mv red.lean tan.lean
  replace_once tan.lean '-- red' '-- tan'
  ln -sfn ../tan.lean T/B.lean
  test "$(wc -c < T/B.lean)" = "$size"
  build_edit T.A
  check_action Built
  check_action Built A
  check test "$BUILD_RC" = 0
  check observe_value tan "$CASE/value.obs"
  compare_fresh T.A
}

plugin_error() {
  local plain_rc=0 watched_rc=0
  printf '%s\n' '/-! Report plugin errors and module name errors together. -/' > T/B.lean
  "$LAKE" setup-file T/B.lean > setup.json
  "$PYTHON" - setup.json <<'PY'
import json
from pathlib import Path
import sys

path = Path(sys.argv[1])
setup = json.loads(path.read_text())
setup.update(name='CON', plugins=['missing-plugin'], sourceWatchLibraries=['missing-plugin'])
path.write_text(json.dumps(setup))
PY
  # Only the watched run selects the recorded loader.
  "$LAKE" env lean --setup=setup.json T/B.lean > "$CASE/plain.log" 2>&1 || plain_rc=$?
  "$LAKE" env lean --setup=setup.json --usage=B.usage T/B.lean > "$CASE/watch.log" 2>&1 || watched_rc=$?
  check test "$plain_rc" = 1
  check test "$watched_rc" = "$plain_rc"
  check match_text 'file: missing-plugin' "$CASE/plain.log"
  check match_text "module name 'CON' is not portable" "$CASE/plain.log"
  check diff -u "$CASE/plain.log" "$CASE/watch.log"
}

# The setup's `sourceWatchLibraries` against the libraries the setup loads (`plugins`, then `dynlibs`), of which the
# precompiled library of this fixture must be one: with `all`, it must name every one of them, in that order; with
# `without-native`, every one but that library, which a C object makes opaque to Lean's source watch; with
# `without-lake`, every one but Lake's own library, which must be among the plugins.
setup_watch() {
  local setup=$1 mode=$2
  "$PYTHON" - "$setup" "$mode" <<'PY'
import json, os, sys
setup, mode = sys.argv[1], sys.argv[2]
s = json.load(open(setup))
plugins = [p["path"] if isinstance(p, dict) else p for p in (s.get("plugins") or [])]
libs = plugins + list(s.get("dynlibs") or [])
native = [l for l in libs if "Native" in os.path.basename(l)]
if not native:
    print("no precompiled library among %s" % libs)
    sys.exit(1)
if mode == "all":
    left_out = []
elif mode == "without-lake":
    left_out = [l for l in plugins if "Lake_shared" in os.path.basename(l)]
    if not left_out:
        print("no Lake library among plugins %s" % plugins)
        sys.exit(1)
else:
    left_out = native
want = [l for l in libs if l not in left_out]
got = s.get("sourceWatchLibraries")
if got != want:
    print("sourceWatchLibraries is %s, expected %s" % (got, want))
    sys.exit(1)
PY
}

# Prints the setup of B's last compile: Lake's file for a local compile, else the `setup.json` of the service's last
# `run` of B, which names each library by its path in the action.
b_setup() {
  if [[ -z ${LAKE_REMOTE_EXEC:-} ]]; then
    cat .lake/build/ir/T/B.setup.json
    return
  fi
  "$PYTHON" - "$FAKE_LOG" <<'PY'
import json, sys
runs = [r['params'] for r in map(json.loads, open(sys.argv[1]))
        if r.get('method') == 'run' and r['params']['target'] == 'T.B']
print(next(f['contents'] for f in runs[-1]['files'] if f['rel'] == 'setup.json'))
PY
}

# T.B imports the precompiled library `Native` across a library boundary, not a module-local dynlib.
# The lean and inline linkages use only Lake's built-in facets; the other linkages link a custom C object.
native_fixture() {
  local linkage=$1 native
  fixture s
  case $linkage in
    lean|inline)
      cat >> lakefile.toml <<'TOML'
[[lean_lib]]
name = "Native"
precompileModules = true
TOML
      if [[ $linkage == inline ]]; then
        cat > Native.lean <<'LEAN'
/-! An inline C expression in a library with only built-in Lake facets. -/
@[extern c inline "#1 + 1u"]
private opaque incrementInline : UInt32 → UInt32

@[noinline] def Native.increment (n : UInt32) : UInt32 := incrementInline n
LEAN
      else
        cat > Native.lean <<'LEAN'
/-! Lake builds this precompiled library entirely from Lean. -/
def Native.increment (n : UInt32) : UInt32 := n + 1
LEAN
      fi
      ;;
    c)
      rm lakefile.toml
      cat > lakefile.lean <<'LEAN'
import Lake

/-! Link a real C object into the precompiled library. -/
open Lake DSL System

package test

lean_lib T

input_file foreign.c where
  path := "foreign.c"
  text := true

target foreign.o pkg : FilePath := do
  let src ← foreign.c.fetch
  buildO (pkg.buildDir / "foreign.o") src #["-fPIC"]

lean_lib Native where
  precompileModules := true
  moreLinkObjs := #[foreign.o]
LEAN
      cat > foreign.c <<'C'
#include <stdint.h>

#ifdef _WIN32
__declspec(dllexport)
#endif
uint32_t source_keep_increment(uint32_t n) {
  return n + 1;
}
C
      cat > Native.lean <<'LEAN'
/-! This function has no Lean implementation. -/
@[extern "source_keep_increment"]
opaque Native.increment : UInt32 → UInt32
LEAN
      ;;
    facet)
      rm lakefile.toml
      cat > lakefile.lean <<'LEAN'
import Lake

/-! A custom native facet of the library's modules compiles a C object into the precompiled library.
The library adds no object and no argument of its own: the facet alone brings the C code in. -/
open Lake DSL System

package test

lean_lib T

input_file foreign.c where
  path := "foreign.c"
  text := true

module_facet foreign_o mod : FilePath := do
  let src ← foreign.c.fetch
  buildO (mod.pkg.buildDir / s!"{mod.name}-foreign.o") src #["-fPIC"]

lean_lib Native where
  precompileModules := true
  nativeFacets := fun shouldExport =>
    #[if shouldExport then Module.oExportFacet else Module.oFacet, `module.foreign_o]
LEAN
      cat > foreign.c <<'C'
#include <stdint.h>

#ifdef _WIN32
__declspec(dllexport)
#endif
uint32_t source_keep_unused(uint32_t n) {
  return n + 1;
}
C
      cat > Native.lean <<'LEAN'
/-! The library's Lean code; the C object of the custom facet is linked beside it. -/
def Native.increment (n : UInt32) : UInt32 := n + 1
LEAN
      ;;
  esac
  cat > T/B.lean <<'LEAN'
import Native
/-! Run the imported function during the build. -/
def s : UInt32 := 1
-- red
set_option interpreter.prefer_native true in
#eval do
  let _ ← IO.FS.realPath "NATIVE_LEAN"
  IO.println s!"native increment: {Native.increment s}"
LEAN
  # By absolute path: the service compiles in a directory of its own. `cygpath -m` leaves no `\` to escape in Lean.
  native=$PWD/Native.lean
  if [[ $OS == Windows_NT ]]; then native=$(cygpath -m "$native"); fi
  replace_once T/B.lean NATIVE_LEAN "$native"
}

precompiled_import() {
  local linkage=$1 size features
  if [[ $linkage == inline ]]; then
    features=$("$LAKE" env lean --features)
    if [[ $features == *LLVM* ]]; then
      echo 'Skipping inline C fixture: the LLVM emitter does not support C inline externs'
      return 0
    fi
  fi
  native_fixture "$linkage"
  size=$(wc -c < T/B.lean)
  if [[ $linkage == lean || $linkage == inline ]]; then
    LAKE_USAGE_CUTOFF=0 lake_out build -v T.A
    match_text 'Built T.B' produced.out
    match_text 'native increment: 2' produced.out
    b_setup > "$CASE/B.setup.json"
    setup_watch "$CASE/B.setup.json" all
  fi
  seed T.A
  b_setup > "$CASE/B.setup.json"
  match_text "test_Native.$SHARED_LIB_EXT" "$CASE/B.setup.json"
  match_text 'native increment: 2' "$CASE/seed.log"
  if [[ $linkage == lean || $linkage == inline ]]; then
    check setup_watch "$CASE/B.setup.json" all
  else
    check setup_watch "$CASE/B.setup.json" without-native
  fi
  replace_once T/B.lean '-- red' '-- tan'
  test "$(wc -c < T/B.lean)" = "$size"
  build_edit T.A
  check test "$BUILD_RC" = 0
  if [[ $linkage == lean ]]; then
    check_keep
    check_no_build A
  else
    check_action Built
    check_verdict 'whole:.*native library'
  fi
  check match_text 'native increment: 2' "$CASE/edit.log"
  compare_fresh T.A
}

# On Linux and macOS, Lake's own shared library is a plugin of T.B beside `Native`. B's setup must follow from the build
# input alone: the same whether Lake finds `lean` beside itself or through `LAKE_OVERRIDE_LEAN` and `LEAN_SYSROOT`.
lake_override() {
  local sysroot
  native_fixture lean
  sysroot=$("$LAKE" env printenv LEAN_SYSROOT)
  seed T.A
  b_setup > "$CASE/beside.setup.json"
  mv -- .lake/build "$CASE/beside"
  # A fresh Lake cache and, in service mode, a fresh action cache and request log: B compiles again, and `b_setup`
  # reads this build's `run` of B.
  (
    fresh_env
    export LAKE_OVERRIDE_LEAN=1 LEAN_SYSROOT=$sysroot
    lake_out build -v T.A
    match_text 'Built T.B' produced.out
    b_setup > "$CASE/override.setup.json"
  )
  check setup_watch "$CASE/beside.setup.json" all
  check setup_watch "$CASE/override.setup.json" all
  check "$PYTHON" - "$CASE/beside.setup.json" "$CASE/override.setup.json" <<'PY'
import hashlib, sys
setups = [open(p, 'rb').read() for p in sys.argv[1:]]
if hashlib.sha256(setups[0]).digest() != hashlib.sha256(setups[1]).digest():
    for path, setup in zip(sys.argv[1:], setups):
        print('%s:\n%s' % (path, setup.decode()))
    sys.exit(1)
PY
}

# A `lean` whose githash is not Lake's: Lake's own library, a plugin of T.B on Linux and macOS, is not that `lean`'s
# build, so B's setup leaves it out of the libraries that record their source reads. The wrapper goes in before the
# seed, whose compile of B writes that setup.
other_lean_lake_library() {
  local_row "the service's setup marks Lake's library by its place under the service's sysroot"
  case $UNAME in
    Linux|Darwin) ;;
    *)
      echo "SKIP $ROW on $UNAME: Lake loads its own library as a plugin only on Linux and macOS"
      exit 0
      ;;
  esac
  native_fixture lean
  wrap_lean ffffffffffffffffffffffffffffffffffffffff
  seed T.B
  b_setup > "$CASE/B.setup.json"
  check setup_watch "$CASE/B.setup.json" without-lake
}

run_row S-1 string_edit 'a -- b' 'a -- c'
run_row S-2 string_edit '--x' '--y'
run_row S-3 comment_error '/- a /- b -/ c -/' '/- a /- b -- c -/'
run_row S-4 comment_error '-- note' '/- note'
run_row S-5 macro_read
run_row S-6 file_map_read
run_row S-7 macro_read
run_row S-8 exit_edit
run_row S-9 doc_read
run_row S-9-tactic doc_tactic
run_row S-9-eval doc_eval
run_row S-10 sorry_move
run_row S-11 header_reader
run_row S-12-lean-library precompiled_import lean
run_row S-13-c-linked-library precompiled_import c
run_row S-14-c-object-facet precompiled_import facet
run_row S-15-inline-c-library precompiled_import inline
run_row S-16-plugin-error plugin_error
run_row S-17-lake-override lake_override
run_row S-18-other-lean-lake-library other_lean_lake_library
run_row R-0-metadata metadata_reader metadata
run_row R-0-symlinkMetadata metadata_reader symlinkMetadata
if [[ $OS != Windows_NT ]]; then
  run_row R-0-realPath realpath_reader
fi
finish_rows
