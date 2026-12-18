#!/usr/bin/env bash
# A module's `.olean` holds only what its own inputs and the imported data its compile read decide (LINUX-2693 step 2):
# no closure digest, which covers the compiler tables of every module of the closure. So a build that keeps a module
# whose reads are unchanged, and gives it the outputs of an earlier compile, holds the bytes a fresh compile writes.
# `T.X` imports `T.A`, which imports `T.Q`; `T.Q` gains a `@[csimp]` entry, which `T.X` does not read. The entry changes
# `T.Q`'s cross-module compiler tables, and so the closure digest of `T.X` (the first control), yet a compile of `T.X`
# after it, incremental or clean, writes the `.olean` the first build wrote. An edit of a declaration `T.X` uses
# changes that `.olean` (the second control), so the comparison can fail.
source ../common.sh

./clean.sh
mkdir -p work && cd work
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
export LAKE_USAGE_CUTOFF=1

X=.lake/build/lib/lean/T/X.olean
# closure_x: the `closure` digest of `T.X`'s `.usage`, from its pack or a file of its own
closure_x() {
  local stem=.lake/build/lib/lean/T/X
  { if [ -f "$stem.usepack" ]; then usepack_part "$stem.usepack" u; else cat "$stem.usage"; fi; } |
    sed -n 's/^{"closure":"\([0-9a-f]*\)".*/\1/p'
}

mkdir -p T
printf 'name = "test"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\n' > lakefile.toml
printf 'import T.X\n' > T.lean
printf 'def qf (n : Nat) : Nat := n + 0\ndef qg (n : Nat) : Nat := n\n' > T/Q.lean
printf 'import T.Q\ndef a : Nat := 1\n' > T/A.lean
printf 'import T.A\ndef x : Nat := a + 1\n' > T/X.lean
test_run build
cp "$X" X.0.olean
c0=$(closure_x)
test_exp -n "$c0"

printf '@[csimp] theorem qf_eq_qg : @qf = @qg := by funext n; simp [qf, qg]\n' >> T/Q.lean
test_run build
c1=$(closure_x)
test_exp -n "$c1"
# the first control: the entry reaches `T.X`'s closure digest
test_exp "$c0" != "$c1"
test_cmd cmp X.0.olean "$X"
# and a build from scratch of the same sources writes the same `.olean`
rm -rf .lake
test_run build
test_cmd cmp X.0.olean "$X"

# the second control: `T.X` uses `a`, whose digest is in `T.X`'s `.olean`; a build from scratch after an edit of `a`
# writes other bytes
printf 'import T.Q\ndef a : Nat := 2\n' > T/A.lean
rm -rf .lake
test_run build
test_cmd_fails cmp -s X.0.olean "$X"
