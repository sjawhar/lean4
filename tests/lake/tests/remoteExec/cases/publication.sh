source "$TEST_DIR/../inputLock/lib.sh"
IL_WORK="$GW"
PUB_CHECK="$TEST_DIR/publication_check.py"

pub_env() {
  export LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_FALLBACK=fail
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true LAKE_USAGE_CUTOFF=0
  export FAKE_CAS="$CASE_DIR/cas"
  unset LAKE_NO_BUILD_LOCK LAKE_REMOTE_CACHE FAKE_RESULT_BARRIER FAKE_MATERIALIZE_BARRIER
  local tree
  for tree in a b independent; do
    mkdir -p "$CASE_DIR/$tree"
    cp -r "$TEST_DIR/lakefile.toml" "$TEST_DIR/Rx" "$CASE_DIR/$tree/"
    chmod -R u+w "$CASE_DIR/$tree"
  done
}

pub_start() {
  local name=$1 root=$2
  shift 2
  FAKE_LOG="$CASE_DIR/$name.fake.log" FAKE_OPS="$CASE_DIR/$name.ops.jsonl" \
    FAKE_PIDFILE="$CASE_DIR/$name.bridge.pid" FAKE_EXIT_LOG="$CASE_DIR/$name.exits" \
    LAKE_REMOTE_EXEC_SOCKET="$CASE_DIR/$name.socket" LAKE_REMOTE_EXEC_LOG="$CASE_DIR/$name.jsonl" \
    start_lake "$name" "$CASE_DIR/$root" "$@"
}

pub_check() { "$PYTHON" "$PUB_CHECK" "$@"; }
pub_answered() { pub_check answered "$CASE_DIR/$1.ops.jsonl" Rx.M; }
pub_fd() { pub_check fd "$1" "$2" "$3"; }
pub_no_files() { pub_check no-files "$CASE_DIR/$1" Rx.M "$CASE_DIR/$1.ops.jsonl"; }

pub_lock() {
  local file
  for file in "$LAKE_CACHE_DIR"/locks/*/*; do
    [ -f "$file" ] || continue
    if pub_fd "$PID_a" "$file" open; then
      PUB_LOCK=$file
      return 0
    fi
  done
  return 1
}

pub_bridges_closed() {
  local pid
  [ -f "$CASE_DIR/b.bridge.pid" ] || return 1
  pid=$(cat "$CASE_DIR/b.bridge.pid")
  not_running "$pid"
}

pub_owner_waiter() {
  pub_lock && is_held_by "$PUB_LOCK" "$PID_a" && pub_fd "$PID_b" "$PUB_LOCK" open
}

pub_gated_module() {
  local root=$1 mod=$2 gate=$3
  { gate_eval "$CASE_DIR/$mod.counter" "$gate" 300
    if [ "$mod" = Trip ]; then
      printf '#eval (throw (IO.userError "publication cancellation requested") : IO Unit)\n'
    else
      printf 'def hold := 0\n'
    fi
  } > "$CASE_DIR/$root/Rx/$mod.lean"
}

row_P1() (
  trap teardown EXIT
  case_dir P1
  pub_env
  FAKE_RESULT_BARRIER="$CASE_DIR/result-a" FAKE_MATERIALIZE_BARRIER="$CASE_DIR/materialize" \
    pub_start a a build Rx.M
  FAKE_RESULT_BARRIER="$CASE_DIR/result-b" FAKE_MATERIALIZE_BARRIER="$CASE_DIR/materialize" \
    pub_start b b build Rx.M
  wait_until 120 "first successful service result is ready" test -e "$CASE_DIR/result-a.ready"
  wait_until 120 "second successful service result is ready" test -e "$CASE_DIR/result-b.ready"
  touch "$CASE_DIR/result-a.go"
  wait_until 30 "first consumer reaches materialize without publishing" test -e "$CASE_DIR/materialize.ready"
  touch "$CASE_DIR/result-b.go"
  wait_until 30 "second successful service answer is flushed before publication" pub_answered b
  pub_no_files a
  pub_no_files b
  touch "$CASE_DIR/materialize.go"
  wait_lake a 120
  wait_lake b 120
  expect_rc a 0
  expect_rc b 0
  pub_check pair "$CASE_DIR/a.ops.jsonl" "$CASE_DIR/b.ops.jsonl" "$LAKE_CACHE_DIR" \
    "$CASE_DIR/a" "$CASE_DIR/b" Rx.M | tee "$CASE_DIR/operation-summary.json"
)

row_P2() (
  trap teardown EXIT
  case_dir P2
  pub_env
  FAKE_MATERIALIZE_BARRIER="$CASE_DIR/owner" pub_start a a build Rx.M
  wait_until 120 "owner is before its first payload write" test -e "$CASE_DIR/owner.ready"
  pub_no_files a
  pub_gated_module b Trip "$CASE_DIR/cancel.go"
  pub_gated_module b Hold "$CASE_DIR/drain.go"
  FAKE_CONCURRENT=1 pub_start b b build --fail-fast Rx.M Rx.Trip Rx.Hold
  wait_until 120 "waiter receives its successful service result" pub_answered b
  wait_until 30 "waiter opens the input lock still held by the same owner" pub_owner_waiter
  wait_until 120 "failure trigger is in flight" counter_is 1 "$CASE_DIR/Trip.counter"
  wait_until 120 "independent in-flight job is draining" counter_is 1 "$CASE_DIR/Hold.counter"
  test_exp ! -e "$CASE_DIR/owner.go"
  pub_check no-materialize "$CASE_DIR/b.fake.log"
  pub_check wait-receipt "$CASE_DIR/p2-before-cancel.json" "$PID_b" "$PID_a" "$PUB_LOCK" open
  pub_no_files b
  touch "$CASE_DIR/cancel.go"
  wait_until 30 "fail-fast reports its triggering failure" \
    grep -qF 'publication cancellation requested' "$CASE_DIR/b.out" "$CASE_DIR/b.err"
  wait_until 30 "canceled job closes its lock descriptors while Lake lives" pub_fd "$PID_b" "$PUB_LOCK" closed
  expect_held "$PUB_LOCK" "$PID_a"
  test_exp ! -e "$CASE_DIR/owner.go"
  pub_check no-materialize "$CASE_DIR/b.fake.log"
  pub_check wait-receipt "$CASE_DIR/p2-after-cancel.json" "$PID_b" "$PID_a" "$PUB_LOCK" closed
  expect_running "waiter draining independent in-flight work" "$PID_b"
  expect_running "stalled owner" "$PID_a"
  wait_until 30 "job reports cooperative cancellation" check_lines "$CASE_DIR/b.jsonl" \
    --expect 'Rx.M:result=error,code=canceled'
  pub_no_files b
  pub_start independent independent build Rx.A
  wait_lake independent 120
  expect_rc independent 0
  expect_running "owner remains stalled after independent checkout" "$PID_a"
  touch "$CASE_DIR/drain.go"
  wait_lake b 60
  expect_rc b 1
  wait_until 30 "canceled checkout closes its request bridge" pub_bridges_closed
  test_exp ! -e "$CASE_DIR/owner.go"
  pub_no_files b
  touch "$CASE_DIR/owner.go"
  wait_lake a 120
  expect_rc a 0
  pub_no_files b
  pub_start again b build Rx.M
  wait_lake again 120
  expect_rc again 0
  test_cmd cmp "$CASE_DIR/a/.lake/build/lib/lean/Rx/M.olean" "$CASE_DIR/b/.lake/build/lib/lean/Rx/M.olean"
)

pub_late() {
  local target=${1:-Rx.M} toolchain=${2:-$LAKE_REMOTE_EXEC_TOOLCHAIN} fallback=${3:-$LAKE_REMOTE_EXEC_FALLBACK}
  FAKE_MATERIALIZE_BARRIER="$CASE_DIR/owner" pub_start a a build "$target"
  wait_until 120 "owner has a genuine result before publication" test -e "$CASE_DIR/owner.ready"
  FAKE_RESULT_BARRIER="$CASE_DIR/waiter-result" FAKE_MATERIALIZE_BARRIER="$CASE_DIR/waiter-materialize" \
    LAKE_REMOTE_EXEC_TOOLCHAIN="$toolchain" LAKE_REMOTE_EXEC_FALLBACK="$fallback" pub_start b b build "$target"
  wait_until 120 "waiter missed its initial lookup and completed its action" test -e "$CASE_DIR/waiter-result.ready"
  touch "$CASE_DIR/owner.go"
  wait_lake a 120
  expect_rc a 0
  pub_check prepare "$CASE_DIR" "$LAKE_CACHE_DIR" "$target"
  pub_check withheld "$CASE_DIR"
  echo "mutation ordering: after-initial-lookup/before-answer-delivery"
}

pub_materialize() {
  local policy=$1
  touch "$CASE_DIR/waiter-result.go"
  wait_until 30 "waiter receives its genuine successful answer" pub_answered b
  wait_until 30 "waiter reaches materialize after the late mapping lookup" test -e "$CASE_DIR/waiter-materialize.ready"
  pub_check barrier "$CASE_DIR" "$policy"
}

pub_finish() {
  local policy=$1
  touch "$CASE_DIR/waiter-materialize.go"
  wait_lake b 120
  expect_rc b 0
  pub_check finish "$CASE_DIR" "$policy"
}

pub_safety() (
  trap teardown EXIT
  local row=$1 fault=$2 policy=$3
  case_dir "$row"
  pub_env
  pub_late
  pub_check mutate "$CASE_DIR" "$fault"
  pub_materialize "$policy"
  pub_finish "$policy"
)

row_P3action() (
  trap teardown EXIT
  case_dir P3action
  pub_env
  local other=sha256:0000000000000000000000000000000000000000000000000000000000000002
  test_exp "$other" != "$LAKE_REMOTE_EXEC_TOOLCHAIN"
  pub_late Rx.M "$other"
  pub_materialize action
  pub_finish action
)

row_P3missing() { pub_safety P3record-missing record-missing record; }
row_P3renamed() { pub_safety P3record-renamed record-renamed record; }
row_P3extra() { pub_safety P3record-extra record-extra record; }
row_P3digest() { pub_safety P3record-digest record-digest record; }
row_P3size() { pub_safety P3record-size record-size record; }
row_P3executable() { pub_safety P3record-executable record-executable record; }

row_P3record() (
  local cell rc failed=0
  for cell in missing renamed extra digest size executable; do
    set +e
    (
      set -eE
      trap 'il_err $LINENO "$BASH_COMMAND"' ERR
      "row_P3$cell"
    )
    rc=$?
    set -e
    if [ "$rc" != 0 ]; then
      echo "FAILURE: P3record field=$cell status=$rc"
      failed=$((failed + 1))
    fi
  done
  test_exp "$failed" = 0
)

row_P4mode0555() { pub_safety P4mode-0555 mode0555 mode0555; }
row_P4mode0644() { pub_safety P4mode-0644 mode0644 mode0644; }
row_P4mode() (
  local cell rc failed=0
  for cell in 0555 0644; do
    set +e
    (
      set -eE
      trap 'il_err $LINENO "$BASH_COMMAND"' ERR
      "row_P4mode$cell"
    )
    rc=$?
    set -e
    if [ "$rc" != 0 ]; then
      echo "FAILURE: P4mode mode=$cell status=$rc"
      failed=$((failed + 1))
    fi
  done
  test_exp "$failed" = 0
)
row_P4link() { pub_safety P4link link link; }
row_P4corrupt() { pub_safety P4corrupt corrupt corrupt; }
row_P4kind() { pub_safety P4kind kind kind; }

row_P6local() { pub_safety P6local local local; }
row_P6both() (
  trap teardown EXIT
  case_dir P6both
  pub_env
  local root
  for root in a b; do
    cat >> "$CASE_DIR/$root/Rx/M.lean" <<'EOF'
#eval show IO Unit from do
  if let some counter ← IO.getEnv "PUBLICATION_LOCAL_COMPILE_COUNTER" then
    let h ← IO.FS.Handle.mk counter .append
    h.putStrLn "local compile"
    h.flush
EOF
  done
  export PUBLICATION_LOCAL_COMPILE_COUNTER="$CASE_DIR/local-compiles"
  pub_late Rx.M "$LAKE_REMOTE_EXEC_TOOLCHAIN" local
  test_exp ! -e "$PUBLICATION_LOCAL_COMPILE_COUNTER"
  pub_check mutate "$CASE_DIR" both
  pub_materialize both
  touch "$CASE_DIR/waiter-materialize.go"
  wait_lake b 120
  expect_rc b 1
  pub_check failed-both "$CASE_DIR"
  pub_check restore-blob "$CASE_DIR"
  pub_start recovery b build Rx.M
  wait_lake recovery 120
  expect_rc recovery 0
  pub_check finish "$CASE_DIR" recovery recovery b
)

row_P7local() (
  trap teardown EXIT
  case_dir P7local
  pub_env
  test_exp ! -d "$LAKE_CACHE_DIR/outputs"
  FAKE_MATERIALIZE_FAIL=UNAVAILABLE:/Rx/M.olean LAKE_REMOTE_EXEC_FALLBACK=local \
    pub_start a a build Rx.M
  wait_lake a 120
  expect_rc a 0
  pub_check fallback "$CASE_DIR"
)

pub_outage_lock() {
  local file
  for file in "$LAKE_CACHE_DIR"/locks/*/*; do
    [ -f "$file" ] || continue
    PUB_LOCK=$file
    return 0
  done
  return 1
}

row_P7wait() (
  trap teardown EXIT
  case_dir P7wait
  pub_env
  FAKE_RESULT_BARRIER="$CASE_DIR/result" FAKE_MATERIALIZE_BARRIER="$CASE_DIR/retry-materialize" \
    FAKE_DOWN_FILE="$CASE_DIR/down" LAKE_REMOTE_EXEC_FALLBACK=wait \
    pub_start a a build Rx.M
  wait_until 120 "outage owner has a real successful result ready" test -e "$CASE_DIR/result.ready"
  touch "$CASE_DIR/down" "$CASE_DIR/result.go"
  wait_until 30 "materialize fails UNAVAILABLE and a later hello finds the outage" pub_check outage-ready "$CASE_DIR"
  wait_until 30 "outage attempt created its ordinary input lock" pub_outage_lock
  wait_until 30 "outage waiter owns no lock on the exact input inode" pub_check lock-unowned "$PID_a" "$PUB_LOCK"
  test_exp ! -e "$CASE_DIR/a/.lake/build/lib/lean/Rx/M.trace"
  test_exp ! -d "$LAKE_CACHE_DIR/outputs"
  expect_running "owner still waiting through the service outage" "$PID_a"
  pub_check outage-release "$CASE_DIR" "$PID_a" "$PUB_LOCK" before-peer
  pub_start b b build Rx.M
  wait_lake b 120
  expect_rc b 0
  expect_running "owner waits while another same-input checkout completes" "$PID_a"
  pub_check prepare "$CASE_DIR" "$LAKE_CACHE_DIR" Rx.M "" b
  pub_check outage-release "$CASE_DIR" "$PID_a" "$PUB_LOCK" after-peer
  rm "$CASE_DIR/down"
  wait_until 60 "outage retry reaches materialize after the peer mapping exists" test -e "$CASE_DIR/retry-materialize.ready"
  expect_held "$PUB_LOCK" "$PID_a"
  pub_check wait-receipt "$CASE_DIR/retry-owner.json" "$PID_a" "$PID_a" "$PUB_LOCK" open
  pub_check barrier "$CASE_DIR" wait a a
  touch "$CASE_DIR/retry-materialize.go"
  wait_lake a 120
  expect_rc a 0
  pub_check finish "$CASE_DIR" wait a a
)

row_P8publish() (
  trap teardown EXIT
  case_dir P8publish
  pub_env
  test_cmd cc -shared -fPIC -o "$CASE_DIR/stall-publish.so" "$IL_DIR/StallPublish.c" -ldl
  LAKE_PRELOAD="$CASE_DIR/stall-publish.so" STALL_PUBLISH_MARKER="$CASE_DIR/publish.marker" \
    pub_start a a build Rx.M
  wait_until 120 "owner inserted payloads but has not published its mapping" test -s "$CASE_DIR/publish.marker"
  pub_check prepare "$CASE_DIR" "$LAKE_CACHE_DIR" Rx.M "$CASE_DIR/publish.marker"
  PUB_LOCK=$(jq -r .lock "$CASE_DIR/publication-context.json")
  FAKE_MATERIALIZE_BARRIER="$CASE_DIR/waiter-materialize" pub_start b b build Rx.M
  wait_until 120 "waiter receives a genuine answer before owner death" pub_answered b
  wait_until 30 "waiter opens the unpublished input's lock" pub_fd "$PID_b" "$PUB_LOCK" open
  expect_held "$PUB_LOCK" "$PID_a"
  pub_check no-materialize "$CASE_DIR/b.fake.log"
  pub_check wait-receipt "$CASE_DIR/unpublished-wait.json" "$PID_b" "$PID_a" "$PUB_LOCK" open
  test_exp ! -e "$(cat "$CASE_DIR/publish.marker")"
  test_cmd kill -9 "$PID_a"
  wait_lake a 30
  expect_rc a '!0'
  wait_until 30 "waiter verifies without authority from bare owner artifacts" test -e "$CASE_DIR/waiter-materialize.ready"
  pub_check barrier "$CASE_DIR" unpublished
  pub_finish unpublished
  pub_start c independent build Rx.M
  wait_lake c 120
  expect_rc c 0
  pub_check restored "$CASE_DIR"
)

run_rows P1 P2 P3action P3record P4mode P4link P4corrupt P4kind P6local P6both P7local P7wait P8publish
if [ -n "${REMOTE_EXEC_ROWS:-}" ]; then
  run_rows P3missing P3renamed P3extra P3digest P3size P3executable P4mode0555 P4mode0644
fi
