import StartupA
import Lake
import StartupB

/-! The root configuration's exact import array is loaded again in the same Lake process. -/

open Lake DSL

package startupSame where
  moreLeanArgs := #[StartupA.value ++ StartupB.value]
