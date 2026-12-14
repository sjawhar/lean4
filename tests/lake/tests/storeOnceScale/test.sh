#!/usr/bin/env bash
source ../common.sh
export LAKE_RESIDENT=0
set +e

# LINUX-3839: times a build of `n` memoized keys and one of `4n`. If the store's work per key does not
# grow with the keys already made, the second takes at most about 4 times as long (Lake's start-up is
# in both); work that copies a whole map on each update makes it about 16 times. The checks fail above
# `max_ratio`. `STORE_ONCE_SCALE_KEYS` (values of `n`), `STORE_ONCE_SCALE_MODES` (`inline`, `tasks`) and
# `STORE_ONCE_SCALE_TIMEOUT` (seconds per build) choose the measurements.
keys=${STORE_ONCE_SCALE_KEYS:-4000}
modes=${STORE_ONCE_SCALE_MODES:-inline tasks}
timeout_s=${STORE_ONCE_SCALE_TIMEOUT:-60}
max_ratio=8
layers=20

./clean.sh
# Elaborates the configuration once, so that the timed builds only build.
"$LAKE" env true || exit 1

# Prints the milliseconds of a build of `$1` keys in mode `$2`; returns its exit code.
build() {
  local start rc
  start=$(date +%s%N)
  SCALE_WIDTH=$(($1 / layers)) SCALE_LAYERS=$layers SCALE_MODE=$2 \
    timeout "$timeout_s" "$LAKE" build scale >"produced.$2.$1.log" 2>&1
  rc=$?
  echo $((($(date +%s%N) - start) / 1000000))
  return $rc
}

failed=0
for n in $keys; do
  for mode in $modes; do
    small=$(build "$n" "$mode"); rc_small=$?
    large=$(build $((4 * n)) "$mode"); rc_large=$?
    ratio=$(awk -v a="$large" -v b="$small" 'BEGIN { printf "%.2f", a / b }')
    if [ "$rc_small" = 0 ] && [ "$rc_large" = 0 ] && [ "$large" -le $((max_ratio * small)) ]; then
      verdict=pass
    else
      verdict=fail
      failed=1
      [ "$rc_small" = 0 ] || tail -n 20 "produced.$mode.$n.log"
      [ "$rc_large" = 0 ] || [ "$rc_large" = 124 ] || tail -n 20 "produced.$mode.$((4 * n)).log"
    fi
    echo "scale n=$n mode=$mode ms=$small ms4n=$large rc=$rc_small,$rc_large ratio=$ratio max=$max_ratio timeout=${timeout_s}s: $verdict"
  done
done
exit "$failed"
