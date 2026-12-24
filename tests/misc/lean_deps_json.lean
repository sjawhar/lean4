module

import Lean

/-!
Regression test for #16307: `--deps-json` must agree with the full header parser on where keywords end.
-/

open Lean

private def inputs : Array String := #[
  "import allValues",
  "import all.Values",
  "module\nimport all Values",
  "import alloy.Hidden",
  "module\nimport alloy.Hidden",
  "module\nimport metadata.X",
  "module\npublic import publicity.X",
  "module",
  "modulex",
  "/- lead -/module.x",
  "-- lead\nmodule.«x»",
  " module'",
  "/- lead -/module!",
  "\nmodule?",
  "-- lead\nmodule1",
  " module₁",
  "\nmoduleα",
  "/- lead -/module_",
  " moduleA",
  "module.",
  "module»",
  "module«x»",
  "import all«X»",
  "module\nimport all«X»",
  "preludex",
  "module\npublicimport Foo",
  "module\nmetaimport Foo",
  "import Cmd\nimportish"
]

public def main : IO Unit := IO.FS.withTempDir fun dir => do
  let files ← inputs.mapIdxM fun i text => do
    let file := dir / s!"Input{i}.lean"
    IO.FS.writeFile file text
    pure file.toString
  let output ← IO.Process.output {
    cmd := (← IO.appPath).toString
    args := #["--deps-json"] ++ files
  }
  unless output.exitCode == 0 do
    throw <| IO.userError s!"--deps-json exited with {output.exitCode}: {output.stderr}"
  let response ← IO.ofExcept (Json.parse output.stdout)
  let rows ← IO.ofExcept (response.getObjValAs? (Array Json) "imports")
  unless rows.size == inputs.size do
    throw <| IO.userError s!"expected {inputs.size} results, got {rows.size}"
  let mut mismatches := 0
  for (text, row) in inputs.zip rows do
    let (stx, _, messages) ← Parser.parseHeader (Parser.mkInputContext text "<test>")
    let expected := if messages.hasErrors then none else some (toJson (Elab.HeaderSyntax.toModuleHeader stx))
    let errors ← IO.ofExcept (row.getObjValAs? (Array String) "errors")
    let actual ← if errors.isEmpty then some <$> IO.ofExcept (row.getObjVal? "result") else pure none
    if actual != expected then
      IO.eprintln s!"{repr text}: expected {expected.map Json.compress |>.getD "a header error"}, got {row.compress}"
      mismatches := mismatches + 1
  unless mismatches == 0 do
    throw <| IO.userError s!"{mismatches} of {inputs.size} headers differ from the full parser"
  IO.println s!"--deps-json matched the full parser on {inputs.size} headers"
