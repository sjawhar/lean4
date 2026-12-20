#!/usr/bin/env bash
# submit.sh MODE REV BRANCH: packs lean4 commit REV of /work/lean4 (worktrees share its objects), uploads it and this
# directory's scripts, writes RUN_DIR/inputs.json, renders the Job of build-run.sh's MODE (main or axioms), dry-runs it
# on the MultiKueue manager and creates it in builds-linux. Prints RUN_DIR and writes the Job's record to
# RUN_DIR/job-record.txt. The environment gives build-run.sh's inputs:
#   TESTS_JSON    the Lake tests: a JSON array of {label, dir, env, expect, kind} (kind elab: an elab test file)
#   CASE_EXPECT   harness cases to judge: NAME=pass|fail, space-separated
#   CTEST_REGEX   CTests to run verbose
#   FULL          1: Lean's full suite, judged against FULL_ALLOWED (CTest names, space-separated)
#   TEST_PARALLEL how many Lake test directories run at once (default 8)
#   BATTERY_LBP   a lean-build-perf commit: the attack battery step (build-run.sh step 5) with that commit's
#                 experiments/adv-battery, bin, tools and pool/gates/battery* from /work/lean-build-perf
# The create goes through the pod's routed kubectl (/opt/legion/bin/kubectl), whose identity the manager's policy
# build-jobs lets run a builds-linux Job as session-job.
set -euo pipefail
MODE=$1
REPO=/work/lean4
# a commit hash: a symbolic name would resolve in /work/lean4, not in the caller's worktree
case $2 in *[!0-9a-f]*|'') echo "submit.sh: pass a commit hash, not '$2'" >&2; exit 2 ;; esac
REV=$(git -C "$REPO" rev-parse "$2^{commit}")
BRANCH=$3
J=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
source /work/job-helpers.sh
mkdir -p "$J/runs"
RUN=$(mktemp -d "$J/runs/$MODE-${REV:0:12}.XXXXXX")
python3 "$J/mksrc.py" "$REPO" "$REV" "$RUN/src.tar.zst"
SS=$(sha256sum "$RUN/src.tar.zst" | cut -c1-64)
O="in/linux/release-integration/$REV/source-${REV:0:12}-${SS:0:12}.tar.zst"
gcloud storage cp -q --no-clobber "$RUN/src.tar.zst" "gs://theorem-build-io/$O"
G=$(gcloud storage objects describe "gs://theorem-build-io/$O" --format='value(generation)')
GS=$(gcloud storage objects describe "gs://theorem-build-io/$O" --format='value(size)')
test "$GS" = "$(stat -c %s "$RUN/src.tar.zst")"
rm -f "$RUN/src.tar.zst"
BATTERY_JSON=''
if [ -n "${BATTERY_LBP:-}" ]; then
  LBPC=$(git -C /work/lean-build-perf rev-parse "$BATTERY_LBP^{commit}")
  git -C /work/lean-build-perf archive --format=tar "$LBPC" experiments/adv-battery bin tools pool/gates/battery \
    pool/gates/battery-ref | zstd -q -19 -o "$RUN/lbp.tar.zst"
  BS=$(sha256sum "$RUN/lbp.tar.zst" | cut -c1-64)
  BO="in/linux/release-integration/$REV/battery-lbp-${LBPC:0:12}-${BS:0:12}.tar.zst"
  gcloud storage cp -q --no-clobber "$RUN/lbp.tar.zst" "gs://theorem-build-io/$BO"
  BG=$(gcloud storage objects describe "gs://theorem-build-io/$BO" --format='value(generation)')
  rm -f "$RUN/lbp.tar.zst"
  BATTERY_JSON=$(printf '{"object":"%s","generation":"%s","sha256":"%s","lbp_commit":"%s"}' "$BO" "$BG" "$BS" "$LBPC")
fi
export BATTERY_JSON
python3 - "$RUN/inputs.json" "$MODE" "$REV" "$BRANCH" "$O" "$G" "$SS" <<'PY'
import json, os, sys
path, mode, rev, branch, obj, gen, sha = sys.argv[1:]
tests = json.loads(os.environ.get('TESTS_JSON') or '[]')
for t in tests:
    assert set(t) <= {'label', 'dir', 'env', 'expect', 'kind'} and t.get('expect', 'pass') in ('pass', 'fail'), t
    assert t.get('kind', 'lake') in ('lake', 'elab'), t
for item in os.environ.get('CASE_EXPECT', '').split():
    assert item.split('=')[1] in ('pass', 'fail'), item
inputs = {'purpose': f'release integration build Job, mode {mode} (see build-run.sh)', 'mode': mode,
          'branch': branch, 'source_revision': rev, 'source': {'object': obj, 'generation': gen, 'sha256': sha},
          'tests': tests, 'case_expect': ' '.join(os.environ.get('CASE_EXPECT', '').split()),
          'ctest_regex': os.environ.get('CTEST_REGEX', ''), 'full': os.environ.get('FULL', ''),
          'full_allowed': ' '.join(os.environ.get('FULL_ALLOWED', '').split()),
          'test_parallel': int(os.environ.get('TEST_PARALLEL', '8'))}
if os.environ.get('BATTERY_JSON'):
    inputs['battery'] = json.loads(os.environ['BATTERY_JSON'])
inputs['platform_target'] = os.environ.get('PLATFORM_TARGET', '')
inputs['probe_archives'] = ' '.join(os.environ.get('PROBE_ARCHIVES', '').split())
inputs['evidence'] = {k: os.environ.get(k, '') for k in ('BATTERY_ARCHIVE', 'BATTERY_NO_SERVICE', 'BATTERY_ATTACKS',
    'BATTERY_EXTRA_ENV', 'BATTERY_KEEP_LOGS', 'BATTERY_TRACE_WRAP', 'ARCHIVE_GITHASH')}
inputs['size_memory'] = os.environ.get('SIZE_MEMORY', '')
inputs['size_cpus'] = os.environ.get('SIZE_CPUS', '')
json.dump(inputs, open(path, 'w'), indent=1)
PY
bash -n "$J/build-run.sh"
mkdir "$RUN/scripts"
cp "$J/build-run.sh" "$J/gcs.py" "$RUN/inputs.json" "$RUN/scripts/"
tar -C "$RUN/scripts" --sort=name --mtime='1970-01-01' --owner=0 --group=0 -czf "$RUN/build-scripts.tar.gz" \
  build-run.sh gcs.py inputs.json
SH=$(sha256sum "$RUN/build-scripts.tar.gz" | cut -c1-64)
SO="in/linux/release-integration/$REV/build-scripts-${SH:0:12}.tar.gz"
gcloud storage cp -q --no-clobber "$RUN/build-scripts.tar.gz" "gs://theorem-build-io/$SO"
SG=$(gcloud storage objects describe "gs://theorem-build-io/$SO" --format='value(generation)')
python3 "$J/render.py" "$RUN" "$SO" "$SG" "$SH" "$RUN/build-job.json" >/dev/null
managed=$(kubectl -n builds-linux create --dry-run=server -f "$RUN/build-job.json" -o jsonpath='{.spec.managedBy}')
echo "dry run managedBy=$managed" >&2
test "$managed" = kueue.x-k8s.io/multikueue
date -u +%FT%TZ > "$RUN/created-at.txt"
created=$(kubectl -n builds-linux create -o name -f "$RUN/build-job.json")
manager_job_record "$created" > "$RUN/job-record.txt"
echo "$RUN"
