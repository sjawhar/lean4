#!/usr/bin/env bash
# A compile is keyed only when its key determines every observation it made (`IO.FS.readFile`, `include_str`, a
# directory listing, `pathExists`, a program it runs): `driver.py` describes the cases and their results. `roots.lean`
# checks that a record that claims another toolchain than the one Lake runs gives no key; `reuse.lean`, that a removal
# whose inode came back as the compile's own allocation gives no key.
source ../common.sh

./clean.sh
# the driver's work trees (`work-*`), which a failed run leaves too, are removed when the test ends
trap ./clean.sh EXIT
if [ "$UNAME" != Linux ]; then
  echo "SKIPPED: the cases run shell programs (Linux only)"
  exit 0
fi
mkdir -p work-roots
(cd work-roots && test_out "ok" env lean ../roots.lean)
(cd work-roots && test_out "ok" env lean ../reuse.lean)
python3 driver.py "$@"
