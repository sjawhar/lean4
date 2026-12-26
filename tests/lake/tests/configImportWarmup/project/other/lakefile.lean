import Lake
import StartupC

/-! A later import-array miss must not start another advisory pass. -/

open Lake DSL

package startupOther where
  moreLeanArgs := #[StartupC.value]
