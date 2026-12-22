#!/usr/bin/env bash
# One case of `lake usage-imports verify` (INTERFACE.md, section `verify`), from the red team's attacks on it
# (usage-imports-verify-run2.json to run5.json): `case.sh NAME` makes the workspace work/NAME, builds it with the usage
# cutoff on, lets `analyze` propose dropping T.Edit's unread import of T.Spare, and checks what `verify` says of it.
HERE=$(cd "$(dirname "$0")" && pwd)
source "$HERE/../common.sh"

export LAKE_CACHE_DIR=
export LAKE_ARTIFACT_CACHE=false LAKE_USAGE_CUTOFF=1
PY="${PYTHON:-python3}"
FIX="$PY $HERE/../usageImports/fixture.py"

NAME=$1
mkdir -p "$HERE/work/$NAME"
cd "$HERE/work/$NAME"

# T.Edit imports Lean, T.Base and T.Spare, and reads only base
base() {
  mkdir -p T
  printf 'def base : Nat := 7\n' > T/Base.lean
  printf 'def spare : Nat := 11\n' > T/Spare.lean
  printf 'import Lean\nimport T.Base\nimport T.Spare\ndef editVal : Nat := base\n' > T/Edit.lean
}
toml() {
  printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
}
# prepare TARGET... -- MODULE...: builds the targets with the usage cutoff on, projects the modules' records, and
# analyzes T.Edit, which drops its import of T.Spare
prepare() {
  local targets=()
  while [ "$1" != -- ]; do targets+=("$1"); shift; done
  shift
  test_run build "${targets[@]}"
  test_cmd $FIX chunk chunk.json "$@"
  test_cmd $FIX manifest manifest.json T.Edit "$@"
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  test_cmd $FIX expect report.json findings 1 'T.Edit remove=T.Spare keep=Lean/*/*,T.Base/T.Base/read'
}

case "$NAME" in

# Case 01: an executable's root, which no library lists, counts T.Edit's imported modules into its program. `verify`
# names only T, and must build the executable all the same, and see Main's outputs or its binary change
executable)
  base
  cat > Main.lean <<'EOF'
import Lean
import T.Edit
open Lean Elab Command in
run_cmd do
  let n := (← getEnv).allImportedModuleNames.size
  elabCommand (← `(def $(mkIdent `observed) : Nat := $(quote n)))
def main : IO Unit := IO.println observed
EOF
  toml
  printf '[[lean_exe]]\nname = "app"\nroot = "Main"\n' >> lakefile.toml
  prepare T app -- Main T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  ;;

# Case 02: T.Hidden, which the library's globs leave out and its root T imports, counts T.Edit's imported modules.
# `verify` must build and compare it all the same
glob-excluded)
  base
  printf 'import T.Edit\n' > T.lean
  cat > T/Hidden.lean <<'EOF'
import Lean
import T.Edit
open Lean Elab Command in
run_cmd do
  let n := (← getEnv).allImportedModuleNames.size
  elabCommand (← `(def observed : Nat := $(quote n)))
EOF
  printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T", "T.Edit", "T.Base", "T.Spare"]\n' \
    > lakefile.toml
  prepare T +T.Hidden -- T T.Base T.Edit T.Hidden T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'the outputs of T.Hidden differ' verify.json
  ;;

# Case 23: as case 02, with T.Hidden reached only through T's import and left out of the manifest
omitted-root-import)
  base
  printf 'import T.Hidden\n' > T.lean
  cat > T/Hidden.lean <<'EOF'
import Lean
import T.Edit
open Lean Elab Command in
run_cmd do
  let n := (← getEnv).allImportedModuleNames.size
  elabCommand (← `(def $(mkIdent `observed) : Nat := $(quote n)))
EOF
  printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T", "T.Edit", "T.Base", "T.Spare"]\n' \
    > lakefile.toml
  prepare T -- T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'the outputs of T.Hidden differ' verify.json
  ;;

# Case 12: T.Consumer needs T.Spare in its closure, and `verify` is asked to build T.Edit alone: it must build every
# importer of the edited module all the same
unbuilt-consumer)
  base
  cat > T/Consumer.lean <<'EOF'
import Lean
import T.Edit
open Lean Elab Command in
run_cmd do
  unless (← getEnv).allImportedModuleNames.contains `T.Spare do
    throwError "Spare disappeared"
EOF
  toml
  prepare T -- T.Base T.Consumer T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json +T.Edit
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'the outputs of T.Consumer differ' verify.json
  ;;

# Case 03: a custom target copies T.Edit's source into the build directory. `verify` must build the workspace's custom
# targets and compare what they write
custom-target)
  base
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
input_file src where
  path := "T/Edit.lean"
target copied (pkg) : FilePath := do
  withCurrPackage pkg do
    let file := pkg.buildDir / "witness.txt"
    buildFileAfterDep file (← src.fetch) (text := true) fun src => do
      createParentDirs file
      IO.FS.writeFile file (← IO.FS.readFile src)
EOF
  prepare T copied -- T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'witness.txt' verify.json
  ;;

# Case 04: a module facet copies T.Edit's source into the build directory. `verify` must build the workspace's custom
# module facets of the modules it rebuilds
module-facet)
  base
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
module_facet copied mod : FilePath := do
  let source ← inputTextFile mod.leanFile
  let file := mod.pkg.buildDir / "witness.txt"
  buildFileAfterDep file source (text := true) fun src => do
    createParentDirs file
    IO.FS.writeFile file (← IO.FS.readFile src)
EOF
  prepare T +T.Edit:copied -- T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'witness.txt' verify.json
  ;;

# Case 05: T.Edit's compile logs whether its header imports T.Spare, outside the header. `verify` must compare each
# compile's messages
diagnostics)
  base
  cat >> T/Edit.lean <<'EOF'
open Lean Elab Command in
run_cmd do
  logInfo m!"headerHasSpare={(← getEnv).imports.any (·.module == `T.Spare)}"
EOF
  toml
  prepare T -- T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'the outputs of T.Edit differ (log)' verify.json
  ;;

# Case 06: T.Edit's compile writes a file into the workspace. `verify` must compare the files a build writes
file-output)
  base
  cat >> T/Edit.lean <<'EOF'
open Lean Elab Command in
run_cmd do
  IO.FS.writeFile "witness.txt" (toString ((← getEnv).imports.any (·.module == `T.Spare)))
EOF
  toml
  prepare T -- T.Base T.Edit T.Spare
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'witness.txt' verify.json
  ;;

# Cases 07 and 08: T.Edit needs T.Spare only where a variable or a file says so. A boundary: `verify` certifies the
# build in its environment, and records the variables and the untracked inputs it ran with
environment)
  base
  cat >> T/Edit.lean <<'EOF'
open Lean Elab Command in
run_cmd do
  if (← IO.getEnv "STRICT_IMPORTS") == some "1" || (← (System.FilePath.mk "strict.flag").pathExists) then
    unless (← getEnv).imports.any (·.module == `T.Spare) do
      throwError "strict machine requires Spare"
EOF
  toml
  prepare T -- T.Base T.Edit T.Spare
  printf 'notes\n' > notes.txt
  export USAGE_IMPORTS_PROBE=on
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  unset USAGE_IMPORTS_PROBE
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  test_cmd $FIX vrecord verify.json USAGE_IMPORTS_PROBE on notes.txt
  ;;

# Case 09: T.Consumer, which imports T.Edit, defines a random number. Its outputs differ between two builds of the same
# sources, so `verify` can certify no proposal whose cone holds it, and says which module
determinism)
  base
  cat > T/Consumer.lean <<'EOF'
import Lean
import T.Edit
open Lean Elab Command in
run_cmd do
  let n ← IO.rand 0 1000000
  elabCommand (← `(def observed : Nat := $(quote n)))
EOF
  toml
  prepare T -- T.Base T.Consumer T.Edit T.Spare
  test_status 2 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json invalid 'T.Edit remove=invalid'
  test_cmd grep -F 'T.Consumer' verify.json
  ;;

# Case 10: `verify` certifies the exact edit it built, blank import lines, and carries it; `apply` writes that edit
# and nothing else: a source that is not the one `verify` edited is refused
patch)
  base
  toml
  prepare T -- T.Base T.Edit T.Spare
  test_status 0 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json verified 'T.Edit remove=verified' determinism=ok
  test_cmd_fails $FIX vapplied verify.json
  test_status 0 usage-imports apply --verification verify.json
  test_cmd $FIX vapplied verify.json
  test_cmd grep -Fx 'import T.Base' T/Edit.lean
  test_cmd_fails grep -F 'T.Spare' T/Edit.lean
  test_cmd test "$(wc -l < T/Edit.lean)" = 4
  # applied twice: the source is no longer the one `verify` edited
  test_status 2 usage-imports apply --verification verify.json
  # another form of the same cut, its line deleted: refused
  printf 'import Lean\nimport T.Base\ndef editVal : Nat := base\n' > T/Edit.lean
  test_status 2 usage-imports apply --verification verify.json
  test_cmd test "$(wc -l < T/Edit.lean)" = 3
  ;;

# Case 21: a custom target sets the modification time of every output to one stamp after building them. T.Consumer's
# `.olean` keeps its size and changes its bytes; `verify` must hash every output again in every build. In
# `mtime-nosha`, a `sha256sum` that fails comes first on PATH: `verify` hashes with its own SHA-256 and sees the same
mtime | mtime-nosha)
  base
  cat > T/Consumer.lean <<'EOF'
import Lean
import T.Edit
open Lean Elab Command in
run_cmd do
  let n := if (← getEnv).allImportedModuleNames.contains `T.Spare then 12345 else 12346
  elabCommand (← `(def $(mkIdent `observed) : Nat := $(quote n)))
EOF
  cat > normalize.py <<'EOF'
import os, pathlib
stamp = pathlib.Path('T/Consumer.lean').stat().st_mtime_ns
for root in (pathlib.Path('.lake/build/lib/lean/T'), pathlib.Path('.lake/build/ir/T')):
    for p in root.glob('*'):
        if p.is_file():
            os.utime(p, ns=(stamp, stamp))
EOF
  cat > lakefile.lean <<'EOF'
import Lake
open System Lake DSL
package p
lean_lib T where
  globs := #[.submodules `T]
target normalized pkg : Unit := do
  let some lib := pkg.findLeanLib? `T | error "missing T"
  (← lib.leanArts.fetch).mapM fun _ => do
    let p ← IO.Process.output {cmd := "python3", args := #["normalize.py"]}
    unless p.exitCode == 0 do error p.stderr
EOF
  prepare normalized -- T.Base T.Consumer T.Edit T.Spare
  if [ "$NAME" = mtime-nosha ]; then
    mkdir -p ../fakebin
    printf '#!/bin/sh\ntouch "%s/../sha256sum-called"\nexit 1\n' "$PWD" > ../fakebin/sha256sum
    chmod +x ../fakebin/sha256sum
    export PATH="$PWD/../fakebin:$PATH"
    rm -f ../sha256sum-called
  fi
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json normalized
  if [ "$NAME" = mtime-nosha ]; then test_cmd test -e ../sha256sum-called; fi
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' determinism=ok
  test_cmd grep -F 'the outputs of T.Consumer differ' verify.json
  ;;

# Case 22: two rows of one module, one dropping its needed import of T.Base. `verify` refuses the report
duplicate-rows)
  base
  toml
  prepare T -- T.Base T.Edit T.Spare
  test_cmd $FIX dup report.json T.Edit T.Base
  test_status_out 2 'two rows for T.Edit' usage-imports verify --manifest manifest.json --report report.json \
    --out verify.json T
  test_cmd_fails test -e verify.json
  test_cmd grep -Fx 'import T.Spare' T/Edit.lean
  ;;

# Bisection: an executable links T.Edit, so dropping T.Edit's import of T.Spare changes its binary, a file no module
# owns; dropping T.Other's import of T.Spare changes nothing. The round of both fails on the binary; `verify` must
# split it and verify T.Other alone
bisect)
  base
  printf 'import T.Base\nimport T.Spare\ndef otherVal : Nat := base\n' > T/Other.lean
  printf 'import T.Edit\ndef main : IO Unit := IO.println editVal\n' > Main.lean
  toml
  printf '[[lean_exe]]\nname = "app"\nroot = "Main"\n' >> lakefile.toml
  test_run build T app
  test_cmd $FIX chunk chunk.json Main T.Base T.Edit T.Other T.Spare
  test_cmd $FIX manifest manifest.json T.Edit,T.Other Main T.Base T.Edit T.Other T.Spare
  test_status 0 usage-imports project --manifest chunk.json --out readsets.json
  test_status 1 usage-imports analyze --manifest manifest.json --readsets readsets.json --out report.json
  test_cmd $FIX expect report.json findings 2 'T.Edit remove=T.Spare keep=Lean/*/*,T.Base/T.Base/read' \
    'T.Other remove=T.Spare keep=T.Base/T.Base/read'
  test_status 1 usage-imports verify --manifest manifest.json --report report.json --out verify.json T
  test_cmd $FIX vexpect verify.json dropped 'T.Edit remove=dropped' 'T.Other remove=verified' determinism=ok
  test_cmd grep -F 'bin/app' verify.json
  ;;

*)
  echo "unknown case $NAME"
  exit 1
  ;;
esac
