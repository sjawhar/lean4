#!/usr/bin/env bash
source ../common.sh

./clean.sh

# Two build slots (`buildSlotCount`): `probe` (`lakefile.lean`) takes both at once only if each slot came back after a
# failure inside it, in the continuation form and in the blocking form
export LEAN_NUM_THREADS=2
test_out "slotRelease: 2 of 2 slots back after 2 failures" build probe
