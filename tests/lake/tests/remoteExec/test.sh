#!/usr/bin/env bash
source ../common.sh
./clean.sh
# Service mode against the fake daemon (fake_lean_remote.py), which runs each action locally in a
# scratch input root. Each case builds in its own directory, so the absolute paths differ.
#
# The cases are in groups: `base` (below) and `cases/<group>.sh` for each other group, whose rows are
# its functions `row_<name>`. REMOTE_EXEC_CASES (space- or comma-separated; default: every group)
# selects groups, and REMOTE_EXEC_ROWS (comma-separated row names, e.g. `L1,L3`; default: every row)
# selects rows of a group. Each group runs in a subshell of its own, stops at its first failure and
# prints `group <name>: pass` or `group <name>: fail at <file>:<line>`; the test fails when a group did.
PYTHON="${PYTHON:-python3}"
TEST_DIR="$(norm_path "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)")"
WORK="$TEST_DIR/work"; mkdir -p "$WORK"

# Check the log assertions before using them below.
test_cmd "$PYTHON" "$TEST_DIR/lines_check.py" --self-test
test_cmd "$PYTHON" "$TEST_DIR/probe_check.py" --self-test
test_cmd "$PYTHON" "$TEST_DIR/../remoteExecPromotedReplay/client.py" --self-test

# Each case's copy of the test package is made writable, as `enter` below makes its copies: `cp` keeps the mode of
# the checked-in files, which CI makes read-only, and cases edit their copy (e.g. `failed` rewrites Rx/B.lean).
for d in local remote remote2 failed timeout unreach later later2 later3 wrongtc \
    fb-mixed fb-unavail fb-mat-fail fb-mat-nf fb-seed fb-restore fb-wait fb-wait-mid \
    cf-seed cf-restore cf-svc cf-svc2; do
  mkdir -p "$WORK/$d"; cp -r lakefile.toml Rx.lean Rx "$WORK/$d/"; chmod -R u+w "$WORK/$d"
done
# Lake reaches the service through the stand-ins of reclient's programs (../remoteExecPromotedReplay/client.py), which run
# each action on the worker of fake_lean_remote.py
"$PYTHON" "$TEST_DIR/../remoteExecPromotedReplay/client.py" --install "$WORK/reclient"
export LAKE_REMOTE_EXEC_RECLIENT_DIR="$WORK/reclient" FAKE_CAS="$WORK/cas" FAKE_LOG="$WORK/fake.log"
unset LAKE_REMOTE_EXEC_CLIENT LAKE_REMOTE_EXEC_LAUNCHER LAKE_REMOTE_EXEC_RECLIENT_LOG_DIR
export LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:0000000000000000000000000000000000000000000000000000000000000001
export LAKE_REMOTE_EXEC_SYSROOT="$(lean --print-prefix)"
export LAKE_CACHE_DIR="$WORK/lake-cache"
# count_method METHOD: how many requests of METHOD the fake logged (0 if the fake never ran)
count_method() {
  "$PYTHON" -c 'import json,os,sys
p=sys.argv[2]; print(0 if not os.path.exists(p) else sum(1 for l in open(p) if l.strip() and json.loads(l).get("method")==sys.argv[1]))' "$1" "$FAKE_LOG"
}
# run_targets SKIP: the sorted targets of the `run` requests after line SKIP of the fake's log, each once
run_targets() {
  "$PYTHON" -c 'import json,os,sys
p=sys.argv[1]; ls=open(p).read().splitlines()[int(sys.argv[2]):] if os.path.exists(p) else []
print(" ".join(sorted({e["params"]["target"] for e in map(json.loads, filter(str.strip, ls)) if e.get("method")=="run"})))' \
    "$FAKE_LOG" "$1"
}
# same_outputs DIR: every output of DIR is byte-identical to the local build's
same_outputs() {
  for f in $(cd "$WORK/local/.lake/build" && find lib ir -type f \( -name '*.olean*' -o -name '*.ilean' -o -name '*.ir' -o -name '*.ir.sig' -o -name '*.c' \) | sort); do
    cmp "$WORK/local/.lake/build/$f" "$1/.lake/build/$f" || return 1
  done
}
# same_actions: the second build's 5 actions are the first build's, from another directory
same_actions() { diff <(head -n 5 "$FAKE_LOG.actions" | sort) <(sed -n '6,10p' "$FAKE_LOG.actions" | sort); }
# lock_free LOCK: whether no process holds the `flock` on LOCK (the workspace build lock)
lock_free() {
  "$PYTHON" -c 'import fcntl, sys
with open(sys.argv[1], "a") as f:
    try: fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError: sys.exit(1)' "$1"
}
# kill_lake SIG PID LOCK: send SIG (KILL, TERM) to PID (-PGID: to its process group) and print the
# milliseconds until LOCK is free (-1 after 10 s)
kill_lake() {
  "$PYTHON" -c 'import fcntl, os, signal, sys, time
sig, pid, lock = getattr(signal, "SIG" + sys.argv[1]), int(sys.argv[2]), sys.argv[3]
os.kill(pid, sig); t0 = time.monotonic()
while True:
    with open(lock, "a") as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB); break
        except OSError:
            pass
    if time.monotonic() - t0 > 10: print(-1); sys.exit()
    time.sleep(0.005)
print(round((time.monotonic() - t0) * 1000))' "$1" "$2" "$3"
}
# wait_run RUNS: wait up to 120 s until the fake has logged more than RUNS `run` requests
wait_run() {
  for _ in $(seq 1 1200); do
    [ "$(count_method run)" -gt "$1" ] && return 0
    sleep 0.1
  done
  return 1
}
# seconds_since T: the seconds from T (seconds since the epoch) to now
seconds_since() { "$PYTHON" -c 'import sys, time; print(round(time.time() - float(sys.argv[1]), 2))' "$1"; }
# in_range X LO HI: LO <= X < HI, for decimal X
in_range() { "$PYTHON" -c 'import sys; x, lo, hi = map(float, sys.argv[1:]); sys.exit(0 if lo <= x < hi else 1)' "$@"; }
# dead PID: PID is no longer running
dead() { ! kill -0 "$1" 2> /dev/null; }
# wait_dead PID [S]: wait up to S s (default 120) until PID is no longer running
wait_dead() {
  for _ in $(seq 1 $((${2:-120} * 10))); do
    dead "$1" && return 0
    sleep 0.1
  done
  return 1
}
# fds_on PID FILE: how many descriptors process PID has open on FILE
fds_on() {
  "$PYTHON" -c 'import os, sys
d, f = f"/proc/{sys.argv[1]}/fd", os.stat(sys.argv[2])
def on(p):
    try: s = os.stat(p)
    except OSError: return False
    return (s.st_dev, s.st_ino) == (f.st_dev, f.st_ino)
print(sum(1 for n in os.listdir(d) if on(os.path.join(d, n))))' "$1" "$2"
}
# results FILE: the `result` of each line of a LAKE_REMOTE_EXEC_LOG file, counted, e.g. `cached 2 local 3`
results() {
  "$PYTHON" -c 'import collections,json,sys
c=collections.Counter(json.loads(l)["result"] for l in open(sys.argv[1]) if l.strip())
print(" ".join(f"{k} {c[k]}" for k in sorted(c)))' "$1"
}
# check_lines LOG ARGS...: lines_check.py's checks of a LAKE_REMOTE_EXEC_LOG file (see its docstring)
check_lines() { test_cmd "$PYTHON" "$TEST_DIR/lines_check.py" "$@"; }
# log_lines: how many lines the fake's log has
log_lines() { if [ -f "$FAKE_LOG" ]; then wc -l < "$FAKE_LOG"; else echo 0; fi; }
# wait_down SKIP N: wait up to 120 s until N hello answers after line SKIP of the fake's log said unreachable
wait_down() {
  for _ in $(seq 1 1200); do
    [ "$("$PYTHON" -c 'import json,os,sys
p=sys.argv[1]; ls=open(p).read().splitlines()[int(sys.argv[2]):] if os.path.exists(p) else []
print(sum(1 for l in ls if l.strip() and json.loads(l).get("answer")=="hello" and not json.loads(l)["reachable"]))' \
      "$FAKE_LOG" "$1")" -ge "$2" ] && return 0
    sleep 0.1
  done
  return 1
}

# The helpers below are the case files': the rows of a group work in its directory GW, $WORK/<group>.
# enter NAME [PKG]: a fresh copy of the test package (or of $TEST_DIR/PKG) in $GW/NAME, made the working directory,
# with the new Lake cache $GW/NAME.cache and the new service $GW/NAME.cas (GROUP_CAS, if the group has one service)
enter() {
  rm -rf "$GW/$1" "$GW/$1.cas" "$GW/$1.cache"; mkdir -p "$GW/$1"
  if [ -n "${2:-}" ]; then
    cp -r "$TEST_DIR/$2/." "$GW/$1/"
  else
    cp -r "$TEST_DIR/lakefile.toml" "$TEST_DIR/Rx.lean" "$TEST_DIR/Rx" "$GW/$1/"
  fi
  chmod -R u+w "$GW/$1"
  cd "$GW/$1"
  export LAKE_CACHE_DIR="$GW/$1.cache" FAKE_CAS="${GROUP_CAS:-$GW/$1.cas}"
}
# logs NAME: the next builds log to the new files $GW/NAME.fake.log (the fake's) and $GW/NAME.jsonl (Lake's lines)
logs() {
  export FAKE_LOG="$GW/$1.fake.log" LAKE_REMOTE_EXEC_LOG="$GW/$1.jsonl"
  rm -f "$FAKE_LOG" "$FAKE_LOG.actions" "$LAKE_REMOTE_EXEC_LOG"
}
# native_lines LOG: the lines of LAKE_REMOTE_EXEC_LOG file LOG whose kind is not `lean`, each `TARGET=RESULT`, sorted
native_lines() {
  "$PYTHON" -c 'import json, os, sys
p = sys.argv[1]
ls = [json.loads(l) for l in open(p) if l.strip()] if os.path.exists(p) else []
print(" ".join(sorted("%s=%s" % (l.get("target"), l.get("result")) for l in ls if l.get("kind") != "lean")))' "$1"
}
# toolchain DIR: DIR becomes a toolchain that holds the test's Lake beside Lean, as a release does: links to the
# files of `lean --print-prefix`, with a copy of $LAKE as `bin/lake`. Lean loads Lake's own shared library as a
# plugin wherever it loads a plugin of the workspace, and a request names that library only under the sysroot:
# the test's Lake has it in tests/lake/.lake/build, so it sends no request that loads a plugin (`plugin … has no
# path in the action's input root`). Beside Lean, Lake's library is the sysroot's lib/lean/libLake_shared.so.
toolchain() {
  local sysroot f
  sysroot=$(lean --print-prefix)
  rm -rf "$1"; mkdir -p "$1/bin"
  for f in "$sysroot"/*; do [ "${f##*/}" = bin ] || ln -s "$f" "$1/"; done
  for f in "$sysroot"/bin/*; do [ "${f##*/}" = lake ] || ln -s "$f" "$1/bin/"; done
  f=$(command -v "$LAKE")
  ln "$f" "$1/bin/lake" 2> /dev/null || cp "$f" "$1/bin/lake"
}
# The `.olean` files of the test's Lake (beside it), which `own_toolchain` puts in a toolchain
OWN_LAKE_LIB=$(dirname "$(command -v "$LAKE")")/../lib/lean
# own_toolchain DIR: `toolchain DIR`, with the `.olean` files of the test's Lake in DIR/lib/lean in place of the
# sysroot's, as a release has those of its `bin/lake`: a `lakefile.lean`, which imports Lake, needs them. The sysroot's
# other files stay, Lake's shared library among them
own_toolchain() {
  local sysroot f
  sysroot=$(lean --print-prefix)
  toolchain "$1"
  rm "$1/lib"; mkdir -p "$1/lib/lean"
  for f in "$sysroot"/lib/*; do [ "${f##*/}" = lean ] || ln -s "$f" "$1/lib/"; done
  for f in "$OWN_LAKE_LIB"/*; do ln -s "$f" "$1/lib/lean/"; done
  for f in "$sysroot"/lib/lean/*; do [ -e "$1/lib/lean/${f##*/}" ] || ln -s "$f" "$1/lib/lean/"; done
}

group_base() {
(cd "$WORK/local" && test_run build Rx)

# Every module is an action on the service, and its outputs are those of a local compile.
(cd "$WORK/remote" && LAKE_REMOTE_EXEC=grpc://fake:1 \
  test_out "lake: remote: ok; 0 cached (0 from manifest), 5 executed, 0 local;" build Rx)
# The whole summary line, and the clean retry count on a line of its own
test_cmd grep -xF "lake: remote: ok; 0 cached (0 from manifest), 5 executed, 0 local; other actions: 0 cached, 0 executed, 0 local" "$WORK/remote/produced.out"
test_cmd grep -xF "lake: retries: 0" "$WORK/remote/produced.out"
match_text "c says hi" "$WORK/remote/produced.out"
test_cmd_eq 5 count_method run
test_cmd same_outputs "$WORK/remote"
no_match_text "$WORK" "$FAKE_LOG.actions"

# The same modules from another directory are the same actions, and the service's cache serves them.
# Lake says one `hello` for the whole process: its toolchain probe, which the stand-in answers from the
# worker's `hello` (../remoteExecPromotedReplay/client.py `probe`). The service answers throughout, so no
# job probes again.
hellos=$(count_method hello)
(cd "$WORK/remote2" && LAKE_REMOTE_EXEC=grpc://fake:1 \
  test_out "lake: remote: ok; 5 cached (0 from manifest), 0 executed, 0 local;" build Rx)
match_text "c says hi" "$WORK/remote2/produced.out"
test_cmd same_actions
test_cmd same_outputs "$WORK/remote2"
test_cmd_eq 1 echo "$(($(count_method hello) - hellos))"

# An up-to-date module sends no request.
(cd "$WORK/remote" && LAKE_REMOTE_EXEC=grpc://fake:1 \
  test_out "lake: remote: ok; 0 cached (0 from manifest), 0 executed, 0 local;" build Rx)
test_cmd_eq 10 count_method run

# A current trace restores a missing output without another run and replays its messages once.
rm -f "$WORK/remote/.lake/build/lib/lean/Rx/C.olean"
materializations=$(count_method materialize)
(cd "$WORK/remote" && LAKE_REMOTE_EXEC=grpc://fake:1 \
  test_out "lake: remote: ok; 0 cached (0 from manifest), 0 executed, 0 local;" build Rx \
  && cp produced.out rerun.out)
test_cmd_eq 10 count_method run
test_cmd_eq "$((materializations + 1))" count_method materialize
test_cmd_eq 1 grep -c "c says hi" "$WORK/remote/rerun.out"
test_cmd same_outputs "$WORK/remote"

# A failed compile on the service shows Lean's messages for the module's file, counts as executed
# (the service ran it; A and M are served from the cache, B runs and fails), and records nothing.
printf '/-! A module that does not compile. -/\n\ndef b : Nat := undefinedIdentXyz\n' > "$WORK/failed/Rx/B.lean"
(cd "$WORK/failed" && LAKE_REMOTE_EXEC=grpc://fake:1 test_err "undefinedIdentXyz" build Rx)
match_text "Rx/B.lean" "$WORK/failed/produced.out"
match_text "lake: remote: ok; 2 cached (0 from manifest), 1 executed, 0 local;" "$WORK/failed/produced.out"
no_match_text "no such file or directory" "$WORK/failed/produced.out"
test_exp ! -e "$WORK/failed/.lake/build/lib/lean/Rx/B.olean"
test_exp ! -e "$WORK/failed/.lake/build/lib/lean/Rx/B.trace"

# An action that ran on the service and ended in TIMEOUT counts as executed too.
rm -rf "$WORK/timeout/.lake"
(cd "$WORK/timeout" && FAKE_TIMEOUT_TARGET=Rx.B LAKE_REMOTE_EXEC=grpc://fake:1 \
  test_err "the build service's run of Rx.B failed" build Rx)
match_text "lake: remote: ok; 2 cached (0 from manifest), 1 executed, 0 local;" "$WORK/timeout/produced.out"
# So does one that the service killed for its memory or its disk: a result with exit code -1 and no
# outputs, which fails the module as a failed compile does.
for var in FAKE_OOM_TARGET FAKE_DISK_TARGET; do
  rm -rf "$WORK/timeout/.lake"
  (cd "$WORK/timeout" && export "$var=Rx.B" && LAKE_REMOTE_EXEC=grpc://fake:1 \
    test_err "Lean exited with code 255" build Rx)
  match_text "lake: remote: ok; 2 cached (0 from manifest), 1 executed, 0 local;" "$WORK/timeout/produced.out"
done

# The service stops answering in the middle of the build (Rx.A's run brings it down, and the probe that
# follows finds it down too). With `LAKE_REMOTE_EXEC_FALLBACK=fail` the module fails with its request's
# error, nothing is sent again, the end-of-build line says `unreachable`, and Lake exits with code 75, as
# every failure is the service's. The `hello`s: the session's probe and the one `recheckService` says
# after the failure.
rm -f "$WORK/later.down" "$WORK/later.down.tripped"
hellos=$(count_method hello)
(cd "$WORK/later" && FAKE_DOWN_FILE="$WORK/later.down" FAKE_DOWN_AT_TARGET=Rx.A LAKE_REMOTE_EXEC_FALLBACK=fail \
  LAKE_REMOTE_EXEC=grpc://fake:1 test_status_out 75 "the build service's run of Rx.A failed" build Rx)
match_text "lake: remote: unreachable;" "$WORK/later/produced.out"
# The new `hello` found the service gone, so nothing was sent again: probes count no retry
test_cmd grep -xF "lake: retries: 0" "$WORK/later/produced.out"
test_cmd_eq 2 echo "$(($(count_method hello) - hellos))"
test_exp ! -e "$WORK/later/.lake/build/lib/lean/Rx/A.olean"

# A later hello with a confirmed toolchain mismatch refuses requests under `fail` and exits 75: the
# session's probe does not reach the service, and the `hello` that the job says next finds another Lean.
runs=$(count_method run)
hellos=$(count_method hello)
(cd "$WORK/later2" && FAKE_HELLO_SEQUENCE=mismatch-after-outage FAKE_HELLO_STATE="$WORK/later2.state" \
  LAKE_REMOTE_EXEC_FALLBACK=fail LAKE_REMOTE_EXEC=grpc://fake:1 \
  test_status_out 75 "runs Lean 0000000000000000000000000000000000000000, but this Lake uses Lean" build Rx)
match_text "lake: remote: off: build service at grpc://fake:1 runs Lean 0000000000000000000000000000000000000000" "$WORK/later2/produced.out"
test_cmd_eq "$runs" count_method run
test_exp ! -e "$WORK/later2/.lake/build/lib/lean/Rx/A.olean"
test_cmd_eq 2 echo "$(($(count_method hello) - hellos))"

# A hello without verified toolchain identity is a permanent refusal: no recheck hello is sent, so the
# process says exactly one.
hellos=$(count_method hello)
(cd "$WORK/later3" && FAKE_UNVERIFIED=1 LAKE_REMOTE_EXEC_FALLBACK=fail LAKE_REMOTE_EXEC=grpc://fake:1 \
  test_status_out 1 "did not verify its toolchain" build Rx)
test_cmd_eq "$runs" count_method run
test_cmd_eq 1 echo "$(($(count_method hello) - hellos))"
test_exp ! -e "$WORK/later3/.lake/build/lib/lean/Rx/A.olean"

# An UNAVAILABLE answer to a request means the service did not answer: the line says `unreachable`.
# With `fail`, the module fails once its request, sent again after a new `hello` found the service, is
# not answered either, and Lake exits with code 75.
rm -rf "$WORK/timeout/.lake"
(cd "$WORK/timeout" && FAKE_UNAVAILABLE_TARGET=Rx.B LAKE_REMOTE_EXEC_FALLBACK=fail LAKE_REMOTE_EXEC=grpc://fake:1 \
  test_status_out 75 "the build service's run of Rx.B failed" build Rx)
match_text "lake: remote: unreachable; 2 cached (0 from manifest), 0 executed, 0 local;" "$WORK/timeout/produced.out"
test_cmd grep -xF "lake: retries: 1" "$WORK/timeout/produced.out"

# With `fail`, a service that does not answer fails the build with exit code 75, and the line says so.
(cd "$WORK/unreach" && FAKE_UNREACHABLE=1 LAKE_REMOTE_EXEC_FALLBACK=fail LAKE_REMOTE_EXEC=grpc://fake:1 \
  test_status_out 75 "build service at grpc://fake:1 did not answer: rpc error: code = Unavailable desc = fake: unreachable" build Rx)
match_text "lake: remote: unreachable; 0 cached (0 from manifest), 0 executed, 0 local;" "$WORK/unreach/produced.out"

# A service that does not answer records nothing: no `run` is sent, and the per-target log has one
# `error` line with the code UNAVAILABLE for each module that started, and `import-failed` for each
# module that imports one of them.
runs=$(count_method run)
(cd "$WORK/unreach" && rm -rf .lake && FAKE_UNREACHABLE=1 LAKE_REMOTE_EXEC=grpc://fake:1 \
  LAKE_REMOTE_EXEC_LOG="$WORK/fb-fail.jsonl" test_status 75 build Rx)
test_cmd_eq "$runs" count_method run
test_cmd_eq "error 2 import-failed 3" results "$WORK/fb-fail.jsonl"
check_lines "$WORK/fb-fail.jsonl" --modules Rx,Rx.A,Rx.B,Rx.C,Rx.M \
  --expect 'Rx.A|Rx.M:kind=lean,result=error,code=UNAVAILABLE' --expect 'Rx|Rx.B|Rx.C:result=import-failed'

# With `fail`, a build whose failures are not all the service's exits with code 1, not 75: Rx.M does not
# compile (a result, sent before the service stopped answering), and Rx.B's run answers UNAVAILABLE.
printf 'module\n\n/-! A module that does not compile. -/\n\npublic def m : Nat := undefinedIdentXyz\n' > "$WORK/fb-mixed/Rx/M.lean"
(cd "$WORK/fb-mixed" && FAKE_UNAVAILABLE_TARGET=Rx.B LAKE_REMOTE_EXEC_FALLBACK=fail LAKE_REMOTE_EXEC=grpc://fake:1 \
  test_status_out 1 "undefinedIdentXyz" build Rx)
match_text "the build service's run of Rx.B failed" "$WORK/fb-mixed/produced.out"

# A request that answers UNAVAILABLE mid-build (after the daemon's own retries) under `fail`: Rx.B is sent
# once more after a new `hello` found the service, is not answered either, and fails; Rx.C and Rx, which
# import it, report `import-failed`, and Rx.A and Rx.M came from the service's cache before.
skip=$(log_lines)
(cd "$WORK/fb-unavail" && FAKE_UNAVAILABLE_TARGET=Rx.B LAKE_REMOTE_EXEC_FALLBACK=fail \
  LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_LOG="$WORK/fb-unavail.jsonl" \
  test_status_out 75 "the build service's run of Rx.B failed" build Rx)
test_cmd_eq "Rx.A Rx.B Rx.M" run_targets "$skip"
test_cmd_eq "cached 2 error 1 import-failed 2" results "$WORK/fb-unavail.jsonl"
check_lines "$WORK/fb-unavail.jsonl" --modules Rx,Rx.A,Rx.B,Rx.C,Rx.M \
  --expect 'Rx.B:kind=lean,result=error,code=UNAVAILABLE' --expect 'Rx|Rx.C:result=import-failed'

# Under `fail`, an unanswered materialize starts the action again. Only the second, failing result counts:
# the other three modules and Rx.C count as cached once each, and nothing compiles locally.
skip=$(log_lines)
(cd "$WORK/fb-mat-fail" && FAKE_MATERIALIZE_FAIL=UNAVAILABLE:/Rx/C.olean LAKE_REMOTE_EXEC_FALLBACK=fail \
  LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_LOG="$WORK/fb-mat-fail.jsonl" \
  test_status_out 75 "materializing Rx.C from the build service failed" build Rx)
match_text "lake: remote: unreachable; 4 cached (0 from manifest), 0 executed, 0 local;" "$WORK/fb-mat-fail/produced.out"
# Rx.C's action started again once: one retry
test_cmd grep -xF "lake: retries: 1" "$WORK/fb-mat-fail/produced.out"
test_cmd_eq "Rx.A Rx.B Rx.C Rx.C Rx.M" "$PYTHON" -c 'import json,sys
es = map(json.loads, filter(str.strip, open(sys.argv[1]).read().splitlines()[int(sys.argv[2]):]))
print(" ".join(sorted(e["params"]["target"] for e in es if e.get("method") == "run")))' "$FAKE_LOG" "$skip"
check_lines "$WORK/fb-mat-fail.jsonl" --modules Rx,Rx.A,Rx.B,Rx.C,Rx.M \
  --expect 'Rx.C:result=error,code=UNAVAILABLE' --expect 'Rx:result=import-failed' \
  --expect 'Rx.A|Rx.B|Rx.M:result=cached'

# Any other materialize failure is not a fallback: the build fails, and the module's one line is `error`
# with code `materialize`.
(cd "$WORK/fb-mat-nf" && FAKE_MATERIALIZE_FAIL=NOT_FOUND:/Rx/B.olean LAKE_REMOTE_EXEC=grpc://fake:1 \
  LAKE_REMOTE_EXEC_LOG="$WORK/fb-mat-nf.jsonl" \
  test_status_out 1 "materializing Rx.B from the build service failed" build Rx)
check_lines "$WORK/fb-mat-nf.jsonl" --modules Rx,Rx.A,Rx.B,Rx.C,Rx.M \
  --expect 'Rx.B:result=error,code=materialize'

# `local` counts compiles only: a fresh tree whose fallback finds its modules in the Lake cache restores them,
# replays the saved log of each (here Rx.C's message), records `0 local`, and writes a `local-cache` line for
# each, with no service record (a local build wrote the cache). With `LAKE_RESTORE_ARTIFACTS=false`
# (Lake's default), a restore leaves each `.olean` in the cache, and Lake gives a reader the cache's file.
(cd "$WORK/fb-seed" && LAKE_CACHE_DIR="$WORK/fb-cache" LAKE_ARTIFACT_CACHE=true test_run build Rx)
(cd "$WORK/fb-restore" && LAKE_CACHE_DIR="$WORK/fb-cache" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=false \
  FAKE_UNREACHABLE=1 LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_LOG="$WORK/fb-restore.jsonl" \
  test_out "lake: remote: unreachable; 0 cached (0 from manifest), 0 executed, 0 local;" build Rx)
match_text "Replayed Rx.C" "$WORK/fb-restore/produced.out"
check_lines "$WORK/fb-restore.jsonl" --modules Rx,Rx.A,Rx.B,Rx.C,Rx.M \
  --expect '*:result=local-cache,action=null,outputs=null'
# Rx.D, which the cache does not hold, imports Rx, so its compile needs `Rx.olean`. With the service still down,
# Rx is restored (`Reused`: taken from the cache again, through the trace the restore wrote), and Rx.D, which has
# to run, fails with the service's error: no job compiles here, so the end-of-build line still says `0 local`, and
# the per-target log has Rx.D's `error` line with the code UNAVAILABLE beside a `local-cache` line for each module
# it imports.
printf 'import Rx\n\n/-! A module that imports the library root, so its compile needs `Rx.olean`. -/\n\ndef d := c + m\n' \
  > "$WORK/fb-restore/Rx/D.lean"
(cd "$WORK/fb-restore" && LAKE_CACHE_DIR="$WORK/fb-cache" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=false \
  FAKE_UNREACHABLE=1 LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_LOG="$WORK/fb-consume.jsonl" \
  test_status_out 75 "build service at grpc://fake:1 did not answer" -v build Rx.D)
match_pat "Reused Rx( |$)" "$WORK/fb-restore/produced.out"
match_text "lake: remote: unreachable; 0 cached (0 from manifest), 0 executed, 0 local;" "$WORK/fb-restore/produced.out"
check_lines "$WORK/fb-consume.jsonl" --modules Rx,Rx.A,Rx.B,Rx.C,Rx.M,Rx.D \
  --expect 'Rx.D:result=error,code=UNAVAILABLE' \
  --expect 'Rx|Rx.A|Rx.B|Rx.C|Rx.M:result=local-cache,action=null,outputs=null'
# The `Rx.olean` that Lake gives Rx's readers has the bytes of the one a local build makes, and it is the cache's
# file: the tree has none.
rx_olean=$(cd "$WORK/fb-restore" && LAKE_CACHE_DIR="$WORK/fb-cache" LAKE_ARTIFACT_CACHE=true \
  LAKE_RESTORE_ARTIFACTS=false FAKE_UNREACHABLE=1 LAKE_REMOTE_EXEC=grpc://fake:1 "$LAKE" query +Rx:olean)
test_cmd cmp "$WORK/local/.lake/build/lib/lean/Rx.olean" "$rx_olean"
test_exp "${rx_olean#"$WORK/fb-cache/artifacts/"}" != "$rx_olean"
test_exp ! -e "$WORK/fb-restore/.lake/build/lib/lean/Rx.olean"

# The Lake cache comes first in service mode too, as in a local build: a fresh tree whose modules the cache holds
# restores each of them with no request, replays its saved log (Rx.C's message), counts nothing, writes a
# `local-cache` line with no service record for each to LAKE_REMOTE_EXEC_LOG, and has the outputs of a local build.
(cd "$WORK/cf-seed" && LAKE_CACHE_DIR="$WORK/cf-cache" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true \
  test_run build Rx)
runs=$(count_method run)
(cd "$WORK/cf-restore" && LAKE_CACHE_DIR="$WORK/cf-cache" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true \
  LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_LOG="$WORK/cf-restore.jsonl" \
  test_out "lake: remote: ok; 0 cached (0 from manifest), 0 executed, 0 local;" build Rx)
match_text "c says hi" "$WORK/cf-restore/produced.out"
test_cmd_eq "$runs" count_method run
test_cmd same_outputs "$WORK/cf-restore"
check_lines "$WORK/cf-restore.jsonl" --modules Rx,Rx.A,Rx.B,Rx.C,Rx.M \
  --expect '*:result=local-cache,action=null,outputs=null'
# The outputs that the service gives a build go to the Lake cache, as a local compile's do: another fresh tree on
# that cache restores every module with no request, and so does the first tree for an output it lost.
(cd "$WORK/cf-svc" && LAKE_CACHE_DIR="$WORK/cf-cache2" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true \
  LAKE_REMOTE_EXEC=grpc://fake:1 test_out "lake: remote: ok; 5 cached (0 from manifest), 0 executed, 0 local;" build Rx)
runs=$(count_method run)
(cd "$WORK/cf-svc2" && LAKE_CACHE_DIR="$WORK/cf-cache2" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true \
  LAKE_REMOTE_EXEC=grpc://fake:1 test_out "lake: remote: ok; 0 cached (0 from manifest), 0 executed, 0 local;" build Rx)
match_text "c says hi" "$WORK/cf-svc2/produced.out"
test_cmd same_outputs "$WORK/cf-svc2"
rm -f "$WORK/cf-svc/.lake/build/lib/lean/Rx/C.olean"
(cd "$WORK/cf-svc" && LAKE_CACHE_DIR="$WORK/cf-cache2" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true \
  LAKE_REMOTE_EXEC=grpc://fake:1 test_out "lake: remote: ok; 0 cached (0 from manifest), 0 executed, 0 local;" build Rx)
test_cmd same_outputs "$WORK/cf-svc"
test_cmd_eq "$runs" count_method run

# `wait`, with the service down when the build starts: no module compiles locally; Lake probes the service
# again on a new connection after 1, 2, 4 … s, one job at a time, prints the waiting line, and builds on the
# service once it answers.
rm -f "$WORK/down" "$WORK/down.tripped"; touch "$WORK/down"
skip=$(log_lines)
(cd "$WORK/fb-wait" && FAKE_DOWN_FILE="$WORK/down" LAKE_REMOTE_EXEC_FALLBACK=wait LAKE_REMOTE_EXEC=grpc://fake:1 \
  "$LAKE" build Rx > "$WORK/fb-wait.out" 2>&1) & wait_pid=$!
wait_down "$skip" 4 || { kill "$wait_pid" 2> /dev/null; cat "$WORK/fb-wait.out"; false; }
rm -f "$WORK/down"
rc=0; wait "$wait_pid" || rc=$?
cat "$WORK/fb-wait.out"
test_exp "$rc" = 0
match_text "waiting for the build service at grpc://fake:1 since" "$WORK/fb-wait.out"
match_text "lake: remote: ok; 5 cached (0 from manifest), 0 executed, 0 local;" "$WORK/fb-wait.out"
test_cmd "$PYTHON" "$TEST_DIR/fallback_check.py" probes "$FAKE_LOG" "$skip"
test_cmd same_outputs "$WORK/fb-wait"

# `wait`, with the service gone in the middle of the build: Rx.B's run answers UNAVAILABLE, and Lake sends
# it again only after a hello on a new connection found the service answering again.
rm -f "$WORK/down" "$WORK/down.tripped"
skip=$(log_lines)
(cd "$WORK/fb-wait-mid" && FAKE_DOWN_FILE="$WORK/down" FAKE_DOWN_AT_TARGET=Rx.B LAKE_REMOTE_EXEC_FALLBACK=wait \
  LAKE_REMOTE_EXEC=grpc://fake:1 "$LAKE" build Rx > "$WORK/fb-wait-mid.out" 2>&1) & wait_pid=$!
wait_down "$skip" 2 || { kill "$wait_pid" 2> /dev/null; cat "$WORK/fb-wait-mid.out"; false; }
rm -f "$WORK/down"
rc=0; wait "$wait_pid" || rc=$?
cat "$WORK/fb-wait-mid.out"
test_exp "$rc" = 0
match_text "waiting for the build service at grpc://fake:1 since" "$WORK/fb-wait-mid.out"
match_text "lake: remote: ok; 5 cached (0 from manifest), 0 executed, 0 local;" "$WORK/fb-wait-mid.out"
# Rx.B is sent again (and any other request that met the outage): at least one retry
match_pat "^lake: retries: [1-9][0-9]*$" "$WORK/fb-wait-mid.out"
test_cmd "$PYTHON" "$TEST_DIR/fallback_check.py" retry "$FAKE_LOG" "$skip" Rx.B
test_cmd same_outputs "$WORK/fb-wait-mid"

# Under `fail`, a service whose toolchain runs another Lean exits 75 before any action and records nothing.
runs=$(count_method run)
(cd "$WORK/wrongtc" && FAKE_GITHASH=0000000000000000000000000000000000000000 LAKE_REMOTE_EXEC_FALLBACK=fail LAKE_REMOTE_EXEC=grpc://fake:1 \
  test_status_out 75 "runs Lean 0000000000000000000000000000000000000000" build Rx)
# The refusal also holds where no hello is said at the start (`lake lean`, the editor's `setup-file`),
# and a hello without `toolchainVerified` counts as false.
(cd "$WORK/wrongtc" && FAKE_GITHASH=0000000000000000000000000000000000000000 LAKE_REMOTE_EXEC_FALLBACK=fail LAKE_REMOTE_EXEC=grpc://fake:1 \
  test_status_out 75 "runs Lean 0000000000000000000000000000000000000000" lean Rx/C.lean)
(cd "$WORK/wrongtc" && FAKE_OMIT_VERIFIED=1 LAKE_REMOTE_EXEC=grpc://fake:1 \
  test_err "did not verify its toolchain" lean Rx/C.lean)
test_cmd_eq "$runs" count_method run
test_exp ! -e "$WORK/wrongtc/.lake/build/lib/lean/Rx/A.olean"

# The bridge rows that stood here drove the removed client's process: `killed` and `termed` read its pid
# file and its exit log after a kill of Lake, `termed-write` and `late` its slow write into the workspace,
# and `stuck` the stop limit `bridgeExitTimeoutMs`, which `src/lake` no longer has. Lake now starts
# reclient's programs, so none of those has a subject here. The same behaviour against real reclient is
# in tests/lake/reclient: `TestLakeKilledDuringRemoteActionReleasesWorkspace` and
# `TestLateDownloadCannotPublishAfterLakeIsKilled` (bridge_checkout_test.go:268,349, SIGKILL and SIGTERM),
# `TestLakeTerminatesDuringLocalSetupBeforeStartingReproxy` (bridge_checkout_test.go:316) and
# `TestLakeStartsAndStopsOneReproxyPerBuild` (session_behavior_test.go:166).



# A non-module file under `compiler.postponeCompile` still gets `-c` and its `.c`, as compileLeanModule.
for d in pc-local pc-remote; do
  mkdir -p "$WORK/$d"
  printf '/-! A non-module file under compiler.postponeCompile. -/\n\ndef x := 1\n' > "$WORK/$d/Pc.lean"
  printf 'import Lake\nopen Lake DSL\npackage pc\n@[default_target] lean_lib Pc where\n  leanOptions := #[⟨`compiler.postponeCompile, true⟩]\n' > "$WORK/$d/lakefile.lean"
done
(cd "$WORK/pc-local" && test_run build)
(cd "$WORK/pc-remote" && LAKE_REMOTE_EXEC=grpc://fake:1 test_run build)
test_cmd cmp "$WORK/pc-local/.lake/build/ir/Pc.c" "$WORK/pc-remote/.lake/build/ir/Pc.c"


}

# on_err: notes where a group failed, once: the innermost line of the call stack that is in case code (a
# group, a row, a row's shared setup `build_*`, or a file's top level), not in a helper
on_err() {
  local i f
  [ -s "$GROUP_FAIL" ] && return 0
  for ((i = 1; i < ${#FUNCNAME[@]}; i++)); do
    case ${FUNCNAME[i]} in group_*|row_*|build_*|source|main) ;; *) continue ;; esac
    f=${BASH_SOURCE[i]#"$TEST_DIR/"}
    echo "${f#./}:${BASH_LINENO[i-1]}" > "$GROUP_FAIL"
    return 0
  done
}
# run_rows ROW...: runs `row_<ROW>` for each ROW that REMOTE_EXEC_ROWS selects, in the order given
run_rows() {
  local r sel=${REMOTE_EXEC_ROWS:-}
  for r in "$@"; do
    case ",${sel// /,}," in ,,|*",$r,"*) ;; *) continue ;; esac
    echo "# row $r"
    "row_$r"
  done
}

# The group `session` is gone. Every check it made keyed on the `pid` of the fake process that answered a request,
# to tell one long-lived bridge from another, and on killing such a bridge. Lake starts no bridge now: each action
# is a `rewrapper` process of its own (`Util/Reclient.lean`), so "every run went on one connection" cannot hold and
# "the bridge that carries the build's requests is killed" has nothing to kill. Its rows and their cover:
#   F1, F7 (a killed bridge does not fail the rest of the build): tests/lake/reclient/session_behavior_test.go:261
#     TestLakeRecoversFromInterruptedExecuteRPCs and :380 TestLakeDoesNotResendActionWhenWorkerStaysUnavailable.
#   F2 (a stored `.unreachable` decision does not fail a later job): session_behavior_test.go:339
#     TestLakeFailedActionDoesNotPoisonLaterWork, and session_bridge_migration_test.go:195
#     TestLakeReportsSessionFailureAndBlocksImporters.
#   F3 (a request that is never answered is sent twice in all, then fails with UNAVAILABLE and exit 75): the
#     `fb-unavail` row of `base` above, which keeps `lake: retries: 1`, and session_behavior_test.go:308
#     TestLakeRetriesUnavailableActionAfterRecheckingWorker.
#   F4 (a service gone for good fails the module after one new `hello`, with no second request): the `later` row
#     of `base` above.
#   F5 (a new `hello` that finds another Lean refuses): the `later2` row of `base` above.
#   F6 (an upload-timeout reply is retried on the same connection): tests/lake/reclient/upload_retry_test.go:17
#     TestStockReproxyRetriesTransientCASUploads.
ALL_GROUPS="base lines timeout probe native digests"
selected=${REMOTE_EXEC_CASES:-$ALL_GROUPS}
failed=0
for g in ${selected//,/ }; do
  file="cases/$g.sh"; [ "$g" != base ] || file=test.sh
  case " $ALL_GROUPS " in *" $g "*) ;; *) echo "group $g: unknown"; failed=1; continue ;; esac
  if [ ! -f "$TEST_DIR/$file" ]; then
    echo "group $g: missing"
    failed=1
    continue
  fi
  echo "# group $g"
  GROUP_FAIL="$WORK/$g.fail"; rm -f "$GROUP_FAIL"
  # The group's own errexit: a group run as the condition of `if` or `||` would ignore it
  set +e
  (
    set -eE
    trap on_err ERR
    if [ "$g" = base ]; then group_base; else GW="$WORK/$g"; mkdir -p "$GW"; source "$TEST_DIR/$file"; fi
  )
  rc=$?
  set -e
  if [ "$rc" = 0 ]; then
    echo "group $g: pass"
  else
    where=$(cat "$GROUP_FAIL" 2> /dev/null || true)
    echo "group $g: fail at ${where:-$file:?}"
    failed=1
  fi
done
exit "$failed"
