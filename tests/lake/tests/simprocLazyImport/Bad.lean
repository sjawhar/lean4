import Lean
open Lean Meta Simp

def myH (n : Nat) : Nat := n

-- An entry of the toolchain's simproc set that names no declaration, which the `simproc` attribute's own checks never
-- make, for `myH _`.
run_meta do
  let e : SimprocEntry :=
    { declName := `noSuchSimproc, post := false, keys := #[.const ``myH 1, .star], proc := .inl fun _ => return .continue }
  simprocExtension.add e
