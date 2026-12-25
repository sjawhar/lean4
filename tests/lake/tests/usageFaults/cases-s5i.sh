#!/usr/bin/env bash
# The `code` and `inits` cases of the fault suite (slice s5i, run by `harness.sh` through `s5i/test.sh`): a compile
# asks `code` of each imported IR declaration its interpreter enters (a call, a constant, a closure applied), and
# `inits` of the closure's initializers as entries, each with the digest of its own IR declaration; it asks nothing of
# a declaration it only closed over. Questions sort by kind tag (`const` 1, `resolve` 2, `code` 10, `inits` 16,
# `extra` 17), so a required `code` question is the first answer that changed.
s5i_cases="ci_closure ci_closure_held ci_closure_repr ci_closure_run ci_callee ci_proof_body ci_init_code ci_fold
  ci_fold_twin ci_cpass_twin ci_hk_body ci_hk_ctl ci_hk_fail ci_hk_opt ci_fold_env ci_cpass_env ci_run_twin"

## The closure fixture: `A`'s initializer makes a closure of `keyFn` (`IO.mkRef keyFn`) and runs none of it. `B` reaches
## `A`'s code only through `Lean.evalConst` of a name written as a `Name` literal, which resolves nothing and mentions no
## constant of `A` in a term, so the questions `B` asks of `A` are those of the code its interpreter enters.

# `A`, with `helper`'s body `$1` (default `n + 1`), `keyFn`'s body `$2` (default `helper n`, a call the interpreter
# enters) and `counter`'s initial value `$3` (default `5`).
ci_a() {
  uf_w T/A.lean 'namespace T' "@[noinline] def helper (n : Nat) : Nat := ${1:-n + 1}" \
    "@[noinline] def keyFn (n : Nat) : Nat := ${2:-helper n}" \
    'initialize fnRef : IO.Ref (Nat → Nat) ← IO.mkRef keyFn' \
    "initialize counter : IO.Ref Nat ← IO.mkRef ${3:-5}" 'def aOther : Nat := 1' 'end T'
}
# `B` applies the closure `fnRef` holds and logs the result.
ci_b_run='#eval show Lean.CoreM Unit from do
  let r ← unsafe Lean.evalConst (IO.Ref (Nat → Nat)) `T.fnRef (checkMeta := false)
  let f ← r.get
  Lean.logInfo m!"f 1 = {f 1}"'
# `B` logs the value `counter`'s initializer stored.
ci_b_counter='#eval show Lean.CoreM Unit from do
  let r ← unsafe Lean.evalConst (IO.Ref Nat) `T.counter (checkMeta := false)
  Lean.logInfo m!"counter = {← r.get}"'
# The package: `A`, `B` (imports `A` and `Lean`, body `$1`, defines `b0`), `C` (reads `b0`).
ci_files() {
  uf_lib
  ci_a
  uf_w T/B.lean 'import T.A' 'import Lean' "$1" 'def b0 : Nat := 0'
  uf_w T/C.lean 'import T.B' '#check b0'
  uf_w T.lean 'import T.C'
}

# Planted keep (S1's form of S3's `ke_key`): `keyFn`, which `A`'s initializer closes over and nothing runs, changes; `B`
# uses nothing of `A`. The initializer's own code is the same, so `B` and `C` keep, with outputs equal to a clean
# build's. On the base `B` compiles: the closure's resolution asks `const T.keyFn semantic`, and `inits` holds the
# initializer's node digest, whose code edge reaches `keyFn`.
ci_closure_s0() { ci_files ''; }
ci_closure_s1() { ci_a '' 'helper n + 10'; }
ci_closure_check() { uf_keep_bc; }

# Planted compile: the same change, and `B` applies the closure: the interpreter enters `keyFn` through the closure's
# stub (`stub_m`), so `B` compiles on `code T.keyFn`.
ci_closure_run_s0() { ci_files "$ci_b_run"; }
ci_closure_run_s1() { ci_a '' 'helper n + 10'; }
ci_closure_run_check() { uf_expect T.B compile question '^code T\.keyFn$'; }
ci_closure_run_obs=T.B

# A callee of the code `B` runs changes: the interpreter enters `helper` from `keyFn` (`call`), so `B` compiles on
# `code T.helper`.
ci_callee_s0() { ci_files "$ci_b_run"; }
ci_callee_s1() { ci_a 'n + 2'; }
ci_callee_check() { uf_expect T.B compile question '^code T\.helper$'; }
ci_callee_obs=T.B

# Twin of `ci_closure`: `B` evaluates `fnRef` and holds the closure, but neither applies nor serializes it: it keeps.
ci_b_held='#eval show Lean.CoreM Unit from do
  let r ← unsafe Lean.evalConst (IO.Ref (Nat → Nat)) `T.fnRef (checkMeta := false)
  let _f ← r.get
  Lean.logInfo "held"'
ci_closure_held_s0() { ci_files "$ci_b_held"; }
ci_closure_held_s1() { ci_a '' 'helper n + 10'; }
ci_closure_held_check() { uf_keep_bc; }

# Control: `B` serializes the closure (`CompactedRegion.save (allowClosures := true)`, which writes the IR declaration
# the closure carries) and logs the file's size, never applying it: no `code` question sees `keyFn`, so the compile
# is refused for reuse (`io`, the closure representation) and `B` compiles in every build.
ci_b_repr='#eval show Lean.CoreM Unit from do
  let r ← unsafe Lean.evalConst (IO.Ref (Nat → Nat)) `T.fnRef (checkMeta := false)
  let f ← r.get
  let dir ← IO.FS.createTempDir
  let _ ← unsafe Lean.CompactedRegion.save (dir / "f.bin") `f f #[] none (allowClosures := true)
  Lean.logInfo m!"size {(← (dir / "f.bin").metadata).byteSize}"'
ci_closure_repr_s0() { ci_files "$ci_b_repr"; }
ci_closure_repr_s1() { ci_a '' 'helper n + 10'; }
ci_closure_repr_check() {
  uf_expect T.B compile uncacheable:io
  uf_expect_field T.B detail 'closure representation: CompactedRegion.save (allowClosures := true)'
}
ci_closure_repr_obs=T.B

# A proof inside `keyFn`'s value changes: its kernel value changes and its IR (proofs erased) does not, so `B`, which
# runs `keyFn`, keeps. On the base `B` compiles on `const T.keyFn semantic`.
ci_proof_body_s0() { ci_files "$ci_b_run"; ci_a '' 'have _h : 1 + 1 = 2 := rfl; helper n'; }
ci_proof_body_s1() { ci_a '' 'have _h : 1 + 1 = 2 := (by decide); helper n'; }
ci_proof_body_check() { uf_keep_bc; }

# An initializer's code changes (`counter` starts at 6): the import runs it, so `B`, which logs the value, compiles on
# the `code` question of the initializer.
ci_init_code_s0() { ci_files "$ci_b_counter"; }
ci_init_code_s1() { ci_a '' '' 6; }
ci_init_code_check() { uf_expect T.B compile question '^code [^ ]*initFn'; }
ci_init_code_obs=T.B

## Compiler code an import installs: a folder or a pass (`Z`, through its own entries), or a wrapper of every compile
## (`compileDeclsRef`, through an `initialize`), that `M`'s compile runs. `F` is imported by `M` and used by nothing.
## On the base each makes `M` ask `extra` of every closure module (`recordCompilerCode`); S5i asks `code` of what runs,
## and each read that code makes of imported data asks its own question.

# The package: `B` (`k`), `Z` (lines `$1`), `F` (lines `$2`, default `f0`), `M` (imports `Z` and `F`, calls `k 5`).
ci_cc_files() {
  uf_lib
  uf_w T/B.lean 'namespace T' '@[noinline] def k (n : Nat) : Nat := n + 1' 'end T'
  uf_w T/Z.lean 'import Lean' 'import T.B' "$1"
  ci_cc_f "${2:-}"
  uf_w T/M.lean 'import T.Z' 'import T.F' 'namespace T' '@[noinline] def h (u : Unit) : Nat := k 5' 'end T'
  uf_w T.lean 'import T.M'
}
ci_cc_f() { uf_w T/F.lean 'namespace T' 'def f0 : Nat := 0' "$1" 'end T'; }
ci_cc_flag() { ci_cc_f 'def flagOn : Nat := 0'; }
# A folder of `k` that folds a call to the literal `$1`, registered by `Z` (an entry of `Z`'s own), and `Z`'s lines `$2`.
ci_folder() {
  printf '%s\n' 'open Lean.Compiler.LCNF.Simp.ConstantFold' 'def myFolder : Folder := fun args => do' \
    '  let #[_] := args | return none' "  return some (.lit (.nat $1))" 'run_meta registerFolder ``T.k ``myFolder' "$2"
}
# A no-op pass, installed by `Z`'s `@[cpass]` (an entry of `Z`'s own), and `Z`'s lines `$1`.
ci_cpass() {
  printf '%s\n' 'open Lean.Compiler.LCNF' '@[cpass] def myInstaller : PassInstaller :=' \
    '  PassInstaller.installAtEnd .base (Pass.mkPerDeclaration `myNoop .base fun d => pure d)' "$1"
}
# A wrapper `Z`'s initializer installs around every compile: it runs `$1` when `T.flagOn` exists, else `$2` (default:
# the compile it wraps).
ci_hk() {
  printf '%s\n' 'open Lean' 'initialize compileDeclsRef.modify fun f names opts => do' \
    "  if (← getEnv).contains \`T.flagOn then $1 else ${2:-f names opts}"
}
ci_hk_off='withOptions (fun o => o.setBool `compiler.extract_closed false) (f names opts)'

# The folder's body changes (it folds to 43): `M`'s compile runs it, so `M` compiles on its `code` question.
ci_fold_s0() { ci_cc_files "$(ci_folder 42 '')"; }
ci_fold_s1() { uf_w T/Z.lean 'import Lean' 'import T.B' "$(ci_folder 43 '')"; }
ci_fold_check() { uf_expect T.M compile question '^code [^ ]*myFolder'; }
ci_fold_obs=T.M

# Twin: `Z` gains a definition nothing reads: its folder entry and the folder's code stay the same, so `M` keeps. On
# the base `M` compiles on `extra` (every closure module, `recordCompilerCode`).
ci_fold_twin_s0() { ci_cc_files "$(ci_folder 42 '')"; }
ci_fold_twin_s1() { uf_w T/Z.lean 'import Lean' 'import T.B' "$(ci_folder 42 'def zOther : Nat := 2')"; }
ci_fold_twin_check() { uf_expect T.M keep; }

# The same with an imported pass: `Z` gains a definition nothing reads, and `M` keeps.
ci_cpass_twin_s0() { ci_cc_files "$(ci_cpass '')"; }
ci_cpass_twin_s1() { uf_w T/Z.lean 'import Lean' 'import T.B' "$(ci_cpass 'def zOther : Nat := 2')"; }
ci_cpass_twin_check() { uf_expect T.M keep; }

# The wrapper's own code changes (it switches closed-term extraction off for every compile): `M`'s compile runs it, so
# `M` compiles on its `code` question.
ci_hk_body_s0() { ci_cc_files "$(ci_hk 'f names opts')"; }
ci_hk_body_s1() { uf_w T/Z.lean 'import Lean' 'import T.B' "$(ci_hk "$ci_hk_off" "$ci_hk_off")"; }
ci_hk_body_check() { uf_expect T.M compile question '^code '; }
ci_hk_body_obs=T.M

# Guards (ports of `usageCutoffCompiled`'s `hk_fail`, `hk_opt`, `fold_env`, `cpass_env`): the installed code reads
# whether `T.flagOn` exists, and `F` gains it: `M` compiles on that read's own question, which the base records too,
# so these hold with `recordCompilerCode` gone.
ci_hk_fail_s0() { ci_cc_files "$(ci_hk 'throwError "flagOn is set"')"; }
ci_hk_fail_s1() { ci_cc_flag; }
ci_hk_fail_check() { uf_expect T.M compile question '^resolve T\.flagOn'; }
ci_hk_fail_buildfails=1
ci_hk_opt_s0() { ci_cc_files "$(ci_hk "$ci_hk_off")"; }
ci_hk_opt_s1() { ci_cc_flag; }
ci_hk_opt_check() { uf_expect T.M compile question '^resolve T\.flagOn'; }
ci_hk_opt_obs=T.M
ci_fold_env_folder='open Lean Lean.Compiler.LCNF.Simp.ConstantFold
def envFolder : Folder := fun args => do
  let #[_] := args | return none
  if (← getEnv).contains `T.flagOn then return some (.lit (.nat 42)) else return none
run_meta registerFolder ``T.k ``envFolder'
ci_fold_env_s0() { ci_cc_files "$ci_fold_env_folder"; }
ci_fold_env_s1() { ci_cc_flag; }
ci_fold_env_check() { uf_expect T.M compile question '^resolve T\.flagOn'; }
ci_fold_env_obs=T.M
ci_cpass_env_pass='open Lean Lean.Compiler.LCNF
@[cpass] def envInstaller : PassInstaller :=
  PassInstaller.installAtEnd .base (Pass.mkPerDeclaration `envPass .base fun d => do
    if (← getEnv).contains `T.flagOn then throwError "flagOn is set" else pure d)'
ci_cpass_env_s0() { ci_cc_files "$ci_cpass_env_pass"; }
ci_cpass_env_s1() { ci_cc_flag; }
ci_cpass_env_check() { uf_expect T.M compile question '^resolve T\.flagOn'; }
ci_cpass_env_buildfails=1

# Control: `F` gains a definition the wrapper does not read: `M` keeps. On the base `M` compiles on `extra`.
ci_hk_ctl_s0() { ci_cc_files "$(ci_hk 'throwError "flagOn is set"')"; }
ci_hk_ctl_s1() { ci_cc_f 'def other : Nat := 0'; }
ci_hk_ctl_check() { uf_expect T.M keep; }

## The plan's twin of the planted case: the body of an elaborator `B` never runs changes. `B` runs `run_a`, and its
## import evaluates every elaborator entry of `A` (`KeyedDeclsAttribute`'s `ofOLeanEntry`: `evalConstCheck`, a whole
## `const` read of `skip_a`'s declaration), so `B` compiles until the import of keyed entries asks less (s5b-keep: S5b's
## keyed tables). It also needs S5k's `decl` for `B`'s declaration use of `run_a`.
ci_run_a() {
  uf_w T/A.lean 'import Lean' 'open Lean Elab Command' 'elab "run_a" : command => logInfo "run_a"' \
    "elab \"skip_a\" : command => logInfo \"${1:-skip}\""
}
ci_run_twin_s0() {
  uf_lib; ci_run_a
  uf_w T/B.lean 'import T.A' 'run_a' 'def b0 : Nat := 0'
  uf_w T/C.lean 'import T.B' '#check b0'
  uf_w T.lean 'import T.C'
}
ci_run_twin_s1() { ci_run_a 'skip!'; }
ci_run_twin_check() { uf_expect T.B compile; }
