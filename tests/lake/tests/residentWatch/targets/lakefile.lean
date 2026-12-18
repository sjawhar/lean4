import Lake
open System Lake DSL

/-!
The targets package of `residentWatch`: the library `T` (modules `T.M`, `T.X`, which imports
`T.M`, and `T.Y`, which imports neither) and custom targets whose functions write `T.M`'s source or
remove its `.olean` around their fetches of its keys, or hold a build once `T.M` is built. Files
outside the tree (`held.started`, `go`) lie in the tree's parent, which no watch covers.
-/

package targets

@[default_target]
lean_lib T where
  globs := #[.andSubmodules `T]

/-- The source of `T.M` that `writeM` and `writeAfterX` write. -/
def newM : String := "def m : Nat := 2\n"

def needModule (name : Lean.Name) : FetchM Module := do
  let some mod ← findModule? name | error s!"residentWatch: no module {name}"
  return mod

/-- `targetWritesSource`: writes a new source of `T.M`, then fetches `+T.M:olean`. -/
target writeM pkg : Unit := do
  IO.FS.writeFile (pkg.dir / "T" / "M.lean") newM
  return (← (← needModule `T.M).olean.fetch).map fun _ => ()

/-- `targetWritesAfterReach`: fetches and waits for `+T.X:olean`, which reaches `T.M`, writes `T.M`'s source, then
fetches `+T.M:olean`, which is the job that `T.X`'s fetch made. -/
target writeAfterX pkg : Unit := do
  let x ← (← needModule `T.X).olean.fetch
  discard <| x.wait?
  IO.FS.writeFile (pkg.dir / "T" / "M.lean") newM
  return (← (← needModule `T.M).olean.fetch).map fun _ => ()

/-- `targetPartialReach`: fetches and waits for `+T.M:header`, removes `T.M`'s `.olean`, then fetches and waits for
`+T.M:olean`. -/
target removeOlean : Unit := do
  let m ← needModule `T.M
  discard <| (← m.header.fetch).wait?
  IO.FS.removeFile m.oleanFile
  let olean ← m.olean.fetch
  discard <| olean.wait?
  return olean.map fun _ => ()

/-- `editDuringBuild`: once `+T.M:olean` is built, writes `held.started` and waits (at most 120 s) for `go`. -/
target hold pkg : Unit := do
  (← (← needModule `T.M).olean.fetch).mapM (prio := .dedicated) fun _ => do
    IO.FS.writeFile (pkg.dir / ".." / "held.started") ""
    for _ in [0:1200] do
      if ← (pkg.dir / ".." / "go").pathExists then return
      IO.sleep 100
    error "residentWatch: go did not appear within 120 s"

/-- Writes `T.M`'s source again with the same text: an event that names `T.M`, drained at the next hit of a kept key
that the build has not reached. -/
def rewriteM (pkg : Package) : IO Unit := do
  let src := pkg.dir / "T" / "M.lean"
  IO.FS.writeFile src (← IO.FS.readFile src)

/-- `drainRecreated`: the hit on `+T.M:olean` drains an event that names `T.M`, which takes `T.M`'s kept keys out of
the store; the build then creates them again. -/
def drainOnce (pkg : Package) : FetchM Unit := do
  rewriteM pkg
  discard <| (← (← needModule `T.M).olean.fetch).wait?

/-- `drainRecreated`'s reference: one drain. -/
target redrainOnce pkg : Unit := do
  drainOnce pkg
  return .nil

/-- `drainRecreated`: one drain, then a second event that names `T.M`, drained at the hit on `+T.Y:olean`, before
`+T.M:elabArts` is fetched again: a key that the first drain's build created and that no walk of that build reaches. -/
target redrain pkg : Unit := do
  drainOnce pkg
  rewriteM pkg
  discard <| (← (← needModule `T.Y).olean.fetch).wait?
  return (← (← needModule `T.M).elabArts.fetch).map fun _ => ()

/-- `drainRecreatedFallback`: one drain, then a symbolic link made under `T`, an event that the watch cannot place, so
the drain at the hit on `+T.Y:olean` is a fallback, which takes every kept key that the build has not reached out of the
store, before `+T.M:elabArts` is fetched again. -/
target redrainFallback pkg : Unit := do
  drainOnce pkg
  discard <| IO.Process.run {cmd := "ln", args := #["-s", "M.lean", (pkg.dir / "T" / "stray").toString]}
  discard <| (← (← needModule `T.Y).olean.fetch).wait?
  return (← (← needModule `T.M).elabArts.fetch).map fun _ => ()

/-- `drainKeepsAbove`: writes `T.M`'s source again, then fetches `+T.Y:olean`, which imports neither `T.M` nor `T.X`:
the drain at that hit reads the write's event before the build reaches `T.M` or `T.X`. -/
target rewriteMThenY pkg : Unit := do
  rewriteM pkg
  return (← (← needModule `T.Y).olean.fetch).map fun _ => ()
