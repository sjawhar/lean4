#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh
export LAKE_REMOTE_EXEC_LAZY=1

seed_chain
LAKE_REMOTE_EXEC_LAZY=0 service_at lean-expected "$W/seed" env lean T/C.lean

# L-1: a lost materialization names A's digest and the retry succeeds after one rebuild.
fresh_chain fetch-repair
assert_held fetch-repair "$W/fetch-repair" "${chain[@]}"
a=$(remote_digest "$W/fetch-repair" T.A olean)
FAKE_MATERIALIZE_FAIL=UNAVAILABLE:T/A.olean FAKE_MATERIALIZE_FAIL_ONCE=1 \
  service_at repaired "$W/fetch-repair" env lean T/C.lean
test_cmd_eq 'T.A!' module_runs repaired
lazy_check fetch-once "$W/repaired.requests" "$a"
match_command lean-expected "$W/seed" repaired "$W/fetch-repair"
no_match_text unreachable <(cat "$W/repaired.stdout" "$W/repaired.stderr")
files_match "$W/seed" "$W/fetch-repair" "${imports[@]}"

# L-2: do not let an action-cache hit for B bypass input resolution. A is already
# traced in this tree and only B's source is new, so the first digest consumer is B.
fresh_chain run-repair T.A
printf '\ndef recoveryEdit : Nat := b\n' >> "$W/run-repair/T/B.lean"
a=$(remote_digest "$W/run-repair" T.A olean)
FAKE_DROP_ONCE="$a" remote_build lost-input "$W/run-repair" T.B
test_cmd_eq $'T.B\nT.A!\nT.B' module_runs lost-input
test_exp -f "$FAKE_CAS.dropped-${a%/*}"
lazy_check by-digest "$W/lost-input.requests" "$W/run-repair" T.B T.A olean
held_only "$W/run-repair" T.B

# L-2 where the outputs stamp takes A (the artifact cache written and every artifact restored, A's outputs here from an
# eager build): no job of this build runs or replays A, and when the service has lost the olean of A that B's request
# names by digest, A's file is on this machine, so B's request is sent once more with it by path, as LINUX-2596's R16
# sends it, and no action of A runs again.
(
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true FAKE_CAS="$W/stamp-lost-cas"
  new_chain stamp-lost
  tree="$W/stamp-lost"
  LAKE_REMOTE_EXEC_LAZY=0 remote_build stamp-lost-seed "$tree" T.A
  a=$(remote_digest "$tree" T.A olean)
  FAKE_DROP_ONCE="$a" status_is 0 remote_build stamp-lost-read "$tree" T.B
  test_cmd_eq 'stamp T.A' remote_results stamp-lost-read stamp
  test_cmd_eq $'T.B\nT.B' module_runs stamp-lost-read
  test_exp -f "$FAKE_CAS.dropped-${a%/*}"
  lazy_check lost-by-path "$W/stamp-lost-read.requests" "$tree" T.B T.A olean
)

# L-2 where B's request names A's olean at its artifact-cache entry (the cache written, artifacts not restored): A's
# outputs come from a local build, B's request promotes A on the service, and the lost olean, whose promoted file is on
# this machine, goes by path in B's request sent once more.
(
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=false FAKE_CAS="$W/cache-path-cas"
  new_chain cache-path-seed
  LAKE_REMOTE_EXEC_LAZY=0 remote_build cache-path-seed "$W/cache-path-seed" T.A
  a=$(remote_digest "$W/cache-path-seed" T.A olean)
  new_chain cache-path
  tree="$W/cache-path"
  build_at cache-path-local "$tree" T.A
  FAKE_DROP_ONCE="$a" status_is 0 remote_build cache-path-read "$tree" T.B
  test_cmd_eq $'T.A\nT.B\nT.B' module_runs cache-path-read
  test_exp -f "$FAKE_CAS.dropped-${a%/*}"
)

# L-3: a lost output cannot be rebuilt under --no-build. Use a different once marker.
fresh_chain no-build
FAKE_MATERIALIZE_FAIL=UNAVAILABLE:/T/A.olean FAKE_MATERIALIZE_FAIL_ONCE=1 \
  status_is nonzero service_at no-build-fetch "$W/no-build" setup-file T/C.lean --no-build --no-cache
match_text T.A "$W/no-build-fetch.stderr"
test_cmd_eq '' requests no-build-fetch run
match_text lib/lean/T/A.olean <(materialized no-build-fetch)

# L-4: no bridge is configured, so env cannot reconstruct an output held by the service.
fresh_chain no-session
service_at no-session-setup "$W/no-session" build +T.B:olean
held_only "$W/no-session" T.A
held_only "$W/no-session" T.B olean
status_is nonzero lake_at no-session-read "$W/no-session" env lean T/C.lean
for text in T/A.olean T.A LAKE_REMOTE_EXEC; do match_text "$text" "$W/no-session-read.stderr"; done
test_cmd_eq '' requests no-session-read

# L-5: an outage instead of a lost digest. A build may compile locally. The
# fail and wait cases run the reader on separate copies that still have held outputs.
fresh_chain outage
cp -r "$W/outage" "$W/outage-local"
touch "$W/down"
FAKE_DOWN_FILE="$W/down" LAKE_REMOTE_EXEC_FALLBACK=local \
  status_is 3 service_at outage-no-build "$W/outage-local" build +T.A:olean --no-build
match_text '--no-build forbids compiling' <(cat "$W/outage-no-build.stdout" "$W/outage-no-build.stderr")
test_cmd_eq 'local-cache T.A' remote_results outage-no-build
held_only "$W/outage-local" T.A
FAKE_DOWN_FILE="$W/down" LAKE_REMOTE_EXEC_FALLBACK=local \
  service_at outage-local "$W/outage-local" build +T.A:olean
match_text 'local T.A' <(remote_results outage-local)
test_cmd_eq 'local T.A' remote_results outage-local
test_exp -f "$W/outage-local/$OUT/A.olean"
FAKE_DOWN_FILE="$W/down" status_is 75 service_at outage-fail "$W/outage" env lean T/C.lean
held_only "$W/outage" T.A
FAKE_DOWN_FILE="$W/down" LAKE_REMOTE_EXEC_FALLBACK=wait \
  service_at outage-wait "$W/outage" env lean T/C.lean &
pid=$!
if ! await_marker "$pid" outage-wait grep -q '"answer": "hello".*"reachable": false' "$W/outage-wait.requests"; then
  rm "$W/down"
  wait "$pid" || true
  exit 1
fi
rm "$W/down"
wait "$pid"
test_cmd_eq $'lib/lean/T/A.olean\nlib/lean/T/B.olean' materialized outage-wait
match_command lean-expected "$W/seed" outage-wait "$W/outage"

# L-6: the hash reply is deliberately short, and must not leave an incomplete trace.
new_chain hash-short
FAKE_CAS="$W/hash-short-cas" FAKE_HASH_SHORT=1 remote_status 1 hash-short "$W/hash-short" T.A
test_cmd "$PYTHON" "$REMOTE_FIXTURES/lines_check.py" "$W/hash-short.jsonl" --modules T.A \
  --expect 'T.A:result=error,code=materialize'
test_exp ! -e "$W/hash-short/$OUT/A.trace"
test_cmd_eq '' requests hash-short materialize
match_text '0 cached (0 from manifest), 1 executed, 0 local;' "$W/hash-short.out"

# A hash upload outage must not discard a compile whose outputs the service can still supply.
new_chain hash-outage
FAKE_CAS="$W/hash-outage-cas" FAKE_UNAVAILABLE_TARGET=T.A:hashes LAKE_REMOTE_EXEC_FALLBACK=local \
  remote_build hash-outage "$W/hash-outage" T.A
test_cmd_eq 'T.A' module_runs hash-outage
test_cmd_eq 'T.A:hashes' lazy_check runs "$W/hash-outage.requests" LakeHash
test_cmd_eq 'executed T.A' remote_results hash-outage
match_text '0 cached (0 from manifest), 1 executed, 0 local;' "$W/hash-outage.out"
lazy_check all-fetched "$W/hash-outage.requests" "$W/hash-outage" T.A

# L-7: a lost kept output must not be replaced by a different action's result.
# The next build must succeed without cleaning the tree.
(
  export LAKE_USAGE_CUTOFF=1 LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  export FAKE_CAS="$W/stale-cas"
  new_chain stale
  unused_edit "$W/stale"
  remote_build stale "$W/stale" T.B
  cp "$W/stale/$OUT/B.trace" "$W/stale-before.trace"

  sed_i 's/^def unused : Nat := 0$/def unused : Nat := 1/' "$W/stale/T/A.lean"
  remote_build stale-keep "$W/stale" T.B
  test_cmd_eq T.A module_runs stale-keep
  test_cmd_eq $'executed T.A\nkept T.B' remote_results stale-keep
  lazy_check same-record "$W/stale-before.trace" "$W/stale/$OUT/B.trace" "$W/stale-keep.jsonl" T.B
  ilean="$W/stale/$OUT/B.ilean"
  test_exp ! -e "$ilean"
  test_exp ! -e "$ilean.hash"
  old_keys=$(lazy_check trace-keys "$W/stale" T.B)
  lost_digest=$(remote_digest "$W/stale" T.B ilean)
  test_cmd rm -- "$FAKE_CAS/${lost_digest%%/*}"

  status_is nonzero service_at stale-read "$W/stale" build +T.B:ilean
  match_pat '^lib/lean/T/B\.ilean$' <(materialized stale-read)
  for text in T.B B.ilean "$lost_digest" 'lake build T.B'; do
    match_text "$text" <(cat "$W/stale-read.stdout" "$W/stale-read.stderr")
  done
  test_exp ! -e "$ilean"
  test_exp ! -e "$ilean.hash"

  service_at stale-rebuild "$W/stale" build +T.B:ilean
  match_pat '^T\.B!?$' <(module_runs stale-rebuild)
  new_keys=$(lazy_check trace-keys "$W/stale" T.B)
  test_exp "${old_keys##* }" != "${new_keys##* }"

  new_chain stale-clean
  cp "$W/stale/T/A.lean" "$W/stale-clean/T/A.lean"
  FAKE_CAS="$W/stale-clean-cas" LAKE_REMOTE_EXEC_LAZY=0 \
    service_at stale-eager "$W/stale-clean" build +T.B:ilean
  files_match "$W/stale-clean" "$W/stale" T.B:ilean
)

# L-8: env may retry the selected action, but cannot build a changed dependency.
(
  export LAKE_USAGE_CUTOFF=0 FAKE_CAS="$W/env-stale-cas"
  fresh_chain env-stale T.B
  tree="$W/env-stale"
  a=$(remote_digest "$tree" T.A olean)
  b=$(remote_digest "$tree" T.B olean)
  unused_edit "$tree"
  test_cmd rm -- "$FAKE_CAS/${a%%/*}" "$FAKE_CAS/${b%%/*}"

  status_is nonzero service_at env-stale-read "$tree" env lean T/C.lean
  match_text lib/lean/T/B.olean <(materialized env-stale-read)
  test_cmd_eq '' module_runs env-stale-read T.A
  for text in T.B B.olean "$b" 'lake build T.B'; do
    match_text "$text" <(cat "$W/env-stale-read.stdout" "$W/env-stale-read.stderr")
  done
  test_exp ! -e "$tree/$OUT/B.olean"
)

# A new action with identical C bytes must retry that action, not the stale trace's.
fresh_chain selected-action T.A
tree="$W/selected-action"
old_c=$(remote_digest "$tree" T.A c)
old_keys=$(lazy_check trace-keys "$tree" T.A)
printf '\n/- The source changed, but the C output did not. -/\n' >> "$tree/T/A.lean"
FAKE_MATERIALIZE_FAIL=UNAVAILABLE:/T/A.c FAKE_MATERIALIZE_FAIL_ONCE=1 \
  service_at selected-action-read "$tree" build +T.A:c
test_cmd_eq $'T.A\nT.A!' module_runs selected-action-read
test_exp "$(remote_digest "$tree" T.A c)" = "$old_c"
new_keys=$(lazy_check trace-keys "$tree" T.A)
test_exp "${old_keys##* }" != "${new_keys##* }"
files_match "$W/seed" "$tree" T.A:c

# Eager local fallback must compile B when the service still holds its required outputs. With the cutoff on, the
# lazy build fetched only B's `.usage` and `.resolved`, so B's `.olean` is held too.
(
  export LAKE_USAGE_CUTOFF=1 LAKE_ARTIFACT_CACHE=false
  fresh_chain eager-cutoff-outage T.B
  tree="$W/eager-cutoff-outage"
  test_exp ! -e "$tree/$OUT/B.olean"
  test_exp ! -e "$tree/$OUT/B.ilean"
  test_exp ! -e "$tree/.lake/build/ir/T/B.c"
  unused_edit "$tree"
  touch "$W/eager-cutoff-down"
  FAKE_DOWN_FILE="$W/eager-cutoff-down" LAKE_REMOTE_EXEC_FALLBACK=local LAKE_REMOTE_EXEC_LAZY=0 \
    service_at eager-cutoff-local "$tree" build +T.B:ilean
  test_cmd_eq $'local T.A\nlocal T.B' remote_results eager-cutoff-local
  test_exp -f "$tree/$OUT/B.ilean"
  test_exp -f "$tree/.lake/build/ir/T/B.c"
)

# An eager and a lazy replay must each rehash changed C bytes before deciding whether its object is current.
rehash_case() (
  local name=$1 tree=$W/$1
  export LAKE_REMOTE_EXEC_LAZY=$2 LAKE_ARTIFACT_CACHE=false
  new_chain "$name"
  c="$tree/.lake/build/ir/T/A.c"
  obj="$c.o.export"
  service_at "$name-seed" "$tree" build +T.A:c.o.export
  test_cmd cp "$obj" "$W/$name-original.o"
  # A lazy seed leaves the C file on the service when the object comes from the action cache.
  service_at "$name-c" "$tree" build +T.A:c
  test_exp -f "$c"
  # Replace the read-only output. Keep its timestamp so only the changed bytes can invalidate the object.
  test_cmd cp "$c" "$c.edited"
  test_cmd chmod u+w "$c.edited"
  printf '\nint lake_rehash_probe = 1;\n' >> "$c.edited"
  test_cmd touch -r "$c" "$c.edited"
  test_cmd mv "$c.edited" "$c"
  # Force a local C compile so that promotion cannot overwrite the edited C.
  FAKE_UNREACHABLE=1 LAKE_REMOTE_EXEC_FALLBACK=local \
    service_at "$name-read" "$tree" build --rehash +T.A:c.o.export
  test_cmd_eq 'local-cache T.A' remote_results "$name-read"
  test_exp -f "$obj"
  test_cmd_fails cmp -s "$obj" "$W/$name-original.o"
  match_text 'int lake_rehash_probe = 1;' "$c"
)
rehash_case eager-rehash 0
rehash_case lazy-rehash 1

# A disabled artifact cache cannot supply hashes for a service result with no live trace.
(
  export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
  fresh_chain hash-cache T.A
  make_chain "$W/hash-cache-off"
  LAKE_ARTIFACT_CACHE=false FAKE_HASH_SHORT=1 remote_status 1 hash-cache-off "$W/hash-cache-off" T.A
  match_text 'expected one hash for each requested output' "$W/hash-cache-off.out"
  test_exp ! -e "$W/hash-cache-off/$OUT/A.trace"
)

make_shake_root() {
  mkdir -p "$1"
  cat > "$1/lakefile.toml" <<'TOML'
name = "shakelines"
defaultTargets = ["ShakeRoot"]

[[lean_lib]]
name = "ShakeRoot"
TOML
  cat > "$1/ShakeRoot.lean" <<'LEAN'
module
/-! A module-system default target with no workspace import, for Shake. -/
public def root : Nat := 1
LEAN
}
# The lines of a build, in the order they were written: the Lean ones, or with `all` every one with its kind
logged_results() {
  "$PYTHON" - "$W/$1.jsonl" "${2:-}" <<'PY'
import json, pathlib, sys
path, every = pathlib.Path(sys.argv[1]), sys.argv[2] == 'all'
for line in path.read_text().splitlines() if path.exists() else []:
    row = json.loads(line)
    if every:
        print(row['kind'], row['result'], row['target'])
    elif row['kind'] == 'lean':
        print(row['result'], row['target'])
PY
}

# L-9: `lake shake` without `--force` runs two builds in one process: the check of the default targets, whose replay
# defers ShakeRoot's `local-cache` line, and the fetch of ShakeRoot's held import files. Each build writes its own
# lines: a later build neither replaces the check's line nor is the one that writes it.
(
  export LAKE_REMOTE_EXEC_FALLBACK=local

  # The service is down, so the fetch compiles ShakeRoot here, after the check replayed it.
  tree="$W/shake-lines"
  make_shake_root "$tree"
  export LAKE_CACHE_DIR="$W/shake-lines-cache"
  remote_build shake-lines-seed "$tree" ShakeRoot:elabArts
  held_only "$tree" ShakeRoot
  touch "$W/shake-lines-down"
  FAKE_DOWN_FILE="$W/shake-lines-down" service_at shake-lines "$tree" shake ShakeRoot
  test_cmd_eq $'local-cache ShakeRoot\nlocal ShakeRoot' logged_results shake-lines

  # Once the import files are present, the check is the process's only build.
  tree="$W/shake-check"
  make_shake_root "$tree"
  export LAKE_CACHE_DIR="$W/shake-check-cache"
  remote_build shake-check-seed "$tree" ShakeRoot:elabArts
  service_at shake-fetch "$tree" shake ShakeRoot
  test_cmd_eq 'local-cache ShakeRoot' logged_results shake-fetch
  held_only "$tree" ShakeRoot olean olean.server olean.private ir.sig ir
  service_at shake-check "$tree" shake ShakeRoot
  test_cmd_eq '' requests shake-check materialize
  test_cmd_eq 'local-cache ShakeRoot' logged_results shake-check
)

# L-10: once the import files are present, the check is the only build of `lake shake`, and it writes its deferred
# line when it ends. A line that it cannot append fails the check, as it fails a job that appends its line itself, so
# Shake refuses to run.
(
  export LAKE_REMOTE_EXEC_FALLBACK=local
  tree="$W/shake-unlogged"
  make_shake_root "$tree"
  export LAKE_CACHE_DIR="$W/shake-unlogged-cache"
  remote_build shake-unlogged-seed "$tree" ShakeRoot:elabArts
  service_at shake-unlogged-fetch "$tree" shake --fix ShakeRoot
  match_text 'No edits required.' "$W/shake-unlogged-fetch.stdout"
  # The deferred line is the check's only one: no other line can fail the check before its end.
  test_cmd_eq 'lean local-cache ShakeRoot' logged_results shake-unlogged-fetch all
  # Lake opens the log only to append a line, and opening a directory to append fails, also for root.
  mkdir "$W/shake-unlogged-blocked.jsonl"
  status_is nonzero service_at shake-unlogged-blocked "$tree" shake --fix ShakeRoot
  match_text 'ShakeRoot: could not append its line to LAKE_REMOTE_EXEC_LOG' "$W/shake-unlogged-blocked.stderr"
  match_text 'there are out of date oleans' "$W/shake-unlogged-blocked.stderr"
  no_match_text 'No edits required.' "$W/shake-unlogged-blocked.stdout"
)
