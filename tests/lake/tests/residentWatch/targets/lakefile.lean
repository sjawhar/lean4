import Lake
open System Lake DSL

/-!
The targets package of `residentWatch`: the library `T` (modules `T.M` and `T.X`, which imports
`T.M`) and custom targets whose functions write `T.M`'s source or remove its `.olean` around their
fetches of its keys, or hold a build once `T.M` is built. Files outside the tree (`held.started`,
`go`) lie in the tree's parent, which no watch covers.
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
