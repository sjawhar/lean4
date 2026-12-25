#!/usr/bin/env bash
source ../common.sh
# A C compiler outside the toolchain (`LEAN_CC`, as the experiment images set `LEAN_CC=clang-21`) is bound by its
# content (`Lake.Internal.nativeReuse`, `CcIdentity`): a no-change build runs no compiler and no linker, and each of the
# compiler's binary, a flag, or a header in an include directory it searches outside the toolchain and the workspace,
# when it changes, builds the native steps again. The compiler is a wrapper script at a path of the test's
# (`$W/bin/cc`), which runs the system's `cc`; the package precompiles `T.A`, so its build compiles `T.A`'s C object and
# links `T`'s shared library, both with that compiler; `$W/inc` is an include directory outside the workspace that the
# compiler searches (`-isystem`).
./clean.sh
mkdir -p work
W=$PWD/work
mkdir -p "$W/bin" "$W/inc" "$W/t/T"
SYS_CC=$(command -v cc)
printf '#!/bin/sh\nexec %s "$@"\n' "$SYS_CC" > "$W/bin/cc"
chmod +x "$W/bin/cc"
printf '/* a system header */\n#define T_H 1\n' > "$W/inc/t.h"
export LEAN_CC="$W/bin/cc"
cd "$W/t"
# lakefile ARGS: the package, with ARGS as T's `moreLeancArgs`
lakefile() {
  printf 'name = "t"\ndefaultTargets = ["T"]\n\n[[lean_lib]]\nname = "T"\nprecompileModules = true\nmoreLeancArgs = [%s]\n' \
    "$1" > lakefile.toml
}
lakefile "\"-isystem\", \"$W/inc\""
printf 'def T.a : Nat := 1\n' > T/A.lean
printf 'import T.A\ndef T.b : Nat := T.a + 1\n' > T.lean
# native NAME: `lake build -v` into NAME.out; prints how many native steps it built (C objects, shared libraries)
native() {
  "$LAKE" build -v > "$1.out" 2>&1 || { cat "$1.out"; echo "FAILURE: build $1 failed"; exit 1; }
  grep -cE 'Built T[^ ]*:(c\.o|shared|dynlib)' "$1.out" || true
}
first=$(native first)
echo "first build: $first native steps"
test_exp "$first" -ge 2
# The build's C compiler is the wrapper, outside the bundle, and nothing says it is always built
no_match_text 'always built' first.out
# 1. a no-change build runs no compiler and no linker
test_cmd_eq 0 native noop
# 2. another compiler at the same path (the wrapper's bytes change) builds the native steps again
printf '#!/bin/sh\n# another compiler\nexec %s "$@"\n' "$SYS_CC" > "$W/bin/cc"
n=$(native othercc); echo "another compiler: $n"; test_exp "$n" -ge 2
test_cmd_eq 0 native othercc-noop
# 3. a changed flag builds them again
lakefile "\"-isystem\", \"$W/inc\", \"-O1\""
n=$(native flag); echo "changed flag: $n"; test_exp "$n" -ge 1
test_cmd_eq 0 native flag-noop
# 4. a changed header in an include directory the compiler searches builds them again
printf '/* a system header */\n#define T_H 2\n' > "$W/inc/t.h"
n=$(native header); echo "changed header: $n"; test_exp "$n" -ge 1
test_cmd_eq 0 native header-noop
# 5. a header added to that directory builds them again (it could shadow one the compile finds later)
printf '#define U_H 1\n' > "$W/inc/u.h"
n=$(native added); echo "added header: $n"; test_exp "$n" -ge 1
test_cmd_eq 0 native added-noop
# 6. the same compiler at another path (the wrapper's bytes copied) keeps every native step
mkdir -p "$W/bin2" && cp "$W/bin/cc" "$W/bin2/cc"
LEAN_CC="$W/bin2/cc" test_cmd_eq 0 native moved

# The two other ways a compiler arrives, each in a fresh copy of the package: `LEAN_CC` naming a command on `PATH` (the
# experiment pods' `clang-21`), and nothing set, so that Lake runs `cc` from `PATH`. In each, a no-change build runs no
# compiler and no linker, and another compiler under that name builds the native steps again.
for mode in bare unset; do
  echo "--- compiler: $mode"
  d="$W/$mode"; mkdir -p "$d/bin"
  printf '#!/bin/sh\nexec %s "$@"\n' "$SYS_CC" > "$d/bin/cc" && chmod +x "$d/bin/cc"
  cp "$d/bin/cc" "$d/bin/mycc"
  cp -r "$W/t" "$d/t" && rm -rf "$d/t/.lake"
  (
    cd "$d/t"
    export PATH="$d/bin:$PATH"
    if [ "$mode" = bare ]; then export LEAN_CC=mycc; name=mycc; else unset LEAN_CC; name=cc; fi
    first=$(native first); echo "first build: $first"; test_exp "$first" -ge 2
    no_match_text 'always built' first.out
    test_cmd_eq 0 native noop
    printf '#!/bin/sh\n# another compiler\nexec %s "$@"\n' "$SYS_CC" > "$d/bin/$name"
    n=$(native othercc); echo "another compiler: $n"; test_exp "$n" -ge 2
    test_cmd_eq 0 native othercc-noop
  )
done
