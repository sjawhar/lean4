#!/usr/bin/env bash
# submit.sh (--run RUN | --base SHA --head SHA --target MODULE...) --rev REV [--aa] [OPTIONS]: creates the capture Job
# (job.sh) of one machcsl-riscv CI run with the toolchain built from lean4 commit REV, after a server dry run. README.md
# describes the Job, its inputs and what it uploads. Options:
#   --target MODULE       a build target (repeat it); default with --run: the run's own targets. A capture of other
#                         targets than the run's is the corpus RUN.tDIGEST (DIGEST: of the sorted targets)
#   --toolchain OBJ@GEN#SHA256  the toolchain archive in the build bucket; default: the newest one a release-integration
#                         build of REV uploaded (out/linux/release-integration/REV/build/*/*/toolchain-receipt.json)
#   --toolchain-from release|tree  release (default): as above; tree: else the newest fast-loop tree of REV
#                         (out/linux/release-integration/REV/trees/*.json), an incremental build of stage 1
#   --overlay BASE..TIP   the compatibility overlay, the machcsl-riscv commits BASE..TIP applied to every tree before it
#                         builds (README.md, "The compatibility overlay"); default OVERLAY_DEFAULT below. Results go under
#                         CORPUS/REV12/OVERLAY12/, OVERLAY12 the overlay's identity
#   --patch DIR=FILE      a patch (git diff, paths relative to DIR) applied in every build to DIR of the tree, after
#                         Lake fetched the dependencies (repeat it); such a capture is the corpus CORPUS.pDIGEST
#   --source-from store|github  store (default): the stored `git archive` of each commit, else its GitHub tarball;
#                         github: always the GitHub tarball, stored under a name of its own
#   --exts 'EXT ...'      the record extensions to collect (default: every record kind, old and new)
#   --env K=V             a variable of every build (repeat it; default LAKE_USAGE_CUTOFF=true)
#   --cpu N --memory NGi --scratch NGi --deadline SECONDS --class default|spot  the pod's size and class; a CPU count
#                         other than 60 makes the corpus CORPUS.cN
#   --kernel-facts        each build installs the KernelFacts package of its commit's kernel-input digest and builds
#                         KernelFacts offline (README.md, "KernelFacts without the build service"); the corpus is
#                         CORPUS.kf. Refused when no producer Job (kernel_facts_submit.sh) made the package
#   --phases base,head|head|base  the cold builds the Job runs (default both); a capture of one side has no truth.tsv
#                         and is the corpus CORPUS.hONE (`.hhead`, `.hbase`); --aa needs head
#   --profile MODULE      Lean's profiler on in the module's source (set_option profiler true, profiler.threshold
#                         1000, after its imports); its messages go up as profile.txt; the corpus is CORPUS.rDIGEST,
#                         no truth of the run
#   --edit FILE           after the base build, the edit build: the same tree and Lake cache build again with a comment
#                         line added at the end of FILE (a path in the tree); uploads edit/; the corpus is
#                         CORPUS.eDIGEST; needs the base phase
#   --step NAME=DIFF      an edit series (repeat it, in order): after the base build, each DIFF (git diff, paths from
#                         the tree's root) is applied to the same tree and the targets build again with the same Lake
#                         cache, uploaded under step-NN-NAME/; the corpus is CORPUS.sDIGEST; needs the base phase. Set
#                         --deadline for every build of the Job
#   --dry-run             render and dry-run the Job; create nothing
# The session that owns the Job is CAPTURE_SESSION (default OMP_SESSION_ID), titled CAPTURE_SESSION_TITLE. Prints the
# run directory (under CAPTURE_RUNS, default $TMPDIR/usage-capture): inputs.json, job.json and job-record.txt. An
# overlay's diffs are stored under in/ once, from the clone of machcsl-riscv CAPTURE_MACHCSL_REPO (a blobless clone
# fetches what it lacks).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
BUCKET=theorem-build-io
TESTER=out/linux/LINUX-4034/chain/tester
IN=in/linux/LINUX-2693/capture
OUTROOT=out/linux/LINUX-2693/capture
EXTS_DEFAULT='qtrace qcontrib qtimes setup.json compile.json usepack usage resolved usekey usekeyviews usebind bodyreads
  reads.json'
# machcsl-riscv `linux-2693/compat-overlay` (COMPAT-OVERLAY.md there) since the main commit it starts from
OVERLAY_DEFAULT=c2c0ca2190ab0cf3a5ac8027d8078a22b3273e72..7e4899c03b7e6b998905e6621a77b3f46f57cc42

die() { echo "submit.sh: $*" >&2; exit 2; }
run='' base='' head='' rev='' aa=false dry=false source_from=store toolchain='' toolchain_from=release exts=$EXTS_DEFAULT
kernel_facts=false overlay=$OVERLAY_DEFAULT phases=base,head profile='' edit=''
targets=() envs=() patches=() steps=()
# scratch: a full machcsl build with recording on filled 600 Gi (J5b2, linux2693-capture-v8wf7, 25 Dec)
cpu=60 memory=240Gi scratch=1200Gi deadline=43200 klass=default
while [ $# -gt 0 ]; do
  case $1 in
    --aa) aa=true; shift; continue ;;
    --dry-run) dry=true; shift; continue ;;
    --kernel-facts) kernel_facts=true; shift; continue ;;
  esac
  [ $# -ge 2 ] || die "$1 takes a value"
  case $1 in
    --run) run=$2 ;;
    --base) base=$2 ;;
    --head) head=$2 ;;
    --rev) rev=$2 ;;
    --target) targets+=("$2") ;;
    --toolchain) toolchain=$2 ;;
    --toolchain-from) toolchain_from=$2 ;;
    --overlay) overlay=$2 ;;
    --patch) patches+=("$2") ;;
    --step) steps+=("$2") ;;
    --source-from) source_from=$2 ;;
    --exts) exts=$2 ;;
    --env) envs+=("$2") ;;
    --cpu) cpu=$2 ;;
    --memory) memory=$2 ;;
    --scratch) scratch=$2 ;;
    --deadline) deadline=$2 ;;
    --class) klass=$2 ;;
    --phases) phases=$2 ;;
    --profile) profile=$2 ;;
    --edit) edit=$2 ;;
    *) die "unknown argument '$1' (see the header of $0)" ;;
  esac
  shift 2
done
[ -n "$rev" ] || die 'give --rev REV, the lean4 commit whose toolchain builds'
if [ -n "$run" ]; then
  [ -z "$base$head" ] || die 'give --run RUN or --base SHA --head SHA, not both'
  [[ $run =~ ^[0-9]+$ ]] || die "--run $run is not a run id"
else
  [ -n "$base" ] && [ -n "$head" ] || die 'give --run RUN, or --base SHA and --head SHA'
  [ ${#targets[@]} -gt 0 ] || die '--base and --head need --target MODULE'
fi
case $source_from in store|github) ;; *) die "--source-from $source_from: store or github" ;; esac
case $klass in default|spot) ;; *) die "--class $klass: default or spot" ;; esac
case $toolchain_from in release|tree) ;; *) die "--toolchain-from $toolchain_from: release or tree" ;; esac
[[ $overlay =~ ^([0-9a-f]{40})\.\.([0-9a-f]{40})$ ]] || die "--overlay $overlay is not BASE..TIP of full commit hashes"
overlay_base=${BASH_REMATCH[1]} overlay_tip=${BASH_REMATCH[2]}
case $phases in base,head|head|base) ;; *) die "--phases $phases: base,head, head or base" ;; esac
[ "$aa" = false ] || [[ $phases == *head* ]] || die '--aa needs the head phase'
[ -z "$profile" ] || [[ $profile =~ ^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*$ ]] ||
  die "--profile $profile is not a module name"
[ -z "$edit" ] || [[ $edit =~ ^[A-Za-z0-9_][A-Za-z0-9_./-]*\.lean$ && /$edit/ != */../* ]] ||
  die "--edit $edit is not the path of a Lean file inside the tree"
[ -z "$edit" ] || [[ $phases == base* ]] || die '--edit needs the base phase'
for p in "${patches[@]+"${patches[@]}"}"; do
  [[ $p == *=* && ${p%%=*} != /* && /${p%%=*}/ != */../* ]] || die "--patch $p is not DIR=FILE with DIR inside the tree"
  [ -f "${p#*=}" ] || die "--patch $p: no file ${p#*=}"
done
for p in "${steps[@]+"${steps[@]}"}"; do
  [[ $p =~ ^[a-z0-9][a-z0-9-]*=.+ ]] || die "--step $p is not NAME=DIFF with NAME of a-z, 0-9 and -"
  [ -f "${p#*=}" ] || die "--step $p: no file ${p#*=}"
done
[ ${#steps[@]} -eq 0 ] || [[ $phases == base* ]] || die '--step needs the base phase'
[[ $deadline =~ ^[0-9]+$ ]] || die "--deadline $deadline is not a number of seconds"
for e in "${envs[@]+"${envs[@]}"}"; do [[ $e == [A-Za-z_]*=* ]] || die "--env $e is not K=V"; done
[ ${#envs[@]} -gt 0 ] || envs=(LAKE_USAGE_CUTOFF=true)
session=${CAPTURE_SESSION:-${OMP_SESSION_ID:-}}
[ -n "$session" ] || die 'no session owns the Job: set CAPTURE_SESSION (or OMP_SESSION_ID)'
title=${CAPTURE_SESSION_TITLE:-LINUX-2693 usage capture}
rev=$(git -C "$HERE" rev-parse --verify --quiet "$rev^{commit}") || die "--rev: no commit $rev in $HERE's repository"
rev12=${rev:0:12}

. "$HERE/lib.sh"
work=$(mktemp -d "${TMPDIR:-/tmp}/usage-capture-submit.XXXXXX")
trap 'rm -rf "$work"' EXIT

# The run's commits and targets: the LINUX-4034 chain harness's store holds one base-head pair per run it built, and
# each stored base phase names the targets it built
own_targets=false
if [ -n "$run" ]; then
  mapfile -t pairs < <(gcloud storage ls "$(gs "$TESTER/$run/")" 2>/dev/null |
    sed -n 's#.*/\([0-9a-f]\{40\}-[0-9a-f]\{40\}\)/$#\1#p')
  [ ${#pairs[@]} -eq 1 ] ||
    die "$(gs "$TESTER/$run/") names ${#pairs[@]} base-head pairs, not one: give --base --head --target"
  base=${pairs[0]%-*} head=${pairs[0]#*-}
  gcloud storage ls "$(gs "$TESTER/$run/${pairs[0]}/*/*/*/base/result.json")" > "$work/results.txt" 2>/dev/null || true
  n=0
  while read -r url; do n=$((n + 1)); gcloud storage cat "$url" > "$work/result-$n.json"; done < "$work/results.txt"
  python3 - "$work"/result-*.json > "$work/run-targets.txt" <<'PY' ||
import json, os, sys
seen = set()
for path in sys.argv[1:]:
    if os.path.isfile(path):
        r = json.load(open(path))
        seen.add((tuple(sorted(r['targets'])), tuple(sorted(r.get('base_targets') or r['targets']))))
if len(seen) != 1:
    sys.exit(f'{len(seen)} distinct target lists in the stored base phases')
(t, b), = seen
if t != b:
    sys.exit('the stored base phase built other targets than its head')
print('\n'.join(t))
PY
    die "cannot read run $run's targets from $(gs "$TESTER/$run/${pairs[0]}/"): give --target"
  mapfile -t run_targets < "$work/run-targets.txt"
  if [ ${#targets[@]} -eq 0 ]; then
    targets=("${run_targets[@]}")
  fi
  [ "$(printf '%s\n' "${targets[@]}" | sort -u)" = "$(printf '%s\n' "${run_targets[@]}" | sort -u)" ] && own_targets=true
fi
for c in "$base" "$head"; do [[ $c =~ ^[0-9a-f]{40}$ ]] || die "$c is not a full commit hash"; done
mapfile -t targets < <(printf '%s\n' "${targets[@]}" | sort -u)
tdigest=$(printf '%s\n' "${targets[@]}" | sha256sum | cut -c1-8)
if [ -n "$run" ]; then
  corpus=$run
  [ "$own_targets" = true ] || corpus=$run.t$tdigest
else
  corpus=${base:0:12}-${head:0:12}.t$tdigest
fi
# The patches, stored under in/ by their SHA-256
: > "$work/patches.tsv"
for p in "${patches[@]+"${patches[@]}"}"; do
  psha=$(sha256sum < "${p#*=}" | cut -c1-64)
  pobj=$IN/patches/$psha.diff
  exists "$pobj" || gcloud storage cp -q "${p#*=}" "$(gs "$pobj")"
  printf '%s\t%s\t%s\t%s\n' "${p%%=*}" "$pobj" "$(describe "$pobj" generation)" "$psha" >> "$work/patches.tsv"
done
[ ! -s "$work/patches.tsv" ] || corpus=$corpus.p$(cut -f1,4 "$work/patches.tsv" | sort | sha256sum | cut -c1-8)
# the edit series, in order, stored as the patches are
: > "$work/steps.tsv"
for p in "${steps[@]+"${steps[@]}"}"; do
  psha=$(sha256sum < "${p#*=}" | cut -c1-64)
  pobj=$IN/patches/$psha.diff
  exists "$pobj" || gcloud storage cp -q "${p#*=}" "$(gs "$pobj")"
  printf '%s\t%s\t%s\t%s\n' "${p%%=*}" "$pobj" "$(describe "$pobj" generation)" "$psha" >> "$work/steps.tsv"
done
[ ! -s "$work/steps.tsv" ] || corpus=$corpus.s$(cut -f1,4 "$work/steps.tsv" | sha256sum | cut -c1-8)
[ "$kernel_facts" = false ] || corpus=$corpus.kf
[ "$phases" = base,head ] || corpus=$corpus.h$phases
[ -z "$profile" ] || corpus=$corpus.r$(printf '%s' "$profile" | sha256sum | cut -c1-8)
[ -z "$edit" ] || corpus=$corpus.e$(printf '%s' "$edit" | sha256sum | cut -c1-8)
# the pod's size changes every time figure: two captures of one tree on other CPU counts must not share a prefix
[ "$cpu" = 60 ] || corpus=$corpus.c$cpu

# The compatibility overlay: the range's commits in order, each with its mode and its diff under in/. The first submit
# of a range stores its diffs and in/overlay/BASE-TIP.json from CAPTURE_MACHCSL_REPO; later ones read that JSON.
ocache=$IN/overlay/$overlay_base-$overlay_tip.json
if exists "$ocache"; then
  gcloud storage cat "$(gs "$ocache")" > "$work/overlay.json"
else
  repo=${CAPTURE_MACHCSL_REPO:-}
  [ -n "$repo" ] ||
    die "the overlay $overlay is not stored under $(gs "$IN/overlay/") yet: set CAPTURE_MACHCSL_REPO to a clone of machcsl-riscv that holds it"
  mgit() {  # GIT-ARGS: git in the clone, with read access to machcsl-riscv for the blobs a blobless clone lacks
    agent-secrets GITHUB_READ --target theorem-labs/machcsl-riscv \
      --reason "LINUX-2693 usage capture: the compatibility overlay's diffs" -- sh -c '
export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0= GIT_CONFIG_KEY_1=credential.helper \
  GIT_CONFIG_VALUE_1="!f() { echo username=x-access-token; echo \"password=\$GITHUB_READ\"; }; f"
exec git "$@"' sh -C "$repo" "$@" 2> >(grep -v '^agent-secrets: ' >&2)
  }
  mgit merge-base --is-ancestor "$overlay_base" "$overlay_tip" ||
    die "the overlay's base $overlay_base is not an ancestor of its tip $overlay_tip in $repo"
  [ -z "$(mgit rev-list --merges "$overlay")" ] || die "the overlay $overlay holds a merge"
  : > "$work/overlay.tsv"
  for c in $(mgit rev-list --reverse "$overlay"); do
    # a commit that changes machcsl's own Lean sources (not lakefile.lean, not vendor/) is the checked rewrite
    # (overlay.py); any other is a patch
    own=$(mgit diff --no-renames --name-only "$c^" "$c" | awk '{s = /\.lean$/ && !/^vendor\// && $0 != "lakefile.lean"}
      s {o++} !s {p++} END {print (o && p) ? "mixed" : o ? "rewrite" : "patch"}')
    [ "$own" != mixed ] || die "the overlay's commit $c changes machcsl's own Lean sources and other files"
    mgit diff --no-renames --binary --full-index "$c^" "$c" > "$work/overlay-$c.diff"
    [ "$own" = patch ] || python3 "$HERE/overlay.py" rules "$work/overlay-$c.diff" > /dev/null ||
      die "the overlay's commit $c is no checked rewrite overlay.py can apply"
    dsha=$(sha256sum < "$work/overlay-$c.diff" | cut -c1-64)
    dobj=$IN/patches/$dsha.diff
    exists "$dobj" || gcloud storage cp -q "$work/overlay-$c.diff" "$(gs "$dobj")"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$c" "$own" "$dobj" "$(describe "$dobj" generation)" "$dsha" \
      "$(mgit log -n 1 --format=%s "$c")" >> "$work/overlay.tsv"
  done
  [ -s "$work/overlay.tsv" ] || die "the overlay $overlay holds no commit"
  mgit show "$overlay_base:lake-manifest.json" > "$work/overlay-base-manifest.json"
  python3 - "$overlay_base" "$overlay_tip" "$work/overlay.tsv" "$work/overlay-base-manifest.json" > "$work/overlay.json" <<'PY'
import json, sys
base, tip, tsv, manifest = sys.argv[1:]
pins = [p.get('rev') for p in json.load(open(manifest))['packages'] if p['name'] == 'batteries']
if len(pins) != 1 or not pins[0]:
    sys.exit(f'the overlay base {base} pins no Batteries commit in lake-manifest.json')
commits = [dict(zip(('sha', 'mode', 'object', 'generation', 'sha256', 'subject'), l.split('\t', 5)))
           for l in open(tsv).read().splitlines()]
json.dump({'base': base, 'tip': tip, 'batteries_rev': pins[0], 'commits': commits}, sys.stdout, indent=1)
PY
  gcloud storage cp -q "$work/overlay.json" "$(gs "$ocache")"
fi
# The overlay's identity: of its ordered commit list, each with its mode, the rewrite with the SHA-256 of overlay.py
python3 - "$work/overlay.json" "$(sha256sum < "$HERE/overlay.py" | cut -c1-64)" > "$work/overlay-full.json" <<'PY'
import hashlib, json, sys
o, rewriter = json.load(open(sys.argv[1])), sys.argv[2]
o['list'] = [f"{c['sha']} {c['mode']}" + (f' overlay.py:{rewriter}' if c['mode'] == 'rewrite' else '') for c in o['commits']]
o['identity'] = hashlib.sha256(''.join(line + '\n' for line in o['list']).encode()).hexdigest()[:12]
json.dump(o, sys.stdout, indent=1)
PY
overlay12=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["identity"])' "$work/overlay-full.json")
prefix=$OUTROOT/$corpus/$rev12/$overlay12
! exists "$prefix/summary.json" ||
  die "$(gs "$prefix/summary.json") exists: this corpus was captured with $rev12 and overlay $overlay12"
# a running capture of the same prefix (the Job's annotation theorem.dev/output) would have its objects overwritten
busy=$(kubectl -n builds-linux get jobs -o json | python3 -c 'import json, sys
for j in json.load(sys.stdin)["items"]:
    done = {c["type"] for c in j.get("status", {}).get("conditions", []) if c["status"] == "True"} & {"Complete", "Failed"}
    if j["metadata"].get("annotations", {}).get("theorem.dev/output") == sys.argv[1] and not done:
        print(j["metadata"]["name"])' "$prefix") || die "cannot list the Jobs of builds-linux to check $(gs "$prefix") is free"
[ -z "$busy" ] || die "Job $busy is capturing to $(gs "$prefix") now"

# The toolchain, copied into in/ (a build Job reads no out/ object). Of the toolchains release-integration builds of REV
# uploaded, a `main` Job's (the one Lean's full suite ran on) comes first, then the newest; with --toolchain-from tree,
# when there is none, the newest fast-loop tree of REV (its stage 1 is under src/build/release/stage1).
tc_kind=given
if [ -z "$toolchain" ]; then
  tc_kind=release-integration
  gcloud storage ls "$(gs "out/linux/release-integration/$rev/build/*/*/toolchain-receipt.json")" \
    > "$work/receipts.txt" 2>/dev/null || : > "$work/receipts.txt"
  if [ ! -s "$work/receipts.txt" ] && [ "$toolchain_from" = tree ]; then
    tc_kind=fast-loop-tree
    gcloud storage ls "$(gs "out/linux/release-integration/$rev/trees/*.json")" > "$work/receipts.txt" 2>/dev/null ||
      : > "$work/receipts.txt"
  fi
  [ -s "$work/receipts.txt" ] ||
    die "no release-integration build of $rev uploaded a toolchain: give --toolchain, or --toolchain-from tree"
  while read -r url; do gcloud storage cat "$url"; echo; done < "$work/receipts.txt" > "$work/receipts.jsonl"
  toolchain=$(python3 -c 'import json, sys
rs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
r = max(rs, key=lambda r: ("/release-integration-main-" in r["object"], int(r["generation"])))
print(r["object"] + "@" + r["generation"] + "#" + r["sha256"])' "$work/receipts.jsonl")
fi
[[ $toolchain =~ ^([^@#]+)@([0-9]+)#([0-9a-f]{64})$ ]] || die "--toolchain $toolchain is not OBJECT@GENERATION#SHA256"
tc_obj=${BASH_REMATCH[1]} tc_gen=${BASH_REMATCH[2]} tc_sha=${BASH_REMATCH[3]}
if [[ $tc_obj != in/* ]]; then
  copy=$IN/toolchains/$rev/${tc_sha:0:16}.tar.zst
  exists "$copy" || gcloud storage cp -q "$(gs "$tc_obj")#$tc_gen" "$(gs "$copy")"
  [ "$(describe "$copy" size)" = "$(gcloud storage objects describe "$(gs "$tc_obj")#$tc_gen" --format='value(size)')" ] ||
    die "the copy $copy of $tc_obj has another size"
  tc_obj=$copy tc_gen=$(describe "$copy" generation)
fi

base_obj=$(src_obj "$base")
head_obj=$(src_obj "$head")

# The KernelFacts package of each side's kernel-input digest, under in/ (kernel_facts.py)
: > "$work/kernel-facts.tsv"
if [ "$kernel_facts" = true ]; then
  for side in ${phases//,/ }; do
    obj=$base_obj sha=$base
    [ "$side" = head ] && obj=$head_obj sha=$head
    kf_key "$obj" "$work/kf-$side"
    kdigest=$(cat "$work/kf-$side/digest")
    package=$(kf_package "$kdigest") ||
      die "no KernelFacts package for the kernel-input digest $kdigest of $sha: run kernel_facts_submit.sh --commit $sha"
    printf '%s\t%s\t%s\n' "$side" "$kdigest" "$package" | tr ' ' '\t' >> "$work/kernel-facts.tsv"
  done
fi

mkdir -p "${CAPTURE_RUNS:-${TMPDIR:-/tmp}/usage-capture}"
RUN_DIR=$(mktemp -d "${CAPTURE_RUNS:-${TMPDIR:-/tmp}/usage-capture}/$corpus-$rev12-$overlay12.XXXXXX")
printf '%s\n' "${targets[@]}" > "$work/targets.txt"
printf '%s\n' "${envs[@]}" > "$work/envs.txt"
env RUN="$run" CORPUS="$corpus" BASE="$base" HEAD="$head" REV="$rev" AA="$aa" PHASES="$phases" PROFILE="$profile" \
  EDIT="$edit" EXTS="$exts" \
  TC_OBJ="$tc_obj" TC_GEN="$tc_gen" TC_SHA="$tc_sha" BASE_OBJ="$base_obj" BASE_GEN="$(describe "$base_obj" generation)" \
  BASE_SIZE="$(describe "$base_obj" size)" HEAD_OBJ="$head_obj" HEAD_GEN="$(describe "$head_obj" generation)" \
  HEAD_SIZE="$(describe "$head_obj" size)" SOURCE_FROM="$source_from" PREFIX="$prefix" SESSION="$session" \
  TITLE="$title" CPU="$cpu" MEMORY="$memory" SCRATCH="$scratch" DEADLINE="$deadline" CLASS="$klass" TC_KIND="$tc_kind" \
  python3 - "$work/targets.txt" "$work/envs.txt" "$work/patches.tsv" "$work/kernel-facts.tsv" "$work/overlay-full.json" \
  "$RUN_DIR/inputs.json" "$work/steps.tsv" <<'PY'
import json, os, sys
e = os.environ
targets, envs, patches, kernel_facts, overlay, out, steps = sys.argv[1:]
inputs = {
    'purpose': "LINUX-2693 usage capture: cold builds of a machcsl-riscv run's base and head (and A/A) with one toolchain",
    'run': e['RUN'] or None, 'corpus': e['CORPUS'], 'base': e['BASE'], 'head': e['HEAD'],
    'targets': open(targets).read().split(), 'rev': e['REV'], 'rev12': e['REV'][:12], 'aa': e['AA'] == 'true',
    'phases': e['PHASES'].split(','), 'profile': e['PROFILE'] or None, 'edit': e['EDIT'] or None,
    'exts': e['EXTS'].split(),
    'build_env': dict(line.split('=', 1) for line in open(envs).read().splitlines() if line),
    'toolchain': {'object': e['TC_OBJ'], 'generation': e['TC_GEN'], 'sha256': e['TC_SHA'], 'kind': e['TC_KIND']},
    'patches': [dict(zip(('dir', 'object', 'generation', 'sha256'), line.split('\t')))
                for line in open(patches).read().splitlines() if line],
    'steps': [dict(zip(('name', 'object', 'generation', 'sha256'), line.split('\t')))
              for line in open(steps).read().splitlines() if line],
    'sources': {side: {'object': e[f'{p}_OBJ'], 'generation': e[f'{p}_GEN'], 'size': e[f'{p}_SIZE']}
                for side, p in (('base', 'BASE'), ('head', 'HEAD'))},
    'overlay': json.load(open(overlay)),
    'source_from': e['SOURCE_FROM'], 'output_prefix': e['PREFIX'],
    'kernel_facts': {line.split('\t')[0]: dict(zip(('digest', 'object', 'generation', 'sha256'), line.split('\t')[1:]))
                     for line in open(kernel_facts).read().splitlines() if line},
    'session': {'id': e['SESSION'], 'title': e['TITLE']},
    'size': {'cpu': e['CPU'], 'memory': e['MEMORY'], 'scratch': e['SCRATCH'], 'deadline': int(e['DEADLINE']),
             'class': e['CLASS'],
             'note': 'LINUX-4034 tester, run 50703316034: a full cold build took 1 h 42 min on 64 vCPUs, 2 h 25 min on 48'},
}
for side, s in inputs['sources'].items():
    if not (s['generation'] and s['size']):
        sys.exit(f'the {side} source {s["object"]} has no generation or size')
json.dump(inputs, open(out, 'w'), indent=1, sort_keys=True)
PY

mkdir "$RUN_DIR/scripts"
cp "$HERE/job.sh" "$HERE/truth.py" "$HERE/kernel_facts.py" "$HERE/overlay.py" "$RUN_DIR/inputs.json" "$RUN_DIR/scripts/"
tar -C "$RUN_DIR/scripts" --sort=name --mtime=1970-01-01 --owner=0 --group=0 -cf - job.sh truth.py kernel_facts.py \
  overlay.py inputs.json | gzip -n > "$RUN_DIR/scripts.tar.gz"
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
