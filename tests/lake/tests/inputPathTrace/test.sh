#!/usr/bin/env bash
source ../common.sh

./clean.sh

# A file that a library `needs` (an `input_file` or an `input_dir`) renamed with its bytes kept: a module that reads it
# by its path must build again, as a fresh build does. An `input_file` trace holds the path the configuration gives,
# and an `input_dir` trace the directory's configured path and each file's path below it, beside the bytes. Control: a
# change of the bytes alone builds the module again. Each case runs in a subshell of its own (with `set -e`, which a
# `||` would turn off), in its own package under `work`, and both cases run even after one fails.

# pkg TARGET: a package in the current directory whose library `needs` the target `res` (TARGET, its configuration),
# with `res/P.txt` holding `hello`
pkg() {
  printf 'name = "test"\ndefaultTargets = ["T"]\n\n%s\n\n[[lean_lib]]\nname = "T"\nneeds = ["res"]\n' "$1" > lakefile.toml
  mkdir -p T res
  printf 'import T.B\n' > T.lean
  printf hello > res/P.txt
}

# `input_dir`: B lists the directory and prints each file's name and bytes.
dir_case() {
  mkdir -p work/dir
  cd work/dir
  pkg $'[[input_dir]]\nname = "res"\npath = "res"'
  cat > T/B.lean <<'EOF'
#eval show IO Unit from do
  for e in (← System.FilePath.readDir "res") do
    IO.println s!"resource {e.fileName}: {← IO.FS.readFile e.path}"
EOF
  test_out 'resource P.txt: hello' build
  echo "# TEST: input_dir, bytes changed (control)"
  printf hellx > res/P.txt
  test_out 'resource P.txt: hellx' build
  echo "# TEST: input_dir, file renamed with its bytes kept"
  mv res/P.txt res/Q.txt
  test_out 'resource Q.txt: hellx' build
  echo "# TEST: input_dir, directory renamed with its files kept"
  mv res res2
  sed_i 's|^path = "res"$|path = "res2"|' lakefile.toml
  test_err 'no such file or directory' build
}

# `input_file`: B's `include_str` names the file.
file_case() {
  mkdir -p work/file
  cd work/file
  pkg $'[[input_file]]\nname = "res"\npath = "res/P.txt"'
  printf 'def b : String := include_str "../res/P.txt"\n#eval IO.println s!"resource: {b}"\n' > T/B.lean
  test_out 'resource: hello' build
  echo "# TEST: input_file, bytes changed (control)"
  printf hellx > res/P.txt
  test_out 'resource: hellx' build
  echo "# TEST: input_file, renamed with its bytes kept"
  mv res/P.txt res/Q.txt
  sed_i 's|^path = "res/P.txt"$|path = "res/Q.txt"|' lakefile.toml
  test_err 'no such file or directory' build
}

failed=()
set +e
(set -e; dir_case)
[ $? = 0 ] || failed+=(input_dir)
(set -e; file_case)
[ $? = 0 ] || failed+=(input_file)
set -e
if [ ${#failed[@]} -gt 0 ]; then
  echo "FAILURE: cases: ${failed[*]}"
  exit 1
fi
rm -rf work produced.*
