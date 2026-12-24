#!/usr/bin/env bash
source ../common.sh
export LEAN_ABORT_ON_PANIC=1 LAKE_RESIDENT=0
set +e

cases=(shape1-ab shape1-ba shape2-ab shape2-ba shape3-ab shape3-ba
       shape4-ab shape4-ba shape5-ab shape5-ba shape6-ab shape6-ba
       shape2-ba-snapshot shape3-ab-snapshot shape3-ba-snapshot
       shape4-ab-snapshot shape4-ba-snapshot shape5-ab-snapshot shape5-ba-snapshot
       inline-ab inline-ba guardCycle acyclic mutual mutual-liveJoin finishedJoin aliasedJob
       doubleFinish-ab doubleFinish-ba joinedKey-ab joinedKey-ba joinErr-ab joinErr2-ab joinErrHandoff-ab
       reentry-ab)
failed=0
for name in "${cases[@]}"; do
  if [ "${STORE_ONCE_CASES+x}" = x ]; then
    case " ${STORE_ONCE_CASES//,/ } " in
      *" $name "*|*" ${name%%-*} "*) ;;
      *) continue ;;
    esac
  fi
  export STORE_ONCE_GATE_DIR="$PWD/work/$name"
  rm -rf "$STORE_ONCE_GATE_DIR"
  mkdir -p "$STORE_ONCE_GATE_DIR"
  CYCLE_SHAPE=${name%%-*}
  CYCLE_SHAPE=${CYCLE_SHAPE#shape}
  CYCLE_ORDER=ab
  [[ "$name" = *-ba* ]] && CYCLE_ORDER=ba
  CYCLE_SNAPSHOT=0
  [[ "$name" = *-snapshot ]] && CYCLE_SNAPSHOT=1
  CYCLE_LIVE_JOIN=0
  [ "$name" = mutual-liveJoin ] && CYCLE_LIVE_JOIN=1
  export CYCLE_SHAPE CYCLE_ORDER CYCLE_SNAPSHOT CYCLE_LIVE_JOIN
  if [ "$name" = aliasedJob ]; then
    timeout 120 "$LAKE" -d alias build aliasedJob >"produced.$name.log" 2>&1
    rc=$?
  else
    timeout 120 "$LAKE" build run >"produced.$name.log" 2>&1
    rc=$?
  fi
  cat "produced.$name.log"
  if ! python3 check.py "$name" "$rc" "produced.$name.log"; then failed=1; fi
done
exit "$failed"
