#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# A compile on the build service is keyed by the rule of a local one (LINUX-2693, layer 1; `ModuleReads.classify`):
# an observation is keyed only if its spelling, normalized lexically against the record's `cwd` (the action's input
# root), is a file Lake handed the action, whose bytes the action's input digests hold; what the compile allocates in
# its output directories is scratch; anything else leaves the module with no key, so the next build in service mode
# sends its request again (the service's action digest decides). The fake stages `lean-remote.json` as the client does,
# so the input root also holds files Lake did not hand. Each module of library `T` is one case; the library `needs`
# `data/keyed.txt`, which Lake hands every compile of `T`. The first build compiles them all; then `data/input.txt`
# changes, which no key holds, and the second build runs. Rows:
#   undeclared  T.D reads `data/input.txt`, which only its `lean-remote.json` declaration stages: no key, so the second
#               build sends T.D again and prints `two` (NO GAP); a kept T.D replays `one` (GAP)
#   metadata    T.Mt calls `System.FilePath.metadata` on the handed `data/keyed.txt`: no key (NO KEY), else KEPT
#   listing     T.L lists `data`: no key (NO KEY), else KEPT
#   lookup      T.F probes `data/absent.txt`, which is not there: no key (NO KEY), else KEPT
#   handed      (control) T.R reads the handed `data/keyed.txt`: its verdict is known and the second build sends
#               nothing for it (KEPT), else RESENT or NOT KNOWN
#   scratch     (control) T.S writes and reads a file of its own (`IO.FS.withTempFile`): KEPT, else RESENT
# The script exits 0 when undeclared is NO GAP, metadata, listing and lookup are NO KEY, and the controls are KEPT.

source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh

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
cat > "$tree/T/Mt.lean" <<'LEAN'
/-! Looks up the metadata of the handed `data/keyed.txt`. -/
#eval show IO Unit from do discard <| System.FilePath.metadata "data/keyed.txt"
def svcMt : Nat := 1
LEAN
cat > "$tree/T/L.lean" <<'LEAN'
/-! Lists `data`. -/
#eval show IO Unit from do discard <| System.FilePath.readDir "data"
def svcL : Nat := 1
LEAN
cat > "$tree/T/F.lean" <<'LEAN'
/-! Probes `data/absent.txt`, which is not there. -/
#eval show IO Unit from do discard <| System.FilePath.pathExists "data/absent.txt"
def svcF : Nat := 1
LEAN
cat > "$tree/T/R.lean" <<'LEAN'
/-! Reads the handed `data/keyed.txt`. -/
#eval show IO Unit from do IO.println s!"SVC-KEYED: {(← IO.FS.readFile "data/keyed.txt").trimAscii.copy}"
def svcR : Nat := 1
LEAN
cat > "$tree/T/S.lean" <<'LEAN'
/-! Writes and reads a file of its own. -/
#eval show IO Unit from do
  IO.FS.withTempFile fun h p => do
    h.putStrLn "scratch"; h.flush
    discard <| IO.FS.readFile p
def svcS : Nat := 1
LEAN

targets=(T.D T.Mt T.L T.F T.R T.S)
remote_build b1 "$tree" "${targets[@]}"
printf 'two\n' > "$tree/data/input.txt"
rc=0
remote_build b2 "$tree" "${targets[@]}" || rc=$?
test_exp $rc = 0
sent=$(run_targets b2 | sort -u | tr '\n' ' ')
echo "second build sent: $sent"
was_sent() { case " $sent " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

results=()
if ! was_sent T.D && grep -q 'SVC-VALUE: one' "$W/b2.out"; then
  results+=("undeclared: GAP (T.D kept, replaying the value of the first state)")
elif was_sent T.D && grep -q 'SVC-VALUE: two' "$W/b2.out"; then
  results+=("undeclared: NO GAP")
else
  results+=("undeclared: INVALID (sent: $(was_sent T.D && echo yes || echo no))")
fi
for c in metadata:T.Mt listing:T.L lookup:T.F; do
  if was_sent "${c#*:}"; then results+=("${c%%:*}: NO KEY"); else results+=("${c%%:*}: KEPT"); fi
done
if was_sent T.R; then results+=("handed: RESENT")
elif ! grep -q '"known":true' "$tree/$OUT/R.reads.json"; then results+=("handed: NOT KNOWN")
else results+=("handed: KEPT"); fi
if was_sent T.S; then results+=("scratch: RESENT"); else results+=("scratch: KEPT"); fi
for m in D Mt L F R S; do echo "verdict T.$m: $(cat "$tree/$OUT/$m.reads.json" 2>/dev/null)"; done

echo "LAYER1-SUMMARY: [$(printf '"%s", ' "${results[@]}" | sed 's/, $//')]"
ok=1
for r in "${results[@]}"; do
  case "$r" in
    "undeclared: NO GAP"|"metadata: NO KEY"|"listing: NO KEY"|"lookup: NO KEY"|"handed: KEPT"|"scratch: KEPT") ;;
    *) ok=0 ;;
  esac
done
[ "$ok" = 1 ]
