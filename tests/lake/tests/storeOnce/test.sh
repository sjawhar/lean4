#!/usr/bin/env bash
source ../common.sh
export LEAN_ABORT_ON_PANIC=1 LAKE_RESIDENT=0
set +e

failed=0
for name in consumer exportInfoFailure-a exportInfoFailure-b; do
  if [ "${STORE_ONCE_CASES+x}" = x ]; then
    case " ${STORE_ONCE_CASES//,/ } " in
      *" $name "*|*" ${name%%-*} "*) ;;
      *) continue ;;
    esac
  fi
  export STORE_ONCE_GATE_DIR="$PWD/work/$name"
  rm -rf "$STORE_ONCE_GATE_DIR"
  mkdir -p "$STORE_ONCE_GATE_DIR"
  case "$name" in
    consumer)
      rm -rf consumer/.lake
      timeout 120 "$LAKE" -d consumer build -v race >"produced.$name.log" 2>&1
      rc=$?
      ;;
    exportInfoFailure-*)
      EXPORT_FAILURE_VARIANT=${name##*-} timeout 120 "$LAKE" -d failure build exportInfoFailure >"produced.$name.log" 2>&1
      rc=$?
      ;;
  esac
  cat "produced.$name.log"
  if [ "$rc" = 124 ]; then
    verdict=timeout
  elif python3 check.py "$name" "$rc" "produced.$name.log"; then
    verdict=pass
  else
    verdict=fail
  fi
  echo "case $name: $verdict keys=-"
  [ "$verdict" = pass ] || failed=1
done
exit "$failed"
