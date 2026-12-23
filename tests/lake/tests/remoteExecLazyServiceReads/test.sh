#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# A compile on the build service that reads an import whose outputs only the service holds (`LAKE_REMOTE_EXEC_LAZY=1`)
# is keyed by the digest that Lake's key holds for that import: the request hands the import's `.olean` by the digest of
# its service record, and Lake's key holds the Lake hash of those bytes (`ModuleReads.ofServiceRecord`,
# `heldImportsUnbound`). T.Q reads the `.olean` of its import T.Qa at compile time and prints its hash; with the usage
# cutoff off, the key holds the import's bytes, so the read is keyed. A module's read record, and with the usage cutoff
# its key part, come in the answer of its hash action (`<module>:hashes`), which takes them by their digests. Rows:
#   held      after the first build T.Qa's outputs have no file here, T.Q's request hands T.Qa's `.olean` by the
#             digest of T.Qa's record, T.Q's read record is known, and no record is fetched on its own
#   kept      a second build, with nothing changed, sends no request for T.Q
#   bytes     T.Qa changes, and with it only the bytes (the digest) of the `.olean` that T.Q reads: the next build sends
#             T.Q again, which reads the new bytes
#   r4        with the usage cutoff on, the key holds T.Qa's usage, not its bytes, so the same read leaves T.Q with no
#             key: the next build, with nothing changed, sends T.Q again; T.Qa has its key
#   control   the service's result for T.Q leaves out T.Q's read record (FAKE_READS_TARGET=T.Q:missing): T.Q gets no
#             key, and the next build, with nothing changed, sends T.Q again
#   a3        the service's result for T.Qa, the first module of its build directory, leaves out its read record
#             (FAKE_READS_TARGET=T.Qa:missing), so that Lake writes nothing in that directory before T.Qa's own record:
#             the build succeeds, T.Qa's record is not known, and the next build sends T.Qa again
#   dropped   the answer of T.Q's hash action leaves out T.Q's read record (FAKE_READS_TARGET=T.Q:dropped): the build
#             succeeds and fetches no record, T.Q's record is not known, and the next build sends T.Q again
#   forged    with the usage cutoff on, the answer of T.Q's hash action carries T.Q's read record with no observation
#             (FAKE_READS_TARGET=T.Q:forged): Lake checks those bytes against the record's digest before it reads them
#             and drops them, so T.Q's record is not known and the next build sends T.Q again; a Lake that read the
#             forged bytes would key T.Q and send nothing
#   records-only  a second build with another LAKE_REMOTE_EXEC_TIMEOUT sends T.Qa and T.Q again, whose results have the
#             outputs that their traces describe: each hash comes from the trace, each module's hash action takes its
#             read record alone, and T.Q's record is known
#   olean-held  with the usage cutoff on, a build of T.Qa alone writes none of its outputs, its `.olean` included, and its
#             trace holds the `.olean`'s hash that the trace of an eager build holds
#   part      with the usage cutoff on, the answer of T.Qa's hash action carries T.Qa's key part with other bytes than
#             its digest names, which parse to the same part (FAKE_HASH_PLANT=T.Qa:usekey.part): T.Qa gets no key
#   own-edit  with the usage cutoff on, an edit of T.Qa's own source fails its key's check of its local inputs, so
#             T.Qa's decision fetches no `.olean` before T.Qa compiles
#   own-edit-eager  the same with the eager decision on (LAKE_USAGE_DECIDE_EAGER), which reads no `.olean` of T.Qa
#             either and decides as the lazy decision does
#   plant-decision  with the usage cutoff on, the answer of T.B's hash action gives its `.olean` another hash
#             (FAKE_HASH_PLANT=T.B:olean), which T.B's trace records; after an unused edit of T.A, T.B's decision fetches
#             the `.olean`, whose bytes do not have that hash: T.B compiles and the build succeeds, and T.B's trace then
#             holds the `.olean`'s hash, which a checked fetch of it in the next build takes
#   plant-decision-cache  the same with a Lake cache that the build writes: once the edit of T.A is reverted, the
#             mapping of T.B's first input still gives the planted hash, and a checked fetch of T.B's `.olean` still
#             succeeds, since no build takes that hash again
#   plant-import  the same for T.Qa's `.olean`, which T.Q's request reads: the build of T.Q fails once with an error
#             that names T.Qa, whose trace goes; the next build compiles T.Qa and T.Q
#   plant-cache  plant-import with a Lake cache that the build writes, whose mapping and usage-index entry of T.Qa keep
#             the planted hash: the next build still compiles T.Qa, whose trace then holds the `.olean`'s hash, and in
#             the build after it T.Qa sends nothing (T.Q, keyless as in r4, goes again); a copy of the tree whose trace
#             of T.Qa holds the planted hash does not take that trace
#   ident     the read record that Lake writes from the answer of T.Q's hash action holds exactly the bytes of the
#             service's blob: an edit of T.Q's source while that action runs (FAKE_ANSWER_BARRIER) fails T.Q's job after
#             Lake wrote the record and before it read it (`Module.checkSourceUnchanged`), so the file stays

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
test_cmd_eq '' materialized b1
test_cmd lazy_check carries "$W/b1.requests" "$tree" T.Qa T.Q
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
  # T.Qa's `.olean` is here: T.Q's request reads it for its usage evidence (`Module.remoteRunRequest`,
  # `fetchImportOutputs serviceArts (readUsage := true)`, then `untrustedBefore`)
  test_cmd lazy_check held "$tree" T.Qa olean
  test_cmd usepack_has "$tree/$OUT/Qa.usepack" k
  test_cmd lazy_check carries "$W/r4-1.requests" "$tree" T.Qa T.Q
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

# a3: the service's result leaves out T.Qa's read record, and nothing else is written in T.Qa's build directory first
(
  export FAKE_CAS="$W/a3-cas" LAKE_CACHE_DIR="$W/a3-cache"
  tree="$W/a3"
  make_reader "$tree"
  FAKE_READS_TARGET=T.Qa:missing remote_build a3-1 "$tree" T.Q
  match_text '"known":false' "$tree/$OUT/Qa.reads.json"
  test_exp ! -e "$tree/$OUT/Qa.service-reads.json"
  remote_build a3-2 "$tree" T.Q
  match_pat '^T\.Qa!?$' <(module_runs a3-2)
)

# dropped: the answer of T.Q's hash action leaves out T.Q's read record
(
  export FAKE_CAS="$W/dropped-cas" LAKE_CACHE_DIR="$W/dropped-cache"
  tree="$W/dropped"
  make_reader "$tree"
  FAKE_READS_TARGET=T.Q:dropped remote_build d1 "$tree" -v T.Q
  match_text '"known":false' "$tree/$OUT/Q.reads.json"
  test_cmd_eq '' materialized d1
  match_text 'T.Q: its read record could not be fetched from the build service (the answer of its hash action carries no one line of it)' \
    "$W/d1.out"
  remote_build d2 "$tree" T.Q
  match_pat '^T\.Q!?$' <(module_runs d2)
)

# forged: the read record that the answer of T.Q's hash action carries does not have the record's digest
(
  export LAKE_USAGE_CUTOFF=1 FAKE_CAS="$W/forged-cas" LAKE_CACHE_DIR="$W/forged-cache"
  tree="$W/forged"
  make_reader "$tree"
  FAKE_READS_TARGET=T.Q:forged remote_build f1 "$tree" -v T.Q
  match_text '"known":false' "$tree/$OUT/Q.reads.json"
  match_text 'T.Q: its read record could not be fetched from the build service (the answer of its hash action carries other bytes than its digest' \
    "$W/f1.out"
  no_match_pat 'service-reads|usekey' <(materialized f1)
  remote_build f2 "$tree" T.Q
  match_pat '^T\.Q!?$' <(module_runs f2)
)

# records-only: every hash of the second build comes from the traces, and the hash actions carry the records alone
(
  export FAKE_CAS="$W/records-cas" LAKE_CACHE_DIR="$W/records-cache"
  tree="$W/records"
  make_reader "$tree"
  remote_build ro1 "$tree" T.Q
  LAKE_REMOTE_EXEC_TIMEOUT=3599 remote_build ro2 "$tree" T.Q
  match_text '"known":true' "$tree/$OUT/Q.reads.json"
  test_cmd_eq $'T.Qa\nT.Q' module_runs ro2
  test_cmd_eq 'records/reads' lazy_check hash-inputs "$W/ro2.requests" T.Qa
  test_cmd_eq 'records/reads' lazy_check hash-inputs "$W/ro2.requests" T.Q
  test_cmd lazy_check carries "$W/ro2.requests" "$tree" T.Qa T.Q
  test_cmd_eq '' materialized ro2
  test_cmd lazy_check held "$tree" T.Qa
)

# olean-held: with the usage cutoff on, T.Qa's `.olean` stays held, with the hash that an eager build gives it
(
  export LAKE_USAGE_CUTOFF=1 FAKE_CAS="$W/oh-cas"
  make_reader "$W/oh-eager"
  LAKE_CACHE_DIR="$W/oh-eager-cache" LAKE_REMOTE_EXEC_LAZY=0 remote_build oh-eager "$W/oh-eager" T.Qa
  tree="$W/oh"
  make_reader "$tree"
  LAKE_CACHE_DIR="$W/oh-cache" remote_build oh "$tree" T.Qa
  test_cmd lazy_check same-descr "$W/oh-eager" "$tree" T.Qa olean
  test_cmd lazy_check held "$tree" T.Qa
  test_cmd_eq '' materialized oh
  test_cmd lazy_check carries "$W/oh.requests" "$tree" T.Qa
)

# part: the key part that the answer of T.Qa's hash action carries does not have the part's digest
(
  export LAKE_USAGE_CUTOFF=1 FAKE_CAS="$W/part-cas" LAKE_CACHE_DIR="$W/part-cache"
  tree="$W/part"
  make_reader "$tree"
  FAKE_HASH_PLANT=T.Qa:usekey.part remote_build p1 "$tree" -v T.Qa
  test_cmd_fails usepack_has "$tree/$OUT/Qa.usepack" k
  test_exp -f "$tree/$OUT/Qa.usepack"
  test_exp ! -e "$tree/$OUT/Qa.usekey"
  test_exp ! -e "$tree/$OUT/Qa.usebind"
  match_text 'usage cutoff: T.Qa: its record usekey.part could not be fetched from the build service (the answer of its hash action carries other bytes than its digest' \
    "$W/p1.out"
)

# own-edit: the key of T.Qa no longer binds its local inputs, so no `.olean` of T.Qa is fetched
(
  export LAKE_USAGE_CUTOFF=1 FAKE_CAS="$W/own-edit-cas" LAKE_CACHE_DIR="$W/own-edit-cache"
  tree="$W/own-edit"
  make_reader "$tree"
  remote_build e1 "$tree" T.Qa
  make_reader "$tree" 2
  remote_build e2 "$tree" T.Qa
  test_cmd_eq '' materialized e2
  test_cmd_eq T.Qa module_runs e2
)

# own-edit-eager: own-edit with the eager decision (LAKE_USAGE_DECIDE_EAGER), which reads its facts from the files' bytes:
# it reads no `.olean` of T.Qa either, and decides as the lazy decision does
(
  export LAKE_USAGE_CUTOFF=1 LAKE_USAGE_DECIDE_EAGER=1 FAKE_CAS="$W/own-eager-cas" LAKE_CACHE_DIR="$W/own-eager-cache"
  tree="$W/own-eager"
  make_reader "$tree"
  remote_build ee1 "$tree" T.Qa
  make_reader "$tree" 2
  remote_build ee2 "$tree" -v T.Qa
  test_cmd_eq T.Qa module_runs ee2
  match_text 'usage decide eager: T.Qa: same' "$W/ee2.out"
  match_text 'usage decide eagerbare: T.Qa: same' "$W/ee2.out"
)

# plant-decision: T.B's trace records a hash of its `.olean` that the `.olean`'s bytes do not have
(
  export LAKE_USAGE_CUTOFF=1 FAKE_CAS="$W/plant-decision-cas"
  new_chain plant-decision
  tree="$W/plant-decision"
  FAKE_HASH_PLANT=T.B:olean remote_build pd1 "$tree" T.B
  unused_edit "$tree"
  remote_build pd2 "$tree" T.B
  match_pat '^T\.B!?$' <(module_runs pd2)
  match_text "B.olean: the build service's bytes do not match the digest or hash recorded for T.B" "$W/pd2.out"
  remote_build pd3 "$tree" +T.B:olean
  test_cmd_eq '' module_runs pd3
  test_cmd_eq "$(remote_digest "$tree" T.B olean)" lazy_check file-digest "$tree/$OUT/B.olean"
)

# plant-decision-cache: plant-decision with a Lake cache that the build writes. Reverting the edit of T.A gives T.B its
# first input again, whose mapping still gives T.B's `.olean` the planted hash: no build takes it
(
  export LAKE_USAGE_CUTOFF=1 LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true FAKE_CAS="$W/pdc-cas"
  new_chain pdc
  tree="$W/pdc"
  FAKE_HASH_PLANT=T.B:olean remote_build pdc1 "$tree" T.B
  cp "$tree/T/A.lean" "$W/pdc-A.lean"
  unused_edit "$tree"
  remote_build pdc2 "$tree" T.B
  match_text "B.olean: the build service's bytes do not match the digest or hash recorded for T.B" "$W/pdc2.out"
  test_exp -d "$LAKE_CACHE_DIR/wrong-hashes"
  cp "$W/pdc-A.lean" "$tree/T/A.lean"
  remote_build pdc3 "$tree" +T.B:olean
  test_cmd_eq "$(remote_digest "$tree" T.B olean)" lazy_check file-digest "$tree/$OUT/B.olean"
)

# plant-import: T.Qa's trace records a hash of its `.olean` that the `.olean`'s bytes do not have
(
  export LAKE_USAGE_CUTOFF=1 FAKE_CAS="$W/plant-import-cas" LAKE_CACHE_DIR="$W/plant-import-cache"
  tree="$W/plant-import"
  make_reader "$tree"
  FAKE_HASH_PLANT=T.Qa:olean remote_build pi1 "$tree" T.Qa
  remote_status 1 pi2 "$tree" T.Q
  match_text "T.Qa: the build service's bytes of its outputs do not match the hashes its trace records; its trace is removed, so that the next build rebuilds it" \
    "$W/pi2.out"
  test_exp ! -e "$tree/$OUT/Qa.trace"
  test_exp ! -e "$tree/$OUT/Qa.olean"
  test_cmd_eq '' module_runs pi2
  remote_build pi3 "$tree" T.Q
  test_cmd_eq $'T.Qa\nT.Q' module_runs pi3
)

# plant-cache: plant-import with a Lake cache that the build writes, whose mapping and usage-index entry of T.Qa keep the
# planted hash: the first build of T.Q fails once, the second compiles T.Qa, whose trace then holds the hash of the
# `.olean`'s bytes, and in the third T.Qa sends nothing; T.Q goes again, since its read of T.Qa's `.olean` leaves it
# with no key, as in r4. A copy of the tree taken before the failure, whose trace of T.Qa still holds the planted hash,
# takes T.Qa from the cache instead, and a checked fetch of its `.olean` succeeds
(
  export LAKE_USAGE_CUTOFF=1 LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true FAKE_CAS="$W/plant-cache-cas"
  make_reader "$W/plant-cache-eager"
  LAKE_CACHE_DIR="$W/plant-cache-eager-cache" LAKE_REMOTE_EXEC_LAZY=0 remote_build pc0 "$W/plant-cache-eager" T.Qa
  export LAKE_CACHE_DIR="$W/plant-cache-cache"
  tree="$W/plant-cache"
  make_reader "$tree"
  FAKE_HASH_PLANT=T.Qa:olean remote_build pc1 "$tree" T.Qa
  cp -r "$tree" "$W/plant-cache-copy"
  remote_status 1 pc2 "$tree" T.Q
  match_text "T.Qa: the build service's bytes of its outputs do not match the hashes its trace records; its trace is removed, so that the next build rebuilds it" \
    "$W/pc2.out"
  test_exp ! -e "$tree/$OUT/Qa.trace"
  test_exp -d "$LAKE_CACHE_DIR/wrong-hashes"
  remote_build pc3 "$tree" T.Q
  test_cmd_eq $'T.Qa\nT.Q' module_runs pc3
  test_cmd lazy_check same-descr "$W/plant-cache-eager" "$tree" T.Qa olean
  remote_build pc4 "$tree" T.Q
  test_cmd_eq T.Q module_runs pc4
  test_cmd_eq T.Q:hashes lazy_check runs "$W/pc4.requests" LakeHash
  test_cmd_eq '' materialized pc4
  remote_build pc5 "$W/plant-cache-copy" +T.Qa:olean
  test_cmd lazy_check same-descr "$W/plant-cache-eager" "$W/plant-cache-copy" T.Qa olean
  test_cmd_eq "$(remote_digest "$W/plant-cache-copy" T.Qa olean)" lazy_check file-digest \
    "$W/plant-cache-copy/$OUT/Qa.olean"
)

# ident: the read record that Lake wrote from the answer of T.Q's hash action, left by a job that failed before reading it
(
  export FAKE_CAS="$W/ident-cas" LAKE_CACHE_DIR="$W/ident-cache"
  tree="$W/ident"
  barrier="$W/ident.barrier"
  make_reader "$tree"
  (
    for _ in $(seq 600); do [ -e "$barrier.ran" ] && break; sleep 0.05; done
    printf '\n-- edited while its hash action runs\n' >> "$tree/T/Q.lean"
    touch "$barrier.answer"
  ) &
  edit=$!
  FAKE_ANSWER_BARRIER="$barrier" FAKE_ANSWER_BARRIER_TARGET=T.Q:hashes remote_status 1 i1 "$tree" T.Q
  wait "$edit"
  match_text 'source file was modified during the build' "$W/i1.out"
  test_cmd lazy_check carried-file "$W/i1.requests" "$FAKE_CAS" T.Q reads "$tree/$OUT/Q.service-reads.json"
)
