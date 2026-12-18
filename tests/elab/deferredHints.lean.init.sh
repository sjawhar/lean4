# Usage recording cannot be switched off within a process, so the recording-on mode of this test is a
# compile of the test file with `-o` and `--usage` (and the other flags of `run_test.sh`); the test run
# itself has recording off. `DEFERRED_HINTS_RECORDING` tells the file which mode to expect.
DEFERRED_HINTS_RECORDING=1 lean --root=.. -DprintMessageEndPos=true -Dlinter.all=false -DElab.inServer=true \
  -Dcompiler.postponeCompile=false deferredHints.lean \
  -o "$TMP_DIR/deferredHints.olean" --usage="$TMP_DIR/deferredHints.usage" \
  || fail "the recording compile of deferredHints.lean failed"
