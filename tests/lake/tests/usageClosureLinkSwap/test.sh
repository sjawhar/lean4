#!/usr/bin/env bash
# A toolchain directory that becomes a symbolic link to a place outside the admitted toolchain between two decisions
# of one build refuses the second one (`Lake.Usage.checkClosure`: binding, "outside the admitted toolchain"): each
# decision resolves its closure's toolchain files afresh, whatever an earlier decision of the same build resolved.
# The tree, on a toolchain of its own (remoteExec's `toolchain`): `T.K`; `T.A` imports K and reads `data.txt` at
# elaboration, so it gets no key and compiles whenever Lake builds it; `T.B` imports A. After the first build, each
# build drops the Lake traces of K, A and B: K and B decide over their entries (their closure checks run), and A
# compiles, held after its compile and before it publishes (`LAKE_TEST_HOLD_PUBLISH`), between K's decision and B's.
# - control: nothing changes while A is held; K and B are kept.
# - swap: while A is held, the toolchain's `lib/lean/Init/Data/Nat` becomes a link to a copy outside it; K is kept, and
#   B's decision, whose closure holds `Init`, is refused for a file under it, and B compiles.
source ../common.sh

./clean.sh
mkdir -p work
W=$PWD/work
source ../remoteExec/toolchain.sh
toolchain "$W/tc"
LK="$W/tc/bin/lake"
mkdir -p "$W/t/T"
cd "$W/t"
export LAKE_CACHE_DIR="$W/cache"
printf 'name = "t"\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
printf 'def k : Nat := 1\n' > T/K.lean
printf 'import T.K\n#eval show IO Unit from do IO.println (← IO.FS.readFile "data.txt")\ndef a : Nat := k\n' > T/A.lean
printf 'import T.A\ndef b : Nat := a + 1\n' > T/B.lean
echo data > data.txt
OUT=.lake/build/lib/lean/T
# wait_for FILE PID: waits until FILE exists, at most 600 s, while PID runs
wait_for() {
  for _ in $(seq 1 6000); do
    if [ -e "$1" ]; then return 0; fi
    kill -0 "$2" 2> /dev/null || break
    sleep 0.1
  done
  test_exp -e "$1"
}
# build NAME [HOOK]: drops the Lake traces of K, A and B and builds T.B with its decisions in NAME.jsonl, A held after
# its compile; once A is held, runs HOOK, then releases A
build() {
  local name=$1 hook=${2:-} hold pid rc=0
  rm -f "$OUT/K.trace" "$OUT/A.trace" "$OUT/B.trace"
  hold=$(mktemp -d "$W/hold.XXXXXX")
  : > "$hold/T.A.hold"
  : > "$name.jsonl"
  echo "\$ lake build -v T.B ($name)"
  (LAKE_TEST_HOLD_PUBLISH="$hold" LAKE_USAGE_DECISIONS="$PWD/$name.jsonl" "$LK" build -v T.B > "$name.out" 2>&1) &
  pid=$!
  wait_for "$hold/T.A.staged" "$pid"
  if [ -n "$hook" ]; then "$hook"; fi
  : > "$hold/T.A.go"
  wait "$pid" || rc=$?
  cat "$name.out"
  # a swap leaves the toolchain changed at the end of the build, whose entries are then not written; its status is
  # printed, not checked
  if [ -z "$hook" ]; then test_exp "$rc" = 0; else echo "build $name exited with $rc"; fi
}
# The first build writes the entries of K and B (A has no key)
: > first.jsonl
echo "\$ lake build -v T.B (first)"
LAKE_USAGE_DECISIONS="$PWD/first.jsonl" "$LK" build -v T.B
test_cmd usage_compiled first.jsonl T.B
# control: A compiles, K and B are kept
build control
test_cmd usage_compiled control.jsonl T.A
test_cmd usage_kept control.jsonl T.K
test_cmd usage_kept control.jsonl T.B
# swap: the same, with lib/lean/Init/Data/Nat a link to a copy outside the toolchain once K and A decided
NAT="$W/tc/lib/lean/Init/Data/Nat"
test_exp -d "$NAT"
test_exp ! -L "$NAT"
swap() {
  cp -R "$NAT" "$W/Nat.outside"
  mv "$NAT" "$W/Nat.inside"
  ln -s "$W/Nat.outside" "$NAT"
  echo "swapped: $NAT is $(realpath "$NAT")"
}
build swap swap
test_cmd usage_kept swap.jsonl T.K
test_cmd usage_compiled swap.jsonl T.A
test_cmd usage_compiled swap.jsonl T.B binding
# the closure module the refusal names is under the swapped directory, and the reason says where its file resolves
case $(usage_decision swap.jsonl T.B provider) in
  Init.Data.Nat.*) ;;
  *) echo "FAILURE: B's refusal names $(usage_decision swap.jsonl T.B provider), not a module under Init.Data.Nat"; exit 1 ;;
esac
match_text "outside the admitted toolchain" swap.out
# The toolchain as it was
rm "$NAT"
mv "$W/Nat.inside" "$NAT"
