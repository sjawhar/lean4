module

/-! A deferred theorem whose proof has the usual classical axioms. An unsplit importer cannot
precompute complete axiom entries for declarations that use its unloaded proof. -/

@[expose] public section
namespace SplitMod.PrivBase

theorem baseFact (n : Nat) : n + 0 = n

end SplitMod.PrivBase
end
