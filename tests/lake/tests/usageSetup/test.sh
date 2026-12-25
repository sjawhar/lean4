#!/usr/bin/env bash
source ../common.sh

./clean.sh
# the commands below run `$LAKE` in `sh -c`
export LAKE

#---
# `lake usage-setup`: the setup plans of the usage cutoff's planner (LINUX-2693; the re-plan's item 1.3). The workspace
# is planned as two units, `A` (`P1`, `P2`, `Meta`) and `B` (`Main`, `Shadow`, `Gen`), and each plan is compared with
# the `setup.json` that Lake's own build wrote (`parity.py`).
#---

copy_to_work lakefile.lean parity.py records.py bind.py
printf 'def p1 := 1\n' > P1.lean
printf 'def p2 := 1\n' > P2.lean
mkdir -p Meta Main
printf 'import P1\ndef a := p1\n' > Meta/A.lean
printf 'import P2\ndef b := p2\n' > Meta/B.lean
printf 'def c := 1\n' > Meta/C.lean
printf 'import Meta.C\ndef x := c\n' > Main/X.lean
printf 'module\npublic def ma := 1\n' > Main/MA.lean
printf 'module\nimport all Main.MA\npublic def mb := 2\n' > Main/MB.lean
printf 'import Main.X\ndef s := x\n' > Main/S.lean
printf 'import Gen.G\ndef w := g\n' > Main/W.lean
printf 'import Std.Data.HashMap.Basic\ndef t := 1\n' > Main/T.lean
SRC_A="P1.lean=P1 P2.lean=P2 Meta/A.lean=Meta.A Meta/B.lean=Meta.B Meta/C.lean=Meta.C"
SRC_B="Main/X.lean=Main.X Main/MA.lean=Main.MA Main/MB.lean=Main.MB Main/S.lean=Main.S Main/W.lean=Main.W"
SRC_B="$SRC_B Main/T.lean=Main.T .lake/gen/Gen/G.lean=Gen.G"
paths() { for e in $1; do printf '%s ' "${e%%=*}"; done; }
mkdir -p empty

echo "# TEST: before generation, the generated source has no header record, and planning fails closed"
test_fails usage-header hdrPre $(paths "$SRC_B")
test_exp ! -e hdrPre
test_run usage-header hdrPre $(paths "${SRC_B% .lake/gen/Gen/G.lean=Gen.G}")
test_cmd sh -c '"$LAKE" usage-config > config0.json'
test_cmd sh -c '"$LAKE" usage-toolchain > inventory0.json'
test_cmd python3 records.py manifest manB0.json $SRC_B
test_err 'record-missing' usage-setup config0.json inventory0.json manB0.json hdrPre empty empty outPre
test_exp ! -e outPre
# a manifest of every source that exists before generation has no Gen.G: the plan of Main.W, which imports it, is
# refused, and the reason names Gen.G's library and the command that runs its needs; that command generates it
test_run usage-header hdrPreAll $(paths "$SRC_A") $(paths "${SRC_B% .lake/gen/Gen/G.lean=Gen.G}")
test_cmd python3 records.py manifest manAB0.json $SRC_A ${SRC_B% .lake/gen/Gen/G.lean=Gen.G}
test_err 'no summary of Gen.G, which Main.W imports: it is a module of the library test/Gen' \
  usage-setup config0.json inventory0.json manAB0.json hdrPreAll empty empty outPreN
test_err 'lake build @test/Gen:extraDep' \
  usage-setup config0.json inventory0.json manAB0.json hdrPreAll empty empty outPreN
test_exp ! -e outPreN
test_run build @test/Gen:extraDep
test_exp -f .lake/gen/Gen/G.lean

echo "# TEST: Lake's own build, each module through Lake's resolver (a library build would also build its glob's
# modules that another library owns)"
test_run build +P1 +P2 +Meta.A +Meta.B +Meta.C +Main.X +Main.MA +Main.MB +Main.S +Main.W +Main.T +Gen.G

echo "# TEST: the records, and the plans of both units"
test_cmd sh -c '"$LAKE" usage-config > config.json'
test_cmd sh -c '"$LAKE" usage-toolchain > inventory.json'
test_cmd python3 records.py manifest manA.json $SRC_A
test_cmd python3 records.py manifest manB.json $SRC_B
test_run usage-header hdrA $(paths "$SRC_A")
test_run usage-header hdrB $(paths "$SRC_B")
test_run usage-setup config.json inventory.json manA.json hdrA empty empty outA
test_run usage-setup config.json inventory.json manB.json hdrB outA/summaries outA/libraries outB
test_exp -f outA/plans/Meta.A.json
test_exp -f outB/plans/Main.X.json

echo "# TEST: every plan matches Lake's setup"
test_cmd python3 parity.py outA/plans config.json .
test_cmd python3 parity.py outB/plans config.json .
# the generated module, its importer, the shadowed module and the module files are among them
test_cmd python3 parity.py outB/plans config.json . Gen.G Main.W Main.S Main.MB Main.T

# Lake's own shared library goes first among a plan's plugins on macOS only: on Linux the loader finds it through the
# toolchain's `lib/lean` on the compile's `LD_LIBRARY_PATH` (C3), as Lake's own setups have it (parity above)
if [ "$UNAME" = Darwin ]; then LAKE_SHARED='Lake_shared '; else LAKE_SHARED=; fi

echo "# TEST: on Linux no plan loads Lake's shared library (C3)"
if [ "$UNAME" != Darwin ]; then
  test_cmd python3 -c "import glob, json, sys
plans = glob.glob('outA/plans/*.json') + glob.glob('outB/plans/*.json')
loads = [r for f in plans for r in json.load(open(f)).get('loads', {}).get('plugins', [])]
sys.exit(0 if plans and loads and not any(r.get('kind') == 'lakeShared' for r in loads) else 1)"
fi

echo "# TEST: Main.X loads Meta's shared library after P1's and P2's (plugins), in Meta's dep order"
test_cmd_out "plugins: ${LAKE_SHARED}P1 P2" python3 records.py loads outB/plans Main.X
test_cmd_out 'dynlibs: Meta' python3 records.py loads outB/plans Main.X

echo "# TEST: eligibility, the rule the build applies (UsagePlan.usageEligible): a module-system file is eligible (the"
echo "# module-file cutoff), a module of a precompileModules library is refused"
test_cmd python3 -c "import json,sys; sys.exit(0 if json.load(open('outB/plans/Main.MA.json'))['eligible'] is True else 1)"
test_cmd python3 -c "import json,sys; sys.exit(0 if json.load(open('outB/plans/Main.MB.json'))['eligible'] is True else 1)"
test_cmd python3 -c "import json,sys; e=json.load(open('outA/plans/Meta.A.json'))['eligible']; \
sys.exit(0 if isinstance(e, dict) and e.get('rule') == 'precompile-modules' else 1)"

echo "# TEST: unit B without Meta's library record refuses Main.X's shared libraries, with a structured reason"
test_run usage-setup config.json inventory.json manB.json hdrB outA/summaries empty outNoLib
test_cmd_out 'dynlib-order' cat outNoLib/plans/Main.X.json

echo "# TEST: control: Meta's deps swapped in its record change Main.X's planned order, and parity fails"
test_cmd python3 records.py swap-deps outA/libraries Meta libsSwapped
test_run usage-setup config.json inventory.json manB.json hdrB outA/summaries libsSwapped outSwapped
test_cmd_out "plugins: ${LAKE_SHARED}P2 P1" python3 records.py loads outSwapped/plans Main.X
test_cmd_fails python3 parity.py outSwapped/plans config.json . Main.X

echo "# TEST: a header edit in a Meta module that Main.X does not reach changes Meta's record; a body edit does not"
ls outA/libraries > libs.0
printf 'def c2 := 2\n' >> Meta/C.lean
rm -rf hdrA outA2 && test_run usage-header hdrA $(paths "$SRC_A")
test_run usage-setup config.json inventory.json manA.json hdrA empty empty outA2
ls outA2/libraries > libs.1
test_cmd diff libs.0 libs.1
printf 'import P1\nimport P2\ndef b := p2\n' > Meta/B.lean
rm -rf hdrA outA3 && test_run usage-header hdrA $(paths "$SRC_A")
test_run usage-setup config.json inventory.json manA.json hdrA empty empty outA3
ls outA3/libraries > libs.2
test_cmd_fails diff libs.0 libs.2
# the deps themselves are unchanged: the record changed through its modules' summaries
test_cmd sh -c "python3 -c \"import json,os; d='outA3/libraries'; print([json.load(open(os.path.join(d,f)))['deps'] for f in os.listdir(d) if json.load(open(os.path.join(d,f)))['library']['library']==['Meta']])\" > deps.2"
test_cmd sh -c "python3 -c \"import json,os; d='outA/libraries'; print([json.load(open(os.path.join(d,f)))['deps'] for f in os.listdir(d) if json.load(open(os.path.join(d,f)))['library']['library']==['Meta']])\" > deps.0"
test_cmd diff deps.0 deps.2

echo "# TEST: every setup written from its plan (lake usage-setup-file) is byte-identical to Lake's"
WS=$(pwd -P)
SYSROOT=$("$LAKE" env printenv LEAN_SYSROOT)
for plan in outA/plans/*.json outB/plans/*.json; do
  m=$(basename "$plan" .json)
  test_cmd python3 bind.py "$plan" config.json "$WS" "$SYSROOT" "bind-$m.json"
  test_run usage-setup-file "$plan" "bind-$m.json" "setup-$m.json"
  test_cmd cmp "setup-$m.json" ".lake/build/ir/$(echo "$m" | tr . /).setup.json"
done
# control: a plan whose order differs writes a setup that differs
test_cmd python3 bind.py outSwapped/plans/Main.X.json config.json "$WS" "$SYSROOT" bind-swapped.json
test_run usage-setup-file outSwapped/plans/Main.X.json bind-swapped.json setup-swapped.json
test_cmd_fails cmp setup-swapped.json .lake/build/ir/Main/X.setup.json
# bindings that do not match the plan are refused
python3 -c "import json; b=json.load(open('bind-Main.X.json')); b['plugins']=b['plugins'][:-1]; json.dump(b, open('bind-short.json','w'))"
test_err 'setup-binding' usage-setup-file outB/plans/Main.X.json bind-short.json setup-short.json
test_exp ! -e setup-short.json

echo "# TEST: a summary-missing unit is refused, and nothing is written"
test_fails usage-setup config.json inventory.json manB.json hdrB empty empty outRefused
test_exp ! -e outRefused

cd ..
rm -rf work produced.out
