#!/usr/bin/env bash
# check-arm-head.sh RUN N: fetch route-Lake probe run RUN (route-lake-r24.N-linux.tar.zst) into OUT (arm-r24/) and
# check it against the after arm r24.383913 (908979d1...), as hotpath/gate/gatehead/check-arm.sh checked the gate
# head's arm: the record passed with the after arms' recipe (3b2b3823...); the two staged patches are PATCHES (the
# head's by default), in name order, the first on the after arm's P 78b0d142; the merges equal the after arm's; the
# archive hashes to the record's SHA-256; both archives' MANIFEST.sha256 have the same file list and the same
# bin/lake; the store sources in the archive have the hashes in EXPECT (13c39f4f's plus the counters patch by
# default); and it lists each file whose hash differs.
set -uo pipefail
run=${1:?RUN} n=${2:?N}
G=/legion/scratch/tmp/impl-3839/gate-runtime
AFTER_REC=/legion/scratch/tmp/impl-3839/measure-map/recipe-e/r24.383913-20261222t141215z-5e4cd0
AFTER_LOGS=gs://theorem-build-io/out/linux/LINUX-2390/route-lake/r24.383913-20261222t141215z-5e4cd0/logs
PREFIX=gs://theorem-build-io/out/linux-2821/route-lake/probe/$run
name=route-lake-r24.$n-linux.tar.zst
out=${OUT:-$G/arm-r24}
expect=${EXPECT:-$G/tmp/exp/ctr.sha256}
mkdir -p "$out/logs" "$out/after"
cd "$out" || exit 1
fail() { echo "FAIL: $*"; bad=1; }
bad=0
timeout 170 gcloud storage cp "$PREFIX/record.json" "$PREFIX/$name" "$PREFIX/$name.sha256" . > /dev/null 2>&1 || { echo "cannot fetch $PREFIX"; exit 1; }
timeout 170 gcloud storage cp -r "$PREFIX/logs/*" logs/ > /dev/null 2>&1 || { echo "cannot fetch $PREFIX/logs"; exit 1; }
timeout 170 gcloud storage cp "$AFTER_LOGS/MANIFEST.sha256" after/ > /dev/null 2>&1 || { echo "cannot fetch $AFTER_LOGS/MANIFEST.sha256"; exit 1; }
sha=$(sha256sum "$name" | cut -c1-64)
echo "archive $name sha256 $sha"
[ "$sha" = "$(jq -r .archive.sha256 record.json)" ] || fail "archive hash differs from the record's"
[ "$sha" = "$(cut -c1-64 "$name.sha256")" ] || fail "archive hash differs from its .sha256 file"
[ "$(jq -r .status record.json)" = pass ] || fail "record status $(jq -r .status record.json)"
[ "$(jq -r .recipe_sha256 record.json)" = 3b2b3823f63e5431878626b0eb6feeb6031d1364feb33fde0255cfd253c63bba ] || fail "recipe differs"
echo "record: run $(jq -r .run record.json) job $(jq -r .job record.json) pod $(jq -r .pod record.json) status $(jq -r .status record.json) p $(jq -r .p record.json)"
jq -r '.checks | to_entries | map("\(.key)=\(.value)") | join(" ")' record.json 2> /dev/null
cat logs/patches.tsv
want=$(printf '%s\t%s\n' ${PATCHES:-1-head-lake.patch 9d030d88527b55ecc3e95b0b5cda5dddba8b4757cade69d68a774bcffc19cf75 \
  2-store-counters-head-r24.patch 07d5331e3daf0a9acb658b1e51a52b9be23cf85cdebedf909b5dafc3cb1a8c05})
[ "$(cut -f1,2 logs/patches.tsv)" = "$want" ] || fail "patches.tsv names other patches"
first=$(awk -F'\t' 'NR==1 {print $3}' logs/patches.tsv) last=$(awk -F'\t' 'NR==2 {print $3}' logs/patches.tsv)
[ "$last" = "$(jq -r .p record.json)" ] || fail "the last patch's commit is not the record's P"
grep -q "^P $last parents $first tree " logs/source.txt || fail "P's parent is not the first patch's commit"
cmp -s logs/merges.tsv "$AFTER_REC/merges.tsv" || fail "merges differ from the after arm's"
[ "$(jq -r '.members[-1].merge' record.json)" = 78b0d14278e484fa1ebc38f68c0464a079453449 ] || fail "last merge is not the after arm's P"
sort -k2 logs/MANIFEST.sha256 > probe.manifest
sort -k2 after/MANIFEST.sha256 > after.manifest
lp=$(wc -l < probe.manifest) la=$(wc -l < after.manifest)
cmp -s <(awk '{print $2}' probe.manifest) <(awk '{print $2}' after.manifest) && same=same || { same=different; fail "file lists differ"; }
lake_p=$(awk '$2 == "bin/lake" {print $1}' probe.manifest) lake_a=$(awk '$2 == "bin/lake" {print $1}' after.manifest)
[ -n "$lake_p" ] && [ "$lake_p" = "$lake_a" ] || fail "bin/lake differs"
while read -r h f; do
  [ "$(awk -v f="$f" '$2 == f {print $1}' probe.manifest)" = "$h" ] || fail "$f does not have the expected hash"
done < "$expect"
{
  echo "probe arm $name $sha against after arm route-lake-r24.383913-linux.tar.zst $(jq -r .archive.sha256 "$AFTER_REC/record.json")"
  echo "MANIFEST.sha256 entries: probe $lp, after $la; $same file list; bin/lake probe $lake_p after $lake_a"
  join -1 2 -2 2 probe.manifest after.manifest | awk '$2 != $3 {print $1}' > diff.list
  echo "files whose sha256 differs: $(wc -l < diff.list)"
  cat diff.list
} > manifest-diff.txt
sed -n 2,3p manifest-diff.txt
grep -v '\.trace$' manifest-diff.txt | sed -n '4,$p'
echo "trace files differing: $(grep -c '\.trace$' manifest-diff.txt)"
[ "$bad" = 0 ] && echo "CHECK PASS" || echo "CHECK FAIL"
exit "$bad"
