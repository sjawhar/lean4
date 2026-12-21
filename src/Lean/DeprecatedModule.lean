/-
Copyright (c) 2026 Lean FRO, LLC. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Wojciech Różowski
-/
module

prelude
public import Lean.Compiler.ModPkgExt
import all Lean.Compiler.ModPkgExt  -- for the private reader of the reads an import itself makes

public section

namespace Lean

structure DeprecatedModuleEntry where
  message? : Option String := none
  since? : Option String := none
  deriving Inhabited

register_builtin_option linter.deprecated.module : Bool := {
  defValue := true
  descr := "if true, generate warnings when importing deprecated modules"
}

-- Pure at import: its `mkInitial` is `pure none`.
builtin_initialize deprecatedModuleExt : ModuleEnvExtension <| Option DeprecatedModuleEntry ←
  registerModuleEnvExtension (pure none) (usagePolicy := { stateImports := false, pureImport := some true })

namespace Environment

def getDeprecatedModuleByIdx? (env : Environment) (idx : ModuleIdx) : Option DeprecatedModuleEntry :=
  deprecatedModuleExt.getStateByIdx? env idx |>.join

/-- `getDeprecatedModuleByIdx?` for the header's deprecation check, a read that the import itself makes
(`ModuleEnvExtension.getStateByIdxForImport?`). Private: the header check `import all`s this file
(the Lake test `importBookkeepingCensus`). -/
private def getDeprecatedModuleByIdxForImport? (env : Environment) (idx : ModuleIdx) :
    Option DeprecatedModuleEntry :=
  (ModuleEnvExtension.getStateByIdxForImport? deprecatedModuleExt env idx).join

def setDeprecatedModule (entry : Option DeprecatedModuleEntry) (env : Environment) : Environment :=
  deprecatedModuleExt.setState env entry

end Environment

def formatDeprecatedModuleWarning (env : Environment) (idx : ModuleIdx) (modName : Name)
    (entry : DeprecatedModuleEntry) : String :=
  let msg := entry.message?.getD ""
  let replacements := env.header.moduleData[idx.toNat]!.imports.filter fun imp =>
    imp.module != `Init
  let lines := replacements.foldl (init := "") fun acc imp =>
    acc ++ s!"import {imp.module}\n"
  s!"{msg}\n\
    '{modName}' has been deprecated: please replace this import by\n\n\
    {lines}"

end Lean
