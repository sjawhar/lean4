/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lake.Config.UsageRecords
public import Lean.Setup
import Lake.Util.Sha256
import Lean.Data.Json.Parser
import Lean.Data.Json.Printer
import Std.Data.HashMap.Basic

/-! # Header records (`lake usage-header`)

A header record holds what Lake's header reader (`Lean.parseImports'`) reads of one source file: whether it is a
module-system file, and each import mention in header order, with its flags. Without `prelude`, the mentions include
the `Init` and `meta Init` that the reader adds. Duplicate mentions are kept. The record names no module, because a
file does not determine its module name, and holds no digest of the source's body, so a body-only edit leaves it
unchanged.

`lake usage-header` writes each record to a file of its own, named by the SHA-256 digest of its bytes
(`recordFileName`), so that an unchanged record keeps its name. A reader takes exactly one record per source it asked
for (`readHeaderRecords`).
-/

open Lean

namespace Lake.UsagePlan

/-- The kind of a header record. -/
public def headerRecordKind : String := "HeaderRecord"

/-- A header record: the source path as the producer was given it, the header's `module` keyword, and its mentions. -/
public structure HeaderRecord where
  source : String
  isModule : Bool
  imports : Array Import
  deriving Inhabited, BEq, Repr

/-- The keys of a mention's JSON object, in the object's order. -/
def mentionKeys : List String := ["importAll", "isExported", "isMeta", "module"]

/-- An import mention as JSON: its module as a protocol name, and its three flags. -/
def mentionToJson (i : Import) : Json :=
  Json.mkObj [("module", nameToJson i.module), ("importAll", toJson i.importAll),
    ("isExported", toJson i.isExported), ("isMeta", toJson i.isMeta)]

/-- Parses a mention as `mentionToJson` writes it, refusing a missing or an extra key. -/
def mentionOfJson? (j : Json) : Except String Import := do
  let some keys := objectKeys? j | throw s!"a mention is an object, not {j.compress}"
  unless keys == mentionKeys do throw s!"a mention has the keys {mentionKeys}, not {keys}"
  return {
    module := ← nameOfJson? (j.getObjValD "module")
    importAll := ← (j.getObjValD "importAll").getBool?
    isExported := ← (j.getObjValD "isExported").getBool?
    isMeta := ← (j.getObjValD "isMeta").getBool?
  }

/-- The record of the source `source` whose header Lake's header reader read as `header`. -/
public def HeaderRecord.ofHeader (source : String) (header : ModuleHeader) : HeaderRecord :=
  {source, isModule := header.isModule, imports := header.imports}

/-- A header record as JSON (`renderRecord`). -/
public def HeaderRecord.toJson (r : HeaderRecord) : Json :=
  renderRecord headerRecordKind [("source", Lean.toJson r.source), ("isModule", Lean.toJson r.isModule),
    ("imports", .arr (r.imports.map mentionToJson))]

/-- Parses a header record strictly (`readRecord`). -/
public def HeaderRecord.ofJson? (j : Json) : Except Refusal HeaderRecord := do
  let j ← readRecord headerRecordKind ["imports", "isModule", "source"] j
  return {
    source := ← recordField headerRecordKind "source" j Json.getStr?
    isModule := ← recordField headerRecordKind "isModule" j Json.getBool?
    imports := ← recordField headerRecordKind "imports" j fun v => do (← v.getArr?).mapM mentionOfJson?
  }

/-- A header record's bytes, as `lake usage-header` writes them: its compact JSON and a newline. -/
public def HeaderRecord.bytes (r : HeaderRecord) : ByteArray :=
  (r.toJson.compress.push '\n').toUTF8

/-- The name of the file that holds a record whose bytes are `bytes`: their SHA-256 digest, then `.json`. -/
public def recordFileName (bytes : ByteArray) : String :=
  s!"{(sha256Bytes bytes).hex}.json"

/-- The refusal of a set of header records by the rule `rule`. -/
def headerRefusal (rule reason : String) : Refusal :=
  ({rule, artifact? := headerRecordKind}, reason)

/--
The header records of `sources`, in their order, read strictly from `files` (each a file name and its bytes): a source
asked for twice is refused, and so is a file not named by its bytes' digest (`recordFileName`, rule `record-digest`),
one that is not a header record (`HeaderRecord.ofJson?`), the record of a source not asked for (`record-extra`), a
second record of a source (`record-duplicate`), and a source without a record (`record-missing`).
-/
public def readHeaderRecords (sources : Array String) (files : Array (String × ByteArray)) :
    Except Refusal (Array HeaderRecord) := do
  let mut asked : Std.HashMap String Unit := {}
  for s in sources do
    if asked.contains s then throw <| headerRefusal "record-duplicate" s!"the source {s} is asked for twice"
    asked := asked.insert s ()
  let mut bySource : Std.HashMap String HeaderRecord := {}
  for (name, bytes) in files do
    unless name == recordFileName bytes do
      throw <| headerRefusal "record-digest" s!"the record file {name} is not named by the digest of its bytes"
    let some text := String.fromUTF8? bytes
      | throw <| headerRefusal "record-malformed" s!"the record file {name} is not UTF-8"
    let j ← match Json.parse text with
      | .ok j => pure j
      | .error e => throw <| headerRefusal "record-malformed" s!"the record file {name} is not JSON: {e}"
    let r ← HeaderRecord.ofJson? j
    unless asked.contains r.source do
      throw <| headerRefusal "record-extra" s!"the record file {name} is of {r.source}, which was not asked for"
    if bySource.contains r.source then
      throw <| headerRefusal "record-duplicate" s!"the source {r.source} has a second record, {name}"
    bySource := bySource.insert r.source r
  sources.mapM fun s => match bySource[s]? with
    | some r => pure r
    | none => throw <| headerRefusal "record-missing" s!"the source {s} has no record"

end Lake.UsagePlan
