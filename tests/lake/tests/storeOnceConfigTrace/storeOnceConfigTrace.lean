module
import Lake

/-! Tests compiled lakefile invalidation across Lake interface changes for LINUX-3839. -/

open Lake DSL

#eval IO.println "storeOnceConfigTrace: elaborated"

package storeOnceConfigTrace

target traceTarget : Unit := do
  return .nil
