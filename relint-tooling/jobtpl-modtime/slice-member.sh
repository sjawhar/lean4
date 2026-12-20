#!/usr/bin/env bash
# slice-member.sh RUN_DIR MEMBER: writes one member of RUN_DIR/result.tar.zst (for example F0B1/h10-e371c142.log) to
# stdout without extracting anything to disk; pipe it into a filter. `slice-member.sh RUN_DIR` lists the members with
# their sizes.
set -euo pipefail
RUN=$1
if [ $# -lt 2 ]; then
  zstd -dc "$RUN/result.tar.zst" | tar -tv
else
  zstd -dc "$RUN/result.tar.zst" | tar -xO --wildcards --no-anchored "$2"
fi
