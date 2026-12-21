import Lake.Build.ModuleReads
import Lean.Util.ReadRecord
/-!
A compile's read record names the toolchain it ran from (`sysroot`, `libDir`), whose files the key holds by the
toolchain's identity. They count as the toolchain only if their real paths are those of the toolchain Lake runs
(`Lake.ReadInputs.ranFrom`): a record that claims another toolchain gives no key for what the compile observed under it
(LINUX-2693). The record leaves out the observations under its toolchain that the toolchain's identity determines
(`Lean.ReadRecord.keyedByToolchain`), so a record that claims another toolchain gives no key also when it holds nothing
under it: the check is the record's, not an observation's.
-/
open Lake System Lean

def check (ok : Bool) (what : String) : IO Unit :=
  unless ok do throw <| IO.userError s!"failed: {what}"

/-- The verdict on a record whose toolchain is `sysroot` and whose observations are the loads of `obs`. -/
def verdict (dir : FilePath) (sysroot : String) (obs : Array String) (ranFrom : Array String) : IO ModuleReads := do
  let file := dir / "reads.json"
  IO.FS.writeFile file <| Json.compress <| Json.mkObj [("version", toJson Lean.ReadRecord.version), ("cwd", toJson dir.toString),
    ("sysroot", toJson sysroot), ("libDir", toJson s!"{sysroot}/lib/lean"),
    ("reads", toJson (obs.map fun o => #[o, "mmap", "h", "file", "", "", "", ""]))]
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
  let r ← verdict dir real #[s!"{real}/lib/lean/Init.olean"] ranFrom
  check r.known "a record of the toolchain Lake runs: its observation under it is keyed"
  let r ← verdict dir real #[] ranFrom
  check r.known "a record of the toolchain Lake runs that holds nothing: keyed"
  let r ← verdict dir other #[s!"{other}/lib/lean/Init.olean"] ranFrom
  check (!r.known) "a record that claims another toolchain: no key"
  check (r.first? == some (s!"{other}/lib/lean/Init.olean", "mmap")) "the verdict names the observation"
  let r ← verdict dir other #[] ranFrom
  check (!r.known) "a record that claims another toolchain and holds nothing under it: no key"
  check (r.first? == some (other, "toolchain")) "the verdict names the toolchain the record claims"
  IO.println "ok"
