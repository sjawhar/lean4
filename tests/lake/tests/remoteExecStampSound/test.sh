#!/usr/bin/env bash
source ../common.sh
./clean.sh

# Each case gives the same verdicts, rebuilt modules, service requests and exit status with service mode's
# outputs-stamp check as without it; only the result name `stamp` (vs `local-cache`) differs. Each observation is a
# line `NAME exit=<status> runs=<run targets> requests=<method[:target],...> results=<module:result,...>` of
# `work/observed.txt`, with `stamp` shown as `local-cache`, so that the files of a Lake with the check and of one
# without it compare equal. The cases: modules that need a service record (without one or with one that Lake rejected
# under the usage cutoff, from an archive), outputs that the check must not take as they are (removed, copied, copied
# with the cache's entry changed, replaced with its `.hash` file changed or intact, no cache mapping, `--rehash`, `-o`,
# kept) and the cache's entry with a new modification time, which it takes, `.olean` bytes changed in place under an
# intact `.hash` file, or a removed or other one followed by a build with no change, with a matching stamp record and
# without one, and `--no-build`, which stamps nothing.

source ../remoteExecStamp/fixture.sh
export FAKE_CAS="$W/cas"
OBSERVED="$W/observed.txt"
OTHER_HASH=0123456789abcdef

# same_mtime A B: A and B have the same modification time, to the nanosecond
same_mtime() {
  "$PYTHON" -c 'import os, sys; a, b = (os.stat(p).st_mtime_ns for p in sys.argv[1:]); sys.exit(a != b)' "$1" "$2"
}
# lines LABEL RULES: build LABEL has one line for each module, and each follows RULES (lines_check.py)
lines() { check_lines "$W/$1.jsonl" --modules T.A,T.B --expect "$2"; }
# stamping: whether the Lake under test stamps outputs in service mode (STAMPING, set below)
stamping() { [ "$STAMPING" = 1 ]; }

# new_case NAME: a new tree $W/NAME (`T`) with the new Lake cache $W/NAME.cache, filled through the service (build
# NAME-fill) and built again with no change (NAME-settle), after which a stamping Lake has a stamp that matches. The
# caller's variables apply to both builds
new_case() {
  T="$W/$1"
  make_tree "$T"
  export LAKE_CACHE_DIR="$W/$1.cache"
  build "$1-fill" "$T"
  build "$1-settle" "$T"
}

# observe NAME [ARGS...]: one build NAME of T.B in $T with ARGS, whatever its exit status; prints the line
# `NAME exit=<status> runs=<runs> requests=<requests> results=<results>` and appends it to $OBSERVED. OBS is the line
# without its requests, OBS_EXIT, OBS_RUNS and OBS_RESULTS its parts
observe() {
  local name=$1 line
  shift
  OBS_EXIT=0
  build "$name" "$T" "$@" || OBS_EXIT=$?
  OBS_RUNS=$(runs "$name")
  OBS_RESULTS=$(results "$name")
  OBS="$name exit=$OBS_EXIT runs=$OBS_RUNS results=$OBS_RESULTS"
  line="$name exit=$OBS_EXIT runs=$OBS_RUNS requests=$(requests "$name") results=$OBS_RESULTS"
  echo "observed: $line"
  echo "$line" >> "$OBSERVED"
}
# note NAME TEXT: appends the line `NAME TEXT` to $OBSERVED
note() {
  echo "observed: $1 $2"
  echo "$1 $2" >> "$OBSERVED"
}
# expect_line TEXT: the last observation is `<its name> TEXT`
expect_line() { test_exp "$OBS" = "${OBS%% *} $1"; }
# expect_runs EXIT RUNS: the last observation's exit status and runs
expect_runs() { test_exp "exit=$OBS_EXIT runs=$OBS_RUNS" = "exit=$1 runs=$2"; }
# expect_run MOD: MOD is among the last observation's runs
expect_run() {
  echo "? $1 in runs $OBS_RUNS"
  case ",$OBS_RUNS," in
    *",$1,"*) ;;
    *) echo "FAILURE: $1 is not among the runs $OBS_RUNS"; return 1 ;;
  esac
}
# expect_results RESULTS...: the last observation's results are one of RESULTS
expect_results() {
  local r
  echo "? results $OBS_RESULTS in: $*"
  for r in "$@"; do
    if [ "$OBS_RESULTS" = "$r" ]; then return 0; fi
  done
  echo "FAILURE: the results $OBS_RESULTS are none of: $*"
  return 1
}
# expect_raw RESULTS: with a stamping Lake, the last observation's results with `stamp` as it is are RESULTS
expect_raw() {
  if stamping; then test_exp "$(results "${OBS%% *}" raw)" = "$1"; fi
}
# not_stamp MOD...: with a stamping Lake, each MOD has a line in the last observation's log, and none is `stamp`: the
# check did not take MOD
not_stamp() { local IFS='|'; if stamping; then check_lines "$W/${OBS%% *}.jsonl" --expect "$*:result!=stamp"; fi; }

# make_variant NAME [VAR=VALUE...]: the package with `T.A`'s `s := "bbbb"` in $W/NAME, built through the service with
# the settings VAR=VALUE; its `T/A.olean`, which the in-place cases write into the fixture's, is copied to
# $W/NAME.olean
make_variant() {
  local name=$1
  shift
  make_tree "$W/$name" bbbb
  (export LAKE_CACHE_DIR="$W/$name.cache" "$@"; build "$name" "$W/$name")
  test_cmd cp "$W/$name/$OUT/A.olean" "$W/$name.olean"
}

# The variant. A stamping Lake has the module's record right after the service compiled it
make_variant variant
printf 'probe\n' | lean --run "$STAMPS_LEAN" put "$W/probe.stamps" probe
test_cmd_eq probe lean --run "$STAMPS_LEAN" get "$W/probe.stamps" probe
if stamp_of "$W/variant" T.A > /dev/null; then STAMPING=1; else STAMPING=0; fi
echo "stamps in service mode: $STAMPING"
VARIANT_OLEAN="$W/variant.olean"
VARIANT_HASH=$(cat "$W/variant/$OUT/A.olean.hash")

# Without a service record, and with the usage cutoff off, nothing asks for one: the outputs of the `local` fallback's
# compile replay (or are taken by their stamp)
FAKE_UNREACHABLE=1 LAKE_REMOTE_EXEC_FALLBACK=local new_case norecord-off
lines norecord-off-fill '*:result=local,action=null,outputs=null,exitCode=0,code=null'
observe norecord-off
expect_line 'exit=0 runs=- results=T.A:local-cache,T.B:local-cache'
expect_raw 'T.A:stamp,T.B:stamp'

# With the usage cutoff on, a module without a service record goes to the service
FAKE_UNREACHABLE=1 LAKE_REMOTE_EXEC_FALLBACK=local LAKE_USAGE_CUTOFF=1 new_case norecord-on
lines norecord-on-fill '*:result=local,action=null,outputs=null,exitCode=0,code=null'
LAKE_USAGE_CUTOFF=1 observe norecord-on
test_exp "$OBS_EXIT" = 0
expect_run T.A

# With the usage cutoff on, modules with a service record replay (or are taken by their stamp); after an edit of the
# importer, only the importer goes to the service
LAKE_USAGE_CUTOFF=1 new_case record-on
lines record-on-fill '*:result=executed|cached,action=digest,outputs=digests,code=null'
LAKE_USAGE_CUTOFF=1 observe record-on
expect_line 'exit=0 runs=- results=T.A:local-cache,T.B:local-cache'
expect_raw 'T.A:stamp,T.B:stamp'
LAKE_USAGE_CUTOFF=1 new_case record-on-importer
printf '\ndef b2 : Nat := 2\n' >> "$T/T/B.lean"
LAKE_USAGE_CUTOFF=1 observe record-on-importer
expect_line 'exit=0 runs=T.B results=T.A:local-cache,T.B:executed'
expect_raw 'T.A:stamp,T.B:executed'

# With the usage cutoff on, a module whose trace names a service record that Lake rejected goes to the service, as one
# without a record does. The rejection's marker (`Module.rejectedRecordFile`: the trace's name, then the SHA-256 of the
# record's JSON without the service's read record, compact with sorted keys as Lean writes it) stays beside a trace that
# names the record when a Lake stops between the two steps of `Module.retireRecord`
LAKE_USAGE_CUTOFF=1 new_case rejected-on
lines rejected-on-fill '*:result=executed|cached,action=digest,outputs=digests,code=null'
if stamping; then test_cmd stamp_of "$T" T.A; fi
"$PYTHON" - "$T/$OUT/A.trace" <<'PY'
import hashlib, json, sys
trace = sys.argv[1]
with open(trace) as f:
    record = json.load(f)["remote"]
del record["outputs"]["reads"]
record = json.dumps(record, separators=(",", ":"), sort_keys=True)
open(f"{trace}.remote-rejected-{hashlib.sha256(record.encode()).hexdigest()}", "w").close()
PY
LAKE_USAGE_CUTOFF=1 observe rejected-on
test_exp "$OBS_EXIT" = 0
expect_run T.A

# Outputs restored from an archive have its mark and no service record (`archive_seed` and L5g of
# ../remoteExec/cases/lines.sh): while the service does not answer they replay, and when it answers each module goes to
# it
seed="$W/archive-seed"
make_tree "$seed"
export LAKE_CACHE_DIR="$W/archive-seed.cache"
build archive-seed "$seed" -o "$W/archive-outputs.jsonl"
(cd "$seed" && test_run cache add "$W/archive-outputs.jsonl")
find "$LAKE_CACHE_DIR/artifacts" -type f ! -name '*.ltar' -delete
test_exp "$(find "$LAKE_CACHE_DIR/artifacts" -type f -name '*.ltar' | wc -l)" -gt 0
T="$W/archive"
make_tree "$T"
FAKE_UNREACHABLE=1 LAKE_REMOTE_EXEC_FALLBACK=local build archive-fill "$T"
lines archive-fill '*:result=local-cache,action=null,outputs=null,code=null'
FAKE_UNREACHABLE=1 LAKE_REMOTE_EXEC_FALLBACK=local build archive-settle "$T"
observe archive
expect_runs 0 T.A,T.B
expect_results T.A:cached,T.B:cached T.A:cached,T.B:executed T.A:executed,T.B:cached T.A:executed,T.B:executed

# Outputs that the stamp check does not take as they are. The removed `.olean` is restored from the cache
new_case deleted
test_cmd rm -f "$T/$OUT/A.olean"
observe deleted
not_stamp T.A
expect_line 'exit=0 runs=- results=T.A:local-cache,T.B:local-cache'

# A copy with one link
new_case one-link
f="$T/$OUT/A.olean"
test_cmd cp -p "$f" "$W/one-link.olean"
test_cmd rm -f "$f"
test_cmd mv "$W/one-link.olean" "$f"
test_exp "$(stat_ch "$f")" -eq 1
observe one-link
not_stamp T.A
expect_runs 0 -

# The cache's entry itself, with a new modification time, which the check takes on its cache-entry branch
new_case mtime-entry
f="$T/$OUT/A.olean"
test_exp "$(inode "$f")" = "$(inode "$(olean_entry "$f")")"
test_cmd touch "$f"
observe mtime-entry
expect_raw 'T.A:stamp,T.B:stamp'
expect_runs 0 -

# A copy with the same bytes and a second link, with a new modification time and no record of `T.A`, which a stamping
# Lake's replay makes the cache's entry and stamps
new_case mtime-other
f="$T/$OUT/A.olean"
test_cmd cp -p "$f" "$W/mtime-other.olean"
test_cmd ln "$W/mtime-other.olean" "$W/mtime-other.link"
test_cmd rm -f "$f"
test_cmd mv "$W/mtime-other.olean" "$f"
test_cmd touch "$f"
test_exp "$(inode "$f")" != "$(inode "$(olean_entry "$f")")"
drop_stamp T.A
observe mtime-other
not_stamp T.A
expect_runs 0 -
if stamping; then
  test_exp "$f" -ef "$(olean_entry "$f")"
  test_cmd stamp_of "$T" T.A
fi

# A copy with the same bytes and a second link whose cache entry holds other bytes of the same size: the copy stays
new_case bad-entry
f="$T/$OUT/A.olean"
entry=$(olean_entry "$f")
test_cmd cp -p "$f" "$W/bad-entry.orig.olean"
test_cmd cp -p "$f" "$W/bad-entry.olean"
test_cmd ln "$W/bad-entry.olean" "$W/bad-entry.link"
test_cmd rm -f "$f"
test_cmd mv "$W/bad-entry.olean" "$f"
test_exp "$(wc -c < "$VARIANT_OLEAN")" -eq "$(wc -c < "$entry")"
test_cmd_fails cmp -s "$VARIANT_OLEAN" "$entry"
test_cmd chmod u+w "$entry"
cat "$VARIANT_OLEAN" > "$entry"
test_cmd touch -r "$W/bad-entry.orig.olean" "$entry"
test_cmd chmod u-w "$entry"
test_cmd cmp "$VARIANT_OLEAN" "$entry"
test_cmd same_mtime "$W/bad-entry.orig.olean" "$entry"
test_exp ! "$f" -ef "$entry"
observe bad-entry
not_stamp T.A
expect_runs 0 -
test_cmd cmp "$W/bad-entry.orig.olean" "$f"
test_exp ! "$f" -ef "$entry"

# No cache mapping
new_case no-mapping
test_cmd rm -rf "$LAKE_CACHE_DIR/outputs"
observe no-mapping
not_stamp T.A T.B
expect_runs 0 -

# `--rehash`
new_case rehash
observe rehash --rehash
not_stamp T.A T.B
expect_runs 0 -

# A build that records its outputs (`-o`)
new_case outputs
observe outputs -o "$T/out.jsonl"
not_stamp T.A T.B
expect_runs 0 -

# Outputs that a kept-module check accepted (their trace has `kf`), built as K-15 of remoteExecUsageKeep builds them:
# `T.B` (`make_recheck`'s proof) compiled on the service, then `a` changed so that the proof still holds, and a local
# build whose checker (../keptCheck/stub.sh) accepts `T.B`. Then two builds with no change
T="$W/kept"
make_tree "$T"
export LAKE_CACHE_DIR="$W/kept.cache"
# kept_checker_present TREE: whether this Lake has the kept-module checker (`LAKE_KEPT_CHECKER`). A Lake with it refuses
# the variable without the usage cutoff before it builds anything ("LAKE_KEPT_CHECKER needs the usage cutoff"); a Lake
# without it (the speed line removed it in 450af600) ignores the variable
kept_checker_present() {
  local out
  out=$(cd "$1" && env -u LAKE_REMOTE_EXEC LAKE_KEPT_CHECKER=/bin/false LAKE_USAGE_CUTOFF=0 "$LAKE" build --no-build 2>&1) ||
    true
  case $out in *'LAKE_KEPT_CHECKER needs the usage cutoff'*) return 0 ;; *) return 1 ;; esac
}
if ! kept_checker_present "$T"; then
  echo "SKIP remoteExecStampSound kept: this Lake has no kept-module checker (removed by 450af600);" \
    "usageCutoffEvalCompiles covers the module the check kept, which now compiles"
else
  kept_a() {
    printf '/-! The module that `T.B` imports. -/\ndef s : String := "aaaa"\ndef a : Nat := %s\n' "$1" > "$T/T/A.lean"
  }
  kept_a '1 - 1'
  printf 'import T.A\n/-! A proof that holds again after a change to `a`. -/\ntheorem b : a = 0 := rfl\n' > "$T/T/B.lean"
  LAKE_USAGE_CUTOFF=1 build kept-seed "$T"
  kept_a '2 - 2'
  (
    unset LAKE_REMOTE_EXEC
    LAKE_USAGE_CUTOFF=1 LAKE_KEPT_CHECKER="$HERE/../keptCheck/stub.sh" STUB_LOG="$W/kept-stub.log" \
      build kept-checked "$T" -v
  )
  match_text 'Checked T.B' "$W/kept-checked.out"
  test_cmd grep -q '"kf"' "$T/$OUT/B.trace"
  LAKE_USAGE_CUTOFF=1 observe kept
  not_stamp T.B
  test_exp "$OBS_EXIT" = 0
  LAKE_USAGE_CUTOFF=1 observe kept-again
  not_stamp T.B
  test_exp "$OBS_EXIT" = 0
fi

# rewrite_olean NAME VARIANT: T.A's `.olean` in $T holds the bytes of the `.olean` VARIANT, written in place (the cache's
# entry, the same file, changes with it): its inode, links, size and modification time stay
rewrite_olean() {
  local f="$T/$OUT/A.olean" variant=$2 ino links
  if [ "$(wc -c < "$variant")" -ne "$(wc -c < "$f")" ]; then
    echo "FAILURE: the variant's T/A.olean has $(wc -c < "$variant") bytes and the fixture's" \
      "$(wc -c < "$f"): it cannot replace the fixture's in place"
    return 1
  fi
  test_cmd_fails cmp -s "$variant" "$f"
  ino=$(inode "$f")
  links=$(stat_ch "$f")
  test_cmd cp -p "$f" "$W/$1.orig.olean"
  test_cmd chmod u+w "$f"
  cat "$variant" > "$f"
  test_cmd touch -r "$W/$1.orig.olean" "$f"
  test_cmd chmod u-w "$f"
  test_cmd cmp "$variant" "$f"
  test_exp "$(inode "$f") $(stat_ch "$f")" = "$ino $links"
  test_cmd same_mtime "$W/$1.orig.olean" "$f"
}
# edit_hash NAME HOW: T.A's `.olean.hash` in $T stays (`intact`), is removed (`missing`), or holds another hash, written
# in place with its size and modification time kept (`other`)
edit_hash() {
  local h="$T/$OUT/A.olean.hash"
  case $2 in
    intact) ;;
    missing) test_cmd rm -f "$h" ;;
    other)
      test_cmd cp -p "$h" "$W/$1.orig.hash"
      test_exp "$(cat "$h")" != "$OTHER_HASH"
      test_cmd chmod u+w "$h"
      printf %s "$OTHER_HASH" > "$h"
      test_cmd touch -r "$W/$1.orig.hash" "$h"
      test_exp "$(wc -c < "$h")" -eq "$(wc -c < "$W/$1.orig.hash")"
      test_cmd same_mtime "$W/$1.orig.hash" "$h"
      ;;
  esac
}
# inplace NAME HOW BRANCH [VARIANT]: a settled tree whose T.A `.olean` holds the bytes of the `.olean` VARIANT (default
# $VARIANT_OLEAN, `rewrite_olean`) and whose `.olean.hash` is HOW (`edit_hash`), observed. With BRANCH `stamp`, a
# stamping Lake has T.A's record; with `entry`, the record is removed first, so that a stamping Lake checks the files
# against the cache's entries. The caller's variables apply to every build
inplace() {
  new_case "$1"
  if [ "$3" = entry ]; then
    drop_stamp T.A
  elif stamping; then
    test_cmd stamp_of "$T" T.A
  fi
  rewrite_olean "$1" "${4:-$VARIANT_OLEAN}"
  edit_hash "$1" "$2"
  observe "$1"
}

# `.olean` bytes changed in place, with its size and modification time kept: the write moves its status-change time, so
# Lake reads the file again, finds other bytes than its trace's, and never replays or adopts them (Verification v44's
# betweenown row): the cache entry the file is a link of leaves the cache, and `T.A`'s `.olean` is fetched from the
# service by the digest of `T.A`'s record, with its own bytes and no run (LINUX-2693: #28's replay of a record whose
# output is not here, `Module.fetchRecordedOutputs?`), whatever its `.hash` file holds (with none, the outputs are still
# checked against the stamp: `Module.dropRewrittenOutputs`); `T.B`, whose import has its hash again, replays. The build
# after it, with no change, runs nothing: a stamp recorded with a `.hash` file that does not hold the trace's hash would
# show there
# repaired NAME: T.A's `.olean` in $T holds its bytes from before case NAME rewrote it
repaired() { test_cmd cmp "$W/$1.orig.olean" "$T/$OUT/A.olean"; }
# rewrite_found NAME: build NAME found that T.A's `.olean` in $T does not hold the bytes its trace records, and took its
# cache entry, which the file is a link of, out of the cache
rewrite_found() {
  local msg="T.A: its output '$T/$OUT/A.olean' does not hold the bytes its trace records;"
  match_text "$msg its cache entry, which it is a link of: moved it to" "$W/$1.out"
}
# fetched_by_record NAME [only]: build NAME fetched T.A's `.olean` from the service by the digest of T.A's record, which
# the file then holds, and sent no run of T.A; with `only`, that file is all that the build's `materialize` requests
# fetched
fetched_by_record() {
  "$PYTHON" - "$W/$1.requests" "$T/$OUT/A.trace" "$T/$OUT/A.olean" "${2:-}" <<'PY'
import hashlib, json, sys
log, trace, olean, only = sys.argv[1:]
want = json.load(open(trace))['remote']['outputs']['olean']['digest']
rows = [json.loads(l) for l in open(log) if l.strip()]
files = [(f['path'].split('/.lake/build/', 1)[-1], f['digest']) for r in rows if r.get('method') == 'materialize'
         for f in r['params']['files']]
runs = [r['params']['target'] for r in rows if r.get('method') == 'run']
data = open(olean, 'rb').read()
assert ('lib/lean/T/A.olean', want) in files and 'T.A' not in runs, (files, runs, want)
assert not only or files == [('lib/lean/T/A.olean', want)], (files, want)
assert f'{hashlib.sha256(data).hexdigest()}/{len(data)}' == want, (want, olean)
print('FETCHED BY RECORD', want)
PY
}
# rewrite_fetched NAME: build NAME took T.A's rewritten `.olean` and its cache entry out (`rewrite_found`), did not take
# T.A by its stamp, and fetched only T.A's `.olean` by its record's digest (`fetched_by_record`)
rewrite_fetched() {
  rewrite_found "$1"
  not_stamp T.A
  test_cmd fetched_by_record "$1" only
}
# With neither `T.A`'s record nor its `.hash` file (`missing-entry`), the entry's stored stat is all Lake has, and a
# rewrite through its link that keeps size and modification time passes it: Verification v50's boundary 3(ii). `T.A`
# replays, and `T.B`'s request promotes it (`Module.serviceFor`): its outputs as handed are not those of its record.
# The promotion restores `T.A` from the Lake cache entry under the key of a compile of its handed inputs when there is
# one (`Module.restorePromoted?`), by a link of the rewritten entry, so the file keeps the rewritten bytes for that
# build and the next build repairs it, as above (`runs=T.B`, then a fetch by the record's digest); when there is none,
# `T.A` runs on the service, whose action cache holds it, and the service's bytes are materialized over the file in this
# build (`runs=T.A,T.B`). Either way `T.B` runs on the service with `T.A`'s `.olean` handed by the digest of `T.A`'s
# record, not the file's bytes
# handed_by_record NAME: in build NAME, T.B's run hands T.A's `.olean` by the digest T.A's line records
handed_by_record() {
  "$PYTHON" - "$W/$1.jsonl" "$W/$1.requests.actions" <<'PY'
import json, sys
lines = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
a = next(l for l in lines if l['target'] == 'T.A')['outputs']['olean']
acts = [json.loads(l) for l in open(sys.argv[2]) if l.strip()]
b = next(x for x in acts if any(arg.endswith('B.lean') for arg in x['argv']))
handed = [i[1] for i in b['inputs'] if i[0].endswith('/T/A.olean')]
sys.exit(0 if handed == [a] else 1)
PY
}
for branch in stamp entry; do
  for how in intact missing other; do
    inplace "inplace-$how-$branch" "$how" "$branch"
    if [ "$how-$branch" = missing-entry ]; then
      test_cmd handed_by_record "inplace-$how-$branch"
      if [ "$OBS_RUNS" = T.B ]; then
        expect_line 'exit=0 runs=T.B results=T.A:local-cache,T.B:cached'
        test_cmd cmp "$VARIANT_OLEAN" "$T/$OUT/A.olean"
        observe "inplace-$how-$branch-again"
        expect_line 'exit=0 runs=- results=T.A:local-cache,T.B:local-cache'
        rewrite_fetched "inplace-$how-$branch-again"
      else
        expect_line 'exit=0 runs=T.A,T.B results=T.A:local-cache,T.B:cached'
        observe "inplace-$how-$branch-again"
        expect_line 'exit=0 runs=- results=T.A:local-cache,T.B:local-cache'
      fi
      repaired "inplace-$how-$branch"
      continue
    fi
    expect_line 'exit=0 runs=- results=T.A:local-cache,T.B:local-cache'
    rewrite_fetched "inplace-$how-$branch"
    repaired "inplace-$how-$branch"
    observe "inplace-$how-$branch-again"
    expect_line 'exit=0 runs=- results=T.A:local-cache,T.B:local-cache'
  done
done
# The same with the usage cutoff on, which may keep a stale `T.B` (`kept`, no run) instead of compiling it: where the
# importer is stale, only the exit status is checked here, and `observed.txt` keeps the observation for the comparison
# of the two Lakes. The cutoff's `.olean` has another size, so these cases write a variant compiled with the cutoff on
make_variant variant-usage LAKE_USAGE_CUTOFF=1
LAKE_USAGE_CUTOFF=1 inplace inplace-intact-stamp-usage intact stamp "$W/variant-usage.olean"
expect_line 'exit=0 runs=- results=T.A:local-cache,T.B:local-cache'
rewrite_fetched inplace-intact-stamp-usage
repaired inplace-intact-stamp-usage
for how in missing other; do
  LAKE_USAGE_CUTOFF=1 inplace "inplace-$how-stamp-usage" "$how" stamp "$W/variant-usage.olean"
  test_exp "$OBS_EXIT" = 0
  rewrite_found "inplace-$how-stamp-usage"
  test_cmd fetched_by_record "inplace-$how-stamp-usage"
  repaired "inplace-$how-stamp-usage"
  LAKE_USAGE_CUTOFF=1 observe "inplace-$how-stamp-usage-again"
  test_exp "$OBS_EXIT" = 0
done

# The same bytes without their `.hash` file, which the replay writes again
new_case hash-missing-same
test_cmd rm -f "$T/$OUT/A.olean.hash"
observe hash-missing-same
expect_runs 0 -

# Another file with the variant's bytes, a second link and the original modification time, whose `.hash` file holds the
# variant's hash: its stat is not its stamp's, so Lake reads it, finds other bytes than `T.A`'s trace, and removes it;
# `T.A` is restored from its cache entry, with its own bytes, and the importer replays (Verification v44's fourth
# import-state case: an output rewritten at rest is never replayed or adopted)
new_case replaced
f="$T/$OUT/A.olean"
test_cmd cp -p "$f" "$W/replaced.orig.olean"
test_cmd cp "$VARIANT_OLEAN" "$W/replaced.olean"
test_cmd touch -r "$W/replaced.orig.olean" "$W/replaced.olean"
test_cmd ln "$W/replaced.olean" "$W/replaced.link"
test_cmd rm -f "$f"
test_cmd mv "$W/replaced.olean" "$f"
test_cmd chmod u+w "$f.hash"
printf %s "$VARIANT_HASH" > "$f.hash"
test_exp "$(stat_ch "$f")" -eq 2
test_cmd same_mtime "$W/replaced.orig.olean" "$f"
observe replaced
expect_line 'exit=0 runs=- results=T.A:local-cache,T.B:local-cache'
repaired replaced

# The same with the `.hash` file intact, holding the trace's hash: the same repair, with no compile
new_case replaced-intact
f="$T/$OUT/A.olean"
test_cmd cp -p "$f" "$W/replaced-intact.orig.olean"
test_cmd cp "$VARIANT_OLEAN" "$W/replaced-intact.olean"
test_cmd touch -r "$W/replaced-intact.orig.olean" "$W/replaced-intact.olean"
test_cmd ln "$W/replaced-intact.olean" "$W/replaced-intact.link"
test_cmd rm -f "$f"
test_cmd mv "$W/replaced-intact.olean" "$f"
test_exp "$(stat_ch "$f")" -eq 2
test_cmd same_mtime "$W/replaced-intact.orig.olean" "$f"
observe replaced-intact
expect_line 'exit=0 runs=- results=T.A:local-cache,T.B:local-cache'
not_stamp T.A
repaired replaced-intact

# `--no-build` sends nothing but `hello` and stamps nothing: the outputs stamp stays as it is, also without T.A's record
new_case nobuild
stamps="$T/.lake/build/outputs.stamps"
if [ -e "$stamps" ]; then test_cmd cp "$stamps" "$W/nobuild.stamps"; fi
observe nobuild-a --no-build
expect_runs 0 -
if [ -e "$W/nobuild.stamps" ]; then test_cmd cmp "$W/nobuild.stamps" "$stamps"; else test_exp ! -e "$stamps"; fi
m=$(methods nobuild-a)
note nobuild-a "methods=$m"
case $m in
  hello | -) ;;
  *) echo "FAILURE: --no-build sent $m"; exit 1 ;;
esac
drop_stamp T.A
observe nobuild-b --no-build
expect_runs 0 -
test_cmd_fails stamp_of "$T" T.A

cat "$OBSERVED"
