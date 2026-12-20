#!/usr/bin/env bash
# One compile's outputs, usage records and messages are published as one unit: a concurrent build of the same module
# in another workspace, killed or not, never pairs one compile's messages with another's usage record.
# `driver.py` describes the cases and their results.
source ../common.sh

./clean.sh
if [ "$UNAME" != Linux ]; then
  echo "SKIPPED: the race is scheduled with an LD_PRELOAD library (Linux only)"
  exit 0
fi
cc -shared -fPIC -O0 -o stall-compile.so StallCompile.c -ldl
python3 driver.py "$@"
