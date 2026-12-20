module

public import SplitMod.PrivMid

/-! This ordinary importer must not store PrivMid.midFact as an axiom of Release when midFact has
neither a loaded proof nor a complete stored axiom entry. -/

@[expose] public section
namespace SplitMod.PrivUser

noncomputable def Release : Prop := SplitMod.PrivMid.entry 0 = SplitMod.PrivMid.entry 0

end SplitMod.PrivUser
end
