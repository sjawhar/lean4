#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# A compile on the build service that reads an import whose outputs only the service holds (`LAKE_REMOTE_EXEC_LAZY=1`)
# is keyed by the digest that Lake's key holds for that import: the request hands the import's `.olean` by the digest of
# its service record, and Lake's key holds the Lake hash of those bytes (`ModuleReads.ofServiceRecord`,
# `heldImportsUnbound`). T.Q reads the `.olean` of its import T.Qa at compile time and prints its hash; with the usage
# cutoff off, the key holds the import's bytes, so the read is keyed. Rows:
#   held      after the first build T.Qa's outputs have no file here, T.Q's request hands T.Qa's `.olean` by the
#             digest of T.Qa's record, and T.Q's read record is known
#   kept      a second build, with nothing changed, sends no request for T.Q
#   bytes     T.Qa changes, and with it only the bytes (the digest) of the `.olean` that T.Q reads: the next build sends
#             T.Q again, which reads the new bytes
#   r4        with the usage cutoff on, the key holds T.Qa's usage, not its bytes, so the same read leaves T.Q with no
#             key: the next build, with nothing changed, sends T.Q again; T.Qa's `.olean`, which its key binds, is here
#   control   the service's result for T.Q leaves out T.Q's read record (FAKE_READS_TARGET=T.Q:missing): T.Q gets no
#             key, and the next build, with nothing changed, sends T.Q again
#   forged    with the usage cutoff on, the service's result keeps the digest of T.Q's read record, and its materialize
#             writes the record with no observation (FAKE_READS_TARGET=T.Q:forged): Lake checks the bytes it fetched
#             against the digest and drops them, so T.Q's record is not known and the next build sends T.Q again; a
#             Lake that read the forged bytes would key T.Q and send nothing

source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
export LAKE_REMOTE_EXEC_LAZY=1

make_reader() {
  make_pkg "$1"
  printf '/-! An import that T.Q reads. -/\ndef svcQa : Nat := %s\n' "${2:-1}" > "$1/T/Qa.lean"
  cat > "$1/T/Q.lean" <<'LEAN'
import T.Qa
/-! Reads the `.olean` of its import T.Qa at compile time. -/
#eval show IO Unit from do
  -- The `.olean` in the first `LEAN_PATH` entry, not through `findOLean`, whose search is an observation of its own
  let f : System.FilePath := ((← IO.getEnv "LEAN_PATH").getD "" |>.splitOn ":")[0]! / "T" / "Qa.olean"
  IO.println s!"SVC-QA: {hash (← IO.FS.readBinFile f)}"
def svcQ : Nat := svcQa
LEAN
}

qa_hash() {
  sed -n '/SVC-QA: /{s/.*SVC-QA: \([0-9]*\).*/\1/p;q;}' "$W/$1.out"
}

# held, kept and bytes
tree="$W/held"
export FAKE_CAS="$W/held-cas" LAKE_CACHE_DIR="$W/held-cache"
make_reader "$tree"
remote_build b1 "$tree" T.Q
test_cmd lazy_check held "$tree" T.Qa
test_cmd lazy_check by-digest "$W/b1.requests" "$tree" T.Q T.Qa olean
match_text '"known":true' "$tree/$OUT/Q.reads.json"
first=$(qa_hash b1)
test_exp -n "$first"

remote_build b2 "$tree" T.Q
no_match_pat '^T\.Q!?$' <(module_runs b2)

make_reader "$tree" 2
remote_build b3 "$tree" T.Q
match_pat '^T\.Qa!?$' <(module_runs b3)
match_pat '^T\.Q!?$' <(module_runs b3)
test_cmd lazy_check held "$tree" T.Qa
test_cmd lazy_check by-digest "$W/b3.requests" "$tree" T.Q T.Qa olean
second=$(qa_hash b3)
test_exp -n "$second"
test_exp "$first" != "$second"

# r4: the same read with the usage cutoff on
(
  export LAKE_USAGE_CUTOFF=1 FAKE_CAS="$W/r4-cas" LAKE_CACHE_DIR="$W/r4-cache"
  tree="$W/r4"
  make_reader "$tree"
  remote_build r4-1 "$tree" T.Q
  test_cmd lazy_check held "$tree" T.Qa olean
  match_text "Qa.olean" "$W/r4-1.out"
  match_text '"known":false' "$tree/$OUT/Q.reads.json"
  remote_build r4-2 "$tree" T.Q
  match_pat '^T\.Q!?$' <(module_runs r4-2)
)

# control: the service's result leaves out T.Q's read record
(
  export FAKE_CAS="$W/control-cas" LAKE_CACHE_DIR="$W/control-cache"
  tree="$W/control"
  make_reader "$tree"
  FAKE_READS_TARGET=T.Q:missing remote_build c1 "$tree" T.Q
  test_cmd lazy_check held "$tree" T.Qa
  match_text '"known":false' "$tree/$OUT/Q.reads.json"
  remote_build c2 "$tree" T.Q
  match_pat '^T\.Q!?$' <(module_runs c2)
)

# forged: the read record that the service's materialize writes does not have the digest of its result
(
  export LAKE_USAGE_CUTOFF=1 FAKE_CAS="$W/forged-cas" LAKE_CACHE_DIR="$W/forged-cache"
  tree="$W/forged"
  make_reader "$tree"
  FAKE_READS_TARGET=T.Q:forged remote_build f1 "$tree" -v T.Q
  match_text 'T.Q: its read record could not be fetched from the build service' "$W/f1.out"
  match_text '"known":false' "$tree/$OUT/Q.reads.json"
  remote_build f2 "$tree" T.Q
  match_pat '^T\.Q!?$' <(module_runs f2)
)
