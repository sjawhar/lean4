#!/usr/bin/env bash
# A compile's key holds each import artifact by the object Lake hashed (LINUX-2693), and that object's status-change
# time moves on every hard link and unlink: every route that shares a Lake cache links its entries into each tree it
# restores, and unlinks them when a tree or the cache's gc removes one. `T.C` imports `T.B`, which imports `T.A`; the
# artifact cache is on and restores into the build directory, so each `.olean` there is a link of its cache entry.
# `T.C` is edited and its compile held before `lean` starts (`LAKE_TEST_HOLD_DIR`); during the hold:
#   churn    `T.A`'s and `T.B`'s `.olean`s get another link, which is then removed (another tree restoring from the
#            cache and removed): their bytes are the ones Lake hashed, so `T.C` keeps its key, and the next build
#            compiles nothing (else GAP: the churn cost a compile)
#   putback  `T.B`'s `.olean` is overwritten in place (as `cp` does, O_TRUNC) with other bytes of the same size (one
#            byte changed in the header's padding after the version string, which a load does not read), and its
#            modification time put back (`touch -r`; Lake's restored artifacts are read-only, so the writer makes it
#            writable first, as root needs not): the same device, inode, size and time, other bytes. `T.C`'s
#            compile must get no key, and the build must name `B.olean` as the reason (else GAP: `T.C` kept a key of
#            bytes its compile did not read); INVALID if the version string leaves no padding byte
# Each case runs with the usage cutoff off (`plain`) and on (`cutoff`).
source ../common.sh
./clean.sh
if [ "$(uname)" != Linux ]; then echo "SKIPPED: the holds and the in-place rewrite are POSIX only"; exit 0; fi

GATES=$(mktemp -d /tmp/lake-compileImportChurn-XXXXXX)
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

tree() {  # tree DIR B_ADD: the package, with `b := a + B_ADD`
  mkdir -p "$1/T"
  printf 'name = "t"\n[[lean_lib]]\nname = "T"\n' > "$1/lakefile.toml"
  printf 'def a : Nat := 1\n' > "$1/T/A.lean"
  printf 'import T.A\ndef b : Nat := a + %s\n' "$2" > "$1/T/B.lean"
  printf 'import T.B\ndef c : Nat := b + 1\n' > "$1/T/C.lean"
}

OUT=.lake/build/lib/lean/T
run_case() {  # run_case CASE MODE
  local name=$1-$2 d=$PWD/work/$1-$2 hold=$GATES/$1-$2 pid rc st
  export LAKE_CACHE_DIR=$d/cache LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  tree $d/x 1
  (cd $d/x && test_run build T.C)
  printf -- '-- edited\n' >> $d/x/T/C.lean
  mkdir -p $hold
  touch $hold/T.C.hold
  (cd $d/x && LAKE_TEST_HOLD_DIR=$hold "$LAKE" build -v T.C) > $d/race.log 2>&1 &
  pid=$!
  await $hold/T.C.started $pid
  local same=yes
  if [ $1 = churn ]; then
    for m in A B; do
      ln $d/x/$OUT/$m.olean $d/$m.link
      sleep 0.05
      rm $d/$m.link
    done
  else
    touch -r $d/x/$OUT/B.olean $d/B.time
    # `olean_header` (src/library/module.cpp): bytes 7-39 are the version string, padded with zero bytes
    if python3 - $d/x/$OUT/B.olean $d/B.variant <<'PY'
import sys
b = bytearray(open(sys.argv[1], 'rb').read())
if b[38] != 0 or b[39] != 0:
    sys.exit(1)
b[39] = 1
open(sys.argv[2], 'wb').write(b)
PY
    then
      local mode
      mode=$(stat -c %a $d/x/$OUT/B.olean)
      chmod u+w $d/x/$OUT/B.olean
      cp $d/B.variant $d/x/$OUT/B.olean
      chmod "$mode" $d/x/$OUT/B.olean
      touch -r $d/B.time $d/x/$OUT/B.olean
    else
      same=no
    fi
  fi
  touch $hold/T.C.go
  wait $pid && rc=0 || rc=$?
  cat $d/race.log
  if [ $1 = churn ]; then
    (cd $d/x && "$LAKE" build -v T.C) > $d/next.log 2>&1 && rc=0 || rc=$?
    cat $d/next.log
    if [ $rc != 0 ]; then st="ERROR (the next build failed)"
    elif grep -q "Built T\.C" $d/next.log; then st="GAP (T.C compiled again: the churn cost its key)"
    else st="NO GAP"; fi
  elif [ $same = no ]; then st="INVALID (no padding byte after the version string in T.B's .olean header)"
  elif grep -qF "B.olean', which is not the file its key holds" $d/race.log; then st="NO GAP"
  else st="GAP (T.C kept a key of bytes its compile did not read)"; fi
  results+=("$name: $st")
}

for mode in plain cutoff; do
  if [ $mode = plain ]; then export LAKE_USAGE_CUTOFF=0; else export LAKE_USAGE_CUTOFF=1; fi
  run_case churn $mode
  run_case putback $mode
done

echo "LAYER1-SUMMARY: [$(printf '"%s", ' "${results[@]}" | sed 's/, $//')]"
ok=1
for r in "${results[@]}"; do
  case "$r" in *"NO GAP") ;; *) ok=0 ;; esac
done
[ "$ok" = 1 ]
