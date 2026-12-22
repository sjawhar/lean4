module
import Lake
import all Lake.Build.UsageCutoff
import Lake.Load.Workspace

open Lake Lean System

/-! The paired Lake must read its compiler's real importer binding and refuse only the changed version. -/

public def main (args : List String) : IO UInt32 := do
  let [tree, good, wrong, missing] := args | throw (IO.userError "need workspace, valid, mismatched, and missing arms")
  let (elan?, lean?, lake?) ← findInstall?
  let some lean := lean? | throw (IO.userError "Lean installation not found")
  let lake := lake?.getD (LakeInstall.ofLean lean)
  let lakeEnv ← Env.compute lake lean elan? |>.toIO IO.userError
  let some ws ← (loadWorkspace {lakeEnv, wsDir := FilePath.mk tree, updateToolchain := false}).toBaseIO
    | throw (IO.userError "could not load fixture")
  ws.runBuild (withRegisterJob "paired usebind reader" <| Job.async do
    unless usekeyVersion == 28 do error s!"paired reader does not implement expected v28: {usekeyVersion}"
    let check (name : String) (file : FilePath) (want : Bool) : JobM Unit := do
      let arts : ImportArtifacts := .ofArrays #[#[file]]
      let (got, _) ← readImportSidecarsStamped? arts file
      unless got.isSome == want do error s!"{name}: expected accepted={want}, got {got.isSome}"
      if let some (bound, view) := got then
        let expected := ModuleUsage.fileDigestOfBytes (← IO.FS.readBinFile file)
        unless bound.size == 1 && bound[0]? == some (file, expected) do
          error "native importer binding does not name the compiler-produced .olean"
        let .ok _ ← view.full? | error "native importer could not load the bound view"
      IO.println s!"v28 reader arm={name} accepted={got.isSome}"
    check "paired" (FilePath.mk good) true
    check "version-only" (FilePath.mk wrong) false
    check "missing" (FilePath.mk missing) false
    pure ()) {verbosity := .verbose}
  return 0
