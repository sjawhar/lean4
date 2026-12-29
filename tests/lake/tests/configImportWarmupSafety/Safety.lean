import Lake
import Lake.Load.Lean.EarlyReads
import Lake.Load.Package
import Lake.Util.Log

/-! The native observer blocks real reads so loader cancellation cannot depend on storage timing. -/

open Lake System

@[extern "safety_probe_enter"]
opaque probeEnter (priority : @& Nat) : BaseIO Unit
@[extern "safety_probe_barrier"]
opaque probeBarrier : BaseIO UInt32
@[extern "safety_probe_release"]
opaque probeRelease : BaseIO Unit
@[extern "safety_probe_return"]
opaque probeReturn : BaseIO Unit
@[extern "safety_probe_joined"]
opaque probeJoined : BaseIO Unit

private def ensure (condition : Bool) (message : String) : IO Unit := do
  unless condition do throw <| IO.userError message

private def runLoad (cfg : LoadConfig) : BaseIO (Option Package × Log × Bool) := do
  probeEnter Task.Priority.dedicated
  let (pkg?, log) ← (loadPackage cfg).run? {}
  let canceled ← IO.checkCanceled
  probeReturn
  return (pkg?, log, canceled)

@[extern "safety_probe_direct_enter"]
opaque probeDirectEnter (source olean : @& String) : BaseIO Unit
@[extern "safety_probe_direct_return"]
opaque probeDirectReturn : BaseIO Unit

/-- The importer would wait for two of the module's parts, so this calls the early reads alone. -/
private def readDirect (sysroot : FilePath) : IO Unit := do
  Lean.initSearchPath sysroot
  let root ← IO.currentDir
  let source := root / "fixtures" / "SafeSpecial.lean"
  let olean := root / "artifacts" / "SafeSpecial.olean"
  ensure ((← Lean.findLean (← Lean.getSrcSearchPath) `SafeSpecial) == source)
    "the source search path does not find the fixture"
  ensure ((← (← Lean.searchPathRef.get).findWithExt "olean" `SafeSpecial) == some olean)
    "the artifact search path does not find the fixture"
  probeDirectEnter source.toString olean.toString
  Lake.readImportsEarly #[{module := `SafeSpecial}]
  probeDirectReturn

def main (args : List String) : IO UInt32 := do
  let [mode, sysroot, project] := args
    | throw <| IO.userError "usage: Safety normal|cancel|direct SYSROOT PROJECT"
  if mode == "direct" then
    readDirect (FilePath.mk sysroot)
    return 0
  ensure (mode == "normal" || mode == "cancel") "mode must be normal, cancel or direct"
  let lean : LeanInstall := {sysroot := FilePath.mk sysroot, githash := Lean.githash}
  let lake := LakeInstall.ofLean lean
  let lakeEnv ← (Lake.Env.compute lake lean none).toIO IO.userError
  let cfg : LoadConfig := {
    lakeEnv
    wsDir := ← IO.FS.realPath project
    reconfigure := true
  }
  let task ← BaseIO.asTask (runLoad cfg) (prio := .dedicated)
  let barrier ← probeBarrier
  if mode == "cancel" && barrier == 1 then
    IO.cancel task
  probeRelease
  let (pkg?, log, canceled) ← IO.wait task
  let taskState ← IO.getTaskState task
  probeJoined
  IO.println s!"loader-task: {taskState}"
  IO.println s!"cancellation-flag: {canceled}"
  IO.print log.toString
  ensure (barrier == 1) "no eight-read advisory barrier before authoritative import"
  ensure (taskState == .finished) "loader task was not joined"
  if mode == "cancel" then
    ensure canceled "loader task did not observe its cancellation request"
    ensure pkg?.isNone "canceled loader returned a package"
    let expected := toString (IO.Error.interrupted "" 0 "configuration import canceled")
    ensure (log.any fun entry => entry.level == .error && entry.message == expected)
      "loader did not propagate the interrupted configuration-import error"
    IO.println "canceled-load: interrupted"
  else
    ensure (!canceled) "uncanceled loader had its cancellation flag set"
    let some pkg := pkg?
      | throw <| IO.userError "uncanceled loader failed"
    ensure (!(log.any fun entry => entry.level == .error)) "uncanceled loader logged an error"
    ensure (pkg.moreLeanArgs == #["153:sidecar:leaf"])
      "loaded package did not evaluate the authoritative fixture constants"
    IO.println "normal-load: 153:sidecar:leaf"
  return 0
