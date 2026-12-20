#!/usr/bin/env bash
# Build Job of the Lean fork's release integration (sjawhar/lean4 linux-2693/release-integration, local branch):
# r25.1 with the import-callback fix, the axiom backport, the Lake server-trace member and the remoteCachePush
# harness fix merged in. Every run downloads SOURCE_REVISION, builds it with the release preset and -DWFAIL=ON,
# checks `lean --githash` and uploads the stage 1 toolchain, then:
#   1. the Lake tests of TESTS_JSON, as ctest runs them (tests/CMakeLists.txt: `export ${TEST_VARS}; LAKE=lake
#      ./test.sh` in the test's directory), each from that directory as the build left it, TEST_PARALLEL at once;
#      entries of one directory run one after the other. Each entry: label, dir (under tests/lake/tests), env (extra
#      variables), expect (pass or fail). Log: test-<label>.log.
#   2. the harness cases of those logs (`=== NAME`, `FAILURE: NAME:`) into cases.txt, and CASE_EXPECT's verdicts
#      (NAME=pass|fail, space-separated; a case that did not run is MISSING, which fails both expectations)
#   3. CTEST_REGEX, if set: those CTests, verbose (ctest-regex.log)
#   4. FULL=1: Lean's full test suite (full-suite.log); it passes when the tests that fail are a subset of
#      FULL_ALLOWED (space-separated CTest names), and its count line is present
#   5. BATTERY=1: the usage cutoff's attack battery as lean-build-perf's gate 4c (pool/gates/battery.sh) runs it, in
#      that gate's form ROUTE_LAKE_STOCK=1: the toolchain under test is this build's stage 1, whose own Lake runs the
#      service ways, with the fake build service of this source (tests/lake/tests/remoteExec/fake_lean_remote.py).
#      The battery is lean-build-perf BATTERY_LBP_COMMIT's experiments/adv-battery, tools/, bin/ and pool/gates/battery*
#      (BATTERY_OBJECT), run unchanged; its record is battery/ (guard-tests.log, run-all.out, last/, observed-cut.txt,
#      observed-<ref>.diff, observed-changes.txt, summary.txt). It passes as gate 4c does: the OBSERVED lines are
#      identical to pool/gates/battery-ref/observed-r18.txt, no OBSERVED line is INVALID, and some attack ran.
# summary.txt has one line per step; the Job fails when any step's verdict is UNEXPECTED.
set -euo pipefail
# ctest's runs and every Lake test run with the cutoff setting each test's own entry gives, and none otherwise
unset LAKE_USAGE_CUTOFF
cd /scratch
export TMPDIR=/scratch/tmp HOME=/scratch/home
mkdir -p "$TMPDIR" "$HOME" /scratch/out /scratch/src
OUT=/scratch/out
finished=false
# CPU use for sizing: the cgroup's usage_usec every 10 s (cpu-samples.txt: epoch seconds, usage_usec); publish
# writes cpu-use.txt (mean and p95 CPUs over the 10 s intervals, from start to end)
( while :; do
    printf '%s %s\n' "$(date +%s)" "$(sed -n 's/^usage_usec //p' /sys/fs/cgroup/cpu.stat 2>/dev/null)"
    sleep 10
  done ) >> "$OUT/cpu-samples.txt" 2>/dev/null &
sampler=$!
publish() {
  rc=$?
  trap - EXIT
  kill "$sampler" 2>/dev/null || true
  if [ "$rc" -eq 0 ] && [ "$finished" != true ]; then rc=125; fi
  printf 'exit=%s\nsource=%s\nmode=%s\npod=%s\n' "$rc" "$SOURCE_REVISION" "$MODE" "$HOSTNAME" > "$OUT/result.txt"
  df -h /scratch > "$OUT/disk.txt" || true
  cat /sys/fs/cgroup/memory.peak > "$OUT/memory-peak.txt" 2>/dev/null || true
  python3 - "$OUT/cpu-samples.txt" > "$OUT/cpu-use.txt" 2>&1 <<'PY' || true
import sys
s = [tuple(map(int, l.split())) for l in open(sys.argv[1]) if len(l.split()) == 2]
r = sorted((u1 - u0) / 1e6 / (t1 - t0) for (t0, u0), (t1, u1) in zip(s, s[1:]) if t1 > t0)
if r:
    print(f'intervals {len(r)} mean_cpus {sum(r) / len(r):.2f} p95_cpus {r[min(len(r) - 1, int(0.95 * len(r)))]:.2f} '
          f'max_cpus {r[-1]:.2f}')
else:
    print('intervals 0: no CPU samples (UNKNOWN)')
PY
  tar -C "$OUT" -cf - . | zstd -q -T4 -3 -o /scratch/result.tar.zst
  python3 /scratch/gcs.py upload "$OUTPUT_ROOT/build/$HOSTNAME.tar.zst" /scratch/result.tar.zst || true
  exit "$rc"
}
trap publish EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
stamp() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$1" >> "$OUT/timeline.txt"; }
unexpected=0
# record STEP EXPECT EXIT [NOTE]: one summary line; EXPECT is pass (exit 0) or fail (exit not 0)
record() {
  local verdict=ok note=${4:-}
  if { [ "$2" = pass ] && [ "$3" -ne 0 ]; } || { [ "$2" = fail ] && [ "$3" -eq 0 ]; }; then
    verdict=UNEXPECTED
    unexpected=$((unexpected + 1))
  fi
  note=${note//$'\n'/ | }
  printf '%s exit=%s expect=%s verdict=%s%s\n' "$1" "$3" "$2" "$verdict" "${note:+ $note}" >> "$OUT/summary.txt"
  stamp "$1 exit=$3"
}
case "$MODE" in main|axioms|battery|archivebattery|archivetests|probe) ;; *) echo "unknown MODE '$MODE'" >&2; exit 2 ;; esac

# MODE probe: no build. For each published toolchain archive of PROBE_ARCHIVES (NAME=OBJECT#GENERATION#SHA256,
# space-separated), its lean's `--githash` and `System.Platform.target` (platform-target-NAME.txt, in brackets, so an
# empty target shows as `[]`). A target that is empty, or a probe that printed nothing, fails the step.
if [ "$MODE" = probe ]; then
  stamp probe
  printf 'def main : IO Unit := IO.println s!"[{System.Platform.target}]"\n' > /scratch/platform-target.lean
  for spec in $PROBE_ARCHIVES; do
    name=${spec%%=*} rest=${spec#*=}
    obj=${rest%%#*} rest=${rest#*#}
    gen=${rest%%#*} sha=${rest#*#}
    python3 /scratch/gcs.py download "$obj" "/scratch/$name.tar.zst" --generation "$gen"
    printf '%s  %s\n' "$sha" "/scratch/$name.tar.zst" | sha256sum --check > "$OUT/probe-$name.sha256-check.txt"
    mkdir -p "/scratch/tc-$name"
    zstd -dc "/scratch/$name.tar.zst" | tar -x -C "/scratch/tc-$name"
    rm -f "/scratch/$name.tar.zst"
    lean=$(find "/scratch/tc-$name" -path '*/bin/lean' -type f | sort | sed -n 1p)
    "$lean" --githash > "$OUT/githash-$name.txt" 2>&1 || true
    "$lean" --run /scratch/platform-target.lean > "$OUT/platform-target-$name.txt" 2>&1 || true
    rc=0
    grep -qE '^\[.+\]$' "$OUT/platform-target-$name.txt" || rc=1
    record "probe:$name" pass "$rc" "lean $lean githash $(cat "$OUT/githash-$name.txt") target $(cat "$OUT/platform-target-$name.txt")"
    rm -rf "/scratch/tc-$name"
  done
  stamp 'done'
  finished=true
  [ "$unexpected" -eq 0 ] || exit 1
  exit 0
fi

stamp start
python3 /scratch/gcs.py download "$SOURCE_OBJECT" /scratch/source.tar.zst --generation "$SOURCE_GENERATION"
printf '%s  %s\n' "$SOURCE_SHA256" /scratch/source.tar.zst | sha256sum --check
zstd -dc /scratch/source.tar.zst | tar -x -C /scratch/src
rm -f /scratch/source.tar.zst
cd /scratch/src
printf '%s\n' "$SOURCE_REVISION" > "$OUT/source-revision.txt"
test "$(git rev-parse HEAD)" = "$SOURCE_REVISION"
record source pass 0
if [ "$MODE" = archivebattery ] || [ "$MODE" = archivetests ]; then
  # No build: the toolchain under test is the published archive BATTERY_ARCHIVE (NAME=OBJECT#GENERATION#SHA256), whose
  # `lean --githash` must be ARCHIVE_GITHASH (default: SOURCE_REVISION). SOURCE_REVISION's tests/ run against it, and its
  # fake build service is the one the battery's service ways take.
  name=${BATTERY_ARCHIVE%%=*} rest=${BATTERY_ARCHIVE#*=}
  obj=${rest%%#*} rest=${rest#*#}
  gen=${rest%%#*} sha=${rest#*#}
  python3 /scratch/gcs.py download "$obj" "/scratch/$name.tar.zst" --generation "$gen"
  printf '%s  %s\n' "$sha" "/scratch/$name.tar.zst" | sha256sum --check > "$OUT/archive-sha256-check.txt"
  mkdir -p /scratch/tc-archive
  zstd -dc "/scratch/$name.tar.zst" | tar -x -C /scratch/tc-archive
  rm -f "/scratch/$name.tar.zst"
  TC=$(dirname "$(dirname "$(find /scratch/tc-archive -path '*/bin/lean' -type f | sort | sed -n 1p)")")
  BATTERY_TC=$TC
  "$TC/bin/lean" --githash | tee "$OUT/lean-githash.txt"
  rc=0
  test "$(cat "$OUT/lean-githash.txt")" = "${ARCHIVE_GITHASH:-$SOURCE_REVISION}" || rc=1
  record githash pass "$rc" "archive $name: $(cat "$OUT/lean-githash.txt")"
  [ "$rc" -eq 0 ] || exit 1
  printf 'def main : IO Unit := IO.println s!"[{System.Platform.target}]"\n' > /scratch/platform-target.lean
  "$TC/bin/lean" --run /scratch/platform-target.lean > "$OUT/platform-target.txt" 2>&1 || true
  record platform-target any 0 "$(cat "$OUT/platform-target.txt")"
  cp -a tests /scratch/tests.pristine
  # The tests' environment: the archive's tools first on PATH (a build's is tests/with_stage1_test_env.sh's)
  envline="export PATH='$TC/bin':\"\$PATH\""
  printf '%s\n' "$envline" > "$OUT/test-vars.txt"
else
export CCACHE_READONLY=1 CCACHE_TEMPDIR="$TMPDIR/ccache"
export OMP_THREAD_LIMIT="$BUILD_CPUS" LEAN_NUM_THREADS="$BUILD_CPUS"
mkdir -p "$CCACHE_TEMPDIR"
printf 'nproc=%s\n' "$(nproc)" > "$OUT/build-resources.txt"
cmake --version >> "$OUT/build-resources.txt"
bash --version | sed -n 1p >> "$OUT/build-resources.txt"
stamp configure
# PLATFORM_TARGET: the LLVM triple that System.Platform.target gives (a release build's, e.g.
# x86_64-unknown-linux-gnu); unset, CMake asks the C compiler, and this image's gcc gives none (empty)
cmake --preset release -DUSE_LAKE_CACHE=OFF -DWFAIL=ON ${PLATFORM_TARGET:+-DLEAN_PLATFORM_TARGET=$PLATFORM_TARGET} \
  > "$OUT/configure.log" 2>&1
rc=0
make -j"$(nproc)" -C build/release > "$OUT/build.log" 2>&1 || rc=$?
record build pass "$rc"
[ "$rc" -eq 0 ] || { tail -n 120 "$OUT/build.log" > "$OUT/build-tail.txt"; exit "$rc"; }
TC=/scratch/src/build/release/stage1
"$TC/bin/lean" --githash | tee "$OUT/lean-githash.txt"
rc=0
test "$(cat "$OUT/lean-githash.txt")" = "$SOURCE_REVISION" || rc=1
record githash pass "$rc" "$(cat "$OUT/lean-githash.txt")"
[ "$rc" -eq 0 ] || exit 1
"$TC/bin/lake" --version | tee "$OUT/lake-version.txt"
printf 'def main : IO Unit := IO.println s!"[{System.Platform.target}]"\n' > /scratch/platform-target.lean
"$TC/bin/lean" --run /scratch/platform-target.lean > "$OUT/platform-target.txt" 2>&1 || true
record platform-target any 0 "$(cat "$OUT/platform-target.txt")"
archive="/scratch/toolchain-$SOURCE_REVISION.tar.zst"
tar -C "$TC" -cf - . | zstd -q -T8 -3 -o "$archive"
sha256sum "$archive" | tee "$OUT/toolchain.sha256"
rc=0
python3 /scratch/gcs.py upload "$OUTPUT_ROOT/toolchains/$HOSTNAME.tar.zst" "$archive" > "$OUT/toolchain-receipt.json" || rc=$?
record toolchain-upload pass "$rc"
rm -f "$archive"

# tests/ as the build left it (stage 1's configure writes tests/with_stage1_*_env.sh)
cp -a tests /scratch/tests.pristine
# The environment ctest gives a test: the `export ${TEST_VARS}` line of the env script stage 1's configure wrote
envline=$(grep -m1 '^export ' tests/with_stage1_test_env.sh)
printf '%s\n' "$envline" > "$OUT/test-vars.txt"
fi

# 1. The Lake tests of TESTS_JSON
if [ -n "${TESTS_JSON:-}" ]; then
  stamp lake-tests
  printf '%s\n' "$TESTS_JSON" > "$OUT/tests.json"
  mkdir -p /scratch/runners
  # One runner script per entry, and one line per directory naming its entries in order (groups.txt)
  python3 - "$TESTS_JSON" /scratch/runners "$envline" <<'PY'
import json, shlex, sys, collections
tests, runners, envline = json.loads(sys.argv[1]), sys.argv[2], sys.argv[3]
groups = collections.OrderedDict()
labels = set()
for t in tests:
    label, d = t['label'], t['dir']
    assert label not in labels and '/' not in label and ' ' not in label, label
    labels.add(label)
    exports = ''.join(f'export {k}={shlex.quote(v)}\n' for k, v in t.get('env', {}).items())
    # kind "elab": DIR is a file of tests/elab, run by its run_test.sh as tests/with_env.sh.in runs it (no ctest), with
    # the test variables a build's configure sets, so that an archive Job can run one
    if t.get('kind') == 'elab':
        body = (f'cd /scratch/src/tests/elab\n{envline}\n{exports}'
                'export STAGE=1 SRC_DIR=/scratch/src/src TEST_DIR=/scratch/src/tests SCRIPT_DIR=/scratch/src/script\n'
                f'exec timeout 7200 bash -c \'source "$TEST_DIR/util.sh"; source ./run_test.sh "$1"\' _ {shlex.quote(d)}\n')
    else:
        body = f'cd /scratch/src/tests/lake/tests/{d}\n{envline}\n{exports}LAKE=lake exec timeout 7200 ./test.sh\n'
    with open(f'{runners}/{label}.sh', 'w') as f:
        f.write(f'#!/usr/bin/env bash\nset -eu\n{body}')
    with open(f'{runners}/{label}.meta', 'w') as f:
        f.write(f"{d}\t{t.get('expect', 'pass')}\n")
    groups.setdefault(d, []).append(label)
with open(f'{runners}/groups.txt', 'w') as f:
    for d, ls in groups.items():
        f.write(' '.join(ls) + '\n')
PY
  # run_group LABEL...: each entry from its directory as the build left it, one after the other
  run_group() {
    local label d rc
    for label in "$@"; do
      d=$(cut -f1 "/scratch/runners/$label.meta")
      rm -rf "/scratch/src/tests/lake/tests/$d"
      cp -a "/scratch/tests.pristine/lake/tests/$d" "/scratch/src/tests/lake/tests/$d"
      printf '%s start %s\n' "$(date -u +%FT%TZ)" "$label" >> "$OUT/test-times.txt"
      rc=0
      bash "/scratch/runners/$label.sh" > "$OUT/test-$label.log" 2>&1 || rc=$?
      printf '%s\n' "$rc" > "$OUT/test-$label.rc"
      printf '%s end %s exit=%s\n' "$(date -u +%FT%TZ)" "$label" "$rc" >> "$OUT/test-times.txt"
    done
  }
  export -f run_group
  export OUT
  xargs -P "${TEST_PARALLEL:-8}" -L 1 bash -c 'run_group "$@"' _ < /scratch/runners/groups.txt || true
  cp /scratch/runners/*.sh /scratch/runners/groups.txt "$OUT/" 2>/dev/null || true
  for meta in /scratch/runners/*.meta; do
    label=$(basename "$meta" .meta)
    expect=$(cut -f2 "$meta")
    rc=$(cat "$OUT/test-$label.rc" 2>/dev/null || echo 99)
    record "lake:$label" "$expect" "$rc" "$(grep -E '^FAILURE: cases' "$OUT/test-$label.log" | tail -1 || true)"
  done
  # 2. The harness cases of every log, and CASE_EXPECT's verdicts
  python3 - "$OUT" "${CASE_EXPECT:-}" <<'PY' > "$OUT/case-verdicts.txt"
import glob, os, re, sys
out, expect = sys.argv[1], sys.argv[2]
cases = {}
for log in sorted(glob.glob(os.path.join(out, 'test-*.log'))):
    label = os.path.basename(log)[5:-4]
    for line in open(log, errors='replace'):
        m = re.match(r'^=== (\S+)$', line)
        if m:
            cases.setdefault((label, m.group(1)), 'PASS')
        m = re.match(r'^FAILURE: (\S+): ', line)
        if m and m.group(1) != 'cases':
            cases[(label, m.group(1))] = 'FAIL'
with open(os.path.join(out, 'cases.txt'), 'w') as f:
    for (label, name), v in sorted(cases.items()):
        f.write(f'{label} {name} {v}\n')
for item in expect.split():
    name, want = item.split('=')
    got = [v for (label, n), v in cases.items() if n == name]
    if not got:
        print(f'{name} expect={want} got=MISSING exit=99')
    else:
        v = 'FAIL' if 'FAIL' in got else 'PASS'
        print(f'{name} expect={want} got={v} exit={0 if v == "PASS" else 1}')
PY
  while read -r name want got ex; do
    if [ "$got" = got=MISSING ]; then
      record "case:$name" pass 1 "MISSING (${want})"
    else
      record "case:$name" "${want#expect=}" "${ex#exit=}" "${got#got=}"
    fi
  done < "$OUT/case-verdicts.txt"
fi

fresh_tests() {
  rm -rf /scratch/src/tests
  cp -a /scratch/tests.pristine /scratch/src/tests
}

# 3. CTEST_REGEX, verbose
if [ -n "${CTEST_REGEX:-}" ]; then
  stamp ctest-regex
  fresh_tests
  printf '%s\n' "$CTEST_REGEX" > "$OUT/ctest-regex.txt"
  rc=0
  ctest --test-dir build/release/stage1 --show-only=json-v1 -R "$CTEST_REGEX" > "$OUT/ctest-regex-selected.json" || rc=$?
  n=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["tests"]))' "$OUT/ctest-regex-selected.json" || echo 0)
  [ "$n" -gt 0 ] || rc=1
  record ctest-regex-selection pass "$rc" "selected=$n"
  rc=0
  ctest --test-dir build/release/stage1 -V -j "$((BUILD_CPUS - 4))" -R "$CTEST_REGEX" > "$OUT/ctest-regex.log" 2>&1 || rc=$?
  cp build/release/stage1/Testing/Temporary/LastTestsFailed.log "$OUT/ctest-regex.failed.txt" 2>/dev/null || true
  record ctest-regex pass "$rc" "$(grep -E 'tests passed, [0-9]+ tests failed out of' "$OUT/ctest-regex.log" | tail -1 || true)"
fi

# 4. Lean's full test suite
if [ "${FULL:-}" = 1 ]; then
  stamp full-suite
  fresh_tests
  rc=0
  rm -f build/release/stage1/Testing/Temporary/LastTestsFailed.log
  ctest --test-dir build/release/stage1 --output-on-failure -j "$((BUILD_CPUS - 4))" > "$OUT/full-suite.log" 2>&1 || rc=$?
  cp build/release/stage1/Testing/Temporary/LastTestsFailed.log "$OUT/full-suite.failed.txt" 2>/dev/null || : > "$OUT/full-suite.failed.txt"
  count=$(grep -E 'tests passed, [0-9]+ tests failed out of [0-9]+' "$OUT/full-suite.log" | tail -1 || true)
  record full-suite-ctest any "$rc" "$count"
  # Judged against FULL_ALLOWED: every failed test must be allowed, and the count line must be there
  verdict=0
  [ -n "$count" ] || verdict=1
  unallowed=$(cut -d: -f2- "$OUT/full-suite.failed.txt" | while read -r t; do
    case " ${FULL_ALLOWED:-} " in *" $t "*) ;; *) printf '%s ' "$t" ;; esac
  done)
  [ -z "$unallowed" ] || verdict=1
  record full-suite pass "$verdict" "$count; failed: $(cut -d: -f2- "$OUT/full-suite.failed.txt" | tr '\n' ' ')${unallowed:+; NOT ALLOWED: $unallowed}"
fi

# 5. The attack battery, as gate 4c (pool/gates/battery.sh, lines 89-266 at BATTERY_LBP_COMMIT) runs it
if [ "${BATTERY:-}" = 1 ]; then
  stamp battery
  fresh_tests
  B=$OUT/battery
  mkdir -p "$B" /scratch/lbp /scratch/battery-tmp /scratch/battery-home /scratch/battery-fake
  python3 /scratch/gcs.py download "$BATTERY_OBJECT" /scratch/lbp.tar.zst --generation "$BATTERY_GENERATION"
  printf '%s  %s\n' "$BATTERY_SHA256" /scratch/lbp.tar.zst | sha256sum --check
  zstd -dc /scratch/lbp.tar.zst | tar -x -C /scratch/lbp
  printf 'lean-build-perf %s\n' "$BATTERY_LBP_COMMIT" > "$B/battery-source.txt"
  for t in jq python3 timeout awk; do printf '%s %s\n' "$t" "$(command -v "$t" || echo MISSING)"; done >> "$B/battery-source.txt"
  rc=0
  for t in jq python3 timeout awk; do command -v "$t" > /dev/null || rc=1; done
  record battery-tools pass "$rc" "$(tr '\n' ' ' < "$B/battery-source.txt")"
  rc=0
  python3 /scratch/lbp/pool/gates/battery/test-guard.py > "$B/guard-tests.log" 2>&1 || rc=$?
  record battery-guard-tests pass "$rc"
  # The fake build service of this source, that file alone with its mode (the gate's src_fake). Evidence runs only:
  # BATTERY_NO_SERVICE=1 runs no service way (ADV_SERVICE_FAKE empty, as lib.sh documents, the gate's `route Lake:
  # none`); BATTERY_ATTACKS runs those attacks alone; BATTERY_EXTRA_ENV (K=V ...) adds Lake variables, such as
  # LAKE_USAGE_CUTOFF_TRACE=1; BATTERY_KEEP_LOGS=1 keeps every way's build logs in diag/.
  fake=/scratch/battery-fake/fake_lean_remote.py
  cp -p /scratch/tests.pristine/lake/tests/remoteExec/fake_lean_remote.py "$fake"
  TCB=${BATTERY_TC:-/scratch/src/build/release/stage1}
  printf 'route_lake=stock\nsrc_commit=%s\nstock_sha256=%s\nstock_version=%s\nfake_service=%s\nfake_service_sha256=%s\nservice_ways=service servicex\n' \
    "$SOURCE_REVISION" "$(sha256sum "$TCB/bin/lake" | cut -d' ' -f1)" "$("$TCB/bin/lake" --version | sed -n 1p)" "$fake" \
    "$(sha256sum "$fake" | cut -d' ' -f1)" > "$B/route-lake.txt"
  if [ "${BATTERY_NO_SERVICE:-}" = 1 ]; then
    fake=''
    printf 'route_lake=none\nservice_ways=none\n' > "$B/route-lake.txt"
  fi
  W=/scratch/adv-battery
  cp -a /scratch/lbp/experiments/adv-battery "$W"
  rm -rf "$W"/a*/runs "$W"/a*/last.txt
  # BATTERY_TRACE_WRAP=1 (evidence runs only): the battery runs every lake with a clean environment (lib.sh's `lk`,
  # `env -i`), so the toolchain it gets is a copy of TCB's tree of links whose bin/lake sets LAKE_USAGE_CUTOFF_TRACE=1
  # and runs TCB's lake, which then prints each module's cutoff decision and its reason
  TCRUN=$TCB
  if [ "${BATTERY_TRACE_WRAP:-}" = 1 ]; then
    TCRUN=/scratch/tc-traced
    mkdir -p "$TCRUN/bin"
    for e in "$TCB"/*; do [ "$(basename "$e")" = bin ] || ln -s "$e" "$TCRUN/$(basename "$e")"; done
    for e in "$TCB"/bin/*; do [ "$(basename "$e")" = lake ] || ln -s "$e" "$TCRUN/bin/$(basename "$e")"; done
    printf '#!/bin/sh\nLAKE_USAGE_CUTOFF_TRACE=1 exec %s "$@"\n' "$TCB/bin/lake" > "$TCRUN/bin/lake"
    chmod +x "$TCRUN/bin/lake"
  fi
  benv=(TC="$TCRUN" TMPDIR=/scratch/battery-tmp HOME=/scratch/battery-home ADV_LOCKED=1 ADV_LBP=/scratch/lbp
    ADV_SERVICE_FAKE="$fake")
  read -ra extra <<< "${BATTERY_EXTRA_ENV:-}"
  read -ra sel <<< "${BATTERY_ATTACKS:-}"
  printf 'attacks=%s\nextra_env=%s\nno_service=%s\n' "${BATTERY_ATTACKS:-all}" "${BATTERY_EXTRA_ENV:-}" \
    "${BATTERY_NO_SERVICE:-}" > "$B/evidence-options.txt"
  rc=0
  (cd "$W" && env "${benv[@]}" ${extra[@]+"${extra[@]}"} bash "$W/run-all.sh" ${sel[@]+"${sel[@]}"}) \
    > "$B/run-all.out" 2>&1 || rc=$?
  record battery-run-all any "$rc"
  mkdir -p "$B/last"
  for d in "$W"/a*/; do n=$(basename "$d"); [ ! -f "$d/last.txt" ] || cp "$d/last.txt" "$B/last/$n.txt"; done
  # Diagnostics only (no part of the pass rule): each run's remote/forge.py output and the remote readers' build logs,
  # and with BATTERY_KEEP_LOGS=1 every way's build log
  mkdir -p "$B/diag"
  for d in "$W"/a*/runs/*/; do
    a=$(basename "$(dirname "$(dirname "$d")")")
    for f in "$d"remoteforge/forge-*.txt "$d"rprobe/build-*.log "$d"remote/build-*.log "$d"remotew/build-*.log; do
      [ -f "$f" ] || continue
      cp "$f" "$B/diag/$a.$(basename "$(dirname "$f")").$(basename "$f")"
    done
    if [ "${BATTERY_KEEP_LOGS:-}" = 1 ]; then
      for f in "$d"*/build-*.log; do
        [ -f "$f" ] || continue
        cp "$f" "$B/diag/$a.$(basename "$(dirname "$f")").$(basename "$f")"
      done
    fi
  done
  ref=/scratch/lbp/pool/gates/battery-ref
  invalid=$(grep -c '^OBSERVED: INVALID' "$B/run-all.out" || true)
  defects=$(grep -c '^OBSERVED: DEFECT' "$B/run-all.out" || true)
  attacks=$(grep -c '^== ' "$B/run-all.out" || true)
  grep -E '^(== |OBSERVED)' "$B/run-all.out" > "$B/observed-cut.txt" || true
  same18=no
  for p in r18 r17 r16 r13 r14 r15; do
    if cmp -s "$ref/observed-$p.txt" "$B/observed-cut.txt"; then
      [ "$p" != r18 ] || same18=yes
    else
      diff "$ref/observed-$p.txt" "$B/observed-cut.txt" > "$B/observed-$p.diff" || true
    fi
  done
  # observed-changes.txt: each attack whose OBSERVED line is not r18's, as the gate writes it
  # shellcheck source=/dev/null
  . /scratch/lbp/pool/gates/battery/observed.sh
  declare -A r18obs cutobs
  order=()
  while IFS=$'\t' read -r a o; do r18obs[$a]=$o; order+=("$a"); done < <(observed "$ref/observed-r18.txt")
  while IFS=$'\t' read -r a o; do
    cutobs[$a]=$o
    [ -n "${r18obs[$a]+set}" ] || order+=("$a")
  done < <(observed "$B/observed-cut.txt")
  changes=0
  : > "$B/observed-changes.txt"
  for a in ${order[@]+"${order[@]}"}; do
    # An evidence run of some attacks compares those alone
    if [ -n "${BATTERY_ATTACKS:-}" ]; then case " $BATTERY_ATTACKS " in *" $a "*) ;; *) continue ;; esac; fi
    [ "${r18obs[$a]-none}" != "${cutobs[$a]-none}" ] || continue
    changes=$((changes + 1))
    {
      printf '== %s\nr18: %s\nnow: %s\n' "$a" "${r18obs[$a]-none}" "${cutobs[$a]-none}"
      if [ -f "$B/last/$a.txt" ]; then
        grep -E 'kernel re-check' "$B/last/$a.txt" | grep -v '^OBSERVED: ' || true
      else
        echo "(no last/$a.txt)"
      fi
    } >> "$B/observed-changes.txt"
  done
  verdict=1
  if [ "$same18" = yes ] && [ "$invalid" = 0 ] && [ "$attacks" -gt 0 ]; then verdict=0; fi
  {
    echo "battery (gate 4c form ROUTE_LAKE_STOCK=1), source $SOURCE_REVISION, lean-build-perf $BATTERY_LBP_COMMIT"
    echo "attacks $attacks, DEFECT lines $defects, INVALID lines $invalid, OBSERVED identical to r18's: $same18"
    echo "observed changes: $changes attacks (observed-changes.txt)"
    if [ "$verdict" = 0 ]; then echo "gate-4c PASS"; else echo "gate-4c FAIL"; fi
  } > "$B/summary.txt"
  if [ -n "${BATTERY_ATTACKS:-}" ]; then
    record battery-evidence any "$verdict" "attacks=$attacks invalid=$invalid defects=$defects changes-vs-r18=$changes: $(grep -E '^OBSERVED' "$B/run-all.out" | tr '\n' ' ')"
  else
    record battery pass "$verdict" "attacks=$attacks invalid=$invalid defects=$defects same-as-r18=$same18 changes=$changes"
  fi
fi

stamp 'done'
finished=true
[ "$unexpected" -eq 0 ] || exit 1
exit 0
