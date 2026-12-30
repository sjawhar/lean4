#!/usr/bin/env bash
# These reader matrix cells check that each command's writes, including under --no-build, may add an empty
# <cache>/locks/service-outputs/<digest> only for a digest it requests or places in the tree or cache. Run them
# separately while the matrix slices are disabled.
pairs='(lac-f\.pac-t|lac-t\.pac-t|lac-t\.pac-u|lac-u\.pac-t)'
MATRIX_CELLS="^((pack|serve|upload):F13:c1:(missing|nrec|stale|usepack)\.ac|(pack|serve|upload|setup-file-nobuild):F14:c1:absent\.ac|(pack|serve|upload):F15:c1:(lost|present)\.$pairs|(pack|setup-file)-nobuild:F15:c1:present\.$pairs|(pack|upload):F15u:c1:$pairs)(\.rc)?\$"
SLICE=1 SLICES=1 MATRIX_CELLS_MIN=108
source ../harness.sh
