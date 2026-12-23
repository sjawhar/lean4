#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# The service's read record decides the key of a compile on the build service (`Module.serviceReads`), so Lake takes
# only the bytes that the run's record names for it, by their full SHA-256 and size (LINUX-2693, decision 2 of the port
# of #28). Rows, each in a tree of its own:
#   forged-lazy  with `LAKE_REMOTE_EXEC_LAZY=1`, T.D reads `data/input.txt`, which only its `lean-remote.json`
#            declaration stages, so its own record leaves it with no key. The answer of T.D's hash action carries in
#            place of that record (`records/reads`) other bytes under its digest: the same record with no observation
#            (`FAKE_READS_TARGET=T.D:forged`)
#   forged-eager  the same with the setting off, where the result's read record is materialized: the materialize of
#            its digest writes those other bytes (`FAKE_READS_TARGET=T.D:forged-eager`)
#            For both, Lake must not take the forged bytes: T.D's read record is the one its digest names, whose first
#            observation is the undeclared read of `data/input.txt`, or none (its verdict not known, no usage key),
#            and after `data/input.txt` changes T.D is sent again (NO KEY). A Lake that parses the forged bytes keys
#            T.D and keeps it (KEPT: the defect), or holds a record other than the digest's (FORGED RECORD)
#   control  T.R reads the handed `data/keyed.txt`, and its record has the bytes its digest names: its verdict is known
#            and the second build sends nothing for it (KEPT), else RESENT or NOT KNOWN.
# The script exits 0 when both forged rows are NO KEY and control is KEPT.

source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
# Lake's cache records what it publishes
export LAKE_ARTIFACT_CACHE=true

# row NAME LAZY MODE: the forged row NAME (and, with LAZY 1, the control) in a tree of its own
results=()
row() {
local name=$1 lazy=$2 mode=$3
export LAKE_REMOTE_EXEC_LAZY=$lazy FAKE_CAS="$W/$name-cas" LAKE_CACHE_DIR="$W/$name-cache"
tree="$W/$name"
make_pkg "$tree" svc
cat >> "$tree/lakefile.toml" <<'TOML'
needs = ["keyed"]

[[input_file]]
name = "keyed"
path = "data/keyed.txt"
text = false
TOML
mkdir -p "$tree/data"
printf 'one\n' > "$tree/data/input.txt"
printf 'keyed\n' > "$tree/data/keyed.txt"
cat > "$tree/lean-remote.json" <<'JSON'
{"moduleInputs": {"T.D": {"files": ["data/input.txt"]}}}
JSON
cat > "$tree/T/D.lean" <<'LEAN'
/-! Reads `data/input.txt`, which only its `lean-remote.json` declaration puts in the action's input root. -/
#eval show IO Unit from do
  IO.println s!"SVC-VALUE: {(← IO.FS.readFile "data/input.txt").trimAscii.copy}"
def svcD : Nat := 1
LEAN
cat > "$tree/T/R.lean" <<'LEAN'
/-! Reads the handed `data/keyed.txt`. -/
#eval show IO Unit from do IO.println s!"SVC-KEYED: {(← IO.FS.readFile "data/keyed.txt").trimAscii.copy}"
def svcR : Nat := 1
LEAN

FAKE_READS_TARGET=T.D:$mode remote_build $name-1 "$tree" T.D T.R
cp "$tree/$OUT/D.reads.json" "$W/$name-D.reads.json" 2>/dev/null || echo '{}' > "$W/$name-D.reads.json"
local d_key=none
if [ -e "$tree/$OUT/D.usekey" ] || usepack_has "$tree/$OUT/D.usepack" k; then d_key=present; fi
printf 'two\n' > "$tree/data/input.txt"
local rc=0
remote_build $name-2 "$tree" T.D T.R || rc=$?
test_exp $rc = 0
local sent
sent=$(run_targets $name-2 | sort -u | tr '\n' ' ')
echo "$name: second build sent: $sent"
was_sent() { case " $sent " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
if ! was_sent T.D; then results+=("$name: KEPT (T.D was keyed on the forged record)")
elif ! grep -q '"first":\["[^"]*/data/input.txt","open"\]' "$W/$name-D.reads.json" && \
    grep -q '"known":true' "$W/$name-D.reads.json"; then
  results+=("$name: FORGED RECORD (verdict $(cat "$W/$name-D.reads.json"))")
elif grep -q '"known":true' "$W/$name-D.reads.json" || [ $d_key = present ]; then
  results+=("$name: KEYED (verdict $(cat "$W/$name-D.reads.json"), usage key $d_key)")
else results+=("$name: NO KEY"); fi
echo "$name: verdict T.D after the first build: $(cat "$W/$name-D.reads.json")"
if [ "$lazy" = 1 ]; then
  if was_sent T.R; then results+=("control: RESENT")
  elif ! grep -q '"known":true' "$tree/$OUT/R.reads.json"; then results+=("control: NOT KNOWN")
  else results+=("control: KEPT"); fi
  echo "verdict T.R: $(cat "$tree/$OUT/R.reads.json" 2>/dev/null)"
fi
}
row forged-lazy 1 forged
row forged-eager 0 forged-eager

echo "READS-DIGEST-SUMMARY: [$(printf '"%s", ' "${results[@]}" | sed 's/, $//')]"
[ "${results[0]}" = "forged-lazy: NO KEY" ] && [ "${results[1]}" = "control: KEPT" ] && [ "${results[2]}" = "forged-eager: NO KEY" ]
