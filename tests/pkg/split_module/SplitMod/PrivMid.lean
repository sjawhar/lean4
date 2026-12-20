module

public import SplitMod.PrivBase

/-! An unsplit intermediary exposes a private theorem stand-in under privateInPublic. Its proof uses
a deferred import, so no complete stored axiom entry can be written. A downstream walk through the
private definition and opaque must recognise the theorem as unresolved, not as a real axiom. -/

set_option backward.privateInPublic true
set_option backward.privateInPublic.warn false

@[expose] public section
namespace SplitMod.PrivMid

private structure Pkg where
  val : Nat
  ok : val + 0 = val

local macro "mid_tac" : tactic => `(tactic| exact SplitMod.PrivBase.baseFact _)

private theorem midFact (n : Nat) : n + 0 = n := by mid_tac

private noncomputable def makePkg (n : Nat) : Pkg := ⟨n, midFact n⟩

private noncomputable opaque family : { f : Nat → Pkg // ∀ n, (f n).val = (f n).val } :=
  ⟨makePkg, fun _ => rfl⟩

private noncomputable def theProtocol (n : Nat) : Pkg := family.val n

noncomputable def entry (n : Nat) : Nat := (theProtocol n).val

end SplitMod.PrivMid
end
