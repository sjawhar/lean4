import LibSet
open Lean Meta Simp

def myK (n : Nat) : Nat := n

-- The same entry in the simproc set this library registers.
run_meta do
  let some ext ← getSimprocExtension? `s5aLibSet | throwError "no simproc set s5aLibSet"
  let e : SimprocEntry :=
    { declName := `noSuchSimproc, post := false, keys := #[.const ``myK 1, .star], proc := .inl fun _ => return .continue }
  ext.add e
