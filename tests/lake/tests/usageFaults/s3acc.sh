#!/usr/bin/env bash
# S3 acceptance (LINUX-2693 slice S3): reads of imported data through paths the census does not list. In each case the
# observer B (no strict mode: the cutoff's soundness holds for every module) prints what such a read gives, and state 1
# changes it. B must not be kept: the read needs a recorded question that changes, a refusal that leaves B uncacheable,
# or a seal. The harness's comparison with a clean build fails any wrong keep as well.

# The header's module list through a structure laid out as `EnvironmentHeader` and an unsafe cast.
acc_mirror_b=$'import Lean\nstructure FakeHeader where\n  trustLevel : UInt32\n  mainModule : Lean.Name\n  isModule : Bool
  imports : Array Lean.Import\n  regions : Array USize\n  modulesRaw : Array Lean.EffectiveImport
  moduleNamesRaw : Array Lean.Name
unsafe def peekModsImpl (h : Lean.EnvironmentHeader) : Nat := (unsafeCast h : FakeHeader).moduleNamesRaw.size
@[implemented_by peekModsImpl] opaque peekMods (h : Lean.EnvironmentHeader) : Nat\ndef b0 : Nat := x0
#eval show Lean.CoreM Unit from do Lean.logInfo m!"mods: {peekMods (← Lean.getEnv).header}"'
# The private projection `EnvironmentHeader.moduleNamesRaw` and the private `EnvironmentHeader.moduleIdxsRaw`, found by
# name.
acc_eval_b() {
  printf '%s\n' 'import Lean' 'def b0 : Nat := x0' '#eval show Lean.CoreM Unit from do' \
    "  let n := Lean.Name.mkNum \`_private.Lean.Environment 0 ++ \`Lean.EnvironmentHeader.$1" \
    "  let f ← unsafe Lean.evalConst (Lean.EnvironmentHeader → Array $2) n (checkMeta := false)" \
    '  Lean.logInfo m!"mods: {(f (← Lean.getEnv).header).size}"'
}
# Every imported constant, counted in a task the command spawns.
acc_task_b=$'import Lean\ndef b0 : Nat := x0\n#eval show Lean.CoreM Unit from do\n  let env ← Lean.getEnv
  let t := Task.spawn fun _ => env.constants.fold (fun n _ _ => n + 1) 0\n  Lean.logInfo m!"consts: {t.get}"'
acc_join() { jr_join 'namespace JNew' 'def jUnrelated : Nat := 7' 'end JNew'; }

acc_mirror_s0() { jr_files "$acc_mirror_b"; }
acc_mirror_s1() { acc_join; }
acc_mirror_check() { uf_expect T.B notkeep; }
acc_mirror_obs=T.B
acc_evalproj_s0() { jr_files "$(acc_eval_b moduleNamesRaw Lean.Name)"; }
acc_evalproj_s1() { acc_join; }
acc_evalproj_check() { uf_expect T.B notkeep; }
acc_evalproj_obs=T.B
acc_evalraw_s0() { jr_files "$(acc_eval_b moduleIdxsRaw Lean.ModuleIdx)"; }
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

s3acc_cases="acc_mirror acc_evalproj acc_evalraw acc_task acc_initjoin acc_initval"
