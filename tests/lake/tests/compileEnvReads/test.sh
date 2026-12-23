#!/usr/bin/env bash
# A compile-time read of the working directory or of an environment variable whose value the key does not hold gives
# the module no key (LINUX-2693, round 1, the architect's item 1): the working directory and `LEAN_PATH` name the tree's
# own paths, so a module whose outputs depend on them must not share them under a key every tree computes. A variable
# whose value the key holds, or that the fixed environment leaves unset, is keyed. T.A's compile-time code makes one
# read; the row passes when T.A's read record is known as the row requires. Each row runs with the usage cutoff off and
# on:
#   leanpath  `IO.getEnv "LEAN_PATH"`                    no key
#   cwd       `IO.currentDir`                            no key
#   cwd2      `IO.Process.getCurrentDir`                 no key
#   environ   `Std.Internal.UV.System.osEnviron`         no key (it holds `LEAN_PATH`)
#   path      `IO.getEnv "PATH"`                         keyed (Lake's constant)
#   leanenv   `IO.getEnv "LAKE_TEST_ENV_VAR"`, a name `LAKE_LEAN_ENV` names, so its value is in the key: keyed
#   unset     `IO.getEnv "LAKE_TEST_NO_SUCH_VAR"`, which the fixed environment leaves unset: keyed
source ../common.sh
./clean.sh
mkdir work
results=()
tree() {  # tree DIR CODE
  mkdir -p "$1/T"
  printf 'name = "t"\n[[lean_lib]]\nname = "T"\n' > "$1/lakefile.toml"
  printf 'import Std.Internal.UV.System\n#eval show IO Unit from do\n  discard <| %s\ndef a : Nat := 1\n' "$2" \
    > "$1/T/A.lean"
}
known() {
  python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("known"))' \
    "$1/.lake/build/lib/lean/T/A.reads.json"
}
export LAKE_LEAN_ENV=LAKE_TEST_ENV_VAR LAKE_TEST_ENV_VAR=one
unset LAKE_TEST_NO_SUCH_VAR
for mode in plain cutoff; do
  if [ $mode = plain ]; then export LAKE_USAGE_CUTOFF=0; else export LAKE_USAGE_CUTOFF=1; fi
  while read -r row want code; do
    d=work/$row-$mode; tree $d "$code"
    (cd $d && "$LAKE" build T.A) > $d.log 2>&1 && rc=0 || rc=$?
    cat $d.log
    k=$(known $d 2>/dev/null || echo missing)
    if [ $rc != 0 ]; then results+=("$row-$mode: ERROR (the build failed)")
    elif [ "$k" = "$want" ]; then results+=("$row-$mode: NO GAP")
    elif [ "$want" = False ]; then results+=("$row-$mode: GAP (keyed though it read what its key does not hold)")
    else results+=("$row-$mode: COST (no key though its read is keyed: $k)"); fi
  done <<'ROWS'
leanpath False IO.getEnv "LEAN_PATH"
cwd False IO.currentDir
cwd2 False IO.Process.getCurrentDir
environ False Std.Internal.UV.System.osEnviron
path True IO.getEnv "PATH"
leanenv True IO.getEnv "LAKE_TEST_ENV_VAR"
unset True IO.getEnv "LAKE_TEST_NO_SUCH_VAR"
ROWS
done
echo "LAYER1-SUMMARY: [$(printf '"%s", ' "${results[@]}" | sed 's/, $//')]"
ok=1
for r in "${results[@]}"; do case "$r" in *"NO GAP") ;; *) ok=0 ;; esac; done
[ "$ok" = 1 ]
