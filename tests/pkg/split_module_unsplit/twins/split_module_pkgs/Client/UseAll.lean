module

import all Dep.Helper

/-! Unsplit twin of the split module `Client.UseAll` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

public section

def useAll (n : Nat) : Nat := wrapL (wrapE (wrapD n))

theorem clientAll_split : True := trivial

end
