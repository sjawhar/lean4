#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/lazy.sh

# O-3: reject the setting before any hello.
new_chain invalid
LAKE_REMOTE_EXEC_LAZY=nope remote_status 1 invalid "$W/invalid" T.C
match_text LAKE_REMOTE_EXEC_LAZY "$W/invalid.out"
test_cmd_eq '' requests invalid

# With no configured service, valid values do not change a local build, and an invalid one is not read.
for mode in 0 1 nope; do
  new_chain "local-$mode"
  LAKE_REMOTE_EXEC_LAZY=$mode lake_at "local-$mode" "$W/local-$mode" build T.C
  test_cmd_eq '' requests "local-$mode"
done
files_match "$W/local-0" "$W/local-1" T.A:olean T.B:olean T.C:olean

# O-4: turning lazy off restores a trace without running any module again.
seed_chain
fresh_chain switch
LAKE_REMOTE_EXEC_LAZY=0 remote_build off "$W/switch" T.C
test_cmd_eq '' requests off run
match_text '0 cached (0 from manifest), 0 executed' "$W/off.out"
lazy_check same-outputs "$W/seed" "$W/switch" "${chain[@]}"
for mod in A B C; do match_text "lib/lean/T/$mod.olean" <(materialized off); done

# T-1: unset, a build fetches the outputs of the module it names (Bazel's top-level outputs) and holds its imports'.
new_chain toplevel
remote_build toplevel "$W/toplevel" T.C
match_text 'lib/lean/T/C.olean' <(materialized toplevel)
no_match_pat 'lib/lean/T/[AB]\.olean' <(materialized toplevel)
for mod in T.A T.B; do held_only "$W/toplevel" "$mod"; done
lazy_check same-outputs "$W/seed" "$W/toplevel" T.C
# T-2: LAKE_REMOTE_EXEC_LAZY=1 holds the named module's outputs too.
fresh_chain minimal T.C
assert_held minimal "$W/minimal" "${chain[@]}"

# G-1 (D17 with lazy outputs): a present output with other bytes than its trace describes takes the record away, as in
# eager mode, so an importer promotes the module and gets the record's bytes back, and sends no digest for other bytes.
new_chain guard
LAKE_REMOTE_EXEC_LAZY=1 remote_build guard-seed "$W/guard" T.B
printf 'other bytes' > "$W/guard/$OUT/A.olean"
rm -f "$W/guard/$OUT/A.olean.hash"
LAKE_REMOTE_EXEC_LAZY=1 remote_build guard "$W/guard" T.C
match_text 'T.A' <(module_runs guard)
lazy_check same-outputs "$W/seed" "$W/guard" T.A
