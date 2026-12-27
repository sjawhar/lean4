#!/usr/bin/env bash
source ../common.sh

if [ "$UNAME" != Linux ]; then
  echo "SKIPPED: configuration import read observation requires Linux /proc and LD_PRELOAD"
  exit 0
fi

./clean.sh
LAKE=$(realpath "$(command -v "$LAKE")")
SYSROOT=$(realpath "$("$LAKE" env printenv LEAN_SYSROOT)")
copy_to_work ReadProbe.c fixtures.py check.py project
python3 fixtures.py
mkdir artifacts
test_cmd cc -shared -fPIC -pthread -o read-probe.so ReadProbe.c -ldl
export LEAN_PATH="$PWD/artifacts:$SYSROOT/lib/lean"
export LEAN_SRC_PATH="$PWD/fixtures"
export LAKE_CONFIG=""
for module in StartupD StartupA StartupB StartupC StartupE; do
  (cd fixtures && test_cmd "$SYSROOT/bin/lean" "$module.lean" -o "../artifacts/$module.olean")
done
export STARTUP_PROBE_A="$PWD/artifacts/StartupA.olean"
export STARTUP_PROBE_B="$PWD/artifacts/StartupB.olean"
export STARTUP_PROBE_C="$PWD/artifacts/StartupC.olean"
export STARTUP_PROBE_D="$PWD/artifacts/StartupD.olean"
export STARTUP_PROBE_E="$PWD/artifacts/StartupE.olean"
export STARTUP_PROBE_FALLBACK="$SYSROOT/lib/lean/Init/Prelude.olean"
PRELOAD="$PWD/read-probe.so"
export STARTUP_PROBE_EXE="$LAKE"
export STARTUP_PROBE_READS_FROM=device

probe() {
  local label=$1; shift
  env LD_PRELOAD="$PRELOAD" STARTUP_PROBE_LOG="$PWD/$label.json" "$LAKE" -d project "$@"
}

test_run -d project update
rm -rf project/.lake/config
STARTUP_PROBE_GATE=1 test_cmd_eq 'ABD:AB:C' probe fresh run check
python3 check.py snapshot project/.lake/config snapshot.json
STARTUP_PROBE_GATE=1 test_cmd_eq 'ABD:AB:C' probe cached run check
python3 check.py unchanged project/.lake/config snapshot.json

STARTUP_PROBE_READS_FROM=memory test_cmd_eq 'ABD:AB:C' probe in-memory run check

mv fixtures/StartupB.lean fixtures/StartupB.source
test_cmd_eq 'ABD:AB:C' probe missing-source run check
mv fixtures/StartupB.source fixtures/StartupB.lean
cp fixtures/StartupA.lean fixtures/StartupA.source
printf 'import StartupGhost\n' > fixtures/StartupA.lean
test_cmd_eq 'ABD:AB:C' probe stale-source run check
mv fixtures/StartupA.source fixtures/StartupA.lean

mv artifacts/StartupD.olean artifacts/StartupD.saved
if probe missing-artifact run check > missing-artifact.out 2>&1; then
  cat missing-artifact.out
  echo 'FAILURE: a missing authoritative artifact was accepted'
  exit 1
fi
cat missing-artifact.out
match_text StartupD missing-artifact.out
mv artifacts/StartupD.saved artifacts/StartupD.olean

LEAN_SRC_PATH="$PWD/shadow:$PWD/fixtures" test_cmd_eq 'ABD:AB:C' probe precedence run check
python3 check.py reads "$SYSROOT"
