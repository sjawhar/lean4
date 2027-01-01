#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# A held output whose Lake hash in the module's trace is not the hash of the service's bytes, with the usage cutoff off
# (`LAKE_REMOTE_EXEC_LAZY=1`): the answer of T.B's hash action (`T.B:hashes`) gives T.B's `.olean` that hash plus one
# (FAKE_HASH_PLANT=T.B:olean), and T.B's trace records it. A build that then fetches the `.olean` finds that its bytes do
# not have that hash (`Module.saveFetchedOutputs`): it fails once with an error that names T.B and removes T.B's trace,
# so that the next build sends T.B again, takes the hash of the bytes, and succeeds. A build that kept the trace would
# fail the same way in every later build. Rows:
#   facet     `lake build +T.B:olean` fetches T.B's own `.olean`
#   importer  `lake lean T/C.lean` builds the imports of T/C.lean and fetches T.B's `.olean`, which Lean reads here

source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
export LAKE_REMOTE_EXEC_LAZY=1

# planted NAME: the chain NAME with T.B built under the planted hash, its outputs held
planted() {
  new_chain "$1"
  FAKE_HASH_PLANT=T.B:olean remote_build "$1-1" "$W/$1" T.B
  match_pat '^T\.B:hashes$' <(lazy_check runs "$W/$1-1.requests" LakeHash)
  held_only "$W/$1" T.B
}

# The integrity error of a build that fetched T.B's `.olean`, which says that T.B's trace goes
ERROR="B.olean: the build service's bytes do not match the digest or hash recorded for T.B; its trace is removed, so that the next build rebuilds it"

# trace_state TREE: whether T.B's trace is still in TREE. Each row checks it only after the next build, so that a Lake
# that keeps the trace fails at that build, as every later build would.
trace_state() {
  if [ -e "$1/$OUT/B.trace" ]; then echo kept; else echo removed; fi
}

# facet
tree=$W/facet
planted facet
remote_status 1 facet-2 "$tree" +T.B:olean
match_text "$ERROR" "$W/facet-2.out"
after=$(trace_state "$tree")
remote_build facet-3 "$tree" +T.B:olean
match_pat '^T\.B!?$' <(module_runs facet-3)
held_only "$tree" T.B olean
test_exp "$after" = removed

# importer
tree=$W/importer
planted importer
status_is 1 service_at importer-2 "$tree" lean T/C.lean
match_text "$ERROR" <(cat "$W/importer-2.stdout" "$W/importer-2.stderr")
after=$(trace_state "$tree")
status_is 0 service_at importer-3 "$tree" lean T/C.lean
match_pat '^T\.B!?$' <(module_runs importer-3)
held_only "$tree" T.B olean
test_exp "$after" = removed
