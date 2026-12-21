/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Lean.DeprecatedModule
public import Lean.Compiler.ImportBookkeeping

/-!
The header's deprecation check's read of each import's deprecation entry, a read that the import itself makes
(`Lean.Compiler.ImportBookkeeping`). Apart from that module so that the emitters' imports do not reach
`Lean.DeprecatedModule`: that would move it in the order in which Lean discovers a module's imports, which decides the
order of imported extension entries.
-/

namespace Lean

/-- `Environment.getDeprecatedModuleByIdx?` for the header's deprecation check, a read that the import itself makes. -/
public def Environment.getDeprecatedModuleByIdxForImport? (tok : ImportBookkeepingToken) (env : Environment)
    (idx : ModuleIdx) : Option DeprecatedModuleEntry :=
  (ModuleEnvExtension.getStateByIdxForImport? tok deprecatedModuleExt env idx).join

end Lean
