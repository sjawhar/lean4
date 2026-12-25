#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
source ../remoteExec/typed-needs.sh
export LAKE_REMOTE_EXEC_LAZY=1

records() {
  local tree=$1 mod stem
  shift
  for mod; do
    stem="$tree/.lake/build/lib/lean/${mod//.//}"
    test_exp -s "$stem.qtrace"
    test_exp -s "$stem.qcontrib"
    test_cmd typed_reads "$stem.reads.json" known
    test_cmd entry_binds "$(usage_store)" "$tree" "$mod"
  done
}

# K-2: finish the producer's question records while leaving unrelated C held.
seed_chain
fresh_chain removed
records "$W/removed" "${chain[@]}"
held_only "$W/removed" T.B
unused_edit "$W/removed"
remote_build rebuilt-a "$W/removed" T.A
match_text 'executed T.A' <(remote_results rebuilt-a)
records "$W/removed" T.A
key=$(remote_digest "$W/removed" T.A olean)
test_exp -s "$FAKE_CAS/${key%%/*}"
rm "$W/removed/$OUT/A.olean"
remote_build keep-after-fetch "$W/removed" -v T.C
test_cmd usage_kept "$(decisions keep-after-fetch)" T.B
test_cmd cmp "$FAKE_CAS/${key%%/*}" "$W/removed/$OUT/A.olean"
test_cmd "$PYTHON" - "$W/keep-after-fetch.requests" "$key" <<'PY'
import json, sys

rows = [json.loads(line) for line in open(sys.argv[1])]
assert sum(f['digest'] == sys.argv[2]
           for r in rows if r.get('method') == 'materialize' for f in r['params']['files']) == 1, rows
assert not any(r.get('method') == 'run' and r['params']['target'] in ('T.A', 'T.B') for r in rows), rows
PY

# K-1b: the new contribution is available to B's decision in the same build.
fresh_chain same-build
unused_edit "$W/same-build"
printf '\ndef otherUnused : Nat := 0\n' >> "$W/same-build/T/A.lean"
remote_build keep-same-build "$W/same-build" -v T.C
test_cmd_eq T.A run_targets keep-same-build
test_cmd usage_kept "$(decisions keep-same-build)" T.B
match_text 'kept T.B' <(remote_results keep-same-build)
records "$W/same-build" T.A

# K-3: service cache results publish usable records; an unused edit keeps B.
(
  export FAKE_CAS="$W/cached-keep-cas" LAKE_CACHE_DIR="$W/k3-seed-cache"
  make_chain "$W/k3-seed"
  LAKE_REMOTE_EXEC_LAZY=0 remote_build cached-prime "$W/k3-seed" T.B
  fresh_chain cached-keep T.B
  test_cmd_eq $'cached T.A\ncached T.B' remote_results cached-keep
  records "$W/cached-keep" T.A T.B
  LAKE_REMOTE_EXEC_LAZY=0 remote_build cached-read "$W/cached-keep" +T.B:olean
  cp "$W/cached-keep/$OUT/B.olean" "$W/cached-B.olean"
  unused_edit "$W/cached-keep"
  remote_build cached-edit "$W/cached-keep" T.B
  test_cmd_eq T.A run_targets cached-edit
  test_cmd_eq $'executed T.A\nkept T.B' remote_results cached-edit
  test_cmd usage_kept "$(decisions cached-edit)" T.B
  test_cmd usage_trace_kept "$W/cached-keep/$OUT/B.trace"
  test_cmd cmp "$W/cached-B.olean" "$W/cached-keep/$OUT/B.olean"
)

# K-4: eager and lazy paths ask the same questions of a module-system import.
for mode in 0 1; do (
  tree="$W/modsys-$mode"
  export FAKE_CAS="$W/modsys-$mode-cas" LAKE_CACHE_DIR="$W/modsys-$mode-cache" LAKE_REMOTE_EXEC_LAZY=$mode
  make_records "$tree"
  printf 'import M\ndef b : Nat := m\n' > "$tree/T/B.lean"
  remote_build "modsys-$mode" "$tree" T.B
  test_cmd_eq $'M\nT.B' run_targets "modsys-$mode"
  printf '\npublic def extra : Nat := 0\n' >> "$tree/M.lean"
  remote_build "modsys-edit-$mode" "$tree" -v T.B
  result=$(usage_decision "$(decisions "modsys-edit-$mode")" T.B verdict)
  test_exp "$result" = keep -o "$result" = compile
  printf '%s\n' "$result" > "$W/modsys-$mode.verdict"
  LAKE_REMOTE_EXEC_LAZY=0 remote_build "modsys-read-$mode" "$tree" +T.B:olean
); done
test_cmd cmp "$W/modsys-0.verdict" "$W/modsys-1.verdict"
test_cmd cmp "$W/modsys-0/$OUT/B.olean" "$W/modsys-1/$OUT/B.olean"

# K-5: remove the exact mapping while retaining a verified usage entry.
export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
fresh_chain index-built T.B
unused_edit "$W/index-built"
remote_build index-keep "$W/index-built" -v T.B
test_cmd usage_kept "$(decisions index-keep)" T.B
cp -r "$W/index-built-cache" "$W/index-cache"
export LAKE_CACHE_DIR="$W/index-cache"
mapping="$LAKE_CACHE_DIR/outputs/cutoff/$(dep_hash "$W/index-built/$OUT/B.trace").json"
test_exp -s "$mapping"
rm "$mapping"
usage_has_entry "$(usage_store)" T.B
make_chain "$W/index-fresh"
unused_edit "$W/index-fresh"
remote_build index-hit "$W/index-fresh" -v T.B
test_cmd usage_kept "$(decisions index-hit)" T.B
test_cmd usage_trace_kept "$W/index-fresh/$OUT/B.trace"
test_cmd_eq '' remote_results index-hit executed
test_cmd_eq '' remote_results index-hit cached
