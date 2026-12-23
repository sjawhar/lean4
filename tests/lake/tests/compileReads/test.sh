#!/usr/bin/env bash
# A compile is keyed only when its key determines every observation it made (`IO.FS.readFile`, `include_str`, a
# directory listing, `pathExists`, a program it runs): `driver.py` describes the cases and their results. `roots.lean`
# checks that a record that left out observations under a directory Lake does not run (`filtered`) gives no key, also
# when the record holds nothing under it, and that a wrapped `lean`'s record that left them out under the library
# directory only keeps its key. The toolchain rows'
# controls: with a writer that leaves out every observation under the toolchain (`LEAN_READ_RECORD_PLANT=toolchain`),
# the rows whose observation no key determines (metadata, real path, listing) must fail; with one that tests a
# spelling's raw prefix only (`LEAN_READ_RECORD_PLANT=prefix`), the rows whose spelling begins under the toolchain and
# whose path is not the toolchain's (`..`, a link) must fail.
# `reuse.lean` checks that a removal whose inode came back as the compile's own allocation gives no key, and
# `recorded.lean` that a record saying its observations were not recorded is not a key. `CASES`, if set, names the
# driver's rows to run, as its arguments do (without the planted controls).
source ../common.sh

if [ -n "${CASES:-}" ]; then set -- $CASES; fi

./clean.sh
# the driver's work trees (`work-*`), which a failed run leaves too, are removed when the test ends
trap ./clean.sh EXIT
if [ "$UNAME" != Linux ]; then
  echo "SKIPPED: the cases run shell programs (Linux only)"
  exit 0
fi
mkdir -p work-roots
# Each part runs, and the test fails at the end if any failed. `test_out` returns `lean`'s status, and inside `||`
# bash ignores `set -e`, so each part also tests that `lean` printed `ok`
failed=0
(cd work-roots && test_out "ok" env lean ../roots.lean && match_text "ok" produced.out) || failed=1
(cd work-roots && test_out "ok" env lean ../reuse.lean && match_text "ok" produced.out) || failed=1
(cd work-roots && test_out "ok" env lean ../recorded.lean && match_text "ok" produced.out) || failed=1
python3 driver.py "$@" || failed=1
if [ $# -eq 0 ]; then
  controls=("toolchain tc-metadata-plain tc-realpath-plain tc-listing-plain" "prefix tc-dotdot-plain tc-symlink-plain")
  for control in "${controls[@]}"; do
    set -- $control
    plant=$1
    shift
    rc=0
    LEAN_READ_RECORD_PLANT=$plant python3 driver.py "$@" > "plant-$plant.out" 2>&1 || rc=$?
    grep 'LAYER1-RESULT' "plant-$plant.out" || true
    test_exp "$rc" != 0
    for r in "$@"; do
      grep -q "LAYER1-RESULT\[$r\]: .*\"ok\": false" "plant-$plant.out"
    done
  done
fi
test_exp "$failed" = 0
