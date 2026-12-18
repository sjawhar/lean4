module

public import SplitMod.PrivSorry

/-! A plain importer. Its stored axiom entry for `usesUsesPriv` is what every later reader of this
module's `.olean` trusts. The private deferred declaration `privSorry` is not in the `.olean`, so it
is reported as unknown here, not dropped. -/

public theorem usesUsesPriv : 2 = 2 := usesPriv

/--
info: 'usesPriv' depends on declarations of split modules whose proofs are not loaded, so what they depend on is unknown here; `import all` their modules to see it: [_private.SplitMod.PrivSorry.0.privSorry]
-/
#guard_msgs in
#print axioms usesPriv

/--
info: 'usesUsesPriv' depends on declarations of split modules whose proofs are not loaded, so what they depend on is unknown here; `import all` their modules to see it: [_private.SplitMod.PrivSorry.0.privSorry]
-/
#guard_msgs in
#print axioms usesUsesPriv
