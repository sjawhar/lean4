#!/usr/bin/env bash
source ../common.sh

# The census of the reads an import itself makes (census.lean): its output must be expected.out. It runs against the
# toolchain on the path, so it also runs against an archived toolchain.

./clean.sh
mkdir work
cd work

rc=0
out=$(lean ../census.lean 2>&1) || rc=$?
printf '%s\n' "$out"
if [ "$rc" -ne 0 ]; then
  echo "FAILURE: the census exited with code $rc"
  exit 1
fi
if [ "$out" != "$(cat ../expected.out)" ]; then
  echo "FAILURE: the census output is not expected.out:"
  cat ../expected.out
  exit 1
fi
echo "ok census"
