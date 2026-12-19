module

public meta import Lean

/-! A split module whose `meta` code is compiled during elaboration, before a later
`attribute [implemented_by]` redirects `metaTarget`, which `metaUse` calls, to `metaOther`. Without the
split, `metaUse` is compiled once, at its declaration, so every importer runs code that calls
`metaTarget`: the elaborator of `meta_use` computes `metaUse 1 = 2` in a plain importer
(`SplitMod.MetaLateImplByUse`) and in an `import all` one, which loads the `.ir`
(`SplitMod.MetaLateImplByAll`). -/

public section

@[noinline] meta def metaTarget (n : Nat) : Nat := n + 1

@[noinline] meta def metaUse (n : Nat) : Nat := metaTarget n

meta def metaOther (n : Nat) : Nat := n + 2

attribute [implemented_by metaOther] metaTarget

/-- `metaUse 1`, computed when the term elaborates. -/
syntax (name := metaUseTerm) "meta_use" : term

@[term_elab metaUseTerm] meta def elabMetaUse : Lean.Elab.Term.TermElab := fun _ _ =>
  return Lean.mkNatLit (metaUse 1)

theorem metaLateImplBy_split : True

end
