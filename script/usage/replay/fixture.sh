#!/usr/bin/env bash
# fixture.sh TEST_LOG CORPUS --rev REV --toolchain OBJECT@GENERATION#SHA256 [--repository REPO]: a corpus for the replay Job
# made from the run of tests/lake/tests/usageReplayDemo with REPLAY_EXPORT=1 whose log is TEST_LOG (the demo package,
# its own repository): its head decisions, truth and module times, and a summary.json manifest in the capture's form
# that names the repository, the commits (the demo's states), the targets and the toolchain, uploaded under
# gs://theorem-build-io/out/linux/LINUX-2693/capture/CORPUS/REV12/fixture/. Prints the corpus path for submit.sh --corpus.
# TOOLCHAIN must be an in/ object: the toolchain that ran the test (a fast-loop tree of REV, as the capture copies it).
set -euo pipefail
die() { echo "fixture.sh: $*" >&2; exit 2; }
[ $# -ge 2 ] || die 'give TEST_LOG CORPUS --rev REV --toolchain OBJECT@GENERATION#SHA256'
log=$1 corpus=$2
shift 2
rev='' toolchain='' repository='sjawhar/lean4:tests/lake/examples/usageDemo'
while [ $# -gt 0 ]; do
  [ $# -ge 2 ] || die "$1 takes a value"
  case $1 in
    --rev) rev=$2 ;;
    --toolchain) toolchain=$2 ;;
    --repository) repository=$2 ;;
    *) die "unknown argument '$1'" ;;
  esac
  shift 2
done
[[ $rev =~ ^[0-9a-f]{40}$ ]] || die "--rev $rev is not a full commit hash"
[[ $toolchain =~ ^(in/[^@#]+)@([0-9]+)#([0-9a-f]{64})$ ]] || die "--toolchain $toolchain is not in/OBJECT@GENERATION#SHA256"
tc_object=${BASH_REMATCH[1]} tc_generation=${BASH_REMATCH[2]} tc_sha256=${BASH_REMATCH[3]}
[[ $corpus =~ ^[A-Za-z0-9._-]+$ ]] || die "CORPUS $corpus holds a character other than letters, digits, '.', '_', '-'"
work=$(mktemp -d "${TMPDIR:-/tmp}/replay-fixture.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir "$work/corpus"
sed -n '/^replay-export-begin$/,/^replay-export-end$/p' "$log" | sed '1d;$d' | base64 -d | zstd -dc -q |
  tar -x -C "$work/corpus" || die "$log holds no corpus the test exported (run it with TEST_ENV=REPLAY_EXPORT=1)"
for f in head/replay-decisions.jsonl truth.tsv truth-summary.json head/module-times.tsv; do
  [ -f "$work/corpus/$f" ] || die "the export lacks $f"
done
zstd -q --rm "$work/corpus/head/replay-decisions.jsonl"
python3 - "$work/corpus" "$corpus" "$rev" "$repository" "$tc_object" "$tc_generation" "$tc_sha256" <<'PY'
import json, sys
d, corpus, rev, repository, obj, gen, sha = sys.argv[1:]
modules = sum(1 for l in open(f'{d}/head/module-times.tsv') if l.strip()) - 1
json.dump({'inputs': {'purpose': 'LINUX-2693 replay fixture: the question-trace demo as its own repository',
                      'corpus': corpus, 'repository': repository, 'run': None,
                      'base': 'states.sh: demo_files demo_n_unrelated demo_a_imports_n',
                      'head': 'states.sh: demo_files demo_n_unrelated demo_a_imports_n demo_n_helper',
                      'targets': ['Demo'], 'rev': rev, 'phases': ['base', 'head'], 'aa': False,
                      'toolchain': {'object': obj, 'generation': gen, 'sha256': sha}},
           'truth': json.load(open(f'{d}/truth-summary.json')),
           'phases': {'head': {'status': 'ok', 'modules_with_outputs': modules,
                               'replay': {'decide': {'step': 'decide', 'status': 'ok', 'exit': 0, 'tail': []}}}},
           'replay': {'unknown': 0, 'decisions': 'head/replay-decisions.jsonl.zst'}, 'status': 'ok'},
          open(f'{d}/summary.json', 'w'), indent=1, sort_keys=True)
PY
prefix=out/linux/LINUX-2693/capture/$corpus/${rev:0:12}/fixture
gcloud storage cp -q -r "$work/corpus/"* "gs://theorem-build-io/$prefix/"
echo "capture/$corpus/${rev:0:12}/fixture"
