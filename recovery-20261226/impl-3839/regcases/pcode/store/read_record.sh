#!/bin/bash
# Usage: read_record.sh <id> <run>: keeps the run record's summary, patches.tsv and test logs in runs/<id>/.
id=$1
run=$2
here=/legion/scratch/tmp/impl-3839/regcases/pcode/store
for base in /legion/scratch/tmp/impl-3839/gate-runtime/pool-state /legion/scratch/tmp/impl-3839/pool-state; do
  record=$base/$run/out/record.tar.zst
  [ -f "$record" ] || continue
  tmp=$(mktemp -d -p /legion/scratch/tmp)
  tar --zstd -xf "$record" -C "$tmp"
  mkdir -p "$here/runs/$id"
  cp -r "$tmp/summary.txt" "$tmp/patches.tsv" "$tmp/results.tsv" "$tmp/tests" "$here/runs/$id/" 2>/dev/null
  cp "$tmp/lake-build.log" "$here/runs/$id/" 2>/dev/null
  rm -rf "$tmp"
  echo "record $record"
  exit 0
done
echo "no record for $run"
