module

/-!
LINUX-2856: shapes that `Tables.lean`'s case `carryShapes` reads with `carryTriggers`' scan, `check` standing for
`Lake.linkCarryCheck` and `beginLinkBuild` for `Lake.LinkRecord.beginLinkBuild`. Nothing runs them; each shape's
docstring gives the scan's verdict on it, which `carryShapes` checks.
-/

public section

namespace CarryShapes

def check (_ : String) : BaseIO Unit := pure ()

def beginLinkBuild : BaseIO Unit := pure ()

/-- Returns the check unrun: the argument of `pure` may run or not, so the check does not hold at the exit. -/
def falseGuard : IO (BaseIO Unit) :=
  pure (check "falseGuard")

/-- Writes after a call of `falseGuard`, which does not hold the check at its exit: the write is unguarded. -/
def caller (p : System.FilePath) : IO Unit := do
  let _ ← falseGuard
  IO.FS.writeFile p "x"

/-- Writes after `pure`, whose argument, the check, may run or not: the write is unguarded. -/
def pureWrapped (p : System.FilePath) : IO Unit := do
  let _ ← (pure (check "pureWrapped") : IO (BaseIO Unit))
  IO.FS.writeFile p "x"

/-- Runs `build` where the check does not hold: its local function, which drops its argument, may run or not. -/
def badRunner (build : IO Unit) : IO Unit := do
  let run (_ : BaseIO Unit) : IO Unit := build
  run (check "badRunner")

/--
Runs `build` where the check does not hold: `build` is the argument of a local function that checks before it runs its
argument, and both the function and its argument may run or not.
-/
def goodRunner (build : IO Unit) : IO Unit := do
  let run (act : IO Unit) : IO Unit := do
    check "goodRunner"
    act
  run build

/-- Writes through `badRunner`, which runs its build where the check does not hold: the write is unguarded. -/
def badCaller (p : System.FilePath) : IO Unit :=
  badRunner (IO.FS.writeFile p "x")

/-- Writes through `goodRunner`, which runs its build where the check does not hold: the write is unguarded. -/
def goodCaller (p : System.FilePath) : IO Unit :=
  goodRunner (IO.FS.writeFile p "x")

/-- Writes after `mapConst`, whose arguments, the check among them, may run or not: the write is unguarded. -/
def mapConstWriter (p : System.FilePath) : IO Unit := do
  let _ ← Functor.mapConst (check "mapConstWriter") (pure () : IO Unit)
  IO.FS.writeFile p "x"

/-- Writes after `<$>`, whose arguments, the check among them, may run or not: the write is unguarded. -/
def mapWriter (p : System.FilePath) : IO Unit := do
  let _ ← check <$> (pure "mapWriter" : IO String)
  IO.FS.writeFile p "x"

/-- Its handler, an argument of `tryCatch`, may run or not where the check does not hold: its write is unguarded. -/
def catchWriter (first : IO Unit) (p : System.FilePath) : IO Unit := do
  try
    first
    check "catchWriter"
  catch _ =>
    IO.FS.writeFile p "x"

/--
Its finalizer, an argument of `tryFinally`, may run or not where the check does not hold: its write is unguarded.
-/
def finallyWriter (first : IO Unit) (p : System.FilePath) : IO Unit := do
  try
    first
    check "finallyWriter"
  finally
    IO.FS.writeFile p "x"

/--
Writes after a `try … finally` whose body checks first, through a local function: the body may run or not, so its
check holds for nothing after it, and the write is unguarded.
-/
def finallyGuarded (first : IO Unit) (p : System.FilePath) : IO Unit := do
  let run (act : BaseIO Unit) : BaseIO Unit := act
  try
    run (check "finallyGuarded")
    first
  finally
    pure ()
  IO.FS.writeFile p "x"

/-- Writes after its local function runs the check: the function may run or not, so the write is unguarded. -/
def correctWriter (p : System.FilePath) : IO Unit := do
  let run (act : BaseIO Unit) : BaseIO Unit := act
  run (check "correctWriter")
  IO.FS.writeFile p "x"

/--
Writes after an identity lambda, applied where it is written, runs the check: the lambda may run or not, so the write is
unguarded.
-/
def lambdaWriter (p : System.FilePath) : IO Unit := do
  (fun (act : BaseIO Unit) => act) (check "lambdaWriter")
  IO.FS.writeFile p "x"

/-- Runs its action, as a Lake definition that takes one does. -/
def runIt (act : BaseIO Unit) : BaseIO Unit := act

/--
Writes after `runIt` runs the check: the check in an argument holds for nothing after the call, so the write is
unguarded.
-/
def runItWriter (p : System.FilePath) : IO Unit := do
  runIt (check "runItWriter")
  IO.FS.writeFile p "x"

/-- Writes after `beginLinkBuild`, after which the check does not hold: the write is unguarded. -/
def dropWriter (p : System.FilePath) : IO Unit := do
  check "dropWriter"
  beginLinkBuild
  IO.FS.writeFile p "x"

/-- Starts a build, as `Lake.Workspace.startBuild` does: the check, held where it is called, does not hold after it. -/
def startBuild : BaseIO Unit :=
  beginLinkBuild

/-- Writes after `startBuild`: the write is unguarded. -/
def dropCaller (p : System.FilePath) : IO Unit := do
  check "dropCaller"
  startBuild
  IO.FS.writeFile p "x"

/-- Calls itself, and reaches no `beginLinkBuild`: the check, held where it is called, holds after it. -/
partial def countDown (n : Nat) : BaseIO Unit :=
  if n == 0 then pure () else countDown (n - 1)

/-- Writes after `countDown`: the write waits on the check. -/
def recursiveCallee (p : System.FilePath) : IO Unit := do
  check "recursiveCallee"
  countDown 3
  IO.FS.writeFile p "x"

/-- Writes after `ReaderT.run` runs its action, written as a lambda, which checks: the write waits on the check. -/
def readerRunWriter (p : System.FilePath) : IO Unit := do
  (ReaderT.run (ρ := Nat) (m := BaseIO) (fun _ => check "readerRunWriter") 0 : BaseIO Unit)
  IO.FS.writeFile p "x"

unsafe def checkImpl : BaseIO Unit :=
  check "checkImpl"

/-- Read as its implementation, `checkImpl`, which holds the check at its exit. -/
@[implemented_by checkImpl] opaque checkedOpaque : BaseIO Unit

/-- Writes after `checkedOpaque`: the write waits on the check. -/
def implCheckWriter (p : System.FilePath) : IO Unit := do
  checkedOpaque
  IO.FS.writeFile p "x"

unsafe def writeImpl (p : System.FilePath) : IO Unit :=
  IO.FS.writeFile p "x"

/-- Read as its implementation, `writeImpl`, which writes before any check. -/
@[implemented_by writeImpl] opaque writtenOpaque (p : System.FilePath) : IO Unit

/--
Writes through `writtenOpaque`, read as `writeImpl`, which `carryShapes` takes as an `afterTrigger` definition: the
write is unguarded.
-/
def implWriter (p : System.FilePath) : IO Unit :=
  writtenOpaque p

/-- Implemented outside the scan, which reads a call of it as a change. -/
@[implemented_by IO.sleep] opaque outsideOpaque (ms : UInt32) : BaseIO Unit

/-- Calls `outsideOpaque`, a change before any check: the change is unguarded. -/
def outsideCaller : BaseIO Unit :=
  outsideOpaque 1

end CarryShapes
