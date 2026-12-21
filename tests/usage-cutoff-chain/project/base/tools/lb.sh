#!/bin/bash
# The fixture's tools/lb.sh: `lake build` after sourcing tools/lakecache.sh, a copy of theorem-labs/machcsl-riscv's at
# 5c78204a, so the fixture builds with a run tree's cache and cutoff settings.
. "$(dirname "$0")/lakecache.sh"
exec lake build "$@"
