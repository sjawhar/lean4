module

public import SplitMod.Partial

/-! A plain importer of a deferred `partial def`: the `opaque` of the private file is not loaded
here, so `steps` is reported as unknown. -/

/--
info: 'steps' depends on declarations of split modules whose proofs are not loaded, so what they depend on is unknown here; `import all` their modules to see it: [steps]
-/
#guard_msgs in
#print axioms steps
