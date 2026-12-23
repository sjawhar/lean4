import Lean

/-!
The typed listing of the watch's walk: Lake's binding `Lake.Resident.readDirTyped`, which reads a
directory's entries with the `d_type` of each that `getdents64` gives (`DT_UNKNOWN` 0, `DT_FIFO` 1,
`DT_CHR` 2, `DT_DIR` 4, `DT_BLK` 6, `DT_REG` 8, `DT_LNK` 10, `DT_SOCK` 12), less `.` and `..`, with
`errno` (0 where the listing succeeded).

`lean --load-dynlib=<Lake's shared library> --run Listing.lean <dir>`, in `lake env`, prints
`errno <errno>`, then `entry <d_type> <name>` for each entry, which the case `listingTypes` compares
with an `lstat` of each entry. The binding is C text inside an `@[extern c inline]` declaration,
which gives the interpreter no IR to run, so its compiled code comes from Lake's shared library. It
is looked up by name, so that this script still elaborates against a Lake that lacks it.
-/

open Lean

namespace Listing

def binding : Name := `Lake.Resident.readDirTyped

unsafe def evalUnsafe (α : Type) (env : Environment) (name : Name) : IO α :=
  IO.ofExcept <| env.evalConst α {} name (checkMeta := false)

@[implemented_by evalUnsafe]
opaque evalIn (α : Type) (env : Environment) (name : Name) : IO α

/-- `e` less its annotations (a borrowed parameter's `@&` is one). -/
partial def bare : Expr → Expr
  | .mdata _ e => bare e
  | .forallE n t b bi => .forallE n (bare t) (bare b) bi
  | .app f a => .app (bare f) (bare a)
  | e => e

def prod (a b : Expr) : Expr := mkApp2 (mkConst ``Prod [.zero, .zero]) a b

/-- `BaseIO (UInt32 × Array (String × UInt8))`. -/
def resultTy : Expr :=
  mkApp (mkConst ``BaseIO)
    (prod (mkConst ``UInt32) (mkApp (mkConst ``Array [.zero]) (prod (mkConst ``String) (mkConst ``UInt8))))

/-- Whether `ty` is the binding's type, `(dir : @& String) → BaseIO (UInt32 × Array (String × UInt8))`. -/
def isBindingTy (ty : Expr) : Bool :=
  match bare ty with
  | .forallE _ d b _ => d == mkConst ``String && b == resultTy
  | _ => false

end Listing

open Listing in
def main (args : List String) : IO UInt32 := do
  let [dir] := args
    | throw <| IO.userError "usage: lean --load-dynlib=<Lake's shared library> --run Listing.lean <dir>"
  let env ← importModules #[{ module := `Lake.CLI.Resident.Watch }] {}
  let some info := env.find? binding | do
    IO.println s!"FAIL: listingTypes: {binding} is missing"
    return 1
  unless isBindingTy info.type do
    IO.println s!"FAIL: listingTypes: {binding} has the type {info.type}, not (dir : @& String) → {resultTy}"
    return 1
  let readDirTyped ← evalIn (String → BaseIO (UInt32 × Array (String × UInt8))) env binding
  let (errno, entries) ← readDirTyped dir
  IO.println s!"errno {errno}"
  for (name, type) in entries do
    IO.println s!"entry {type} {name}"
  return 0
