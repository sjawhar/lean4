module

/-! Supplies the deferred proof whose classical axiom dependencies are checked by PrivAxiomsAll. -/

namespace SplitMod.PrivBase

theorem baseFact (n : Nat) : n + 0 = n := by
  have := Classical.em (n = n)
  omega

end SplitMod.PrivBase
