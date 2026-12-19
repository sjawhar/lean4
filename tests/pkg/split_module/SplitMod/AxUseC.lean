module

import SplitMod.AxUse

/-! A plain importer of `SplitMod.AxUse`, which does not load the split module `SplitMod.AxChoice`
that `axUse`'s proof uses: `axUse`'s axioms are unknown here, and `#print axioms` says so instead of
reporting `axChoice` as an axiom. -/

/--
info: 'axUse' depends on imported declarations whose bodies are not loaded, so its axioms are unknown here; `import all` their modules to load them: [axUse]
-/
#guard_msgs in
#print axioms axUse
