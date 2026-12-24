#!/usr/bin/env bash
# What Lake's trace of a module or a native artifact holds of the toolchain beyond its stamp (C3 of
# doc/dev/usage-trace.md). A copy of the toolchain gets changes of files outside the compiler alone (each set with its
# manifest line by `setfile.py`), which keep `compilerDigest`, the stamp and the toolchain's admission:
# - toolchain modules outside the compiler (`Lake.addToolchainImport`): when a Lake module file is added, the module
#   that imports a Lake module is decided again (its trace moved), and the ones that import only the compiler's modules
#   are replayed by their traces;
# - a toolchain file read by compile-time code (`Lake.ModuleReads.checks`, made on the trace route by
#   `ModuleReads.trace?`): when the file it read changes, the module that read it builds again, and the one that
#   imports only the compiler's modules does not;
# - the native compiler and linker (`ToolchainTraces.nativeCompile`, `nativeLink`, `Lake.addCcTrace` and
#   `Lake.addLinkerTrace`): the copy bundles a C compiler and a linker, as a release does (`bin/clang`, `bin/ld.lld`; here
#   scripts that run this machine's `cc`, which looks for the programs it runs beside itself as Clang does, and
#   `ld.lld`), and the library Tn is precompiled and linked with `-fuse-ld=lld`. Only `bin/clang` replaced (other bytes,
#   the same path and behaviour): Tn.A's object compiles and its module library links again. Only `bin/ld.lld` replaced
#   likewise: the library links again. Only `include/lean/lean.h` changed: the object compiles again. A C compiler
#   outside the toolchain (`LEAN_CC`) whose `ld.lld` beside it is replaced: the library links again;
# - the linker that a GCC specs file selects (`-specs=` with `*linker:`, which the driver's `-###` output applies): the
#   library Ts links with this machine's `gcc` and a specs file whose linker is a script L that runs `collect2`. Only L
#   replaced: the library links again;
# - the archiver (`Lake.addArchiverTrace`): Tn's static library with an archiver outside the toolchain (`LEAN_AR`), a
#   script that runs this machine's `ar`, so that its `--version` text is `ar`'s whatever its bytes. Only the script
#   replaced: the library is archived again;
# - `leanir` (`Lake.leanirTrace`): Tl.P's code generation is postponed (`compiler.postponeCompile`), so `leanir` writes
#   its IR and C file; the twin Tw.Q's is not. Only `bin/leanir` replaced (the same program with bytes after it): Tl.P's
#   code is generated again, and Tw.Q replays by its trace. Only a part of the `LeanIR` modules changed
#   (`lib/lean/LeanIR.olean`, which no compile here imports): the same.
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

# The native rows: a workspace whose library Tn is precompiled, so that Tn.B's compile loads Tn.A's module library
cd "$TEST_DIR"
mkdir -p work/nws/Tn
printf 'name = "tn"\n\n[[lean_lib]]\nname = "Tn"\nglobs = ["Tn.+"]\nprecompileModules = true\n' > work/nws/lakefile.toml
printf 'moreLinkArgs = ["-fuse-ld=lld"]\n' >> work/nws/lakefile.toml
printf 'def Tn.a : Nat := 1\n' > work/nws/Tn/A.lean
printf 'import Tn.A\n\ndef Tn.b : Nat := Tn.a + 1\n' > work/nws/Tn/B.lean
LLD=$(command -v ld.lld) || { echo "FAILURE: UNKNOWN: no ld.lld on PATH"; exit 1; }
CC=$(command -v cc)
LOGS=$PWD/work/logs; mkdir -p "$LOGS"
# driver DIR VERSION: the text of a C compiler driver in DIR, which logs its arguments and runs this machine's `cc`
# looking for programs in DIR first (`-B`); VERSION only changes its bytes
driver() {
  printf '#!/bin/sh\n# %s\necho "$*" >> "%s/%s.cc.log"\nexec "%s" -B"${0%%/*}/" "$@"\n' \
    "$2" "$LOGS" "$(basename "$1")" "$CC"
}
# compiled LOG: a driver's log holds a compile (`-c`) that is no probe of its identity (`-###`)
compiled() { grep -qP -- '^(?!.*-###)(.* )?-c( |$)' "$1"; }
# linker DIR VERSION: the text of an `ld.lld` in DIR, which logs that it ran and runs this machine's `ld.lld`
linker() {
  printf '#!/bin/sh\n# %s\necho run >> "%s/%s.ld.log"\nexec "%s" "$@"\n' "$2" "$LOGS" "$(basename "$1")" "$LLD"
}
python3 "$SETFILE" --exec "$TC" bin/clang "$(driver "$TC/bin" one)"
python3 "$SETFILE" --exec "$TC" bin/ld.lld "$(linker "$TC/bin" one)"
"$TC/bin/lean" --verify-toolchain
cd work/nws
# nbuild NAME [ENV...]: builds Tn with the copy's Lake, its output in NAME.out; with no `LEAN_CC` of the test's
# environment, so that the copy's own compiler builds it unless ENV names one
nbuild() {
  local name=$1; shift
  env -u LEAN_CC "$@" "$TC/bin/lake" build -v Tn > "$name.out" 2>&1
  cat "$name.out"
}
nbuild native1
match_pat 'Built Tn\.A:c\.o' native1.out
match_pat 'Built Tn\.A:dynlib' native1.out
# The bundled compiler compiled the object, and the bundled linker linked the library
test_cmd compiled "$LOGS/bin.cc.log"
test_exp -s "$LOGS/bin.ld.log"
nbuild native2
no_match_pat 'Built Tn\.' native2.out

python3 "$SETFILE" --exec "$TC" bin/clang "$(driver "$TC/bin" two)"
nbuild nativecc
match_pat 'Built Tn\.A:c\.o' nativecc.out
match_pat 'Built Tn\.A:dynlib' nativecc.out

: > "$LOGS/bin.ld.log"
python3 "$SETFILE" --exec "$TC" bin/ld.lld "$(linker "$TC/bin" two)"
nbuild nativeld
match_pat 'Built Tn\.A:dynlib' nativeld.out
test_exp -s "$LOGS/bin.ld.log"

cp "$TC/include/lean/lean.h" "$LOGS/lean.h"
printf '/* a change of the header alone */\n' >> "$LOGS/lean.h"
python3 "$SETFILE" "$TC" include/lean/lean.h "@$LOGS/lean.h"
nbuild nativeheader
match_pat 'Built Tn\.A:c\.o' nativeheader.out

# A C compiler outside the toolchain, whose linker the toolchain's files do not hold
CDRV=$LOGS/cdrv; mkdir -p "$CDRV"
driver "$CDRV" one > "$CDRV/cc"; linker "$CDRV" one > "$CDRV/ld.lld"; chmod +x "$CDRV/cc" "$CDRV/ld.lld"
nbuild custom1 LEAN_CC="$CDRV/cc"
match_pat 'Built Tn\.A:dynlib' custom1.out
test_exp -s "$LOGS/cdrv.ld.log"
nbuild custom2 LEAN_CC="$CDRV/cc"
no_match_pat 'Built Tn\.' custom2.out
linker "$CDRV" two > "$CDRV/ld.lld"
nbuild customld LEAN_CC="$CDRV/cc"
match_pat 'Built Tn\.A:dynlib' customld.out

# The linker that a specs file selects: L, a script that logs that it ran and runs `gcc`'s `collect2`
COLLECT2=$("$CC" -print-prog-name=collect2)
[ -x "$COLLECT2" ] || { echo "FAILURE: UNKNOWN: '$CC' names no collect2 ('$COLLECT2')"; exit 1; }
SPECS=$LOGS/specs; mkdir -p "$SPECS"
specld() {
  printf '#!/bin/sh\n# %s\necho run >> "%s/specld.log"\nexec "%s" "$@"\n' "$1" "$LOGS" "$COLLECT2" > "$SPECS/L"
  chmod +x "$SPECS/L"
}
specld one
printf '*linker:\n%s\n\n' "$SPECS/L" > "$SPECS/linker.specs"
cd "$TEST_DIR"
mkdir -p work/sws/Ts
printf 'name = "ts"\n\n[[lean_lib]]\nname = "Ts"\nglobs = ["Ts.+"]\nprecompileModules = true\n' > work/sws/lakefile.toml
printf 'moreLinkArgs = ["-specs=%s"]\n' "$SPECS/linker.specs" >> work/sws/lakefile.toml
printf 'def Ts.a : Nat := 1\n' > work/sws/Ts/A.lean
printf 'import Ts.A\n\ndef Ts.b : Nat := Ts.a + 1\n' > work/sws/Ts/B.lean
cd work/sws
# spbuild NAME: builds Ts with the copy's Lake and this machine's `gcc`, its output in NAME.out
spbuild() { env LEAN_CC="$CC" "$TC/bin/lake" build -v Ts > "$1.out" 2>&1; cat "$1.out"; }
spbuild specs1
match_pat 'Built Ts\.A:dynlib' specs1.out
test_exp -s "$LOGS/specld.log"
spbuild specs2
no_match_pat 'Built Ts\.' specs2.out
specld two
spbuild specsld
match_pat 'Built Ts\.A:dynlib' specsld.out

# The archiver: a script that logs that it ran and runs this machine's `ar`
cd "$TEST_DIR/work/nws"
AR_REAL=$(command -v ar) || { echo "FAILURE: UNKNOWN: no ar on PATH"; exit 1; }
ARD=$LOGS/ard; mkdir -p "$ARD"
archiver() {
  printf '#!/bin/sh\n# %s\necho run >> "%s/ar.log"\nexec "%s" "$@"\n' "$1" "$LOGS" "$AR_REAL" > "$ARD/ar"
  chmod +x "$ARD/ar"
}
# sbuild NAME: builds Tn's static library with the copy's Lake and its compiler, and the archiver script
sbuild() { env -u LEAN_CC LEAN_AR="$ARD/ar" "$TC/bin/lake" build -v Tn:static > "$1.out" 2>&1; cat "$1.out"; }
archiver one
sbuild archive1
test_exp -s "$LOGS/ar.log"
: > "$LOGS/ar.log"
sbuild archive2
test_exp ! -s "$LOGS/ar.log"
archiver two
sbuild archiver
test_exp -s "$LOGS/ar.log"

# leanir: the library Tl postpones its code generation, the twin library Tw does not
cd "$TEST_DIR"
mkdir -p work/lws/Tl work/lws/Tw
printf 'name = "tl"\n\n[[lean_lib]]\nname = "Tl"\nglobs = ["Tl.+"]\n' > work/lws/lakefile.toml
printf 'leanOptions = { compiler.postponeCompile = true }\n\n[[lean_lib]]\nname = "Tw"\nglobs = ["Tw.+"]\n' \
  >> work/lws/lakefile.toml
printf 'module\n\npublic def Tl.p : Nat := 1\n' > work/lws/Tl/P.lean
printf 'module\n\npublic def Tw.q : Nat := 2\n' > work/lws/Tw/Q.lean
cd work/lws
# lbuild NAME: builds the C files of Tl.P and Tw.Q with the copy's Lake, its output in NAME.out
lbuild() { env -u LEAN_CC "$TC/bin/lake" build -v Tl.P:c Tw.Q:c > "$1.out" 2>&1; cat "$1.out"; }
lbuild leanir1
match_pat 'Built Tl\.P:irArts' leanir1.out
test_exp -f .lake/build/ir/Tl/P.c
lbuild leanir2
no_match_pat 'Built T' leanir2.out
cp "$TC/bin/leanir" "$LOGS/leanir"
printf 'bytes after the program' >> "$LOGS/leanir"
python3 "$SETFILE" --exec "$TC" bin/leanir "@$LOGS/leanir"
lbuild leanirexe
match_pat 'Built Tl\.P:irArts' leanirexe.out
no_match_pat 'Built Tw\.Q|Kept Tw\.Q' leanirexe.out
cp "$TC/lib/lean/LeanIR.olean" "$LOGS/LeanIR.olean"
printf 'bytes after the data' >> "$LOGS/LeanIR.olean"
python3 "$SETFILE" "$TC" lib/lean/LeanIR.olean "@$LOGS/LeanIR.olean"
lbuild leanirpart
match_pat 'Built Tl\.P:irArts' leanirpart.out
no_match_pat 'Built Tw\.Q|Kept Tw\.Q' leanirpart.out
