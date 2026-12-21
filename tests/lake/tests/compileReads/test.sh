#!/usr/bin/env bash
# A file that compile-time code reads (`IO.FS.readFile`, `include_str`, a directory listing, `pathExists`, a program
# it runs) is part of the module's key, through the compile's read record. `driver.py` describes the cases and their
# results.
source ../common.sh

./clean.sh
# the driver's work trees (`work-*`), which a failed run leaves too, are removed when the test ends
trap ./clean.sh EXIT
if [ "$UNAME" != Linux ]; then
  echo "SKIPPED: the cases run shell programs (Linux only)"
  exit 0
fi
python3 driver.py "$@"
