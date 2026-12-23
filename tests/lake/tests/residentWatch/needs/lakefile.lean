import Lake
open System Lake DSL

/-!
The generator package of `residentWatch`. The library `Gen` needs the target `generate`, which writes
its module `Gen.G` from `gen.txt`: the first line names its imports (separated by spaces), the second
its value. `X` and `X2` import `Gen.G`, and `X` is the root of the executable `app`. `Y` and `Q` are
plain libraries and `YP` a precompiled one; `Z` needs `nz`, which warns; `S` (modules `S.G1` and
`S.G2`) needs `sn`, which reads `sn.txt`; `H` needs `readH`, which reads the header of its module `H`;
`CP` needs `cpMark`, which reads `cp.txt`, generates CP's source (adding `import Y` for `two`), and
appends a line to `cp.marker` in the tree's parent. `countProbe` fetches only CP's source, header and imports.
-/

package needs

target generate pkg : Unit := do
  (← inputTextFile (pkg.dir / "gen.txt")).mapM fun path => do
    let lines := (← IO.FS.readFile path).splitOn "\n"
    let imports := (lines.getD 0 "").splitOn " " |>.filter (· != "")
    let text := String.join (imports.map fun i => s!"import {i}\n") ++ s!"def gValue : Nat := {lines.getD 1 "0"}\n"
    let file := pkg.dir / "Gen" / "G.lean"
    let old ← if ← file.pathExists then IO.FS.readFile file else pure ""
    unless old == text do
      IO.FS.createDirAll (pkg.dir / "Gen")
      IO.FS.writeFile file text

lean_lib Gen where
  globs := #[.submodules `Gen]
  needs := #[`@/generate]

lean_lib X
lean_lib X2
lean_lib Y
lean_lib Q

lean_lib YP where
  precompileModules := true

target nz : Unit := Job.async do
  logWarning "needs: the target nz"

lean_lib Z where
  needs := #[`@/nz]

target sn pkg : Unit := do
  return (← inputTextFile (pkg.dir / "sn.txt")).map fun _ => ()

lean_lib S where
  globs := #[.submodules `S]
  needs := #[`@/sn]

target readH : Unit := do
  let some mod ← findModule? `H | error "residentWatch: no module H"
  return (← mod.header.fetch).map fun _ => ()

lean_lib H where
  needs := #[`@/readH]

target cpMark pkg : Unit := do
  (← inputTextFile (pkg.dir / "cp.txt")).mapM fun input => do
    IO.FS.withFile (pkg.dir / ".." / "cp.marker") .append (·.putStrLn "cpMark")
    let changed := (← IO.FS.readFile input).trimAscii.copy == "two"
    let text := if changed then "import Y\n/-! Generated count-probe source. -/\ndef cp : Nat := y + 1\n"
      else "/-! Generated count-probe source. -/\ndef cp : Nat := 1\n"
    let dest := pkg.dir / "CP.lean"
    unless (← IO.FS.readFile dest) == text do IO.FS.writeFile dest text

lean_lib CP where
  needs := #[`@/cpMark]

-- residentReuse's `countProbe`: fetches `CP`'s `lean`, `header` and `imports` alone, and no `extraDep`.
target countProbe : Unit := do
  let some mod ← findModule? `CP | error "residentWatch: no module CP"
  let source ← mod.lean.fetch
  let header ← mod.header.fetch
  let imports ← mod.imports.fetch
  return (source.mix header).mix imports

lean_exe app where
  root := `X

input_file sourceFile where
  path := "cp.txt"
  text := true

input_dir sourceDir where
  path := "S"
