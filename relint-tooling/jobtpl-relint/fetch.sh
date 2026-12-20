#!/usr/bin/env bash
# fetch.sh RUN_DIR: downloads the newest result archive of RUN_DIR's Job from the build bucket into RUN_DIR/result/ and
# prints every archive of the Job (a pod retried after a spot reclaim uploads one of its own), result.txt, summary.txt
# and timeline.txt.
set -euo pipefail
RUN=$1
rev=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["source_revision"])' "$RUN/inputs.json")
job=$(cut -f2 "$RUN/job-record.txt")
job=${job#job.batch/}
# one line per archive: creation time, then the object
gcloud storage ls -l "gs://theorem-build-io/out/linux/release-integration/$rev/build/$job-*.tar.zst" |
  awk '$3 ~ /^gs:/ {print $2 "\t" $3}' | sort > "$RUN/archives.txt"
test -s "$RUN/archives.txt"
echo "archives of $job (oldest first):"
cat "$RUN/archives.txt"
obj=$(tail -n 1 "$RUN/archives.txt" | cut -f2)
rm -rf "$RUN/result"
mkdir -p "$RUN/result"
gcloud storage cp -q "$obj" "$RUN/result.tar.zst"
zstd -dc "$RUN/result.tar.zst" | tar -x -C "$RUN/result"
rm -f "$RUN/result.tar.zst"
echo "newest: $obj"
cat "$RUN/result/result.txt" "$RUN/result/summary.txt" "$RUN/result/timeline.txt"
