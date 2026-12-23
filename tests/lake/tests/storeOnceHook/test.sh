#!/usr/bin/env bash
source ../common.sh
export LEAN_ABORT_ON_PANIC=1 LAKE_RESIDENT=0
set +e

cases=(hitDrains evictBeforeReturn hookHitCycle-unset hookHitCycle-set evictedHit
       aliasedEvictedHit sameTaskNewer targetMiss oneCreation checkFetchEndedJoin
       residentCrossBuildRetainedJob dropDuringPublish)
selected=()
if [ "${STORE_ONCE_CASES+x}" = x ]; then
  read -r -a requested <<< "${STORE_ONCE_CASES//,/ }"
  for want in "${requested[@]}"; do
    known=0
    for name in "${cases[@]}"; do
      if [ "$want" = "$name" ] || [ "$want" = "${name%%-*}" ]; then known=1; fi
    done
    if [ "$known" = 0 ]; then
      echo "case selection: fail keys=-"
      echo "unknown storeOnceHook case: $want (no build started)"
      exit 1
    fi
  done
  for name in "${cases[@]}"; do
    for want in "${requested[@]}"; do
      if [ "$want" = "$name" ] || [ "$want" = "${name%%-*}" ]; then
        selected+=("$name")
        break
      fi
    done
  done
else
  selected=("${cases[@]}")
fi
if [ "${#selected[@]}" = 0 ]; then
  echo "case selection: fail keys=-"
  echo "STORE_ONCE_CASES selected no known storeOnceHook case (no build started)"
  exit 1
fi

rm -rf work
copy_to_work lakefile.lean runner crossbuild check.py
failed=0
for name in "${selected[@]}"; do
  log="produced.$name.log"
  export STORE_ONCE_GATE_DIR="$PWD/$name"
  mkdir -p "$STORE_ONCE_GATE_DIR"
  case "$name" in
    checkFetchEndedJoin)
      timeout 120 env HOOK_CASE="$name" "$LAKE" -d runner build run >"$log" 2>&1
      ;;
    residentCrossBuildRetainedJob)
      timeout 120 env HOOK_CASE="$name" LAKE_RESIDENT_WATCH_LOG="$STORE_ONCE_GATE_DIR/watch.jsonl" \
        "$LAKE" -d crossbuild run crossBuild >"$log" 2>&1
      ;;
    *)
      timeout 120 env HOOK_CASE="$name" "$LAKE" build run >"$log" 2>&1
      ;;
  esac
  rc=$?
  cat "$log"
  if ! python3 check.py "$name" "$rc" "$log"; then failed=1; fi
done
exit "$failed"
