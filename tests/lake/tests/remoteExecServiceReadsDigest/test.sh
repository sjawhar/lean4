#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# The service's read record decides the key of a compile on the build service (`Module.serviceReads`), so Lake takes
# only the bytes that the run's record names for it, by their full SHA-256 and size (LINUX-2693, decision 2 of the port
# of #28). Rows:
#   forged   T.D reads `data/input.txt`, which only its `lean-remote.json` declaration stages, so its own record leaves
#            it with no key. The answer of T.D's hash action carries in place of that record (`records/reads`) other
#            bytes under its digest: the same record with no observation (`FAKE_READS_TARGET=T.D:forged`). Lake must
#            not take them: T.D's read record is the one its digest names, whose first observation is the undeclared
#            read of `data/input.txt` (its verdict not known, no usage key), and after `data/input.txt` changes T.D is
#            sent again (NO KEY). A Lake that parses the forged bytes keys T.D and keeps it (KEPT: the defect), or holds
#            a record other than the digest's (FORGED RECORD).
#   control  T.R reads the handed `data/keyed.txt`, and its record has the bytes its digest names: its verdict is known
#            and the second build sends nothing for it (KEPT), else RESENT or NOT KNOWN.
# The script exits 0 when forged is NO KEY and control is KEPT.

source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
# Lake's cache records what it publishes
export LAKE_ARTIFACT_CACHE=true

tree="$W/svc"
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

FAKE_READS_TARGET=T.D:forged remote_build b1 "$tree" T.D T.R
cp "$tree/$OUT/D.reads.json" "$W/b1-D.reads.json"
d_key=none
if [ -e "$tree/$OUT/D.usekey" ] || usepack_has "$tree/$OUT/D.usepack" k; then d_key=present; fi
printf 'two\n' > "$tree/data/input.txt"
rc=0
remote_build b2 "$tree" T.D T.R || rc=$?
test_exp $rc = 0
sent=$(run_targets b2 | sort -u | tr '\n' ' ')
echo "second build sent: $sent"
was_sent() { case " $sent " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

results=()
if ! was_sent T.D; then results+=("forged: KEPT (T.D was keyed on the forged record)")
elif ! grep -q '"first":\["[^"]*/data/input.txt","open"\]' "$W/b1-D.reads.json"; then
  results+=("forged: FORGED RECORD (verdict $(cat "$W/b1-D.reads.json"))")
elif grep -q '"known":true' "$W/b1-D.reads.json" || [ $d_key = present ]; then
  results+=("forged: KEYED (verdict $(cat "$W/b1-D.reads.json"), usage key $d_key)")
else results+=("forged: NO KEY"); fi
if was_sent T.R; then results+=("control: RESENT")
elif ! grep -q '"known":true' "$tree/$OUT/R.reads.json"; then results+=("control: NOT KNOWN")
else results+=("control: KEPT"); fi
echo "verdict T.D after the first build: $(cat "$W/b1-D.reads.json")"
echo "verdict T.R: $(cat "$tree/$OUT/R.reads.json" 2>/dev/null)"

echo "READS-DIGEST-SUMMARY: [$(printf '"%s", ' "${results[@]}" | sed 's/, $//')]"
[ "${results[0]}" = "forged: NO KEY" ] && [ "${results[1]}" = "control: KEPT" ]
