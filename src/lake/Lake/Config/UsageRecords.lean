/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.Data.Json.FromToJson.Basic
import Lean.Data.Json.Printer
public import Lean.Util.ModuleUsage.Basic

/-! # The usage cutoff's protocol records

The records that Lake's usage tools write and read (`lake usage-header`, `usage-config`, `usage-setup`,
`usage-setup-file`) follow one convention:

- Each record is a JSON object with its `kind`, the protocol's format version as `version` (`usageRecordsVersion`), and
  the kind's fields, every one of them required.
- A reader refuses a record that is not an object, has no `version` or another one, is of another kind, lacks a field,
  or has a field the kind does not have (`readRecord`). Lean's JSON parser already refuses a duplicate key.
- A name is the array of its components, root first (`nameToJson`), never a dotted string, so that `["A","b.c"]` and
  `["A","b","c"]` stay different names.
- A refusal names where it comes from (`RefusalSite`): the rule, the caller's check when one refused, and the module and
  artifact it concerns.

A refusal is never a default: the reader's caller decides what it does (the gate compiles without reuse).
-/

open Lean

namespace Lake.UsagePlan

/--
The format version of the usage cutoff's protocol records. Every record carries it as `version`, and every reader
refuses a record of another version or of none, so that two toolchains that write different formats never read each
other's records as their own.
-/
public def usageRecordsVersion : Nat := 1

/--
Where a refusal comes from: the rule that refused (a stable id), the caller's check when one of the caller's own checks
refused, and the module and the artifact it concerns, when there is one.
-/
public structure RefusalSite where
  rule : String
  check? : Option String := none
  module? : Option Name := none
  artifact? : Option String := none
  deriving Inhabited, BEq, Repr

/-- A refusal: its site and its reason. -/
public abbrev Refusal := RefusalSite × String

/-- A name of the protocol as JSON: the array of its components, root first (`Lean.ModuleUsage.nameToJson`). -/
public def nameToJson (n : Name) : Json :=
  Lean.ModuleUsage.nameToJson n

/--
The module name a protocol name (`nameToJson`) denotes. It is a nonempty array of strings: a number component or an
empty array is refused, as no module name a header mentions has either.
-/
public def nameOfJson? (j : Json) : Except String Name := do
  let .arr cs := j | throw s!"a name is an array of components, not {j.compress}"
  if cs.isEmpty then throw "a name has at least one component"
  cs.foldlM (init := .anonymous) fun n c => match c with
    | .str s => pure (n.str s)
    | c => throw s!"a name component is a string, not {c.compress}"

/-- A refusal site as JSON, with its module as a protocol name (`nameToJson`). -/
public instance : ToJson RefusalSite where
  toJson s := Json.mkObj [
    ("rule", toJson s.rule),
    ("check", toJson s.check?),
    ("module", match s.module? with | some n => nameToJson n | none => .null),
    ("artifact", toJson s.artifact?)]

/-- The keys of a refusal site's JSON object. -/
def refusalSiteKeys : List String := ["artifact", "check", "module", "rule"]

/-- The keys of a JSON object, in the object's (sorted) order, or `none` if it is not an object. -/
public def objectKeys? (j : Json) : Option (List String) :=
  match j with
  | .obj kvs => some (kvs.foldl (init := []) fun ks k _ => k :: ks).reverse
  | _ => none

/-- Parses a refusal site as `ToJson RefusalSite` writes it, refusing a missing or an extra key. -/
public def RefusalSite.ofJson? (j : Json) : Except String RefusalSite := do
  let some keys := objectKeys? j | throw s!"a refusal site is an object, not {j.compress}"
  unless keys == refusalSiteKeys do
    throw s!"a refusal site has the keys {refusalSiteKeys}, not {keys}"
  let module? ← match j.getObjValD "module" with
    | .null => pure none
    | m => some <$> nameOfJson? m
  return {
    rule := ← j.getObjValAs? String "rule"
    check? := ← j.getObjValAs? (Option String) "check"
    module?
    artifact? := ← j.getObjValAs? (Option String) "artifact"
  }

public instance : FromJson RefusalSite := ⟨RefusalSite.ofJson?⟩

/-- A protocol record of `kind` as JSON: its kind, the current format version, and its fields. -/
public def renderRecord (kind : String) (fields : List (String × Json)) : Json :=
  Json.mkObj <| ("kind", toJson kind) :: ("version", toJson usageRecordsVersion) :: fields

/-- The refusal of a record of `kind` by the rule `rule`. -/
def recordRefusal (kind rule reason : String) : Refusal :=
  ({rule, artifact? := kind}, reason)

/--
`j` as a protocol record of `kind` whose fields are `fields`, read strictly: it must be an object with the current
`version`, this `kind`, and exactly these fields beside those two. Each refusal names the record's kind as its artifact
and its rule: `record-malformed`, `record-version`, `record-kind`, or `record-fields`.
-/
public def readRecord (kind : String) (fields : List String) (j : Json) : Except Refusal Json := do
  let some keys := objectKeys? j
    | throw <| recordRefusal kind "record-malformed" s!"a {kind} record is a JSON object"
  let .ok v := j.getObjVal? "version"
    | throw <| recordRefusal kind "record-version" s!"a {kind} record without a format version"
  match v.getNat? with
  | .ok n =>
    unless n == usageRecordsVersion do
      throw <| recordRefusal kind "record-version"
        s!"a {kind} record of format version {n}, not {usageRecordsVersion}"
  | .error _ =>
    throw <| recordRefusal kind "record-version" s!"a {kind} record whose format version is {v.compress}"
  unless j.getObjValD "kind" == toJson kind do
    throw <| recordRefusal kind "record-kind" s!"a record of kind {(j.getObjValD "kind").compress}, not {kind}"
  let expected := "kind" :: "version" :: fields
  for k in expected do
    unless keys.contains k do
      throw <| recordRefusal kind "record-fields" s!"a {kind} record without its field {k}"
  for k in keys do
    unless expected.contains k do
      throw <| recordRefusal kind "record-fields" s!"a {kind} record with the field {k}, which the kind does not have"
  return j

/-- The field `key` of a record of `kind` that `readRecord` read, decoded by `decode`. -/
public def recordField (kind key : String) (j : Json) (decode : Json → Except String α) : Except Refusal α :=
  match decode (j.getObjValD key) with
  | .ok a => .ok a
  | .error e => .error <| recordRefusal kind "record-fields" s!"the field {key} of a {kind} record: {e}"

end Lake.UsagePlan
