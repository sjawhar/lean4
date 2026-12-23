#!/usr/bin/env bash
source ../common.sh

# Setup directory structure
echo "# SETUP"
./setup.sh

# Valdiate configuration
echo "# TEST: Configuration"
test_no_out -q resolve-deps

# `test` reads only files its `needs` declares, so it has a key that hashes them: it compiles again only when one
# changes, which the `needs` checks and the `--no-build` checks below rely on. `untraced` reads `inputs/untraced.txt`
# and `inputs/barz/untraced.txt` (which the filter of `barz` leaves out) with `include_str` and no declaration, which
# leaves it with no key (LINUX-2693): its build warns, naming the first of them, and compiles it on every build.
# untraced_values EXPECTED: runs `lake -q exe untraced`, whose values (the lines that are not the build's) must be
# EXPECTED.
untraced_values() {
  echo '$' lake -q exe untraced
  if "$LAKE" -q exe untraced > produced.out 2>&1; then rc=0; else rc=$?; fi
  cat produced.out
  test_exp $rc = 0
  match_text "inputs/barz/untraced.txt' (open), which its key does not determine" produced.out
  grep -v -e '^⚠' -e '^warning: ' produced.out > produced.values
  check_diff_core "$1" produced.values
}

# Validate initial directory structure
echo "# TEST: Directory structure"
test_out_diff <(cat << 'EOF'
foo
bar
baz
boo
EOF
) -q exe test
untraced_values <(cat << 'EOF'
untraced
untraced
EOF
)

# Test Lean<->TOML equivalence: the default target `test` is up to date, and stays so with each translated
# configuration, which leaves every trace as it was
test_no_out -q build --no-build
echo "# TEST: Lean->TOML translation"
test_no_out -f lakefileAlt.lean translate-config toml lakefileAlt.produced.toml
test_cmd diff -u --strip-trailing-cr lakefileAlt.expected.toml lakefileAlt.produced.toml
test_no_out -f lakefileAlt.lean -q build --no-build
echo "# TEST: TOML->Lean translation"
test_no_out translate-config lean lakefile.produced.lean
test_cmd diff -u --strip-trailing-cr lakefile.expected.lean lakefile.produced.lean
test_no_out -f lakefile.expected.lean -q build --no-build

# Test input targets
echo "# TEST: input_file target"
test_run query foo
test_cmd diff -u --strip-trailing-cr <(echo foo) "`$LAKE query foo`"
echo "# TEST: input_dir target"
test_run query barz
cat `$LAKE query barz` | diff -u --strip-trailing-cr <(cat << 'EOF'
boo
bar
baz
EOF
) -

# Test input dependencies
echo "# TEST: input_file dependency"
echo traced > inputs/foo.txt
test_eq "traced" exe test foo
echo "# TEST: input_dir dependency"
echo traced > inputs/barz/bar.txt
test_eq "traced" exe test bar
echo traced > inputs/barz/baz.txt
test_eq "traced" exe test baz
echo traced > inputs/barz/bam/boo.txt
test_eq "traced" exe test boo

# Test undeclared dependencies: a file that `include_str` reads without a declaration leaves the module with no key, so
# the module compiles on every build and sees the change (Lake used to leave the file untraced)
echo "# TEST: Undeclared dependencies"
echo traced > inputs/untraced.txt
echo traced > inputs/barz/untraced.txt
untraced_values <(cat << 'EOF'
traced
traced
EOF
)

# Cleanup
rm -f produced*
