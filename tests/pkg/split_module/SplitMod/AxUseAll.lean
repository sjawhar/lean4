module

import all SplitMod.AxChoice
import all SplitMod.AxUse

/-! With `import all` of both modules, the proofs are loaded, and `#print axioms` reports what
`axUse` depends on through `axChoice`, as without the split. -/

/-- info: 'axUse' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms axUse
