#!/usr/bin/env bash
# The local usage store links a build's outputs instead of copying them, and trims what no build directory holds (C4,
# "Trim"; `Lake.Usage.Store.putFile`, `Store.restore`, `Store.trim`). Each case runs in a tree of its own with a Lake
# cache of its own (CASES, default all):
#   link      each output blob is the build directory's file (one inode, two links); a keep restores by link, and the
#             kept entry's blob is written again (its status-change time moves: `Store.touch`)
#   any       an edit that changes T.A's .olean and leaves its .c equal: the old entry is superseded and leaves its index,
#             its .olean blob goes, the .c blob both entries name stays, and the new entry stays
#   ctime     outputs whose modification time is a week old, superseded a moment ago, stay at the default age (a day,
#             by status-change time); at age 0 their entry goes
#   held      an entry with no local .olean blob (outputs the build service holds) stays at age 0, even once its other
#             blobs have one link, until the held age (0 here) is reached
#   race      a blob a keep needs that went after the decision read its entry (as a trim does): the module compiles and
#             the build succeeds
#   evicted   an output whose artifact-cache entry was evicted still has two links (the store's); a no-op build does
#             not take it as the cache's entry, and the cache gets the entry again
#   copy      a store on another file system (/dev/shm) copies, marks the copy, and ages it by the held age only
# Trim runs at the end of every build here (LAKE_USAGE_TRIM_INTERVAL=0); LAKE_USAGE_TRIM_AGE and
# LAKE_USAGE_TRIM_HELD_AGE are set per build.
source ../common.sh
: "${CASES=link any ctime held race evicted copy secondlook}"
./clean.sh
mkdir -p work
W=$PWD/work
export LAKE_USAGE_TRIM_INTERVAL=0 LAKE_ARTIFACT_CACHE=false
fails=0
fail() { echo "FAILURE[$CASE]: $*"; fails=$((fails + 1)); }
OUT=.lake/build/lib/lean/T

# tree DIR: T.A (a theorem and a definition) and T.B, which imports A
tree() {
  rm -rf "$1"; mkdir -p "$1/T"
  printf 'name = "t"\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > "$1/lakefile.toml"
  printf 'def a : Nat := 1\ntheorem t : 1 + 1 = 2 := rfl\n' > "$1/T/A.lean"
  printf 'import T.A\ndef b : Nat := a + 1\n' > "$1/T/B.lean"
}
# build NAME [ENV...]: `lake build -v T.B` in $T with ENV, the decisions in NAME.jsonl; fails the case on a failed build
build() {
  local name=$1; shift
  : > "$T/$name.jsonl"
  (cd "$T" && env "$@" LAKE_USAGE_DECISIONS="$T/$name.jsonl" "$LAKE" build -v T.B) > "$T/$name.out" 2>&1 ||
    { cat "$T/$name.out"; fail "build $name failed"; }
}
# store: the case's usage store
store() { echo "$LAKE_CACHE_DIR/usage/v1"; }
# entries MOD: MOD's indexed entries, one line each: entry-name part=sha ...
entries() {
  python3 - "$(store)" "$1" <<'EOF'
import json, os, sys
store, mod = sys.argv[1:]
idx = os.path.join(store, 'idx')
for f in sorted(os.listdir(idx)) if os.path.isdir(idx) else []:
    if '.tmp.' in f: continue
    for n in json.load(open(os.path.join(idx, f))):
        e = json.load(open(os.path.join(store, 'cas', n)))
        if e['module'] == mod:
            print(n, ' '.join(f'{p}={h}' for p, h in sorted(e['outputs'].items()) if h))
EOF
}
# part LINE PART: PART's blob SHA-256 in an `entries` line
part() { tr ' ' '\n' <<< "$1" | sed -n "s/^$2=//p"; }
blob() { echo "$(store)/cas/$1"; }

for CASE in $CASES; do
  echo "=== case $CASE"
  T="$W/$CASE"; export LAKE_CACHE_DIR="$W/$CASE.cache"
  tree "$T"
  case $CASE in
  link)
    build first
    line=$(entries T.A | head -n 1)
    [ -n "$line" ] || { fail "no entry of T.A"; continue; }
    for p in olean ilean c; do
      h=$(part "$line" $p)
      [ -n "$h" ] || { fail "T.A's entry names no $p"; continue; }
      f="$T/$OUT/A.$p"; [ $p = c ] && f="$T/.lake/build/ir/T/A.c"
      if [ "$(stat -c %i "$f")" = "$(stat -c %i "$(blob "$h")")" ] && [ "$(stat -c %h "$f")" -ge 2 ]; then
        echo "T.A.$p is its blob (inode $(stat -c %i "$f"), $(stat -c %h "$f") links)"
      else fail "T.A.$p is not its blob: inodes $(stat -c %i "$f") and $(stat -c %i "$(blob "$h")")"; fi
    done
    bline=$(entries T.B | head -n 1); bname=${bline%% *}
    before=$(stat -c %Z "$(blob "$bname")")
    sleep 1.1
    rm -f "$T/$OUT/B.trace"
    build keep
    usage_kept "$T/keep.jsonl" T.B || fail "T.B was not kept"
    h=$(part "$bline" olean)
    [ "$(stat -c %i "$T/$OUT/B.olean")" = "$(stat -c %i "$(blob "$h")")" ] || fail "the kept T.B.olean is not its blob"
    [ "$(stat -c %Z "$(blob "$bname")")" != "$before" ] || fail "the keep did not touch T.B's entry"
    ;;
  any)
    build first
    old=$(entries T.A | head -n 1)
    printf 'def a : Nat := 1\ntheorem t : 1 + 1 = 2 := by decide\n' > "$T/T/A.lean"
    build edit
    new=$(entries T.A | grep -v "^${old%% *} " | head -n 1)
    [ -n "$new" ] || { fail "no new entry of T.A"; continue; }
    [ "$(part "$old" olean)" != "$(part "$new" olean)" ] || fail "the edit left T.A's .olean equal"
    shared=$(part "$old" c)
    [ -n "$shared" ] && [ "$shared" = "$(part "$new" c)" ] || { echo "UNKNOWN: the edit changed T.A's .c"; fail "no shared .c"; }
    build trim LAKE_USAGE_TRIM_AGE=0
    entries T.A | grep -q "^${old%% *} " && fail "the superseded entry of T.A is still indexed"
    entries T.A | grep -q "^${new%% *} " || fail "the current entry of T.A left its index"
    [ ! -e "$(blob "$(part "$old" olean)")" ] || fail "the old .olean blob is still there"
    [ -e "$(blob "$shared")" ] || fail "the .c blob the current entry names went"
    [ -e "$(blob "${new%% *}")" ] || fail "the current entry's blob went"
    ;;
  ctime)
    build first
    old=$(entries T.A | head -n 1)
    touch -d '8 days ago' "$T/$OUT/A.olean" "$T/$OUT/A.ilean"
    printf 'def a : Nat := 1\ntheorem t : 1 + 1 = 2 := by decide\n' > "$T/T/A.lean"
    build edit
    build trim1
    entries T.A | grep -q "^${old%% *} " || fail "an entry superseded a moment ago, with week-old outputs, went at the default age"
    build trim0 LAKE_USAGE_TRIM_AGE=0
    entries T.A | grep -q "^${old%% *} " && fail "the superseded entry stayed at age 0"
    ;;
  held)
    build first
    line=$(entries T.A | head -n 1); name=${line%% *}
    # The same entry with no olean, as a compile whose outputs the service holds writes it
    held=$(python3 - "$(store)" "$name" <<'EOF'
import hashlib, json, os, sys
store, name = sys.argv[1:]
e = json.load(open(os.path.join(store, 'cas', name)))
e['outputs']['olean'] = None
b = json.dumps(e, sort_keys=True, separators=(',', ':')).encode()
h = hashlib.sha256(b).hexdigest()
open(os.path.join(store, 'cas', h), 'wb').write(b)
idx = os.path.join(store, 'idx', e['identity'])
names = json.load(open(idx))
open(idx, 'w').write(json.dumps([h] + names, separators=(',', ':')))
print(h)
EOF
)
    printf 'def a : Nat := 1\ntheorem t : 1 + 1 = 2 := by decide\n' > "$T/T/A.lean"
    build edit
    build trim LAKE_USAGE_TRIM_AGE=0
    entries T.A | grep -q "^$held " || fail "the held entry went at age 0, before its held age"
    entries T.A | grep -q "^$name " && fail "the local entry, superseded, stayed at age 0"
    build trimheld LAKE_USAGE_TRIM_AGE=0 LAKE_USAGE_TRIM_HELD_AGE=0
    entries T.A | grep -q "^$held " && fail "the held entry stayed at held age 0"
    ;;
  race)
    build first
    bline=$(entries T.B | head -n 1)
    rm -f "$(blob "$(part "$bline" olean)")" "$T/$OUT/B.trace"
    build race
    usage_kept "$T/race.jsonl" T.B && grep -q 'Built T.B' "$T/race.out" || echo "T.B: $(grep -E 'T\.B' "$T/race.out" | head -n 3)"
    grep -qE 'Built T\.B|Replayed T\.B' "$T/race.out" || fail "T.B neither compiled nor was replayed"
    [ -s "$T/$OUT/B.olean" ] || fail "no T.B.olean after the build"
    ;;
  evicted)
    build first LAKE_ARTIFACT_CACHE=true
    rm -rf "$LAKE_CACHE_DIR/artifacts"
    [ "$(stat -c %h "$T/$OUT/A.olean")" -ge 2 ] || { echo "UNKNOWN: T.A.olean has one link after the eviction"; fail "no store link"; }
    build again LAKE_ARTIFACT_CACHE=true
    n=$(find "$LAKE_CACHE_DIR/artifacts" -type f 2> /dev/null | wc -l)
    [ "$n" -gt 0 ] || fail "after a no-op build the evicted cache holds no artifact again"
    ;;
  copy)
    if [ ! -d /dev/shm ] || [ "$(stat -c %d /dev/shm)" = "$(stat -c %d "$T")" ]; then
      echo "UNKNOWN: no other file system at /dev/shm"; fail "no copy case"; continue
    fi
    export LAKE_CACHE_DIR; LAKE_CACHE_DIR=$(mktemp -d /dev/shm/usageStoreLink.XXXXXX)
    build first
    line=$(entries T.A | head -n 1); h=$(part "$line" olean)
    [ -e "$(blob "$h").copy" ] && [ "$(stat -c %h "$(blob "$h")")" = 1 ] || fail "the store on another file system did not copy and mark T.A.olean"
    build trim LAKE_USAGE_TRIM_AGE=0
    entries T.A | grep -q "^${line%% *} " || fail "a copied entry went at age 0, before its held age"
    build trimheld LAKE_USAGE_TRIM_AGE=0 LAKE_USAGE_TRIM_HELD_AGE=0
    entries T.A | grep -q "^${line%% *} " && fail "a copied entry stayed at held age 0"
    rm -rf "$LAKE_CACHE_DIR"
    ;;
  esac
done
# secondlook: trim's second look (`trimApply`), a unit row in SecondLook.lean: a blob linked between the plan and the
# removal stays; with nothing between, it goes
case " $CASES " in
  *" secondlook "*)
    echo "=== case secondlook"
    "$LAKE" env lean --run SecondLook.lean || { CASE=secondlook; fail "trim removed a blob linked after its plan"; } ;;
esac
[ "$fails" = 0 ] || { echo "$fails failures"; exit 1; }
echo "all cases passed: $CASES"
