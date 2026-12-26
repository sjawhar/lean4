#!/bin/bash
# Usage: read_record.sh <id> <run>: extracts the run's record (or its checkpoint) into runs/<id>/.
id=$1
run=$2
here=/legion/scratch/tmp/impl-3839/regcases/endpath
for base in /legion/scratch/tmp/impl-3839/gate-runtime/pool-state /legion/scratch/tmp/impl-3839/pool-state; do
  dir=$base/$run/out
  [ -d "$dir" ] || continue
  mkdir -p "$here/runs/$id"
  if [ -f "$dir/record.tar.zst" ]; then
    tar --zstd -xf "$dir/record.tar.zst" -C "$here/runs/$id" && echo "record $dir"
  elif [ -f "$dir/checkpoint/out.tar.zst" ]; then
    tar --zstd -xf "$dir/checkpoint/out.tar.zst" -C "$here/runs/$id" && echo "checkpoint $dir"
  fi
  ls "$dir/live" 2>/dev/null | sed "s|^|live $dir/live/|"
  exit 0
done
echo "no out/ for $run"
