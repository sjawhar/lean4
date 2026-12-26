import StartupA
import Lake
import StartupB

/-! The root and equal-header dependency must share one process-local import environment. -/

open Lake DSL

package startupRoot

require startupSame from "same"
require startupOther from "other"

script check do
  let ws ← getWorkspace
  let some same := ws.findPackageByName? `startupSame
    | error "startupSame was not loaded"
  let some other := ws.findPackageByName? `startupOther
    | error "startupOther was not loaded"
  unless same.moreLeanArgs == #["AB"] do
    error "the equal-header dependency has incorrect constants"
  unless other.moreLeanArgs == #["C"] do
    error "the different-header dependency has incorrect constants"
  IO.println (StartupA.value ++ StartupB.value ++ StartupD.value ++ ":AB:C")
  return 0
