# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

source_stamp() {
  "$PYTHON" -c 'import os, sys
s = os.stat(sys.argv[1])
print(f"{s.st_dev}:{s.st_ino}:{s.st_size}:{s.st_mtime_ns}:{s.st_ctime_ns}")' "$1"
}

make_source_race() {
  local tree=$1
  make_chain "$tree"
  # The plain restore must change mtime even on a filesystem with coarse timestamps.
  touch -t 200001010000 "$tree/T/B.lean"
  cp -p "$tree/T/B.lean" "$tree/B.first"
  source_stamp "$tree/T/B.lean" > "$tree/B.stamp"
  cat > "$tree/B.rewritten" <<'LEAN'
import T.A
/-! The replacement for B has a different value and reports when it is compiled. -/
def b : Nat := a + 2
#eval IO.println "compiled rewritten B"
LEAN
}

# A can only compile after Lake parsed B's imports. The replacement for B
# restores B's first source during its own elaboration, before Lake checks it. A's one-shot rewrite of B's source is
# done from outside A's compile, which the runtime holds at a probe under the toolchain (keyed) while a watcher of this
# script rewrites B, if `armed` exists, and releases it (LINUX-2693: a compile that wrote into the tree would have no
# key). Lake passes `LAKE_TEST_HOLD_AFTER` to `lean`, locally and in a service request, as `LEAN_TEST_HOLD_AFTER`, which
# every Lean process's runtime, Lake's own included, takes out of its environment at startup.
make_import_race() {
  local tree=$1 cp_cmd restore_args
  make_source_race "$tree"
  cp_cmd=$(command -v cp)
  restore_args="r#\"$tree/B.first\"#, r#\"$tree/T/B.lean\"#"
  if [ "${2:-}" = -p ]; then restore_args="\"-p\", $restore_args"; fi
  cat >> "$tree/B.rewritten" <<LEAN
#eval show IO Unit from do
  let out ← IO.Process.output {cmd := r#"$cp_cmd"#, args := #[$restore_args]}
  unless out.exitCode == 0 do throw (IO.userError out.stderr)
LEAN
  cat >> "$tree/T/A.lean" <<'LEAN'
#eval show IO Unit from do discard ((← IO.appPath).withFileName "lake-test-hold-race").pathExists
LEAN
  touch "$tree/armed"
  export LAKE_TEST_HOLD_AFTER="lake-test-hold-race=$tree/race-gate"
  ( for _ in $(seq 1 3000); do
      if [ -e "$tree/race-gate.waiting" ]; then
        if [ -e "$tree/armed" ]; then rm -f "$tree/armed"; cp "$tree/B.rewritten" "$tree/T/B.lean"; fi
        touch "$tree/race-gate"
        exit 0
      fi
      sleep 0.05
    done ) &
}

check_preserved_source() {
  local tree=$1 before after
  test_cmd cmp "$tree/B.first" "$tree/T/B.lean"
  before=$(cat "$tree/B.stamp")
  after=$(source_stamp "$tree/T/B.lean")
  test_exp "${before%:*}" = "${after%:*}"
  test_exp "${before##*:}" != "${after##*:}"
}

# assert_no_source_key MOD: the usage store holds no entry of MOD, whose source raced its compile or is read by path
# (C4: an entry is written only for a compile whose read record is known).
assert_no_source_key() {
  usage_no_entry "$(usage_store)" "$1"
}

# Copy clean sources only, not the cache or outputs. A's one-shot rewrite is disarmed.
copy_source_reference() {
  local tree=$1 reference=$2
  mkdir -p "$reference/T"
  cp "$tree/lakefile.toml" "$reference/"
  cp "$tree/T/A.lean" "$reference/T/"
  cp "$tree/B.first" "$reference/T/B.lean"
}
