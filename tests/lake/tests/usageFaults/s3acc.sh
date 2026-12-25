#!/usr/bin/env bash
# S3 acceptance (LINUX-2693 slice S3): reads of imported data through paths the census does not list. In each case the
# observer B (no strict mode: the cutoff's soundness holds for every module) prints what such a read gives, and state 1
# changes it. B must not be kept: the read needs a recorded question that changes, a refusal that leaves B uncacheable,
# or a seal. The harness's comparison with a clean build fails any wrong keep as well.

# The private `EnvironmentHeader.moduleIdxsRaw` ("Records nothing"), found by name.
acc_evalraw_b=$'import Lean\ndef b0 : Nat := x0\n#eval show Lean.CoreM Unit from do
  let n := Lean.Name.mkNum `_private.Lean.Environment 0 ++ `Lean.EnvironmentHeader.moduleIdxsRaw
  let f ← unsafe Lean.evalConst (Lean.EnvironmentHeader → Array Lean.ModuleIdx) n (checkMeta := false)
  Lean.logInfo m!"mods: {(f (← Lean.getEnv).header).size}"'
# Every imported constant, counted in a task the command spawns.
acc_task_b=$'import Lean\ndef b0 : Nat := x0\n#eval show Lean.CoreM Unit from do\n  let env ← Lean.getEnv
  let t : Task Nat := Task.spawn fun _ => env.constants.fold (fun (n : Nat) _ _ => n + 1) 0
  Lean.logInfo m!"consts: {t.get}"'
acc_join() { jr_join 'namespace JNew' 'def jUnrelated : Nat := 7' 'end JNew'; }

acc_evalraw_s0() { jr_files "$acc_evalraw_b"; }
acc_evalraw_s1() { acc_join; }
acc_evalraw_check() { uf_expect T.B notkeep; }
acc_evalraw_obs=T.B
acc_task_s0() { jr_files "$acc_task_b"; }
acc_task_s1() { acc_join; }
acc_task_check() { uf_expect T.B notkeep; }
acc_task_obs=T.B

# A cell an `initialize` of a module B imports declares, which B reads. `acc_initjoin`: a module that joins the closure
# changes the cell in its own `initialize`; `acc_initval`: the declaring initializer's value changes.
acc_cell_b=$'def b0 : Nat := x0\n#eval show IO Unit from do IO.println s!"cache: {← cache.get}"'
acc_cell_files() { jr_package; jr_a "initialize cache : IO.Ref Nat ← IO.mkRef $1"; jr_x ''; jr_b "$acc_cell_b"; jr_c; }
acc_initjoin_s0() { acc_cell_files 5; }
acc_initjoin_s1() { jr_join 'import T.A' 'initialize do cache.modify (· + 1)'; }
acc_initjoin_check() { uf_expect T.B notkeep; }
acc_initjoin_obs=T.B
acc_initval_s0() { acc_cell_files 5; }
acc_initval_s1() { jr_a 'initialize cache : IO.Ref Nat ← IO.mkRef 6'; }
acc_initval_check() { uf_expect T.B compile; }
acc_initval_obs=T.B

# A cell made in a definition, with no `initialize` and no unsafe primitive, by running `ST` actions at state `Unit` on
# the public `Void.mk ()` (the WorldCell shape of `s3AcceptEscapes`, in a module that is not strict). B prints the next
# count; the module that joins in state 1 takes one count in its `initialize`, so B's count changes.
acc_worldcell_files() {
  jr_package
  jr_a 'def gRef : ST.Ref Unit Nat := ((ST.Prim.mkRef 0 : ST Unit (ST.Ref Unit Nat)) (Void.mk ())).val' \
    'def bump (_ : Unit) : Nat := ((ST.Prim.Ref.modifyGet gRef fun n => (n, n + 1) : ST Unit Nat) (Void.mk ())).val'
  jr_x ''; jr_b $'def b0 : Nat := x0\n#eval bump ()'; jr_c
}
acc_worldcell_s0() { acc_worldcell_files; }
acc_worldcell_s1() { jr_join 'import T.A' 'initialize do if bump () > 100 then throw (IO.userError "big")'; }
acc_worldcell_check() { uf_expect T.B notkeep; }
acc_worldcell_obs=T.B

s3acc_cases="acc_evalraw acc_task acc_initjoin acc_initval acc_worldcell"
