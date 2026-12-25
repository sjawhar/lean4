#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteExec/usage-keep.sh

# assert_record OLD NEW [LINES]: the trace NEW replays the service record of the trace OLD, and LINES' line of T.B, if
# given, has that record's action and outputs and no exit code
assert_record() {
  "$PYTHON" - "$1" "$2" "${3:-}" <<'PY'
import json, sys
from pathlib import Path

old, new = (json.loads(Path(path).read_text()) for path in sys.argv[1:3])
assert old['remote'] == new['remote'] and old['remote']['outputs'], (old, new)
if sys.argv[3]:
    target = 'T.B'
    row, = (r for r in map(json.loads, Path(sys.argv[3]).read_text().splitlines())
            if (r['kind'], r['target']) == ('lean', target))
    assert row['action'] == old['remote']['action'], row
    assert row['outputs'] == {ext: out['digest'] for ext, out in old['remote']['outputs'].items()}, row
    assert row['exitCode'] is None, row
PY
}

# Compare only keeps, not ordinary replays of a current trace: a keep writes a new trace with the decision's mark
# (`usageKeep`, C4).
snapshot_traces() {
  local mod
  for mod in A B C; do cp "$2/$OUT/$mod.trace" "$W/$1-$mod.trace"; done
}

local_keeps() {
  local label=$1 tree=$2 mod stem before after
  for mod in A B C; do
    stem="$tree/$OUT/$mod"
    before=$(dep_hash "$W/$label-$mod.trace") || return
    after=$(dep_hash "$stem.trace") || return
    if [ "$before" != "$after" ] && usage_trace_kept "$stem.trace"; then printf 'kept T.%s\n' "$mod"; fi
  done
}

# Every tree has a Lake cache, and so a usage store, of its own, unless a case shares one on purpose: the trees have the
# same modules, and a tree that shared another's store would keep from that tree's compiles.
#
# One executed dependency, no run of B, and B replays its own log, kept from the usage store.
make_chain "$W/service"
make_chain "$W/local"
export LAKE_CACHE_DIR="$W/service.cache"
remote_build seed "$W/service" T.C
LAKE_CACHE_DIR="$W/local.cache" build_at local-seed "$W/local" T.C
cp "$W/service/$OUT/B.olean" "$W/seed-B.olean"
snapshot_traces seed "$W/service"
snapshot_traces local-unused "$W/local"
for tree in "$W/service" "$W/local"; do unused_edit "$tree"; done
remote_build unused "$W/service" -v T.C
runs=$(run_targets unused)
test_cmd_eq 1 grep -cxF T.A <<< "$runs"
no_match_pat '^T\.B$' <(printf '%s\n' "$runs")
match_text 'Replayed T.B' "$W/unused.out"
test_cmd_eq 1 grep -cF 'B-eval-marker a=1' "$W/unused.out"
match_text 'executed T.A' <(remote_results unused)
match_text 'kept T.B' <(remote_results unused kept)
assert_kept unused "$W/service" T.B "$W/seed-B.olean"
test_exp "$(dep_hash "$W/seed-B.trace")" != "$(dep_hash "$W/service/$OUT/B.trace")"
clean_compare unused "$W/service" T.B T.C
LAKE_CACHE_DIR="$W/local.cache" build_at local-unused "$W/local" -v T.C
test_cmd_eq "$(remote_results unused kept)" local_keeps local-unused "$W/local"

# Unchanged inputs replay the trace, rather than making another keep decision.
cp "$W/service/$OUT/B.trace" "$W/kept-B.trace"
remote_build replay "$W/service" -v T.B
hello_only replay
match_text 'Replayed T.B' "$W/replay.out"
test_cmd_eq $'local-cache T.A\nlocal-cache T.B' remote_results replay
test_cmd cmp "$W/kept-B.trace" "$W/service/$OUT/B.trace"
test_cmd usage_undecided "$(decisions replay)" T.B

# The importer needs a compile. The kept B has no service record, so the importer's request first promotes it (runs
# B's own action on the service), as it does every input of a service action with none ("Promotion of the inputs of
# service actions", Lake.Build.RemoteExec): one service run per kept import. The request then hands B's file, whose
# bytes the promotion leaves as they were.
cp -r "$W/service" "$W/importer"
printf '\ndef cEdit : Nat := c + 1\n' >> "$W/importer/T/C.lean"
cp "$W/importer/$OUT/B.olean" "$W/importer-kept-B.olean"
remote_build importer "$W/importer" T.C
test_cmd_eq $'T.B\nT.C' run_targets importer
match_text 'executed T.C' <(remote_results importer)
test_cmd cmp "$W/importer-kept-B.olean" "$W/importer/$OUT/B.olean"
"$PYTHON" - "$W/importer.requests" "$W/importer" "$OUT" <<'PY'
import hashlib, json, os, sys
from pathlib import Path

log, tree, out = map(Path, sys.argv[1:])
req, = (r['params'] for r in map(json.loads, log.read_text().splitlines())
        if r.get('method') == 'run' and r['params'].get('target') == 'T.C')
imp, = (i for i in req['inputs'] if i['rel'] == 'lib/cutoff.0/T/B.olean')
data = (tree / out / 'B.olean').read_bytes()
if 'path' in imp:
    assert os.path.samefile(imp['path'], tree / out / 'B.olean'), imp
else:
    assert imp['digest'] == f'{hashlib.sha256(data).hexdigest()}/{len(data)}', imp
PY

# A used edit runs B before C, and the unused/used/revert sequence agrees with local mode.
for row in used revert; do
  snapshot_traces "local-$row" "$W/local"
  if [ "$row" = used ]; then value=2; else value=1; fi
  for tree in "$W/service" "$W/local"; do write_a "$tree" "$value"; done
  remote_build "$row" "$W/service" -v T.C
  LAKE_CACHE_DIR="$W/local.cache" build_at "local-$row" "$W/local" -v T.C
  if [ "$row" = used ]; then
    test_cmd_eq $'T.A\nT.B\nT.C' run_targets used
    match_text 'executed T.B' <(remote_results used)
    match_text 'executed T.C' <(remote_results used)
    test_cmd usage_compiled "$(decisions used)" T.B question 'const a '
  fi
  test_cmd_eq "$(remote_results "$row" kept)" local_keeps "local-$row" "$W/local"
done

# Separate trees and Lake caches share only the fake action cache: the second tree's B, which the service's action
# cache answered, has an entry in its own usage store, from which an unused edit keeps it.
(
  export FAKE_CAS="$W/cached-cas"
  make_chain "$W/cache-prime"
  LAKE_CACHE_DIR="$W/cache-prime-lake-cache" remote_build cache-prime "$W/cache-prime" T.B
  make_chain "$W/cached"
  export LAKE_CACHE_DIR="$W/cached-lake-cache"
  remote_build cached "$W/cached" T.B
  test_cmd_eq $'cached T.A\ncached T.B' remote_results cached
  cp "$W/cached/$OUT/B.olean" "$W/cached-B.olean"
  unused_edit "$W/cached"
  remote_build cached-edit "$W/cached" T.B
  test_cmd_eq T.A run_targets cached-edit
  test_cmd_eq $'executed T.A\nkept T.B' remote_results cached-edit
  assert_kept cached-edit "$W/cached" T.B "$W/cached-B.olean"
)

# A fresh tree (no trace of B) on the Lake cache of a seed keeps B from the usage store after an unused edit, whether
# the seed compiled B on the service or here, in service mode and outside it. The keep publishes the kept outputs under
# their new input hash, with its control generation and no service record (task 1.14).
for mode in service local; do (
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  export LAKE_CACHE_DIR="$W/index-$mode-cache" FAKE_CAS="$W/index-$mode-cas"
  seed="$W/index-$mode-seed"
  fresh="$W/index-$mode-fresh"
  make_chain "$seed"
  if [ "$mode" = service ]; then remote_build index-seed "$seed" T.B; else build_at index-local-seed "$seed" T.B; fi
  "$PYTHON" - "$LAKE_CACHE_DIR" "$seed/$OUT/B.trace" "$mode" <<'PY'
import json, sys
from pathlib import Path

cache, trace = map(Path, sys.argv[1:3])
trace = json.loads(trace.read_text())
mapping = json.loads((cache / 'outputs' / 'cutoff' / f"{trace['depHash']}.json").read_text())
remote = trace.get('remote')
assert (remote is not None) == (sys.argv[3] == 'service'), trace
assert mapping.get('remote') == remote, (mapping, trace)
PY
  test_cmd_eq 1 grep -c . <(usage_entries "$(usage_store)" T.B)
  test_cmd entry_binds "$(usage_store)" "$seed" T.B
  make_chain "$fresh"
  unused_edit "$fresh"
  test_exp ! -e "$fresh/$OUT/B.trace"
  remote_build "index-$mode-hit" "$fresh" -v T.B
  test_cmd_eq T.A run_targets "index-$mode-hit"
  test_cmd_eq 'kept T.B' remote_results "index-$mode-hit" kept
  assert_kept "index-$mode-hit" "$fresh" T.B "$seed/$OUT/B.olean"
  if [ "$mode" = local ]; then
    # A third tree with the same edit restores B by input hash from the mapping the fresh tree's keep published (task
    # 1.14), with the seed's bytes and the keep's generation, and so needs no decision of B
    make_chain "$W/index-local-control"
    unused_edit "$W/index-local-control"
    build_at index-local-control "$W/index-local-control" -v T.B
    test_cmd usage_undecided "$(decisions index-local-control)" T.B
    test_cmd cmp "$seed/$OUT/B.olean" "$W/index-local-control/$OUT/B.olean"
    test_cmd usage_trace_kept "$W/index-local-control/$OUT/B.trace"
  fi
  clean_compare "index-$mode" "$fresh" T.B
  kept_mapping "$LAKE_CACHE_DIR" "$fresh" T.B
); done

# Touching the old outputs and the replacement's artifacts cannot affect B's decision.
make_chain "$W/touched"
export LAKE_CACHE_DIR="$W/touched.cache"
remote_build touch-seed "$W/touched" T.B
touch -t 200001010000 "$W/touched/$OUT/A.olean" "$W/touched/$OUT/A.qcontrib"
unused_edit "$W/touched"
remote_build touch-dep "$W/touched" T.A
for ext in olean ilean qcontrib; do
  path="$W/touched/$OUT/A.$ext"
  cp "$path" "$W/untouched.$ext"
  touch -t 200001010000 "$path"
  test_cmd cmp "$W/untouched.$ext" "$path"
done
remote_build touched "$W/touched" T.B
hello_only touched
test_cmd_eq $'kept T.B\nlocal-cache T.A' remote_results touched

make_shared() {
  local dir=$1
  mkdir -p "$dir/dep" "$dir/first/T" "$dir/second"
  printf 'name = "shared"\n[[lean_lib]]\nname = "D"\n' > "$dir/dep/lakefile.toml"
  printf 'name = "first"\n[[require]]\nname = "shared"\npath = "../dep"\n[[lean_lib]]\nname = "T"\n' > "$dir/first/lakefile.toml"
  printf 'name = "second"\n[[require]]\nname = "shared"\npath = "../dep"\n' > "$dir/second/lakefile.toml"
  printf '/-! The shared input. -/\ndef sharedValue : Nat := 1\n' > "$dir/dep/D.lean"
}

# Two workspaces use the same module; restore the exact times, not its old contents.
shared="$W/mtimes"
export LAKE_CACHE_DIR="$shared.cache"
make_shared "$shared"
printf 'import D\n/-! A use of the shared definition. -/\ndef b : Nat := sharedValue\n' > "$shared/first/T/B.lean"
remote_build mtime-seed "$shared/first" T.B
shared_out="$shared/dep/.lake/build/lib/lean"
mkdir "$W/old-mtimes"
cp -p "$shared_out/"D.* "$shared/dep/D.lean" "$W/old-mtimes/"
printf '/-! The changed shared input. -/\ndef sharedValue : Nat := 2\n' > "$shared/dep/D.lean"
remote_build mtime-dep "$shared/second" D
test_cmd_eq D run_targets mtime-dep
test_cmd_fails cmp "$W/old-mtimes/D.olean" "$shared_out/D.olean"
"$PYTHON" - "$W/old-mtimes" "$shared/dep" "$shared_out" <<'PY'
import os, sys
from pathlib import Path

old, dep, out = map(Path, sys.argv[1:])
for saved in old.iterdir():
    path = (dep if saved.suffix == '.lean' else out) / saved.name
    stamp = saved.stat()
    os.utime(path, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    assert path.stat().st_mtime_ns == stamp.st_mtime_ns, path
PY
remote_build mtime-edited "$shared/first" T.B
test_cmd_eq T.B run_targets mtime-edited
test_cmd_eq 'executed T.B' remote_results mtime-edited executed

# E has compiled against D, then Slow holds the request before M's decision.
# The second workspace changes D before Lake checks whether to keep M's proof. A service request takes an import by
# the digest of its record, so M's compile reads the D that the first build replayed and hashed, never the one the
# second workspace wrote. With the unused edit, D's contribution record on disk is no longer the one this build's
# producer recorded, so M's decision compiles it on `binding`, naming D (C5 step 3), against the old D: its `.olean`
# is the seed's. With the used edit the race build succeeds with an M compiled against the old D, and the next build
# sees D changed, compiles M again and fails, as a fresh build of the new D does.
for edit in unused used; do (
  shared="$W/race-$edit"
  export FAKE_CAS="$shared-cas" LAKE_CACHE_DIR="$shared.cache"
  make_shared "$shared"
  printf 'import D\n/-! The first reader of the shared module. -/\ndef e : Nat := 0\n' > "$shared/first/T/E.lean"
  printf 'import T.E\n/-! This action waits before reading its inputs. -/\ndef pause : Nat := 0\n' > "$shared/first/T/Slow.lean"
  printf 'import T.Slow\nimport D\n/-! A proof that depends on the shared value. -/\ntheorem m : sharedValue = 1 := rfl\n' > "$shared/first/T/M.lean"
  remote_build "race-seed-$edit" "$shared/first" T.M
  cp "$shared/first/$OUT/M.olean" "$W/race-$edit-M.olean"
  printf 'def otherE : Nat := 1\n' >> "$shared/first/T/E.lean"
  printf 'def otherPause : Nat := 1\n' >> "$shared/first/T/Slow.lean"
  barrier="$W/race-$edit.input"
  FAKE_INPUT_BARRIER="$barrier" FAKE_INPUT_BARRIER_TARGET=T.Slow \
    remote_build "race-$edit" "$shared/first" -v T.M &
  pid=$!
  trap 'touch "$barrier.go"; wait "$pid" || true' EXIT
  await_marker "$pid" "race-$edit" test -f "$barrier.ready"
  test_cmd_eq $'T.E\nT.Slow' run_targets "race-$edit"
  test_exp -s "$shared/first/$OUT/E.qcontrib"
  if [ "$edit" = unused ]; then
    printf 'def unrelated : Nat := 0\n' >> "$shared/dep/D.lean"
  else
    cp "$shared/dep/.lake/build/lib/lean/D.trace" "$W/race-used-D-old.trace"
    printf '/-! The changed shared input. -/\ndef sharedValue : Nat := 2\n' > "$shared/dep/D.lean"
  fi
  remote_build "race-dep-$edit" "$shared/second" D
  touch "$barrier.go"
  status=0
  wait "$pid" || status=$?
  trap - EXIT
  if [ "$edit" = unused ]; then
    test_exp "$status" = 0
    test_cmd_eq $'T.E\nT.Slow\nT.M' run_targets race-unused
    test_cmd usage_compiled "$(decisions race-unused)" T.M binding
    test_cmd_eq D usage_decision "$(decisions race-unused)" T.M provider
    test_cmd cmp "$W/race-unused-M.olean" "$shared/first/$OUT/M.olean"
  else
    test_exp "$status" = 0
    test_cmd_eq $'T.E\nT.Slow\nT.M' run_targets race-used
    assert_no_keep race-used
    "$PYTHON" - "$W/race-used.requests" "$W/race-used-D-old.trace" <<'PY'
import json, sys
from pathlib import Path

log, old = map(Path, sys.argv[1:])
want = json.loads(old.read_text())['remote']['outputs']['olean']['digest']
req, = (r['params'] for r in map(json.loads, log.read_text().splitlines())
        if r.get('method') == 'run' and r['params'].get('target') == 'T.M')
imp, = (i for i in req['inputs'] if i['rel'].endswith('/D.olean'))
assert 'path' not in imp and imp['digest'] == want, (imp, want)
PY
    # M's output is a compile against the old D: a fresh tree of the same sources with the old D compiles the same
    ctl="$W/race-used-old"
    make_shared "$ctl"
    cp "$shared/first/T/E.lean" "$shared/first/T/Slow.lean" "$shared/first/T/M.lean" "$ctl/first/T/"
    LAKE_CACHE_DIR="$ctl.cache" build_at race-used-old "$ctl/first" T.M
    test_cmd cmp "$ctl/first/$OUT/M.olean" "$shared/first/$OUT/M.olean"
    # The next build sees D changed and compiles M again, which fails, as a fresh build of the new D fails
    remote_status 1 race-used-next "$shared/first" -v T.M
    match_text 'T/M.lean' "$W/race-used-next.out"
    match_pat '^T\.M$' <(run_targets race-used-next)
    # T.E and T.Slow, which do not read sharedValue, may be kept; T.M never is
    no_match_pat '^kept T\.M$' <(remote_results race-used-next kept)
    test_exp ! -e "$shared/first/$OUT/M.olean"
    assert_no_records "$shared/first/$OUT/M"
    fresh="$W/race-used-new"
    make_shared "$fresh"
    cp "$shared/dep/D.lean" "$fresh/dep/D.lean"
    cp "$shared/first/T/E.lean" "$shared/first/T/Slow.lean" "$shared/first/T/M.lean" "$fresh/first/T/"
    build_status=0
    LAKE_CACHE_DIR="$fresh.cache" build_at race-used-new "$fresh/first" T.M || build_status=$?
    test_exp "$build_status" != 0
    match_text 'T/M.lean' "$W/race-used-new.out"
  fi
); done

# The fake reads M's inputs only after the second workspace replaced D, but the request takes D by the digest of D's
# record from this build, so M is compiled against the D that Lake hashed: M, whose proof needs the new D, fails and
# leaves no records and no keep; the next build sees D changed and compiles M against the new D, with a store entry.
(
  shared="$W/race-key"
  export LAKE_CACHE_DIR="$shared.cache"
  make_shared "$shared"
  printf 'module\n/-! A shared module-system input. -/\npublic def sharedValue : Nat := 1\n' > "$shared/dep/D.lean"
  printf 'import D\n/-! A proof over the shared input. -/\ntheorem m : sharedValue = 1 := rfl\n' > "$shared/first/T/M.lean"
  remote_build race-key-seed "$shared/first" T.M
  test_cmd entry_binds "$(usage_store)" "$shared/first" T.M
  printf 'import D\n/-! This proof only works with the new input. -/\ntheorem m : sharedValue = 2 := rfl\n' > "$shared/first/T/M.lean"
  barrier="$W/race-key.input"
  FAKE_INPUT_BARRIER="$barrier" FAKE_INPUT_BARRIER_TARGET=T.M remote_build race-key "$shared/first" T.M &
  pid=$!
  trap 'touch "$barrier.go"; wait "$pid" || true' EXIT
  await_marker "$pid" race-key test -f "$barrier.ready"
  test_cmd_eq T.M run_targets race-key
  printf 'module\n/-! The replacement shared input. -/\npublic def sharedValue : Nat := 2\n' > "$shared/dep/D.lean"
  remote_build race-key-dep "$shared/second" D
  touch "$barrier.go"
  status=0
  wait "$pid" || status=$?
  trap - EXIT
  test_exp "$status" = 1
  match_text 'T/M.lean' "$W/race-key.out"
  assert_no_keep race-key
  test_exp ! -e "$shared/first/$OUT/M.olean"
  assert_no_records "$shared/first/$OUT/M"
  remote_build race-key-next "$shared/first" T.M
  test_cmd_eq 'executed T.M' remote_results race-key-next executed
  test_cmd entry_binds "$(usage_store)" "$shared/first" T.M
)

# Control for race-key: the same held request, with D unchanged, compiles M with a store entry, so race-key's missing
# entry comes from the replaced D, not from the barrier.
(
  shared="$W/race-key-ctl"
  export FAKE_CAS="$shared-cas"
  make_shared "$shared"
  printf 'module\n/-! A shared module-system input. -/\npublic def sharedValue : Nat := 1\n' > "$shared/dep/D.lean"
  printf 'import D\n/-! A proof over the shared input. -/\ntheorem m : sharedValue = 1 := rfl\n' > "$shared/first/T/M.lean"
  remote_build race-key-ctl-seed "$shared/first" T.M
  printf 'import D\n/-! The same proof, compiled again. -/\ntheorem m : sharedValue = 1 := rfl\n' > "$shared/first/T/M.lean"
  barrier="$W/race-key-ctl.input"
  FAKE_INPUT_BARRIER="$barrier" FAKE_INPUT_BARRIER_TARGET=T.M remote_build race-key-ctl "$shared/first" T.M &
  pid=$!
  trap 'touch "$barrier.go"; wait "$pid" || true' EXIT
  await_marker "$pid" race-key-ctl test -f "$barrier.ready"
  touch "$barrier.go"
  wait "$pid"
  trap - EXIT
  test_cmd_eq 'executed T.M' remote_results race-key-ctl executed
  test_cmd entry_binds "$(usage_store)" "$shared/first" T.M
)

# The same race, but the service lost D's blobs, so the request is made again with D's files by path (`remakeLost`).
# Lake takes the closure's evidence when it makes that second request; the second workspace replaces D after it, while
# the service holds the second run (`FAKE_INPUT_BARRIER_AFTER=1`), so the compiler reads a D other than the one Lake
# hashed. D is a module-system file, whose import is several files (`.olean`, `.olean.server`, `.olean.private`, ...),
# so every one is dropped and all go by path together. M, whose proof needs the new D, compiles. Its trace, whatever its
# entry, holds the answers of the D the compile read, so with D back to the old value the next build compiles M again,
# and its proof fails.
(
  shared="$W/race-path"
  export FAKE_CAS="$shared-cas" LAKE_CACHE_DIR="$shared.cache"
  make_shared "$shared"
  printf 'module\n/-! A shared module-system input. -/\npublic def sharedValue : Nat := 1\n' > "$shared/dep/D.lean"
  printf 'import D\n/-! A proof over the shared input. -/\ntheorem m : sharedValue = 1 := rfl\n' > "$shared/first/T/M.lean"
  remote_build race-path-seed "$shared/first" T.M
  test_cmd entry_binds "$(usage_store)" "$shared/first" T.M
  # Every output of D's record, space-separated (FAKE_DROP_ONCE)
  drop=$("$PYTHON" -c 'import json, sys; o = json.load(open(sys.argv[1]))["remote"]["outputs"]
print(" ".join(sorted({v["digest"] for v in o.values()})))' "$shared/dep/.lake/build/lib/lean/D.trace")
  printf 'import D\n/-! This proof only works with the new input. -/\ntheorem m : sharedValue = 2 := rfl\n' > "$shared/first/T/M.lean"
  barrier="$W/race-path.input"
  FAKE_DROP_ONCE="$drop" FAKE_INPUT_BARRIER="$barrier" FAKE_INPUT_BARRIER_TARGET=T.M FAKE_INPUT_BARRIER_AFTER=1 \
    remote_build race-path "$shared/first" -v T.M &
  pid=$!
  trap 'touch "$barrier.go"; wait "$pid" || true' EXIT
  await_marker "$pid" race-path test -f "$barrier.ready"
  printf 'module\n/-! The replacement shared input. -/\npublic def sharedValue : Nat := 2\n' > "$shared/dep/D.lean"
  remote_build race-path-dep "$shared/second" D
  touch "$barrier.go"
  wait "$pid"
  trap - EXIT
  test_cmd_eq 'executed T.M' remote_results race-path executed
  "$PYTHON" - "$W/race-path.requests" $drop <<'PY'
import json, sys
from pathlib import Path

log, drops = Path(sys.argv[1]), set(sys.argv[2:])
runs = [r['params'] for r in map(json.loads, log.read_text().splitlines())
        if r.get('method') == 'run' and r['params'].get('target') == 'T.M']
assert len(runs) == 2, len(runs)
first, again = ([i for i in p['inputs'] if '/D.' in '/' + i['rel'].rsplit('/', 1)[-1]] for p in runs)
assert first and all('path' not in i and i['digest'] in drops for i in first), first
assert [i['rel'] for i in again] == [i['rel'] for i in first] and all('path' in i for i in again), again
PY
  for ext in qtrace qcontrib; do test_exp -s "$shared/first/$OUT/M.$ext"; done
  printf 'module\n/-! The first shared input again. -/\npublic def sharedValue : Nat := 1\n' > "$shared/dep/D.lean"
  remote_build race-path-back-dep "$shared/second" D
  status=0
  remote_build race-path-back "$shared/first" T.M || status=$?
  test_exp "$status" = 1
  match_text 'T/M.lean' "$W/race-path-back.out"
  assert_no_keep race-path-back
)

# Down at startup, unavailable only for B, and wait until a probe sees the outage. B's decision reads only the local
# usage store, where the service compile left B's entry, so B is kept with no service.
make_chain "$W/unreachable"
export LAKE_CACHE_DIR="$W/unreachable.cache"
remote_build unreachable-seed "$W/unreachable" T.B
cp "$W/unreachable/$OUT/B.olean" "$W/unreachable-seed-B.olean"
unused_edit "$W/unreachable"
LAKE_REMOTE_EXEC_FALLBACK=local FAKE_UNREACHABLE=1 remote_build unreachable "$W/unreachable" -v T.B
hello_only unreachable
test_cmd_eq $'kept T.B\nlocal T.A' remote_results unreachable
assert_kept unreachable "$W/unreachable" T.B "$W/unreachable-seed-B.olean"
match_text 'lake: remote: unreachable; 0 cached (0 from manifest), 0 executed, 1 local;' "$W/unreachable.out"
clean_compare unreachable "$W/unreachable" T.B

make_chain "$W/fallback"
export LAKE_CACHE_DIR="$W/fallback.cache"
remote_build fallback-seed "$W/fallback" T.B
write_a "$W/fallback" 3
LAKE_REMOTE_EXEC_FALLBACK=local FAKE_UNAVAILABLE_TARGET=T.B remote_build fallback "$W/fallback" -v T.B
test_cmd_eq $'T.A\nT.B' run_targets fallback
test_cmd_eq $'executed T.A\nlocal T.B' remote_results fallback
match_text 'Built T.B' "$W/fallback.out"
test_cmd entry_binds "$(usage_store)" "$W/fallback" T.B

(
  make_chain "$W/wait"
  export LAKE_CACHE_DIR="$W/wait.cache"
  remote_build wait-seed "$W/wait" T.B
  write_a "$W/wait" 4
  LAKE_REMOTE_EXEC_FALLBACK=wait FAKE_DOWN_AT_TARGET=T.B FAKE_DOWN_FILE="$W/down" \
    remote_build wait "$W/wait" -v T.B &
  pid=$!
  trap '
    # A failed marker wait can exit before the service trips the outage.
    while [ ! -e "$W/down" ] && kill -0 "$pid" 2>/dev/null; do sleep 0.1; done
    rm -f "$W/down"
    wait "$pid" || true
  ' EXIT
  await_marker "$pid" wait grep -q '"answer": "hello".*"reachable": false' "$W/wait.requests"
  rm -f "$W/down"
  wait "$pid"
  trap - EXIT
  test_cmd "$PYTHON" "$HERE/../remoteExec/fallback_check.py" retry "$W/wait.requests" 0 T.B
  test_cmd_eq $'T.A\nT.B\nT.B' run_targets wait
  test_cmd_eq $'executed T.A\nexecuted T.B' remote_results wait
  # one decision, though the request of B ran twice
  test_cmd_eq 1 grep -cF '"module":"T.B"' "$(decisions wait)"
  test_cmd usage_compiled "$(decisions wait)" T.B question 'const a '
)

# A stale B keeps under fail when startup already knows the service is down: its decision reads only the local usage
# store. A, up to date, still replays.
make_chain "$W/fail-down"
export LAKE_CACHE_DIR="$W/fail-down.cache"
remote_build fail-down-seed "$W/fail-down" T.B
cp "$W/fail-down/$OUT/B.olean" "$W/fail-down-seed-B.olean"
unused_edit "$W/fail-down"
remote_build fail-down-a "$W/fail-down" T.A
FAKE_UNREACHABLE=1 remote_status 0 fail-down "$W/fail-down" T.B
hello_only fail-down
test_cmd_eq $'kept T.B\nlocal-cache T.A' remote_results fail-down
assert_kept fail-down "$W/fail-down" T.B "$W/fail-down-seed-B.olean"
clean_compare fail-down "$W/fail-down" T.B

# Build A to completion before each arm. --no-build neither sends B nor commits a new trace, mapping or store entry:
# a keep writes outputs, so --no-build makes no decision, and B, stale after either edit, needs a build, which it
# refuses (exit 3), whether the service answers or not.
for policy in local fail; do (
  export LAKE_CACHE_DIR="$W/nobuild-$policy-cache" FAKE_CAS="$W/nobuild-$policy-cas"
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  tree="$W/nobuild-$policy"
  make_chain "$tree"
  remote_build "nobuild-$policy-seed" "$tree" T.B
  unused_edit "$tree"
  for edit in unused used; do
    if [ "$edit" = used ]; then write_a "$tree" 5; fi
    label="nobuild-$policy-$edit"
    # A builds with the service answering (the arm before left FAKE_UNREACHABLE set for its last --no-build)
    unset FAKE_UNREACHABLE
    remote_build "$label-dep" "$tree" T.A
    test_cmd_eq T.A run_targets "$label-dep"
    cp "$tree/$OUT/B.trace" "$W/$label.trace"
    cp -r "$LAKE_CACHE_DIR/outputs/cutoff" "$W/$label-outputs"
    cp -r "$(usage_store)/idx" "$W/$label-idx"
    for down in 0 1; do
      if [ "$down" = 1 ]; then export FAKE_UNREACHABLE=1; else unset FAKE_UNREACHABLE; fi
      LAKE_REMOTE_EXEC_FALLBACK="$policy" remote_status 3 "$label-$down" "$tree" -v --no-build T.B
      hello_only "$label-$down"
      test_cmd cmp "$W/$label.trace" "$tree/$OUT/B.trace"
      test_cmd diff -r "$W/$label-outputs" "$LAKE_CACHE_DIR/outputs/cutoff"
      test_cmd diff -r "$W/$label-idx" "$(usage_store)/idx"
      test_cmd usage_undecided "$(decisions "$label-$down")" T.B
      test_cmd "$PYTHON" "$HERE/../remoteExec/lines_check.py" "$W/$label-$down.jsonl" --modules T.A,T.B \
        --expect 'T.B:result=error,code=no-build' --expect 'T.A:result=stamp'
    done
  done
); done

# Use the actual release Lake, not a synthetic trace with files removed.
if [ -z "${C_SOURCE_REFERENCE_LAKE:-}" ]; then
  echo 'REFERENCE NOT RUN: the replay of a release build requires C_SOURCE_REFERENCE_LAKE (release Lake)'
else (
  export FAKE_CAS="$W/release-cas" LAKE_CACHE_DIR="$W/release.cache"
  test_exp -x "$C_SOURCE_REFERENCE_LAKE"
  make_chain "$W/release"
  LAKE="$C_SOURCE_REFERENCE_LAKE" remote_build release-seed "$W/release" T.B
  assert_no_records "$W/release/$OUT/A"
  assert_no_records "$W/release/$OUT/B"
  cp "$W/release/$OUT/B.trace" "$W/release-B.trace"
  remote_build release-replay "$W/release" -v T.B
  hello_only release-replay
  match_text 'Replayed T.B' "$W/release-replay.out"
  test_cmd_eq $'local-cache T.A\nlocal-cache T.B' remote_results release-replay
  assert_record "$W/release-B.trace" "$W/release/$OUT/B.trace" "$W/release-replay.jsonl"
  unused_edit "$W/release"
  remote_build release-stale "$W/release" T.B
  test_cmd_eq $'T.A\nT.B' run_targets release-stale
  test_cmd_eq $'executed T.A\nexecuted T.B' remote_results release-stale
  test_cmd usage_compiled "$(decisions release-stale)" T.B no-entry
  test_cmd entry_binds "$(usage_store)" "$W/release" T.B
); fi

# A service compile keeps B from the usage store in a fresh tree whose `a` has the same value, in service mode and in a
# local build alike: the store holds the records themselves, which need no service.
(
  tree="$W/checked"
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true LAKE_CACHE_DIR="$W/checked-cache"
  make_recheck "$tree"
  remote_build checked-seed "$tree" T.B
  cp -r "$LAKE_CACHE_DIR" "$W/checked-local-cache"
  for mode in local remote; do
    make_recheck "$W/checked-$mode"
    unused_edit "$W/checked-$mode"
  done
  LAKE_CACHE_DIR="$W/checked-local-cache" build_at checked-local "$W/checked-local" -v T.B
  remote_build checked-remote "$W/checked-remote" -v T.B
  test_cmd_eq T.A run_targets checked-remote
  test_cmd_eq 'kept T.B' remote_results checked-remote kept
  no_match_text 'Built T.B' "$W/checked-local.out"
  assert_kept checked-local "$W/checked-local" T.B "$tree/$OUT/B.olean"
  assert_kept checked-remote "$W/checked-remote" T.B "$tree/$OUT/B.olean"
  clean_compare checked "$W/checked-remote" T.B
)

# A B that the fallback compiled here (no service record) keeps its outputs as a service compile's do: its local
# compile wrote its usage store entry. stale: an unused edit keeps it in service mode; fallback: the same while the
# service is unavailable for B; restored: B's newest entry (a = 2) no longer holds, and the decision keeps the older
# service compile's (a = 1).
for arm in stale fallback restored; do (
  export FAKE_CAS="$W/recordless-$arm-cas" LAKE_CACHE_DIR="$W/recordless-$arm-cache"
  tree="$W/recordless-$arm"
  make_chain "$tree"
  if [ "$arm" = restored ]; then
    export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
    remote_build recordless-restored-service "$tree" T.B
    test_cmd_eq $'executed T.A\nexecuted T.B' remote_results recordless-restored-service
    cp "$tree/$OUT/B.trace" "$W/recordless-restored-seed.trace"
    cp "$tree/$OUT/B.olean" "$W/recordless-restored-seed.olean"
    write_a "$tree" 2
  fi
  LAKE_REMOTE_EXEC_FALLBACK=local FAKE_UNAVAILABLE_TARGET=T.B remote_build "recordless-$arm-seed" "$tree" T.B
  test_cmd_eq $'executed T.A\nlocal T.B' remote_results "recordless-$arm-seed"
  "$PYTHON" -c 'import json,sys; assert json.load(open(sys.argv[1])).get("remote") is None' "$tree/$OUT/B.trace"
  if [ "$arm" != restored ]; then cp "$tree/$OUT/B.olean" "$W/recordless-$arm-seed.olean"; fi
  if [ "$arm" = restored ]; then write_a "$tree" 1; fi
  unused_edit "$tree"
  if [ "$arm" = fallback ]; then
    LAKE_REMOTE_EXEC_FALLBACK=local FAKE_UNAVAILABLE_TARGET=T.B remote_build recordless-fallback "$tree" -v T.B
    match_pat '^lake: usage: [0-9]+ executed, [0-9]+ cached, [0-9]+ local, 1 kept$' "$W/recordless-fallback.out"
  else
    remote_build "recordless-$arm" "$tree" -v T.B
  fi
  test_cmd_eq T.A run_targets "recordless-$arm"
  test_cmd_eq $'executed T.A\nkept T.B' remote_results "recordless-$arm"
  match_text 'Replayed T.B' "$W/recordless-$arm.out"
  assert_kept "recordless-$arm" "$tree" T.B "$W/recordless-$arm-seed.olean"
  if [ "$arm" = restored ]; then
    test_cmd_eq 2 grep -c . <(usage_entries "$(usage_store)" T.B)
    test_exp "$(dep_hash "$W/recordless-restored-seed.trace")" != "$(dep_hash "$tree/$OUT/B.trace")"
  fi
  clean_compare "recordless-$arm" "$tree" T.B
); done

# With restore off, a current A comes from the cache before compiling B. The modules with a store entry of their
# current records are the same in service and local mode after each step.
keys() {
  local mod
  for mod in A B C; do
    if entry_binds "$(usage_store)" "$1" "T.$mod" 2> /dev/null; then printf '%s\n' "$mod"; fi
  done
}
(
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=false FAKE_CAS="$W/norestore-cas"
  for mode in service local; do
    tree="$W/norestore-$mode"
    export LAKE_CACHE_DIR="$W/norestore-$mode-cache"
    driver=remote_build
    if [ "$mode" = local ]; then driver=build_at; fi
    make_chain "$tree"
    "$driver" "norestore-$mode-seed" "$tree" T.C
    keys "$tree" > "$W/norestore-$mode-seed.keys"
    printf '\ndef unusedB : Nat := 0\n' >> "$tree/T/B.lean"
    "$driver" "norestore-$mode-b" "$tree" T.C
    keys "$tree" > "$W/norestore-$mode-b.keys"
    snapshot_traces "norestore-$mode" "$tree"
    unused_edit "$tree"
    "$driver" "norestore-$mode-a" "$tree" -v T.C
    keys "$tree" > "$W/norestore-$mode-a.keys"
  done
  match_text 'executed T.B' <(remote_results norestore-service-b)
  test_cmd_eq $'A\nB\nC' cat "$W/norestore-service-seed.keys"
  for step in seed b a; do test_cmd cmp "$W/norestore-local-$step.keys" "$W/norestore-service-$step.keys"; done
  test_cmd_eq "$(remote_results norestore-service-a kept)" local_keeps norestore-local "$W/norestore-local"
)

# A service outage costs B nothing: its decision reads only the local usage store, so B is kept during the outage, and
# the build after it, with the service back, sends nothing (the fallback's A and the kept B have no service record,
# which nothing asks for). The build after the next unused edit keeps B again, and an importer's request promotes the
# kept B first, as it does every input of a service action with no service record (one run of B's action).
make_chain "$W/accept-fallback"
export LAKE_CACHE_DIR="$W/accept-fallback.cache"
remote_build accept-seed "$W/accept-fallback" T.B
cp "$W/accept-fallback/$OUT/B.olean" "$W/accept-seed-B.olean"
unused_edit "$W/accept-fallback"
LAKE_REMOTE_EXEC_FALLBACK=local FAKE_UNREACHABLE=1 remote_build accept "$W/accept-fallback" -v T.B
hello_only accept
test_cmd_eq $'kept T.B\nlocal T.A' remote_results accept
assert_kept accept "$W/accept-fallback" T.B "$W/accept-seed-B.olean"
remote_build accept-replay "$W/accept-fallback" T.B
hello_only accept-replay
test_cmd_eq $'local-cache T.A\nlocal-cache T.B' remote_results accept-replay
printf '\ndef unusedAgain : Nat := 0\n' >> "$W/accept-fallback/T/A.lean"
remote_build accept-keep "$W/accept-fallback" -v T.B
test_cmd_eq T.A run_targets accept-keep
test_cmd_eq $'executed T.A\nkept T.B' remote_results accept-keep
assert_kept accept-keep "$W/accept-fallback" T.B "$W/accept-seed-B.olean"
clean_compare accept "$W/accept-fallback" T.B
remote_build accept-importer "$W/accept-fallback" T.C
test_cmd_eq $'T.B\nT.C' run_targets accept-importer

# An unverified service runs nothing: B, stale after an unused edit of A, keeps from the local usage store, and C,
# whose own source changed, needs a compile that the refused service cannot run.
make_chain "$W/refused"
export LAKE_CACHE_DIR="$W/refused.cache"
remote_build refused-seed "$W/refused" T.C
cp "$W/refused/$OUT/B.olean" "$W/refused-seed-B.olean"
unused_edit "$W/refused"
remote_build refused-a "$W/refused" T.A
printf '\ndef cEdit : Nat := c + 1\n' >> "$W/refused/T/C.lean"
LAKE_REMOTE_EXEC_FALLBACK=local FAKE_UNVERIFIED=1 remote_status 1 refused "$W/refused" -v T.C
hello_only refused
match_text 'did not verify its toolchain' "$W/refused.out"
assert_kept refused "$W/refused" T.B "$W/refused-seed-B.olean"
"$PYTHON" - "$W/refused.jsonl" <<'PY'
import json, sys

rows = {r['target']: r for r in map(json.loads, open(sys.argv[1])) if r['kind'] == 'lean'}
assert rows['T.A']['result'] == 'local-cache', rows
assert rows['T.B']['result'] == 'kept', rows
assert rows['T.C']['result'] == 'error' and rows['T.C']['code'] == 'toolchain-unverified', rows
assert rows['T.C']['exitCode'] is None, rows
PY
clean_compare refused "$W/refused" T.B

# A stale B keeps the first of its entries whose questions hold. B's first compile (a = 1 - 1) has an entry; `2 - 2`
# sends B again, whose entry is the newest; `1 - 1` with an unused edit (so that no input hash repeats) makes the newest
# entry's question about `a` change, and the decision keeps the first compile's.
(
  tree="$W/recheck-index"
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  export LAKE_CACHE_DIR="$W/recheck-index-cache" FAKE_CAS="$W/recheck-index-cas"
  make_recheck "$tree"
  remote_build recheck-index-seed "$tree" T.B
  test_cmd_eq $'T.A\nT.B' run_targets recheck-index-seed
  test_cmd_eq $'executed T.A\nexecuted T.B' remote_results recheck-index-seed
  cp "$tree/$OUT/B.trace" "$W/recheck-index-seed.trace"
  cp "$tree/$OUT/B.olean" "$W/recheck-index-seed.olean"
  write_a "$tree" '2 - 2'
  remote_build recheck-index-changed "$tree" T.B
  test_cmd_eq $'T.A\nT.B' run_targets recheck-index-changed
  test_cmd_eq $'executed T.A\nexecuted T.B' remote_results recheck-index-changed
  test_cmd usage_compiled "$(decisions recheck-index-changed)" T.B question 'const a '
  write_a "$tree" '1 - 1'
  unused_edit "$tree"
  remote_build recheck-index-restored "$tree" -v T.B
  test_cmd_eq T.A run_targets recheck-index-restored
  test_cmd_eq $'executed T.A\nkept T.B' remote_results recheck-index-restored
  assert_kept recheck-index-restored "$tree" T.B "$W/recheck-index-seed.olean"
  test_cmd_eq 2 usage_decision "$(decisions recheck-index-restored)" T.B candidates
  test_exp "$(dep_hash "$W/recheck-index-seed.trace")" != "$(dep_hash "$tree/$OUT/B.trace")"
  clean_compare recheck-index "$tree" T.B
)

# A stale B whose saved trace does not parse goes to its decision, as a missing trace does, which keeps the entry of
# its compile, on the service (restored) or here (local).
for arm in restored local; do (
  tree="$W/invalid-$arm"
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  export LAKE_CACHE_DIR="$W/invalid-$arm-cache" FAKE_CAS="$W/invalid-$arm-cas"
  make_chain "$tree"
  if [ "$arm" = restored ]; then
    remote_build invalid-restored-seed "$tree" T.B
    test_cmd_eq $'executed T.A\nexecuted T.B' remote_results invalid-restored-seed
  else
    build_at invalid-local-seed "$tree" T.B
  fi
  cp "$tree/$OUT/B.trace" "$W/invalid-$arm-seed.trace"
  cp "$tree/$OUT/B.olean" "$W/invalid-$arm-seed.olean"
  printf 'not a trace' > "$tree/$OUT/B.trace"
  unused_edit "$tree"
  remote_build "invalid-$arm" "$tree" -v T.B
  test_cmd_eq T.A run_targets "invalid-$arm"
  test_cmd_eq $'executed T.A\nkept T.B' remote_results "invalid-$arm"
  assert_kept "invalid-$arm" "$tree" T.B "$W/invalid-$arm-seed.olean"
  test_exp "$(dep_hash "$W/invalid-$arm-seed.trace")" != "$(dep_hash "$tree/$OUT/B.trace")"
  clean_compare "invalid-$arm" "$tree" T.B
); done

# An archive restore marks B's readable trace, but an unused edit keeps the service compile from the usage store
# without sending B. Given the cache from before that keep, minus its usage store, the same tree sends B rather than
# keeping the archive's outputs.
(
  seed="$W/archive-index-seed"
  tree="$W/archive-index"
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  export LAKE_CACHE_DIR="$W/archive-index-cache" FAKE_CAS="$W/archive-index-cas"
  make_chain "$seed"
  remote_build archive-index-seed "$seed" T.B -o "$W/archive-index-outputs.jsonl"
  test_cmd_eq $'executed T.A\nexecuted T.B' remote_results archive-index-seed
  cp "$seed/$OUT/B.olean" "$W/archive-index-seed.olean"
  mkdir -p "$W/archive-only-cache/artifacts"
  cp "$LAKE_CACHE_DIR/artifacts/"*.ltar "$W/archive-only-cache/artifacts/"
  LAKE_CACHE_DIR="$W/archive-only-cache" test_run -d "$seed" cache add "$W/archive-index-outputs.jsonl"
  make_chain "$tree"
  LAKE_CACHE_DIR="$W/archive-only-cache" remote_build archive-unpack "$tree" --no-build T.B
  hello_only archive-unpack
  test_cmd_eq $'local-cache T.A\nlocal-cache T.B' remote_results archive-unpack
  "$PYTHON" - "$tree/$OUT/B.trace" <<'PY'
import json, sys
trace = json.load(open(sys.argv[1]))
assert trace['fromArchive'] is True and trace.get('remote') is None, trace
PY
  unused_edit "$tree"
  cp -r "$tree" "$W/archive-index-sent"
  cp -r "$LAKE_CACHE_DIR" "$W/archive-sent-cache"
  rm -rf "$W/archive-sent-cache/usage"
  remote_build archive-index-restored "$tree" -v T.B
  test_cmd_eq T.A run_targets archive-index-restored
  test_cmd_eq $'executed T.A\nkept T.B' remote_results archive-index-restored
  assert_kept archive-index-restored "$tree" T.B "$W/archive-index-seed.olean"
  clean_compare archive-index "$tree" T.B
  LAKE_CACHE_DIR="$W/archive-sent-cache" FAKE_CAS="$W/archive-sent-cas" \
    remote_build archive-index-sent "$W/archive-index-sent" -v T.B
  test_cmd_eq $'T.A\nT.B' run_targets archive-index-sent
  test_cmd_eq $'executed T.A\nexecuted T.B' remote_results archive-index-sent
  test_cmd usage_compiled "$(decisions archive-index-sent)" T.B no-entry
)

# `module` files in service mode: the keep before sending and the store entry after a service compile take the same
# module-file decisions as a local build, each tree with a store of its own. `MA` and `MB` are `module` files (`MB`
# publicly imports `MA` and reads `ma`), `MK` is a `module` file that `MB` reaches only through a `meta` import of `MJ`
# over `MJ`'s private import (so `MB` loads `MK` for its IR only), and `MC`, a plain file, imports `MB`. An edit to `MA`
# that `MB` does not read keeps `MB` and `MC`, in service mode and in local mode alike; an edit to `MK`'s value, which
# `MB` runs at elaboration, compiles `MB`. The unread edit is a theorem.
make_module_chain() {
  make_pkg "$1"
  printf 'module\npublic def ma : Nat := %s\n%s' "${2:-1}" "${3:-}" > "$1/T/MA.lean"
  printf 'module\npublic def mk : Nat := %s\n' "${4:-1}" > "$1/T/MK.lean"
  printf 'module\nimport T.MK\npublic def mj : Nat := mk\n' > "$1/T/MJ.lean"
  printf 'module\npublic import T.MA\npublic import T.MJ\npublic meta import T.MJ\n#eval s!"MB-eval-marker mj={mj}"\npublic def mb : Nat := ma + 1\n' \
    > "$1/T/MB.lean"
  printf 'import T.MB\n/-! A plain importer of a `module` file. -/\ndef mc : Nat := mb + 1\n' > "$1/T/MC.lean"
}
(
  export LAKE_CACHE_DIR="$W/module-cache" FAKE_CAS="$W/module-cas"
  make_module_chain "$W/module-service"
  make_module_chain "$W/module-local"
  remote_build module-seed "$W/module-service" T.MC
  LAKE_CACHE_DIR="$W/module-local-cache" build_at module-local-seed "$W/module-local" T.MC
  for m in MA MB MC; do
    test_cmd entry_binds "$(usage_store)" "$W/module-service" "T.$m"
    test_cmd entry_binds "$W/module-local-cache/usage/v1" "$W/module-local" "T.$m"
  done
  # an edit to `MA` that `MB` does not read: `MA` runs, `MB` and `MC` are kept. RED in both modes until an S1 src
  # defect is fixed: no build answers `MB`'s read of `MK`'s IR (`uncacheable:io: no digests:T.MK:ir`), though C2's
  # `.qcontrib` holds a complete row set per view, the `ir` view included, so `MB` always compiles (a liveness gap)
  for tree in "$W/module-service" "$W/module-local"; do make_module_chain "$tree" 1 $'public theorem unused : True := trivial\n'; done
  remote_build module-unused "$W/module-service" -v T.MC
  test_cmd_eq T.MA run_targets module-unused
  match_text 'kept T.MB' <(remote_results module-unused)
  no_match_text 'Built T.MC' "$W/module-unused.out"
  LAKE_CACHE_DIR="$W/module-local-cache" build_at module-local-unused "$W/module-local" -v T.MC
  no_match_text 'Built T.MB' "$W/module-local-unused.out"
  no_match_text 'Built T.MC' "$W/module-local-unused.out"
  test_cmd usage_kept "$(decisions module-local-unused)" T.MB
  # an edit to `MK`'s value, which `MB` loads for its IR only and runs: `MB` compiles in both modes
  for tree in "$W/module-service" "$W/module-local"; do
    make_module_chain "$tree" 1 $'public theorem unused : True := trivial\n' 2
  done
  remote_build module-ir "$W/module-service" -v T.MC
  match_text 'executed T.MB' <(remote_results module-ir)
  match_text 'MB-eval-marker mj=2' "$W/module-ir.out"
  LAKE_CACHE_DIR="$W/module-local-cache" build_at module-local-ir "$W/module-local" -v T.MC
  match_text 'Built T.MB' "$W/module-local-ir.out"
  match_text 'MB-eval-marker mj=2' "$W/module-local-ir.out"
)
