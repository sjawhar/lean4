#!/usr/bin/env bash
source ../common.sh

if [ "$UNAME" != Linux ]; then
  echo "SKIPPED: configuration import safety observation requires Linux /proc and RTLD_NEXT"
  exit 0
fi

./clean.sh
LAKE=$(realpath "$(command -v "$LAKE")")
SYSROOT=$(realpath "$("$LAKE" env printenv LEAN_SYSROOT)")
copy_to_work ReadProbe.c Safety.lean fixtures.py check.py
cd -- "$(pwd -P)"
python3 fixtures.py

export LEAN_PATH="$PWD/artifacts:$SYSROOT/lib/lean"
export LEAN_SRC_PATH="$PWD/fixtures"
export LAKE_CONFIG=""
for i in $(seq -w 0 16); do
  (cd fixtures && test_cmd "$SYSROOT/bin/lean" "Safe$i.lean" -o "../artifacts/Safe$i.olean")
done
for mod in SafeLeaf SafeModule; do
  (cd fixtures && test_cmd "$SYSROOT/bin/lean" -Dcompiler.postponeCompile=false "$mod.lean" -o "../artifacts/$mod.olean")
done
python3 check.py fixtures

test_cmd "$SYSROOT/bin/lean" Safety.lean -c Safety.c
test_cmd cc -shared -fPIC -pthread -I"$SYSROOT/include" -o read-probe.so ReadProbe.c -ldl
# Preloading exposes the task hooks; PIC avoids copy relocations of Lean's -Bsymbolic globals.
test_cmd cc -fPIC -I"$SYSROOT/include" -o safety Safety.c -Wl,--no-as-needed "$PWD/read-probe.so" \
  -L"$SYSROOT/lib/lean" -lLake_shared -lleanshared -lleanshared_2 -lleanshared_1 -lInit_shared \
  -Wl,-rpath,"$PWD:$SYSROOT/lib/lean" -pthread -ldl -lm

# The limit ends a loader that waits for a file forever, after the observer's own 60 s guard.
run_case() {
  local label=$1 mode=$2
  rm -rf project/.lake
  timeout -k 5 120 env LD_PRELOAD="$PWD/read-probe.so" LD_LIBRARY_PATH="$SYSROOT/lib/lean" \
    SAFETY_ARTIFACT_ROOT="$PWD/artifacts" SAFETY_SYSROOT="$SYSROOT" \
    SAFETY_LOG="$PWD/$label.json" ./safety "$mode" "$SYSROOT" "$PWD/project"
}

test_cmd run_case normal normal > normal.out 2>&1 || { cat normal.out; exit 1; }
cat normal.out
test_cmd run_case cancel cancel > cancel.out 2>&1 || { cat cancel.out; exit 1; }
cat cancel.out

cp artifacts/SafeModule.olean.private artifacts/SafeModule.olean.private.saved
printf 'CORRUPT_SIDECAR_PAYLOAD' > artifacts/SafeModule.olean.private
if run_case malformed normal > malformed.out 2>&1; then
  mv artifacts/SafeModule.olean.private.saved artifacts/SafeModule.olean.private
  cat malformed.out
  echo "FAILURE: malformed authoritative sidecar was accepted"
  exit 1
else
  rc=$?
fi
mv artifacts/SafeModule.olean.private.saved artifacts/SafeModule.olean.private
cat malformed.out
test_exp "$rc" -eq 1

# This case stops before any import, so only the early reads can wait for one of these files.
for i in $(seq -w 0 16); do
  mv "fixtures/Safe$i.lean" "fixtures/Safe$i.source"
  mkfifo "fixtures/Safe$i.lean" "artifacts/Safe$i.olean.server"
done
failed=()
test_cmd run_case cancel-special cancel > cancel-special.out 2>&1 || failed+=(cancel-special)
cat cancel-special.out
for i in $(seq -w 0 16); do
  rm "fixtures/Safe$i.lean" "artifacts/Safe$i.olean.server"
  mv "fixtures/Safe$i.source" "fixtures/Safe$i.lean"
done

# The importer would wait for a FIFO `.olean` or `.ir.sig`, so these cases call the early reads alone.
files=(fixtures/SafeSpecial.lean)
for part in olean olean.server olean.private ir.sig ir; do
  files+=("artifacts/SafeSpecial.$part")
done
run_direct() {
  timeout -k 5 60 env LD_PRELOAD="$PWD/read-probe.so" LD_LIBRARY_PATH="$SYSROOT/lib/lean" \
    SAFETY_LOG="$PWD/$1.json" ./safety direct "$SYSROOT" "$PWD/project"
}
for label in regular linked special replaced; do
  for file in "${files[@]}"; do
    case $label in
      regular) echo prelude > "$file" ;;
      linked) echo prelude > "$file.target"; ln -s "${file##*/}.target" "$file" ;;
      special) mkfifo "$file" ;;
      replaced) echo prelude > "$file"; mkfifo "$file.fifo" ;;
    esac
  done
  test_cmd run_direct "$label" > "$label.out" 2>&1 || failed+=("$label")
  cat "$label.out"
  for file in "${files[@]}"; do
    rm -f "$file" "$file.target" "$file.fifo"
  done
done
if [ "${#failed[@]}" -ne 0 ]; then
  echo "FAILURE: special-file cases: ${failed[*]}"
  exit 1
fi

python3 check.py
