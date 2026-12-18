module

/-! Supplies the deferred `def indT` with an `inductive`. `private`, because a private file cannot
declare a public declaration: the name then resolves to the deferred declaration, and the supply
check must refuse the declaration form. No constructor: the name resolves to a public declaration,
so a constructor would be public too, and the private file refuses it before the supply check runs. -/

private inductive indT : Type
