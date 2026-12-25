#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# Runtime admission in build-service mode: a build pins the runtime of the service's workers with a probe that the
# action cache never answers, every module compile on the service requires that runtime (its platform names it,
# `lean --require-runtime` checks it), a decision of a module that goes to the service keeps only an entry of that
# runtime, and a build re-pins and decides again when no worker admits it. The fake service models a pool of workers
# (FAKE_WORKERS): each maps its own copy of the host's libm, so each has a runtime of its own. `CASES` names the rows
# (all by default):
#   keep          one worker: the seed's compiles require its runtime, and an unused edit keeps B from the seed's entry
#   two-runtimes  a pool of two runtimes, the first worker's pinned: every compile runs on a worker of the pinned
#                 runtime, and the entries a pool of the other runtime wrote are never kept
#   replaced      the pool is replaced after the probe answered and before the decisions: the first compile finds no
#                 worker of the pin, the build probes again, and keeps no entry of the old runtime
#   cached        a build after the pool was replaced, from an empty tree: the probe a former build sent is not used,
#                 so no module keeps an entry of the former pool's runtime
#   fallback      the service does not answer for B, whose entry of this machine's runtime holds: the fallback decides B
#                 again with this machine's runtime and keeps it
#   drift         the runtime files beneath a registered worker change: a probe that lands on it fails, and the build
#                 probes again; changed again under a compile, the compile is rejected by the refusal's record (no
#                 result cached or kept), the worker registers again, and the build re-pins and compiles the module on
#                 the new runtime
#   promotion     as `replaced`, where the replaced pool meets a promotion (of A, compiled on this machine): the
#                 promotion finds no worker of the pin, pins again and runs on the new runtime, and so does B
#   probe-wait    under the fallback `wait`, the first two probes find the service not answering: the build waits for
#                 the service and probes again, as for a request, and pins the third probe's runtime
#   exit78        a module whose own code exits with 78, the code of a refusal: an ordinary failure of the action, with
#                 no re-pin and no new registration of its worker
# Controls, each must make its row fail: RUNTIME_CONTROL=no-schedule (a service that schedules without the `runtime`
# property, two-runtimes), RUNTIME_CONTROL=no-check (workers without the per-compile check, drift),
# RUNTIME_CONTROL=trust-exit (workers that take an exit with 78 as a refusal, exit78), and the Lake mutants of the
# report (a probe the action cache answers, replaced and cached; the local runtime for a service compile, keep; the
# fallback compiling on the service decision, fallback; a promotion that does not pin again, promotion; a probe that
# the service did not answer failing the module, probe-wait).

source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteExec/usage-keep.sh
if [ "$UNAME" != Linux ]; then
  echo "SKIPPED: the runtime digest reads /proc/self/maps (Linux only)"
  exit 0
fi
: "${CASES=keep two-runtimes replaced cached fallback drift promotion probe-wait exit78}"
want() { case " $CASES " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
case "${RUNTIME_CONTROL:-}" in
  no-schedule) export FAKE_WORKER_NO_SCHEDULE=1 ;;
  no-check) export FAKE_WORKER_NO_CHECK=1 ;;
  trust-exit) export FAKE_WORKER_TRUST_EXIT=1 ;;
  '') ;;
  *) echo "UNKNOWN: RUNTIME_CONTROL=$RUNTIME_CONTROL"; exit 2 ;;
esac

SYSROOT=$LAKE_REMOTE_EXEC_SYSROOT
LIBM=$(ldd "$SYSROOT/bin/lean" | awk '$1 == "libm.so.6" {print $3}')
test_exp -f "$LIBM"
INPLACE="$HERE/../runtimeDigest/inplace.py"

# add_worker DIR: a worker at DIR whose runtime maps its own copy of the host's libm
add_worker() { mkdir -p "$1/lib"; cp "$LIBM" "$1/lib/libm.so.6"; }
# runtime_of DIR: the runtime a compile maps on the worker at DIR, as the worker measures it when it registers
runtime_of() { LD_LIBRARY_PATH="$1/lib:$SYSROOT/lib/lean" lean --runtime-digest; }
# trace_runtime STEM: the runtime the `.qtrace` of the module at STEM names
trace_runtime() { qtrace_dump "$1.qtrace" | sed -n 's/^runtimeDigest //p'; }
# probes LABEL: the runtime probes build LABEL sent
probes() {
  "$PYTHON" - "$W/$1.requests" <<'PY'
import json, sys
print(sum(1 for r in map(json.loads, open(sys.argv[1]))
          if r.get('method') == 'run' and r['params'].get('target') == 'lean-runtime-probe'))
PY
}
# registrations LABEL: the registrations of workers the fake made during build LABEL
registrations() {
  "$PYTHON" - "$W/$1.requests" <<'PY'
import json, sys
print(sum(1 for r in map(json.loads, open(sys.argv[1])) if r.get('answer') == 'register'))
PY
}
# runs_on LABEL WORKER RUNTIME: every module compile the fake ran in build LABEL required RUNTIME and ran on WORKER,
# which advertised RUNTIME; UNKNOWN when it ran none
runs_on() {
  "$PYTHON" - "$W/$1.requests" "$2" "$3" <<'PY'
import json, sys
log, worker, runtime = sys.argv[1:]
runs = [r for r in map(json.loads, open(log)) if r.get('answer') == 'run' and r['target'] != 'lean-runtime-probe']
if not runs: sys.exit(f'UNKNOWN: {log} names no module compile')
bad = [r for r in runs if (r['worker'], r['runtime'], r['required']) != (worker, runtime, runtime)]
if bad: sys.exit(f'FAILURE: compiles not on {worker} of {runtime}: {bad}')
PY
}
LOCAL_RUNTIME=$(LD_LIBRARY_PATH="$SYSROOT/lib/lean" lean --runtime-digest)

if want keep; then (
  export LAKE_CACHE_DIR="$W/keep-cache" FAKE_CAS="$W/keep-cas" FAKE_WORKERS="$W/keep-pool"
  add_worker "$FAKE_WORKERS/w1"
  R1=$(runtime_of "$FAKE_WORKERS/w1")
  test_exp "$R1" != "$LOCAL_RUNTIME"
  tree="$W/keep"
  make_chain "$tree"
  remote_build keep-seed "$tree" T.C
  test_exp "$(probes keep-seed)" = 1
  test_cmd runs_on keep-seed w1 "$R1"
  test_exp "$(trace_runtime "$tree/$OUT/B")" = "$R1"
  cp "$tree/$OUT/B.olean" "$W/keep-B.olean"
  unused_edit "$tree"
  remote_build keep-edit "$tree" -v T.C
  test_cmd usage_kept "$(decisions keep-edit)" T.B
  test_cmd cmp "$W/keep-B.olean" "$tree/$OUT/B.olean"
  test_cmd runs_on keep-edit w1 "$R1"
); fi

if want two-runtimes; then (
  export LAKE_CACHE_DIR="$W/two-cache" FAKE_CAS="$W/two-cas"
  add_worker "$W/two-workers/w1"
  add_worker "$W/two-workers/w2"
  R1=$(runtime_of "$W/two-workers/w1")
  R2=$(runtime_of "$W/two-workers/w2")
  test_exp "$R1" != "$R2"
  # A pool of w2 alone, then a pool of both, whose first worker is w1 (the workers are the same directories)
  mkdir -p "$W/two-pool-w2" "$W/two-pool-both"
  ln -s "$W/two-workers/w2" "$W/two-pool-w2/w2"
  ln -s "$W/two-workers/w1" "$W/two-pool-both/w1"
  ln -s "$W/two-workers/w2" "$W/two-pool-both/w2"
  tree="$W/two"
  make_chain "$tree"
  FAKE_WORKERS="$W/two-pool-w2" remote_build two-seed "$tree" T.C
  test_exp "$(trace_runtime "$tree/$OUT/B")" = "$R2"
  test_cmd usage_has_entry "$(usage_store)" T.B
  unused_edit "$tree"
  FAKE_WORKERS="$W/two-pool-both" remote_build two-both "$tree" -v T.C
  test_cmd runs_on two-both w1 "$R1"
  assert_no_keep two-both
  test_cmd usage_compiled "$(decisions two-both)" T.B no-entry
  test_exp "$(trace_runtime "$tree/$OUT/B")" = "$R1"
); fi

if want replaced; then (
  export LAKE_CACHE_DIR="$W/rep-cache" FAKE_CAS="$W/rep-cas" FAKE_WORKERS="$W/rep-pool"
  add_worker "$FAKE_WORKERS/w1"
  R1=$(runtime_of "$FAKE_WORKERS/w1")
  tree="$W/rep"
  make_chain "$tree"
  remote_build rep-seed "$tree" T.C
  test_exp "$(trace_runtime "$tree/$OUT/B")" = "$R1"
  unused_edit "$tree"
  barrier="$W/rep-probe"
  FAKE_ANSWER_BARRIER="$barrier" FAKE_ANSWER_BARRIER_TARGET=lean-runtime-probe LAKE_REMOTE_EXEC_FALLBACK=local \
    remote_build rep "$tree" -v T.C &
  pid=$!
  trap 'touch "$barrier.answer"; wait "$pid" || true' EXIT
  await_marker "$barrier.ran" "$pid"
  # The probe ran on w1 and has not answered: the pool is replaced by w3, of another runtime
  mv "$FAKE_WORKERS/w1" "$W/rep-gone-w1"
  add_worker "$FAKE_WORKERS/w3"
  R3=$(runtime_of "$FAKE_WORKERS/w3")
  test_exp "$R3" != "$R1"
  touch "$barrier.answer"
  wait "$pid"
  trap - EXIT
  test_exp "$(probes rep)" = 2
  assert_no_keep rep
  test_cmd usage_compiled "$(decisions rep)" T.B no-entry
  test_cmd usage_compiled "$(decisions rep)" T.C no-entry
  test_cmd runs_on rep w3 "$R3"
  for m in A B C; do test_exp "$(trace_runtime "$tree/$OUT/$m")" = "$R3"; done
); fi

if want cached; then (
  export LAKE_CACHE_DIR="$W/cached-cache" FAKE_CAS="$W/cached-cas" FAKE_WORKERS="$W/cached-pool"
  add_worker "$FAKE_WORKERS/w1"
  R1=$(runtime_of "$FAKE_WORKERS/w1")
  tree="$W/cached"
  make_chain "$tree"
  remote_build cached-seed "$tree" T.C
  test_exp "$(trace_runtime "$tree/$OUT/B")" = "$R1"
  mv "$FAKE_WORKERS/w1" "$W/cached-gone-w1"
  add_worker "$FAKE_WORKERS/w3"
  R3=$(runtime_of "$FAKE_WORKERS/w3")
  rm -rf "$tree/.lake/build"
  remote_build cached-empty "$tree" -v T.C
  test_exp "$(probes cached-empty)" = 1
  assert_no_keep cached-empty
  test_cmd usage_compiled "$(decisions cached-empty)" T.B no-entry
  test_cmd runs_on cached-empty w3 "$R3"
  for m in A B C; do test_exp "$(trace_runtime "$tree/$OUT/$m")" = "$R3"; done
); fi

if want fallback; then (
  export LAKE_CACHE_DIR="$W/fb-cache" FAKE_CAS="$W/fb-cas" FAKE_WORKERS="$W/fb-pool"
  add_worker "$FAKE_WORKERS/w1"
  R1=$(runtime_of "$FAKE_WORKERS/w1")
  tree="$W/fb"
  make_chain "$tree"
  build_at fb-local-seed "$tree" T.B
  test_exp "$(trace_runtime "$tree/$OUT/B")" = "$LOCAL_RUNTIME"
  cp "$tree/$OUT/B.olean" "$W/fb-B.olean"
  unused_edit "$tree"
  LAKE_REMOTE_EXEC_FALLBACK=local FAKE_UNAVAILABLE_TARGET=T.B remote_build fb "$tree" -v T.B
  test_cmd runs_on fb w1 "$R1"
  test_exp "$(trace_runtime "$tree/$OUT/A")" = "$R1"
  # B's decision under the pin found no entry; the fallback's under this machine's runtime keeps the local seed's
  test_cmd usage_kept "$(decisions fb)" T.B
  test_cmd usage_trace_kept "$tree/$OUT/B.trace"
  test_cmd cmp "$W/fb-B.olean" "$tree/$OUT/B.olean"
  test_exp "$(trace_runtime "$tree/$OUT/B")" = "$LOCAL_RUNTIME"
); fi

if want drift; then (
  export LAKE_CACHE_DIR="$W/drift-cache" FAKE_CAS="$W/drift-cas" FAKE_WORKERS="$W/drift-pool"
  lib="$FAKE_WORKERS/w1/lib/libm.so.6"
  add_worker "$FAKE_WORKERS/w1"
  R1=$(runtime_of "$FAKE_WORKERS/w1")
  tree="$W/drift"
  make_chain "$tree"
  remote_build drift-seed "$tree" T.B
  test_exp "$(cat "$FAKE_WORKERS/w1/advertised")" = "$R1"
  # Between builds: the worker's runtime changes beneath it, its advertisement does not
  "$PYTHON" "$INPLACE" "$lib"
  R1B=$(runtime_of "$FAKE_WORKERS/w1")
  test_exp "$R1B" != "$R1"
  test_exp "$(cat "$FAKE_WORKERS/w1/advertised")" = "$R1"
  unused_edit "$tree"
  remote_build drift-probe "$tree" -v T.B
  # The first probe measured R1B on a worker that advertised R1: it failed, the worker registered again, and the
  # second probe pinned R1B
  test_exp "$(probes drift-probe)" = 2
  test_exp "$(cat "$FAKE_WORKERS/w1/advertised")" = "$R1B"
  test_cmd runs_on drift-probe w1 "$R1B"
  test_exp "$(trace_runtime "$tree/$OUT/A")" = "$R1B"
  test_cmd usage_compiled "$(decisions drift-probe)" T.B no-entry
  # Under a compile: the runtime changes back after the probe pinned R1B and before A's compile runs
  printf '\ndef unused2 : Nat := 0\n' >> "$tree/T/A.lean"
  barrier="$W/drift-compile"
  FAKE_INPUT_BARRIER="$barrier" FAKE_INPUT_BARRIER_TARGET=T.A remote_build drift-compile "$tree" -v T.B &
  pid=$!
  trap 'touch "$barrier.go"; wait "$pid" || true' EXIT
  await_marker "$barrier.ready" "$pid"
  "$PYTHON" "$INPLACE" "$lib"
  test_exp "$(runtime_of "$FAKE_WORKERS/w1")" = "$R1"
  touch "$barrier.go"
  wait "$pid"
  trap - EXIT
  # A's compile on R1B was rejected: nothing of it is in the action cache, the worker registered again with R1, the
  # build probed again and compiled A on R1
  "$PYTHON" - "$W/drift-compile.requests.actions" "$FAKE_CAS" "$R1B" <<'PY'
import hashlib, json, os, sys
actions, cas, stale = sys.argv[1:]
rejected = [line for line in open(actions).read().splitlines()
            if f'--require-runtime={stale}' in json.loads(line)['argv'] and './T/A.lean' in json.loads(line)['argv']]
if not rejected: sys.exit(f'UNKNOWN: {actions} names no action of T.A that required {stale}')
cached = [l for l in rejected if os.path.exists(os.path.join(cas, 'ac', hashlib.sha256(l.encode()).hexdigest()))]
if cached: sys.exit(f'FAILURE: the action cache holds the result of a compile on the drifted runtime: {cached}')
PY
  test_exp "$(cat "$FAKE_WORKERS/w1/advertised")" = "$R1"
  test_exp "$(probes drift-compile)" = 2
  test_exp "$(trace_runtime "$tree/$OUT/A")" = "$R1"
  # B, decided under the new pin R1, keeps the seed's entry of R1
  test_cmd usage_kept "$(decisions drift-compile)" T.B
  test_exp "$(trace_runtime "$tree/$OUT/B")" = "$R1"
); fi

if want promotion; then (
  export LAKE_CACHE_DIR="$W/pro-cache" FAKE_CAS="$W/pro-cas" FAKE_WORKERS="$W/pro-pool"
  add_worker "$FAKE_WORKERS/w1"
  R1=$(runtime_of "$FAKE_WORKERS/w1")
  tree="$W/pro"
  make_chain "$tree"
  # A compiled on this machine, outside service mode: its outputs have no service record, so B's request promotes A
  build_at pro-local "$tree" T.A
  barrier="$W/pro-probe"
  FAKE_ANSWER_BARRIER="$barrier" FAKE_ANSWER_BARRIER_TARGET=lean-runtime-probe remote_build pro "$tree" -v T.B &
  pid=$!
  trap 'touch "$barrier.answer"; wait "$pid" || true' EXIT
  await_marker "$barrier.ran" "$pid"
  # The probe ran on w1 and has not answered: the pool is replaced by w3, of another runtime
  mv "$FAKE_WORKERS/w1" "$W/pro-gone-w1"
  add_worker "$FAKE_WORKERS/w3"
  R3=$(runtime_of "$FAKE_WORKERS/w3")
  test_exp "$R3" != "$R1"
  touch "$barrier.answer"
  wait "$pid"
  trap - EXIT
  # A's promotion found no worker of R1 and pinned again; B's request then took the new pin: one probe more, and both
  # ran on w3
  test_exp "$(probes pro)" = 2
  test_exp "$("$PYTHON" -c 'import json, sys
print(" ".join(sorted({r["target"] for r in map(json.loads, open(sys.argv[1])) if r.get("answer") == "run"
                       and r["target"] != "lean-runtime-probe"})))' "$W/pro.requests")" = "T.A T.B"
  test_cmd runs_on pro w3 "$R3"
  "$PYTHON" -c 'import json, sys; assert json.load(open(sys.argv[1])).get("remote"), "A has no service record"' \
    "$tree/$OUT/A.trace"
  test_exp "$(trace_runtime "$tree/$OUT/A")" = "$R3"
  test_exp "$(trace_runtime "$tree/$OUT/B")" = "$R3"
); fi

if want probe-wait; then (
  export LAKE_CACHE_DIR="$W/pw-cache" FAKE_CAS="$W/pw-cas" FAKE_WORKERS="$W/pw-pool"
  add_worker "$FAKE_WORKERS/w1"
  R1=$(runtime_of "$FAKE_WORKERS/w1")
  tree="$W/pw"
  make_chain "$tree"
  LAKE_REMOTE_EXEC_FALLBACK=wait FAKE_UNAVAILABLE_TIMES=lean-runtime-probe:2 remote_build pw "$tree" T.C
  # The first two probes found the service not answering: the build waited for it each time and probed again
  test_exp "$(probes pw)" = 3
  test_cmd runs_on pw w1 "$R1"
  for m in A B C; do test_exp "$(trace_runtime "$tree/$OUT/$m")" = "$R1"; done
); fi

if want exit78; then (
  export LAKE_CACHE_DIR="$W/x78-cache" FAKE_CAS="$W/x78-cas" FAKE_WORKERS="$W/x78-pool"
  add_worker "$FAKE_WORKERS/w1"
  R1=$(runtime_of "$FAKE_WORKERS/w1")
  tree="$W/x78"
  make_pkg "$tree"
  printf '/-! Exits with 78, the exit code of a refusal of `--require-runtime`, past the check. -/\n%s\n' \
    '#eval (IO.Process.exit 78 : IO Unit)' > "$tree/T/X.lean"
  remote_status 1 x78 "$tree" T.X
  # The action's own failure: the build pinned once, the worker registered once (when it first served), and its line
  # is the run's, with exit code 78
  test_exp "$(probes x78)" = 1
  test_exp "$(registrations x78)" = 1
  test_exp "$(cat "$FAKE_WORKERS/w1/advertised")" = "$R1"
  test_cmd runs_on x78 w1 "$R1"
  "$PYTHON" - "$W/x78.jsonl" <<'PY'
import json, sys
row, = (r for r in map(json.loads, open(sys.argv[1])) if (r['kind'], r['target']) == ('lean', 'T.X'))
assert (row['result'], row['exitCode']) == ('executed', 78), row
PY
); fi
