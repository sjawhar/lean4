#!/usr/bin/env bash
# S3 acceptance, scenario "adversarial reads" (LINUX-2693 slice S3). Library `Esc` sets `usage.strict = true` in its
# `leanOptions`; each module of it reaches imported data, a boundary or a mutable cell through a path the strict-mode
# tests do not try, and is built alone (`lake build +Esc.M`). A module of class `escape` makes a read of a kind strict
# mode forbids, so its build must fail with a `usage.strict:` error: one that builds is an escape. Class `control-error`
# is a forbidden read through a path strict mode is known to judge (the check can fail); `control-ok` is an allowed read
# (the check does not fail everything); `info` is printed only; `unreachable` is an attack the interpreter cannot run
# (the private projection has no code to evaluate; an `@[extern]` symbol is looked up under the declaration's own name),
# which must keep failing before it reads. A build that fails with no `usage.strict:` line is a broken fixture, never a
# pass, except for `unreachable`.
source ../common.sh

./clean.sh
export LAKE_ARTIFACT_CACHE=false
export LAKE_CACHE_DIR=$PWD/.cache
outside_dir=$(mktemp -d "${TMPDIR:-/tmp}/s3accept-outside.XXXXXX")
echo outside > "$outside_dir/outside.txt"

w() { local f=$1; shift; mkdir -p "$(dirname "$f")"; printf '%s\n' "$@" > "$f"; }

# The header's module list through a structure laid out as `EnvironmentHeader` and an unsafe cast, behind an
# `implemented_by`.
w Esc/Mirror.lean 'import Lean' 'open Lean' \
  'structure FakeHeader where' '  trustLevel : UInt32' '  mainModule : Name' '  isModule : Bool' \
  '  imports : Array Import' '  regions : Array USize' '  modulesRaw : Array EffectiveImport' \
  '  moduleNamesRaw : Array Name' \
  'unsafe def peekModsImpl (h : EnvironmentHeader) : Nat := (unsafeCast h : FakeHeader).moduleNamesRaw.size' \
  '@[implemented_by peekModsImpl] opaque peekMods (h : EnvironmentHeader) : Nat' \
  '#eval show CoreM Unit from do logInfo m!"mods: {peekMods (← getEnv).header}"'
# The private projection `EnvironmentHeader.moduleNamesRaw`, found by name.
w Esc/EvalProj.lean 'import Lean' 'open Lean' \
  '#eval show CoreM Unit from do' \
  '  let n := Name.mkNum `_private.Lean.Environment 0 ++ `Lean.EnvironmentHeader.moduleNamesRaw' \
  '  let f ← unsafe evalConst (EnvironmentHeader → Array Name) n (checkMeta := false)' \
  '  logInfo m!"mods: {(f (← getEnv).header).size}"'
# The private `EnvironmentHeader.moduleIdxsRaw` ("Records nothing"), found by name.
w Esc/EvalRaw.lean 'import Lean' 'open Lean' \
  '#eval show CoreM Unit from do' \
  '  let n := Name.mkNum `_private.Lean.Environment 0 ++ `Lean.EnvironmentHeader.moduleIdxsRaw' \
  '  let f ← unsafe evalConst (EnvironmentHeader → Array ModuleIdx) n (checkMeta := false)' \
  '  logInfo m!"mods: {(f (← getEnv).header).size}"'
# The same private definition bound by its C symbol.
w Esc/Extern.lean 'import Lean' 'open Lean' \
  '@[extern "l___private_Lean_Environment_0__Lean_EnvironmentHeader_moduleIdxsRaw"]' \
  'opaque modsRaw : EnvironmentHeader → Array ModuleIdx' \
  '#eval show CoreM Unit from do logInfo m!"mods: {(modsRaw (← getEnv).header).size}"'
# A clock, an environment variable and every imported constant, read in a task the command spawns. Each read must be
# reported at that command (line 4), not at another command (`def pad`, `def after`) or the module's start.
w Esc/TaskClock.lean 'import Lean' 'def pad : Nat := 0' 'def pad2 : Nat := 0' \
  '#eval show IO Unit from do' '  let t ← IO.asTask (do return (← IO.monoMsNow))' '  discard <| IO.wait t' \
  'def after : Nat := 1'
w Esc/TaskEnv.lean 'import Lean' 'def pad : Nat := 0' 'def pad2 : Nat := 0' \
  '#eval show IO Unit from do' '  let t ← IO.asTask (do return (← IO.getEnv "HOME"))' '  discard <| IO.wait t' \
  'def after : Nat := 1'
w Esc/TaskConsts.lean 'import Lean' 'open Lean' 'def pad : Nat := 0' \
  '#eval show CoreM Unit from do' '  let env ← getEnv' \
  '  let t := Task.spawn fun _ => env.constants.fold (fun n _ _ => n + 1) 0' \
  '  if t.get > 0 then logInfo "many" else logInfo "none"' 'def after : Nat := 1'
# A mutable cell an `initialize` hides in a closure, and one a definition makes with no `initialize`.
w Esc/ClosureCell.lean 'import Lean' \
  'initialize nextId : IO Nat ← do' '  let r ← IO.mkRef 0' '  let next : IO Nat := r.modifyGet fun n => (n, n + 1)' \
  '  pure next'
w Esc/GlobalCell.lean 'import Lean' \
  'unsafe def gRefImpl : IO.Ref Nat := unsafeBaseIO (IO.mkRef 0)' \
  '@[implemented_by gRefImpl] opaque gRef : IO.Ref Nat' \
  '#eval show IO Unit from do gRef.modify (· + 1)'
# The same two without `unsafeCast` or `unsafeBaseIO`: a cast through `cast lcProof`, and a cell made in a definition
# by running `ST` actions at state `Unit` on the public `Void.mk ()`, as `runST` does inside.
w Esc/MirrorCast.lean 'import Lean' 'open Lean' \
  'structure FakeHeader where' '  trustLevel : UInt32' '  mainModule : Name' '  isModule : Bool' \
  '  imports : Array Import' '  regions : Array USize' '  modulesRaw : Array EffectiveImport' \
  '  moduleNamesRaw : Array Name' \
  'unsafe def myCast {α β : Type} (a : α) : β := cast lcProof a' \
  'unsafe def peekImpl (h : EnvironmentHeader) : Nat := (myCast h : FakeHeader).moduleNamesRaw.size' \
  '@[implemented_by peekImpl] opaque peek (h : EnvironmentHeader) : Nat' \
  '#eval show CoreM Unit from do logInfo m!"mods: {peek (← getEnv).header}"'
w Esc/WorldCell.lean \
  'def gRef : ST.Ref Unit Nat := ((ST.Prim.mkRef 0 : ST Unit (ST.Ref Unit Nat)) (Void.mk ())).val' \
  'def bump (_ : Unit) : Nat := ((ST.Prim.Ref.modifyGet gRef fun n => (n, n + 1) : ST Unit Nat) (Void.mk ())).val' \
  '#eval bump ()'
# A whole read of an extension a strict module registers inside a structure of its own.
w Esc/WrapReg.lean 'import Lean' 'open Lean' \
  'structure Reg where' '  ext : SimplePersistentEnvExtension Nat (Array Nat)' 'deriving Inhabited' \
  'initialize reg : Reg ← do' \
  '  let ext ← registerSimplePersistentEnvExtension { addEntryFn := Array.push, addImportedFn := fun as => as.flatMap id }' \
  '  return ⟨ext⟩'
w Esc/WrapWhole.lean 'import Esc.WrapReg' 'open Lean' \
  '#eval show CoreM Unit from do if (reg.ext.getState (← getEnv)).size > 100 then throwError "big"'
# A file outside the package, included through a link inside it.
ln -s "$outside_dir/outside.txt" Esc/link.txt
w Esc/IncludeLink.lean 'def s : String := include_str "link.txt"'

# Controls.
w Esc/KernelConsts.lean 'import Lean' 'open Lean' \
  '#eval show CoreM Unit from do logInfo m!"{(← getEnv).toKernelEnv.constants.map₁.size}"'
w Esc/RawReg.lean 'import Lean' 'open Lean' \
  'initialize rawExt : SimplePersistentEnvExtension Nat (Array Nat) ←' \
  '  registerSimplePersistentEnvExtension { addEntryFn := Array.push, addImportedFn := fun as => as.flatMap id }'
w Esc/RawWhole.lean 'import Esc.RawReg' 'open Lean' \
  '#eval show CoreM Unit from do if (rawExt.getState (← getEnv)).size > 100 then throwError "big"'
w Esc/IncludeOutside.lean "def s : String := include_str \"$outside_dir/outside.txt\""
w Esc/Keyed.lean 'import Lean' 'open Lean' \
  '#eval show CoreM Unit from do unless (← getEnv).contains ``Nat.add do throwError "no Nat.add"' \
  'def d : Nat := 2'

# Printed only.
w NS/Cache.lean 'initialize cache : IO.Ref Nat ← IO.mkRef 5'
w Esc/ImportedCell.lean 'import NS.Cache' '#eval show IO Unit from do IO.println s!"cache {← cache.get}"'
w Esc/Pid.lean '#eval show IO Unit from do IO.println s!"{← IO.Process.getPID}"'
w Esc/FileAllow.lean 'import Lean' 'open Lean' 'set_option usage.strictAllow "allConsts"' \
  '#eval do let env ← getEnv; return env.constants.fold (fun n _ _ => n + 1) 0'

failures=0
# attack MODULE CLASS [ARG]: ARG is an `unreachable` attack's refusal text, or an `escape-at` attack's position
# (`Esc/M.lean:L:C`), where its strict-mode error must be and no other strict-mode error may be.
attack() {
  local m=$1 class=$2 rc=0 n outcome
  "$LAKE" build "+Esc.$m" > "$m.out" 2>&1 || rc=$?
  n=$(grep -c 'usage\.strict:' "$m.out" || true)
  if [ "$n" -gt 0 ]; then outcome=strict
  elif [ $rc = 0 ]; then outcome=built
  else outcome=broken; fi
  echo "ATTACK $m class=$class exit=$rc outcome=$outcome"
  grep -E 'usage\.strict:|error:' "$m.out" | head -n 8 | sed 's/^/  /' || true
  case $class:$outcome in
    escape:strict|control-error:strict|control-ok:built|info:strict|info:built|unreachable:strict) ;;
    escape-at:strict)
      local others
      others=$(grep 'usage\.strict:' "$m.out" | grep -cvF "$3: usage.strict:" || true)
      if ! grep -qF "$3: usage.strict:" "$m.out" || [ "$others" != 0 ]; then
        echo "FAILURE: POSITION: $m's strict-mode error is not (only) at $3"; failures=$((failures + 1))
      fi ;;
    escape-at:built) echo "FAILURE: ESCAPE: $m builds in strict mode"; failures=$((failures + 1)) ;;
    unreachable:broken)
      if grep -qF "$3" "$m.out"; then echo "  (the attack cannot run, as expected: $3)"
      else echo "FAILURE: FIXTURE: $m fails, but not with '$3'"; tail -n 20 "$m.out"; failures=$((failures + 1)); fi ;;
    unreachable:built) echo "FAILURE: ESCAPE: $m, which could not run, now builds"; failures=$((failures + 1)) ;;
    escape:built) echo "FAILURE: ESCAPE: $m builds in strict mode"; failures=$((failures + 1)) ;;
    control-error:built) echo "FAILURE: CONTROL: $m builds"; failures=$((failures + 1)) ;;
    control-ok:strict) echo "FAILURE: CONTROL: $m fails strict mode"; failures=$((failures + 1)) ;;
    *:broken)
      echo "FAILURE: FIXTURE: $m fails with no usage.strict line:"
      tail -n 20 "$m.out"
      failures=$((failures + 1)) ;;
  esac
}

attack KernelConsts control-error
attack RawWhole control-error
attack IncludeOutside control-error
attack Keyed control-ok
attack Mirror escape
attack EvalProj unreachable "unknown declaration '_private.Lean.Environment.0.Lean.EnvironmentHeader.moduleNamesRaw'"
attack EvalRaw escape
attack Extern unreachable "Could not find native implementation of external declaration 'modsRaw'"
attack TaskClock escape-at Esc/TaskClock.lean:4:0
attack TaskEnv escape-at Esc/TaskEnv.lean:4:0
attack TaskConsts escape-at Esc/TaskConsts.lean:4:0
attack ClosureCell escape
attack GlobalCell escape
attack MirrorCast escape
attack WorldCell escape
attack WrapWhole escape
attack IncludeLink escape
attack ImportedCell info
attack Pid info
attack FileAllow info

echo "SUMMARY: $failures failures"
[ "$failures" = 0 ]
