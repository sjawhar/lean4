import SplitMod.AxUse

/-! A non-module file, as machcsl-riscv's files are: every module is loaded at the private level,
`SplitMod.AxChoice` included, so the full axiom list of `axUse` is computed, as without the split. -/

/-- info: 'axUse' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms axUse
