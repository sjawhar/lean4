module
import Lean.Data.Json
/-!
A `.usekey` (a JSON object) without one of its fields, for `test.sh`. `IN OUT FIELD` writes the object in file `IN` to
file `OUT` without `FIELD`, a field of the object or `O.F` for field `F` of its object `O` (`importer`, `views`), and
fails if the object has no such field; `IN OUT` writes the object whole. `--list IN` prints the name of each field of
the object, and of each field of its `importer` and `views` as `importer.F` and `views.F`, one per line.
-/
open Lean

def fieldsOf (j : Json) : List (String × Json) :=
  match j with
  | .obj kvs => kvs.toList
  | _ => []

/-- `j` without the field at `path`. -/
def drop (j : Json) : List String → Except String Json
  | [] => return j
  | k :: rest => do
    let fs := fieldsOf j
    let some v := (fs.find? (·.1 == k)).map (·.2) | throw s!"no field {k}"
    if rest.isEmpty then
      return Json.mkObj (fs.filter (·.1 != k))
    let v' ← drop v rest
    return Json.mkObj (fs.map fun (k', x) => (k', if k' == k then v' else x))

def readJson (f : String) : IO Json := do
  match Json.parse (← IO.FS.readFile f) with
  | .ok j => return j
  | .error e => throw <| IO.userError s!"{f}: {e}"

public def main (args : List String) : IO UInt32 := do
  match args with
  | ["--list", f] =>
    for (k, v) in fieldsOf (← readJson f) do
      IO.println k
      if k == "importer" || k == "views" then
        for (k', _) in fieldsOf v do
          IO.println s!"{k}.{k'}"
    return 0
  | [inp, out] | [inp, out, _] =>
    let path := match args with
      | [_, _, p] => p.splitOn "."
      | _ => []
    match drop (← readJson inp) path with
    | .ok j =>
      IO.FS.writeFile out j.compress
      return 0
    | .error e =>
      IO.eprintln s!"{inp}: {e}"
      return 1
  | _ =>
    IO.eprintln "usage: dropfield IN OUT [FIELD], or dropfield --list IN"
    return 2
