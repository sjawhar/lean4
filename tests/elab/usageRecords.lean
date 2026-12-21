import Lake
/-! The usage cutoff's protocol records (`Lake.UsagePlan`, `Lake/Config/UsageRecords.lean`): a record carries its kind
and the format version, and a reader refuses, by a named rule, a record that is not an object, has another version or
none, is of another kind, or lacks a field or has an extra one. Names are component arrays. -/
open Lean Lake.UsagePlan

def ruleOf (r : Except Refusal Json) : String :=
  match r with
  | .ok _ => "ok"
  | .error (s, _) => s.rule

def obj (fields : List (String × Json)) : Json := Json.mkObj fields

-- a record reads back, with its own kind and version
#guard usageRecordsVersion == 1
#guard ruleOf (readRecord "T" ["a"] (renderRecord "T" [("a", toJson (1 : Nat))])) == "ok"
#guard (renderRecord "T" [("a", toJson (1 : Nat))]).getObjValD "version" == toJson usageRecordsVersion
-- each refusal, by its rule
#guard ruleOf (readRecord "T" ["a"] (toJson (1 : Nat))) == "record-malformed"
#guard ruleOf (readRecord "T" ["a"] (obj [("kind", toJson "T"), ("a", toJson (1 : Nat))])) == "record-version"
#guard ruleOf (readRecord "T" ["a"] (obj [("kind", toJson "T"), ("version", toJson (2 : Nat)), ("a", toJson (1 : Nat))]))
  == "record-version"
#guard ruleOf (readRecord "T" ["a"] (obj [("kind", toJson "T"), ("version", toJson "1"), ("a", toJson (1 : Nat))]))
  == "record-version"
#guard ruleOf (readRecord "T" ["a"] (obj [("kind", toJson "U"), ("version", toJson (1 : Nat)), ("a", toJson (1 : Nat))]))
  == "record-kind"
#guard ruleOf (readRecord "T" ["a"] (obj [("kind", toJson "T"), ("version", toJson (1 : Nat))])) == "record-fields"
#guard ruleOf (readRecord "T" ["a"]
  (obj [("kind", toJson "T"), ("version", toJson (1 : Nat)), ("a", toJson (1 : Nat)), ("b", toJson (2 : Nat))]))
  == "record-fields"
-- the refusal names the record's kind as its artifact
#guard match readRecord "T" ["a"] (toJson (1 : Nat)) with
  | .error (s, _) => s.artifact? == some "T"
  | .ok _ => false
-- a field that does not decode is refused too
#guard match recordField "T" "a" (renderRecord "T" [("a", toJson "x")]) Json.getNat? with
  | .error (s, _) => s.rule == "record-fields"
  | .ok _ => false
-- Lean's JSON parser refuses a duplicate key
#guard (Json.parse "{\"kind\":\"T\",\"kind\":\"T\"}").toOption.isNone

-- names: component arrays, so a dot inside a component stays inside it
#guard nameToJson `A.b == Json.arr #[toJson "A", toJson "b"]
#guard (nameOfJson? (Json.arr #[toJson "A", toJson "b.c"])).toOption == some (Name.str `A "b.c")
#guard (nameOfJson? (Json.arr #[toJson "A", toJson "b.c"])).toOption != (nameOfJson? (nameToJson `A.b.c)).toOption
#guard (nameOfJson? (nameToJson `A.b.c)).toOption == some `A.b.c
#guard (nameOfJson? (Json.arr #[])).toOption.isNone
#guard (nameOfJson? (Json.arr #[toJson (1 : Nat)])).toOption.isNone
#guard (nameOfJson? (toJson "A.b")).toOption.isNone

-- refusal sites round-trip, and an extra key is refused
def site : RefusalSite := {rule := "record-version", check? := some "binding", module? := some `A.b, artifact? := ".usage"}
#guard (RefusalSite.ofJson? (toJson site)).toOption == some site
#guard (RefusalSite.ofJson? (toJson ({rule := "r"} : RefusalSite))).toOption == some {rule := "r"}
#guard (toJson site).getObjValD "module" == Json.arr #[toJson "A", toJson "b"]
#guard (RefusalSite.ofJson? (Json.mkObj [("rule", toJson "r"), ("check", Json.null), ("module", Json.null),
  ("artifact", Json.null), ("extra", toJson (1 : Nat))])).toOption.isNone
