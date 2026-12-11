import Lake
open System Lake DSL

/-!
`residentWatch`'s `walkDroppedFill`: the module `B` imports `T`, whose library needs the target `tn`;
the module `A` of another library imports `B`.
-/

package walkC

target tn : Unit := Job.async (pure ())

lean_lib T where
  needs := #[`@/tn]

lean_lib B
lean_lib A
