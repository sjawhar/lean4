module
import Lake

/-! # A `needs` target that writes a split module of its library

The library `Gen` needs `genOut`, which writes the split module `Gen.Out` (`Gen/Out.lean` and
`Gen/Out.private.lean`) after a delay. `Main`, a module of another library, imports `Gen.Out`
plainly, so it needs only its `.olean`: Lake must decide that `Gen.Out` is split only after `genOut`
has finished. The private file waits, for up to 60 s, for the marker `SPLIT_MARKER` that `Main`
writes while it elaborates. With `GEN_PRIVATE_FAILS` set, the private file has an error.
-/
open Lake DSL

package test

target genOut pkg : Unit := Job.async (prio := .dedicated) do
  IO.sleep 1000
  let marker := (← IO.getEnv "SPLIT_MARKER").getD "main.marker"
  IO.FS.writeFile (pkg.dir / "Gen" / "Out.lean")
    "module\n\npublic def genValue : Nat\n\npublic theorem waited : True\n"
  let bad := if (← IO.getEnv "GEN_PRIVATE_FAILS").isSome then
    "\ntheorem bad : genValue = 3 := rfl\n" else ""
  IO.FS.writeFile (pkg.dir / "Gen" / "Out.private.lean") <| String.intercalate "\n" [
    "module", "",
    "def genValue := 2", "",
    "-- `Main` writes the marker while it elaborates",
    "#eval show IO Unit from do",
    "  for _ in List.range 600 do",
    s!"    if ← (System.FilePath.mk {marker.quote}).pathExists then return",
    "    IO.sleep 100",
    "  throw <| IO.userError \"Main did not elaborate while the private file of Gen.Out did\"",
    "",
    "theorem waited := trivial", ""] ++ bad

lean_lib Gen where
  globs := #[.submodules `Gen]
  needs := #[`@/genOut]

lean_lib Main
