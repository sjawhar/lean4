import Lean

/-!
The public structures of instance synthesis build as they did before the usage recorder marked instance-order reads
(LINUX-2221; review-usage-imports-r4.md R4-2): a `SynthInstance.Context` and an `Instance` by named fields, by anonymous
constructor and by `mk`, and an external run of the public synthesis steps with such a context.
-/

open Lean Meta

def ctxNamed : Lean.Meta.SynthInstance.Context := { maxResultSize := 128, maxHeartbeats := 0 }
def ctxAnon : Lean.Meta.SynthInstance.Context := ⟨128, 0⟩
def ctxMk : Lean.Meta.SynthInstance.Context := Lean.Meta.SynthInstance.Context.mk 128 0

def instNamed (e : Expr) : Lean.Meta.SynthInstance.Instance := { val := e, synthOrder := #[] }
def instAnon (e : Expr) : Lean.Meta.SynthInstance.Instance := ⟨e, #[]⟩
def instMk (e : Expr) : Lean.Meta.SynthInstance.Instance := Lean.Meta.SynthInstance.Instance.mk e #[]

run_meta do
  let t ← mkAppM ``Inhabited #[mkConst ``Nat]
  let mv ← mkFreshExprMVar t
  let key ← SynthInstance.mkTableKey t
  let (_, s) ← ((SynthInstance.newSubgoal (← getMCtx) key mv .root).run ctxNamed).run {}
  unless s.generatorStack.size == 1 do throwError "expected one generator node"
