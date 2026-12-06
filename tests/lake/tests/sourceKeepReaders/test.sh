#!/usr/bin/env bash
# LINUX-2676: exercised string, trivia, position, file, process and compactor readers.
source ../sourceKeep/compare.sh

reader_fixture() {
  local item=$1
  local imports='import Lean' body term=answer
  case $item in
    notation)
      body=$'notation "rAnswer" =>\n  -- red\n  (7 : Nat)\ndef answer := rAnswer' ;;
    macro)
      body=$'macro "rAnswer" : term =>\n  -- red\n  `(let n := (7 : Nat); n)\ndef answer := rAnswer' ;;
    example)
      body=$'example : Nat :=\n  -- red\n  by exact 7\ndef answer := 7' ;;
    deprecated-import)
      imports=$'import Lean\nimport T.Old -- deprecated_module: ignore'
      printf '%s\n' '/-! LINUX-2676: Deprecation fixture. -/' 'def fromOld := 7' \
        'deprecated_module "deprecated-import reader" (since := "2026-01-01")' > T/Old.lean
      body='def answer := fromOld' ;;
    assert)
      body=$'def answer (n : Nat) : Nat := assert! (n /- red -/ > 0); n'
      term='answer 7' ;;
    register-try)
      imports='import Lean.Elab.Tactic.Try'
      body=$'register_try?_tactic exact /- red -/ True.intro\ndef answer := 7' ;;
    message)
      body=$(cat <<'LEAN'
open Lean Elab Command in
elab "#report" t:term : command => do
  let some text := t.raw.reprint | throwError "cannot reprint original syntax"
  logInfo m!"read-message: {text.trimAscii}"
#report (3 /- red -/ + 4)
def answer := 7
LEAN
) ;;
    verso)
      body=$'set_option doc.verso true\n/-- A docstring with `/- red -/` as literal content. -/\ndef answer := 7' ;;
    hint)
      body=$(cat <<'LEAN'
open Lean Elab Command in
elab "#suggest" t:term : command => do
  let hint ← liftCoreM <| MessageData.hint "Replace the term." #[{
    suggestion := .string "7", span? := some t.raw, diffGranularity := .char }]
  logInfo hint
#suggest (3 /- red -/ + 4)
def answer := 7
LEAN
) ;;
    column) body='/- red -/ def answer := 7' ;;
    include-str)
      body=$'-- red\ndef answer := include_str "B.lean"'
      term='answer.contains "-- tan"' ;;
    read-file)
      body=$'-- red\n#eval do\n  let text ← IO.FS.readFile "./T/../T/B.lean"\n  IO.println (text.contains ("-- " ++ "tan"))\ndef answer := 7' ;;
    spawn)
      body=$'-- red\n#eval do\n  let child ← IO.Process.spawn {cmd := "cat", args := #["T/B.lean"], stdout := .piped}\n  let text ← child.stdout.readToEnd\n  if (← child.wait) != 0 then throw (IO.userError "cat failed")\n  IO.println (text.contains ("-- " ++ "tan"))\ndef answer := 7' ;;
    compact)
      imports='import T.SyntaxStore'
      cat > T/SyntaxStore.lean <<'LEAN'
import Lean
/-! LINUX-2676: An extension whose exported payload includes original syntax. -/
open Lean Elab Command
initialize savedSyntax : SimplePersistentEnvExtension Syntax (Array Syntax) ←
  registerSimplePersistentEnvExtension {
    addImportedFn := fun entries => entries.foldl (· ++ ·) #[]
    addEntryFn := Array.push
  }
elab "#save_original" t:term : command =>
  modifyEnv fun env => savedSyntax.addEntry env t.raw
LEAN
      body=$'#save_original (3 /- red -/ + 4)\ndef answer := 7' ;;
    linebreak)
      body=$(cat <<'LEAN'
macro "two_steps" a:tactic linebreak b:tactic : tactic => `(tactic| first | $a; $b)
def answer : Nat := by
  two_steps skip
  -- red
  exact 7
LEAN
) ;;
    by) body=$'def answer : Nat := by\n  -- red\n  exact 7' ;;
    *) return 2 ;;
  esac
  printf '%s\n' "$imports" '/-! LINUX-2676: Exercise one source reader. -/' "$body" > T/B.lean
  printf '%s\n' 'import T.B' '/-! LINUX-2676: Use the reader fixture. -/' "def result := $term" > T/A.lean
  if [[ $item == compact ]]; then
    cat > Check.lean <<'LEAN'
import T.A
/-! LINUX-2676: Read the original syntax back from the compiled extension. -/
open Lean Elab Command in
#eval show CommandElabM Unit from do
  let #[original] := savedSyntax.getState (← getEnv) | throwError "original syntax was not serialized"
  let some text := original.reprint | throwError "serialized syntax has no text"
  IO.println text.trimAscii
LEAN
  else
    printf '%s\n' 'import T.A' '/-! LINUX-2676: Observe the built importer. -/' '#eval IO.println result' > Check.lean
  fi
}

register_try_followup() {
  # A third spelling changes B's recorded tactic from both earlier inputs.
  replace_once T/B.lean '/- tan -/' '/- sky -/'
}

reader_edit() {
  local item=$1 reason=$2
  reader_fixture "$item"
  seed T.A
  local old='red' new='tan'
  case $item in
    deprecated-import)
      old='deprecated_module: ignore'; new='deprecated_module: IGNORE'
      no_match_text 'deprecated-import reader' "$CASE/seed.log" ;;
    message) match_text 'read-message: (3 /- red -/ + 4)' "$CASE/seed.log" ;;
    include-str)
      observe "$CASE/old.obs"
      test "$(cat "$CASE/old.obs")" = false ;;
    read-file|spawn) match_pat '^info: T[/\\]B\.lean:.*false' "$CASE/seed.log" ;;
    compact)
      observe "$CASE/old.obs"
      test "$(cat "$CASE/old.obs")" = '(3 /- red -/ + 4)' ;;
  esac
  case $item in
    include-str|read-file|spawn|by|example|linebreak|macro|notation) old='-- red'; new='-- tan' ;;
    assert|column|compact|hint|message|register-try|verso) old='/- red -/'; new='/- tan -/' ;;
  esac
  replace_once T/B.lean "$old" "$new"
  build_edit T.A
  check test "$BUILD_RC" = 0
  if [[ $reason == kept ]]; then
    check_keep
    if [[ $BASELINE == 1 && $item == macro && $BUILD_RC == 0 ]] &&
      grep -qE 'Built T\.A([ :()]|$)' "$CASE/edit.log"; then
      echo "EXPECTED BASELINE FAILURE $ROW: importer T.A also rebuilt"
      BASELINE_MISSES=1
    else
      check_no_build A
    fi
  else
    check_action Built
    check_verdict "$reason"
  fi
  case $item in
    deprecated-import) check match_text 'deprecated-import reader' "$CASE/edit.log" ;;
    message) check match_text 'read-message: (3 /- tan -/ + 4)' "$CASE/edit.log" ;;
    read-file|spawn) check match_pat '^info: T[/\\]B\.lean:.*true' "$CASE/edit.log" ;;
  esac
  if [[ $item == register-try ]]; then
    compare_fresh --repeat-import-cutoff register_try_followup T.A
  else
    compare_fresh T.A
  fi
  case $item in
    include-str) check test "$(cat "$CASE/edit.obs")" = true ;;
    compact) check test "$(cat "$CASE/edit.obs")" = '(3 /- tan -/ + 4)' ;;
  esac
}

# R-0's own-file metadata and symlinkMetadata rows live in sourceKeepBattery.
while IFS='|' read -r item reason; do
  run_row "R-0-$item" reader_edit "$item" "$reason"
done <<'ROWS'
notation|kept
macro|kept
example|kept
deprecated-import|changed retained bytes
assert|changed retained bytes
register-try|changed retained bytes
message|changed retained bytes
verso|changed retained bytes
hint|changed retained bytes
column|changed retained bytes
include-str|whole
read-file|whole
spawn|whole
compact|whole
linebreak|kept
by|kept
ROWS
finish_rows
