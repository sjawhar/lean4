#!/usr/bin/env bash
# kernel_facts_submit.sh --commit SHA [OPTIONS]: creates the KernelFacts producer Job (kernel_facts.py produce) of a
# machcsl-riscv commit, after a server dry run, unless the package of the commit's kernel-input digest is under in/
# already (README.md, "KernelFacts without the build service"). Options:
#   --source-from store|github  as submit.sh's
#   --toolchain OBJ@GEN#SHA256  the Lean installation archive (as submit.sh's --toolchain) of the commit's lean-toolchain,
#                         for a tools/ut/BUCK whose actions run the pinned Lean (machcsl's module writer reads headers
#                         with it): required then, and its object name must hold the release's short hash
#   --cpu N --memory NGi --scratch NGi --deadline SECONDS --class default|spot  the pod's size and class
#   --dry-run             render and dry-run the Job; create nothing
# The session that owns the Job is CAPTURE_SESSION (default OMP_SESSION_ID). Prints the run directory (under
# CAPTURE_RUNS, default $TMPDIR/usage-capture), or the package's object when it exists.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
BUCKET=theorem-build-io
IN=in/linux/LINUX-2693/capture

die() { echo "kernel_facts_submit.sh: $*" >&2; exit 2; }
commit='' dry=false source_from=store toolchain='' cpu=32 memory=64Gi scratch=100Gi deadline=14400 klass=spot
while [ $# -gt 0 ]; do
  case $1 in
    --dry-run) dry=true; shift; continue ;;
  esac
  [ $# -ge 2 ] || die "$1 takes a value"
  case $1 in
    --commit) commit=$2 ;;
    --source-from) source_from=$2 ;;
    --toolchain) toolchain=$2 ;;
    --cpu) cpu=$2 ;;
    --memory) memory=$2 ;;
    --scratch) scratch=$2 ;;
    --deadline) deadline=$2 ;;
    --class) klass=$2 ;;
    *) die "unknown argument '$1' (see the header of $0)" ;;
  esac
  shift 2
done
[[ $commit =~ ^[0-9a-f]{40}$ ]] || die 'give --commit SHA, a full machcsl-riscv commit hash'
case $source_from in store|github) ;; *) die "--source-from $source_from: store or github" ;; esac
case $klass in default|spot) ;; *) die "--class $klass: default or spot" ;; esac
session=${CAPTURE_SESSION:-${OMP_SESSION_ID:-}}
[ -n "$session" ] || die 'no session owns the Job: set CAPTURE_SESSION (or OMP_SESSION_ID)'
. "$HERE/lib.sh"
work=$(mktemp -d "${TMPDIR:-/tmp}/kernel-facts-submit.XXXXXX")
trap 'rm -rf "$work"' EXIT

src=$(src_obj "$commit")
kf_key "$src" "$work/key"
kdigest=$(cat "$work/key/digest")
if package=$(kf_package "$kdigest"); then
  echo "the package of the kernel-input digest $kdigest exists: $package" >&2
  echo "${package%% *}"
  exit 0
fi

# The pinned Lean, when an action runs it: the given archive, copied into in/, of the release lean-toolchain names
lean_obj='' lean_gen='' lean_sha=''
if python3 -IB -c 'import json, sys; sys.path.insert(0, sys.argv[1]); import kernel_facts as k
sys.exit(0 if k.needs_lean(json.load(open(sys.argv[2]))) else 1)' "$HERE" "$work/key/pin.json"; then
  [ -f "$work/key/lean-toolchain" ] || die "$commit: its actions run the pinned Lean, but no lean-toolchain was read"
  release=$(tr -d '[:space:]' < "$work/key/lean-toolchain")
  short=${release##*-}
  [[ $short =~ ^[0-9a-f]{7,40}$ ]] || die "lean-toolchain names $release, whose last part is no commit hash"
  [[ $toolchain =~ ^([^@#]+)@([0-9]+)#([0-9a-f]{64})$ ]] ||
    die "$commit's actions run the pinned Lean ($release): give --toolchain OBJECT@GENERATION#SHA256"
  lean_obj=${BASH_REMATCH[1]} lean_gen=${BASH_REMATCH[2]} lean_sha=${BASH_REMATCH[3]}
  [[ $lean_obj == *"$short"* ]] || die "--toolchain $lean_obj does not name the release $release ($short)"
  if [[ $lean_obj != in/* ]]; then
    copy=$KF_IN/toolchains/${lean_sha:0:16}.tar.zst
    exists "$copy" || gcloud storage cp -q "$(gs "$lean_obj")#$lean_gen" "$(gs "$copy")"
    lean_obj=$copy lean_gen=$(describe "$copy" generation)
  fi
fi

# The kernel source archive the pin names: the object tools/ut/fetch_kernel_source.py imports, copied into in/ (a build
# Job reads no other prefix) at the pinned generation; the pyelftools wheel from its pinned URL
read -r revision generation ksha ksize wurl wsha wout < <(python3 -c 'import json, sys
p = json.load(open(sys.argv[1]))
k, w = p["kernel_source"], p["wheel"]
print(k["revision"], k["generation"], k["sha256"], k["size"], w["urls"][0], w["sha256"], w["out"])' "$work/key/pin.json")
korig=results/linux/LINUX-2221/kernel-source/linux-verified-$revision.tar.gz
kobj=$KF_IN/kernel-source/$ksha.tar.gz
if ! exists "$kobj"; then
  gcloud storage cp -q "$(gs "$korig")#$generation" "$(gs "$kobj")" ||
    die "cannot copy $korig#$generation (the pinned kernel source) into in/"
fi
[ "$(describe "$kobj" size)" = "$ksize" ] || die "$kobj has $(describe "$kobj" size) bytes, not the pinned $ksize"
wobj=$KF_IN/wheels/$wsha/$wout
if ! exists "$wobj"; then
  curl -fsSL -o "$work/$wout" "$wurl" || die "cannot download $wurl"
  [ "$(sha256sum < "$work/$wout" | cut -c1-64)" = "$wsha" ] || die "$wurl is not the pinned $wsha"
  gcloud storage cp -q "$work/$wout" "$(gs "$wobj")"
fi

prefix=$KF_OUT/$kdigest/${commit:0:12}-$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "${CAPTURE_RUNS:-${TMPDIR:-/tmp}/usage-capture}"
RUN_DIR=$(mktemp -d "${CAPTURE_RUNS:-${TMPDIR:-/tmp}/usage-capture}/kernel-facts-${commit:0:12}.XXXXXX")
env COMMIT="$commit" DIGEST="$kdigest" SRC="$src" SRC_GEN="$(describe "$src" generation)" SRC_SIZE="$(describe "$src" size)" \
  KOBJ="$kobj" KGEN="$(describe "$kobj" generation)" WOBJ="$wobj" WGEN="$(describe "$wobj" generation)" PREFIX="$prefix" \
  SESSION="$session" CPU="$cpu" MEMORY="$memory" SCRATCH="$scratch" DEADLINE="$deadline" CLASS="$klass" \
  LEAN_OBJ="$lean_obj" LEAN_GEN="$lean_gen" LEAN_SHA="$lean_sha" \
  python3 - "$work/key/pin.json" "$RUN_DIR/inputs.json" <<'PY'
import json, os, sys
e = os.environ
pin, out = sys.argv[1:]
inputs = {
    'job': 'kernel-facts',
    'purpose': 'LINUX-2693: the KernelFacts package of a machcsl-riscv commit, made without the build service',
    'commit': e['COMMIT'], 'digest': e['DIGEST'], 'pin': json.load(open(pin)),
    'source': {'object': e['SRC'], 'generation': e['SRC_GEN'], 'size': e['SRC_SIZE']},
    'kernel_source': {'object': e['KOBJ'], 'generation': e['KGEN']},
    'wheel': {'object': e['WOBJ'], 'generation': e['WGEN']},
    'lean': ({'object': e['LEAN_OBJ'], 'generation': e['LEAN_GEN'], 'sha256': e['LEAN_SHA']}
             if e['LEAN_OBJ'] else None),
    'output_prefix': e['PREFIX'],
    'session': {'id': e['SESSION'], 'title': f'LINUX-2693 KernelFacts package of machcsl-riscv {e["COMMIT"][:12]}'},
    'size': {'cpu': e['CPU'], 'memory': e['MEMORY'], 'scratch': e['SCRATCH'], 'deadline': int(e['DEADLINE']),
             'class': e['CLASS'], 'note': 'one Linux kernel build (LLVM, riscv) and its dump'},
}
json.dump(inputs, open(out, 'w'), indent=1, sort_keys=True)
PY

mkdir "$RUN_DIR/scripts"
cp "$HERE/kernel_facts.py" "$RUN_DIR/inputs.json" "$RUN_DIR/scripts/"
tar -C "$RUN_DIR/scripts" --sort=name --mtime=1970-01-01 --owner=0 --group=0 -cf - kernel_facts.py inputs.json |
  gzip -n > "$RUN_DIR/scripts.tar.gz"
ssha=$(sha256sum "$RUN_DIR/scripts.tar.gz" | cut -c1-64)
sobj=$IN/scripts/$ssha.tar.gz
exists "$sobj" || gcloud storage cp -q "$RUN_DIR/scripts.tar.gz" "$(gs "$sobj")"
python3 "$HERE/render.py" "$RUN_DIR/inputs.json" "$sobj" "$(describe "$sobj" generation)" "$ssha" "$RUN_DIR/job.json"
managed=$(kubectl -n builds-linux create --dry-run=server -f "$RUN_DIR/job.json" -o jsonpath='{.spec.managedBy}')
[ "$managed" = kueue.x-k8s.io/multikueue ] || die "the server dry run gives managedBy '$managed'"
echo "dry run admitted (managedBy $managed)" >&2
if [ "$dry" = true ]; then
  echo "$RUN_DIR"
  exit 0
fi
date -u +%FT%TZ > "$RUN_DIR/created-at.txt"
kubectl -n builds-linux create -o name -f "$RUN_DIR/job.json" > "$RUN_DIR/job-record.txt"
echo "created $(cat "$RUN_DIR/job-record.txt") in builds-linux; results under $(gs "$prefix/")" >&2
echo "$RUN_DIR"
