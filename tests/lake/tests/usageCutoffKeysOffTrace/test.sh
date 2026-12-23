#!/usr/bin/env bash
# The set of finer usage keys read whole (LAKE_USAGE_KEYS_OFF with the release's default set) is an input of each
# module's trace with usage cutoff on (LINUX-4034): a build whose set differs from the one a module was last decided
# under decides it again (here nothing it read changed, so it is kept after a decision), while a list that names the same
# set in another order, with repeats, or adding a key of the default set changes no trace. With usage cutoff off the
# list is no input. ../usageDecideRecords/check.py reads each build's decision records. Prints one `CASE <step>:
# PASS|FAIL` line per step and exits 1 if any fails.
set -u
cd "$(dirname "$0")"
./clean.sh
mkdir -p work && cd work
export LAKE_USAGE_CUTOFF=1
unset LAKE_USAGE_KEYS_OFF LAKE_USAGE_CUTOFF_KEEP LAKE_USAGE_CUTOFF_TRACE
LAKE=${LAKE:-lake}
MODS=T/A,T/B
mkdir -p T
printf 'name = "t"\ndefaultTargets = ["T"]\n\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
printf 'def a := 1\n@[simp] theorem a_eq : a = 1 := rfl\n' > T/A.lean
printf 'import T.A\ndef b := a + 1\nexample : b = 2 := by simp [b]\n' > T/B.lean

failed=()
# step NAME KEYS EXPECT... -- builds with LAKE_USAGE_KEYS_OFF=KEYS (`-` leaves it unset) and records into NAME.jsonl,
# then checks them
step() {
  local name=$1 keys=$2; shift 2
  rm -f "$name.jsonl"
  if [ "$keys" = - ]; then
    env -u LAKE_USAGE_KEYS_OFF LAKE_USAGE_DECISIONS="$PWD/$name.jsonl" "$LAKE" build -v > "$name.out" 2>&1
  else
    LAKE_USAGE_KEYS_OFF=$keys LAKE_USAGE_DECISIONS="$PWD/$name.jsonl" "$LAKE" build -v > "$name.out" 2>&1
  fi
  echo "--- $name: build exit $?"
  if python3 -B ../../usageDecideRecords/check.py "$name.jsonl" "$MODS" "$@"; then
    echo "CASE $name: PASS"
  else
    echo "CASE $name: FAIL"; failed+=("$name")
  fi
}
reuse='T/A:terminal=traceReuse T/B:terminal=traceReuse'
decided='T/A:attempt=keep@trace T/A:terminal=kept@trace T/B:attempt=keep@trace T/B:terminal=kept@trace'

# shellcheck disable=SC2086 # the expectations are words
{
step cold - T/A:terminal=compiled T/B:terminal=compiled
step noop - $reuse
# switching keys off decides every module again under the new set
step off simp,grind $decided
step off_again simp,grind $reuse
# the same set in another order, with spaces and a repeat, then with a key of the default set named too
step reordered ' grind , simp,simp' $reuse
step default_named grind,extradecl,simp $reuse
# a key switched back on decides again too
step simp_on grind $decided
step all_on - $decided
step all_on_again '' $reuse
}

# an unknown name fails the build and names the key
LAKE_USAGE_KEYS_OFF=simp,nope "$LAKE" build -v > unknown.out 2>&1
rc=$?
if [ "$rc" != 0 ] && grep -q "LAKE_USAGE_KEYS_OFF: unknown usage key 'nope'" unknown.out; then
  echo "CASE unknown: PASS"
else
  echo "CASE unknown: FAIL (exit $rc)"; failed+=(unknown); tail -n 5 unknown.out
fi

# with usage cutoff off the list is no input: a changed list and an unknown name rebuild nothing and fail nothing
(
  export LAKE_USAGE_CUTOFF=0
  "$LAKE" build > off-cutoff.out 2>&1 || exit 1
  LAKE_USAGE_KEYS_OFF=simp "$LAKE" build -v > off-cutoff-simp.out 2>&1 || exit 1
  LAKE_USAGE_KEYS_OFF=nope "$LAKE" build -v > off-cutoff-unknown.out 2>&1 || exit 1
  ! grep -qE 'Built T\.' off-cutoff-simp.out off-cutoff-unknown.out
)
rc=$?
if [ "$rc" = 0 ]; then echo "CASE cutoff_off: PASS"; else echo "CASE cutoff_off: FAIL"; failed+=(cutoff_off); fi

if [ ${#failed[@]} -gt 0 ]; then echo "FAILURE: ${failed[*]}"; exit 1; fi
echo "all cases passed"
