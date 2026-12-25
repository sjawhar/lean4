#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteExec/usage-source.sh

# A plain copy restores the bytes but changes the modification time.
(
  echo 'local source restored with a different mtime'
  export LAKE_CACHE_DIR="$W/mtime-changed.cache"
  tree="$W/mtime-changed"
  make_import_race "$tree"
  status=0
  build_at mtime-changed "$tree" T.B:elabArts || status=$?
  test_exp "$status" = 1
  match_text 'T/B.lean: source file was modified during the build' "$W/mtime-changed.out"
  test_exp ! -e "$tree/armed"
  test_cmd cmp "$tree/B.first" "$tree/T/B.lean"
  assert_no_source_key T.B
)

# The same bytes and mtime are back when Lean exits, but the changed status-change time moves the source's stamp,
# which Lake compares (`Module.sourceChanged?`): the build fails as in the case above and writes no usage store entry.
(
  echo 'local source restored with the same mtime'
  export LAKE_CACHE_DIR="$W/mtime-kept.cache"
  tree="$W/mtime-kept"
  make_import_race "$tree" -p
  status=0
  build_at mtime-kept "$tree" T.B:elabArts || status=$?
  test_exp "$status" = 1
  match_text 'T/B.lean: source file was modified during the build' "$W/mtime-kept.out"
  assert_no_source_key T.B
  match_text 'compiled rewritten B' "$W/mtime-kept.out"
  test_exp ! -e "$tree/armed"
  check_preserved_source "$tree"
  unused_edit "$tree"
  build_at mtime-kept-edit "$tree" -v T.B:elabArts
  match_text 'Built T.B' "$W/mtime-kept-edit.out"
  no_match_text 'Replayed T.B' "$W/mtime-kept-edit.out"
  reference="$W/mtime-kept-reference"
  copy_source_reference "$tree" "$reference"
  LAKE_CACHE_DIR="$reference.cache" build_at mtime-kept-reference "$reference" T.B:elabArts
  test_cmd cmp "$tree/$OUT/B.olean" "$reference/$OUT/B.olean"
)

# Swap the source link after Lake hashes B, then restore its target during B's compile without touching either target
# file. The source's stamp Lake took for B is not the one after the compile, so the build fails with no entry.
(
  if [ "$OS" = Windows_NT ]; then
    echo 'local source link switch skipped (Lean follows links in symlinkMetadata on Windows)'
    exit 0
  fi
  echo 'local source link switched and restored'
  export LAKE_CACHE_DIR="$W/link-switch.cache"
  tree="$W/link-switch"
  make_source_race "$tree"
  rm "$tree/T/B.lean"
  ln -s ../B.first "$tree/T/B.lean"
  ln -s ../B.rewritten "$tree/T/B.switch"
  ln -s ../B.first "$tree/T/B.restore"
  before=$(source_stamp "$tree/T/B.lean")
  cat >> "$tree/T/A.lean" <<LEAN
#eval show IO Unit from do
  let armed : System.FilePath := r#"$tree/armed"#
  if ← armed.pathExists then
    IO.FS.removeFile armed
    IO.FS.rename r#"$tree/T/B.switch"# r#"$tree/T/B.lean"#
LEAN
  cat >> "$tree/B.rewritten" <<LEAN
#eval IO.FS.rename r#"$tree/T/B.restore"# r#"$tree/T/B.lean"#
LEAN
  touch "$tree/armed"
  status=0
  build_at link-switch "$tree" T.B:elabArts || status=$?
  test_exp "$status" = 1
  match_text 'T/B.lean: source file was modified during the build' "$W/link-switch.out"
  match_text 'compiled rewritten B' "$W/link-switch.out"
  test_exp ! -e "$tree/armed"
  test_exp -L "$tree/T/B.lean"
  after=$(source_stamp "$tree/T/B.lean")
  test_exp "$after" = "$before"
  stem="$tree/$OUT/B"
  # Neither compile has a key: A's looked for `armed` in the tree and renamed B's link, and B's failed. So no build
  # wrote an entry, and the store has no index yet
  test_exp ! -e "$(usage_store)/idx"
  unused_edit "$tree"
  build_at link-switch-edit "$tree" -v T.B:elabArts
  match_text 'Built T.B' "$W/link-switch-edit.out"
  no_match_text 'Replayed T.B' "$W/link-switch-edit.out"
  reference="$W/link-switch-reference"
  copy_source_reference "$tree" "$reference"
  LAKE_CACHE_DIR="$reference.cache" build_at link-switch-reference "$reference" T.B:elabArts
  test_cmd cmp "$stem.olean" "$reference/$OUT/B.olean"
  # The edit build compiled B again from its first source, now with a key (A still looks for `armed`, so it has
  # none): B's entries, the first in this store, show that the store read here is the build's, and each holds the
  # compile of the first source
  entries_bind_olean T.B "$reference/$OUT/B.olean"
)
