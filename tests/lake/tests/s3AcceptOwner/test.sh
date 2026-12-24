#!/usr/bin/env bash
# S3 acceptance, scenario "owner tries" (LINUX-2693 slice S3). The owner's `#eval` that folds every constant, in a
# library whose `leanOptions` set `usage.strict = true`, fails `lake build` with exactly the `allConsts` error at the
# command's position, once, and leaves no `.olean`; the same source in a library without the option builds. A failed
# strict build fails again when run again. A library that turns strict mode on after a non-strict build of the same
# source compiles it again and fails (the option is part of the compile's identity), so the non-strict entry is never
# kept for the strict compile; turned off again, it builds; turned on again, it fails again.
source ../common.sh

./clean.sh
export LAKE_ARTIFACT_CACHE=false
export LAKE_CACHE_DIR=$PWD/.cache

failures=0
ok() { echo "ok: $*"; }
bad() { echo "FAILURE: $*"; failures=$((failures + 1)); }

src() {
  printf '%s\n' 'import Lean' 'open Lean' 'def before : Nat := 1' \
    '#eval do let env ← getEnv; return env.constants.fold (fun n _ _ => n + 1) 0' 'def after : Nat := 2'
}
for m in StrictLib Loose Toggle; do src > "$m.lean"; done

# run LABEL ARGS...: `lake ARGS...` with its output in LABEL.out and its decisions in LABEL.dec; sets `rc`.
run() {
  local label=$1
  shift
  rc=0
  LAKE_USAGE_DECISIONS=$PWD/$label.dec "$LAKE" "$@" > "$label.out" 2>&1 || rc=$?
  echo "--- $label: lake $* (exit $rc)"
  cat "$label.out"
}

# strict_fails LABEL MODULE: the run failed with exactly one strict-mode error, the owner's `allConsts` error at line 4,
# column 0 of MODULE.
strict_fails() {
  local label=$1 m=$2 n
  if [ "$rc" != 0 ]; then ok "$label: lake build failed"; else bad "$label: lake build succeeded"; fi
  n=$(grep -c 'usage\.strict:' "$label.out" || true)
  if [ "$n" = 1 ]; then ok "$label: one usage.strict line"; else bad "$label: $n usage.strict lines, want 1"; fi
  if grep -qE "^error: (\./)*$m\.lean:4:0: usage\.strict: this command reads every imported constant \(allConsts\)$" \
      "$label.out"; then
    ok "$label: the allConsts error at $m.lean:4:0"
  else
    bad "$label: no line 'error: ./$m.lean:4:0: usage.strict: this command reads every imported constant (allConsts)'"
  fi
}

# verdict LABEL MODULE WANT: MODULE's decision in LABEL.dec has verdict WANT.
verdict() {
  local got
  got=$(usage_decision "$PWD/$1.dec" "$2" verdict) || :
  if [ "$got" = "$3" ]; then ok "$1: $2 verdict $3"; else bad "$1: $2 verdict '$got', want $3"; fi
}

# The strict library, twice.
for label in strict1 strict2; do
  run $label build StrictLib
  strict_fails $label StrictLib
  if [ -e .lake/build/lib/lean/StrictLib.olean ]; then bad "$label: StrictLib.olean written"
  else ok "$label: no StrictLib.olean"; fi
done

# The same source without the option.
run loose build Loose
if [ "$rc" = 0 ]; then ok "loose: lake build succeeded"; else bad "loose: lake build failed"; fi
if grep -q 'usage\.strict' loose.out; then bad "loose: a usage.strict line"; else ok "loose: no usage.strict line"; fi
if [ -e .lake/build/lib/lean/Loose.olean ]; then ok "loose: Loose.olean written"; else bad "loose: no Loose.olean"; fi
if grep -qE 'Loose\.lean:4:0: [0-9]+$' loose.out; then ok "loose: the #eval printed its count"
else echo "note: loose: no info line with the #eval's count (Lake did not print it)"; fi

# Strict mode turned on after a non-strict build of the same source, off again, on again.
run toggle1 build Toggle
if [ "$rc" = 0 ]; then ok "toggle1: non-strict build succeeded"; else bad "toggle1: non-strict build failed"; fi
run toggle2 -R -Kstrict=1 build Toggle
strict_fails toggle2 Toggle
verdict toggle2 Toggle compile
run toggle3 -R build Toggle
if [ "$rc" = 0 ]; then ok "toggle3: non-strict build succeeded"; else bad "toggle3: non-strict build failed"; fi
run toggle4 -R -Kstrict=1 build Toggle
strict_fails toggle4 Toggle
verdict toggle4 Toggle compile

echo "SUMMARY: $failures failures"
[ "$failures" = 0 ]
