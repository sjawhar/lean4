#!/usr/bin/env bash
source ../common.sh
export LEAN_ABORT_ON_PANIC=1 LAKE_RESIDENT=0
set +e

cases=(reviveBeforeJoin reviveAfterJoin revivedOwnerName holderAcrossLives)
failed=0
selected=0
for name in "${cases[@]}"; do
  if [ "${STORE_ONCE_CASES+x}" = x ]; then
    case " ${STORE_ONCE_CASES//,/ } " in
      *" $name "*) ;;
      *) continue ;;
    esac
  fi
  selected=$((selected + 1))
  log="produced.$name.log"
  export STORE_ONCE_GATE_DIR="$PWD/work/$name"
  rm -rf "$STORE_ONCE_GATE_DIR"
  mkdir -p "$STORE_ONCE_GATE_DIR"
  timeout 120 env LIVES_CASE="$name" "$LAKE" build run >"$log" 2>&1
  rc=$?
  if [ -f "$STORE_ONCE_GATE_DIR/events.log" ]; then
    cat "$STORE_ONCE_GATE_DIR/events.log" >>"$log"
  fi
  cat "$log"
  if ! python3 check.py "$name" "$rc" "$log"; then failed=1; fi
done
if [ "$selected" = 0 ]; then
  echo "case selection: fail keys=-"
  echo "STORE_ONCE_CASES selected no known storeOnceLives case"
  failed=1
fi
exit "$failed"
