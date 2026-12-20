#!/usr/bin/env bash
# c-main Job (LINUX-2693 verification v28, c-main): at a landed main commit of theorem-labs/machcsl-riscv (SLICE_TREE, a
# tarball with one top directory), each arm of ARMS (U: the base's toolchain, B: the head's) builds $ROOT
# (Linux.UnitTest.Status) with the usage cutoff on, from a cold tree (the experiment harness's run_form.sh: setup deps
# cold); lists every module of the build whose usage record names a reader past the seal or is incomplete (marks.txt);
# edits only the docstring of the relative non-vacuity lemma EDIT_FILE so that it no longer names its line (EDIT_OLD ->
# EDIT_NEW) and builds again with the cutoff on (edit.log, $ROOT's verdict line); rebuilds $ROOT alone with the cutoff
# off from its removed outputs (scratch.log), so that its messages are a fresh compile's; compares the ALLOW-LIST-ERROR
# lines of the two (allow.txt); undoes the edit, builds, makes the control edit CTL_FILE (CTL_OLD -> CTL_NEW) to a
# docstring $ROOT does not read, and builds (control.log). Results: $OUT/<arm>/.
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
mkdir -p /scratch/srctree
tar -xzf /scratch/in/tree.tar.gz -C /scratch/srctree
top=$(ls /scratch/srctree)
test "$(printf '%s\n' "$top" | wc -l)" = 1 && test -x "/scratch/srctree/$top/tools/clang/install.sh"
tar -czf /scratch/in/tree-flat.tar.gz -C "/scratch/srctree/$top" .
rm -rf /scratch/srctree /scratch/in/tree.tar.gz
sha256sum /scratch/in/* > "$OUT/inputs.sha256"
arms=${ARMS:-U B}
failed=0
# replace FILE OLD NEW: OLD occurs once in FILE, and becomes NEW
replace() {
  python3 - "$1" "$2" "$3" <<'PY'
import sys
p, old, new = sys.argv[1:]
t = open(p).read()
if t.count(old) != 1:
    sys.exit(f'{p}: {t.count(old)} occurrences of the edit text')
open(p, 'w').write(t.replace(old, new))
PY
}
# allow LOGDIR TRACE NAME: the ALLOW-LIST-ERROR lines of the messages in TRACE (a module's saved build log), sorted
allow() {
  python3 - "$2" > "$1/$3" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
log = d.get('log', [])
msgs = [e.get('message', '') if isinstance(e, dict) else str(e) for e in log]
lines = sorted({l.strip() for m in msgs for l in m.splitlines() if 'ALLOW-LIST-ERROR' in l})
print('\n'.join(lines))
PY
}
# marks DIR: every usage record under DIR's build directories that names a reader past the seal, or is incomplete
marks() {
  python3 - "$1" <<'PY'
import json, os, sys
root = sys.argv[1]
packs = fields = 0
for dp, dns, fs in os.walk(root):
    for f in fs:
        if not f.endswith('.usepack'):
            continue
        data = open(os.path.join(dp, f), 'rb').read()
        header, _, rest = data.partition(b'\n')
        off = 0
        for w in header.split()[2:]:
            tag, _, v = w.decode().partition('=')
            n = v.split(':')[0]
            if n == '-':
                continue
            n = int(n)
            if tag == 'u':
                packs += 1
                u = json.loads(rest[off:off + n])
                if 'sealedReads' in u:
                    fields += 1
                    sr, comp = u['sealedReads'], u.get('sealedReadsComplete', True)
                    if sr or not comp:
                        names = ['.'.join(str(c) for c in x) for x in sr]
                        print(f"MARK {os.path.relpath(os.path.join(dp, f), root)} complete={comp} readers={names}")
            off += n
print(f'packs {packs} with sealedReads {fields}')
PY
}
for arm in $arms; do
  W=/scratch/w$arm
  O=$OUT/$arm
  mkdir -p "$W/in" "$W/harness" "$O"
  tar -xzf /scratch/in/harness.tar.gz -C "$W/harness" --strip-components=1
  sed -i "s|/work|$W|g" "$W/harness/run_form.sh" "$W/harness/edit_runs.py"
  tar -xzf /scratch/in/edits.tar.gz -C "$W/in"
  tc=/scratch/in/tc-$arm.tar.zst
  form=C0$arm
  stamp "$arm cold start"
  rc=0
  env FORM="$form" ROOT="$ROOT" SRC=/scratch/in/tree-flat.tar.gz CONVERT=none TC_FILE="$tc" \
    TC_SHA256="$(sha256sum "$tc" | cut -c1-64)" TC_NAME="$TC_NAME" USAGE_CUTOFF=true LAKE_USAGE_CUTOFF_TRACE=1 \
    LAKE_LOG_LEVEL="${LAKE_LOG_LEVEL:-info}" bash "$W/harness/run_form.sh" setup deps cold > "$O/cold.run.log" 2>&1 || rc=$?
  cp -r "$W/out/$form" "$O/cold" || true
  printf '%s cold exit=%s\n' "$arm" "$rc" >> "$OUT/summary.txt"
  stamp "$arm cold done exit=$rc"
  [ "$rc" -eq 0 ] || { failed=$((failed + 1)); continue; }
  T=$W/tree
  lk() { (cd "$T" && export ELAN_HOME="$W/tools/elan" PATH="$W/tools/elan/bin:$PATH" && lake build -v "$@" "+$ROOT"); }
  trace=$T/.lake/build/lib/lean/${ROOT//.//}.trace
  marks "$T" > "$O/marks.txt" 2>&1 || true
  allow "$O" "$trace" allow-cold.txt || true
  # the edit: the relative lemma's docstring no longer names its line
  replace "$T/$EDIT_FILE" "$EDIT_OLD" "$EDIT_NEW" > "$O/edit-apply.txt" 2>&1 || { failed=$((failed + 1)); continue; }
  stamp "$arm edit build"
  rc=0; LAKE_USAGE_CUTOFF=true LAKE_USAGE_CUTOFF_TRACE=1 lk > "$O/edit.log" 2>&1 || rc=$?
  printf '%s edit exit=%s\n' "$arm" "$rc" >> "$OUT/summary.txt"
  grep -E "usage cutoff: decision $ROOT: |(Built|Replayed|Reused) $ROOT\b" "$O/edit.log" > "$O/edit-verdict.txt" || true
  allow "$O" "$trace" allow-edit.txt || true
  marks "$T" > "$O/marks-edit.txt" 2>&1 || true
  # the same messages from a compile of $ROOT with the cutoff off: its outputs removed, so that it compiles again
  stamp "$arm scratch build"
  find "$T/.lake/build" -path "*/${ROOT//.//}.*" -print > "$O/scratch-removed.txt" || true
  find "$T/.lake/build" -path "*/${ROOT//.//}.*" -exec rm -f {} + || true
  rc=0; LAKE_USAGE_CUTOFF=false lk > "$O/scratch.log" 2>&1 || rc=$?
  printf '%s scratch exit=%s\n' "$arm" "$rc" >> "$OUT/summary.txt"
  grep -E "(Built|Replayed|Reused) $ROOT\b" "$O/scratch.log" > "$O/scratch-verdict.txt" || true
  allow "$O" "$trace" allow-scratch.txt || true
  if cmp -s "$O/allow-edit.txt" "$O/allow-scratch.txt"; then echo "$arm allow-list-error lines: same as a fresh compile" >> "$OUT/summary.txt"
  else echo "$arm allow-list-error lines: DIFFER from a fresh compile" >> "$OUT/summary.txt"; fi
  # undo the edit and build; then the control edit, a docstring $ROOT does not read
  replace "$T/$EDIT_FILE" "$EDIT_NEW" "$EDIT_OLD" > /dev/null 2>&1 || { failed=$((failed + 1)); continue; }
  rc=0; LAKE_USAGE_CUTOFF=true LAKE_USAGE_CUTOFF_TRACE=1 lk > "$O/undo.log" 2>&1 || rc=$?
  printf '%s undo exit=%s\n' "$arm" "$rc" >> "$OUT/summary.txt"
  replace "$T/$CTL_FILE" "$CTL_OLD" "$CTL_NEW" > "$O/control-apply.txt" 2>&1 || { failed=$((failed + 1)); continue; }
  stamp "$arm control build"
  rc=0; LAKE_USAGE_CUTOFF=true LAKE_USAGE_CUTOFF_TRACE=1 lk > "$O/control.log" 2>&1 || rc=$?
  printf '%s control exit=%s\n' "$arm" "$rc" >> "$OUT/summary.txt"
  grep -E "usage cutoff: decision $ROOT: |(Built|Replayed|Reused) $ROOT\b" "$O/control.log" > "$O/control-verdict.txt" || true
  stamp "$arm done"
done
finished=true
[ "$failed" -eq 0 ]
