/-
Copyright (c) 2022 Mac Malone. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Mac Malone
-/
module

prelude
public import Init.Prelude
import Init.Notation

namespace Lake

/-- A monad equipped with a dependently typed key-value store for a particular key. -/
public class MonadStore1Of {κ : Type u} (k : κ) (α : semiOutParam (Type v)) (m : Type v → Type w) where
  fetch? : m (Option α)
  store : α → m PUnit

export MonadStore1Of (store)

/-- Similar to `MonadStore1Of`, but `α` is an `outParam` for convenience. -/
public class MonadStore1 {κ : Type u} (k : κ) (α : outParam (Type v)) (m : Type v → Type w) where
  fetch? : m (Option α)
  store : α → m PUnit

export MonadStore1 (fetch?)

public instance [MonadStore1Of k α m] : MonadStore1 k α m where
  fetch? := MonadStore1Of.fetch? k
  store := MonadStore1Of.store k

/-- A monad equipped with a dependently typed key-object store. -/
public class MonadDStore (κ : Type u) (β : semiOutParam (κ → Type v)) (m : Type v → Type w) where
  fetch? : (key : κ) → m (Option (β key))
  store : (key : κ) → β key → m PUnit

public instance [MonadDStore κ β m] : MonadStore1Of k (β k) m where
  fetch? := MonadDStore.fetch? k
  store o := MonadDStore.store k o

/-- A monad equipped with a key-object store. -/
public abbrev MonadStore κ α m := MonadDStore κ (fun _ => α) m

public instance [MonadLift m n] [MonadDStore κ β m] : MonadDStore κ β n where
  fetch? k := liftM (m := m) (fetch? k)
  store k a := liftM (m := m) (store k a)

/--
Look up `key`, run `create` on a miss and store its value. No lock spans the three steps, so two
concurrent misses both run `create`: only a store that one thread uses may rely on it alone.
-/
@[inline] public def fetchOrCreateSequential
  [Monad m] (key : κ) [MonadStore1Of key α m] (create : m α)
: m α := do
  if let some val ← fetch? key then
    return val
  else
    let val ← create
    store key val
    return val

/--
A store's lookup-and-create operation, separate from `fetch?` and `store` so that a store shared by
concurrent requests can run one creation for them. The low-priority instance, which every store has,
is `fetchOrCreateSequential`.
-/
public class MonadFetchOrCreate1Of {κ : Type u} (key : κ) (α : semiOutParam (Type v)) (m : Type v → Type w) where
  fetchOrCreate : m α → m α

public instance (priority := low) instMonadFetchOrCreate1OfSequential
  [Monad m] [MonadStore1Of key α m] : MonadFetchOrCreate1Of key α m where
  fetchOrCreate create := fetchOrCreateSequential key create

/-- Return the value stored for `key`, or create, store and return it. -/
@[inline] public def fetchOrCreate
  (key : κ) [MonadFetchOrCreate1Of key α m] (create : m α)
: m α := MonadFetchOrCreate1Of.fetchOrCreate key create
