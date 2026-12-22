import Lake.Build.ModuleReads
import Lean.Util.ReadRecord
/-!
A compile's read record names the toolchain it ran from (`sysroot`, `libDir`), whose files the key holds by the
toolchain's identity. They count as the toolchain only if their real paths are those of the toolchain Lake runs
(`Lake.ReadInputs.ranFrom`): a record that claims another toolchain gives no key for what the compile observed under it
(LINUX-2693).
-/
open Lake System Lean

def check (ok : Bool) (what : String) : IO Unit :=
  unless ok do throw <| IO.userError s!"failed: {what}"

/-- The verdict on a record whose toolchain is `sysroot` and whose one observation is the load of `obs`. -/
def verdict (dir : FilePath) (sysroot obs : String) (ranFrom : Array String) : IO ModuleReads := do
  let file := dir / "reads.json"
  IO.FS.writeFile file <| Json.compress <| Json.mkObj [("version", toJson Lean.ReadRecord.version),
    ("cwd", toJson dir.toString), ("sysroot", toJson sysroot), ("libDir", toJson s!"{sysroot}/lib/lean"),
    ("reads", toJson #[#[obs, "mmap", "h", "file", "", "", "", ""]])]
  let v ← ModuleReads.ofLeanRecord file
    {stage := some (dir / "stage").toString, stageId := some ("", ""), cutoff := false, ranFrom}
  return v.reads

#eval show IO Unit from do
  -- The toolchain this `lean` runs from, by its real paths, as Lake passes them
  let some sysroot := (← IO.appPath).parent.bind (·.parent) | throw <| IO.userError "no sysroot"
  let real := (← IO.FS.realPath sysroot).toString
  let ranFrom := #[real, (← IO.FS.realPath (sysroot / "lib" / "lean")).toString]
  let dir := (← IO.currentDir) / "roots"
  IO.FS.createDirAll (dir / "other" / "lib" / "lean")
  let other := (← IO.FS.realPath (dir / "other")).toString
  let r ← verdict dir real s!"{real}/lib/lean/Init.olean" ranFrom
  check r.known "a record of the toolchain Lake runs: its observation under it is keyed"
  let r ← verdict dir other s!"{other}/lib/lean/Init.olean" ranFrom
  check (!r.known) "a record that claims another toolchain: no key"
  check (r.first? == some (s!"{other}/lib/lean/Init.olean", "mmap")) "the verdict names the observation"
  IO.println "ok"
