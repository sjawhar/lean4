#!/usr/bin/env bash
source ../common.sh
mkdir -p work
W=$(mktemp -d "$PWD/work/run.XXXXXXXX")
export PYTHONDONTWRITEBYTECODE=1
source ../remoteExec/usage-cutoff.sh
export LAKE_REMOTE_EXEC_LAZY=0
export RECLIENT_TEST_DIR="$W"
mkdir "$W/real"
mv "$LAKE_REMOTE_EXEC_RECLIENT_DIR/rewrapper" "$W/real/rewrapper"
install_wrapper() {
  rm -f "$LAKE_REMOTE_EXEC_RECLIENT_DIR/rewrapper"
  cp wrapper.py "$LAKE_REMOTE_EXEC_RECLIENT_DIR/rewrapper"
  chmod +x "$LAKE_REMOTE_EXEC_RECLIENT_DIR/rewrapper"
}

want() { [[ $1 =~ ${TEST_ROWS:-.} ]]; }
if want recheck || { [ "$UNAME" = Linux ] && want timer; }; then lake_plugin; fi
ran=0

# The recovery probe must finish even when the only pool worker needs its decision lock.
if want recheck; then
  ran=1
  install_wrapper
  test_cmd env RECLIENT_TEST_MODE=recheck FAKE_LOG="$W/recheck.requests" \
    timeout -k 5 30 lean -j1 "${LAKE_PLUGIN_ARGS[@]}" --run Recheck.lean \
    "$W" "$LAKE_REMOTE_EXEC_RECLIENT_DIR" "$LAKE_REMOTE_EXEC_SYSROOT" "$(lean --githash)"
fi

# The probe succeeds before the wrapper removes itself or loses execute permission. The action's
# first request has inline source, so a service INVALID would cause a second launch by path.
for mode in missing denied exit126 exit127; do
  if ! want "$mode"; then continue; fi
  ran=1
  install_wrapper
  make_pkg "$W/$mode"
  write_a "$W/$mode"
  env RECLIENT_TEST_MODE="$mode" FAKE_LOG="$W/$mode.requests" LAKE_REMOTE_EXEC=grpc://fake:1 \
    LAKE_REMOTE_EXEC_RECLIENT_LOG_DIR="$W/$mode-launches" LAKE_REMOTE_EXEC_LOG="$W/$mode.jsonl" \
    timeout -k 5 30 "$LAKE" -d "$W/$mode" build T.A > "$W/$mode.out" 2>&1 && rc=0 || rc=$?
  cat "$W/$mode.out"
  test_exp "$rc" = 1
  test_exp "$(fake_methods "$mode")" = hello
  case $mode in
    missing|denied) code=request; launches=1 ;;
    *)
      code=INVALID; launches=2
      match_text "rewrapper fixture exiting ${mode#exit}" "$W/$mode.out"
      ;;
  esac
  test_cmd "$PYTHON" "$HERE/../remoteExec/lines_check.py" "$W/$mode.jsonl" --modules T.A \
    --expect "T.A:result=error,code=$code"
  attempts=$(grep -lF ' for T.A (exec_root=' "$W/$mode-launches"/*/*.launch | wc -l)
  test_exp "$attempts" = "$launches"
done

# Fail the exit timer after a rewrapper is in flight. It needs its staging tree to finish the
# action, and its PID must be gone by the time Lake has handled the answer.
if want timer; then
  if [ "$UNAME" != Linux ]; then
    echo 'SKIPPED: injecting a timer error requires LD_PRELOAD'
    exit 0
  fi
  ran=1
  install_wrapper
  test_cmd cc -shared -fPIC -I "$LAKE_REMOTE_EXEC_SYSROOT/include" -o "$W/fail-timer.so" FailTimer.c -ldl
  make_pkg "$W/timer"
  write_a "$W/timer"
  rc=0
  env RECLIENT_TEST_MODE=timer LAKE_REMOTE_EXEC=grpc://fake:1 FAKE_LOG="$W/timer.requests" \
    timeout -k 5 30 env LD_PRELOAD="$W/fail-timer.so" lean "${LAKE_PLUGIN_ARGS[@]}" --run LakeCli.lean -d "$W/timer" build T.A \
    > "$W/timer.out" 2>&1 || rc=$?
  cat "$W/timer.out"
  test_exp -s "$W/timer-failed"
  test_exp -s "$W/child-ready"
  test_exp -s "$W/staging-dir"
  test_exp "$rc" = 0
  test_exp ! -d "$(cat "$W/staging-dir")"
  test_exp -f "$W/timer/$OUT/A.olean"
  test_exp "$(run_targets timer)" = T.A
fi

test_exp "$ran" = 1
