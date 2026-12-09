#!/usr/bin/env bash
source ../common.sh

./clean.sh

# Tests that a one-shot `lake build` and a build with `forgetContext` unset give the same results
# when they fetch every module from the shared remote cache (LINUX-3136): the setup of
# `../remoteCacheRead` (its mock server, package and seeder), compared with `../forgetStore/lib.sh`.

# `../remoteCache/lib.sh` prints `SKIPPED:` and passes without these; this comparison needs them.
PYTHON="${PYTHON:-python3}"
if ! "$PYTHON" -c 'import sys; sys.exit(sys.version_info < (3, 11))'; then
  echo "FAIL remote-fetch-oneshot-vs-retained: $PYTHON 3.11 or later not found"
  exit 1
fi
if ! curl --help all 2> /dev/null | grep -- '--aws-sigv4' > /dev/null; then
  echo "FAIL remote-fetch-oneshot-vs-retained: curl does not support '--aws-sigv4'"
  exit 1
fi

source ../remoteCache/lib.sh

# As `../forgetStore/test.sh`, but the package's own `enableArtifactCache` holds the fetches.
export LAKE_USAGE_CUTOFF=false MACHCSL_LAKE_REMOTE=off
unset LAKE_REMOTE_EXEC LAKE_KEPT_CHECKER LAKE_RESTORE_ARTIFACTS LAKE_ARTIFACT_CACHE

cp -r "$TEST_DIR/../forgetStore/driver" "$TEST_DIR/../forgetStore/lib.sh" "$WORK_DIR/"
chmod -R u+w "$WORK_DIR/driver" "$WORK_DIR/lib.sh"
source "$WORK_DIR/lib.sh"
mkdir -p results

WHY=
fail() { WHY=$*; echo "$WHY"; return 1; }

# remote_arm RUN CMD...: `fresh`, then CMD with the read-through service, keeping the slice of the
# server log that CMD wrote in RUN/server.log.
remote_arm() {
  local run=$1
  shift
  fresh || return
  : > "$SERVER_LOG"
  LAKE_REMOTE_CACHE=ok capture_build "$run" . "$@" || return
  cp "$SERVER_LOG" "$run/server.log"
}

row_remote_fetch() {
  local targets run
  echo '$' "$LAKE" -d driver script list
  "$LAKE" -d driver script list > /dev/null || fail "\`lake -d driver script list\` failed" || return
  # Build once, into the cache of the machine that uploads, and seed the mock store from it
  LAKE_CACHE_DIR="$BUILD_CACHE_DIR" test_run build Test native -o remote-outputs.jsonl ||
    fail "the uploading build failed" || return
  test_cmd cp -r .lake/build seed-build || return
  "$PYTHON" "$TEST_DIR/../remoteCacheRead/seed_remote.py" \
    --store "$STORE_DIR/a0" \
    --scope "$(remote_scope)" \
    --outputs remote-outputs.jsonl \
    --cache "$BUILD_CACHE_DIR" \
    --build seed-build || fail "seed_remote.py failed" || return
  targets=$("$PYTHON" -c 'import sys; print(sum(bool(line.strip()) for line in open(sys.argv[1])) - 1)' \
    remote-outputs.jsonl) || return

  remote_arm results/remote-oneshot "$LAKE" -v build Test native || fail "could not run the one-shot arm" || return
  remote_arm results/remote-retained "$LAKE" -d driver script run runRetained -v build Test native ||
    fail "could not run the retained arm" || return

  for run in results/remote-oneshot results/remote-retained; do
    [ "$(cat "$run/rc")" = 0 ] || fail "$run exited with code $(cat "$run/rc")" || return
    if grep -F 'Built ' "$run/log"; then fail "$run compiled a target"; return; fi
    printf '/in/ %s\n/a/ %s\n' "$(count_path /in/ "$run/server.log")" \
      "$(count_path /a/ "$run/server.log")" > "$run/requests"
    echo "# $run requests"
    cat "$run/requests"
    built_modules "$run/log" Fetched > "$run/fetched" || fail "could not read $run/log" || return
    echo "# $run fetched modules"
    cat "$run/fetched"
  done
  # As `case_read_through` of `../remoteCacheRead`: one mapping and one artifact per target
  [ "$(cat results/remote-oneshot/requests)" = "$(printf '/in/ %s\n/a/ %s' "$targets" "$targets")" ] ||
    fail "the one-shot arm did not read one mapping and one artifact for each of $targets targets" || return
  diff -u results/remote-oneshot/requests results/remote-retained/requests ||
    fail "the arms sent different requests" || return
  diff -u results/remote-oneshot/fetched results/remote-retained/fetched ||
    fail "the arms fetched different modules" || return
  compare_builds results/remote-oneshot results/remote-retained ||
    fail "results/remote-oneshot and results/remote-retained differ: $COMPARE_WHY"
}

echo "# remote-fetch-oneshot-vs-retained"
if row_remote_fetch; then
  echo "PASS remote-fetch-oneshot-vs-retained"
else
  echo "FAIL remote-fetch-oneshot-vs-retained: ${WHY:-unexplained failure (see above)}"
  exit 1
fi
