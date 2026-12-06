#!/usr/bin/env bash
source ../common.sh

./clean.sh
mkdir -p work && cd work
test_out "ok" env lean ../paths.lean
rm -f produced.out
