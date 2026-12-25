#!/usr/bin/env bash
# LINUX-2693 (ruling c554ea81): a reader past the seal (`Lean.sealedDataReaders`) that a compile only finds by name,
# reading its declaration, is no sealed read; one the compile runs is, whatever path runs it, as the IR interpreter
# records every declaration it resolves (`recordInterpResolved`, `src/library/ir_interpreter.cpp`).
#
# keep     a module B runs machcsl's axiom-route walk (AxiomRouteGate.lean.in, copied unchanged) from a `MetaM` root
#          at compile time, which looks up the declarations of toolchain readers by name. An edit of B's import A that
#          changes nothing B read keeps B, whose `.olean` is byte-equal to a fresh build's.
# keeprun  control: B also runs a reader it found by name (`evalConst`), so the same edit recompiles B
#          (`uncacheable:sealed`).
# Each module of the `plant` workspace runs the reader `ModuleData.entriesRaw` through one path, and must name it among
# its trace's sealed readers (MARKED), or runs none of it and must name none (UNMARKED):
#   EvalConst      MARKED    `evalConst` of the name built at run time (`T.entriesRawName`)
#   EvalConstCheck UNMARKED  `evalConstCheck` refuses the reader before it runs it: its type is no constant, as no
#                            member of S has one
#   EvalExpr       MARKED    `Meta.evalExpr` of `mkConst T.entriesRawName`
#   EvalTerm       MARKED    `Term.evalTerm` of the identifier `T.entriesRawName`
#   Eval           MARKED    `#eval` of a term that names the reader (`priv%`)
#   RunCmd         MARKED    `run_cmd` of such a term
#   ImplBy         MARKED    an opaque of the module, `@[implemented_by]` the reader, run by `run_cmd`
#   NativeDecide   MARKED    `native_decide` of a proposition that runs the reader
#   Interp         MARKED    the interpreter runs a definition of the module that calls the reader's native code
#   FindOnly       UNMARKED  `Environment.find?` of the reader's name, without running it
#   Walk           UNMARKED  the axiom-route walk of `keep`
#   Recording      UNMARKED  the same count through the recording reader `ModuleData.entries`
# MARKED requires the trace (`.qtrace`, beside the `.olean`) to name the reader, UNMARKED requires it to name none.
set -u
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
here=$(pwd)
rm -rf work && mkdir work && cd work

# sealed_readers QTRACE: the sealed readers the trace names, one per line (`../qtrace.lean`); fails when the trace
# cannot be read
sealed_readers() {
  local d
  d=$(lean --run "$here/../qtrace.lean" "$1") || return 1
  printf '%s\n' "$d" | sed -n 's/^sealed reader //p'
}
# decision FILE: B's last decision record in FILE (DECISION.json); nothing when FILE has none
decision() { grep -F '"module":"T.B"' "$1" 2> /dev/null | tail -n 1 | cut -c1-400 || true; }
READER='_private.Lean.Environment.0.Lean.ModuleData.entriesRaw'
failed=()
ws() {
  rm -rf "$1"; mkdir -p "$1/T"
  printf 'name = "t"\ndefaultTargets = ["T"]\n\n[[lean_lib]]\nname = "T"\n' > "$1/lakefile.toml"
}
# T.Names: the reader's private name, built at run time from name literals, which are no constants
names() {
  cat > "$1/T/Names.lean" <<'EOF'
import Lean
open Lean
/-- `ModuleData.entriesRaw`'s private name, built from name literals: no term of an importer names the reader. -/
def T.entriesRawName : Name := mkPrivateNameCore (`Lean ++ `Environment) (`Lean ++ `ModuleData ++ `entriesRaw)
EOF
}
WALK='/-- A `MetaM` root, as machcsl'"'"'s `SvecLensCtxLoan.checkLoanProjections` is. -/
def T.probeMeta : MetaM Unit := do
  let _ ← getConstInfo ``Nat
  pure ()
run_cmd do
  let env ← getEnv
  logInfo m!"walk from T.probeMeta clean: {(auditClean env #[``T.probeMeta] #[]) matches .ok _}"'

# keep, keeprun: DIR CASE STATE
keep_ws() {
  ws "$1"; names "$1"
  cp "$here/AxiomRouteGate.lean.in" "$1/T/Gate.lean"
  printf 'theorem T.a1 : True := trivial\n' > "$1/T/A.lean"
  [ "$3" = 1 ] && printf 'theorem T.a2 : True := trivial\n' >> "$1/T/A.lean"
  { printf 'import Lean\nimport T.Gate\nimport T.Names\nimport T.A\nopen Lean Meta LinuxMmu.UnitTest.AxiomRouteGate\n%s\n' "$WALK"
    if [ "$2" = keeprun ]; then
      cat <<'EOF'
run_cmd do
  let env ← getEnv
  let f ← unsafe evalConst (ModuleData → Array (Name × Array EnvExtensionEntry)) T.entriesRawName
  logInfo m!"entries of the first module: {(f env.header.moduleData[0]!).size}"
EOF
    fi
  } > "$1/T/B.lean"
  printf 'import T.B\n' > "$1/T.lean"
}
run_keep() {
  local c=$1 rc
  keep_ws "$c" "$c" 0
  rc=0; (cd "$c" && $LAKE build -v T) > "$c-s0.out" 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || { cat "$c-s0.out"; echo "SEAL-FOUND[$c]: INVALID: state 0 failed"; failed+=("$c"); return; }
  printf 'theorem T.a2 : True := trivial\n' >> "$c/T/A.lean"
  rc=0; (cd "$c" && LAKE_USAGE_DECISIONS="$PWD/../$c-s1.dec.jsonl" $LAKE build -v T) > "$c-s1.out" 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || { cat "$c-s1.out"; echo "SEAL-FOUND[$c]: INVALID: state 1 failed"; failed+=("$c"); return; }
  keep_ws "$c-r1" "$c" 1
  rc=0; (cd "$c-r1" && $LAKE build -v T) > "$c-r1.out" 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || { cat "$c-r1.out"; echo "SEAL-FOUND[$c]: INVALID: the fresh build of state 1 failed"; failed+=("$c"); return; }
  local decision sealed same=no
  decision=$(decision "$c-s1.dec.jsonl")
  sealed=$(sealed_readers "$c/.lake/build/lib/lean/T/B.qtrace" | tr '\n' ' ') || sealed='(no trace)'
  cmp -s "$c/.lake/build/lib/lean/T/B.olean" "$c-r1/.lake/build/lib/lean/T/B.olean" && same=yes
  if ! grep -qE 'Built T\.A\b' "$c-s1.out"; then
    echo "SEAL-FOUND[$c]: INVALID: state 1 did not recompile T.A, so the edit did not reach the build"; failed+=("$c")
  elif [ "$c" = keep ]; then
    if ! grep -qE 'Built T\.B\b' "$c-s1.out" && [ "$same" = yes ]; then
      echo "SEAL-FOUND[$c]: KEPT: B kept, its .olean byte-equal to a fresh build's; sealed readers: $sealed; $decision"
    else
      echo "SEAL-FOUND[$c]: FAIL: B recompiled or differs from a fresh build (olean equal: $same); sealed readers: $sealed; $decision"
      failed+=("$c")
    fi
  elif grep -qE 'Built T\.B\b' "$c-s1.out" && printf '%s\n' "$sealed" | grep -qF "$READER" &&
      printf '%s' "$decision" | grep -qF '"rule":"uncacheable"' && printf '%s' "$decision" | grep -qF '"flag":"sealed"'; then
    echo "SEAL-FOUND[$c]: RECOMPILED: B runs the reader it found, so the edit recompiles it; $decision"
  else
    echo "SEAL-FOUND[$c]: FAIL: B was kept, or its trace does not name $READER; sealed readers: $sealed; $decision"
    failed+=("$c")
  fi
}
run_keep keep
run_keep keeprun

# plant: each module runs the reader through one path, or none
ws plant; names plant
cp "$here/AxiomRouteGate.lean.in" plant/T/Gate.lean
cp "$here/OpenPrivate.lean.in" plant/T/OpenPrivate.lean
cat > plant/T/Priv.lean <<'EOF'
import Lean
open Lean Elab Term in
/-- `priv% M N`: the private declaration `N` of module `M`, by its private name. -/
elab "priv% " m:ident n:ident : term =>
  elabTerm (mkIdent (mkPrivateNameCore m.getId.eraseMacroScopes n.getId.eraseMacroScopes)) none
EOF
TY='(ModuleData → Array (Name × Array EnvExtensionEntry))'
plant() { printf 'import Lean\nimport T.Names\nimport T.Priv\nopen Lean Elab Command Meta\n%s\n' "$2" > "plant/T/$1.lean"; }
plant EvalConst "run_cmd do
  let env ← getEnv
  let f ← unsafe evalConst $TY T.entriesRawName
  logInfo m!\"{(f env.header.moduleData[0]!).size}\""
plant EvalConstCheck "run_cmd do
  try
    let f ← unsafe evalConstCheck $TY \`\`ModuleData T.entriesRawName
    let env ← getEnv
    logInfo m!\"ran: {(f env.header.moduleData[0]!).size}\"
  catch e => logInfo m!\"refused: {e.toMessageData}\""
plant EvalExpr "run_cmd liftTermElabM do
  let env ← getEnv
  let ty ← inferType (mkConst T.entriesRawName)
  let f ← unsafe evalExpr $TY ty (mkConst T.entriesRawName)
  logInfo m!\"{(f env.header.moduleData[0]!).size}\""
plant EvalTerm "run_cmd liftTermElabM do
  let env ← getEnv
  let ty ← inferType (mkConst T.entriesRawName)
  let f ← unsafe Term.evalTerm $TY ty (mkIdent T.entriesRawName)
  logInfo m!\"{(f env.header.moduleData[0]!).size}\""
plant Eval '#eval show CoreM Nat from do
  let env ← getEnv
  return ((priv% Lean.Environment Lean.ModuleData.entriesRaw) env.header.moduleData[0]!).size'
plant RunCmd 'run_cmd do
  let env ← getEnv
  logInfo m!"{((priv% Lean.Environment Lean.ModuleData.entriesRaw) env.header.moduleData[0]!).size}"'
printf 'import Lean\nimport T.OpenPrivate\nopen Lean\nopen private ModuleData.entriesRaw from Lean.Environment\n%s\n' \
  "/-- The entries of a module datum, run by the reader. -/
@[implemented_by ModuleData.entriesRaw] opaque T.ents : $TY
run_cmd do
  let env ← getEnv
  logInfo m!\"{(T.ents env.header.moduleData[0]!).size}\"" > plant/T/ImplBy.lean
plant NativeDecide 'example : ((priv% Lean.Environment Lean.ModuleData.entriesRaw) default).size = 0 := by native_decide'
plant Interp '/-- Calls the reader, whose code is native, from code the interpreter runs. -/
def T.cnt (m : ModuleData) : Nat := ((priv% Lean.Environment Lean.ModuleData.entriesRaw) m).size
run_cmd do
  let env ← getEnv
  logInfo m!"{T.cnt env.header.moduleData[0]!}"'
plant FindOnly 'run_cmd do
  let env ← getEnv
  logInfo m!"found: {(env.find? T.entriesRawName).isSome}"'
printf 'import Lean\nimport T.Gate\nopen Lean Meta LinuxMmu.UnitTest.AxiomRouteGate\n%s\n' "$WALK" > plant/T/Walk.lean
plant Recording 'run_cmd do
  let env ← getEnv
  logInfo m!"{(env.header.moduleData[0]!).entries.size}"'
marked="EvalConst EvalExpr EvalTerm Eval RunCmd ImplBy NativeDecide Interp"
unmarked="EvalConstCheck FindOnly Walk Recording"
{ for m in $marked $unmarked; do printf 'import T.%s\n' "$m"; done; } > plant/T.lean
rc=0; (cd plant && $LAKE build -v T) > plant.out 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
  cat plant.out; echo "SEAL-FOUND[plant]: INVALID: the build failed (exit $rc)"; failed+=(plant)
else
  grep -E '^info: \./T/' plant.out
  for m in $marked $unmarked; do
    sealed=$(sealed_readers "plant/.lake/build/lib/lean/T/$m.qtrace") ||
      { echo "SEAL-FOUND[$m]: INVALID: no trace"; failed+=("$m"); continue; }
    want=UNMARKED
    case " $marked " in *" $m "*) want=MARKED ;; esac
    # MARKED: the trace names the reader it ran; UNMARKED: it names no reader at all
    got=OTHER
    [ -z "$sealed" ] && got=UNMARKED
    printf '%s\n' "$sealed" | grep -qxF "$READER" && got=MARKED
    echo "SEAL-FOUND[$m]: $got (requires $want): sealed readers: $(printf '%s' "$sealed" | tr '\n' ' ')"
    [ "$got" = "$want" ] || failed+=("$m")
  done
  # the refusal is the reason EvalConstCheck runs nothing
  grep -qE "T/EvalConstCheck\.lean.*refused: .*unexpected type" plant.out ||
    { echo "SEAL-FOUND[EvalConstCheck]: INVALID: evalConstCheck did not refuse the reader"; failed+=(EvalConstCheck); }
fi
[ "${#failed[@]}" -eq 0 ] || { echo "SEAL-FOUND-SUMMARY: FAIL: ${failed[*]}"; exit 1; }
echo "SEAL-FOUND-SUMMARY: ok"
