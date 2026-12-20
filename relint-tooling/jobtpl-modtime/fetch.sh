#!/usr/bin/env bash
# fetch.sh RUN_DIR: downloads the result archive of RUN_DIR's Job from the build bucket into RUN_DIR/result.tar.zst and
# prints its object path, result.txt and summary.txt. A spot pod retried after its node was reclaimed uploads one
# archive per attempt: every archive is listed, and the newest (by creation time) is the one downloaded.
# A build, check or tests archive (a few MiB) is extracted whole into RUN_DIR/result/. A slice archive is not: its
# traced build logs and samples reach tens of GiB, so only the small files (summaries, json, edits, readstates) are
# extracted; read one log with `slice-member.sh RUN_DIR MEMBER`, which streams it without writing it out.
set -euo pipefail
RUN=$1
read -r rev mode < <(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["source_revision"], d["mode"])' \
  "$RUN/inputs.json")
job=$(cut -f2 "$RUN/job-record.txt")
job=${job#job.batch/}
listing=$(gcloud storage ls -l "gs://theorem-build-io/out/linux/cutoff-modules/$rev/build/$job-*.tar.zst" |
  awk '$NF ~ /^gs:\/\// { print $2, $NF }' | sort)
[ -n "$listing" ] || { echo "fetch.sh: no result archive for $job" >&2; exit 1; }
n=$(printf '%s\n' "$listing" | wc -l)
if [ "$n" -ne 1 ]; then
  echo "fetch.sh: $n result archives for $job (a retried pod); taking the newest:" >&2
  printf '%s\n' "$listing" >&2
fi
obj=$(printf '%s\n' "$listing" | tail -1 | awk '{ print $2 }')
rm -rf "$RUN/result"
mkdir -p "$RUN/result"
gcloud storage cp -q "$obj" "$RUN/result.tar.zst"
if [ "$mode" = slice ]; then
  zstd -dc "$RUN/result.tar.zst" | tar -x -C "$RUN/result" --wildcards --no-anchored \
    --exclude='*.log' --exclude='*.samples.tsv' --exclude='*.summary'
else
  zstd -dc "$RUN/result.tar.zst" | tar -x -C "$RUN/result"
fi
echo "$obj"
cat "$RUN/result/result.txt" "$RUN/result/summary.txt" "$RUN/result/timeline.txt"
