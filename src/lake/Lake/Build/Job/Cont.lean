/-
Copyright (c) 2026 Lean FRO. All rights reserved.
Released under Apache 2.0 license as described in the file LICENSE.
Authors: Sami Jawhar
-/
module

prelude
public import Lake.Build.Job.Monad
public import Lake.Util.BuildSlots

/-! # Job Continuations

`JobK`, the code of a job that waits for a task holding no worker of Lean's task pool: a
continuation-passing form of `JobM`. The code after a wait runs as a task once the waited task ends
(`JobK.await`), so the pool starts no thread for a job that waits.

Code written in `JobK` also runs in `JobM` (`JobK.block`), each of its waits in its blocking form:
a function generic in `MonadJobK` has one body for both.
-/

namespace Lake

/--
The code of a job in continuation-passing form, in a job whose result holds a `ρ`: `run` takes what
follows the code, `ok` for its result and `err` for its failure (a position in the job's log), and
returns the task of the job's result. With `block`, each wait blocks the thread (`JobK.block`);
otherwise the code after a wait runs as a task once the wait ends (`JobK.await`).

`ρ` is a parameter, not quantified in `run`, so that `JobK ρ` is a monad of `Type → Type`, as `do`
notation needs for an early `return` from a `try` block.
-/
public structure JobK (ρ : Type) (α : Type) where
  run (block : Bool) (ok : α → JobM (JobTask ρ)) (err : Log.Pos → JobM (JobTask ρ)) : JobM (JobTask ρ)

namespace JobK

/--
Runs `x`: its failure goes to `err`, and its result to `ok`, outside `x`'s handler, so that a failure
of the code after `x` is not `x`'s.
-/
@[inline] public def lift (x : JobM α) : JobK ρ α :=
  ⟨fun _ ok err => JobM.ofFn fun fetch pkg? stack store ctx s => do
    match ← x.toFn fetch pkg? stack store ctx s with
    | .ok a s => (ok a).toFn fetch pkg? stack store ctx s
    | .error e s => (err e).toFn fetch pkg? stack store ctx s⟩

public instance : MonadLift JobM (JobK ρ) := ⟨lift⟩

public instance : Monad (JobK ρ) where
  pure a := ⟨fun _ ok _ => ok a⟩
  bind x f := ⟨fun block ok err => x.run block (fun a => (f a).run block ok err) err⟩

public instance : MonadExceptOf Log.Pos (JobK ρ) where
  throw e := ⟨fun _ _ err => err e⟩
  tryCatch x h := ⟨fun block ok err => x.run block ok fun e => (h e).run block ok err⟩

public instance : MonadFinally (JobK ρ) where
  tryFinally' x f := ⟨fun block ok err =>
    x.run block (fun a => (f (some a)).run block (fun b => ok (a, b)) err)
      fun e => (f none).run block (fun _ => err e) err⟩

public instance (priority := high) : MonadStateOf JobState (JobK ρ) where
  get := lift (getThe JobState)
  set s := lift (MonadStateOf.set s)
  modifyGet f := lift (modifyGetThe JobState f)

/--
The priority of the code after a wait of `JobK`: one above its job's, up to 7, the highest priority
of a module job (`Lake.compilePrio`). `JobK` waits only for the build service's answers and for
build slots, and the code after them finishes an action whose answer has come. At the job's own
priority it would queue behind the request builds of the modules that became ready before it, with
its request data live meanwhile. A job at `Task.Priority.max` (Lake's other jobs) keeps it.
-/
def resumePrio (prio : Task.Priority) : Task.Priority :=
  if prio < 7 then prio + 1 else prio

/--
Waits for `t` holding no thread: once `t` ends, `ok` runs as a task at `resumePrio` of the job's
priority (`JobState.slotPrio`) with the job's whole state, and this run ends with an empty one; the
job's result merges the two (`JobResult.after`). A finished `t` continues at once. As a blocking
wait, it does not check the build's cancellation token.
-/
def await (t : Task α) : JobK ρ α :=
  ⟨fun _ ok _ => JobM.ofFn fun fetch pkg? stack store ctx s => do
    if ← IO.hasFinished t then
      return ← (ok t.get).toFn fetch pkg? stack store ctx s
    let task ← BaseIO.bindTask t (prio := resumePrio s.slotPrio) fun a => do
      match ← (withLoggedIO (ok a)).toFn fetch pkg? stack store ctx s with
      | .ok next sa =>
        return next.map (sync := true) (JobResult.after sa)
      | .error e sa => return Task.pure (.error e sa)
    return .ok task {slotPrio := s.slotPrio}⟩

/--
`MonadWaitTask.waitTask` in `JobK`: `blocking` in a run with `block`, else `JobK.await` of the task
that `start` makes.
-/
@[inline] public def waitTask (start : BaseIO (Task α)) (blocking : BaseIO α) : JobK ρ α :=
  ⟨fun block ok err => do
    if block then ok (← blocking) else (await (← start)).run block ok err⟩

/--
Runs `x` in `JobM` with each of its waits in its blocking form (`MonadWaitTask.waitTask`'s
`blocking`), so that it holds its thread as code written in `JobM` does.
-/
public def block (x : JobK α α) : JobM α := do
  match Task.get (← x.run true (fun a => return Task.pure (.ok a {})) fun e => throw e) with
  | .ok a _ => return a
  | .error e _ => throw e

end JobK

public instance : MonadWaitTask (JobK ρ) := ⟨JobK.waitTask⟩

/--
The monads that run code written in `JobK`: `JobK`, and `JobM`, which runs it with each wait in its
blocking form (`JobK.block`). A function generic in it has one body for both.
-/
public class MonadJobK (m : Type → Type) where
  /-- What the job's result holds when this monad runs code of `JobK` that returns a `β`. -/
  Ans : Type → Type
  /-- Runs code written in `JobK`. -/
  ofJobK {β : Type} : JobK (Ans β) β → m β
  /-- This monad's code as code of `JobK`. -/
  toJobK {α β : Type} : m α → JobK (Ans β) α

export MonadJobK (ofJobK toJobK)

public instance : MonadJobK JobM where
  Ans β := β
  ofJobK := JobK.block
  toJobK := JobK.lift

public instance : MonadJobK (JobK ρ) where
  Ans _ := ρ
  ofJobK x := x
  toJobK x := x

/--
`Job.mapM` with `f` written in `JobK`: each of its waits holds no worker of the task pool, and the
code after it runs as a task once the wait ends.
-/
public def Job.mapK [OptDataKind β] (self : Job α) (f : α → JobK β β)
    (prio := Task.Priority.max) (sync := false) : SpawnM (Job β) :=
  self.bindM (prio := prio) (sync := sync) fun a => do
    -- `Job.bindM` keeps this run's state and takes the trace from the job it returns
    let done (b : β) : JobM (JobTask β) := do return Task.pure (.ok b {trace := ← Lake.getTrace})
    return .ofTask (← (f a).run false done fun e => throw e)

end Lake
