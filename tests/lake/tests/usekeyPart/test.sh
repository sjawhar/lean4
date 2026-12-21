#!/usr/bin/env bash
source ../common.sh

# The part of a module's usage key that `lean --usekey` writes (`doc/dev/usekey-part.md`, format version 3) is what
# Lake computes of its version-27 key today: joined with Lake's client fields it is the key Lake writes, byte for byte,
# and the compact record that `lean --usage-compact` writes beside it is the usage index's compact record (`check.py`,
# which also checks that a changed byte fails each comparison). A wrapper of the toolchain's `lean` adds either option
# that Lake does not pass next to `--usage`, and keeps a copy of each file (`wrap-lean.sh`).
#
# The package `p`: `P.M` is a `module` file; `P.N` is a `module` file that imports it (a closure of `module` files: pins,
# `.olean.server` and `.olean.private`, an exported view); `P.A` declares a macro and a simp lemma; `P.B` imports `P.A`
# and `P.M` and uses the macro and the lemma (a plain importer of a `module` file, `flat`, with `P.A` one of its `extra`
# modules); `P.C` imports `P.B` and `P.N`. A second build after a new declaration in `P.A` writes the keys of another
# compile of `P.A` and the records of its importers. Each kind of key must occur (`--require`).
./clean.sh
mkdir -p work && cd work
HERE=$(pwd)
SYSROOT=$(lean --print-prefix)
bash ../wrap-lean.sh link "$SYSROOT" "$HERE/tc" "$HERE/parts"
export LAKE_OVERRIDE_LEAN=true LEAN_SYSROOT="$HERE/tc" LAKE_USAGE_CUTOFF=1
export LAKE_CACHE_DIR="$HERE/cache" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true

mkdir -p p/P
printf 'name = "p"\n[[lean_lib]]\nname = "P"\n' > p/lakefile.toml
printf 'module\n\npublic def m : Nat := 3\n' > p/P/M.lean
printf 'module\n\npublic import P.M\n\npublic def n : Nat := m + 1\n' > p/P/N.lean
cat > p/P/A.lean <<'EOF'
def a : Nat := 1
macro "twice " x:term:max : term => `($x + $x)
@[simp] theorem a_eq : a = 1 := rfl
EOF
cat > p/P/B.lean <<'EOF'
import P.A
import P.M
def b : Nat := twice a + m
theorem ta : a + 0 = 1 := by simp
EOF
printf 'import P.B\nimport P.N\ndef c : Nat := b + n\n' > p/P/C.lean

test_run -d p build P.C
printf 'def a2 : Nat := 7\n' >> p/P/A.lean
test_run -d p build P.C

test_cmd python3 ../check.py --require=module,flat-importer,exported,plain "$HERE/parts" "$SYSROOT/bin/lean" \
  "$HERE/p" "$HERE/cache"
