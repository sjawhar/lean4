#!/usr/bin/env bash
# Module timing Job (LINUX-2693, the cost of the release integration's recording readers): on the F0 slice of
# theorem-labs/machcsl-riscv a821da12, each arm (U: the base's toolchain, B: the head's) builds the closure of $ROOT
# cold with the experiment harness's run_form.sh (setup deps cold, the usage cutoff off), keeping its tree; then $ROOT
# alone is elaborated and compiled again by `lake env lean`, RUNS times per arm, interleaved U1 B1 U2 B2 ..., on this one
# node. Each timing is one line of $OUT/timing.txt: `arm run wall_s user_s sys_s maxrss_kb exit`.
set -euo pipefail
cd /scratch
export TMPDIR=/scratch/tmp HOME=/scratch/home
mkdir -p "$TMPDIR" "$HOME" /scratch/out
OUT=/scratch/out
finished=false
publish() {
  rc=$?
  trap - EXIT
  if [ "$rc" -eq 0 ] && [ "$finished" != true ]; then rc=125; fi
  printf 'exit=%s\nmode=%s\npod=%s\n' "$rc" "$MODE" "$HOSTNAME" > "$OUT/result.txt"
  df -h /scratch > "$OUT/disk.txt" || true
  cat /sys/fs/cgroup/memory.peak > "$OUT/memory-peak.txt" 2>/dev/null || true
  tar -C "$OUT" -cf - . | zstd -q -T4 -3 -o /scratch/result.tar.zst
  python3 /scratch/gcs.py upload "$OUTPUT_ROOT/build/$HOSTNAME.tar.zst" /scratch/result.tar.zst || true
  exit "$rc"
}
trap publish EXIT
trap 'exit 143' TERM
stamp() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$1" >> "$OUT/timeline.txt"; }
fetch() {   # fetch OBJECT@GENERATION FILE
  python3 /scratch/gcs.py download "${1%@*}" "$2" --generation "${1##*@}" > /dev/null
}
stamp start
mkdir -p /scratch/in
fetch "$SLICE_HARNESS" /scratch/in/harness.tar.gz
fetch "$SLICE_EDITS" /scratch/in/edits.tar.gz
fetch "$SLICE_TREE" /scratch/in/tree.tar.gz
fetch "$TC_U" /scratch/in/tc-U.tar.zst
fetch "$TC_B" /scratch/in/tc-B.tar.zst
stamp inputs
# run_form.sh unpacks SRC into its tree directory as it is; this tarball holds the tree under one top directory
mkdir -p /scratch/srctree
tar -xzf /scratch/in/tree.tar.gz -C /scratch/srctree
top=$(ls /scratch/srctree)
test "$(printf '%s\n' "$top" | wc -l)" = 1 && test -x "/scratch/srctree/$top/tools/clang/install.sh"
tar -czf /scratch/in/tree-flat.tar.gz -C "/scratch/srctree/$top" .
rm -rf /scratch/srctree /scratch/in/tree.tar.gz
sha256sum /scratch/in/* > "$OUT/inputs.sha256"
arms=${ARMS:-U B}
failed=0
for arm in $arms; do
  W=/scratch/w$arm
  mkdir -p "$W/in" "$W/harness"
  tar -xzf /scratch/in/harness.tar.gz -C "$W/harness" --strip-components=1
  sed -i "s|/work|$W|g" "$W/harness/run_form.sh" "$W/harness/edit_runs.py"
  tar -xzf /scratch/in/edits.tar.gz -C "$W/in"
  tc=/scratch/in/tc-$arm.tar.zst
  form=T0$arm
  stamp "$form start"
  rc=0
  env FORM="$form" ROOT="$ROOT" SRC=/scratch/in/tree-flat.tar.gz CONVERT=none TC_FILE="$tc" \
    TC_SHA256="$(sha256sum "$tc" | cut -c1-64)" TC_NAME="$TC_NAME" USAGE_CUTOFF=false \
    LAKE_LOG_LEVEL="${LAKE_LOG_LEVEL:-info}" bash "$W/harness/run_form.sh" setup deps cold > "$OUT/$form.run.log" 2>&1 || rc=$?
  cp -r "$W/out/$form" "$OUT/$form" || true
  printf '%s exit=%s\n' "$form" "$rc" >> "$OUT/summary.txt"
  [ "$rc" -eq 0 ] || failed=$((failed + 1))
  stamp "$form done exit=$rc"
done
[ "$failed" -eq 0 ] || exit 1
# the file of $ROOT in the tree (each arm's tree is the same source)
file=$(cd /scratch/wU/tree && python3 - "$ROOT" <<'PY'
import os, sys
rel = sys.argv[1].replace('.', '/') + '.lean'
for dp, dns, fs in os.walk('.'):
    dns[:] = [d for d in dns if d not in ('.lake', '.git')]
    p = os.path.join(dp, rel)
    if os.path.isfile(p):
        print(os.path.normpath(p))
        break
PY
)
test -n "$file" || { echo "no file for $ROOT" >> "$OUT/summary.txt"; exit 1; }
printf 'file %s\n' "$file" >> "$OUT/summary.txt"
runs=${RUNS:-3}
for run in $(seq 1 "$runs"); do
  for arm in $arms; do
    W=/scratch/w$arm
    stamp "time $arm$run start"
    rc=0
    python3 - "$W" "$file" "$arm" "$run" "$OUT" <<'PY' || rc=$?
import os, resource, subprocess, sys, time
W, file, arm, run, out = sys.argv[1:]
env = dict(os.environ, ELAN_HOME=f'{W}/tools/elan', PATH=f'{W}/tools/elan/bin:' + os.environ['PATH'])
r0, t0 = resource.getrusage(resource.RUSAGE_CHILDREN), time.monotonic()
with open(f'{out}/time-{arm}{run}.log', 'w') as log:
    rc = subprocess.call(['lake', 'env', 'lean', file, '-o', f'/scratch/tmp/out-{arm}.olean', '-i',
                          f'/scratch/tmp/out-{arm}.ilean'], cwd=f'{W}/tree', env=env, stdout=log, stderr=subprocess.STDOUT)
wall, r1 = time.monotonic() - t0, resource.getrusage(resource.RUSAGE_CHILDREN)
with open(f'{out}/timing.txt', 'a') as f:
    f.write(f'{arm} {run} {wall:.2f} {r1.ru_utime - r0.ru_utime:.2f} {r1.ru_stime - r0.ru_stime:.2f} {r1.ru_maxrss} {rc}\n')
sys.exit(rc)
PY
    [ "$rc" -eq 0 ] || failed=$((failed + 1))
    stamp "time $arm$run done exit=$rc"
  done
done
finished=true
[ "$failed" -eq 0 ]
