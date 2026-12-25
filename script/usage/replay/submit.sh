#!/usr/bin/env bash
# submit.sh --corpus PATH [--rule decide|keep-all] [--plant KIND]... [--dry-run]: creates the replay Job (job.sh) that
# scores one capture with the toolchain the capture built and decided with, after a server dry run. README.md describes
# the Job and what it uploads. Options:
#   --corpus PATH   the capture's output prefix under gs://theorem-build-io/out/linux/LINUX-2693/, such as
#                   capture/50703316034/<rev12>/<overlay12>; the repository, commits, targets and toolchain are the
#                   ones its summary.json names
#   --rule RULE     decide (default): a wrong keep fails the score; keep-all: every same-source module kept, a control
#                   that must flag every known-changed module
#   --plant KIND    report this planted kind (repeat it); default: every kind the capture's decide planted
#   --cpu N --memory NGi --deadline SECONDS   the pod's size
#   --dry-run       render and dry-run the Job; create nothing
# A capture whose head decide step did not end ok, that ran no replay step or that has no truth is not scored: submit.sh
# prints `replay: UNKNOWN: <why>` and exits 3 (replay.py gate). The session that owns the Job is REPLAY_SESSION (default
# OMP_SESSION_ID), titled REPLAY_SESSION_TITLE. Prints the run directory (under REPLAY_RUNS, default
# $TMPDIR/usage-replay): inputs.json, job.json and job-record.txt.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
BUCKET=theorem-build-io
ROOT=linux/LINUX-2693
die() { echo "submit.sh: $*" >&2; exit 2; }
gs() { echo "gs://$BUCKET/$1"; }
exists() { gcloud storage objects describe "$(gs "$1")" --format='value(name)' > /dev/null 2>&1; }
describe() { gcloud storage objects describe "$(gs "$1")" --format="value($2)"; }

corpus='' rule=decide dry=false
plants=()
cpu=2 memory=8Gi deadline=3600
while [ $# -gt 0 ]; do
  case $1 in --dry-run) dry=true; shift; continue ;; esac
  [ $# -ge 2 ] || die "$1 takes a value"
  case $1 in
    --corpus) corpus=${2#/} ;;
    --rule) rule=$2 ;;
    --plant) plants+=("$2") ;;
    --cpu) cpu=$2 ;;
    --memory) memory=$2 ;;
    --deadline) deadline=$2 ;;
    *) die "unknown argument '$1' (see the header of $0)" ;;
  esac
  shift 2
done
[ -n "$corpus" ] || die 'give --corpus PATH, a capture under out/linux/LINUX-2693/'
[[ $corpus != *..* ]] || die "--corpus $corpus holds '..'"
case $rule in decide|keep-all) ;; *) die "--rule $rule: decide or keep-all" ;; esac
[[ $deadline =~ ^[0-9]+$ ]] || die "--deadline $deadline is not a number of seconds"
session=${REPLAY_SESSION:-${OMP_SESSION_ID:-}}
[ -n "$session" ] || die 'no session owns the Job: set REPLAY_SESSION (or OMP_SESSION_ID)'
title=${REPLAY_SESSION_TITLE:-LINUX-2693 usage replay}
work=$(mktemp -d "${TMPDIR:-/tmp}/usage-replay-submit.XXXXXX")
trap 'rm -rf "$work"' EXIT

src=out/$ROOT/$corpus
gcloud storage cat "$(gs "$src/summary.json")" > "$work/summary.json" 2> /dev/null ||
  { echo "replay: UNKNOWN: $(gs "$src/summary.json") cannot be read"; exit 3; }
rc=0
python3 "$HERE/replay.py" gate "$work/summary.json" > "$work/gate.json" || rc=$?
if [ "$rc" != 0 ]; then
  echo "replay: $(cat "$work/gate.json")"
  exit "$rc"
fi

# The corpus's objects the Job reads, copied under in/ (a build Job reads no out/ object); the toolchain is already the
# capture's own in/ copy
dst=in/$ROOT/replay/$corpus
stamp=$(date -u +%Y%m%dT%H%M%SZ)
copy() {  # KEY REL: REL of the corpus under in/, with its generation and size, into work/KEY.json
  local from=$src/$2 to=$dst/$2
  exists "$from" || { echo "replay: UNKNOWN: $(gs "$from") does not exist"; exit 3; }
  exists "$to" || gcloud storage cp -q "$(gs "$from")" "$(gs "$to")"
  [ "$(describe "$to" size)" = "$(describe "$from" size)" ] || die "the copy $to of $from has another size"
  printf '{"object": "%s", "generation": "%s", "size": "%s"}' "$to" "$(describe "$to" generation)" \
    "$(describe "$to" size)" > "$work/$1.json"
}
read_gate() { python3 -c 'import json, sys; v = json.load(open(sys.argv[1])).get(sys.argv[2]); print(v or "")' \
  "$work/gate.json" "$1"; }
copy decisions "$(read_gate decisions)"
copy truth "$(read_gate truth)"
times=$(read_gate times)
if [ -n "$times" ] && exists "$src/$times"; then copy times "$times"; else echo null > "$work/times.json"; fi
python3 -c 'import json, sys
tc = json.load(open(sys.argv[1]))["toolchain"]
size = sys.argv[2]
json.dump(dict(tc, size=size), open(sys.argv[3], "w"))' "$work/gate.json" \
  "$(describe "$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["toolchain"]["object"])' "$work/gate.json")" size)" \
  "$work/toolchain.json"

plants_digest=$(printf '%s\n' "${plants[@]+"${plants[@]}"}" | sha256sum | cut -c1-8)
prefix=out/$ROOT/replay/$corpus/$rule.p$plants_digest/$stamp
mkdir -p "${REPLAY_RUNS:-${TMPDIR:-/tmp}/usage-replay}"
RUN_DIR=$(mktemp -d "${REPLAY_RUNS:-${TMPDIR:-/tmp}/usage-replay}/$(echo "$corpus" | tr / _)-$rule.XXXXXX")
printf '%s\n' "${plants[@]+"${plants[@]}"}" > "$work/plants.txt"
python3 - "$work" "$corpus" "$rule" "$prefix" "$session" "$title" "$cpu" "$memory" "$deadline" "$RUN_DIR/inputs.json" <<'PY'
import json, sys
work, corpus, rule, prefix, session, title, cpu, memory, deadline, out = sys.argv[1:]
load = lambda k: json.load(open(f'{work}/{k}.json'))
gate = load('gate')
json.dump({'purpose': 'LINUX-2693 usage replay: the score of one capture', 'job': 'replay', 'corpus': corpus,
           'capture_rev': gate['rev'], 'capture_lean_githash': gate['lean_githash'], 'rule': rule,
           'plants': [p for p in open(f'{work}/plants.txt').read().splitlines() if p],
           'toolchain': load('toolchain'), 'decisions': load('decisions'), 'truth': load('truth'), 'times': load('times'),
           'output_prefix': prefix, 'session': {'id': session, 'title': title},
           'size': {'cpu': int(cpu), 'memory': memory, 'scratch': '20Gi', 'deadline': deadline, 'class': 'default',
                    'note': 'lake usage replay score over one capture'}},
          open(out, 'w'), indent=1, sort_keys=True)
PY

# The scripts, by their SHA-256 under in/; the Job checks the tarball it downloads against it
mkdir "$RUN_DIR/scripts"
cp "$HERE/job.sh" "$RUN_DIR/inputs.json" "$RUN_DIR/scripts/"
tar -C "$RUN_DIR/scripts" --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -cf - job.sh inputs.json |
  gzip -n > "$RUN_DIR/scripts.tar.gz"
ssha=$(sha256sum < "$RUN_DIR/scripts.tar.gz" | cut -c1-64)
sobj=in/$ROOT/replay/scripts/$ssha.tar.gz
exists "$sobj" || gcloud storage cp -q "$RUN_DIR/scripts.tar.gz" "$(gs "$sobj")"
python3 "$HERE/../capture/render.py" "$RUN_DIR/inputs.json" "$sobj" "$(describe "$sobj" generation)" "$ssha" \
  "$RUN_DIR/job.json"
managed=$(kubectl -n builds-linux create --dry-run=server -f "$RUN_DIR/job.json" -o jsonpath='{.spec.managedBy}')
[ "$managed" = kueue.x-k8s.io/multikueue ] || die "the dry run gives managedBy '$managed', not kueue.x-k8s.io/multikueue"
if [ "$dry" = true ]; then
  echo "submit.sh: dry run ok; nothing created" >&2
else
  kubectl -n builds-linux create -o name -f "$RUN_DIR/job.json" > "$RUN_DIR/job-record.txt"
  echo "submit.sh: $(cat "$RUN_DIR/job-record.txt"), results under $(gs "$prefix/")" >&2
fi
echo "$RUN_DIR"
