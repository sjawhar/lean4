#!/usr/bin/env bash
source ../common.sh

./clean.sh

# ---
# Tests aspects of Lake tracing
# ---

# Tests that a build produces a trace
test_exp ! -f .lake/build/lib/lean/Foo.trace
test_out "Built Foo" build
test_exp -f .lake/build/lib/lean/Foo.trace

# Tests that a proper trace prevents a rebuild
test_run build --no-build

# Tests that Lake refuses a pure numerical trace (the oldest format): it carries no commit (PC14 r9, `traceCommitted`),
# so it is absent and `--no-build` reports the module out of date. The next build makes Foo up to date again, by a
# compile or by reusing what the first build committed (a store keep or a cache restore); it names the route with `-v`
if command -v jq > /dev/null; then # skip if no jq found
  jq -r '.depHash' .lake/build/lib/lean/Foo.trace > .lake/build/lib/lean/Foo.trace.hash
  test_cmd cat .lake/build/lib/lean/Foo.trace.hash
  perl -le "print hex('$(cat .lake/build/lib/lean/Foo.trace.hash)')" > .lake/build/lib/lean/Foo.trace
  test_cmd cat .lake/build/lib/lean/Foo.trace
  test_status 3 build --no-build
  test_out_pat '(Built|Replayed|Reused|Unpacked|Fetched) Foo' build -v
  test_run build --no-build
fi

# Tests that removal of the trace causes a rebuild without `--old`
test_cmd rm .lake/build/lib/lean/Foo.trace
test_run build --old --no-build
test_out "Built Foo" build
test_run build --no-build

# Tests that an invalid trace causes a rebuild without `--old`
echo > .lake/build/lib/lean/Foo.trace
test_run build --old --no-build
test_out "Built Foo" build
test_run build --no-build

# Cleanup
rm -f produced.out
