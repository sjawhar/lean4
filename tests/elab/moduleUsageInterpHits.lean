import Lean
/-!
The IR interpreter records every declaration it resolves as used (`record_used` in `src/library/ir_interpreter.cpp`), a
hit in its caches too. This process runs the frontend twice on the same module: first without an `.olean` to write, so
usage recording stays off while the interpreter resolves `helper` and caches it process-wide; then with an `.olean` and
a `.usage`, which switches recording on, so that the interpreter finds `helper` in its cache. The second run's records
must hold `helper`: no term of that run names it (`#eval` names only `outer`), so only the interpreter reaches it.
`InterpProducer` is compiled with `--usage` (`.init.sh`), so the `.usage` has a `used` row for it.
-/
open Lean Elab

namespace ModuleUsageInterpHits

def input : String := "import InterpProducer\n#eval outer 1\n"

/-- The names of the `used` row of `module` in the `.usage` at `path`, sorted. -/
def usedRow (path : System.FilePath) (module : String) : IO (List String) := do
  let j ← IO.ofExcept <| Json.parse (← IO.FS.readFile path)
  let rows ← IO.ofExcept <| (← IO.ofExcept <| j.getObjVal? "used").getArr?
  for row in rows do
    let row : Array Json ← IO.ofExcept row.getArr?
    if row[0]? == some (Json.arr #[Json.str module]) then
      let consts : Array Json ← IO.ofExcept (row[1]?.getD Json.null).getArr?
      let names ← consts.mapM fun (c : Json) => do
        let c : Array Json ← IO.ofExcept c.getArr?
        return (c[0]?.getD Json.null).compress
      return (names.qsort (· < ·)).toList
  return []

unsafe def runTwice : IO Unit := IO.FS.withTempDir fun dir => do
  enableInitializersExecution
  let _ ← runFrontend input {} "InterpHits.lean" `InterpHits
  IO.println s!"first run: recording {← usageRecordingEnabled}, helper used {(← usedNames).contains `helper}"
  enableInitializersExecution
  let _ ← runFrontend input {} "InterpHits.lean" `InterpHits (oleanFileName? := some (dir / "InterpHits.olean"))
    (usageFileName? := some (dir / "InterpHits.usage"))
  IO.println s!"second run: recording {← usageRecordingEnabled}, helper used {(← usedNames).contains `helper}"
  IO.println s!"second run's used row of InterpProducer: {← usedRow (dir / "InterpHits.usage") "InterpProducer"}"

#eval runTwice

end ModuleUsageInterpHits
