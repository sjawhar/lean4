module

/-! Unsplit twin of the split module `Dep.Helper` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

@[noinline] private def helperD (n : Nat) : Nat := n * 3 + 1

private theorem helperFact : helperD 0 = 1 := rfl

@[noinline, export dep_helper_e] private def helperE (n : Nat) : Nat := n + 2

@[extern "lean_nat_log2"] private opaque log2D : Nat → Nat

private inductive Two where
  | a
  | b

@[noinline] private def two (n : Nat) : Two := if n % 2 == 0 then .a else .b

public section

def wrapD (n : Nat) : Nat := helperD n

def wrapE (n : Nat) : Nat := helperE n

def wrapL (n : Nat) : Nat := log2D n

@[inline] def wrapI (n : Nat) : Nat := log2D (helperE n)

@[inline] def pickD (n : Nat) : Nat :=
  match two n with
  | .a => 1
  | .b => 2

end
