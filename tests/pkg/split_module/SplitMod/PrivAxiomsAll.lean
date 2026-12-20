module

import all SplitMod.PrivBase
import all SplitMod.PrivMid
import SplitMod.PrivUser

/-! Loading the actual proofs recovers the complete classical axiom list, not an unresolved private
theorem and not an empty result. This controls the plain importer's fail-closed check. -/

/-- info: 'SplitMod.PrivUser.Release' depends on axioms: [propext, Classical.choice, Quot.sound] -/
#guard_msgs in
#print axioms SplitMod.PrivUser.Release
