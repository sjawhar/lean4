#!/usr/bin/env bash
# LINUX-2693: reads made after the usage writer's snapshot of the recorded reads. The writer marks the snapshot
# (`Lean.markUsageSnapshot`) before it reads the used names; a read that another thread records anew after that (a task
# the compile started that outlives its commands) is one the record does not hold, so the module's usage record is
# removed, and Lake keeps neither the module nor an importer of it. The writer no longer runs a workspace's key function
# after the snapshot either: a registration whose key is its own gets the strict policy, without the key. The cases are
# the red-team lane codeexec's (codeexec-02, -03); each but the control kept a stale N on the first sealed-reads round
# (86e72731f7).
#
# Cases (CASES, default all), each with the outcome it requires:
#   bgtask     NO GAP  N's `#eval` starts a dedicated task that waits for N's `.resolved` (written after the snapshot),
#                      then prints the count of M's extension entries through the recording reader
#                      `EnvironmentHeader.moduleData`/`ModuleData.entries`; N declares PAD theorems so that the writer's
#                      work after `.resolved` lasts long enough for the task to print. The edit gives M a `@[simp]`
#                      theorem (more entries). The race can be lost: a build that prints nothing is INVALID
#   bgtaskctl  NO GAP  control: the task reads at once, and the `#eval` waits for it, before the snapshot
#   postsnap   KEPT    K registers an extension declared declaration-keyed with a key function of its own, which prints
#                      the same count through an environment N hands it (`unsafeBaseIO`); N records a read of the key,
#                      so that the key would run only in the writer, after the snapshot. The writer no longer runs it, so
#                      N prints nothing of M, and the edit keeps N
: "${CASES=bgtask bgtaskctl postsnap}"
: "${PAD=800}"
here=$(cd "$(dirname "$0")" && pwd)

required() { case "$1" in postsnap) echo KEPT ;; *) echo "NO GAP" ;; esac; }
# Only a compile that writes its usage record has a `.resolved` to wait for, or runs the writer
fresh_cutoff() { echo true; }

extract() {
  case "$1" in
    bgtask*) grep -oE 'BGTASK entries of T\.M: [0-9]+' | tail -n 1 ;;
    postsnap) grep -oE 'POSTSNAP entries of T\.M: [0-9]+' | tail -n 1 ;;
  esac
}

K_POSTSNAP='import Lean
open Lean Elab Command

namespace T

/-- The environment of the module that reads, which its `#eval` sets; `none` in every other module. -/
initialize envRef : IO.Ref (Option Environment) ← IO.mkRef none

/-- `envRef`'"'"'s value, from pure code. -/
unsafe def readEnvImpl (_ : Unit) : Option Environment := unsafeBaseIO do envRef.get

@[never_extract, implemented_by readEnvImpl]
opaque readEnv (u : Unit) : Option Environment

/-- The number of extension entries of module `T.M`, through the recording reader. -/
def countM (env : Environment) : Nat :=
  match env.getModuleIdx? `T.M with
  | some i => (env.header.moduleData[i.toNat]!).entries.foldl (fun n e => n + e.2.size) 0
  | none => 0

/-- The key of an entry: the name itself. With the reader'"'"'s environment handed over, it prints `countM`. -/
def postKey (n : Name) : Name :=
  match readEnv () with
  | some env => dbgTrace s!"POSTSNAP entries of T.M: {countM env}" fun _ => n
  | none => n

initialize kExt : SimplePersistentEnvExtension Name (Array Name) ←
  registerSimplePersistentEnvExtensionWithPolicy (usagePolicy := { declKeyed := true })
    (entryKey? := some postKey)
    { name := `T.kExt
      addEntryFn := Array.push
      addImportedFn := fun es => es.foldl (· ++ ·) #[] }

end T

elab "k_add " n:ident : command =>
  modifyEnv fun env => PersistentEnvExtension.addEntry T.kExt env n.getId
'

mk() {
  pkg "$1"
  case "$2" in
    bgtask*)
      printf 'theorem T.m1 : True := trivial\n' > "$1/T/M.lean"
      local wait join=''
      if [ "$2" = bgtaskctl ]; then
        wait='pure ()'
        join='
  discard <| IO.wait t'
      else
        wait='repeat
      if (← marker.pathExists) then break
      IO.sleep 1'
      fi
      cat > "$1/T/N.lean" <<EOF
import Lean
import T.M
open Lean Elab Command

/-- The number of extension entries of module \`T.M\`, through the recording reader. -/
def T.countM (env : Environment) : Nat :=
  match env.getModuleIdx? \`T.M with
  | some i => (env.header.moduleData[i.toNat]!).entries.foldl (fun n e => n + e.2.size) 0
  | none => 0

-- Own declarations, so that the usage writer's work after \`.resolved\` takes a while.
run_cmd do
  for k in [0:$PAD] do
    elabCommand (← \`(theorem \$(mkIdent (Name.mkSimple s!"pad{k}")) : True := trivial))

#eval show CoreM Unit from do
  let env ← getEnv
  let marker : System.FilePath := ".lake/build/lib/lean/T/N.resolved"
  let t ← IO.asTask (prio := .dedicated) do
    $wait
    IO.println s!"BGTASK entries of T.M: {T.countM env}"
    (← IO.getStdout).flush
  Runtime.forget t$join
EOF
      ;;
    postsnap)
      printf '%s' "$K_POSTSNAP" > "$1/T/K.lean"
      printf 'import T.K\ntheorem T.m1 : True := trivial\nk_add T.m1\n' > "$1/T/M.lean"
      cat > "$1/T/N.lean" <<'EOF'
import T.K
import T.M
open Lean
#eval show CoreM Unit from do
  T.envRef.set (some (← getEnv))
  IO.println s!"noted {noteUsageDecl `T.kExt `T.m1 (7 : Nat)}"
EOF
      ;;
  esac
  [ "$3" = 1 ] && edit "$1" "$2"
  return 0
}

edit() { printf '@[simp] theorem T.m2 : True := trivial\n' >> "$1/T/M.lean"; }

. "$here/../usageCutoffExtPolicy/harness.sh"
# shellcheck disable=SC2086
run_all $CASES
