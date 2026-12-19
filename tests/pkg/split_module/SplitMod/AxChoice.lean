module

/-! A split module whose public theorem `axChoice` its private file proves with `Classical.em`, so
its axioms include `Classical.choice`. The public run cannot know them and stores no axiom entry for
`axChoice`; see `SplitMod.AxUse` and its importers. -/

public theorem axChoice (p : Prop) : p ∨ ¬p
