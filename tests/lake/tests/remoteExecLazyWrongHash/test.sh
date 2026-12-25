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
#   importer  T.C compiles here (LAKE_REMOTE_EXEC_FALLBACK=local, its run UNAVAILABLE) and fetches T.B's `.olean`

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

ERROR="B.olean: the build service's bytes do not match the digest or hash recorded for T.B; its service record was rejected, so that the next build rebuilds it"

# A rejected record cannot justify a replay, even while its trace stays in the checkout.
check_rejection() {
  test_cmd cmp "$W/trace-before" "$1/$OUT/B.trace"
  test_exp "$(find "$1/$OUT" -name 'B.trace.remote-rejected-*' | wc -l)" -eq 1
}

# facet
tree=$W/facet
planted facet
cp "$tree/$OUT/B.trace" "$W/trace-before"
remote_status 1 facet-2 "$tree" +T.B:olean
match_text "$ERROR" "$W/facet-2.out"
check_rejection "$tree"
remote_build facet-3 "$tree" +T.B:olean
match_pat '^T\.B!?$' <(module_runs facet-3)
held_only "$tree" T.B olean

# importer
tree=$W/importer
planted importer
cp "$tree/$OUT/B.trace" "$W/trace-before"
LAKE_REMOTE_EXEC_FALLBACK=local FAKE_UNAVAILABLE_TARGET=T.C remote_status 1 importer-2 "$tree" T.C
match_text "$ERROR" "$W/importer-2.out"
test_exp ! -e "$tree/$OUT/C.olean"
check_rejection "$tree"
LAKE_REMOTE_EXEC_FALLBACK=local FAKE_UNAVAILABLE_TARGET=T.C remote_build importer-3 "$tree" T.C
match_pat '^T\.B!?$' <(module_runs importer-3)
match_text 'local T.C' <(remote_results importer-3)
test_exp -f "$tree/$OUT/C.olean"
