module

import SplitMod.AxChoice

/-! A module that imports the split module `SplitMod.AxChoice` privately (`import`, not
`public import`) and proves the public `axUse` with its deferred `axChoice`, whose axioms it cannot
know: its own axiom entry for `axUse` is absent, and its plain importers do not load
`SplitMod.AxChoice` (`SplitMod.AxUseC`). -/

public theorem axUse (p : Prop) : p ∨ ¬p := axChoice p
