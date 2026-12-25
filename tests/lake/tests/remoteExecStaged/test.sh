#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# A module whose compile on the build service reads a file of the action's input root that Lake did not hand it (a
# file declared in `build-remote.json` outside the module's `needs`) does not qualify for a Lake reuse key.
# Each service request carries the declared files and the action's digests decide whether to execute it. Each case
# builds once, changes one thing, and builds again. The module prints what it read.
#   declared  T.D reads `data/input.txt`, which `build-remote.json` declares for it; the file changes alone
#   source    T.S reads `src/T/A.lean`, the source of its import, which `importSources` stages; a comment-only edit of
#             T.A, which leaves T.A's digests as they were, so the decision alone would keep T.S
#   removed   T.D's declaration of `data/input.txt` is removed (the file stays), so the input root lacks it
#   added     T.P probes `data/flag`, which exists but no declaration names (the input root lacks it); a declaration of
#             it is added
#   held      T.D's compile reads `data/input.txt` (`one`), and the file changes (`two`) after the service ran the
#             action and before it answered (FAKE_ANSWER_BARRIER)
#   shared    a second tree, with `data/input.txt` changed and the first tree's Lake cache, builds T.D: it must not
#             restore the first tree's outputs without the service deciding
# Each is GAP when the second build printed the value of the first state, NO GAP when it printed the new one (the
# module's request went to the service again), INVALID otherwise. Three controls must hold, with no request for the
# module in the second build (else RESENT):
#   handed    T.R reads only `data/handed.txt`, a file its library `needs`, which the request hands it: kept, and its
#             record known (else NOT KNOWN). (A compile-time read of its own source is not keyed: Lake's source hash
#             leaves out line endings, which a read of its bytes sees; LINUX-2693.)
#   imports   T.I imports T.A and reads nothing at compile time: kept, also after an unused edit of T.A (by its decision)
#   unread    T.U has a declared file `data/unread.txt` that it never reads; the file changes alone: kept

source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh

make_staged() {
  local tree=$1
  make_pkg "$tree" staged
  printf 'needs = ["handed"]\n\n[[input_file]]\nname = "handed"\npath = "data/handed.txt"\n' >> "$tree/lakefile.toml"
  write_a "$tree"
  mkdir -p "$tree/data"
  printf 'handed\n' > "$tree/data/handed.txt"
  printf 'one\n' > "$tree/data/input.txt"
  printf 'unread one\n' > "$tree/data/unread.txt"
  printf 'flag\n' > "$tree/data/flag"
  cat > "$tree/build-remote.json" <<'JSON'
{"moduleInputs": {"T.D": {"files": ["data/input.txt"]}, "T.S": {"importSources": true},
                  "T.U": {"files": ["data/unread.txt"]}}}
JSON
  cat > "$tree/T/D.lean" <<'LEAN'
/-! Reads `data/input.txt`, which only its declaration puts in the action's input root, or `missing` without it. -/
#eval show IO Unit from do
  let p : System.FilePath := "data/input.txt"
  let v ← if ← p.pathExists then IO.FS.readFile p else pure "missing"
  IO.println s!"STAGED-VALUE: {v.trimAscii.copy}"
def d : Nat := 1
LEAN
  cat > "$tree/T/S.lean" <<'LEAN'
import T.A
/-! Prints the length of the source of its import `T.A`, which only `importSources` puts in the input root. -/
#eval show IO Unit from do
  IO.println s!"STAGED-VALUE: {(← IO.FS.readFile "src/T/A.lean").length}"
def s : Nat := a + 1
LEAN
  cat > "$tree/T/P.lean" <<'LEAN'
/-! Probes `data/flag`, which the input root holds only with a declaration. -/
#eval show IO Unit from do
  IO.println s!"STAGED-VALUE: {if ← System.FilePath.pathExists "data/flag" then "present" else "absent"}"
def p : Nat := 1
LEAN
  cat > "$tree/T/R.lean" <<'LEAN'
/-! Prints `data/handed.txt`, a file its library needs, which the request hands it. -/
#eval show IO Unit from do
  IO.println s!"STAGED-VALUE: {(← IO.FS.readFile "data/handed.txt").trimAscii.copy}"
def r : Nat := 1
LEAN
  printf 'import T.A\n/-! Imports `T.A` and reads nothing at compile time. -/\ndef i : Nat := a + 1\n' > "$tree/T/I.lean"
  printf '/-! Has a declared file that it never reads. -/\ndef u : Nat := 1\n' > "$tree/T/U.lean"
}

# The value the build LABEL printed last (a kept module replays the value of its last compile)
value() {
  { grep -o 'STAGED-VALUE: .*' "$W/$1.out" || true; } | tail -n 1 | cut -d' ' -f2-
}

results=()
report() {  # report CASE FIRST SECOND NEW LABEL MODULE: the second build's value against the first and the new one
  local case=$1 first=$2 second=$3 new=$4 label=$5 mod=$6 status
  if [ -z "$first" ] || [ "$first" = "$new" ] || [ -z "$second" ]; then status=INVALID
  elif [ "$second" = "$first" ]; then status=GAP
  elif [ "$second" = "$new" ] && run_targets "$label" | grep -qx "$mod"; then status="NO GAP"
  else status=INVALID
  fi
  echo "LAYER1-RESULT[$case]: $status: first=$first second=$second new=$new; second build's $mod:" \
    "$({ remote_results "$label" | grep " $mod\$" || true; } | tr '\n' ' ')"
  results+=("$case=$status")
}

control() {  # control CASE LABEL MODULE: no run request for MODULE in the build LABEL
  local case=$1 label=$2 mod=$3 status=KEPT reqs
  reqs=$(run_targets "$label") || return
  if grep -qx "$mod" <<< "$reqs"; then status=RESENT; fi
  echo "LAYER1-RESULT[$case]: $status: requests of $label: $(tr '\n' ' ' <<< "$reqs")"
  results+=("$case=$status")
}

# fresh_case NAME: a tree of its own, with its own Lake cache and service store
fresh_case() {
  T=$W/$1
  export LAKE_CACHE_DIR="$T.cache" FAKE_CAS="$T.cas"
  make_staged "$T"
}

# declared
fresh_case declared
remote_build declared-1 "$T" T.D:elabArts
first=$(value declared-1)
test_exp "$first" = one
printf 'two\n' > "$T/data/input.txt"
remote_build declared-2 "$T" T.D:elabArts
report declared "$first" "$(value declared-2)" two declared-2 T.D

# source
fresh_case source
remote_build source-1 "$T" T.S:elabArts
first=$(value source-1)
test_exp "$first" = "$(wc -c < "$T/T/A.lean" | tr -d ' ')"
printf '\n-- a comment, which changes no declaration\n' >> "$T/T/A.lean"
new=$(wc -c < "$T/T/A.lean" | tr -d ' ')
remote_build source-2 "$T" T.S:elabArts
report source "$first" "$(value source-2)" "$new" source-2 T.S

# removed
fresh_case removed
remote_build removed-1 "$T" T.D:elabArts
first=$(value removed-1)
test_exp "$first" = one
printf '{"moduleInputs": {"T.S": {"importSources": true}, "T.U": {"files": ["data/unread.txt"]}}}\n' > "$T/build-remote.json"
remote_build removed-2 "$T" T.D:elabArts
report removed "$first" "$(value removed-2)" missing removed-2 T.D

# added
fresh_case added
remote_build added-1 "$T" T.P:elabArts
first=$(value added-1)
test_exp "$first" = absent
printf '{"moduleInputs": {"T.D": {"files": ["data/input.txt"]}, "T.P": {"files": ["data/flag"]}}}\n' \
  > "$T/build-remote.json"
remote_build added-2 "$T" T.P:elabArts
report added "$first" "$(value added-2)" present added-2 T.P

# held: the file changes after the service ran the action and before it answered
fresh_case held
FAKE_ANSWER_BARRIER="$W/held" FAKE_ANSWER_BARRIER_TARGET=T.D remote_build held-1 "$T" T.D:elabArts &
pid=$!
await_marker "$W/held.ran" "$pid"
printf 'two\n' > "$T/data/input.txt"
touch "$W/held.answer"
wait "$pid"
first=$(value held-1)
test_exp "$first" = one
remote_build held-2 "$T" T.D:elabArts
report held "$first" "$(value held-2)" two held-2 T.D

# shared: the second tree has the first tree's Lake cache, written by its service build
fresh_case shared
export LAKE_ARTIFACT_CACHE=true
remote_build shared-1 "$T" T.D:elabArts
first=$(value shared-1)
test_exp "$first" = one
make_staged "$W/shared-b"
printf 'two\n' > "$W/shared-b/data/input.txt"
remote_build shared-2 "$W/shared-b" T.D:elabArts
report shared "$first" "$(value shared-2)" two shared-2 T.D
export LAKE_ARTIFACT_CACHE=false

# handed: nothing changes
fresh_case handed
remote_build handed-1 "$T" T.R:elabArts
test_cmd_eq T.R run_targets handed-1
test_exp "$(value handed-1)" = handed
remote_build handed-2 "$T" T.R:elabArts
test_exp "$(value handed-2)" = handed
control handed handed-2 T.R
if grep -q '"known":true' "$T/$OUT/R.reads.json" 2>/dev/null; then results+=("handed-record=KEPT")
else echo "LAYER1-RESULT[handed-record]: NOT KNOWN: $(cat "$T/$OUT/R.reads.json" 2>&1)"; results+=("handed-record=NOT KNOWN")
fi

# imports: nothing changes, then an unused edit of T.A
fresh_case imports
remote_build imports-1 "$T" T.I:elabArts
test_cmd_eq $'T.A\nT.I' run_targets imports-1
remote_build imports-2 "$T" T.I:elabArts
control imports imports-2 T.I
unused_edit "$T"
remote_build imports-3 "$T" T.I:elabArts
control imports-unused imports-3 T.I
if usage_kept "$(decisions imports-3)" T.I; then results+=("imports-decision=KEPT")
else results+=("imports-decision=NOT KEPT"); fi

# unread: the declared file that T.U never reads changes alone
fresh_case unread
remote_build unread-1 "$T" T.U:elabArts
test_cmd_eq T.U run_targets unread-1
printf 'unread two\n' > "$T/data/unread.txt"
remote_build unread-2 "$T" T.U:elabArts
control unread unread-2 T.U

echo "LAYER1-SUMMARY: [$(printf '"%s", ' "${results[@]}" | sed 's/, $//')]"
ok=1
for r in "${results[@]}"; do
  case "$r" in *="NO GAP"|*=KEPT) ;; *) ok=0 ;; esac
done
[ "$ok" = 1 ]
