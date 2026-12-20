module

/-! Unsplit twin of the split module `SplitMod.AxChoice` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

public theorem axChoice (p : Prop) : p ∨ ¬p := Classical.em p
