#!/usr/bin/env bash
# The usage writer walks the kernel references of a module's used constants for at most
# `usage.referenceWalkBudget` subterms (`Lean.ModuleUsage.reachedByRefs`). A by-name read the walk
# reaches is covered by a used digest; one it has not reached by then stays in the module's `.usage`
# (`found`), and its change makes the module compile instead of being re-checked. `P.C` reads `A.w`
# by name (its `rfl` unfolds `B.u`, whose value is `A.w`), and the walk reaches `A.w` through `B.u`.
source ../common.sh

./clean.sh

# The stub checker is a bash script
if [ "$OS" = Windows_NT ]; then
  echo "SKIPPED: not supported on Windows"
  exit 0
fi

STUB="$PWD/../keptCheck/stub.sh"
mkdir -p work && cd work
export LAKE_ARTIFACT_CACHE=false LAKE_CACHE_DIR="$PWD/cache"
unset LAKE_KEPT_CHECKER LAKE_KEPT_EXCLUDE LAKE_KEPT_CHECKER_TIMEOUT STUB_MODE STUB_VERDICTS
# The checker needs the usage cutoff, which is off by default
export LAKE_USAGE_CUTOFF=1

OUT=.lake/build/lib/lean/P
# mkp DIR [LEAN_OPTIONS] -- package `p` with LEAN_OPTIONS in its `[leanOptions]`: `P.A` defines `A.v`
# and `A.w`, which `seta` changes; `P.B` imports `P.A` and uses only `A.w`; `P.C` imports `P.B` and
# proves `B.u = 0` by `rfl`
mkp() {
  mkdir -p "$1/P"
  printf 'name = "p"\n\n[leanOptions]\n%s\n[[lean_lib]]\nname = "P"\n' "${2:-}" > "$1/lakefile.toml"
  printf 'import P.C\n' > "$1/P.lean"
  printf 'import P.A\ntheorem B.ok : A.w = 0 := rfl\ndef B.u : Nat := A.w\n' > "$1/P/B.lean"
  printf 'import P.B\ntheorem C.ok : B.u = 0 := rfl\n' > "$1/P/C.lean"
  seta "$1" 1
}
# seta DIR V -- replace `P/A.lean` (a new file, as a checkout writes it) with `A.v := V` and
# `A.w := V - V`: `A.w` changes meaning but stays `0`, so its users re-check, and their proofs hold
seta() { rm -f "$1/P/A.lean"; printf 'def A.v : Nat := %s\ndef A.w : Nat := %s - %s\n' "$2" "$2" "$2" > "$1/P/A.lean"; }
# `P.B` is never a candidate: it compiles, so that `P.C` is decided, and compiled, against the
# `P.B` a build from scratch makes (a kept `P.B` keeps its old digests, which `P.C`'s `.olean` would
# then record)
printf 'P.B\n' > exclude
# A dotted TOML key is a nested table, which Lake reads as the dotted option name
BUDGET='usage.referenceWalkBudget = 1'

# With the default budget, `A.w` is reached: `P.C` is re-checked
mkp t1
test_run -d t1 build P
seta t1 2
export STUB_LOG="$PWD/t1.log"
LAKE_KEPT_CHECKER="$STUB" LAKE_KEPT_EXCLUDE="$PWD/exclude" test_out 'Checked P.C' -d t1 build P
match_text 'Built P.B' produced.out
no_match_text 'Built P.C' produced.out
test_cmd grep -qx P.C t1.log

# With a budget of one subterm, it is not: the change of `A.w` compiles `P.C`, and the checker is
# not asked about it
mkp t2 "$BUDGET"
test_run -d t2 build P
seta t2 2
export STUB_LOG="$PWD/t2.log"
LAKE_KEPT_CHECKER="$STUB" LAKE_KEPT_EXCLUDE="$PWD/exclude" test_out 'Built P.C' -d t2 build P
match_text 'not asked: a declaration it read by name, A.w, changed' produced.out
no_match_text 'Checked P.C' produced.out
test_cmd_fails grep -qsx P.C t2.log
# ... and its `.olean` is the one a build from scratch makes
mkp t3 "$BUDGET"
seta t3 2
test_run -d t3 build P
test_cmd cmp "t2/$OUT/C.olean" "t3/$OUT/C.olean"
