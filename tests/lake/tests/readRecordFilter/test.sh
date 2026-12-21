#!/usr/bin/env bash
# The read record leaves out the observations that the toolchain's identity determines (`Lean.ReadRecord.filterEntries`,
# format version 6), and Lake's verdict on the record it writes must be the verdict on the record of every observation,
# for a local compile (`ModuleReads.ofLeanRecord`) and one on the build service (`ModuleReads.ofServiceRecord`). Each
# module of library `T` imports `T.A`, which reads a file the library `needs`, and makes other observations: the
# header's loads only, a read of the needed file, a listing of a directory (no key), a `metadata` of a file under the
# toolchain (no key), and an open of a file under the toolchain (keyed). The builds run with every observation written (`LEAN_READ_RECORD_FULL=1`) and Lake's check of the
# writer (`LAKE_READS_CHECK`): for each record, Lake compares its verdict on the full record with its verdict on the
# record the writer writes from it, and checks that every observation left out is one Lake keys by the toolchain the
# record names. Every record must show the same verdict, none left out wrongly, and some left out. The control: a
# writer that also leaves out the first observation under the working directory (`LEAN_READ_RECORD_PLANT=root`) must
# fail the check of every record.
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
unset LAKE_USAGE_CUTOFF

tree="$W/filter"
make_pkg "$tree" filter
cat >> "$tree/lakefile.toml" <<'TOML'
needs = ["keyed"]

[[input_file]]
name = "keyed"
path = "data/keyed.txt"
text = false
TOML
mkdir -p "$tree/data"
printf 'keyed\n' > "$tree/data/keyed.txt"
cat > "$tree/T/A.lean" <<'LEAN'
/-! Reads the handed `data/keyed.txt`; every other module imports it. -/
#eval show IO Unit from do discard <| IO.FS.readFile "data/keyed.txt"
def filterA : Nat := 1
LEAN
printf 'import T.A\n/-! The header'"'"'s loads only. -/\ndef plain : Nat := 1\n' > "$tree/T/P.lean"
cat > "$tree/T/R.lean" <<'LEAN'
import T.A
/-! Reads the handed `data/keyed.txt`. -/
#eval show IO Unit from do discard <| IO.FS.readFile "data/keyed.txt"
def filterR : Nat := 1
LEAN
cat > "$tree/T/L.lean" <<'LEAN'
import T.A
/-! Lists `data`: no key. -/
#eval show IO Unit from do discard <| System.FilePath.readDir "data"
def filterL : Nat := 1
LEAN
cat > "$tree/T/Mt.lean" <<'LEAN'
import T.A
/-! The metadata of a file under the toolchain: no key. -/
#eval show IO Unit from do
  let tc := (← IO.appPath).parent.get!.parent.get!
  discard <| (tc / "lib" / "lean" / "Init.olean").metadata
def filterMt : Nat := 1
LEAN
cat > "$tree/T/O.lean" <<'LEAN'
import T.A
/-! Opens a file under the toolchain: keyed by the toolchain's identity. -/
#eval show IO Unit from do
  let tc := (← IO.appPath).parent.get!.parent.get!
  discard <| IO.FS.readBinFile (tc / "lib" / "lean" / "Init.olean")
def filterO : Nat := 1
LEAN
targets=(T.A T.P T.R T.L T.Mt T.O)

# check FILE ROWS PLANT: the check's lines of FILE, one per record, at least ROWS of them; with PLANT, every record must
# fail the check, else every record must pass it and some observations be left out
check() {
  "$PYTHON" - "$@" <<'PY'
import json, sys
path, rows, plant = sys.argv[1], int(sys.argv[2]), sys.argv[3] == "plant"
lines = [json.loads(l) for l in open(path)]
for l in lines:
    print(json.dumps(l))
assert len(lines) >= rows, (len(lines), rows)
if plant:
    assert all(l["bad"] > 0 for l in lines), "the planted writer passed the check"
else:
    assert all(l["same"] and l["bad"] == 0 for l in lines), "a record's verdict changed or an observation was left out"
    assert sum(l["dropped"] for l in lines) > 0, "nothing was left out"
    assert all(l["bytesKept"] <= l["bytes"] for l in lines)
print("checked", len(lines), "records,", sum(l["dropped"] for l in lines), "observations left out,",
      sum(l["bytes"] for l in lines), "->", sum(l["bytesKept"] for l in lines), "bytes")
PY
}

export LAKE_LEAN_ENV=LEAN_READ_RECORD_FULL,LEAN_READ_RECORD_PLANT LEAN_READ_RECORD_FULL=1
for way in local service; do
  for plant in none root; do
    rm -rf "$tree/.lake" "$W/cas"
    export LAKE_READS_CHECK="$W/check-$way-$plant.jsonl" LEAN_READ_RECORD_PLANT=$plant
    rm -f "$LAKE_READS_CHECK"
    if [ "$way" = local ]; then
      build_at "$way-$plant" "$tree" "${targets[@]}"
    else
      remote_build "$way-$plant" "$tree" "${targets[@]}"
    fi
    if [ "$plant" = root ]; then
      test_cmd check "$LAKE_READS_CHECK" ${#targets[@]} plant
    else
      test_cmd check "$LAKE_READS_CHECK" ${#targets[@]} -
    fi
  done
done
