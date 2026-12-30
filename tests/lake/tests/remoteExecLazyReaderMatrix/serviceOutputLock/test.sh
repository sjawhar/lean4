#!/usr/bin/env bash
# The reader matrix's cells (`../harness.sh`) in which Lake fetches a service output under its lock,
# `<cache>/locks/service-outputs/<digest>` (`Cache.withServiceOutputLock`): a command that builds may leave that empty
# lock file, which (b) allows only for a digest of its records, and a `--no-build` command takes no lock, so its writes
# match its record at c180a1e4. They run here as well as in their slice, so that a job runs them while the slices are
# disabled.
pairs='(lac-f\.pac-t|lac-t\.pac-t|lac-t\.pac-u|lac-u\.pac-t)'
MATRIX_CELLS="^((pack|serve|upload):F13:c1:(missing|nrec|stale|usepack)\.ac|(pack|serve|upload|setup-file-nobuild):F14:c1:absent\.ac|(pack|serve|upload):F15:c1:(lost|present)\.$pairs|(pack|setup-file)-nobuild:F15:c1:present\.$pairs|(pack|upload):F15u:c1:$pairs)(\.rc)?\$"
SLICE=1 SLICES=1 MATRIX_CELLS_MIN=108
source ../harness.sh
