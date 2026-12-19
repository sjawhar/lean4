module

/-! Unsplit twin of the split module `SplitMod.InitCell` (its public and private files in one) for the split-versus-unsplit check (`run_test.sh`). -/

public section

initialize cell : IO.Ref Nat ← IO.mkRef 7

theorem initCell_split : True := trivial

end
