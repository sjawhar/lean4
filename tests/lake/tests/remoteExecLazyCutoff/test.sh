#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
export LAKE_USAGE_CUTOFF=1 LAKE_USAGE_CUTOFF_TRACE=1 LAKE_REMOTE_EXEC_LAZY=1

# K-2: a remote result must finish its usage pack immediately without touching the other outputs.
cutoff_outputs() {
  local tree=$1
  shift
  collect_record_parts "$tree" "$W/cutoff-parts" "$@"
  lazy_check cutoff "$tree" "$W/cutoff-parts" "$@"
}

seed_chain
fresh_chain removed
cutoff_outputs "$W/removed" T.A:present T.B:present T.C:held
unused_edit "$W/removed"
remote_build rebuilt-a "$W/removed" T.A
match_text 'executed T.A' <(remote_results rebuilt-a)
cutoff_outputs "$W/removed" T.A:held
remote_build keep-after-fetch "$W/removed" -v T.C
match_text lib/lean/T/A.olean <(materialized keep-after-fetch)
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
cutoff_outputs "$W/removed" T.A:present T.B:present T.C:present
cutoff_outputs "$W/same-build" T.A:present T.B:present T.C:present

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
  cutoff_outputs "$W/cached-keep" T.A:present T.B:present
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
for spec in "${module_imports[@]:1}"; do
  match_text "lib/lean/M.${spec#*:}" <(materialized modsys-edit-1)
done
files_match "$W/modsys-0" "$W/modsys-1" "${module_imports[@]}"

# K-6: a cutoff-off build leaves T.A's and T.B's outputs held, with no `.olean` here. After an edit of T.A both compile
# again with the cutoff on and the keep off, so that no decision fetches a held `.olean` first. Their traces describe
# outputs, so they had outputs from before: their importer views come with their outputs, in the answers of their hash
# actions, into their packs, with the bytes of the service's blob. T.C had no outputs before: it leaves its views with
# the service, and its pack names them by their digest.
(
  export FAKE_CAS="$W/prior-cas"
  new_chain prior
  tree="$W/prior"
  LAKE_USAGE_CUTOFF=0 remote_build prior-held "$tree" T.B
  test_cmd held_only "$tree" T.A
  test_cmd held_only "$tree" T.B
  unused_edit "$tree"
  LAKE_USAGE_CUTOFF_KEEP=0 remote_build prior-edit "$tree" T.C
  test_cmd_eq $'executed T.A\nexecuted T.B\nexecuted T.C' remote_results prior-edit executed
  no_match_text usekey.views <(materialized prior-edit)
  test_cmd lazy_check carries "$W/prior-edit.requests" "$tree" T.A T.B T.C
  for mod in A B; do
    match_text records/usekey.views <(lazy_check hash-inputs "$W/prior-edit.requests" "T.$mod")
    test_cmd usepack_has "$tree/$OUT/$mod.usepack" w
    test_cmd_fails usepack_ref "$tree/$OUT/$mod.usepack" w
    views=$(remote_digest "$tree" "T.$mod" usekey.views)
    usepack_part "$tree/$OUT/$mod.usepack" w > "$W/prior-$mod.views"
    test_cmd cmp "$W/prior-$mod.views" "$FAKE_CAS/${views%%/*}"
  done
  no_match_text records/usekey.views <(lazy_check hash-inputs "$W/prior-edit.requests" T.C)
  test_cmd_eq "$(remote_digest "$tree" T.C usekey.views)" usepack_ref "$tree/$OUT/C.usepack" w
)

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
test_cmd_eq '' requests index-hit run
cutoff_outputs "$W/index-fresh" T.A:present T.B:present
no_match_text quarantine "$W/index-hit.out"

# K-7: K-5 with a wrong hash of a held output other than the `.olean`: the answer of T.B's first hash action gives its
# `.ilean` another hash (FAKE_HASH_PLANT=T.B:ilean), which T.B's mapping and usage-index entry keep, and a fetch of the
# `.ilean` then finds that hash wrong. The index restore fetches and checks only the candidate's `.olean`, so only the
# entry's check against the noted hashes keeps it out: T.B compiles, and a checked fetch of its `.ilean` succeeds.
(
  export FAKE_CAS="$W/wrong-cas"
  FAKE_HASH_PLANT=T.B:ilean fresh_chain wrong-built T.B
  unused_edit "$W/wrong-built"
  remote_build wrong-keep "$W/wrong-built" -v T.B
  match_text 'kept T.B' <(remote_results wrong-keep)
  remote_status 1 wrong-note "$W/wrong-built" +T.B:ilean
  match_text "B.ilean: the build service's bytes do not match the digest or hash recorded for T.B" "$W/wrong-note.out"
  test_exp -d "$LAKE_CACHE_DIR/wrong-hashes"
  cp -r "$W/wrong-built-cache" "$W/wrong-cache"
  export LAKE_CACHE_DIR="$W/wrong-cache"
  rm "$LAKE_CACHE_DIR/outputs/cutoff/$(dep_hash "$W/wrong-built/$OUT/B.trace").json"
  make_chain "$W/wrong-fresh"
  unused_edit "$W/wrong-fresh"
  remote_build wrong-hit "$W/wrong-fresh" -v T.B
  match_text 'usage index: no match' "$W/wrong-hit.out"
  match_pat '^T\.B!?$' <(module_runs wrong-hit)
  remote_build wrong-ilean "$W/wrong-fresh" +T.B:ilean
  test_cmd_eq "$(remote_digest "$W/wrong-fresh" T.B ilean)" lazy_check file-digest "$W/wrong-fresh/$OUT/B.ilean"
)
