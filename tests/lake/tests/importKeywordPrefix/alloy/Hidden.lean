module

/-!
Regression test for #16307: Lake must track this import even though the module name starts with `all`.
-/

@[expose] public def hidden : Nat := 7
