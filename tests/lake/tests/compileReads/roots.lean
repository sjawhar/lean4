import Lake.Build.ModuleReads
import Lean.Util.ReadRecord
/-!
A compile's read record names the toolchain it ran from (`sysroot`, `libDir`), whose files the key holds by the
toolchain's identity. They count as the toolchain only if their real paths are those of the toolchain Lake runs
(`Lake.ReadInputs.ranFrom`): a record that claims another toolchain gives no key for what the compile observed under it
(LINUX-2693). The record leaves out the observations under its toolchain that the toolchain's identity determines
(`Lean.ReadRecord.keyedByToolchain`) and names the directories it left them out under (`filtered`), so a record that
left out observations under a directory that is not the toolchain Lake runs gives no key also when it holds nothing
under it: the check is the record's, not an observation's. A record that names no `filtered` is taken to have left out
observations under both its directories. A wrapped `lean` (a toolchain of links whose `bin/lean` is a script running
the real one) runs from a `sysroot` Lake does not run, but a `libDir` it does: a record that left out observations
under the `libDir` only keeps its key.
-/
open Lake System Lean

def check (ok : Bool) (what : String) : IO Unit :=
  unless ok do throw <| IO.userError s!"failed: {what}"

/-- The verdict on a record whose toolchain is `sysroot`, whose observations are the loads of `obs`, and which left out
observations under the directories `filtered?` names (none: the field is absent). -/
def verdict (dir : FilePath) (sysroot : String) (obs : Array String) (ranFrom : Array String)
    (filtered? : Option (Array String) := none) : IO ModuleReads := do
  let file := dir / "reads.json"
  IO.FS.writeFile file <| Json.compress <| Json.mkObj <|
    [("version", toJson Lean.ReadRecord.version), ("cwd", toJson dir.toString),
     ("sysroot", toJson sysroot), ("libDir", toJson s!"{sysroot}/lib/lean"),
     ("reads", toJson (obs.map fun o => #[o, "mmap", "h", "file", "", "", "", ""]))] ++
    (filtered?.map fun f => [("filtered", toJson f)]).getD []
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
  -- The record says what it left out under which of its directories
  let r ← verdict dir other #[] ranFrom (filtered? := some #[])
  check r.known "a record of another toolchain that left nothing out and holds nothing under it: keyed"
  let r ← verdict dir other #[] ranFrom (filtered? := some #["libDir"])
  check (!r.known) "a record that left out observations under another toolchain's libDir: no key"
  check (r.first? == some (s!"{other}/lib/lean", "toolchain")) "the verdict names the directory"
  -- A wrapped lean: Lake runs a toolchain of links (its own `bin/lean`), so of the real toolchain's directories only
  -- the library directory is one it runs
  let wrapped := #[(← IO.FS.realPath (sysroot / "lib" / "lean")).toString]
  let r ← verdict dir real #[] wrapped (filtered? := some #["libDir"])
  check r.known "a wrapped lean's record that left out observations under the libDir only: keyed"
  let r ← verdict dir real #[s!"{real}/lib/lean/Init.olean"] wrapped (filtered? := some #["libDir"])
  check r.known "a wrapped lean's record with a load under the libDir: keyed"
  let r ← verdict dir real #[] wrapped (filtered? := some #["sysroot", "libDir"])
  check (!r.known) "a wrapped lean's record that left out observations under the sysroot: no key"
  check (r.first? == some (real, "toolchain")) "the verdict names the sysroot"
  -- The header's loads of the handed import artifacts are left out only on the build service (`lean --reads-handed`):
  -- a local record that says it left them out has no key, since Lake checks each against the object it hashed
  let r ← verdict dir real #[] ranFrom (filtered? := some #["handed"])
  check (!r.known) "a local record that left out the handed loads: no key"
  check (r.first? == some ("handed", "filtered")) "the verdict names what the record left out"
  IO.println "ok"
