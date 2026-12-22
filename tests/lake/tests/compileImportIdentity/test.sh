#!/usr/bin/env bash
# A compile's key holds each import artifact by the object Lake took the artifact's hash from (LINUX-2693): a compile's
# open of a handed import artifact is keyed only if it reached that object (its device and inode). The workspaces `a`
# and `b` require the path package `dep`, so `b` can rebuild `dep`'s module `D` while `a` compiles `T.Slow`, which
# imports `D`. The cases:
#   after   `b` replaces `D` after `T.Slow`'s compile opened it (`LAKE_TEST_HOLD_AFTER` holds the compile after the
#           open): the compile read the bytes its key holds, so it keeps its key. With `D` back as it was, the next
#           build of `a` compiles nothing (else GAP: the compile lost a key that was right).
#   before  `b` replaces `D` after Lake hashed it but before `lean` opens it (`LAKE_TEST_HOLD_DIR` holds the compile
#           before `lean` starts): the compile read bytes its key does not hold, so it gets no key, and the build says
#           why, naming `D.olean`. `T.Slow` holds only against the new `D`, so with `D` back as it was, the next build of
#           `a` compiles `T.Slow` again and fails as a build from scratch does (else GAP: a stale success).
# Each case runs with the usage cutoff off (`plain`) and on (`cutoff`), and on with the artifact cache on and its
# artifacts restored into the build directory (`cache`, a Lake cache of the mode's own; restored, so that the `.olean`
# the compile opens is the build directory's, where the holds wait): a compile with no key publishes nothing, so in
# `before` the next build cannot restore `T.Slow` from the cache under the key of the `D` it did not read (else GAP: a
# stale success from the cache).
# The control: a writer that leaves the header's loads of the handed import artifacts out of a local record
# (`LEAN_READ_RECORD_PLANT=handed-local`) loses the before case.
source ../common.sh
./clean.sh
if [ "$(uname)" != Linux ]; then echo "SKIPPED: the runtime's hold is POSIX only"; exit 0; fi

export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
GATES=$(mktemp -d /tmp/lake-compileImportIdentity-XXXXXX)
trap 'rm -rf "$GATES"' EXIT
mkdir work
results=()

await() {  # await FILE PID: until FILE exists, while PID runs (else fail)
  for _ in $(seq 1 1200); do
    [ -e "$1" ] && return 0
    kill -0 "$2" 2>/dev/null || { echo "FAILURE: the build ended before $1 appeared"; return 1; }
    sleep 0.1
  done
  echo "FAILURE: $1 did not appear"; return 1
}

setup() {  # setup DIR D_VALUE: the workspaces, with `dep`'s `D` built from `b`
  mkdir -p "$1/dep" "$1/a/T" "$1/b"
  printf 'name = "shared"\n[[lean_lib]]\nname = "D"\n' > "$1/dep/lakefile.toml"
  printf 'def sharedValue : Nat := %s\n' "$2" > "$1/dep/D.lean"
  local ws
  for ws in a b; do
    printf 'name = "%s"\n[[require]]\nname = "shared"\npath = "../dep"\n' $ws > "$1/$ws/lakefile.toml"
  done
  printf '[[lean_lib]]\nname = "T"\n' >> "$1/a/lakefile.toml"
  (cd "$1/b" && test_run build D)
}

case_after() {
  local mode=$1 d=work/after-$1 gate=$GATES/after-$1 rc st
  setup $d 1
  printf 'import D\ndef slow : Nat := sharedValue + 0\n' > $d/a/T/Slow.lean
  (cd $d/a && test_run build T.Slow)
  printf 'import D\ndef slow : Nat := sharedValue + 1\n' > $d/a/T/Slow.lean
  (cd $d/a && LAKE_TEST_HOLD_AFTER="dep/.lake/build/lib/lean/D.olean=$gate" "$LAKE" build -v T.Slow) \
    > $d/race.log 2>&1 &
  local pid=$!
  await "$gate.waiting" $pid
  printf 'def sharedValue : Nat := 1\ndef other : Nat := 0\n' > $d/dep/D.lean
  (cd $d/b && test_run build D)
  touch "$gate"
  wait $pid
  cat $d/race.log
  # `D` back as it was: its `.olean` has the bytes `T.Slow`'s key holds
  printf 'def sharedValue : Nat := 1\n' > $d/dep/D.lean
  (cd $d/b && test_run build D)
  (cd $d/a && "$LAKE" build -v T.Slow) > $d/next.log 2>&1 && rc=0 || rc=$?
  cat $d/next.log
  if [ $rc != 0 ]; then st="ERROR (the next build failed)"
  elif grep -q "Built T.Slow" $d/next.log; then st="GAP (T.Slow compiled again: its compile lost its key)"
  else st="NO GAP"; fi
  results+=("after-$mode: $st")
}

case_before() {
  local mode=$1 d=work/before-$1 hold=$GATES/before-$1 rc st
  setup $d 2
  mkdir -p $hold
  touch $hold/T.Slow.hold
  printf 'import D\ntheorem slowOk : sharedValue = 1 := by decide\n' > $d/a/T/Slow.lean
  (cd $d/a && LAKE_TEST_HOLD_DIR=$hold "$LAKE" build -v T.Slow) > $d/race.log 2>&1 &
  local pid=$!
  await $hold/T.Slow.started $pid
  printf 'def sharedValue : Nat := 1\n' > $d/dep/D.lean
  (cd $d/b && test_run build D)
  touch $hold/T.Slow.go
  wait $pid && rc=0 || rc=$?
  cat $d/race.log
  test_exp $rc = 0
  # `D` back as it was, against which `T.Slow` does not hold
  printf 'def sharedValue : Nat := 2\n' > $d/dep/D.lean
  (cd $d/b && test_run build D)
  (cd $d/a && "$LAKE" build -v T.Slow) > $d/next.log 2>&1 && rc=0 || rc=$?
  cat $d/next.log
  if [ $rc = 0 ]; then st="GAP (a stale success: T.Slow kept a key of bytes its compile did not read)"
  elif ! grep -q "T/Slow.lean" $d/next.log; then st="ERROR (the next build failed elsewhere)"
  elif ! grep -qF "D.olean', which is not the file its key holds" $d/race.log; then
    st="ERROR (no key, but the build did not name D.olean as the reason)"
  else st="NO GAP"; fi
  results+=("before-$mode: $st")
}

for mode in plain cutoff cache; do
  if [ $mode = plain ]; then export LAKE_USAGE_CUTOFF=0; else export LAKE_USAGE_CUTOFF=1; fi
  if [ $mode = cache ]; then
    export LAKE_CACHE_DIR="$PWD/work/cache" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  else
    export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false
  fi
  case_after $mode
  case_before $mode
done

echo "LAYER1-SUMMARY: [$(printf '"%s", ' "${results[@]}" | sed 's/, $//')]"
ok=1
for r in "${results[@]}"; do
  case "$r" in *"NO GAP") ;; *) ok=0 ;; esac
done

# The control: the header's loads of the handed import artifacts are what Lake checks against the object it hashed. A
# writer that leaves them out of a local record (`LEAN_READ_RECORD_PLANT=handed-local`, which the build service's
# `lean --reads-handed` does, without saying so in `filtered`) must lose the before case: a stale success (GAP).
results=()
# with the artifact cache off, as the case ran before the cache mode (the mode loop ends with it on)
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false
export LAKE_LEAN_ENV=LEAN_READ_RECORD_PLANT LEAN_READ_RECORD_PLANT=handed-local LAKE_USAGE_CUTOFF=0
case_before handed-local
unset LAKE_LEAN_ENV LEAN_READ_RECORD_PLANT
echo "CONTROL: ${results[0]}"
case "${results[0]}" in *": GAP"*) ;; *) ok=0; echo "FAILURE: the planted writer kept the before case" ;; esac
[ "$ok" = 1 ]
