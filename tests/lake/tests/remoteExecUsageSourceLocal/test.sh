#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteExec/usage-source.sh

# S-6: a plain copy restores the bytes but changes the modification time.
(
  echo 'S-6: local source restored with a different mtime'
  export LAKE_CACHE_DIR="$W/S-6.cache"
  tree="$W/S-6"
  make_import_race "$tree"
  status=0
  build_at S-6 "$tree" T.B:elabArts || status=$?
  test_exp "$status" = 1
  match_text 'T/B.lean: source file was modified during the build' "$W/S-6.out"
  test_exp ! -e "$tree/armed"
  test_cmd cmp "$tree/B.first" "$tree/T/B.lean"
  assert_no_source_key "$tree/$OUT/B"
)

# S-7: the same bytes and mtime are back when Lean exits, but the changed
# status-change time must prevent Lake from writing a reusable key.
(
  echo 'S-7: local source restored with the same mtime'
  export LAKE_CACHE_DIR="$W/S-7.cache"
  tree="$W/S-7"
  make_import_race "$tree" -p
  build_at S-7 "$tree" T.B:elabArts
  assert_no_source_key "$tree/$OUT/B"
  match_text 'compiled rewritten B' "$W/S-7.out"
  test_exp ! -e "$tree/armed"
  check_preserved_source "$tree"
  unused_edit "$tree"
  build_at S-7-edit "$tree" -v T.B:elabArts
  match_text 'Built T.B' "$W/S-7-edit.out"
  no_match_text 'Replayed T.B' "$W/S-7-edit.out"
  reference="$W/S-7-reference"
  copy_source_reference "$tree" "$reference"
  LAKE_CACHE_DIR="$reference.cache" build_at S-7-reference "$reference" T.B:elabArts
  test_cmd cmp "$tree/$OUT/B.olean" "$reference/$OUT/B.olean"
)
