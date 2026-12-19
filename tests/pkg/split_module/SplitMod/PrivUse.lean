module

public import SplitMod.PrivSorry

/-! A plain importer. The public file of `SplitMod.PrivSorry` could not know the axioms of `usesPriv`,
which uses the private deferred declaration `privSorry`, and stored none, so they are reported as
unknown here, not dropped; nor does this module store an entry for `usesUsesPriv`, which every later
reader of its `.olean` would trust. -/

public theorem usesUsesPriv : 2 = 2 := usesPriv

/--
info: 'usesPriv' depends on imported declarations whose bodies are not loaded, so its axioms are unknown here; `import all` their modules to load them: [usesPriv]
-/
#guard_msgs in
#print axioms usesPriv

/--
info: 'usesUsesPriv' depends on imported declarations whose bodies are not loaded, so its axioms are unknown here; `import all` their modules to load them: [usesPriv]
-/
#guard_msgs in
#print axioms usesUsesPriv
