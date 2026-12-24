#!/usr/bin/env bash
# A closure module that the compile's setup does not name (a toolchain module) is loaded through the search path, where
# `lean` puts the toolchain's `lib/lean` last (PC17). A workspace library directory that holds a toolchain-named file
# therefore shadows the toolchain's module, and the decision must not keep over it: it compiles on `binding`, naming
# the module. Rows, each on an empty build directory of the workspace `ws`, whose module `T.K` has a store entry:
#   control  nothing shadows: kept
#   shadow   the dependency's library directory holds `Init/Prelude.olean` with other bytes (the toolchain's, one byte
#            changed): binding (the decision is what is checked; the compile over it may fail)
#   shadowir the dependency's library directory holds `Init/Prelude.olean` with the toolchain's bytes and an
#            `Init/Prelude.ir` with other bytes beside it: binding
#   reorder  a second dependency whose library directory holds no toolchain-named file, required first, so the search
#            path's order changes and nothing shadows: kept
source ../common.sh

./clean.sh
mkdir -p work
W=$PWD/work
export LAKE_CACHE_DIR="$W/cache" LAKE_ARTIFACT_CACHE=false
TC=$(lean --print-prefix)
PRELUDE=$TC/lib/lean/Init/Prelude
test_exp -f "$PRELUDE.olean"

mkdir -p "$W/dep/D" "$W/dep2/E" "$W/ws/T"
printf 'name = "dep"\n[[lean_lib]]\nname = "D"\n' > "$W/dep/lakefile.toml"
printf 'def D.d : Nat := 1\n' > "$W/dep/D/X.lean"
printf 'name = "dep2"\n[[lean_lib]]\nname = "E"\n' > "$W/dep2/lakefile.toml"
printf 'def E.e : Nat := 1\n' > "$W/dep2/E/Y.lean"
ws_lakefile() {  # ws_lakefile DEP...: the workspace requiring DEP... in that order
  { printf 'name = "ws"\ndefaultTargets = ["T"]\n'
    for d in "$@"; do printf '[[require]]\nname = "%s"\npath = "../%s"\n' "$d" "$d"; done
    printf '[[lean_lib]]\nname = "T"\n'; } > "$W/ws/lakefile.toml"
}
ws_lakefile dep
printf 'def T.k : Nat := 2 + 3\ntheorem T.kk : T.k = 5 := rfl\n' > "$W/ws/T/K.lean"
(cd "$W/ws" && test_run build T.K)
(cd "$W/dep" && test_run build D)
(cd "$W/dep2" && test_run build E)

# fresh NAME: an empty build directory of `ws`, then `lake build -v T.K`, its decisions in NAME.dec; sets `rc`
fresh() {
  rm -rf "$W/ws/.lake/build"
  rc=0
  (cd "$W/ws" && LAKE_USAGE_DECISIONS="$W/$1.dec" "$LAKE" build -v T.K) > "$W/$1.log" 2>&1 || rc=$?
  cat "$W/$1.log"
}
fails=0
row() {  # row NAME keep|binding
  if [ "$2" = keep ]; then
    if usage_kept "$W/$1.dec" T.K; then echo "EXPECT ok: $1: T.K kept"; else echo "FAILURE: $1: T.K not kept"; fails=$((fails + 1)); fi
  else
    if usage_compiled "$W/$1.dec" T.K binding; then echo "EXPECT ok: $1: T.K compiles on binding"
    else echo "FAILURE: $1: T.K does not compile on binding: $(usage_decision "$W/$1.dec" T.K verdict) $(usage_decision "$W/$1.dec" T.K rule)"; fails=$((fails + 1)); fi
  fi
}

SH=$W/dep/.lake/build/lib/lean/Init
fresh control
row control keep

mkdir -p "$SH"
cp "$PRELUDE.olean" "$SH/Prelude.olean"
python3 - "$SH/Prelude.olean" <<'EOF'
import sys
p = sys.argv[1]
b = bytearray(open(p, "rb").read())
b[-1] ^= 1
open(p, "wb").write(bytes(b))
EOF
cmp -s "$PRELUDE.olean" "$SH/Prelude.olean" && { echo "FAILURE: UNKNOWN: the shadow has the toolchain's bytes"; exit 1; }
fresh shadow
row shadow binding
rm -rf "$SH"

mkdir -p "$SH"
cp "$PRELUDE.olean" "$SH/Prelude.olean"
if [ -f "$PRELUDE.ir" ]; then cp "$PRELUDE.ir" "$SH/Prelude.ir"; else printf 'x' > "$SH/Prelude.ir"; fi
printf 'x' >> "$SH/Prelude.ir"
fresh shadowir
row shadowir binding
rm -rf "$SH"

ws_lakefile dep2 dep
(cd "$W/ws" && test_run update)
fresh reorder
row reorder keep

if [ $fails -gt 0 ]; then echo "FAILURE: $fails rows failed"; exit 1; fi
echo "a shadowed toolchain module is never kept over, and a reorder that shadows nothing keeps"
