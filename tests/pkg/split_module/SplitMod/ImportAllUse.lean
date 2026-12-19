module

import all SplitMod.CodegenUse

/-! An `import all` of `SplitMod.CodegenUse`, which publicly imports the split module
`SplitMod.Codegen`: `import all` loads the IR of `SplitMod.CodegenUse`, but of `SplitMod.Codegen`
only the `.olean`, which holds no code generation data, so this module must postpone its code
generation. -/

public def useReExport (xs : List Nat) : List Nat := revAll xs
