#!/usr/bin/env bash
# LINUX-2676: position-bearing compiler outputs, with one importer per fixture.
source ../sourceKeep/compare.sh

position_fixture() {
  local item=$1 term=answer
  printf '%s\n' 'import Lean' '/-! LINUX-2676: Position inventory. -/' '-- red' > T/B.lean
  case $item in
    range) echo 'def answer : Nat := 7' >> T/B.lean ;;
    module-doc)
      printf '%s\n' '/-! The module document starts here. -/' 'def answer := 7' >> T/B.lean ;;
    lint)
      printf '%s\n' 'set_option linter.unusedVariables true' 'def answer (unused : Nat) : Nat := 7' >> T/B.lean
      term='answer 0' ;;
    sorry) echo 'def answer : Nat := sorry' >> T/B.lean ;;
    panic) echo 'def answer (n : Nat) : Nat := if n == 0 then panic! "position" else n' >> T/B.lean
      term='answer 7' ;;
    unreachable) echo 'def answer (n : Nat) : Nat := if n == 0 then unreachable! else n' >> T/B.lean
      term='answer 7' ;;
    assert) echo 'def answer (n : Nat) : Nat := assert! n > 0; n' >> T/B.lean
      term='answer 7' ;;
    reference) echo 'def answer : Nat := Nat.succ 6' >> T/B.lean ;;
    message)
      printf '%s\n' 'def answer := 7' '#eval IO.println "position marker"' >> T/B.lean ;;
    guard)
      cat >> T/B.lean <<'LEAN'
open Lean Elab Command in
elab "#fixture_position" : command => do
  let some offset := (← getRef).getPos? | throwError "expected an original position"
  let pos := (← getFileMap).toPosition offset
  logInfo m!"fixture:{pos.line}:{pos.column}"
def answer := 7
LEAN
      local line=$(( $(wc -l < T/B.lean) + 3 ))
      printf '/-- info: fixture:%s:0 -/\n#guard_msgs in\n#fixture_position\n' "$line" >> T/B.lean ;;
    idbg)
      cat >> T/B.lean <<'LEAN'
def idbgProbe (n : Nat) : IO Unit := do
  idbg n + 1
def answer := 7
LEAN
      ;;
    *) return 2 ;;
  esac
  printf '%s\n' 'import T.B' '/-! LINUX-2676: Compile a reference to the position fixture. -/' \
    "def result := $term" > T/I.lean
  printf '%s\n' 'import T.I' '/-! LINUX-2676: Read the importer without running its traps. -/' \
    '#check result' > Check.lean
}

position_edit() {
  local item=$1 edit=$2 importer=$3
  position_fixture "$item"
  seed T.I
  case $edit in
    a) replace_once T/B.lean '-- red' $'-- added\n-- red' ;;
    b) replace_once T/B.lean '-- red' '-- tan' ;;
    c) replace_once T/B.lean '-- red' '-- longer' ;;
    *) return 2 ;;
  esac
  build_edit T.I
  if [[ $item == guard && $edit == a ]]; then
    # Its expected message includes the old positions. Moving it makes the
    # guard fail, so there is no resulting B to import.
    check test "$BUILD_RC" = 1
    check_action Building
    check match_text 'fixture:' "$CASE/edit.log"
    check_verdict length
  elif [[ $item == idbg ]]; then
    # elabIdbgCore resolves its own source path to compute the debugger site ID,
    # which marks the whole file as read.
    check test "$BUILD_RC" = 0
    check_action Built
    check_verdict 'whole: own file'
    if [[ $edit == a || $edit == b ]]; then
      check_no_build I
    fi
  else
    check test "$BUILD_RC" = 0
    if [[ $edit == b ]]; then
      check_keep
      check_no_build I
    else
      check_action Built
      check_verdict length
      if [[ $edit == a ]]; then
        case $importer in
          built) check_action Built I ;;
          kept) check_no_build I ;;
          *) return 2 ;;
        esac
      fi
    fi
  fi
  compare_fresh T.I
  if [[ $item == guard && $edit == a ]]; then
    check match_pat '^error: T[/\\]B\.lean:[0-9]+:[0-9]+: ' "$CASE/fresh.log"
  fi
}

# The item list is the inventory. Every item is initialized in position_fixture
# and is exercised in all three states.
while read -r item importer; do
  for edit in a b c; do
    run_row "P-0-$item-$edit" position_edit "$item" "$edit" "$importer"
  done
done <<'ROWS'
range kept
module-doc kept
lint kept
sorry built
panic built
unreachable built
assert built
reference kept
message kept
guard kept
idbg kept
ROWS
finish_rows
