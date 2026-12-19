module

import all SplitMod.Basic
import all SplitMod.Sorry

/-! With `import all`, the proofs of the private file are loaded, so `#print axioms` reports what
they depend on, as for an ordinary module: `f_pos` is proved by `omega` there. -/

/-- info: 'f_pos' depends on axioms: [propext, Quot.sound] -/
#guard_msgs in
#print axioms f_pos

/-- info: 'g' does not depend on any axioms -/
#guard_msgs in
#print axioms g

/-- info: 'sorryThm' depends on axioms: [sorryAx] -/
#guard_msgs in
#print axioms sorryThm

/-- info: 'usesSorryThm' depends on axioms: [sorryAx] -/
#guard_msgs in
#print axioms usesSorryThm
