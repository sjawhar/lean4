#!/usr/bin/env bash
# PC17 (r5): a closure module the compile's setup does not name used to be loaded through the search path, where `lean`
# puts the toolchain's `lib/lean` last, so a workspace library directory holding a toolchain-named file shadowed the
# toolchain's module (for the compile, and for every reuse of its outputs). With `importArtsComplete`, the setup names
# every closure module, toolchain modules at their admitted paths, and a compile never reads a shadow. Each row plants a
# shadow in the library directory of `ws`'s dependency `dep` and requires what the shadow cannot change: a compile with
# it present (the decision off, so it compiles) gives `T.K` the outputs of the unshadowed control compile, and a reuse
# with it present leaves those outputs. Every build leaves `T.K` a question trace with `searchFree` and no search load.
#   shadow    `Init/Prelude.olean` with other bytes (the toolchain's, one byte changed)
#   shadowir  `Init/Prelude.olean` with the toolchain's bytes and an `Init/Prelude.ir` with other bytes beside it
#   rootmiss  an `Init` directory without `Prelude.olean`: the search path's first root holding a package wins, so
#             a load through it would find no file
#   warm      the shadow (other bytes) planted beside a warm build directory, then a build: the outputs stay the
#             control's
#   restore   the shadow planted, the build directory emptied, Lake's artifact cache on and restoring: the outputs are the
#             control's
#   reorder   a second dependency, which holds no toolchain-named file, required first (the search path's order changes
#             and nothing shadows): the decision keeps
#   unlisted  `lean` run on Lake's own setup of `T.K` with the entry of one toolchain module (`Init.Prelude`) taken out
#             fails, naming it, where the whole setup compiles: a module the setup does not name is never looked for
#             on the search path (a `lean` that falls back to `findOLean` there passes it, and fails this row)
source ../common.sh

./clean.sh
mkdir -p work
W=$PWD/work
export LAKE_CACHE_DIR="$W/cache" LAKE_ARTIFACT_CACHE=false
TC=$(lean --print-prefix)
PRELUDE=$TC/lib/lean/Init/Prelude
test_exp -f "$PRELUDE.olean"

mkdir -p "$W/dep/D" "$W/dep2/E" "$W/ws/T"
printf 'name = "dep"\n[[lean_lib]]\nname = "D"\nglobs = ["D.+"]\n' > "$W/dep/lakefile.toml"
printf 'def D.d : Nat := 1\n' > "$W/dep/D/X.lean"
printf 'name = "dep2"\n[[lean_lib]]\nname = "E"\nglobs = ["E.+"]\n' > "$W/dep2/lakefile.toml"
printf 'def E.e : Nat := 1\n' > "$W/dep2/E/Y.lean"
ws_lakefile() {  # ws_lakefile DEP...: the workspace requiring DEP... in that order
  { printf 'name = "ws"\ndefaultTargets = ["T"]\n'
    for d in "$@"; do printf '[[require]]\nname = "%s"\npath = "../%s"\n' "$d" "$d"; done
    printf '[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n'; } > "$W/ws/lakefile.toml"
}
ws_lakefile dep
printf 'def T.k : Nat := 2 + 3\ntheorem T.kk : T.k = 5 := rfl\n#eval T.k\n' > "$W/ws/T/K.lean"
(cd "$W/dep" && test_run build D)
(cd "$W/dep2" && test_run build E)
OUT=$W/ws/.lake/build/lib/lean/T/K
IR=$W/ws/.lake/build/ir/T/K.c

# build NAME [ARGS...]: `lake build -v T.K ARGS` in `ws`, its output in NAME.log and its decisions in NAME.dec; sets `rc`
build() {
  local name=$1; shift
  rc=0
  (cd "$W/ws" && LAKE_USAGE_DECISIONS="$W/$name.dec" "$LAKE" build -v T.K "$@") > "$W/$name.log" 2>&1 || rc=$?
  cat "$W/$name.log"
}
# The control: the compile with nothing shadowing, its outputs kept for the rows
build control
test_exp $rc = 0
cp "$OUT.olean" "$W/control.olean"
cp "$IR" "$W/control.c"
# the setup of the control's compile, for the unlisted row (a later keep writes none)
cp "$W/ws/.lake/build/ir/T/K.setup.json" "$W/control.setup.json"

fails=0
SH=$W/dep/.lake/build/lib/lean/Init
plant() {  # plant KIND: the shadow of row KIND
  rm -rf "$SH"; mkdir -p "$SH"
  case $1 in
    other) cp "$PRELUDE.olean" "$SH/Prelude.olean"; printf 'x' >> "$SH/Prelude.olean" ;;
    ir) cp "$PRELUDE.olean" "$SH/Prelude.olean"
      if [ -f "$PRELUDE.ir" ]; then cp "$PRELUDE.ir" "$SH/Prelude.ir"; fi
      printf 'x' >> "$SH/Prelude.ir" ;;
    rootmiss) printf 'not a module\n' > "$SH/README" ;;
  esac
}
# same NAME: the build of NAME succeeded and left `T.K` with the control's outputs, and with a question trace whose
# compile loaded nothing through the search path (`searchFree`, no `search load` line of `lake usage dump`)
same() {
  local dump
  dump=$("$LAKE" usage dump "$OUT.qtrace" 2>&1) || true
  if [ "$rc" = 0 ] && cmp -s "$W/control.olean" "$OUT.olean" && cmp -s "$W/control.c" "$IR"; then
    echo "EXPECT ok: $1: T.K has the control's outputs"
  else
    echo "FAILURE: $1: exit $rc; T.K's outputs are not the control's: $(cmp "$W/control.olean" "$OUT.olean" 2>&1 | head -n 1)"
    fails=$((fails + 1))
  fi
  if grep -qx 'searchFree true' <<<"$dump" && ! grep -q '^search load ' <<<"$dump"; then
    echo "EXPECT ok: $1: T.K's question trace has searchFree and no search load"
  else
    echo "FAILURE: $1: T.K's question trace is not searchFree: $(grep -m3 -e '^searchFree' -e '^search load' -e rror <<<"$dump")"
    fails=$((fails + 1))
  fi
}
# compiled NAME: a compile with the shadow present, the decision off and the build directory empty
compiled() {
  rm -rf "$W/ws/.lake/build"
  usage_cutoff_off "$W/ws"
  build "$1"
  rm -f "$(usage_store "$W/ws")/ctl/cutoff"
  same "$1"
}

for kind in other ir rootmiss; do
  plant $kind
  compiled "shadow-$kind"
done
rm -rf "$SH"

# warm: the control's build directory in place, then the shadow, then a build
rm -rf "$W/ws/.lake/build"
build warm-base
plant other
build warm
same warm
rm -rf "$SH"

# restore: the outputs in Lake's artifact cache by input hash, then the shadow and an empty build directory
export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
rm -rf "$W/ws/.lake/build"
build restore-base
plant other
rm -rf "$W/ws/.lake/build"
build restore
same restore
rm -rf "$SH"
export LAKE_ARTIFACT_CACHE=false LAKE_RESTORE_ARTIFACTS=false

# reorder: nothing shadows, the search path's order changes
ws_lakefile dep2 dep
(cd "$W/ws" && test_run update)
rm -rf "$W/ws/.lake/build"
build reorder
if usage_kept "$W/reorder.dec" T.K; then echo "EXPECT ok: reorder: T.K kept"
else echo "FAILURE: reorder: T.K not kept"; fails=$((fails + 1)); fi
same reorder

# unlisted: `lean` on Lake's setup of `T.K`, whole (it compiles) and without the entry of `Init.Prelude` (it fails,
# naming the module); both from `ws`, with the workspace's library directories on `LEAN_PATH` as a build has them;
# the setup is the control compile's
SETUP=$W/control.setup.json
test_exp -f "$SETUP"
python3 - "$SETUP" "$W/unlisted.setup.json" <<'EOF'
import json, sys
s = json.load(open(sys.argv[1]))
assert s.get("importArtsComplete") is True, "Lake's setup of T.K does not set importArtsComplete"
entry = s["importArts"].pop("Init.Prelude")
assert entry.get("origin") == "toolchain", f"Init.Prelude's entry is {entry}"
json.dump(s, open(sys.argv[2], "w"))
EOF
LP=$W/ws/.lake/build/lib/lean:$W/dep/.lake/build/lib/lean:$W/dep2/.lake/build/lib/lean
mkdir -p "$W/unl"
rc=0; (cd "$W/ws" && LEAN_PATH=$LP lean --setup "$SETUP" ./T/K.lean -o "$W/unl/whole.olean") > "$W/unl-whole.log" 2>&1 ||
  rc=$?
if [ "$rc" = 0 ]; then echo "EXPECT ok: unlisted: the whole setup compiles"
else echo "FAILURE: unlisted: the whole setup does not compile: $(head -n 3 "$W/unl-whole.log")"; fails=$((fails + 1)); fi
rc=0; (cd "$W/ws" && LEAN_PATH=$LP lean --setup "$W/unlisted.setup.json" ./T/K.lean -o "$W/unl/part.olean") \
  > "$W/unl-part.log" 2>&1 || rc=$?
if [ "$rc" != 0 ] && grep -q "module Init.Prelude is not in the setup's importArts" "$W/unl-part.log"; then
  echo "EXPECT ok: unlisted: without Init.Prelude's entry the compile fails, naming it"
else
  echo "FAILURE: unlisted: without Init.Prelude's entry: exit $rc: $(head -n 3 "$W/unl-part.log")"; fails=$((fails + 1))
fi

if [ $fails -gt 0 ]; then echo "FAILURE: $fails rows failed"; exit 1; fi
echo "no compile and no reuse depends on a shadow of a toolchain module"
