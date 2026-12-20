module

/-! A split module with an ordinary (non-`meta`) initializer, which a `meta` importer runs by the
interpreter from the `.ir` that `leanir` wrote (`SplitMod.InitCellUse`). -/

public section

initialize cell : IO.Ref Nat ← IO.mkRef 7

theorem initCell_split : True

end
