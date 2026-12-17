#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
export LAKE_USAGE_CUTOFF=1 LAKE_USAGE_CUTOFF_TRACE=1 LAKE_REMOTE_EXEC_LAZY=1

# K-2: a remote result must finish its usage pack immediately, fetching only its `.usage` and `.resolved`.
cutoff_outputs() {
  local tree=$1
  shift
  collect_record_parts "$tree" "$W/cutoff-parts" "$@"
  lazy_check cutoff "$tree" "$W/cutoff-parts" "$@"
}

seed_chain
fresh_chain removed
cutoff_outputs "$W/removed" "${chain[@]}"
unused_edit "$W/removed"
remote_build rebuilt-a "$W/removed" T.A
match_text 'executed T.A' <(remote_results rebuilt-a)
cutoff_outputs "$W/removed" T.A
# The decisions of B and C take A's file digest from A's record: no output of A is fetched.
remote_build keep-after-fetch "$W/removed" -v T.C
no_match_pat 'lib/lean/T/A\.' <(materialized keep-after-fetch)
no_match_pat '^T\.(A|B)!?$' <(module_runs keep-after-fetch)

# K-1b: the job that rewrites A must publish the usepack before B checks it.
fresh_chain same-build
unused_edit "$W/same-build"
printf '\ndef otherUnused : Nat := 0\n' >> "$W/same-build/T/A.lean"
remote_build keep-same-build "$W/same-build" -v T.C
match_text 'executed T.A' <(remote_results keep-same-build)
no_match_pat '^T\.B!?$' <(module_runs keep-same-build)
for label in keep-after-fetch keep-same-build; do
  match_text 'kept T.B' <(remote_results "$label" kept)
  match_text 'usage cutoff: decision T.B' "$W/$label.out"
done
cutoff_outputs "$W/removed" "${chain[@]}"
cutoff_outputs "$W/same-build" "${chain[@]}"

# K-3: reuse the cache-hit and subsequent keep assertions from remoteExecUsageKeep.
(
  export FAKE_CAS="$W/cached-keep-cas"
  make_chain "$W/k3-seed"
  LAKE_REMOTE_EXEC_LAZY=0 remote_build cached-prime "$W/k3-seed" T.B
  fresh_chain cached-keep T.B
  test_cmd_eq $'cached T.A\ncached T.B' remote_results cached-keep
  cp "$W/cached-keep/$OUT/B.trace" "$W/old-B.trace"
  unused_edit "$W/cached-keep"
  remote_build cached-edit "$W/cached-keep" T.B
  test_cmd_eq T.A module_runs cached-edit
  test_cmd_eq $'executed T.A\nkept T.B' remote_results cached-edit
  lazy_check same-record "$W/old-B.trace" "$W/cached-keep/$OUT/B.trace" "$W/cached-edit.jsonl" T.B
  cutoff_outputs "$W/cached-keep" T.A T.B
)

# K-4: B is a non-module-system importer of M. An M edit makes B check the module-system parts.
for mode in 0 1; do (
  tree="$W/modsys-$mode"
  export FAKE_CAS="$W/modsys-$mode-cas" LAKE_CACHE_DIR="$W/modsys-$mode-cache"
  make_records "$tree"
  printf 'import M\n/-! A plain importer of a module-system module. -/\ndef b : Nat := m\n' > "$tree/T/B.lean"
  LAKE_REMOTE_EXEC_LAZY=$mode remote_build "modsys-$mode" "$tree" T.B
  printf '\npublic def extra : Nat := 0\n' >> "$tree/M.lean"
  LAKE_REMOTE_EXEC_LAZY=$mode remote_build "modsys-edit-$mode" "$tree" -v T.B
  match_text 'usage cutoff: decision T.B' "$W/modsys-edit-$mode.out"
); done
test_cmd_eq "$(remote_results modsys-edit-0)" remote_results modsys-edit-1
# The lazy decision takes the file digests of M's module-system files from M's record, without fetching them.
for spec in "${module_imports[@]}"; do
  no_match_text "lib/lean/M.${spec#*:}" <(materialized modsys-edit-1)
done
lazy_check trace-payload "$W/modsys-0" "$W/modsys-1" M

# K-5: share a cache containing the edited A. Remove only B's exact mapping to prove that
# the third tree takes the usage-index branch, not the ordinary cache-hit branch.
export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
fresh_chain index-built T.B
unused_edit "$W/index-built"
remote_build index-keep "$W/index-built" -v T.B
match_text 'kept T.B' <(remote_results index-keep)
cp -r "$W/index-built-cache" "$W/index-cache"
export LAKE_CACHE_DIR="$W/index-cache"
rm "$LAKE_CACHE_DIR/outputs/cutoff/$(dep_hash "$W/index-built/$OUT/B.trace").json"
make_chain "$W/index-fresh"
unused_edit "$W/index-fresh"
remote_build index-hit "$W/index-fresh" -v T.B
match_text 'usage index: restored' "$W/index-hit.out"
match_text 'kept T.B' <(remote_results index-hit)
# The hit sends no module action; it may ask the cached hash action for the restored `.olean`'s file digest.
test_cmd_eq '' lazy_check runs "$W/index-hit.requests" LeanModule
cutoff_outputs "$W/index-fresh" T.A T.B
no_match_text quarantine "$W/index-hit.out"

# K-6: with the cutoff on, a lazy build fetches no `.olean`, and its usage keys equal an eager build's.
(
  unset LAKE_ARTIFACT_CACHE LAKE_RESTORE_ARTIFACTS
  export FAKE_CAS="$W/keys-cas"
  new_chain keys-eager
  LAKE_REMOTE_EXEC_LAZY=0 remote_build keys-eager "$W/keys-eager" T.C
  collect_record_parts "$W/keys-eager" "$W/keys-eager-parts" "${chain[@]}"
  new_chain keys-lazy
  remote_build keys-lazy "$W/keys-lazy" T.C
  no_match_pat '\.olean' <(materialized keys-lazy)
  cutoff_outputs "$W/keys-lazy" "${chain[@]}"
  collect_record_parts "$W/keys-lazy" "$W/keys-lazy-parts" "${chain[@]}"
  lazy_check same-keys "$W/keys-eager-parts" "$W/keys-lazy-parts" "${chain[@]}"
  # A later build of the lazy tree keeps B from the records, again without fetching an `.olean`.
  unused_edit "$W/keys-lazy"
  remote_build keys-lazy-edit "$W/keys-lazy" -v T.C
  match_text 'executed T.A' <(remote_results keys-lazy-edit)
  match_text 'kept T.B' <(remote_results keys-lazy-edit kept)
  no_match_pat '\.olean' <(materialized keys-lazy-edit)
)

# K-7: with LAKE_USAGE_CUTOFF unset, as by default, the usage cutoff never runs in service mode.
# LAKE_USAGE_CUTOFF_TRACE stays set, so a decision would print its line: after A's unused edit, no
# decision is made, B executes, and the summary says the cutoff is off.
(
  unset LAKE_ARTIFACT_CACHE LAKE_RESTORE_ARTIFACTS LAKE_USAGE_CUTOFF
  export FAKE_CAS="$W/unset-cas"
  new_chain cutoff-unset
  remote_build cutoff-unset "$W/cutoff-unset" T.C
  unused_edit "$W/cutoff-unset"
  remote_build cutoff-unset-edit "$W/cutoff-unset" -v T.C
  match_text 'executed T.A' <(remote_results cutoff-unset-edit)
  match_text 'executed T.B' <(remote_results cutoff-unset-edit)
  no_match_pat 'usage cutoff: decision' "$W/cutoff-unset-edit.out"
  match_pat '^lake: usage cutoff: off, ' "$W/cutoff-unset-edit.out"
)
