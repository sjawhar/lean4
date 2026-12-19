module

@[noinline] private def helperD (n : Nat) : Nat := n * 3 + 1

-- No exported code reaches it: `tests/pkg/split_module_unsplit` edits it and requires the `.ir.sig`
-- and every importer's code to stay as they were
private theorem helperFact : helperD 0 = 1 := rfl

@[noinline, export dep_helper_e] private def helperE (n : Nat) : Nat := n + 2

@[extern "lean_nat_log2"] private opaque log2D : Nat → Nat

def wrapD (n : Nat) : Nat := helperD n

def wrapE (n : Nat) : Nat := helperE n

def wrapL (n : Nat) : Nat := log2D n

def wrapI (n : Nat) : Nat := log2D (helperE n)

private inductive Two where
  | a
  | b

@[noinline] private def two (n : Nat) : Two := if n % 2 == 0 then .a else .b

def pickD (n : Nat) : Nat :=
  match two n with
  | .a => 1
  | .b => 2
