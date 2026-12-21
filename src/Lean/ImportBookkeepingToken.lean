/-
Copyright (c) 2026 Theorem Labs. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
-/
module

prelude
public import Init.Core

public section

namespace Lean

/--
The capability to record a read as one that an import itself made, which `lake usage-imports` does not count as a need
of the compile's own code (`Lean.Compiler.ImportBookkeeping`). Its constructor and its one value are private, so only
code that `import all`s this module holds one: the header's deprecation check and the C and LLVM emitters' per-import
initializer calls (the Lake test `importBookkeepingCensus` lists them).

Keep this module free of compiled code and of other imports: its holders `import all` it, and an `import all` of a module
with compiled code lets the importer reuse that module's private specializations, which changes the importer's code.
-/
structure ImportBookkeepingToken where
  private mk ::

/-- The one token (`ImportBookkeepingToken`). -/
private def importBookkeepingToken : ImportBookkeepingToken := ⟨⟩

end Lean
