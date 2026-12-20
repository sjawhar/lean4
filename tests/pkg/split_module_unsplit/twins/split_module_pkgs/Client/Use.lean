module

public import Dep.Helper
public meta import Dep.Helper

/-! Unsplit twin of the split module `Client.Use` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

public section

def useM (n : Nat) : Nat := wrapL (wrapE (wrapD n))

theorem client_split : True := trivial

end
