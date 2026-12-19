#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh

# In service mode, once no promotion of this process can rewrite an importee's records, a binding of its `.usekey`
# keeps the key's path and digest, not its bytes: after the importee's own job built it on the service
# (`Module.fetchRemote`), and after `Module.serviceFor` kept the importee's service outputs for an importer's request.
# With `LAKE_USAGE_CUTOFF_TRACE`, each body read says how its binding holds the body (`UsageImport.body`): `record` for
# the path and digest, `kept` for the bytes.
#
# `T.Z` imports `T.W`, which imports `T.X`, and `T.Z` uses a constant of each. After a build of all three on the
# service, `T.W` changes a constant that `T.Z` does not use. The next build replays `T.X`, compiles `T.W` on the
# service, whose request takes `T.X`'s service outputs (`serviceFor`), and then decides `T.Z`, which reads the bodies of
# `T.W` and `T.X` and keeps its outputs. Both bindings hold their key's path and digest.
make_pkg "$W/tree"
printf '/-! An importee that the second build replays. -/\ndef x : Nat := 1\n' > "$W/tree/T/X.lean"
printf 'import T.X\n/-! An importee that the second build compiles. -/\ndef w1 : Nat := 1\ndef w2 : Nat := x\n' \
  > "$W/tree/T/W.lean"
printf 'import T.W\n/-! A user of a constant of `T.W` and one of `T.X`. -/\ndef z : Nat := w2 + x\n' > "$W/tree/T/Z.lean"
remote_build seed "$W/tree" T.Z
test_cmd_eq $'executed T.W\nexecuted T.X\nexecuted T.Z' remote_results seed

sed_i 's/^def w1 : Nat := 1$/def w1 : Nat := 2/' "$W/tree/T/W.lean"
match_text 'def w1 : Nat := 2' "$W/tree/T/W.lean"
LAKE_USAGE_CUTOFF_TRACE=1 remote_build edit "$W/tree" -v T.Z
test_cmd_eq T.W run_targets edit
test_cmd_eq $'executed T.W\nkept T.Z\nlocal-cache T.X' remote_results edit
match_pat 'usage cutoff: decision T\.Z$' "$W/edit.out"

# key_digest MOD: the `moduleDigest` of the importer in MOD's key, the digest of its body lines
key_digest() {
  usepack_part "$W/tree/$OUT/$1.usepack" k |
    "$PYTHON" -c 'import json, sys; print(json.load(sys.stdin)["importer"]["moduleDigest"])'
}
# body_lines LABEL: each distinct digest and form of the body lines of the build LABEL
body_lines() {
  grep -oE 'usage cutoff: body [0-9a-f]+ [a-z]+$' "$W/$1.out" | cut -d' ' -f4- | sort -u
}
test_cmd_eq "$(printf '%s record\n' "$(key_digest W)" "$(key_digest X)" | sort)" body_lines edit
