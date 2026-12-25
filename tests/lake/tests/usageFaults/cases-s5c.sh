#!/usr/bin/env bash
# S5c's slice of the fault suite (R5, the import callback's purity), sourced by `cases.sh` and run by `s5c/test.sh`.
# Module `E` registers one extension and `J`, which imports `E`, adds its entries. An import callback that the
# toolchain builds whole (`registerScopedEntryArrayExtension`, `registerLocalStateExtension`) records nothing at the
# import, so an importer that reads nothing of the extension keeps when `J` joins with an entry. A callback that runs
# the workspace's own code records the extension's imported entries, so an importer compiles when they change, and must:
# that code can throw on an entry (the planted case). In the attribute cases `E` instead adds an entry to the toolchain's
# attribute extension. Uses the base package of `cases.sh` (`jr_*`).

# `J`: imports `E`, then the lines `$@`.
s5c_j() { uf_w T/J.lean 'import T.E' 'open Lean' "$@"; }
# `X`: imports `A` and `E`, then the import lines `$1`.
s5c_x() { printf 'import T.A\nimport T.E\n%s\ndef x0 : Nat := 0\n' "$1" > T/X.lean; }
# The package: `E` as `s5c_e_$1` writes it, `X` importing `J` when `$3` is `J`, and `B` with the body `$2`.
s5c_files() {
  jr_package; jr_a; "s5c_e_$1"
  if [ "${3:-}" = J ]; then s5c_x 'import T.J'; else s5c_x ''; fi
  jr_b "$2"; jr_c
}

# The workspace's own generic callback, which throws on an imported entry 5.
s5c_e_throw() {
  cat > T/E.lean <<'EOF'
import Lean
open Lean
initialize thrExt : PersistentEnvExtension Nat Nat (List Nat) ←
  registerPersistentEnvExtension {
    name := `T.thrExt
    mkInitial := pure []
    addImportedFn := fun ess => do
      for es in ess do
        for e in es do
          if e == 5 then throw (IO.userError "s5c: imported entry 5 refused")
      pure []
    addEntryFn := fun s n => n :: s
    exportEntriesFn := fun s => s.reverse.toArray
  }
EOF
}
# The toolchain's scoped entry array.
s5c_e_scoped() {
  uf_w T/E.lean 'import Lean' 'open Lean' \
    'initialize sExt : ScopedEnvExtension Nat Nat (Array Nat) ← registerScopedEntryArrayExtension `T.sExt'
}
# machcsl-riscv's own form of the same extension (Linux/UnitTest/CalleeLink.lean:52-59).
s5c_e_scopedown() {
  cat > T/E.lean <<'EOF'
import Lean
open Lean
initialize sExt : ScopedEnvExtension Nat Nat (Array Nat) ←
  registerScopedEnvExtension {
    name := `T.sExt
    mkInitial := pure #[]
    ofOLeanEntry := fun _ e => pure e
    toOLeanEntry := id
    addEntry := fun s e => s.push e
  }
EOF
}
# The toolchain's extension of the module's own state, which exports its final state.
s5c_e_local() {
  uf_w T/E.lean 'import Lean' 'open Lean' \
    'initialize lExt : PersistentEnvExtension Nat Nat (Array Nat) ← registerLocalStateExtension Array.push id #[] `T.lExt'
}
# machcsl-riscv's own form of the same extension (Linux/UnitTest/CallSpecAttr.lean:22-28).
s5c_e_localown() {
  cat > T/E.lean <<'EOF'
import Lean
open Lean
initialize lExt : PersistentEnvExtension Nat Nat (Array Nat) ←
  registerPersistentEnvExtension {
    name := `T.lExt
    mkInitial := pure #[]
    addImportedFn := fun _ => pure #[]
    addEntryFn := fun s n => s.push n
    exportEntriesFn := id
  }
EOF
}
# An entry of the toolchain's attribute extension with the builder fields `$1`; its importers build the attribute
# `zzforged_parser` from it at their first lookup, or none when its builder is unknown or refuses it.
s5c_forge_entry() {
  uf_w T/E.lean 'import Lean' 'open Lean' 'run_cmd modifyEnv fun env => attributeExtension.addEntry env' \
    "  ({ $1, ref := \`zzForged }," \
    '   { ref := `zzForged, name := `zzforged_parser, descr := "forged", add := fun _ _ _ => pure () })'
}
s5c_e_forge() { s5c_forge_entry 'builderId := `zzNoBuilder, args := []'; }

# B's bodies: one that prints the size of an extension's state, one that prints the number of `J`'s entries of `lExt`,
# and one that applies `@[simp]` and logs what the lookup of `zzforged_parser` answers.
s5c_b_state() { printf 'import Lean\ndef b0 : Nat := x0\n#eval show Lean.CoreM Unit from do\n  Lean.logInfo m!"%s: {(%s.getState (← Lean.getEnv)).size}"' "$1" "$1"; }
s5c_b_mod=$'import Lean\nopen Lean\ndef b0 : Nat := x0\n#eval show CoreM Unit from do\n  let env ← getEnv\n  let some i := env.getModuleIdx? `T.J | throwError "no T.J"\n  logInfo m!"lExt of J: {(lExt.getModuleEntries env i).size}"'
s5c_b_attr=$'import Lean\nopen Lean\ndef b0 : Nat := x0\n@[simp] theorem b1 : (1 : Nat) = 1 := rfl\n#eval show CoreM Unit from do\n  match getAttributeImpl (← getEnv) `zzforged_parser with\n  | .ok _ => logInfo "zzforged_parser: found"\n  | .error e => logInfo m!"zzforged_parser: {e}"'

## The planted case. `J` is in `X`'s imports in both states and changes its entry of `thrExt` from 4 to 5, on which E's
## callback throws: X compiles (it asked `whole T.thrExt` at its import) and fails, as a clean build fails. Twin: `J`
## keeps its entry and declares a name nothing reads: X, B and C keep.
s5c_throw_s0() { s5c_files throw "$jr_b_plain" J; s5c_j 'run_cmd modifyEnv (thrExt.addEntry · 4)'; }
s5c_throw_s1() { s5c_j 'run_cmd modifyEnv (thrExt.addEntry · 5)'; }
s5c_throw_check() { uf_expect T.X compile question '^whole T\.thrExt( |$)'; }
s5c_throw_obs=T.X
s5c_throw_buildfails=1
s5c_throw_twin_s0() { s5c_throw_s0; }
s5c_throw_twin_s1() { s5c_j 'run_cmd modifyEnv (thrExt.addEntry · 4)' 'def jPlain : Nat := 1'; }
s5c_throw_twin_check() { uf_expect T.X keep; uf_keep_bc; }

## The scoped entry array. `J` joins with a global entry. `s5c_scoped_join`: B reads nothing of `sExt`: B and C keep.
## `s5c_scoped_used`: B prints the size of its state: B compiles on `whole T.sExt`. `s5c_scoped_own`: machcsl-riscv's
## own registration, whose import runs its own `addEntry`: B, which reads nothing of it, compiles on that question.
s5c_scoped_join_s0() { s5c_files scoped "$jr_b_plain"; }
s5c_scoped_join_s1() { s5c_j 'run_cmd modifyEnv (sExt.addEntry · 7)'; s5c_x 'import T.J'; }
s5c_scoped_join_check() { uf_keep_bc; }
s5c_scoped_used_s0() { s5c_files scoped "$(s5c_b_state sExt)"; }
s5c_scoped_used_s1() { s5c_scoped_join_s1; }
s5c_scoped_used_check() { uf_expect T.B compile question '^whole T\.sExt( |$)'; }
s5c_scoped_used_obs=T.B
s5c_scoped_own_s0() { s5c_files scopedown "$jr_b_plain"; }
s5c_scoped_own_s1() { s5c_scoped_join_s1; }
s5c_scoped_own_check() { uf_expect T.B compile question '^whole T\.sExt( |$)'; }

## The extension of the module's own state. `J` joins with an entry. `s5c_local_join`: B reads nothing of `lExt`;
## `s5c_local_state`: B prints the size of its state, which holds no imported entry: B and C keep in both.
## `s5c_local_mod`: `J` is imported in both states and adds a second entry; B prints the number of J's entries: B
## compiles on `modEntries T.lExt T.J`. `s5c_local_erase`: `J` adds the second entry and then takes it out of its
## state, so it exports what it exported before (its final state, as machcsl-riscv's SelfTest/DraftCallContract.lean
## erases a forged call-spec mark): B and C keep. `s5c_local_own`: machcsl-riscv's own registration: B, which reads
## nothing of it, compiles on `whole T.lExt`.
s5c_local_join_s0() { s5c_files local "$jr_b_plain"; }
s5c_local_join_s1() { s5c_j 'run_cmd modifyEnv (lExt.addEntry · 7)'; s5c_x 'import T.J'; }
s5c_local_join_check() { uf_keep_bc; }
s5c_local_state_s0() { s5c_files local "$(s5c_b_state lExt)"; }
s5c_local_state_s1() { s5c_local_join_s1; }
s5c_local_state_check() { uf_keep_bc; }
s5c_local_mod_s0() { s5c_files local "$s5c_b_mod" J; s5c_j 'run_cmd modifyEnv (lExt.addEntry · 7)'; }
s5c_local_mod_s1() { s5c_j 'run_cmd modifyEnv (lExt.addEntry · 7)' 'run_cmd modifyEnv (lExt.addEntry · 8)'; }
s5c_local_mod_check() { uf_expect T.B compile question '^modEntries T\.lExt T\.J( |$)'; }
s5c_local_mod_obs=T.B
s5c_local_erase_s0() { s5c_local_mod_s0; }
s5c_local_erase_s1() {
  s5c_j 'run_cmd modifyEnv (lExt.addEntry · 7)' 'run_cmd modifyEnv (lExt.addEntry · 8)' \
    'run_cmd modifyEnv (lExt.modifyState · (·.filter (· != 8)))'
}
s5c_local_erase_check() { uf_keep_bc; }
s5c_local_own_s0() { s5c_files localown "$jr_b_plain"; }
s5c_local_own_s1() { s5c_local_join_s1; }
s5c_local_own_check() { uf_expect T.B compile question '^whole T\.lExt( |$)'; }

## The attribute extension's import builds no attribute, and an imported entry that builds none is skipped, so every
## lookup must record the extension's entries. `E` adds an entry whose builder `zzNoBuilder` no code registers; state 1
## fixes it: builder `parserAttr` with the arguments it accepts. `s5c_attr_fix`: B applies `@[simp]` and logs its lookup
## of the fixed entry's attribute: B compiles on `whole Lean.attributeExtension`, as a clean build finds the attribute.
## Twin: B looks up no attribute: B and C keep.
s5c_attr_fix_s0() { s5c_files forge "$s5c_b_attr"; }
s5c_attr_fix_s1() { s5c_forge_entry 'builderId := `parserAttr, args := [.ofName `zzforged_parser, .ofName `zzforged]'; }
s5c_attr_fix_check() { uf_expect T.B compile question '^whole Lean\.attributeExtension( |$)'; }
s5c_attr_fix_obs=T.B
s5c_attr_fix_twin_s0() { s5c_files forge "$jr_b_plain"; }
s5c_attr_fix_twin_s1() { s5c_attr_fix_s1; }
s5c_attr_fix_twin_check() { uf_keep_bc; }

s5c_cases="s5c_throw s5c_throw_twin s5c_scoped_join s5c_scoped_used s5c_scoped_own s5c_local_join s5c_local_state
  s5c_local_mod s5c_local_erase s5c_local_own s5c_attr_fix s5c_attr_fix_twin"
