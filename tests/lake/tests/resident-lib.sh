# Helpers of the tests of the resident Lake process (`resident*` directories). Source it after `../common.sh`.
#
# `resident_setup` gives the test a directory of its own under /tmp (`LAKE_RESIDENT_DIR`), which also holds the test's
# own pod count and `pod.lock` (`LAKE_RESIDENT_POD_DIR`), so that tests that run at once do not count each other's
# processes, and a client log: the run's
# `LAKE_RESIDENT_LOG` where the run sets one, else `produced.resident.log` in the test directory. Where the run sets
# `LAKE_RESIDENT=0`, `RESIDENT_OFF` is 1: each build then runs with the process off, `expect_resident` and
# `expect_local` assert `reason: off`, and `resident_end` asserts that no record exists. The exit trap stops every
# process whose record is in the test's directory.

resident_setup() {
  RESIDENT_TEST_DIR=$PWD
  RESIDENT_OFF=0
  if [ "${LAKE_RESIDENT:-}" = 0 ]; then RESIDENT_OFF=1; fi
  LAKE_RESIDENT_DIR=$(mktemp -d /tmp/lake-resident-test.XXXXXX)
  LAKE_RESIDENT_POD_DIR=$LAKE_RESIDENT_DIR
  export LAKE_RESIDENT_DIR LAKE_RESIDENT_POD_DIR
  RLOG=${LAKE_RESIDENT_LOG:-$RESIDENT_TEST_DIR/produced.resident.log}
  export LAKE_RESIDENT_LOG=$RLOG
  RBUILDS=$(mktemp -d "${TMPDIR:-/tmp}/lake-resident-builds.XXXXXX")
  trap resident_cleanup EXIT
}

# The fixed root of the processes' secrets, which no setting moves and over which Lake's check sandbox mounts a tmpfs
# after every bind (dispatch://LINUX-2856/comment/45ace1a5-8efd-44da-b369-0a85e0b13138).
resident_secret_root() { printf '%s\n' "/tmp/lake-resident-$(id -u)/secrets"; }

# The secret file of the process whose id is given.
resident_secret() { printf '%s/%s\n' "$(resident_secret_root)" "$1"; }

# The pids of the resident processes whose records are in the test's directory (or in the directory given).
resident_pids() {
  local dir=${1:-$LAKE_RESIDENT_DIR} f
  for f in "$dir"/*.json; do
    [ -f "$f" ] || continue
    jq -r '.pid // empty' "$f" 2>/dev/null || true
  done
}

# Stops each resident process of the directory: SIGTERM, then SIGKILL after 5 s.
stop_residents() {
  local dir=${1:-$LAKE_RESIDENT_DIR} p pids i
  pids=$(resident_pids "$dir")
  [ -n "$pids" ] || return 0
  for p in $pids; do kill -TERM "$p" 2>/dev/null || true; done
  for i in $(seq 50); do
    # A process that has exited ends the loop with status 1, which `set -e` must not take for a failure
    pids=$(for p in $pids; do if kill -0 "$p" 2>/dev/null; then echo "$p"; fi; done)
    [ -n "$pids" ] || return 0
    sleep 0.1
  done
  for p in $pids; do kill -KILL "$p" 2>/dev/null || true; done
}

resident_cleanup() {
  local rc=$?
  set +e
  stop_residents
  rm -rf "$LAKE_RESIDENT_DIR" "$RBUILDS"
  exit $rc
}

# Waits up to $2 seconds (default 5) for process $1 to end; fails if it still runs.
wait_gone() {
  local pid=$1 secs=${2:-5} i
  for i in $(seq $((secs * 10))); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
  done
  echo "process $pid still runs after $secs s"
  return 1
}

# rbuild [env NAME=VALUE ...] -- <lake build args>: runs `$LAKE build <args>` (with the given environment) in the
# background and waits for it. Sets RB_PID (the client's pid), RB_EXIT, RB_OUT (a file of its stdout and stderr).
# Never fails the script: the caller asserts.
rbuild() {
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift
  RB_OUT=$(mktemp "$RBUILDS/out.XXXXXX")
  if [ ${#envs[@]} -gt 0 ]; then
    env "${envs[@]}" "$LAKE" build "$@" >"$RB_OUT" 2>&1 &
  else
    "$LAKE" build "$@" >"$RB_OUT" 2>&1 &
  fi
  RB_PID=$!
  set +e
  wait "$RB_PID"
  RB_EXIT=$?
  set -e
}

# rbuild_bg: as rbuild, without waiting; sets RB_PID and RB_OUT. Collect it with `rwait <pid>` (sets RB_EXIT).
rbuild_bg() {
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift
  RB_OUT=$(mktemp "$RBUILDS/out.XXXXXX")
  if [ ${#envs[@]} -gt 0 ]; then
    env "${envs[@]}" "$LAKE" build "$@" >"$RB_OUT" 2>&1 &
  else
    "$LAKE" build "$@" >"$RB_OUT" 2>&1 &
  fi
  RB_PID=$!
}

rwait() {
  set +e
  wait "$1"
  RB_EXIT=$?
  set -e
}

# The end line of client $1 (the last one with that clientPid), or nothing. A start line (`phase: "start"`) is not one.
rline() {
  [ -f "$RLOG" ] || return 0
  jq -c --argjson p "$1" 'select(.clientPid == $p and .phase != "start")' "$RLOG" 2>/dev/null | tail -n 1
}

# Field $2 of client $1's log line (`null` where it has no line).
rfield() {
  local l
  l=$(rline "$1")
  if [ -z "$l" ]; then echo null; else jq -r --arg f "$2" '.[$f]' <<<"$l"; fi
}

fail() {
  echo "FAIL: $*"
  exit 1
}

# expect_resident <client pid>: a resident process handled the build (with the process off: `reason: off`).
expect_resident() {
  local h r
  h=$(rfield "$1" handled) r=$(rfield "$1" reason)
  if [ "$RESIDENT_OFF" = 1 ]; then
    [ "$h" = local ] && [ "$r" = off ] || fail "client $1: want handled local, reason off; line: $(rline "$1")"
  else
    [ "$h" = resident ] || fail "client $1: want handled resident; line: $(rline "$1")"
  fi
}

# expect_local <client pid> <reason>: the client built as today for <reason> (with the process off: `reason: off`).
expect_local() {
  local h r want=$2
  [ "$RESIDENT_OFF" = 1 ] && want=off
  h=$(rfield "$1" handled) r=$(rfield "$1" reason)
  [ "$h" = local ] && [ "$r" = "$want" ] || fail "client $1: want handled local, reason $want; line: $(rline "$1")"
}

# The builder's pid of client $1's build.
builder_of() {
  rfield "$1" builderPid
}

# resident_end: with the process off, asserts that no record exists in the test's directory.
resident_end() {
  if [ "$RESIDENT_OFF" = 1 ]; then
    if ls "$LAKE_RESIDENT_DIR"/*.json >/dev/null 2>&1; then fail "a record exists with the process off"; fi
  fi
}
