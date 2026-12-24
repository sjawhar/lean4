module

import alloy.Hidden

/-!
Regression test for #16307: the proof must be rechecked when the imported definition changes.
-/

theorem t : hidden = 7 := by
  first | rfl | fail "imported value changed"
