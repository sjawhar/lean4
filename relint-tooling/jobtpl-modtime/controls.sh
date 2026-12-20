#!/usr/bin/env bash
# controls.sh REV [NAME...]: for each removal control of mutations.py (default: all), commits REV with that check removed
# (a local commit on no branch, in a scratch worktree that is removed afterwards) and submits a build Job of it that runs
# the control's test directories. Prints `NAME COMMIT RUN_DIR TESTS CASES...` per control; the control holds when each
# named case fails.
set -euo pipefail
J=$(cd "$(dirname "$0")" && pwd)
REV=$(git -C /work/lean4 rev-parse "$1^{commit}")
shift
names=${*:-$(python3 "$J/mutations.py" --list | cut -d' ' -f1)}
wt=$(mktemp -d /work/lean4-cutmod-ctl.XXXX)
git -C /work/lean4 worktree add -q --detach "$wt" "$REV"
trap 'git -C /work/lean4 worktree remove --force "$wt"' EXIT
for name in $names; do
  git -C "$wt" checkout -q --detach "$REV"
  python3 "$J/mutations.py" "$wt" "$name"
  git -C "$wt" -c user.name='Sami Jawhar' -c user.email=sami@thecybermonk.com commit -qam "control: $name (not for merge)"
  c=$(git -C "$wt" rev-parse HEAD)
  line=$(python3 "$J/mutations.py" --list | awk -v n="$name" '$1 == n { $1 = ""; print }')
  # a test entry `ctest:REGEX` is a CTest regex (CTEST_REGEX); the others are Lake test directories (TESTS)
  tests=$(echo "$line" | awk '{ print $1 }' | tr , '\n' | grep -v '^ctest:' | tr '\n' ' ' || true)
  regex=$(echo "$line" | awk '{ print $1 }' | tr , '\n' | sed -n 's/^ctest://p' | paste -sd'|' || true)
  run=$(TESTS="$tests" CTEST_REGEX="$regex" TEST_PARALLEL=4 "$J/submit.sh" build "$c" 2>/dev/null | tail -1)
  echo "$name $c $run $line"
done
