#!/usr/bin/env bash
source ../common.sh
export LEAN_ABORT_ON_PANIC=1 LAKE_RESIDENT=0
set +e

# LINUX-3839: tests that the build store's work per key does not grow with the keys already made
# while a join is live, so that every fetch is checked. `scale` builds the keys with one join live
# and prints the milliseconds they took. Each size builds in its own copy of the package, configured
# by an untimed run first. Three pairs, each a build of `n` keys and then one of `4n`, give three
# ratios; the test fails when their median passes `max_ratio`. Work per key that does not grow gives
# about 4; work that grows with the keys made gives more, up to about 16 for a copy of a map of every
# key on each update. `STORE_ONCE_SCALE_N` is `n` (a space-separated list runs each in turn);
# `STORE_ONCE_SCALE_TIMEOUT` bounds each build, in seconds.
ns=${STORE_ONCE_SCALE_N:-500}
timeout_s=${STORE_ONCE_SCALE_TIMEOUT:-120}
max_ratio=8
layers=20

./clean.sh
mkdir work

# Sets `ms` and `joins` to what the build of `$1` keys in its copy reports.
build() {
  local rc=0 out
  (cd "work/$1" && SCALE_WIDTH=$(($1 / layers)) SCALE_LAYERS=$layers \
    timeout "$timeout_s" "$LAKE" build scale) >"work/$1.log" 2>&1 || rc=$?
  out=$(sed -n 's/.*scale keys=[0-9]* ms=\([0-9]*\) joins=\([-0-9,]*\).*/\1 \2/p' "work/$1.log")
  if [ "$rc" != 0 ] || [ -z "$out" ]; then
    tail -n 20 "work/$1.log"
    echo "the build of $1 keys failed (exit $rc)"
    return 1
  fi
  read -r ms joins <<<"$out"
}

failed=0
for n in $ns; do
  start=$SECONDS
  verdict=pass
  for keys in "$n" $((4 * n)); do
    rm -rf "work/$keys"
    mkdir "work/$keys"
    cp lakefile.lean "work/$keys/"
    if ! (cd "work/$keys" && "$LAKE" env true) >"work/$keys.config.log" 2>&1; then
      cat "work/$keys.config.log"
      verdict=fail
    fi
  done
  ratios=()
  for pair in 1 2 3; do
    [ "$verdict" = pass ] || break
    build "$n" || { verdict=fail; break; }
    small=$ms small_joins=$joins
    build $((4 * n)) || { verdict=fail; break; }
    large=$ms
    ratio=$(awk -v a="$large" -v b="$small" 'BEGIN { printf "%.2f", a / (b > 0 ? b : 1) }')
    ratios+=("$ratio")
    echo "scale n=$n pair=$pair ms=$small ms4n=$large ratio=$ratio live-joins=$small_joins/$joins"
  done
  median=-
  if [ "$verdict" = pass ]; then
    median=$(printf '%s\n' "${ratios[@]}" | sort -g | sed -n 2p)
    awk -v m="$median" -v max="$max_ratio" 'BEGIN { exit !(m <= max) }' || verdict=fail
  fi
  [ "$verdict" = pass ] || failed=1
  echo "scale n=$n median=$median max=$max_ratio s=$((SECONDS - start)): $verdict"
done
exit "$failed"
