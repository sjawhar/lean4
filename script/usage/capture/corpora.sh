#!/usr/bin/env bash
# corpora.sh --rev REV [--toolchain-from release|tree] [--aa-all] [--dry-run]: the captures of the replay's five runs
# (plan task 2.3: PR runs 50703316034, 50704076149 and 50701751475, merge-queue runs 50028394843 and 50037287061), one
# Job each through submit.sh, each with the run's own targets, base and head, at 60 CPU, 320 GiB and a 600 GiB scratch
# on demand. The A/A build runs for 50703316034, the run captured with one before; --aa-all gives every run one. Prints
# one line per run, `RUN<TAB>CORPUS<TAB>JOB` (JOB `dry-run` with --dry-run), the corpus path being what
# ../replay/submit.sh --corpus takes; a run submit.sh refuses prints `RUN<TAB>refused<TAB>WHY` and the others go on.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
RUNS=(50703316034 50704076149 50701751475 50028394843 50037287061)
AA_RUNS=(50703316034)
rev='' toolchain_from=release aa_all=false dry=()
while [ $# -gt 0 ]; do
  case $1 in
    --rev) rev=${2:-}; shift 2 ;;
    --toolchain-from) toolchain_from=${2:-}; shift 2 ;;
    --aa-all) aa_all=true; shift ;;
    --dry-run) dry=(--dry-run); shift ;;
    *) echo "corpora.sh: unknown argument '$1' (see the header of $0)" >&2; exit 2 ;;
  esac
done
[ -n "$rev" ] || { echo 'corpora.sh: give --rev REV' >&2; exit 2; }
for run in "${RUNS[@]}"; do
  aa=()
  if [ "$aa_all" = true ] || [[ " ${AA_RUNS[*]} " == *" $run "* ]]; then aa=(--aa); fi
  log=$(mktemp "${TMPDIR:-/tmp}/corpora-$run.XXXXXX")
  if "$HERE/submit.sh" --run "$run" --rev "$rev" --toolchain-from "$toolchain_from" "${aa[@]+"${aa[@]}"}" \
      --cpu 60 --memory 320Gi --scratch 600Gi --class default "${dry[@]+"${dry[@]}"}" > "$log" 2>&1; then
    # the run directory submit.sh prints last is CORPUS-REV12-OVERLAY12.XXXXXX
    name=$(basename "$(tail -n 1 "$log")")
    name=${name%.*} overlay12=${name##*-} rest=${name%-*}
    corpus=capture/${rest%-*}/${rest##*-}/$overlay12
    job=$(sed -n 's#^created \(job.batch/[^ ]*\) in .*#\1#p' "$log" | tail -n 1)
    printf '%s\t%s\t%s\n' "$run" "$corpus" "${job:-dry-run}"
  else
    printf '%s\trefused\t%s\n' "$run" "$(grep -v '^Warning' "$log" | tail -n 1)"
  fi
done
