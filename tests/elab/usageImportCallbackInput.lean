import Lean
/-! The arrays an import callback gets (`PersistentEnvExtension.importCallbackInput`, LINUX-2693 F2): a toolchain
registration whose callback is not declared pure gets the non-empty per-module arrays alone, in import order, which is
what the extension's `whole` answers for; every other registration gets one array per closure module. Every extension
of this process is the toolchain's, so the impure ones are those whose policy is not `pureImport := some true`. -/
open Lean

unsafe def entry (n : Nat) : EnvExtensionEntry := unsafeCast n

#eval show IO Unit from do
  let ess : Array (Array EnvExtensionEntry) := unsafe #[#[], #[entry 1], #[], #[entry 2, entry 3], #[]]
  let nonEmpty := ess.filter (!·.isEmpty)
  let exts ← persistentEnvExtensionsRef.get
  let impureExts := exts.filter (·.usagePolicy.pureImport != some true)
  let pureExts := exts.filter (·.usagePolicy.pureImport == some true)
  let gets (e : PersistentEnvExtension EnvExtensionEntry EnvExtensionEntry EnvExtensionState) :=
    (e.importCallbackInput ess).map (·.size)
  IO.println s!"impure toolchain callbacks: {decide (impureExts.size > 20)}, pure ones: {decide (pureExts.size > 100)}"
  IO.println s!"every impure toolchain callback gets the non-empty arrays alone: \
    {impureExts.all (gets · == nonEmpty.map (·.size))}"
  IO.println s!"every pure callback gets one array per module: {pureExts.all (gets · == ess.map (·.size))}"
  let named (n : Name) := exts.find? (·.name == n) |>.map gets
  IO.println s!"attributeExtension gets: {named `Lean.attributeExtension}; docStringExt gets: {named `Lean.docStringExt}"
