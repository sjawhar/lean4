#!/usr/bin/env bash
# A listing of a directory that the library `needs` as an `input_dir` is keyed (LINUX-2693, layer 1): before the
# compile Lake lists the directory, every entry and not only the files its filter takes, and puts the sorted names into
# the module's key; a recorded listing of exactly that directory is keyed only if its names are those. A listing of any
# other directory gives no key. `T.N` lists `pairs` (an `input_dir` of `*.txt` files that the library needs), reads
# each `.txt` file of it and prints the names and contents; `T.U` lists `other`, which nothing declares. With the
# artifact cache on and one `LAKE_CACHE_DIR`:
#   kept      a second build of tree `a` with nothing changed keeps `T.N` (KEPT), else COMPILED
#   restore   tree `b`, the same sources with no `.lake`, restores `T.N` (RESTORED), else COMPILED
#   added     an empty subdirectory (`pairs/sub`), which a filtered file list does not see, is added: `T.N` compiles
#             again and prints the new listing (NO GAP), else GAP (kept with the old listing)
#   other     `T.U` gives no key: its second build compiles it again and warns (NO KEY), else KEPT
source ../common.sh
./clean.sh
mkdir -p work
export LAKE_CACHE_DIR="$PWD/work/cache" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
unset LAKE_USAGE_CUTOFF
mk() {
  mkdir -p "$1/T" "$1/pairs" "$1/other"
  cat > "$1/lakefile.toml" <<'TOML'
name = "listing"

[[input_dir]]
name = "pairs"
path = "pairs"
filter.extension = ["txt"]

[[lean_lib]]
name = "T"
needs = ["pairs"]
TOML
  printf 'one\n' > "$1/pairs/a.txt"
  printf 'two\n' > "$1/pairs/b.txt"
  printf 'x\n' > "$1/other/o.txt"
  cat > "$1/T/N.lean" <<'LEAN'
#eval show IO Unit from do
  let names := ((← System.FilePath.readDir "pairs").map (·.fileName)).qsort (· < ·)
  let mut out := s!"{names.toList}"
  for n in names do
    if n.endsWith ".txt" then out := out ++ s!" {(← IO.FS.readFile ("pairs" / n)).trimAscii.copy}"
  IO.println s!"LISTING-VALUE: {out}"
def n : Nat := 1
LEAN
  cat > "$1/T/U.lean" <<'LEAN'
#eval show IO Unit from do
  IO.println s!"OTHER-VALUE: {(← System.FilePath.readDir "other").size}"
def u : Nat := 1
LEAN
}
build() {  # build TREE LABEL TARGET
  local rc=0
  (cd "$1" && "$LAKE" build -v "$3") > "work/$2.out" 2>&1 || rc=$?
  cat "work/$2.out"
  return $rc
}
value() { grep -oE 'LISTING-VALUE: .*' "work/$1.out" | tail -n 1; }
results=()
mk work/a
build work/a a1 T.N
build work/a a2 T.N
if grep -q 'Built T.N' work/a2.out; then results+=("kept: COMPILED"); else results+=("kept: KEPT"); fi
mk work/b
build work/b b1 T.N
if grep -q 'Built T.N' work/b1.out; then results+=("restore: COMPILED")
elif [ "$(value b1)" != "$(value a1)" ]; then results+=("restore: INVALID")
else results+=("restore: RESTORED"); fi
mkdir work/a/pairs/sub
build work/a a3 T.N
if grep -q 'Built T.N' work/a3.out && value a3 | grep -q 'sub'; then results+=("added: NO GAP")
elif ! grep -q 'Built T.N' work/a3.out; then results+=("added: GAP")
else results+=("added: INVALID ('$(value a3)')"); fi
build work/a u1 T.U
build work/a u2 T.U
if grep -q 'Built T.U' work/u2.out && grep -q "other' (readdir), which its key does not determine" work/u2.out; then
  results+=("other: NO KEY")
else results+=("other: KEPT"); fi

echo "LAYER1-SUMMARY: [$(printf '"%s", ' "${results[@]}" | sed 's/, $//')]"
[ "${results[*]}" = "kept: KEPT restore: RESTORED added: NO GAP other: NO KEY" ]
