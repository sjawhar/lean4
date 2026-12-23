#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh

# Z-1 to Z-4 and Z-6: cover a plain module, a module-system import, postponed code generation,
# and bitcode when the toolchain generates it. Build only the elaboration of P.
make_outputs() {
  make_records "$1"
  printf '\n[[lean_lib]]\nname = "UseM"\n' >> "$1/lakefile.toml"
  cat > "$1/UseM.lean" <<'LEAN'
module
import all M
/-! Use all of a module-system import's elaboration and IR artifacts. -/
public def useM : Nat := m
LEAN
}
mods=(T.A T.B M P UseM)
targets=("${record_targets[@]}" UseM:elabArts)
make_outputs "$W/seed"
LAKE_REMOTE_EXEC_LAZY=0 remote_build seed "$W/seed" "${targets[@]}"
export LAKE_REMOTE_EXEC_LAZY=1
for name in cached cached-again execute; do
  make_outputs "$W/$name"
  export LAKE_CACHE_DIR="$W/$name-cache"
  module_state=cached hash_state=executed skip=0 records=records
  case $name in
    cached-again) hash_state=cached ;;
    # A compile run again past the action cache writes another service read record (it holds the action root, file
    # times and inodes): every other output is the seed's (LINUX-2693)
    execute) module_state=executed; skip=1; records=records-executed ;;
  esac
  LAKE_REMOTE_EXEC_SKIP_CACHE=$skip remote_build "$name" "$W/$name" "${targets[@]}"
  test_cmd_eq "$(printf "$module_state %s\n" "${mods[@]}" | sort)" remote_results "$name"
  lazy_check "$records" "$W/seed" "$W/$name" "${mods[@]}"
  lazy_check no-write "$W/$name" "${mods[@]}"
  test_cmd_eq '' materialized "$name"
  lazy_check hash-runs "$W/$name.requests" "$W/$name" "$hash_state" "${mods[@]}"
  lazy_check by-digest "$W/$name.requests" "$W/$name" T.B T.A olean
  lazy_check by-digest "$W/$name.requests" "$W/$name" UseM M olean olean.server olean.private ir.sig ir
  lazy_check action-cache "$W/$name" "$W/$name.requests" "$FAKE_CAS" "${mods[@]}"
done

# Z-5: only the dependent run fails. The fake remains able to materialize its import blobs.
seed_chain
fresh_chain fallback T.B
LAKE_REMOTE_EXEC_FALLBACK=local FAKE_UNAVAILABLE_TARGET=T.C remote_build local "$W/fallback" T.C
match_text 'local T.C' <(remote_results local)
test_cmd_eq T.C module_runs local
test_cmd_eq $'lib/lean/T/A.olean\nlib/lean/T/B.olean' materialized local
files_match "$W/seed" "$W/fallback" "${imports[@]}"
test_exp -f "$W/fallback/$OUT/C.olean"

# The requests of a cold lazy build of the chain: each module's run and one hash action, which also carries its
# records, and with the usage cutoff on the fetches of T.A's and T.B's `.olean`, which their importers' requests read.
# No request fetches a record.
for cutoff in 0 1; do
  label=count-c$cutoff
  LAKE_USAGE_CUTOFF=$cutoff fresh_chain "$label"
  test_cmd_eq $'T.A\nT.B\nT.C' module_runs "$label"
  test_cmd_eq $'T.A:hashes\nT.B:hashes\nT.C:hashes' lazy_check runs "$W/$label.requests" LakeHash
  if [ "$cutoff" = 0 ]; then
    test_cmd_eq '' requests "$label" materialize
  else
    test_cmd_eq $'materialize\nmaterialize' requests "$label" materialize
    test_cmd_eq $'lib/lean/T/A.olean\nlib/lean/T/B.olean' materialized "$label"
  fi
  lazy_check carries "$W/$label.requests" "$W/$label" T.A T.B T.C
done
