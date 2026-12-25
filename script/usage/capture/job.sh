#!/usr/bin/env bash
# The capture Job of script/usage/capture (README.md): builds a machcsl-riscv CI run's base and head commits cold with
# one toolchain, then the head again when inputs.json asks for the A/A build, each at one absolute path, and uploads
# each build's records, outputs and log as the build ends, then truth.tsv and summary.json. It reads only the objects
# inputs.json names, each at its generation.
set -uo pipefail
S=/scratch
OUT=$S/out
TREE=$S/capture/tree
mkdir -p "$OUT" "$S/tmp" "$S/home" "$S/in"
export TMPDIR=$S/tmp
exec > >(tee -a "$OUT/log.txt") 2>&1

stamp() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$OUT/timeline.txt"; }
input() {  # KEY...: the value at that path of inputs.json (a list or an object as JSON)
  python3 -c 'import json, sys
v = json.load(open("/scratch/inputs.json"))
for k in sys.argv[1:]:
    v = v[int(k)] if isinstance(v, list) else v[k]
print(v if isinstance(v, str) else json.dumps(v))' "$@"
}
quote() { python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"; }
token() {
  curl -fsS -H 'Metadata-Flavor: Google' \
    http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["access_token"])'
}
get() {  # OBJECT GENERATION DEST
  printf 'Authorization: Bearer %s\n' "$(token)" | curl -fsS --retry 5 -H @- -o "$3" \
    "https://storage.googleapis.com/storage/v1/b/theorem-build-io/o/$(quote "$1")?alt=media&generation=$2"
}
put() {  # FILE OBJECT: a streamed upload (curl -T reads the file as it sends it)
  printf 'Authorization: Bearer %s\n' "$(token)" | curl -fsS --retry 5 -H @- -X POST -T "$1" \
    -H 'Content-Type: application/octet-stream' \
    "https://storage.googleapis.com/upload/storage/v1/b/theorem-build-io/o?uploadType=media&name=$(quote "$2")" \
    > /dev/null
}
PREFIX=$(input output_prefix)
failed=0
publish() {  # DIR: every file of OUT/DIR to PREFIX/DIR (OUT's own files for .)
  local f rc=0 at=$PREFIX
  [ "$1" = . ] || at=$PREFIX/$1
  for f in "$OUT/$1"/*; do
    [ -f "$f" ] || continue
    put "$f" "$at/$(basename "$f")" || { rc=$?; echo "upload of $f failed (exit $rc)"; }
  done
  return "$rc"
}
trap 'stamp "exit"; publish . || true' EXIT
stamp start
python3 -c 'import json, os
cpu = "UNKNOWN"
for line in open("/proc/cpuinfo"):
    if line.startswith("model name"):
        cpu = line.split(":", 1)[1].strip()
        break
mem = next(int(l.split()[1]) for l in open("/proc/meminfo") if l.startswith("MemTotal:"))
print(json.dumps({"node": os.environ.get("NODE_NAME", "UNKNOWN"), "cpu_model": cpu, "nproc": os.cpu_count(),
                  "mem_gib": round(mem / (1 << 20))}))' > "$OUT/machine.json"
cat "$OUT/machine.json"

# The toolchain: an install tree, bin/lean at its top or one directory down, or a fast-loop tree's stage 1
get "$(input toolchain object)" "$(input toolchain generation)" "$S/in/toolchain.tar.zst" || exit 2
echo "$(input toolchain sha256)  $S/in/toolchain.tar.zst" | sha256sum --check --strict || exit 2
mkdir -p "$S/tc"
zstd -dc -q "$S/in/toolchain.tar.zst" | tar -x -C "$S/tc" || exit 2
rm -f "$S/in/toolchain.tar.zst"
TC=
for c in "$S/tc" "$S"/tc/* "$S"/tc/*/build/release/stage1; do
  [ -x "$c/bin/lean" ] && [ -x "$c/bin/lake" ] && { TC=$c; break; }
done
[ -n "$TC" ] || { echo "the toolchain holds no bin/lean and bin/lake"; exit 2; }
"$TC/bin/lean" --githash > "$OUT/lean-githash.txt" && "$TC/bin/lake" --version > "$OUT/lake-version.txt" || exit 2
stamp "toolchain $(cat "$OUT/lean-githash.txt") at $TC"

# --profile MODULE: the toolchain's lean becomes a wrapper that runs the module's compile, Lake's own command, with
# Lean's profiler on and keeps its output and time under $S/profile; it also writes each compile's lean process time
# (seconds, exit code, source) to lean-times.txt, so that Lake's module times show how much lies outside lean. Each
# build moves the files into its directory, and a terminated build uploads them with its partial log.
PROFILE_SRC=$(input profile | python3 -c 'import sys; m = sys.stdin.read().strip()
print("" if m in ("", "None", "null") else m.replace(".", "/") + ".lean")')
if [ -n "$PROFILE_SRC" ]; then
  mv "$TC/bin/lean" "$TC/bin/lean.real" || exit 2
  cat > "$TC/bin/lean" <<EOF || exit 2
#!/usr/bin/env bash
src=
for a in "\$@"; do case \$a in *.lean) src=\$a ;; esac; done
[ -n "\$src" ] || exec "\$0.real" "\$@"
mkdir -p $S/profile
start=\$(date +%s%N)
case \$src in
  $PROFILE_SRC | */$PROFILE_SRC)
    "\$0.real" -Dprofiler=true -Dprofiler.threshold=1000 "\$@" > >(tee -a $S/profile/profile-stdout.txt) \\
      2> >(tee -a $S/profile/profile-stderr.txt >&2)
    rc=\$? ;;
  *) "\$0.real" "\$@"; rc=\$? ;;
esac
ms=\$(( (\$(date +%s%N) - start) / 1000000 ))
secs=\$(printf '%d.%03d' \$((ms / 1000)) \$((ms % 1000)))
printf '%s\t%s\t%s\n' "\$secs" "\$rc" "\$src" >> $S/profile/lean-times.txt
case \$src in $PROFILE_SRC | */$PROFILE_SRC) echo "\$* exit \$rc, \$secs s" >> $S/profile/profile-time.txt ;; esac
exit \$rc
EOF
  chmod +x "$TC/bin/lean"
  stamp "profile: $PROFILE_SRC compiles with -Dprofiler=true -Dprofiler.threshold=1000 (perf: $(command -v perf || echo none))"
fi

# The sources: `git archive` trees as tar.zst, of the size Cloud Storage holds for their generation (zstd's frame
# checksums then check the bytes as they unpack; a composite object has no MD5)
for side in base head; do
  get "$(input sources "$side" object)" "$(input sources "$side" generation)" "$S/in/$side.tar.zst" || exit 2
  got=$(stat -c %s "$S/in/$side.tar.zst")
  [ "$got" = "$(input sources "$side" size)" ] || { echo "$side source: $got bytes, not $(input sources "$side" size)"; exit 2; }
done
# The compatibility overlay's diffs (README.md, "The compatibility overlay"), and the patches: each checked by SHA-256
noverlay=$(input overlay commits | python3 -c 'import json, sys; print(len(json.load(sys.stdin)))')
for i in $(seq 0 $((noverlay - 1))); do
  get "$(input overlay commits "$i" object)" "$(input overlay commits "$i" generation)" "$S/in/overlay-$i.diff" || exit 2
  echo "$(input overlay commits "$i" sha256)  $S/in/overlay-$i.diff" | sha256sum --check --strict || exit 2
done
npatches=$(input patches | python3 -c 'import json, sys; print(len(json.load(sys.stdin)))')
for i in $(seq 0 $((npatches - 1))); do
  get "$(input patches "$i" object)" "$(input patches "$i" generation)" "$S/in/patch-$i.diff" || exit 2
  echo "$(input patches "$i" sha256)  $S/in/patch-$i.diff" | sha256sum --check --strict || exit 2
done
# The KernelFacts packages (kernel_facts.py): one per side whose inputs name one, checked by SHA-256
for side in base head; do
  [ "$(input kernel_facts | python3 -c 'import json, sys; print(sys.argv[1] in json.load(sys.stdin))' "$side")" = True ] ||
    continue
  get "$(input kernel_facts "$side" object)" "$(input kernel_facts "$side" generation)" "$S/in/kernel-facts-$side.tar" ||
    exit 2
  echo "$(input kernel_facts "$side" sha256)  $S/in/kernel-facts-$side.tar" | sha256sum --check --strict || exit 2
done
stamp inputs

read -r -a TARGETS <<< "$(input targets | python3 -c 'import json, sys; print(" ".join(json.load(sys.stdin)))')"
read -r -a EXTS <<< "$(input exts | python3 -c 'import json, sys; print(" ".join(json.load(sys.stdin)))')"
mapfile -t BUILD_ENV < <(input build_env | python3 -c 'import json, sys
for k, v in sorted(json.load(sys.stdin).items()):
    print(f"{k}={v}")')
# The environment of every build: the toolchain first on PATH, and Lake's artifact cache, remote caches, remote
# execution and the build service off (the LINUX-4034 chain harness's cache-off idiom: LB_BENCHMARK=1 lets
# tools/lb.sh honour LAKE_ARTIFACT_CACHE=false), so that every module of a build is compiled in it. LAKE_CACHE_DIR is a
# new empty directory per build: the usage store (`usage/v1`) is written there, and no build reads another's entries.
# Variables that would choose another toolchain, cache or record are cleared.
CLEARED=(ELAN ELAN_HOME ELAN_TOOLCHAIN LAKE LAKE_HOME LEAN LEAN_GITHASH LEAN_PATH LEAN_SRC_PATH LEAN_NUM_THREADS
  LAKE_CONFIG LAKE_CACHE_TOKEN_CMD LAKE_USAGE_DECISIONS LAKE_USAGE_KEYS_OFF LAKE_USAGE_CUTOFF_KEEP LEAN_CC
  BUILD_REMOTE_CONFIG_DIR MACHCSL_BUILD_SERVICE LAKE_REMOTE_CACHE LAKE_REMOTE_EXEC MACHCSL_KERNEL_FACTS_OFFLINE)
# Lake's pool is sized by the pod's CPU limit (tools/lb.sh's LB_JOBS), not by the node's CPUs, which nproc shows: each
# `lean` maps its imports' .olean files, so one process per node CPU can pass the pod's memory limit.
JOBS=$(input size cpu)
CACHE=
DECISIONS=
KF_OFFLINE=
benv() {  # CMD...: CMD in the build environment
  env "${CLEARED[@]/#/-u}" HOME="$S/home" PATH="$TC/bin:$PATH" LEAN_SYSROOT="$TC" LB_BENCHMARK=1 \
    LAKE_ARTIFACT_CACHE=false MACHCSL_LAKE_REMOTE=off LAKE_CACHE_DIR="$CACHE" BUILD_SLOT_PRIO=p1 LB_JOBS="$JOBS" \
    ${DECISIONS:+LAKE_USAGE_DECISIONS="$DECISIONS"} ${LEAN_CC:+LEAN_CC="$LEAN_CC"} \
    ${KF_OFFLINE:+MACHCSL_KERNEL_FACTS_OFFLINE=1} "${BUILD_ENV[@]}" "$@"
}

# The overlay, applied to TREE before Lake reads it: the tree must pin the Batteries commit the overlay vendors; then
# each commit in order, a patch by `git apply`, the rewrite of machcsl's own sources by overlay.py, whose record
# (overlay-rewrite.json) names each site it rewrote and each it cannot place. OVERLAY_STATUS says why it stopped.
OVERLAY_STATUS=
apply_overlay() {  # DIR: the phase's output directory
  local dir=$1 i sha pin want
  pin=$(python3 -c 'import json, sys
print(" ".join(p.get("rev") or p.get("type", "?") for p in json.load(open(sys.argv[1]))["packages"] if p["name"] == "batteries"))' \
    "$TREE/lake-manifest.json" 2> /dev/null) || pin=
  echo "${pin:-UNKNOWN}" > "$dir/batteries-pin.txt"
  want=$(input overlay batteries_rev)
  [ "$pin" = "$want" ] ||
    { OVERLAY_STATUS="UNKNOWN: the tree pins Batteries ${pin:-UNKNOWN}, the overlay vendors $want"; return 2; }
  for i in $(seq 0 $((noverlay - 1))); do
    sha=$(input overlay commits "$i" sha)
    if [ "$(input overlay commits "$i" mode)" = rewrite ]; then
      python3 "$S/overlay.py" rewrite "$TREE" "$S/in/overlay-$i.diff" "$dir/overlay-rewrite.json" > "$dir/overlay-$i.log" 2>&1
      case $? in
        0) ;;
        1) OVERLAY_STATUS="unplaced: the rewrite of ${sha:0:12} cannot place a site of the tree"; return 2 ;;
        *) OVERLAY_STATUS="UNKNOWN: the rewrite of ${sha:0:12} failed"; return 2 ;;
      esac
    else
      (cd "$TREE" && export GIT_CEILING_DIRECTORIES=$S && git apply --check "$S/in/overlay-$i.diff" &&
        git apply "$S/in/overlay-$i.diff") > "$dir/overlay-$i.log" 2>&1 ||
        { OVERLAY_STATUS="UNKNOWN: the overlay's commit ${sha:0:12} does not apply"; return 2; }
    fi
  done
  OVERLAY_STATUS=ok
}

result() {  # DIR NAME SIDE CODE START: the phase's result.json, with what it holds of a build that did not run
  python3 - "$@" "$(date -u +%FT%TZ)" "$OVERLAY_STATUS" <<'PY'
import collections, json, os, sys
d, name, side, code, start, end, overlay_status = sys.argv[1:]
inputs = json.load(open('/scratch/inputs.json'))


def read(f, key=None):
    if not os.path.exists(f'{d}/{f}'):
        return 'UNKNOWN: not built'
    v = json.load(open(f'{d}/{f}'))
    return v[key] if key else v


outputs = read('outputs.json')
overlay = {'identity': inputs['overlay']['identity'], 'status': overlay_status,
           'batteries_pin': open(f'{d}/batteries-pin.txt').read().strip() if os.path.exists(f'{d}/batteries-pin.txt')
           else 'UNKNOWN', 'rewritten': 'UNKNOWN: no rewrite record', 'unplaced': []}
if os.path.exists(f'{d}/overlay-rewrite.json'):
    rec = json.load(open(f'{d}/overlay-rewrite.json'))
    overlay.update(rewritten=rec['rewritten'], unplaced=[u['at'] for u in rec['unplaced']],
                   sites=dict(collections.Counter(s['status'] for s in rec['sites'])))
peak = 'UNKNOWN: no /sys/fs/cgroup/memory.peak'
if os.path.exists('/sys/fs/cgroup/memory.peak'):
    peak = int(open('/sys/fs/cgroup/memory.peak').read())
json.dump({'phase': name, 'commit': inputs[side], 'targets': inputs['targets'], 'exit_code': int(code),
           'status': 'ok' if code == '0' else 'failed', 'start': start, 'end': end,
           'modules_with_outputs': len(outputs['modules']) if isinstance(outputs, dict) else outputs,
           'source_manifest': read('manifest.json'), 'pod_memory_peak_bytes': peak, 'overlay': overlay,
           'records': read('records-count.json', f'{d}/records.tar.zst'), 'store': read('store-count.json'),
           'decisions': read('decisions-count.json'),
           'replay': {s: json.load(open(f'{d}/replay-{s}.json')) for s in ('identities', 'decide')
                      if os.path.exists(f'{d}/replay-{s}.json')}},
          open(f'{d}/result.json', 'w'), indent=1, sort_keys=True)
PY
}

# The pod's CPU time so far in microseconds (cgroup v2 cpu.stat): lean, Lake, the C compiler and this script together.
# A build's cpu-usec.txt is the difference over its build; empty when the cgroup file is missing.
CPU0=
cpu_usec() { awk '$1 == "usage_usec" {print $2}' /sys/fs/cgroup/cpu.stat 2> /dev/null; }

running() {  # the lean processes running longer than 5 min, longest first: elapsed seconds and the source they compile
  python3 - <<'PY'
import os
hz = os.sysconf('SC_CLK_TCK')
up = float(open('/proc/uptime').read().split()[0])
rows = []
for p in os.listdir('/proc'):
    if not p.isdigit():
        continue
    try:
        args = open(f'/proc/{p}/cmdline', 'rb').read().split(b'\0')
        start = int(open(f'/proc/{p}/stat').read().rsplit(')', 1)[1].split()[19]) / hz
    except OSError:
        continue
    if not args or os.path.basename(args[0].decode(errors='replace')) != 'lean':
        continue
    srcs = [a.decode(errors='replace') for a in args if a.endswith(b'.lean')]
    if srcs and up - start > 300:
        rows.append((int(up - start), srcs[-1]))
for secs, src in sorted(rows, reverse=True)[:12]:
    print(f'  running {secs}s {src}')
PY
}

partial() {  # NAME DIR: on SIGTERM (the deadline, or a delete), the build log's tail, the modules it built with their
  # times, and the running processes
  stamp "$1: terminated; uploading the partial log"
  mkdir -p "$2/partial"
  [ -f "$2/build.log" ] && tail -n 400 "$2/build.log" > "$2/partial/build-tail.log"
  [ -f "$2/build.log" ] && timeout 20 grep -aoE 'Built [^ ]+ \([^)]*\)' "$2/build.log" > "$2/partial/built.txt"
  running > "$2/partial/running.txt" 2>&1
  date -u +%FT%TZ > "$2/partial/terminated-at.txt"
  [ -n "$CPU0" ] && echo $(($(cpu_usec) - CPU0)) > "$2/partial/cpu-usec.txt"
  [ -d "$S/profile" ] && cp "$S/profile"/* "$2/partial/"
  publish "$1/partial"
  exit 143
}

replay_step() {  # DIR STEP CMD...: CMD in the tree's build environment; DIR/replay-STEP.json holds its status, exit code
  # and last lines, and a decisions file a failed `decide` left is set aside as replay-decisions.failed.jsonl
  local dir=$1 step=$2 rc=0
  shift 2
  stamp "$(basename "$dir"): replay $step"
  (cd "$TREE" && benv "$@") > "$dir/replay-$step.log" 2>&1 || rc=$?
  if [ "$rc" != 0 ] && [ "$step" = decide ] && [ -f "$dir/replay-decisions.jsonl" ]; then
    mv "$dir/replay-decisions.jsonl" "$dir/replay-decisions.failed.jsonl"
  fi
  python3 - "$dir/replay-$step.json" "$step" "$rc" "$dir/replay-$step.log" <<'PY'
import json, sys
out, step, rc, log = sys.argv[1:]
tail = open(log, errors='replace').read().splitlines()[-20:]
status = 'ok' if rc == '0' else f'UNKNOWN: lake usage replay {step} exited {rc}'
json.dump({'step': step, 'status': status, 'exit': int(rc), 'tail': tail}, open(out, 'w'), indent=1)
PY
  stamp "$(basename "$dir"): replay $step exit $rc"
}
replay_not_run() {  # DIR STEP WHY: DIR/replay-STEP.json for a step that did not run
  python3 -c 'import json, sys
json.dump({"step": sys.argv[2], "status": "UNKNOWN: not run: " + sys.argv[3], "exit": None, "tail": []},
          open(sys.argv[1], "w"), indent=1)' "$1/replay-$2.json" "$2" "$3"
}

phase() {  # NAME SIDE: one cold build of the side's commit in TREE, then its outputs, records and log
  local name=$1 side=$2 dir=$OUT/$1 code start found
  mkdir -p "$dir"
  start=$(date -u +%FT%TZ)
  stamp "$name: start"
  CACHE=$S/lake-cache/$name DECISIONS=
  rm -rf "$TREE" "$CACHE" && mkdir -p "$TREE" "$CACHE" && zstd -dc -q "$S/in/$side.tar.zst" | tar -x -C "$TREE" ||
    { echo "$name: cannot extract the $side source"; return 2; }
  python3 "$S/truth.py" manifest "$TREE" > "$dir/manifest.json" || return 2
  # machcsl's gen_KernelFacts builds online through the build service, which this Job's account cannot reach: with a
  # package of the side's kernel-input digest it installs that package instead (MACHCSL_KERNEL_FACTS_OFFLINE=1, whose
  # installer checks every file against the package's SHA256.json)
  KF_OFFLINE=
  if [ -f "$S/in/kernel-facts-$side.tar" ]; then
    found=$(python3 -IB "$S/kernel_facts.py" digest "$TREE") &&
      [ "$found" = "$(input kernel_facts "$side" digest)" ] ||
      { echo "$name: the tree's kernel-input digest is ${found:-UNKNOWN}, not the package's $(input kernel_facts "$side" digest)"; return 2; }
    tar -x -C "$TREE" -f "$S/in/kernel-facts-$side.tar" || { echo "$name: cannot extract the KernelFacts package"; return 2; }
    KF_OFFLINE=1
    stamp "$name: KernelFacts package of digest $found installed"
  fi
  OVERLAY_STATUS=
  apply_overlay "$dir"
  code=$?
  cat "$dir"/overlay-*.log 2> /dev/null
  stamp "$name: overlay $(input overlay identity): $OVERLAY_STATUS"
  if [ "$code" -ne 0 ]; then
    result "$dir" "$name" "$side" "$code" "$start"
    publish "$name" || failed=1
    rm -rf "$TREE" "$CACHE"
    return "$code"
  fi
  # tools/lb.sh puts these first on its PATH: the lean and lake it runs must still be the toolchain's
  found=$(cd "$TREE" && benv bash -c 'PATH="$HOME/.elan/bin:/theorem/llvm-bin:$PATH"; command -v lean; command -v lake')
  [ "$found" = "$TC/bin/lean"$'\n'"$TC/bin/lake" ] || { echo "$name: tools/lb.sh would run $found"; return 2; }
  LEAN_CC=
  if [ -f "$TREE/tools/clang/install.sh" ]; then
    LEAN_CC=$(cd "$TREE" && benv bash tools/clang/install.sh "$S/clang/$(sha256sum < tools/clang/pin.sh | cut -c1-16)" |
      tail -n 1) && [ -x "$LEAN_CC" ] || { echo "$name: tools/clang/install.sh failed"; return 2; }
  fi
  if [ "$npatches" -gt 0 ]; then
    # Lake fetches the dependencies (into .lake/packages) when it loads the workspace
    (cd "$TREE" && benv lake env true) > "$dir/deps.log" 2>&1 || { echo "$name: Lake did not fetch the dependencies"; return 2; }
    for i in $(seq 0 $((npatches - 1))); do
      (cd "$TREE/$(input patches "$i" dir)" && export GIT_CEILING_DIRECTORIES=$S &&
        git apply --check "$S/in/patch-$i.diff" && git apply "$S/in/patch-$i.diff") ||
        { echo "$name: patch $i does not apply in $(input patches "$i" dir)"; return 2; }
    done
    stamp "$name: $npatches patch(es) applied"
  fi
  stamp "$name: build of ${TARGETS[*]} (LEAN_CC=${LEAN_CC:-none}, ${BUILD_ENV[*]})"
  CPU0=$(cpu_usec)
  (cd "$TREE" && DECISIONS=$dir/decisions.jsonl benv bash tools/lb.sh "${TARGETS[@]}" -v) > "$dir/build.log" 2>&1 &
  local pid=$! tick=0
  trap 'partial "$name" "$dir"' TERM
  # the pod's log shows the build's progress (Lake's last [done/total]) every 2 min, and each lean process running for
  # more than 5 min: the build log itself goes up at the end, or its tail when the pod is terminated
  while kill -0 "$pid" 2> /dev/null; do
    sleep 1
    tick=$((tick + 1))
    if [ $((tick % 120)) -eq 0 ]; then
      echo "$(date -u +%FT%TZ) $name: $(tail -c 65536 "$dir/build.log" | grep -aoE '\[[0-9]+/[0-9]+\]' | tail -n 1)"
      running
    fi
  done
  trap - TERM
  wait "$pid"
  code=$?
  stamp "$name: build exit $code"
  [ -n "$CPU0" ] && echo $(($(cpu_usec) - CPU0)) > "$dir/cpu-usec.txt"
  CPU0=
  [ -f "$TREE/.lake/module-times.tsv" ] && cp "$TREE/.lake/module-times.tsv" "$dir/module-times.tsv"
  [ -d "$S/profile" ] && mv "$S/profile"/* "$dir/" && rmdir "$S/profile"
  python3 "$S/truth.py" outputs "$TREE" "$dir/outputs.json"
  python3 "$S/truth.py" records "$TREE" "$dir/records.tar.zst" "${EXTS[@]}" > "$dir/records-packed.json"
  python3 "$S/truth.py" count --json "$dir/records.tar.zst" > "$dir/records-count.json"
  python3 "$S/truth.py" store "$CACHE/usage/v1" "$dir/store.tar.zst" > "$dir/store-count.json"
  python3 "$S/truth.py" decisions "$dir/decisions.jsonl" > "$dir/decisions-count.json"
  [ -f "$dir/decisions.jsonl" ] && zstd -q -T0 --rm -f "$dir/decisions.jsonl"
  # the replay's capture side (script/usage/replay/README.md), while the tree is on disk: each built module's compile
  # identity, and for the head each built module decided as `lake build` decides it, against the base build's store as
  # store.tar.zst holds it. A step that fails does not fail the capture: replay_step records it, and the summary counts
  # it UNKNOWN, so that the replay scores no capture whose decisions are missing.
  if [ "$code" != 0 ]; then
    replay_not_run "$dir" identities "the build exited $code"
    [ "$name" = head ] && replay_not_run "$dir" decide "the build exited $code"
  else
    replay_step "$dir" identities lake usage replay identities --out "$dir/identities.jsonl"
    if [ "$name" = head ]; then
      if [ ! -f "$OUT/base/store.tar.zst" ] || [ ! -f "$OUT/base/identities.jsonl" ]; then
        replay_not_run "$dir" decide "no base store or base identities"
      else
        rm -rf "$S/base-store" && mkdir -p "$S/base-store" &&
          zstd -dc -q "$OUT/base/store.tar.zst" | tar -x -C "$S/base-store"
        mapfile -t extra < <(python3 -c 'import json
[print(a) for a in json.load(open("/scratch/inputs.json")).get("replay_decide_args", [])]')
        replay_step "$dir" decide lake usage replay decide --base-store "$S/base-store" \
          --base-identities "$OUT/base/identities.jsonl" --plant all --causes --commands ${extra[@]+"${extra[@]}"} \
          --out "$dir/replay-decisions.jsonl"
        [ -f "$dir/replay-decisions.jsonl" ] && zstd -q -T0 --rm -f "$dir/replay-decisions.jsonl"
      fi
    fi
  fi
  tail -n 200 "$dir/build.log" > "$dir/build-tail.log"
  zstd -q -T0 --rm -f "$dir/build.log"
  result "$dir" "$name" "$side" "$code" "$start"
  publish "$name" || failed=1
  stamp "$name: published"
  rm -rf "$TREE" "$CACHE"
  return "$code"
}

read -r -a WANTED <<< "$(input phases | python3 -c 'import json, sys; print(" ".join(json.load(sys.stdin)))')"
phases=()
for p in base head; do [[ " ${WANTED[*]} " == *" $p "* ]] && phases+=("$p:$p"); done
[ "$(input aa)" = true ] && phases+=(head-aa:head)
for p in "${phases[@]}"; do
  phase "${p%%:*}" "${p#*:}" || { failed=1; echo "${p%%:*}: failed"; }
done

aa_args=()
[ -f "$OUT/head-aa/outputs.json" ] && aa_args=(--aa "$OUT/head-aa/outputs.json")
rec_args=()
for p in "${phases[@]}"; do rec_args+=(--records "${p%%:*}=$OUT/${p%%:*}/records.tar.zst"); done
# the truth compares base and head: a capture of one side has none, nor one whose base or head the overlay stopped
if [ -f "$OUT/base/outputs.json" ] && [ -f "$OUT/head/outputs.json" ]; then
  python3 "$S/truth.py" truth --base "$OUT/base/outputs.json" --head "$OUT/head/outputs.json" "${aa_args[@]}" \
    "${rec_args[@]}" --tsv "$OUT/truth.tsv" --summary "$OUT/truth-summary.json" || failed=1
fi
python3 - "$OUT" <<'PY' || failed=1
import json, os, sys
out = sys.argv[1]
inputs = json.load(open('/scratch/inputs.json'))
summary = {'inputs': inputs, 'machine': json.load(open(f'{out}/machine.json')),
           'lean_githash': open(f'{out}/lean-githash.txt').read().strip(),
           'lake_version': open(f'{out}/lake-version.txt').read().strip(), 'phases': {}}
for p in ('base', 'head', 'head-aa'):
    if os.path.exists(f'{out}/{p}/result.json'):
        summary['phases'][p] = json.load(open(f'{out}/{p}/result.json'))
summary['truth'] = (json.load(open(f'{out}/truth-summary.json')) if os.path.exists(f'{out}/truth-summary.json')
                    else 'none: a capture of ' + ', '.join(inputs['phases']) if inputs['phases'] != ['base', 'head']
                    else 'UNKNOWN: no truth, the base or the head was not built')
unknown = [p for p, r in summary['phases'].items() if isinstance(r['records'], str)]
failed = [p for p, r in summary['phases'].items() if r['status'] != 'ok']
# every module of a capture's build must be a fresh compile: a keep makes its outputs no truth
kept = [p for p, r in summary['phases'].items() if isinstance(r['decisions'], dict) and r['decisions']['keep']]
# the overlay's sites per phase: how many lines its rewrite rewrote, and each site it could not place
summary['overlay'] = {'identity': inputs['overlay']['identity'], 'commits': inputs['overlay']['list'],
                      'phases': {p: r['overlay'] for p, r in summary['phases'].items()},
                      'unplaced_sites': sum(len(r['overlay']['unplaced']) for r in summary['phases'].values())}
summary['status'] = 'failed' if failed or unknown or kept or summary['overlay']['unplaced_sites'] or set(
    summary['phases']) != set(inputs['phases'] + (['head-aa'] if inputs['aa'] else [])) else 'ok'
summary['failed_phases'], summary['records_unknown'], summary['phases_with_keeps'] = failed, unknown, kept
# the replay's capture side (replay_step): each step that did not end ok is a counted UNKNOWN, named with its phase; the
# replay scores only a capture whose head `decide` step is ok (script/usage/replay/README.md)
steps = [(p, s, v) for p, r in summary['phases'].items() for s, v in r.get('replay', {}).items()]
decide = summary['phases'].get('head', {}).get('replay', {}).get('decide')
summary['replay'] = {
    'unknown': sum(1 for _, _, v in steps if v['status'] != 'ok'),
    'steps': {f'{p} {s}': {'status': v['status'], 'exit': v['exit'], 'tail': v['tail'][-5:]} for p, s, v in steps},
    'decisions': ('head/replay-decisions.jsonl.zst' if decide and decide['status'] == 'ok'
                  else 'UNKNOWN: ' + decide['status'] if decide
                  else 'none: a capture of ' + ', '.join(inputs['phases']) if 'base' not in inputs['phases']
                  or 'head' not in inputs['phases'] else 'UNKNOWN: no decide step recorded')}
json.dump(summary, open(f'{out}/summary.json', 'w'), indent=1, sort_keys=True)
print('status', summary['status'], 'failed', failed, 'records unknown', unknown, 'phases with keeps', kept,
      'overlay sites not placed', summary['overlay']['unplaced_sites'], 'replay steps unknown',
      summary['replay']['unknown'], 'replay decisions', summary['replay']['decisions'])
sys.exit(0 if summary['status'] == 'ok' else 1)
PY
stamp "done failed=$failed"
exit "$failed"
