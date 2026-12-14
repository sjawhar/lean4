#!/usr/bin/env bash
source ../common.sh

./clean.sh
export LEAN_ABORT_ON_PANIC=1
copy_to_work storeOnceConfigTrace.lean TextHash.lean

marker='storeOnceConfigTrace: elaborated'
status=0
cases=${STORE_ONCE_CASES-'upgrade rollback'}

build_config() {
  local binary=$1 output=$2 rc=0
  timeout 120 "$binary" build traceTarget > "$output" 2>&1 || rc=$?
  cat "$output"
  if grep -F 'PANIC' "$output"; then return 1; fi
  return "$rc"
}

expect_elaboration() {
  if ! grep -Fq "$marker" "$1"; then
    echo "FAILURE: compiled lakefile reused: expected elaboration marker in $1"
    return 1
  fi
}

case_upgrade() {
  build_config "$LAKE" initial.log || return $?
  expect_elaboration initial.log || return 1
  build_config "$LAKE" unchanged.log || return $?
  if grep -Fq "$marker" unchanged.log; then
    echo 'FAILURE: unchanged lakefile was elaborated again'
    return 1
  fi
  local traces=(.lake/config/*/lakefile.olean.trace)
  if [ "${#traces[@]}" != 1 ] || [ ! -f "${traces[0]}" ]; then
    echo "FAILURE: expected one compiled configuration trace: ${traces[*]}"
    return 1
  fi
  test -f "${traces[0]%.trace}" || return 1
  local prefix shared
  prefix=$(lean --print-prefix) || return $?
  shared="$prefix/lib/lean/libLake_shared.$SHARED_LIB_EXT"
  if [ "$OS" = Windows_NT ]; then shared="$prefix/bin/libLake_shared.dll"; fi
  timeout 120 env LEAN_PATH="$prefix/lib/lean" "$prefix/bin/lean" \
    --load-dynlib "$shared" --run ../TextHash.lean lakefile.lean "${traces[0]}" || return $?
  build_config "$LAKE" upgrade.log || return $?
  expect_elaboration upgrade.log
}

case_rollback() {
  build_config "$LAKE" repaired.log || return $?
  expect_elaboration repaired.log || return 1
  local prefix stock stock_sha built_sha
  prefix=$(lean --print-prefix) || return $?
  prefix=$(cd "$prefix" && pwd -P) || return $?
  stock="$prefix/bin/lake"
  echo "rollback prefix: $prefix"
  lean --version || return $?
  "$prefix/bin/lean" --version || return $?
  if [ "$(lean --githash)" != "$("$prefix/bin/lean" --githash)" ] ||
      [ "$("$prefix/bin/lean" --print-prefix)" != "$prefix" ]; then
    echo "FAILURE: rollback prefix is not the active Lean toolchain: $prefix"
    return 1
  fi
  sha256sum "$stock" "$prefix/lib/libLake_shared.so" "$LAKE" || return $?
  stock_sha=$(sha256sum "$stock") || return $?
  built_sha=$(sha256sum "$LAKE") || return $?
  if [ "${stock_sha%% *}" = "${built_sha%% *}" ] ||
      [ ! -f "$prefix/lib/libLake_shared.so" ]; then
    echo "FAILURE: rollback needs the release stub $stock, not repaired Lake $LAKE"
    return 1
  fi
  build_config "$stock" rollback.log || return $?
  expect_elaboration rollback.log
}

for name in $cases; do
  case "$name" in
    upgrade|rollback) ;;
    *) echo "FAILURE: unknown STORE_ONCE_CASES entry: $name"; status=1; continue ;;
  esac
  if [ "$name" = rollback ] && [ "${STORE_ONCE_ROLLBACK:-0}" != 1 ]; then
    echo 'rollback: skipped (the default test toolchain also contains the repaired Lake)'
    continue
  fi
  mkdir "$name"
  cp storeOnceConfigTrace.lean "$name/lakefile.lean"
  rc=0
  (cd "$name" && "case_$name") || rc=$?
  case "$rc" in
    0) verdict=pass ;;
    124) verdict=timeout; status=1 ;;
    *) verdict=fail; status=1 ;;
  esac
  echo "case $name: $verdict keys=-"
done
exit "$status"
