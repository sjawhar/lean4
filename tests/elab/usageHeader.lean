import Lake
/-! Header records (`Lake.UsagePlan.HeaderRecord`, `lake usage-header`): a record reads back as it was written, and the
reader of a set of records (`readHeaderRecords`) takes exactly one record per source asked for, each in a file named
by its bytes' digest, and refuses every other case by a named rule. -/
open Lean Lake.UsagePlan

def recA : HeaderRecord :=
  {source := "T/A.lean", isModule := true, imports := #[{module := `T.B, isExported := false},
    {module := `T.B, isExported := false}, {module := `T.C, importAll := true, isMeta := true}]}
def recB : HeaderRecord := {source := "T/B.lean", isModule := false, imports := #[{module := `Init}]}

def file (r : HeaderRecord) : String × ByteArray := (recordFileName r.bytes, r.bytes)

def ruleOf (r : Except Refusal (Array HeaderRecord)) : String :=
  match r with
  | .ok _ => "ok"
  | .error (s, _) => s.rule

-- a record round-trips, duplicate mentions included
#guard (HeaderRecord.ofJson? recA.toJson).toOption == some recA
#guard (readHeaderRecords #["T/B.lean", "T/A.lean"] #[file recA, file recB]).toOption == some #[recB, recA]
-- the file name is the digest of the bytes
#guard (recordFileName recA.bytes).length == 64 + 5
#guard recordFileName recA.bytes != recordFileName recB.bytes
-- every refusal, by its rule
#guard ruleOf (readHeaderRecords #["T/A.lean", "T/A.lean"] #[file recA]) == "record-duplicate"
#guard ruleOf (readHeaderRecords #["T/A.lean"] #[("0.json", recA.bytes)]) == "record-digest"
#guard ruleOf (readHeaderRecords #["T/A.lean"] #[file recA, file recB]) == "record-extra"
#guard ruleOf (readHeaderRecords #["T/A.lean", "T/B.lean"] #[file recA]) == "record-missing"
#guard ruleOf (readHeaderRecords #["T/A.lean"] #[file recA, file {recA with isModule := false}]) == "record-duplicate"
#guard
  let bytes := "not json\n".toUTF8
  ruleOf (readHeaderRecords #["T/A.lean"] #[(recordFileName bytes, bytes)]) == "record-malformed"
#guard
  let bytes := ((renderRecord headerRecordKind [("source", toJson "T/A.lean"), ("isModule", toJson true)]).compress
    |>.push '\n').toUTF8
  ruleOf (readHeaderRecords #["T/A.lean"] #[(recordFileName bytes, bytes)]) == "record-fields"
-- a mention with an extra key, or a module as a dotted string, is refused
#guard
  let j := recA.toJson.setObjVal! "imports" (Json.arr #[Json.mkObj [("module", toJson "T.B"), ("importAll", toJson false),
    ("isExported", toJson true), ("isMeta", toJson false)]])
  (HeaderRecord.ofJson? j).toOption.isNone
#guard
  let j := recA.toJson.setObjVal! "imports" (Json.arr #[Json.mkObj [("module", nameToJson `T.B),
    ("importAll", toJson false), ("isExported", toJson true), ("isMeta", toJson false), ("extra", toJson (1 : Nat))]])
  (HeaderRecord.ofJson? j).toOption.isNone
