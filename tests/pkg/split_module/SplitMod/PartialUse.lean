module

public import SplitMod.Partial

/-! A plain importer of a deferred `partial def`: the `opaque` of the private file is not loaded
here, so `steps` is reported as unknown. -/

/--
info: 'steps' depends on imported declarations whose bodies are not loaded, so its axioms are unknown here; `import all` their modules to load them: [steps]
-/
#guard_msgs in
#print axioms steps
