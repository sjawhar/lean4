#!/usr/bin/env bash
# submit.sh MODE REV: packs lean4 commit REV of /work/lean4 (worktrees share its objects), uploads it and this
# directory's scripts, writes RUN_DIR/inputs.json, renders the Job of build-run.sh's MODE (tests, check, build or full)
# or of slice-run.sh (slice),
# dry-runs it on the MultiKueue manager and creates it in builds-linux. Prints RUN_DIR and writes the Job's record to
# RUN_DIR/job-record.txt. The environment gives:
#   TESTS         directories under tests/lake/tests to run (space-separated)
#   TEST_ENV      VAR=VALUE pairs set for each of them (space-separated)
#   TEST_PARALLEL how many run at once (default 4)
#   CTEST_REGEX   build and full modes: a ctest -R regex to run after the Lake tests
#   SLICE_*, TC_U, TC_B, ROOT, ONLY, TC_NAME, RUNS  slice mode: slice-run.sh's inputs (OBJECT@GENERATION for files)
#   CHECK_FILES   check mode: files under src/ to elaborate against the prebuilt toolchain, in dependency order
#   TC            tests mode: OBJECT@GENERATION of the prebuilt toolchain, under in/ (a Job read of out/ failed in
#                 cutoff-modules-tests-fcrcr); default: a copy of b540839e's 4svp2 toolchain, which runs bc412b2d's code
# The create goes through the pod's routed kubectl (/opt/legion/bin/kubectl), whose identity the manager's policy
# build-jobs lets run a builds-linux Job as session-job.
set -euo pipefail
MODE=$1
REPO=/work/lean4
# a commit hash: a symbolic name (HEAD, a branch) would resolve in /work/lean4, not in the caller's worktree
case $2 in *[!0-9a-f]*|'') echo "submit.sh: pass a commit hash, not '$2'" >&2; exit 2 ;; esac
REV=$(git -C "$REPO" rev-parse "$2^{commit}")
J=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
source /work/job-helpers.sh
mkdir -p "$J/runs"
RUN=$(mktemp -d "$J/runs/$MODE-${REV:0:12}.XXXXXX")
# the shared streaming packer (peak RSS about 136 MiB; same output as the old one, checked by ReleaseIntegration)
python3 /work/shared/mksrc.py "$REPO" "$REV" "$RUN/src.tar.zst"
SS=$(sha256sum "$RUN/src.tar.zst" | cut -c1-64)
O="in/linux/release-integration/modtime/$REV/source-${REV:0:12}-${SS:0:12}.tar.zst"
gcloud storage cp -q --no-clobber "$RUN/src.tar.zst" "gs://theorem-build-io/$O"
G=$(gcloud storage objects describe "gs://theorem-build-io/$O" --format='value(generation)')
GS=$(gcloud storage objects describe "gs://theorem-build-io/$O" --format='value(size)')
test "$GS" = "$(stat -c %s "$RUN/src.tar.zst")"
rm -f "$RUN/src.tar.zst"
TC=${TC:-in/linux/cutoff-modules/toolchains/b540839e-4svp2.tar.zst@1797668341902080}
python3 - "$RUN/inputs.json" "$MODE" "$REV" "$O" "$G" "$SS" "$TC" <<'PY'
import json, os, sys
path, mode, rev, obj, gen, sha, tc = sys.argv[1:]
inputs = {'purpose': f'usage cutoff for module files, build Job mode {mode} (see build-run.sh)', 'mode': mode,
          'branch': 'linux-2693/cutoff-modules', 'source_revision': rev,
          'source': {'object': obj, 'generation': gen, 'sha256': sha},
          'tests': ' '.join(os.environ.get('TESTS', '').split()), 'test_env': os.environ.get('TEST_ENV', ''),
          'test_parallel': int(os.environ.get('TEST_PARALLEL', '4')), 'ctest_regex': os.environ.get('CTEST_REGEX', ''),
          'check_files': ' '.join(os.environ.get('CHECK_FILES', '').split())}
if mode in ('tests', 'check'):
    o, g = tc.rsplit('@', 1)
    inputs['toolchain'] = {'object': o, 'generation': g}
if mode == 'cmain':
    inputs['cmain'] = {k: os.environ[k] for k in ('SLICE_HARNESS', 'SLICE_EDITS', 'SLICE_TREE', 'TC_U', 'TC_B', 'ROOT',
                                                 'TC_NAME', 'EDIT_FILE', 'EDIT_OLD', 'EDIT_NEW', 'CTL_FILE', 'CTL_OLD',
                                                 'CTL_NEW')}
    inputs['cmain']['ARMS'] = os.environ.get('ARMS', 'U B')
    inputs['cmain']['LAKE_LOG_LEVEL'] = os.environ.get('LAKE_LOG_LEVEL', 'info')
if mode == 'slice':
    inputs['slice'] = {k: os.environ[k] for k in
                       ('SLICE_HARNESS', 'SLICE_EDITS', 'SLICE_TREE', 'TC_U', 'TC_B', 'ROOT', 'ONLY', 'TC_NAME')}
    inputs['slice']['RUNS'] = os.environ.get('RUNS', '2')
    inputs['slice']['ARMS'] = os.environ.get('ARMS', 'U B')
    inputs['slice']['FORWARD'] = os.environ.get('FORWARD', '')
    inputs['slice']['LAKE_LOG_LEVEL'] = os.environ.get('LAKE_LOG_LEVEL', 'info')
json.dump(inputs, open(path, 'w'), indent=1)
PY
bash -n "$J/build-run.sh"
mkdir "$RUN/scripts"
cp "$J/build-run.sh" "$J/slice-run.sh" "$J/cmain-run.sh" "$J/gcs.py" "$RUN/inputs.json" "$RUN/scripts/"
tar -C "$RUN/scripts" --sort=name --mtime='1970-01-01' --owner=0 --group=0 -czf "$RUN/build-scripts.tar.gz" \
  build-run.sh slice-run.sh cmain-run.sh gcs.py inputs.json
SH=$(sha256sum "$RUN/build-scripts.tar.gz" | cut -c1-64)
SO="in/linux/release-integration/modtime/$REV/build-scripts-${SH:0:12}.tar.gz"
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
