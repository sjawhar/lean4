#!/usr/bin/env bash
# A module's read record (`<module>.reads.json`, LINUX-2693 class 4) is always written, a known empty one included, and
# is an output of the module like its others: restored with them from the Lake cache. A missing record is unknown, as an
# unreadable one or one of another version is: the module compiles, so a missing record never stands for a clean one.
# Cases:
#   deleted   `T.N` (reads no file) is built and kept by a second build; its record is deleted; the next build must
#             compile it (COMPILED). Before this contract a missing record read as "read nothing" (KEPT).
#   empty     `T.N`'s record exists after its build and is known and empty; the next build keeps `T.N` (KEPT).
#             Before this contract the empty record was not written (ABSENT).
#   restored  tree `a` builds `T.N` with the artifact cache on; tree `b`, the same sources on the same cache, restores
#             `T.N` without compiling it and has its record, and its next build keeps `T.N` (RESTORED); a record left
#             out of the cache would make `b` compile `T.N` (COMPILED) or leave no record (ABSENT).
#   unknown   `T.N`'s record of this format version with a key this Lake does not read (a newer writer's, without a
#             new version) is unknown: the next build compiles `T.N` (COMPILED). Control: the record rewritten with no
#             extra key keeps it. Before this contract the key was dropped and the record read as known (KEPT).
# The script exits 0 when the results are COMPILED, KEPT, RESTORED and COMPILED.
source ../common.sh

./clean.sh
mkdir -p work && cd work
unset LAKE_USAGE_CUTOFF LAKE_USAGE_CUTOFF_KEEP LAKE_USAGE_CUTOFF_TRACE LAKE_REMOTE_EXEC LAKE_REMOTE_CACHE
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false
REC=.lake/build/lib/lean/T/N.reads.json

mk() {
  mkdir -p "$1/T"
  printf 'name = "t"\n\n[[lean_lib]]\nname = "T"\n' > "$1/lakefile.toml"
  printf 'def T.m : Nat := 1\n' > "$1/T/M.lean"
  printf 'import T.M\n#eval IO.println s!"value of N: {T.m}"\n' > "$1/T/N.lean"
}
# (`common.sh` runs this script with `set -euo pipefail`: each build is guarded)
build() {  # build DIR OUT: prints the exit code of `lake build -v T.N` in DIR
  local rc=0
  (cd "$1" && "$LAKE" build -v T.N) > "$2" 2>&1 || rc=$?
  echo "$rc"
}
compiled() { grep -qE 'Built T\.N\b' "$1"; }
results=()
result() { echo "LAYER1-RESULT[$1]: $2: $3"; results+=("[\"$1\", \"$2\"]"); }

# deleted
mk deleted
r1=$(build deleted deleted-1.out); r2=$(build deleted deleted-2.out)
rm -f "deleted/$REC"
r3=$(build deleted deleted-3.out)
cat deleted-3.out
if [ "$r1" -ne 0 ] || [ "$r2" -ne 0 ] || [ "$r3" -ne 0 ] || compiled deleted-2.out; then
  result deleted INVALID "exits $r1 $r2 $r3; second build compiled T.N: $(compiled deleted-2.out && echo yes || echo no)"
elif compiled deleted-3.out; then
  result deleted COMPILED "the build after the record was deleted compiled T.N"
else
  result deleted KEPT "the build after the record was deleted kept T.N"
fi

# empty
mk empty
r1=$(build empty empty-1.out)
if [ -e "empty/$REC" ]; then echo "RECORD: $(cat "empty/$REC")"; fi
r2=$(build empty empty-2.out)
cat empty-2.out
if [ "$r1" -ne 0 ] || [ "$r2" -ne 0 ]; then
  result empty INVALID "exits $r1 $r2"
elif [ ! -e "empty/$REC" ]; then
  result empty ABSENT "the build wrote no record"
elif ! grep -q '"known":true' "empty/$REC" || ! grep -q '"files":\[\]' "empty/$REC"; then
  result empty INVALID "the record is not known and empty: $(cat "empty/$REC")"
elif compiled empty-2.out; then
  result empty COMPILED "the second build compiled T.N"
else
  result empty KEPT "the record is known and empty, and the second build kept T.N"
fi

# restored
mk restored-a; mk restored-b
export LAKE_CACHE_DIR="$PWD/restored-cache" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
ra=$(build restored-a restored-a.out); rb=$(build restored-b restored-b.out); rb2=$(build restored-b restored-b2.out)
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false
cat restored-b.out restored-b2.out
if [ "$ra" -ne 0 ] || [ "$rb" -ne 0 ] || [ "$rb2" -ne 0 ] || ! compiled restored-a.out; then
  result restored INVALID "exits $ra $rb $rb2; tree a compiled T.N: $(compiled restored-a.out && echo yes || echo no)"
elif compiled restored-b.out || compiled restored-b2.out; then
  result restored COMPILED "tree b compiled T.N (restore: $(compiled restored-b.out && echo yes || echo no), next build: $(compiled restored-b2.out && echo yes || echo no))"
elif [ ! -e "restored-b/$REC" ]; then
  result restored ABSENT "tree b restored T.N without its record"
else
  result restored RESTORED "tree b restored T.N and its record, and its next build kept T.N"
fi

# unknown
mk unknown
rewrite() {  # rewrite EXTRA: T.N's record with EXTRA after its `{`, replaced (not written through a link)
  sed -e "s/^{/{$1/" "unknown/$REC" > unknown.rec && mv unknown.rec "unknown/$REC"
}
r1=$(build unknown unknown-1.out)
rewrite ''
r2=$(build unknown unknown-2.out)
rewrite '"readFutureKind":[],'
extra=$(grep -c '"readFutureKind":\[\]' "unknown/$REC" || true)
r3=$(build unknown unknown-3.out)
cat unknown-2.out unknown-3.out
if [ "$r1" -ne 0 ] || [ "$r2" -ne 0 ] || [ "$r3" -ne 0 ] || [ "$extra" != 1 ] || compiled unknown-2.out; then
  result unknown INVALID "exits $r1 $r2 $r3; extra key written: $extra; control compiled T.N: $(compiled unknown-2.out && echo yes || echo no)"
elif compiled unknown-3.out; then
  result unknown COMPILED "the build after the record gained a key this Lake does not read compiled T.N"
else
  result unknown KEPT "the build after the record gained a key this Lake does not read kept T.N"
fi

echo "LAYER1-SUMMARY: [$(IFS=,; echo "${results[*]}" | sed 's/\]\[/], [/g')]"
[ "${results[*]}" = '["deleted", "COMPILED"] ["empty", "KEPT"] ["restored", "RESTORED"] ["unknown", "COMPILED"]' ]
