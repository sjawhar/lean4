#!/usr/bin/env bash
source ../common.sh
# A build that decides nothing loads no toolchain index (`Lake.ensureToolchainIndex`); the admission still runs before
# every replay (`Lake.usageAdmission`), so a toolchain file edited in place turns off every reuse route as before. On a
# toolchain of the test's own (remoteExec's `toolchain`), so that its files can be edited:
# 1. a cold build indexes the toolchain's records and saves the index; a no-change build after it decides nothing and
#    loads no index (`lake -v` reports no "toolchain index:" line);
# 2. a build after an edit of T.B decides T.B and loads the index (it reports that it mapped it);
# 3. a toolchain file edited in place (the copy's lib/lean/Lake/Version.olean, which no compile here loads), then a
#    no-change build: the admission fails, no saved trace is replayed, and T.A compiles with `toolchain-unverified`, as
#    it did before the index was loaded lazily.
./clean.sh
mkdir -p work
W=$PWD/work
source ../remoteExec/toolchain.sh
toolchain "$W/tc"
LK="$W/tc/bin/lake"
mkdir -p "$W/t/T"
cd "$W/t"
export LAKE_CACHE_DIR="$W/cache"
printf 'name = "t"\ndefaultTargets = ["T"]\n\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
printf 'def T.a : Nat := 1\n' > T/A.lean
printf 'import T.A\ndef T.b : Nat := T.a + 1\n' > T/B.lean
# build NAME: `lake build -v` on the toolchain copy, with its decisions in NAME.jsonl and its output in NAME.out
build() {
  : > "$1.jsonl"
  LAKE_USAGE_DECISIONS="$PWD/$1.jsonl" "$LK" build -v > "$1.out" 2>&1 || { cat "$1.out"; echo "FAILURE: build $1 failed"; exit 1; }
  echo "--- $1: $(grep -c '"record":"decision"' "$1.jsonl" || true) decisions; $(grep 'toolchain index:' "$1.out" | head -n 1)"
}
build cold
build again
# the control that the cold build saved an index a deciding build can map
match_text 'toolchain index:' cold.out
# 1. a no-change build decides nothing and loads no index
decisions() { grep -c '"record":"decision"' "$1" || true; }
test_cmd_eq 0 decisions again.jsonl
no_match_text 'toolchain index:' again.out
# 2. a build that decides loads the index
printf 'import T.A\ndef T.b : Nat := T.a + 2\n' > T/B.lean
build edit
test_cmd usage_compiled edit.jsonl T.B
# the index line: `mapped`, or `has not settled` when the blob the cold build saved is still too new to trust its stamp
match_text 'toolchain index: ' edit.out
no_match_text 'none stored' edit.out
# 3. a toolchain file edited in place: the admission refuses the toolchain, and no saved trace replays
printf 'x' >> "$W/tc/lib/lean/Lake/Version.olean"
build edited
test_cmd usage_compiled edited.jsonl T.A toolchain-unverified
test_cmd usage_compiled edited.jsonl T.B toolchain-unverified
