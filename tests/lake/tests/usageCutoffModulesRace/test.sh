#!/usr/bin/env bash
source ../common.sh

# A composed closure with a `module` file below a row-checked plain intermediate (design R5.7). `P` and `X` are plain
# files of workspace `a`; `X` imports `K`, a `module` file of the shared dependency `dep`, so `X`'s closure is checked
# row by row and `P`'s is composed from `X`'s recorded closure. `X` records no closure edge to `K`, a `module` file.
# While `a`'s build holds after deciding `X` (in `Hold`, whose closure has no `K`, so its own key is unaffected),
# workspace `b` rebuilds `K` with an instance attribute on `l`, a declaration of `L`: an entry of a cross-module table
# for another module's name (`Lean.ModuleUsage.digestedCrossTables`), no new code, so `K`'s table digest changes, `K`
# has a valid new key, and `X`'s recorded closure still has `K`'s old tables. `P`, stale for an edit to `Slow` it does not read, must not be
# kept on `X`'s stale closure: its own row of `K` pins `K`'s tables.
./clean.sh
mkdir work
cd work

export LAKE_CACHE_DIR=
export LAKE_ARTIFACT_CACHE=false LAKE_USAGE_CUTOFF=1
# The `usage cutoff: decision ...` lines that the test matches (with `-v`)
export LAKE_USAGE_CUTOFF_TRACE=1

# No build can take `dep`'s build lock (a directory stands where its file would be), so `b` can rebuild `K` while a
# build of `a` holds. (With the lock, `b` waits: buildLockNested's L-1.)
mkdir -p dep a/T b
mkdir -p dep/.lake/build.lock
printf 'name = "shared"\n[[lean_lib]]\nname = "K"\n[[lean_lib]]\nname = "L"\n' > dep/lakefile.toml
printf 'module\npublic class C where\n  c : Nat\npublic def l : C := ⟨2⟩\n' > dep/L.lean
write_k() { printf 'module\npublic import L\n%b' "$1" > dep/K.lean; }
write_k ''
for ws in a b; do
  printf 'name = "%s"\n[[require]]\nname = "shared"\npath = "../dep"\n' $ws > $ws/lakefile.toml
done
printf '[[lean_lib]]\nname = "T"\n' >> a/lakefile.toml
printf 'import K\ndef x : Nat := 0\n' > a/T/X.lean
printf 'import T.X\nimport T.Slow\nimport T.Hold\ndef p : Nat := x\n' > a/T/P.lean

# Lines of a command that holds the build of the module it is in until the test creates `release`. The two files are
# under /tmp, which a compile's read record leaves out (`Lake.ModuleReads`): the compile sees `release` appear while it
# runs, and a recorded read of a file that changed while the compile ran would leave `Hold` without a key, so that `P`
# would compile for that, not for `K`'s pins
sync=$(mktemp -d /tmp/lake-modules-race.XXXXXX)
waiter() {
  printf '%s\n' '#eval do' \
    "  IO.FS.writeFile \"$sync/ready\" \"\"" \
    '  for _ in [:600] do' \
    "    if ← System.FilePath.pathExists \"$sync/release\" then return" \
    '    IO.sleep 100' \
    '  throw <| IO.userError "the test did not release the build"'
}
# `T.Hold` reads `T.Slow`'s value, so it compiles whenever `slow` changes, and holds the build while it compiles; `P`,
# which imports both and `X`, is decided after it.
write_slow() { printf 'def slow : Nat := %s\n' "$1" > a/T/Slow.lean; }
{ printf 'import T.Slow\n'; waiter; printf '#eval slow\n'; } > a/T/Hold.lean

write_slow 0
touch "$sync/release"
(cd a && test_run build T.P)
(cd b && test_run build K)
test_cmd usepack_has a/.lake/build/lib/lean/T/P.usepack k

# The race: an edit to `Slow` that `P` does not read makes `P` stale; while `Slow` holds the build, `b` rebuilds `K`.
rm -f "$sync/ready" "$sync/release"
write_slow 1
(cd a && "$LAKE" build -v T.P) > race.log 2>&1 &
pid=$!
for _ in $(seq 600); do
  test -f "$sync/ready" && break
  sleep 0.1
done
test_exp -f "$sync/ready"
write_k 'attribute [instance] l\n'
(cd b && test_run build K)
touch "$sync/release"
wait $pid && rc=0 || rc=$?
cat race.log
test_exp $rc = 0
no_match_text "Replayed T.P" race.log
match_text "Built T.P" race.log
match_text "usage cutoff: decision T.P: compile: a \`module\` file of its closure changed" race.log
rm -rf "$sync"
