#!/usr/bin/env bash
# What Lake's trace of a module holds of the toolchain beyond its stamp (C3 of doc/dev/usage-trace.md). A copy of the
# toolchain gets changes of Lake's files alone (a file under `lib/lean/Lake/`, set with its manifest line by
# `setfile.py`), which keep `compilerDigest`, the stamp and the toolchain's admission:
# - toolchain modules outside the compiler (`Lake.addToolchainImport`): when a Lake module file is added, the module
#   that imports a Lake module is decided again (its trace moved), and the ones that import only the compiler's modules
#   are replayed by their traces;
# - a toolchain file read by compile-time code (`Lake.ModuleReads.checks`, made on the trace route by
#   `ModuleReads.trace?`): when the file it read changes, the module that read it builds again, and the one that
#   imports only the compiler's modules does not.
# A build with nothing changed builds nothing (the control).
source ../common.sh

TEST_DIR=$PWD
./clean.sh
trap 'cd "$TEST_DIR" && ./clean.sh' EXIT
unset LAKE_OVERRIDE_LEAN LEAN_SYSROOT LEAN
SCRIPT=$(realpath ../../../../script/usage/compiler-digest.py)
SETFILE=$PWD/setfile.py
ROOT=$(realpath "$(lean --print-prefix)")
mkdir work
# A copy, not hard links: a link moves the status-change time of every file it links, which the admission of the
# toolchain the other tests run compares
cp -a "$ROOT" work/tc
TC=$PWD/work/tc
python3 "$SETFILE" "$TC" lib/lean/Lake/ReadProbe.olean "read by compile-time code, first"
"$TC/bin/lean" --verify-toolchain
DIGEST=$("$TC/bin/lean" --compiler-digest)
mkdir -p work/ws/Tt
printf 'name = "tt"\n\n[[lean_lib]]\nname = "Tt"\n' > work/ws/lakefile.toml
printf 'import Lean.Data.Json\n\ndef core : Nat := 1\n' > work/ws/Tt/Core.lean
printf 'import Lake.Util.Name\n\ndef withLake : Nat := 2\n' > work/ws/Tt/WithLake.lean
cat > work/ws/Tt/ReadsLake.lean <<'EOF'
#eval show IO Unit from do
  let tc := (← IO.appPath).parent.get!.parent.get!
  IO.println s!"probe: {(← IO.FS.readBinFile (tc / "lib" / "lean" / "Lake" / "ReadProbe.olean")).size}"
EOF
cd work/ws

build() {  # build NAME: builds the modules with the copy's Lake, its output in NAME.out
  "$TC/bin/lake" build -v Tt.Core Tt.WithLake Tt.ReadsLake > "$1.out" 2>&1
  cat "$1.out"
}
# change NAME TEXT: sets Lake's file NAME to TEXT in the copy, as an install would, keeping the compiler's identity
change() {
  python3 "$SETFILE" "$TC" "lib/lean/Lake/$1" "$2"
  python3 "$SCRIPT" check "$TC"
  "$TC/bin/lean" --verify-toolchain
  test_exp "$("$TC/bin/lean" --compiler-digest)" = "$DIGEST"
}
build first
match_pat 'Built Tt\.Core' first.out
match_pat 'Built Tt\.WithLake' first.out
match_pat 'Built Tt\.ReadsLake' first.out
build again
no_match_pat 'Built Tt\.' again.out

change TraceProbe.olean "a Lake module file no compile imports"
build addedmodule
# Tt.WithLake's trace moved, so it is decided again: the decision keeps it (its answers hold: the new file is in no
# closure), or it builds; a module replayed by its trace has neither line
match_pat 'Built Tt\.WithLake|Kept Tt\.WithLake' addedmodule.out
no_match_pat 'Built Tt\.Core|Kept Tt\.Core' addedmodule.out
no_match_pat 'Built Tt\.ReadsLake|Kept Tt\.ReadsLake' addedmodule.out

change ReadProbe.olean "read by compile-time code, second"
build readchanged
match_pat 'Built Tt\.ReadsLake' readchanged.out
no_match_pat 'Built Tt\.Core' readchanged.out
