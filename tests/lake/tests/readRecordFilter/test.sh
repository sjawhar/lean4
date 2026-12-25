#!/usr/bin/env bash
# The read record leaves out the observations that the toolchain's identity determines (`Lean.ReadRecord.filterEntries`,
# format version 7), and Lake's verdict on the record it writes must be the verdict on the record of every observation,
# for a local compile (`ModuleReads.ofLeanRecord`) and one on the build service (`ModuleReads.ofServiceRecord`). Each
# module of library `T` imports `T.A`, which reads a file the library `needs`, and makes other observations: the
# header's loads only, a read of the needed file, a listing of a directory (no key), a `metadata` of a file under the
# toolchain (no key), and an open of a file under the toolchain (keyed). The builds run with every observation
# written (`LEAN_READ_RECORD_FULL=1`) and Lake's check of the writer (`LAKE_READS_CHECK`): for each record, Lake
# compares its verdict on the full record with its verdict on the record the writer writes from it, and checks that
# every observation left out is one Lake keys by the toolchain the record names or, on the build service, a header load
# of an import artifact the request handed (`lean --reads-handed`). Every record must show the same verdict, none left
# out wrongly, and some left out; on the service the handed loads must be among them (`handed` in `filtered`), and
# locally none. A build through the service with the writer as it runs (no `LEAN_READ_RECORD_FULL`) must write records
# that say `handed` and keep no header load of `T.A`'s `.olean`, and leave the same modules without a key as the full
# records do. The control: a writer that also leaves out the first observation under the working directory
# (`LEAN_READ_RECORD_PLANT=root`) must fail the check of every record.
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh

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

# check FILE ROWS PLANT WAY: the check's lines of FILE, one per record, at least ROWS of them; with PLANT, every record
# must fail the check, else every record must pass it and some observations be left out, the handed loads among them
# exactly on the service (WAY)
check() {
  "$PYTHON" - "$@" <<'PY'
import json, sys
path, rows, plant, way = sys.argv[1], int(sys.argv[2]), sys.argv[3] == "plant", sys.argv[4]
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
    if way == "service":
        assert all("handed" in l["filtered"] for l in lines), "a service record does not say it left out handed loads"
        assert sum(l["droppedHanded"] for l in lines) > 0, "no handed load was left out on the service"
    else:
        assert all("handed" not in l["filtered"] and l["droppedHanded"] == 0 for l in lines), \
            "a local record left out handed loads"
print("checked", len(lines), "records,", sum(l["dropped"] for l in lines), "observations left out,",
      sum(l["bytes"] for l in lines), "->", sum(l["bytesKept"] for l in lines), "bytes")
PY
}

# no_key OUT: the modules a build's output OUT says get no key, sorted
no_key() {
  sed -n 's/^warning: \(T\.[A-Za-z]*\): its compile observed .*/\1/p' "$1" | sort -u
}

# Each build starts with an empty usage store as well as an empty tree, so that it compiles every module and the check
# sees each record: a store entry of an earlier build with the same identity would be kept instead
export LAKE_LEAN_ENV=LEAN_READ_RECORD_FULL,LEAN_READ_RECORD_PLANT LEAN_READ_RECORD_FULL=1
for way in local service; do
  for plant in none root; do
    rm -rf "$tree/.lake" "$W/cas" "$(usage_store)"
    export LAKE_READS_CHECK="$W/check-$way-$plant.jsonl" LEAN_READ_RECORD_PLANT=$plant
    rm -f "$LAKE_READS_CHECK"
    if [ "$way" = local ]; then
      build_at "$way-$plant" "$tree" "${targets[@]}"
    else
      remote_build "$way-$plant" "$tree" "${targets[@]}"
    fi
    if [ "$plant" = root ]; then
      test_cmd check "$LAKE_READS_CHECK" ${#targets[@]} plant $way
    else
      test_cmd check "$LAKE_READS_CHECK" ${#targets[@]} - $way
    fi
  done
done

# The writer as it runs on the service: its records say `handed` and keep no header load of `T.A`'s `.olean`, and the
# same modules have no key as with the full records
unset LAKE_READS_CHECK LEAN_READ_RECORD_FULL LEAN_READ_RECORD_PLANT
rm -rf "$tree/.lake" "$W/cas" "$(usage_store)"
remote_build service-real "$tree" "${targets[@]}"
test_exp "$(no_key "$W/service-real.out")" = "$(no_key "$W/service-none.out")"
# The records as the service returned them, from the fake's content store, by the run log's digest of each
test_cmd "$PYTHON" - "$W/service-real.jsonl" "$FAKE_CAS" <<'PY'
import json, os, sys
log, cas = sys.argv[1], sys.argv[2]
seen = set()
for line in open(log):
    r = json.loads(line)
    d = (r.get("outputs") or {}).get("reads")
    if not isinstance(d, str) or r.get("target") in seen:
        continue
    seen.add(r["target"])
    rec = json.load(open(os.path.join(cas, d.split("/")[0])))
    assert "handed" in rec["filtered"], (r["target"], rec["filtered"])
    if r["target"] != "T.A":
        kept = [e for e in rec["reads"] if e[2] == "h" and e[0].endswith("/T/A.olean")]
        assert not kept, (r["target"], kept)
assert {"T.P", "T.R", "T.L", "T.Mt", "T.O"} <= seen, seen
print("service records:", sorted(seen))
PY
