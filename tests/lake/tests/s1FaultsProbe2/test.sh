#!/usr/bin/env bash
# Probe for S1Faults (LINUX-2693), never merged: the EffectiveImport parts (C1 row 19's `module` answer) of the import
# whose `module` question changed, before and after each fixture's edit. ud_flat_changed: N's import of Fix.M while
# Fix.M turns from a `prelude` file into a `module` file. vw_meta_whole: R's import of T.P2 while K starts to
# `public meta import` T.P2.
source ../common.sh
export LAKE_ARTIFACT_CACHE=false
unset LAKE_USAGE_DECISIONS
rm -rf work
mkdir -p work/ud work/vw
show='#eval show Lean.CoreM Unit from do
  for m in (← Lean.getEnv).header.modules do
    if m.module == `MOD then
      let ph := match m.irPhases with | .runtime => "runtime" | .comptime => "comptime" | .all => "all"
      Lean.logInfo m!"PROBE MOD importAll={m.importAll} isExported={m.isExported} isMeta={m.isMeta} irPhases={ph} hasData={m.hasData} hasIR={m.hasIR}"'
build() {
  "$LAKE" build -v > "../build.$1.log" 2>&1 || { cat "../build.$1.log"; echo "PROBE $1: build failed"; }
  grep -o 'PROBE [^"]*' "../build.$1.log" | sort -u || echo "UNKNOWN: $1 printed no PROBE line"
}
cd work/ud
printf 'name = "test"\ndefaultTargets = ["Fix"]\n[[lean_lib]]\nname = "Fix"\nglobs = ["Fix.+"]\n' > lakefile.toml
mkdir -p Fix
printf 'prelude\ninductive MyT where\n  | a\n' > Fix/M.lean
{ printf 'import Fix.M\nimport Lean\ndef Fix.n : Nat := 0\n'; echo "${show//MOD/Fix.M}"; } > Fix/N.lean
echo "== ud state 0"; build ud0
printf 'module\nprelude\ninductive MyT where\n  | a\n' > Fix/M.lean
echo "== ud state 1"; build ud1
cd ../vw
printf 'name = "test"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\n' > lakefile.toml
mkdir -p T
printf 'module\nimport T.R\n' > T.lean
printf 'module\npublic def z0 : Nat := 0\n' > T/Z.lean
printf 'module\nnamespace Foo\npublic def bar : Nat := 1\nend Foo\nexport Foo (bar)\n' > T/P2.lean
printf 'module\npublic import T.P2\npublic def q0 : Nat := 0\n' > T/Q.lean
printf 'module\npublic def k0 : Nat := 0\n' > T/K.lean
{ printf 'module\nmeta import T.Z\nimport T.Q\nimport T.K\npublic meta import Lean\ndef r0 : Nat := Foo.bar\n'
  echo "${show//MOD/T.P2}"; } > T/R.lean
echo "== vw state 0"; build vw0
printf 'module\npublic meta import T.P2\npublic def k0 : Nat := 0\n' > T/K.lean
echo "== vw state 1"; build vw1
echo "PROBE done"
