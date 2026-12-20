module

public import SplitMod.MetaLateImplBy

/-! A plain importer runs the `meta` code of `SplitMod.MetaLateImplBy` from its `.olean`: `metaUse 1`
is `2`. -/

example : (meta_use : Nat) = 2 := rfl
