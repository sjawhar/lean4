#!/usr/bin/env bash
# A compile whose header was processed in the language server's mode (`Elab.inServer`, here from the library's
# options) loads the server level of its `module` imports, which no digests describe, so its usage record is
# `noskip`; also when the file sets the option back at its top level (`B`), as one that does not (`C`). `D`, of a
# library without the option, is not `noskip`.
set -euo pipefail
cd "$(dirname "$0")"
source ../common.sh
rm -rf work && mkdir -p work/T work/U && cd work
export LAKE_USAGE_CUTOFF=1 LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
cat > lakefile.lean <<'EOF'
import Lake
open Lake DSL
package test
@[default_target] lean_lib T where
  leanOptions := #[⟨`Elab.inServer, true⟩]
@[default_target] lean_lib U
EOF
printf 'module\npublic def a : Nat := 1\n' > U/A.lean
printf 'module\npublic import U.A\nset_option Elab.inServer false\npublic def b : Nat := a\n' > T/B.lean
printf 'module\npublic import U.A\npublic def c : Nat := a\n' > T/C.lean
printf 'module\npublic import U.A\npublic def d : Nat := a\n' > U/D.lean
printf 'import T.B\nimport T.C\n' > T.lean
printf 'import U.A\nimport U.D\n' > U.lean
"$LAKE" build > build.log 2>&1 || { cat build.log; echo "FAILURE: the build failed"; exit 1; }
noskip() { # MODULE: the `noskip` field of the `.usage` in its `.usepack`
  python3 - ".lake/build/lib/lean/$(tr . / <<< "$1").usepack" <<'PY'
import json, sys
b = open(sys.argv[1], 'rb').read(); nl = b.index(b'\n'); off = nl + 1
for w in b[:nl].decode().split()[2:]:
    tag, val = w.split('=', 1)
    if val == '-': continue
    n = int(val.split(':')[0])
    if tag == 'u':
        print(str(json.loads(b[off:off + n])['noskip']).lower()); break
    off += n
PY
}
b=$(noskip T.B) c=$(noskip T.C) d=$(noskip U.D)
echo "noskip: T.B $b, T.C $c, U.D $d"
test "$c" = true
test "$d" = false
test "$b" = true
