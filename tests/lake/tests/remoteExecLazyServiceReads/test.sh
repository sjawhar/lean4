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
#             the planted hash: the next build still compiles T.Qa, whose trace then holds the `.olean`'s hash, and the
#             build after it sends nothing; a copy of the tree whose trace of T.Qa holds the planted hash does not
#             take that trace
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


# LINUX-2693 scratch: dumps for LINUX-2371's implementer (plant-cache records), into this test's log
dump() {
  local label=$1; shift
  for f in "$@"; do
    if [ -d "$f" ]; then echo "=== DUMP-LS $label $f ==="; (cd "$f" && find . -type f | sort) || true
    elif [ -e "$f" ]; then echo "=== DUMP $label $f ==="; cat "$f"; echo; echo "=== END ==="
    else echo "=== DUMP-MISSING $label $f ==="; fi
  done
}
# dump_service_reads LABEL: T.Q's run and LakeHash answers in LABEL's requests, and each read record blob they name
dump_service_reads() {
  echo "=== DUMP-SERVICE-READS $1 ==="
  "$PYTHON" - "$W/$1.requests" "$FAKE_CAS" <<'PY' || true
import json, os, sys
log, cas = sys.argv[1:3]
rows = [json.loads(l) for l in open(log) if l.strip()]
for r in rows:
    p = r.get('params') or {}
    if r.get('method') == 'run' and str(p.get('target', '')).startswith('T.Q') and not str(p.get('target', '')).startswith('T.Qa'):
        print('REQUEST', json.dumps(r))
    if r.get('answer') in ('run',) or ('result' in r and 'id' in r):
        s = json.dumps(r)
        if 'reads' in s and 'T.Q' in s:
            print('ANSWER', s[:20000])
            for o in ((r.get('result') or {}).get('outputs') or []):
                if str(o.get('rel', '')).endswith('reads.json'):
                    sha = o['digest'].split('/')[0]
                    path = os.path.join(cas, sha)
                    print('READS-BLOB', o['digest'], open(path).read() if os.path.exists(path) else '<missing>')
PY
  echo "=== END ==="
}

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
  remote_build pi3 "$tree" T.Q -v
  dump pi3 "$W/pi3.out" "$W/pi3.requests" "$tree/$OUT/Q.reads.json" "$tree/$OUT/Q.trace" "$tree/$OUT/Qa.trace"
  for s in "$tree"/.lake/build/lib/lean/T/*.setup.json "$tree"/.lake/build/*/T/*.setup.json; do dump pi3 "$s"; done
  dump_service_reads pi3
  test_cmd_eq $'T.Qa\nT.Q' module_runs pi3
)

# plant-cache: plant-import with a Lake cache that the build writes, whose mapping and usage-index entry of T.Qa keep the
# planted hash: the first build of T.Q fails once, the second compiles T.Qa, whose trace then holds the hash of the
# `.olean`'s bytes, and the third sends nothing. A copy of the tree taken before the failure, whose trace of T.Qa still
# holds the planted hash, takes T.Qa from the cache instead, and a checked fetch of its `.olean` succeeds
(
  export LAKE_USAGE_CUTOFF=1 LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true FAKE_CAS="$W/plant-cache-cas"
  make_reader "$W/plant-cache-eager"
  LAKE_CACHE_DIR="$W/plant-cache-eager-cache" LAKE_REMOTE_EXEC_LAZY=0 remote_build pc0 "$W/plant-cache-eager" T.Qa
  export LAKE_CACHE_DIR="$W/plant-cache-cache"
  tree="$W/plant-cache"
  make_reader "$tree"
  FAKE_HASH_PLANT=T.Qa:olean remote_build pc1 "$tree" T.Qa -v
  dump pc1 "$W/pc1.out" "$tree/$OUT/Qa.trace"
  cp -r "$tree" "$W/plant-cache-copy"
  remote_status 1 pc2 "$tree" T.Q -v
  dump pc2 "$W/pc2.out" "$tree/$OUT/Qa.trace" "$LAKE_CACHE_DIR/wrong-hashes"
  match_text "T.Qa: the build service's bytes of its outputs do not match the hashes its trace records; its trace is removed, so that the next build rebuilds it" \
    "$W/pc2.out"
  test_exp ! -e "$tree/$OUT/Qa.trace"
  test_exp -d "$LAKE_CACHE_DIR/wrong-hashes"
  remote_build pc3 "$tree" T.Q -v
  dump pc3 "$W/pc3.out" "$W/pc3.requests" "$W/pc3.jsonl" "$tree/$OUT/Q.reads.json" "$tree/$OUT/Q.trace" "$tree/$OUT/Qa.trace" "$LAKE_CACHE_DIR/wrong-hashes"
  for s in "$tree"/.lake/build/lib/lean/T/*.setup.json "$tree"/.lake/build/*/T/*.setup.json; do dump pc3 "$s"; done
  dump_service_reads pc3
  test_cmd_eq $'T.Qa\nT.Q' module_runs pc3
  test_cmd lazy_check same-descr "$W/plant-cache-eager" "$tree" T.Qa olean
  remote_build pc4 "$tree" T.Q -v
  dump pc4 "$W/pc4.out" "$W/pc4.requests"
  test_cmd_eq '' requests pc4 run materialize
  remote_build pc5 "$W/plant-cache-copy" +T.Qa:olean
  test_cmd lazy_check same-descr "$W/plant-cache-eager" "$W/plant-cache-copy" T.Qa olean
  test_cmd_eq "$(remote_digest "$W/plant-cache-copy" T.Qa olean)" lazy_check file-digest \
    "$W/plant-cache-copy/$OUT/Qa.olean"
)
