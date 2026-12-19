module

import SplitMod.Impl

/-! Unsplit twin of the split module `SplitMod.Basic` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

/-- A definition whose body lives in `Basic.private.lean`. -/
public def f (n : Nat) : Nat := n + implOffset

public theorem f_pos (n : Nat) : 0 < f n := by
  unfold f implOffset
  omega

public theorem f_succ (n : Nat) : f (n + 1) = f n + 1 := by
  simp only [f]
  omega

@[expose] public def g (n : Nat) : Nat := f n + 1

public theorem g_pos (n : Nat) : 1 < g n := by
  have := f_pos n
  unfold g
  omega

/-- Universe-polymorphic and with instance arguments. -/
public def h {α : Type u} [Inhabited α] (xs : List α) : α := xs.headD default

def privHelper : Nat := 3

section
variable (k : Nat)
/-- Declared in a section with variables; `k` is included because the signature mentions it. -/
public def addK (n : Fin k) : Nat := n + k + privHelper
end

section
variable {β : Type _} (q : β → Prop) (hq : ∀ b, q b)
include hq

/-- Auto-bound universe and `include`d section variable. -/
public theorem allQ (b : β) : q b := hq b
end

/-- Proved by well-founded recursion in the private file. -/
public theorem addZero : (n : Nat) → n + 0 = n
  | 0 => rfl
  | n + 1 => congrArg (· + 1) (addZero n)
termination_by n => n

section
variable {γ : Type _} [Inhabited γ] (pick : γ → γ)

/-- Section variables, including an anonymous instance, are matched by typeless implementations. -/
public theorem pickTwice (x : γ) (h : pick x = x) : pick (pick x) = x := by rw [h, h]
end

/-- Implicit parameters are inserted before explicit binders of typeless implementations. -/
public theorem eqSymm {a b : Nat} (h : a = b) : b = a := h.symm

private theorem implOnly : f 0 = 1 := rfl

structure Impl where
  x : Nat
deriving Repr
