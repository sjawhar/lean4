import Lean

/-!
LINUX-2856, rule 9's link record: Lake's parser of a tree's record against the fixture records of
`fixtures/`, one of each line form. `record-names.jsonl` holds a header, two name lines and a last
line that a flush is still writing (cut part way), which names nothing; `record-v2.jsonl`, a record
of another `v`, names nothing; `record-dirs.jsonl` holds a header, two stamp lines and a cut one.

`lean --run Record.lean <fixtures>`, in `lake env`. The parsers, looked up by name in Lake's
environment (they are rule 9's code, which a Lake without the watch does not hold):
`Lake.LinkRecord.parseNames : String → Array (String × Nat × Nat × Nat × Nat × Nat × Nat)`, each name
line's `p`, `d`, `i`, `pd`, `pi`, `c` and `f`, and
`Lake.LinkRecord.parseStamps : String → Array (String × Nat × Nat × Nat × Nat × Nat)`, each stamp
line's `dir`, `d`, `i`, `c`, `f` and `k`; each gives nothing for a record whose header is not
`"v":1`.
-/

open Lean System

namespace Record

abbrev Name7 := String × Nat × Nat × Nat × Nat × Nat × Nat
abbrev Stamp6 := String × Nat × Nat × Nat × Nat × Nat

def scanned : Array Lean.Import :=
  #[{ module := `Lake }, { module := `Lake.CLI.Main }]

unsafe def evalUnsafe (α : Type) (env : Environment) (name : Name) : IO α :=
  IO.ofExcept <| env.evalConst α {} name (checkMeta := false)

@[implemented_by evalUnsafe]
opaque evalIn (α : Type) (env : Environment) (name : Name) : IO α

def tupleTy : List Expr → Expr
  | [] => mkConst ``Unit
  | [t] => t
  | t :: ts => mkApp2 (mkConst ``Prod [levelZero, levelZero]) t (tupleTy ts)

def parserTy (fields : List Expr) : Expr :=
  .forallE `text (mkConst ``String) (mkApp (mkConst ``Array [levelZero]) (tupleTy fields)) .default

def nat : Expr := mkConst ``Nat
def str : Expr := mkConst ``String

/-- The parser `decl`, where the environment holds it with the type `ty`. -/
def parser (α : Type) (env : Environment) (decl : Name) (ty : Expr) : IO (Except String α) := do
  let some info := env.find? decl | return .error s!"{decl} is missing"
  unless info.type == ty do return .error s!"{decl} has the type {info.type}, not {ty}"
  return .ok (← evalIn α env decl)

def check (fails : IO.Ref Nat) (ok : Bool) (message : String) : IO Unit := do
  unless ok do
    IO.println s!"FAIL: recordParse: {message}"
    fails.modify (· + 1)

end Record

open Record in
def main (args : List String) : IO UInt32 := do
  let [fixtures] := args | throw <| IO.userError "usage: lean --run Record.lean <fixtures>"
  let fixtures : FilePath := fixtures
  let env ← importModules scanned {}
  let fails : IO.Ref Nat ← IO.mkRef 0
  let names? ← parser (String → Array Name7) env `Lake.LinkRecord.parseNames
    (parserTy [str, nat, nat, nat, nat, nat, nat])
  let stamps? ← parser (String → Array Stamp6) env `Lake.LinkRecord.parseStamps
    (parserTy [str, nat, nat, nat, nat, nat])
  if let .error e := names? then check fails false e
  if let .error e := stamps? then check fails false e
  if let .ok parse := names? then
    let got := parse (← IO.FS.readFile (fixtures / "record-names.jsonl"))
    let want : Array Name7 := #[
      ("/w/second/.lake/build/lib/lean/W/A.olean", 64769, 1001, 64769, 900, 1765330000123456789, 1),
      ("/w/second/.lake/build/lib/lean/W/B.olean", 64769, 1002, 64769, 900, 1765330000223456789, 2)]
    check fails (got == want) s!"record-names.jsonl (a cut last line names nothing): {got}"
    let got := parse (← IO.FS.readFile (fixtures / "record-v2.jsonl"))
    check fails got.isEmpty s!"record-v2.jsonl (another v names nothing): {got}"
    let got := parse (← IO.FS.readFile (fixtures / "record-dirs.jsonl"))
    check fails got.isEmpty s!"record-dirs.jsonl holds no name line: {got}"
  if let .ok parse := stamps? then
    let got := parse (← IO.FS.readFile (fixtures / "record-dirs.jsonl"))
    let want : Array Stamp6 := #[
      ("/w/second/.lake/build/lib/lean/W", 64769, 900, 1765330000300000000, 1, 1),
      ("/w/second/.lake/build/ir/W", 64769, 901, 1765330000400000000, 2, 1)]
    check fails (got == want) s!"record-dirs.jsonl (a cut last line names nothing): {got}"
    let got := parse (← IO.FS.readFile (fixtures / "record-names.jsonl"))
    check fails got.isEmpty s!"record-names.jsonl holds no stamp line: {got}"
  let n ← fails.get
  IO.println s!"recordParse: {n} failures"
  return if n == 0 then 0 else 1
