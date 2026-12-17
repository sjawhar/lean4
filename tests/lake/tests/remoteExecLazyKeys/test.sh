#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh

mods=(T.A T.B)
seed_chain T.B

# O-1: explicit off must write exactly the old outputs; the default (lazy, which also fetches the named target's
# outputs) must send the run requests that explicit on sends.
new_chain off
LAKE_REMOTE_EXEC_LAZY=0 remote_build off "$W/off" T.B
lazy_check same-outputs "$W/seed" "$W/off" "${mods[@]}"
lazy_check request-keys "$W/off.requests" "$W/off" "$LAKE_REMOTE_EXEC_SYSROOT" > "$W/off.keys"
cat "$W/off.keys"
new_chain default
remote_build default "$W/default" T.B
lazy_check request-keys "$W/default.requests" "$W/default" "$LAKE_REMOTE_EXEC_SYSROOT" run > "$W/default.keys"

# H-1 and H-2: compare the traces and action keys before and after a reader and another build.
fresh_chain on T.B
lazy_check request-keys "$W/on.requests" "$W/on" "$LAKE_REMOTE_EXEC_SYSROOT" run > "$W/on.keys"
test_cmd cmp "$W/default.keys" "$W/on.keys"
lazy_check trace-keys "$W/off" "${mods[@]}" > "$W/eager.keys"
lazy_check trace-keys "$W/on" "${mods[@]}" > "$W/lazy.keys"
test_cmd diff -u "$W/eager.keys" "$W/lazy.keys"
cat "$W/lazy.keys"
export LAKE_REMOTE_EXEC_LAZY=1
service_at read "$W/on" env lean T/C.lean
lazy_check trace-keys "$W/on" "${mods[@]}" > "$W/read.keys"
test_cmd diff -u "$W/eager.keys" "$W/read.keys"
remote_build again "$W/on" T.B
lazy_check trace-keys "$W/on" "${mods[@]}" > "$W/again.keys"
test_cmd diff -u "$W/eager.keys" "$W/again.keys"

# V-1: prime the failure once, then compare two fresh cached builds. Bad depends on B,
# so a failed job cannot prevent B and its message from running.
make_bad() {
  cat > "$1/T/Bad.lean" <<'LEAN'
import T.B
/-! A failed compile whose error and dependency messages must replay unchanged. -/
def bad : Nat := noSuchLazyConstant
LEAN
}
make_bad "$W/seed"
LAKE_REMOTE_EXEC_LAZY=0 remote_status 1 bad-seed "$W/seed" -v T.Bad
for mode in 0 1; do
  name="bad-$mode"
  new_chain "$name"
  make_bad "$W/$name"
  LAKE_REMOTE_EXEC_LAZY=$mode remote_status 1 "$name" "$W/$name" -v T.Bad
  match_text B-eval-marker "$W/$name.out"
  match_text noSuchLazyConstant "$W/$name.out"
  test_exp ! -e "$W/$name/$OUT/Bad.trace"
  lazy_check verdict "$W/$name.jsonl" "$W/$name.out" "$W/$name" "$LAKE_REMOTE_EXEC_SYSROOT" 1 > "$W/$name.verdict"
done
test_cmd diff -u "$W/bad-0.verdict" "$W/bad-1.verdict"
cat "$W/bad-1.verdict"
