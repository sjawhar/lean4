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

# The limit ends a Lake that waits for a file forever. It is no speed requirement.
probe() {
  local label=$1; shift
  timeout -k 5 60 env LD_PRELOAD="$PRELOAD" STARTUP_PROBE_LOG="$PWD/$label.json" "$LAKE" -d project "$@"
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

# The importer opens none of these files, so only the early reads can wait for one or read it without end.
# Every case runs, so that one log shows each that fails.
failed=()
special() {
  local label=$1 path=$2
  STARTUP_PROBE_SPECIAL="$path" test_cmd_eq 'ABD:AB:C' probe "$label" run check || failed+=("$label")
}

mv fixtures/StartupB.lean fixtures/StartupB.source
mkfifo fixtures/StartupB.fifo
ln fixtures/StartupB.fifo fixtures/StartupB.lean
special fifo-source "$PWD/fixtures/StartupB.lean"
rm fixtures/StartupB.lean

mv fixtures/StartupA.lean fixtures/StartupA.source
ln -s StartupA.source fixtures/StartupA.lean
ln -s StartupB.fifo fixtures/StartupB.lean
special linked-source "$PWD/fixtures/StartupB.fifo"
rm fixtures/StartupA.lean fixtures/StartupB.lean
mv fixtures/StartupA.source fixtures/StartupA.lean

cp fixtures/StartupB.source fixtures/StartupB.lean
STARTUP_PROBE_REPLACEMENT="$PWD/fixtures/StartupB.fifo" special replaced-source "$PWD/fixtures/StartupB.lean"
rm -f fixtures/StartupB.fifo fixtures/StartupB.lean
mv fixtures/StartupB.source fixtures/StartupB.lean

# `StartupB` is no `module`, so these files are not parts of it.
mkfifo artifacts/StartupB.olean.server artifacts/StartupB.olean.private artifacts/StartupB.ir
special fifo-parts "$PWD/artifacts/StartupB.olean.server"
rm artifacts/StartupB.olean.server artifacts/StartupB.olean.private artifacts/StartupB.ir

ln -s /dev/zero artifacts/StartupB.olean.private
special endless-part /dev/zero
rm artifacts/StartupB.olean.private

if [ "${#failed[@]}" -ne 0 ]; then
  echo "FAILURE: special-file cases: ${failed[*]}"
  exit 1
fi

LEAN_SRC_PATH="$PWD/shadow:$PWD/fixtures" test_cmd_eq 'ABD:AB:C' probe precedence run check
python3 check.py reads "$SYSROOT"
