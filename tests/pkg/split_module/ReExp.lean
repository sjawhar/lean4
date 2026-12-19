module

public import SplitMod.Codegen
import all SplitMod.Codegen

/-! A re-exporter of a split module whose library generates code during elaboration
(`compiler.postponeCompile = false`): `import all` gives it the IR of `SplitMod.Codegen`, but its
plain importers reach `SplitMod.Codegen` through the `public import`, at its `.olean`, which holds
no code generation data. -/

public def reExpTag : Nat := 7
