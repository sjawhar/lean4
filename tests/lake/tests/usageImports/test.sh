#!/usr/bin/env bash
source ../common.sh

# `lake usage-imports`: the imports each module's usage records show it can drop, decided jointly over the header graph,
# and their verification by building (INTERFACE.md at the repository root). Lake builds the fixture with the usage
# cutoff on; fixture.py writes the manifests from the records it packed, and checks the reports.

./clean.sh
mkdir work
cd work

export LAKE_CACHE_DIR=
export LAKE_ARTIFACT_CACHE=false LAKE_USAGE_CUTOFF=1
PY="${PYTHON:-python3}"
FIX="$PY ../fixture.py"

mkdir T R N U V
# T: the test's fixtures; R: the red team's (usage-imports-order-redteam.md); N: its native initializer, precompiled;
# U and V: libraries that list only their root module, as machcsl-riscv's do; Lake builds the modules under the root
# that the root's imports reach, though the library does not list them
printf 'name = "p"\ndefaultTargets = ["T", "R", "N", "U", "V"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
printf '[[lean_lib]]\nname = "R"\nglobs = ["R.+"]\n[[lean_lib]]\nname = "N"\nglobs = ["N.+"]\n' >> lakefile.toml
printf 'precompileModules = true\n' >> lakefile.toml
printf '[[lean_lib]]\nname = "U"\nroots = ["U"]\n[[lean_lib]]\nname = "V"\nroots = ["V"]\n' >> lakefile.toml
printf 'def uLeaf : Nat := 5\n' > U/Leaf.lean
printf 'import U.Leaf\nimport T.Y\ndef uMid : Nat := uLeaf\n' > U/Mid.lean
printf 'import U.Mid\ntheorem uRoot : uMid = 5 := rfl\n' > U.lean
printf 'import T.Y\ndef uEdge : Nat := 0\n' > U/Edge.lean
printf 'import U.Edge\ntheorem vUse : y = 4 := rfl\n' > V/Use.lean
printf 'import V.Use\ntheorem vRoot : True := trivial\n' > V.lean
printf 'def x : Nat := 1\n' > T/X.lean
printf 'def y : Nat := 4\n' > T/Y.lean
printf 'import T.X\ndef a : Nat := 2\n' > T/A.lean
printf 'import T.X\ndef b : Nat := 3\n' > T/B.lean
# A clean module: it reads its one import
printf 'import T.X\ntheorem clean : x = 1 := rfl\n' > T/Clean.lean
# A plainly unused import (T.Y), beside a toolchain import that no other import reaches
printf 'import T.X\nimport T.Y\nimport Std.Data.HashMap\ntheorem unused : x = 1 := rfl\n' > T/Unused.lean
# Two overlapping cuts: T.A and T.B each carry T.X, the one module read; each is removable alone, both are not
printf 'import T.A\nimport T.B\ntheorem overlap : x = 1 := rfl\n' > T/Overlap.lean
# An import that provides only a notation: the elaborated statement names nothing of T.Nota
printf 'notation "⟪" n "⟫" => n + 1\n' > T/Nota.lean
printf 'import T.Nota\nimport T.Y\ntheorem useNota : ⟪(1 : Nat)⟫ = 2 := rfl\n' > T/UseNota.lean
# An import that provides only an instance: the coercion is unfolded, so the statement names nothing of T.Inst
printf 'structure Wrap where\n  n : Nat\n' > T/Cls.lean
printf 'import T.Cls\ninstance : Coe Nat Wrap := ⟨Wrap.mk⟩\n' > T/Inst.lean
printf 'import T.Cls\nimport T.Inst\nimport T.Y\ntheorem useInst : ((3 : Nat) : Wrap).n = 3 := rfl\n' > T/UseInst.lean
# A legacy re-export: T.Reexp reads neither import, and T.Down reads T.X only through T.Reexp
printf 'import T.X\nimport T.Y\ntheorem reexp : True := trivial\n' > T/Reexp.lean
printf 'import T.Reexp\ntheorem down : x = 1 ∧ True := ⟨rfl, reexp⟩\n' > T/Down.lean
# Module-system dependencies of legacy files: T.UsePub reaches T.MBase only through T.MPub's `public import`, and
# T.UsePriv reaches T.MBase2 only through T.MPriv's private `import`, which a legacy importer loads too
# (src/Lean/Environment.lean:3146-3147, 3205-3207): both count as reach
printf 'module\npublic def mbase : Nat := 5\n' > T/MBase.lean
printf 'module\npublic import T.MBase\n' > T/MPub.lean
printf 'import T.MPub\nimport T.Y\ntheorem usePub : mbase = mbase := rfl\n' > T/UsePub.lean
printf 'module\npublic def mbase2 : Nat := 6\n' > T/MBase2.lean
printf 'module\nimport T.MBase2\n' > T/MPriv.lean
printf 'import T.MPriv\nimport T.Y\ntheorem usePriv : mbase2 = mbase2 := rfl\n' > T/UsePriv.lean
# A pinned import (the manifest's `keep`): T.X is unread and pinned, T.Y unread and not
printf 'import T.X\nimport T.Y\ntheorem pin : True := trivial\n' > T/Pin.lean
# A module the gate keeps after an upstream import cut: T.Top reads T.Mid; T.Mid will drop its import of T.Extra
printf 'def base : Nat := 1\n' > T/Base.lean
printf 'def extra : Nat := 0\n' > T/Extra.lean
printf 'import T.Base\nimport T.Extra\ndef mid : Nat := base\n' > T/Mid.lean
printf 'import T.Mid\ntheorem top : mid = mid := rfl\n' > T/Top.lean
# An umbrella that exports its imports (the manifest's `exports`) but reads none: T.UmbBase is also reached through
# T.UmbMid, so its direct edge is redundant; T.UmbMid is reached only directly
printf 'def ub : Nat := 3\n' > T/UmbBase.lean
printf 'import T.UmbBase\ndef um : Nat := ub\n' > T/UmbMid.lean
printf 'import T.UmbMid\nimport T.UmbBase\ntheorem umb : True := trivial\n' > T/Umb.lean
# Dotted module names, as ImportCone's fixture has (`UsageImportsFixture.«Notation.only»`): a notation-only module and
# an instance-only one, each with a `section` at the root namespace, whose compile reads namespacesExt at the root
# namespace (src/Lean/Elab/BuiltinCommand.lean:49 registers the section's namespace, the root one;
# src/Lean/Namespace.lean:67 records the read). Revision 8's analyze refused the root namespace in the read set
# (ImportCone's replay, Job lc-import-r8-inputs-rvznw, log
# gs://theorem-build-io/out/linux/lean-build-job/lc-import-r8-inputs-rvznw/build.log)
printf 'section\nnotation "⟪⟪" n "⟫⟫" => n + 3\nend\n' > T/Notation.only.lean
printf 'import T.«Notation.only»\nimport T.Y\ntheorem useDotNota : ⟪⟪(1 : Nat)⟫⟫ = 4 := rfl\n' > T/UseDotNota.lean
printf 'import T.Cls\nnoncomputable section\ninstance : Coe Bool Wrap := ⟨fun b => Wrap.mk b.toNat⟩\nend\n' \
  > T/Inst.only.lean
printf 'import T.Cls\nimport T.«Inst.only»\nimport T.Y\ntheorem useDotInst : ((true : Bool) : Wrap).n = 1 := rfl\n' \
  > T/UseDotInst.lean
# A genuine read of an import's deprecation entry by the compile's own code (review-usage-imports.md P1-1), with the
# header's check of the same import suppressed: the records cannot tell it from that check, and `verify` refuses the drop
printf 'deprecated_module "use nothing" (since := "2026-12-21")\n' > T/Deprecated.lean
cat > T/UseDeprecated.lean <<'EOF'
import Lean
import T.Deprecated -- deprecated_module: ignore
open Lean Elab Command in
run_cmd do
  let env ← getEnv
  let entry := (env.getModuleIdx? `T.Deprecated).bind fun i => env.getDeprecatedModuleByIdx? i
  unless entry.isSome do
    throwError "the deprecation entry of T.Deprecated is required"
EOF
# An observed header (review-usage-imports.md P1-2): T.HeaderConsumer reads T.A's imports from the environment's
# header, and keeps its own path to T.X; T.A's import of T.X, unread by T.A, must stay
cat > T/HeaderConsumer.lean <<'EOF'
import Lean
import T.X
import T.A
open Lean Elab Command in
run_cmd do
  let env ← getEnv
  let some i := env.getModuleIdx? `T.A
    | throwError "T.A is absent"
  let imports := env.header.moduleData[i.toNat]!.imports
  unless imports.any (fun imp => imp.module == `T.X) do
    throwError "T.A must import T.X directly"
EOF
# Provider order (P1-3): T.PickConsumer reads Pick's instances, of equal priority, from T.PickA and T.PickB, in that
# order; the umbrella reaches both in the other order, so dropping both direct imports would pick another instance
printf 'class Pick where\n  val : Nat\n' > T/Pick.lean
printf 'import T.Pick\ninstance pickA : Pick := ⟨1⟩\n' > T/PickA.lean
printf 'import T.Pick\ninstance pickB : Pick := ⟨2⟩\n' > T/PickB.lean
printf 'import T.PickB\nimport T.PickA\ndef pickMarker : Nat := 0\n' > T/PickUmbrella.lean
printf 'import T.PickA\nimport T.PickB\nimport T.PickUmbrella\n' > T/PickConsumer.lean
printf 'example : Pick.val (self := inferInstance) = 2 := rfl\nexample : pickMarker = 0 := rfl\n' >> T/PickConsumer.lean
# A refused reorder freezes only the edits that move the providers (INTERFACE.md Revision 13): T.Pick2Consumer reorders
# Pick's instances as T.PickConsumer does, and imports T.PickSide, whose own unused import of T.Y moves nothing
printf 'import T.X\nimport T.Y\ntheorem side : x = 1 := rfl\n' > T/PickSide.lean
printf 'import T.PickA\nimport T.PickB\nimport T.PickUmbrella\nimport T.PickSide\n' > T/Pick2Consumer.lean
printf 'example : Pick.val (self := inferInstance) = 2 := rfl\nexample : pickMarker = 0 := rfl\n' >> T/Pick2Consumer.lean
printf 'example : x = 1 := side\n' >> T/Pick2Consumer.lean
# An order-free extension: T.NsUse reads the namespace Foo, which T.NsA and T.NsB both register; dropping its redundant
# import of T.NsA reverses their order, which namespacesExt's join cannot observe
printf 'namespace Foo\ndef a : Nat := 1\nend Foo\n' > T/NsA.lean
printf 'namespace Foo\ndef b : Nat := 2\nend Foo\n' > T/NsB.lean
printf 'import T.NsB\nimport T.NsA\ndef u : Nat := 0\n' > T/NsUmb.lean
printf 'import T.NsA\nimport T.NsUmb\nnamespace Foo\ntheorem nsUse : a + u = 1 := rfl\nend Foo\n' > T/NsUse.lean
# The order check's pins in one round: T.OrdJ imports
# T.OrdM1, T.OrdP, T.OrdM2 and T.OrdQ in that order, and T.OrdM1 and T.OrdM2 each import, and do not read, T.OrdP and
# T.OrdQ. Dropping both moves T.OrdP after T.OrdM1 and T.OrdQ after T.OrdM2 in T.OrdJ's discovery order: two
# misplacements, whose culprits are both pinned in round 1
printf 'def ordP : Nat := 1\n' > T/OrdP.lean
printf 'def ordQ : Nat := 2\n' > T/OrdQ.lean
printf 'import T.OrdP\ndef ordM1 : Nat := 3\n' > T/OrdM1.lean
printf 'import T.OrdQ\ndef ordM2 : Nat := 4\n' > T/OrdM2.lean
printf 'import T.OrdM1\nimport T.OrdP\nimport T.OrdM2\nimport T.OrdQ\ndef ordJ : Nat := 0\n' > T/OrdJ.lean
# Namespace enumeration is not order-free (review-usage-imports-r3.md R3-1): T.NsEnumUse lists the namespaces through
# the public `Environment.getNamespaces`, in the imported hash map's order; the two names' scrambled hashes share their
# low 24 bits, so they share a bucket, whose order is their providers' (T.NsEnumA, T.NsEnumB), which the umbrella reverses
printf 'namespace R3Namespace1382\nend R3Namespace1382\n' > T/NsEnumA.lean
printf 'namespace R3Namespace1915\nend R3Namespace1915\n' > T/NsEnumB.lean
printf 'import T.NsEnumB\nimport T.NsEnumA\ndef nsEnumMarker : Nat := 0\n' > T/NsEnumUmb.lean
cat > T/NsEnumUse.lean <<'EOF'
import Lean
import T.NsEnumA
import T.NsEnumB
import T.NsEnumUmb
open Lean Elab Command in
run_cmd do
  let got := (Environment.getNamespaces (← getEnv)).toList.filter
    (fun n => n.toString.startsWith "R3Namespace")
  unless toString got == "[R3Namespace1915, R3Namespace1382]" do
    throwError "namespace enumeration order changed: {got}"
example : nsEnumMarker = 0 := rfl
EOF
# A name read by name that several modules provide (review-usage-imports-r4.md R4-1): T.PA and T.PB give the imported
# `reclassified` instance priorities 100 and 200, the last provider's wins, and the umbrella reverses their order
printf 'class PriorityClass where\n  v : Nat\n@[instance_reducible] def reclassified : PriorityClass := ⟨7⟩\n' \
  > T/PBase.lean
printf 'import T.PBase\nattribute [instance 100] reclassified\n' > T/PA.lean
printf 'import T.PBase\nattribute [instance 200] reclassified\n' > T/PB.lean
printf 'import T.PB\nimport T.PA\ndef priorityMark : Nat := 0\n' > T/PUmb.lean
cat > T/PriorityUse.lean <<'EOF'
import Lean
import T.PA
import T.PB
import T.PUmb
open Lean Meta in
run_meta do
  let p ← getInstancePriority? `reclassified
  unless p == some 200 do throwError "instance priority changed: {p}"
example : priorityMark = 0 := rfl
EOF
# One provider of a name read by name stays in reach: T.PriorityOne reads only the priority T.PA gives
cat > T/PriorityOne.lean <<'EOF'
import Lean
import T.PA
open Lean Meta in
run_meta do
  let p ← getInstancePriority? `reclassified
  unless p == some 100 do throwError "instance priority changed: {p}"
EOF
# What the order filter allows and the gate refuses (INTERFACE.md, section `verify`): T.GateImports checks its own
# header, which no record shows, so dropping its unread import of T.GateY fails its build; T.GateCount turns the count
# of its imported modules into a definition, so the same drop builds and changes its `.olean`
printf 'def gx : Nat := 1\n' > T/GateX.lean
printf 'def gy : Nat := 2\n' > T/GateY.lean
cat > T/GateImports.lean <<'EOF'
import Lean
import T.GateX
import T.GateY
open Lean Elab Command in
run_cmd do
  unless (← getEnv).imports.any (·.module == `T.GateY) do throwError "T.GateY is not a direct import"
example : gx = 1 := rfl
EOF
cat > T/GateCount.lean <<'EOF'
import Lean
import T.GateX
import T.GateY
open Lean Elab Command in
run_cmd do
  let n := (← getEnv).allImportedModuleNames.size
  elabCommand (← `(def gateCount : Nat := $(quote n)))
example : gx = 1 := rfl
EOF
# A replacement the gate refuses: T.ReplUse reads RC's instances through the umbrella, which imports T.RP2 before
# T.RP1, so rp1, the last, is chosen; its replacement imports both in name order, and rp2 is chosen
printf 'class RC where\n  v : Nat\n' > T/RC.lean
printf 'import T.RC\ninstance rp1 : RC := ⟨1⟩\n' > T/RP1.lean
printf 'import T.RC\ninstance rp2 : RC := ⟨2⟩\n' > T/RP2.lean
printf 'import T.RP2\nimport T.RP1\ndef rumb : Nat := 0\n' > T/RUmb.lean
printf 'import T.RUmb\nimport T.GateY\nexample : RC.v = 1 := rfl\n' > T/ReplUse.lean
# A build that does not repeat (the determinism control): T.Stamp, which imports the edited T.StampEdit, defines the
# time of its compile when stamp.on exists, and 0 otherwise (every build of `verify` compiles every module of the
# workspace, so T.Stamp is noisy only in the control's run)
printf 'def sb : Nat := 1\n' > T/StampBase.lean
printf 'import T.StampBase\nimport T.GateY\ndef se : Nat := sb\n' > T/StampEdit.lean
cat > T/Stamp.lean <<'EOF'
import Lean
import T.StampEdit
open Lean Elab Command in
run_cmd do
  let t ← if ← System.FilePath.pathExists "stamp.on" then IO.monoNanosNow else pure 0
  elabCommand (← `(def stamp : Nat := $(quote t)))
example : se = 1 := rfl
EOF
# The red team's 23 readers (usage-imports-order-redteam.md, H1 to H23), each of whose original proposals reversed the
# order of two providers. rt LIB CASE BASE A B USE: LIB.<CASE>Base holds BASE, <CASE>A and <CASE>B import it and hold A
# and B, the umbrella imports B then A and holds a mark, and the reader imports Lean, A, B and the umbrella, holds USE
# and reads the mark
rt() {
  printf '%s\n' "$3" > "$1/$2Base.lean"
  printf 'import %s.%sBase\n%s\n' "$1" "$2" "$4" > "$1/$2A.lean"
  printf 'import %s.%sBase\n%s\n' "$1" "$2" "$5" > "$1/$2B.lean"
  printf 'import %s.%sB\nimport %s.%sA\ndef %sMark : Nat := 0\n' "$1" "$2" "$1" "$2" "$2" > "$1/$2Umb.lean"
  printf 'import Lean\nimport %s.%sA\nimport %s.%sB\nimport %s.%sUmb\n%s\nexample : %sMark = 0 := rfl\n' \
    "$1" "$2" "$1" "$2" "$1" "$2" "$6" "$2" > "$1/$2Use.lean"
}
rt R Priority 'class PClass where
  v : Nat
@[instance_reducible] def pInst : PClass := ⟨7⟩' 'attribute [instance 100] pInst' 'attribute [instance 200] pInst' \
'open Lean Meta in
run_meta do
  let p ← getInstancePriority? `pInst
  unless p == some 200 do throwError "priority changed: {p}"'
rt R AttrKind 'import Lean
class KClass where
  val : Nat
@[instance_reducible] def kInst : KClass := ⟨7⟩' \
'open Lean Meta in
run_meta instanceExtension.addEntry (← getEnv) {keys := #[.const `KClass 0], val := mkConst `kInst, priority := 100, globalName? := some `kInst, synthOrder := #[], attrKind := .global} |> setEnv' \
'open Lean Meta in
run_meta instanceExtension.addEntry (← getEnv) {keys := #[.const `KClass 0], val := mkConst `kInst, priority := 100, globalName? := some `kInst, synthOrder := #[], attrKind := .scoped} |> setEnv' \
'open Lean Meta in
run_meta do
  let p ← getInstanceAttrKind? `kInst
  unless p == some .scoped do throwError "instance attribute kind changed"'
rt R Reducibility 'import Lean
def redTarget : Nat := 7' 'open Lean in
run_meta setReducibilityStatus `redTarget .reducible' 'open Lean in
run_meta setReducibilityStatus `redTarget .irreducible' 'open Lean in
run_meta do
  let s ← getReducibilityStatus `redTarget
  unless s == .irreducible do throwError "reducibility changed: {repr s}"'
rt R Univ 'import Lean
class UClass.{u,v} (α : Type u) (β : Type v) where
  val : Nat' 'attribute [univ_out_params u] UClass' 'attribute [univ_out_params v] UClass' 'open Lean in
run_meta do
  let p := getOutLevelParamPositions? (← getEnv) `UClass
  unless p == some #[1] do throwError "universe positions changed: {p}"'
rt R OutParams 'import Lean
axiom OutC : Type → Type → Prop' 'open Lean in
run_meta modifyEnv fun e => classExtension.addEntry (log := .decl `OutC) e {name := `OutC, outParams := #[0], outLevelParams := #[]}' \
'open Lean in
run_meta modifyEnv fun e => classExtension.addEntry (log := .decl `OutC) e {name := `OutC, outParams := #[1], outLevelParams := #[]}' \
'open Lean in
run_meta do
  let p := getOutParamPositions? (← getEnv) `OutC
  unless p == some #[1] do throwError "out positions changed: {p}"'
rt R CSimp 'import Lean
def cFrom : Nat := 7
def cToA : Nat := 7
def cToB : Nat := 7' '@[csimp] theorem cEqA : cFrom = cToA := rfl' '@[csimp] theorem cEqB : cFrom = cToB := rfl' \
'open Lean Compiler in
run_meta do
  let p ← CSimp.replaceConstant? (← getEnv) (mkConst `cFrom)
  unless p == some (mkConst `cToB) do throwError "csimp replacement changed: {p}"'
rt R Hints 'import Lean
def hTarget : Nat := 0' '@[unification_hint] def hA (x : Nat) := hTarget = x' \
'@[unification_hint] def hB (x : Nat) := hTarget = x' 'open Lean Meta in
run_meta do
  let s := unificationHintExtension.getState (← getEnv)
  let p ← s.discrTree.getMatch (mkConst `hTarget)
  unless p == #[`hA, `hB] do throwError "hint order: {p}"'
rt R Pass 'import Lean' 'open Lean Compiler LCNF in
@[cpass] meta def passA : PassInstaller := PassInstaller.installAtEnd .base {phase := .base, name := `redPassA, run := pure}' \
'open Lean Compiler LCNF in
@[cpass] meta def passB : PassInstaller := PassInstaller.installAtEnd .base {phase := .base, name := `redPassB, run := pure}' \
'open Lean Compiler LCNF in
run_meta do
  let p := (← getPassManager).basePasses.map (·.name) |>.filter (fun n => n == `redPassA || n == `redPassB)
  unless p == #[`redPassA, `redPassB] do throwError "pass order changed: {p}"'
rt R Folder 'import Lean
@[noinline] def foldTarget (n : Nat) : Nat := n' 'open Lean Compiler LCNF Simp ConstantFold in
meta def folderA : Folder := fun _ => return some (.lit (.nat 1))
open Lean Compiler LCNF Simp ConstantFold in
run_meta registerFolder `foldTarget `folderA' 'open Lean Compiler LCNF Simp ConstantFold in
meta def folderB : Folder := fun _ => return some (.lit (.nat 2))
open Lean Compiler LCNF Simp ConstantFold in
run_meta registerFolder `foldTarget `folderB' '#eval (do
  unless foldTarget 0 == 2 do throw (IO.userError "constant folder changed") : IO Unit)'
rt R Matcher 'import Lean
def realMatch (n : Nat) : Nat := match n with
  | 0 => 0
  | n+1 => n' 'open Lean Meta in
run_meta do
  let some info ← getMatcherInfo? `realMatch.match_1 | throwError "missing matcher"
  Match.addMatcherInfo `realMatch.match_1 {info with overlaps := {}}' 'open Lean Meta in
run_meta do
  let some info ← getMatcherInfo? `realMatch.match_1 | throwError "missing matcher"
  Match.addMatcherInfo `realMatch.match_1 {info with overlaps := info.overlaps.insert 0 1}' 'open Lean Meta in
run_meta do
  let some info ← getMatcherInfo? `realMatch.match_1 | throwError "missing matcher"
  let p := info.overlaps.overlapping 1
  unless p == #[0] do throwError "matcher metadata changed: {p}"'
rt R DupDoc 'import Lean' '/-- first doc -/
theorem dupDoc : True := trivial' '/-- second doc -/
theorem dupDoc : True := trivial' 'open Lean in
run_meta do
  let p ← findDocString? (← getEnv) `dupDoc
  unless p == some "first doc" do throwError "docstring changed: {p}"'
rt R DupRange 'import Lean' 'theorem dupRange : True := trivial' '



theorem dupRange : True := trivial' 'open Lean in
run_meta do
  let some p ← findDeclarationRanges? `dupRange | throwError "missing ranges"
  unless p.range.pos.line == 2 do throwError "range changed: {p.range.pos.line}"'
rt R DupTag 'import Lean' '@[coe_decl] theorem dupTag : True := trivial' 'theorem dupTag : True := trivial' \
'open Lean Meta in
run_meta do
  unless isCoeDecl (← getEnv) `dupTag do throwError "declaration tag changed"'
rt R DupImpl 'import Lean
theorem proofImplA : True := trivial
theorem proofImplB : True := trivial' '@[implemented_by proofImplA] theorem dupImpl : True := trivial' \
'@[implemented_by proofImplB] theorem dupImpl : True := trivial' 'open Lean Compiler in
run_meta do
  let p := getImplementedBy? (← getEnv) `dupImpl
  unless p == some `proofImplA do throwError "implemented_by changed: {p}"'
rt R DupExtern 'import Lean' '@[extern "redteam_a"] theorem dupExtern : True := trivial' \
'@[extern "redteam_b"] theorem dupExtern : True := trivial' 'open Lean in
run_meta do
  let p := getExternNameFor (← getEnv) `all `dupExtern
  unless p == some "redteam_a" do throwError "extern changed: {p}"'
rt R DupEnum 'import Lean
open Lean in
initialize redEnum : EnumAttributes Bool ← registerEnumAttributes [(`red_enum_a, "a", true), (`red_enum_b, "b", false)]' \
'@[red_enum_a] theorem dupEnum : True := trivial' '@[red_enum_b] theorem dupEnum : True := trivial' 'open Lean in
run_meta do
  let p := redEnum.getValue (← getEnv) `dupEnum
  unless p == some true do throwError "enum attribute changed: {p}"'
rt R KernelWinner 'import Lean
theorem proofA : True := trivial
theorem proofB : True := trivial' 'theorem dupProof : True := proofA' 'theorem dupProof : True := proofB' \
'open Lean in
run_meta do
  let ci ← getConstInfo `dupProof
  let p := (ci.value? (allowOpaque := true)).map (·.constName!)
  unless p == some `proofB do throwError "kernel theorem provider changed: {p}"'
rt R ModuleOrder 'import Lean' 'def moduleA : Nat := 1' 'def moduleB : Nat := 2' 'open Lean in
run_meta do
  let p := (← getEnv).allImportedModuleNames.filter (fun n => n == `R.ModuleOrderA || n == `R.ModuleOrderB)
  unless p == #[`R.ModuleOrderA, `R.ModuleOrderB] do throwError "module order changed: {p}"'
rt R ModuleIndex 'import Lean' 'def indexA : Nat := 1' 'def indexB : Nat := 2' 'open Lean in
run_meta do
  let e ← getEnv
  let some a := e.getModuleIdx? `R.ModuleIndexA | throwError "missing A"
  let some b := e.getModuleIdx? `R.ModuleIndexB | throwError "missing B"
  unless a.toNat < b.toNat do throwError "module index order changed: {a}, {b}"'
rt R DeclIndex 'import Lean' 'def declIndexA : Nat := 1' 'def declIndexB : Nat := 2' 'open Lean in
run_meta do
  let e ← getEnv
  let some a := e.getModuleIdxFor? `declIndexA | throwError "missing A"
  let some b := e.getModuleIdxFor? `declIndexB | throwError "missing B"
  unless a.toNat < b.toNat do throwError "declaration module index changed: {a}, {b}"'
rt R DirectImports 'import Lean' 'def importA : Nat := 1' 'def importB : Nat := 2' 'open Lean in
run_meta do
  let p := (← getEnv).imports.map (·.module)
  unless p.contains `R.DirectImportsA do throwError "direct header changed"'
rt N NativeInit 'import Lean
builtin_initialize nativeRef : IO.Ref Nat ← IO.mkRef 0' 'builtin_initialize nativeRef.set 1' \
'builtin_initialize nativeRef.set 2' 'open Lean Elab Command in
run_cmd do
  let n ← liftIO nativeRef.get
  unless n == 2 do throwError "native builtin initializer order changed: {n}"'
rt R Indirect 'import Lean
def indirectTarget : Nat := 0' 'open Lean in
run_meta recordIndirectModUse "redteam" `indirectTarget' 'open Lean in
run_meta recordIndirectModUse "redteam" `indirectTarget' 'open Lean in
run_meta do
  let p ← indirectExtraModUses (← getEnv) `indirectTarget
  unless p == #[`R.IndirectA, `R.IndirectB] do throwError "indirect provider order changed: {p}"'
test_run build

# The tool's import discovery order is Lean's: for Lean's closure and some of the fixture's, the order of the
# environment's modules after Lean imports each (discovery.lean)
test_cmd lake env lean --run ../discovery.lean Lean T.Down T.Overlap R.PriorityUse R.ModuleOrderUse

ALL="T.X T.Y T.A T.B T.Clean T.Unused T.Overlap T.Nota T.UseNota T.Cls T.Inst T.UseInst T.Reexp T.Down"
ALL="$ALL T.MBase T.MPub T.UsePub T.MBase2 T.MPriv T.UsePriv T.Pin"
LEGACY="T.X,T.Y,T.A,T.B,T.Clean,T.Unused,T.Overlap,T.Nota,T.UseNota,T.Cls,T.Inst,T.UseInst,T.Reexp,T.Down"
LEGACY="$LEGACY,T.UsePub,T.UsePriv,T.Pin"

# `project` in chunks, as a build caches one per chunk
test_cmd $FIX chunk chunk0.json T.Clean
test_cmd $FIX chunk chunk1.json T.X T.Y T.A T.B T.Unused T.Overlap
test_cmd $FIX chunk chunk2.json T.Nota T.UseNota T.Cls T.Inst T.UseInst T.Reexp T.Down
test_cmd $FIX chunk chunk3.json T.MBase T.MPub T.UsePub T.MBase2 T.MPriv T.UsePriv T.Pin
for c in 0 1 2 3; do
  test_status 0 usage-imports project --manifest chunk$c.json --out rs$c.json
done
RS="--readsets rs0.json --readsets rs1.json --readsets rs2.json --readsets rs3.json"

# Every legacy module analyzed: findings. Plain removals keep every discovery order; T.Overlap drops one of its two
# carriers of T.X (the last), and its replacement imports T.X itself, which frees T.A of T.X in turn
test_cmd $FIX manifest all.json "$LEGACY" $ALL
test_cmd $FIX pin all.json T.Pin T.X 'CI selects its theorems'
test_status 1 usage-imports analyze --manifest all.json $RS --out all-report.json
test_cmd $FIX expect all-report.json findings 17 \
  'T.X' 'T.Y' 'T.Nota' 'T.Cls' \
  'T.A keep=T.X/T.X/consumer/T.Overlap replace=-T.X' \
  'T.B remove=T.X' \
  'T.Clean keep=T.X/T.X/read' \
  'T.Unused remove=T.Y keep=T.X/T.X/read,Std.Data.HashMap/Std.Data.HashMap/*' \
  'T.Overlap remove=T.B keep=T.A/T.X/read replace=-T.A,+T.X<T.A' \
  'T.UseNota remove=T.Y keep=T.Nota/T.Nota/read' \
  'T.Inst keep=T.Cls/T.Cls/read' \
  'T.UseInst remove=T.Cls,T.Y keep=T.Inst/T.Inst/read' \
  'T.Reexp remove=T.Y keep=T.X/T.X/consumer/T.Down' \
  'T.Down keep=T.Reexp/T.Reexp/read' \
  'T.UsePub remove=T.Y keep=T.MPub/T.MBase/read replace=-T.MPub,+T.MBase<T.MPub' \
  'T.UsePriv remove=T.Y keep=T.MPriv/T.MBase2/read replace=-T.MPriv,+T.MBase2<T.MPriv' \
  'T.Pin remove=T.Y pinned=T.X'

# --report-only: the same report, byte for byte, and exit 0 for findings
test_status 0 usage-imports analyze --manifest all.json $RS --out all-report-only.json --report-only
test_cmd cmp all-report.json all-report-only.json
# Strict analyze names each finding on stderr (a build that discards the outputs of an action that exits 1 keeps its
# log), and still writes the same report
rc=0
"$LAKE" usage-imports analyze --manifest all.json $RS --out all-report-strict.json 2> findings.err || rc=$?
cat findings.err
test_exp "$rc" = 1
test_cmd grep -F 'usage-imports analyze: T.Overlap: remove import T.B' findings.err
test_cmd grep -F 'usage-imports analyze: T.Overlap: replace: add import T.X' findings.err
test_cmd grep -F 'usage-imports analyze: T.Unused: remove import T.Y' findings.err
test_cmd cmp all-report-strict.json all-report-only.json
rc=0
"$LAKE" usage-imports analyze --manifest all.json $RS --out all-report-only2.json --report-only 2> report-only.err ||
  rc=$?
test_exp "$rc" = 0
test_cmd_fails grep -F ': remove import' report-only.err
# Progress (INTERFACE.md, section analyze): each stage of the analysis begins with a line on the standard error, its
# rounds and their pins named, so that a run of hours shows where it is; a stage gives how much it has to do only when
# it counts how far it is
for s in 'closures' 'record checks' 'providers' 'needs' 'round 1: removals' 'round 1: order check' \
    'closures after the removals' 'replacements' 'closures after the replacements'; do
  test_cmd grep -E "^usage-imports analyze: stage $s \\([0-9]+ to do\\) at [0-9]+ ms$" report-only.err
done
for s in 'read the inputs' 'manifest' 'read sets' 'rows' 'done'; do
  test_cmd grep -E "^usage-imports analyze: stage $s at [0-9]+ ms$" report-only.err
done
test_cmd grep -E '^usage-imports analyze: round 1: the order check pinned [0-9]+ imports at [0-9]+ ms$' report-only.err

# Scale (LINUX-2221: analyze ran for hours at CI scale, main's umbrella modules having thousands of imports): a module
# with 10,000 imports, each read, is analyzed in well under two minutes. Checking each import against the union of all
# the others' closures takes time quadratic in the imports
test_cmd $FIX wide wide.json wide-rs.json 10000
rc=0
timeout 120 "$LAKE" usage-imports analyze --manifest wide.json --readsets wide-rs.json --out wide-report.json \
  2> wide.err || rc=$?
tail -n 3 wide.err
test_exp "$rc" = 0
test_cmd $FIX expect wide-report.json clean 1

# A legacy re-export with its consumer not analyzed: the consumer keeps its imports, and still constrains T.Reexp
test_cmd $FIX manifest reexp.json T.Reexp $ALL
test_status 1 usage-imports analyze --manifest reexp.json $RS --out reexp-report.json
test_cmd $FIX expect reexp-report.json findings 1 'T.Reexp remove=T.Y keep=T.X/T.X/consumer/T.Down'

# Clean modules only: exit 0
test_cmd $FIX manifest clean.json T.Clean,T.Inst,T.Down $ALL
test_status 0 usage-imports analyze --manifest clean.json $RS --out clean-report.json
test_cmd $FIX expect clean-report.json clean 3 'T.Clean keep=T.X/T.X/read' 'T.Inst keep=T.Cls/T.Cls/read' \
  'T.Down keep=T.Reexp/T.Reexp/read'
test_status 0 usage-imports analyze --manifest clean.json $RS --out clean-report-only.json --report-only
test_cmd cmp clean-report.json clean-report-only.json

# An analyzed module-system file: unsupported, and the report is invalid
test_cmd $FIX manifest modsys.json T.Clean,T.MPub $ALL
test_status 2 usage-imports analyze --manifest modsys.json $RS --out modsys-report.json
test_cmd $FIX expect modsys-report.json invalid 2 'T.Clean keep=T.X/T.X/read' 'T.MPub status=unsupported'
test_cmd $FIX errors modsys-report.json T.MPub 'module-system'
test_status 2 usage-imports analyze --manifest modsys.json $RS --out modsys-report-only.json --report-only
test_cmd cmp modsys-report.json modsys-report-only.json

# Stale evidence: a `.usage` whose bytes are not the ones the compile's DIGESTS names
test_cmd $FIX chunk stale.json T.X
test_cmd $PY -c '
import json; p = "digests/T.X.json"; d = json.load(open(p))
h, n = d["usage"].split(":"); d["usage"] = ("0" if h[0] != "0" else "1") + h[1:] + ":" + n
json.dump(d, open(p, "w"))'
test_status 2 usage-imports project --manifest stale.json --out stale-rs.json
test_cmd $FIX errors stale-rs.json T.X 'digest'

# Missing evidence: no `.usage` (a module compiled with the cutoff off writes none), and no DIGESTS
test_cmd $PY -c '
import json; d = json.load(open("chunk1.json")); e = d["modules"][0]
e["usage"] = "nowhere/X.usage"; e["resolved"] = "nowhere/X.resolved"
d["modules"] = [e]; json.dump(d, open("missing.json", "w"))
e = json.load(open("chunk1.json"))["modules"][0]; e["digests"] = "nowhere/X.json"
d["modules"] = [e]; json.dump(d, open("nodigests.json", "w"))'
test_status 2 usage-imports project --manifest missing.json --out missing-rs.json
test_cmd $FIX errors missing-rs.json T.X 'no .usage'
test_status 2 usage-imports project --manifest nodigests.json --out nodigests-rs.json
test_cmd $FIX errors nodigests-rs.json T.X 'DIGESTS'

# A `.usage` of an unknown format version, whose bytes the row names
entry=$($FIX plain ver T.X version=99)
printf '{"version":1,"modules":[%s]}\n' "$entry" > version.json
test_status 2 usage-imports project --manifest version.json --out version-rs.json
test_cmd $FIX errors version-rs.json T.X 'version'

# An incomplete record (`noskip`: F0 has 7 such compiles in 9313) is projected and marked, and its module observes
# everything (review-usage-imports-r2.md R2-1): T.Unused keeps every import, T.Y too, which its complete record shows unread
entry=$($FIX plain noskip T.Unused noskip)
printf '{"version":1,"modules":[%s]}\n' "$entry" > noskip.json
test_status 0 usage-imports project --manifest noskip.json --out noskip-rs.json
test_cmd $FIX chunk chunk-xy.json T.X T.Y
test_status 0 usage-imports project --manifest chunk-xy.json --out rs-xy.json
test_cmd $FIX chunk chunk-unused.json T.Unused
test_status 0 usage-imports project --manifest chunk-unused.json --out rs-unused.json
test_cmd $FIX manifest unused.json T.Unused T.X T.Y T.Unused
test_status 1 usage-imports analyze --manifest unused.json --readsets rs-unused.json --readsets rs-xy.json \
  --out unused-report.json
test_cmd $FIX expect unused-report.json findings 1 \
  'T.Unused remove=T.Y keep=T.X/T.X/read,Std.Data.HashMap/Std.Data.HashMap/*'
test_status 0 usage-imports analyze --manifest unused.json --readsets noskip-rs.json --readsets rs-xy.json \
  --out noskip-report.json
test_cmd $FIX expect noskip-report.json clean 1 \
  'T.Unused incomplete=yes unchanged=yes keep=T.X/T.X/unchanged,T.Y/T.Y/unchanged,Std.Data.HashMap/Std.Data.HashMap/unchanged'

# Malformed evidence is refused, with the module named where there is one, in strict and report-only runs alike
# (review-usage-imports.md P2, P3). refuse TAG MANIFEST READSETS MODULE TEXT
refuse() {
  test_status 2 usage-imports analyze --manifest "$2" --readsets "$3" --readsets rs-xy.json --out "$1-strict.json"
  test_cmd $FIX errors "$1-strict.json" "$4" "$5"
  test_status 2 usage-imports analyze --manifest "$2" --readsets "$3" --readsets rs-xy.json --out "$1-ro.json" \
    --report-only
  test_cmd $FIX errors "$1-ro.json" "$4" "$5"
}
bad() { # bad TAG FILE KEY JSON: a copy of unused.json or rs-unused.json with MODULE T.Unused's KEY set to JSON
  cp "$2" "$1.json"
  test_cmd $FIX set "$1.json" T.Unused "$3" "$4"
}
bad m-analyze unused.json analyze '"true"'
refuse m-analyze m-analyze.json rs-unused.json T.Unused 'analyze'
bad m-keep unused.json keep '{"module":["T","Y"],"reason":"must remain"}'
refuse m-keep m-keep.json rs-unused.json T.Unused 'keep'
bad m-exports unused.json exports '[[]]'
refuse m-exports m-exports.json rs-unused.json T.Unused 'expected a name'
bad m-imports unused.json imports '"T.X"'
refuse m-imports m-imports.json rs-unused.json T.Unused 'imports'
bad m-ismodule unused.json isModule '"false"'
refuse m-ismodule m-ismodule.json rs-unused.json T.Unused 'isModule'
bad r-verdict rs-unused.json verdict '"maybe"'
refuse r-verdict unused.json r-verdict.json T.Unused 'verdict'
bad r-complete rs-unused.json complete '"yes"'
refuse r-complete unused.json r-complete.json T.Unused 'complete'
cp rs-unused.json r-errors.json
test_cmd $FIX settop r-errors.json errors '{"module":["T","Unused"],"reason":"projection failed"}'
refuse r-errors unused.json r-errors.json - 'errors'
cp rs-unused.json r-foreign.json
test_cmd $FIX foreign r-foreign.json T.Unused T.Foreign
refuse r-foreign unused.json r-foreign.json T.Foreign 'no module of that name'
# Index bounds: the first and the last index of the table read; the table's size, a negative or a fractional index,
# and a pair of one or of three indices are refused
for which in first last; do
  cp rs-unused.json "i-$which.json"
  test_cmd $FIX index "i-$which.json" T.Unused $which
  test_status 1 usage-imports analyze --manifest unused.json --readsets "i-$which.json" --readsets rs-xy.json \
    --out "i-$which-report.json"
  test_cmd $FIX expect "i-$which-report.json" findings 1 \
    'T.Unused remove=T.Y keep=T.X/T.X/read,Std.Data.HashMap/Std.Data.HashMap/*'
done
for which in size neg frac pair1 pair3; do
  cp rs-unused.json "i-$which.json"
  test_cmd $FIX index "i-$which.json" T.Unused $which
  refuse "i-$which" unused.json "i-$which.json" T.Unused 'its read set holds'
done

# A read set made against another header graph: the manifest gives T.Clean an import its compile did not have
cp clean.json moved.json
test_cmd $FIX header moved.json T.Clean T.X T.Y
test_status 2 usage-imports analyze --manifest moved.json $RS --out moved-report.json
test_cmd $FIX errors moved-report.json T.Clean 'closure'

# A `keep` that names an import the module does not have is bad evidence
cp all.json badpin.json
test_cmd $FIX pin badpin.json T.Pin T.A 'not an import'
test_status 2 usage-imports analyze --manifest badpin.json $RS --out badpin-report.json
test_cmd $FIX errors badpin-report.json T.Pin 'keep'

# Exports: an exported module must stay in reach, but its direct edge goes where another kept import reaches it
test_cmd $FIX chunk chunk4.json T.UmbBase T.UmbMid T.Umb
test_status 0 usage-imports project --manifest chunk4.json --out rs4.json
test_cmd $FIX manifest umb.json T.Umb T.UmbBase T.UmbMid T.Umb
test_status 1 usage-imports analyze --manifest umb.json --readsets rs4.json --out umb-plain-report.json
test_cmd $FIX expect umb-plain-report.json findings 1 'T.Umb remove=T.UmbMid,T.UmbBase'
test_cmd $FIX export umb.json T.Umb T.UmbMid T.UmbBase
test_status 1 usage-imports analyze --manifest umb.json --readsets rs4.json --out umb-report.json
test_cmd $FIX expect umb-report.json findings 1 'T.Umb remove=T.UmbBase keep=T.UmbMid/T.UmbMid/exported'
# An `exports` name that is not among the module's effective imports is bad evidence
cp umb.json badexport.json
test_cmd $FIX export badexport.json T.Umb T.Y
test_status 2 usage-imports analyze --manifest badexport.json --readsets rs4.json --out badexport-report.json
test_cmd $FIX errors badexport-report.json T.Umb 'exports'
# The dotted modules: the root namespace is read in the namespace position of a scope, and the analysis goes on
DOT="T.Cls T.Y T.«Notation.only» T.UseDotNota T.«Inst.only» T.UseDotInst"
test_cmd $FIX chunk chunk5.json $DOT
test_status 0 usage-imports project --manifest chunk5.json --out rs5.json
test_cmd $FIX manifest dot.json "$(echo $DOT | tr ' ' ,)" $DOT
test_status 1 usage-imports analyze --manifest dot.json --readsets rs5.json --out dot-report.json
test_cmd $FIX expect dot-report.json findings 6 'T.Cls' 'T.Y' 'T.«Notation.only»' \
  'T.UseDotNota remove=T.Y keep=T.«Notation.only»/T.«Notation.only»/read' \
  'T.«Inst.only» keep=T.Cls/T.Cls/read' \
  'T.UseDotInst remove=T.Cls,T.Y keep=T.«Inst.only»/T.«Inst.only»/read'
test_cmd $FIX hasroot rs5.json $DOT
# The root namespace is a name only in that position: in a module position it is bad evidence
cp rs5.json rs5-rootread.json
test_cmd $FIX rootread rs5-rootread.json T.UseDotNota
test_status 2 usage-imports analyze --manifest dot.json --readsets rs5-rootread.json --out dot-rootread-report.json
test_cmd $FIX errors dot-rootread-report.json T.UseDotNota 'root namespace'
# A provided scope can be of the root namespace too (a namespacesExt entry keyed by its namespace,
# src/Lean/Util/ModuleUsage.lean:796-797): its read set is read as any other, and the analysis is the same
cp rs4.json rs4-root.json
test_cmd $FIX rootscope rs4-root.json T.UmbMid
test_status 1 usage-imports analyze --manifest umb.json --readsets rs4-root.json --out umb-root-report.json
test_cmd cmp umb-report.json umb-root-report.json

# P1-2: T.A's header is read by T.HeaderConsumer, so none of T.A's imports may change
test_cmd $FIX chunk chunk7.json T.X T.A T.HeaderConsumer
test_status 0 usage-imports project --manifest chunk7.json --out rs7.json
test_cmd $FIX manifest hdr.json T.A T.X T.A T.HeaderConsumer
test_status 0 usage-imports analyze --manifest hdr.json --readsets rs7.json --out hdr-report.json
test_cmd $FIX expect hdr-report.json clean 1 'T.A unchanged=yes keep=T.X/T.X/unchanged'
# P1-3: removing T.PickA would reverse the order of Pick's providers, so the order filter keeps it; dropping T.PickB,
# which the umbrella reaches right after T.PickA, keeps every order
test_cmd $FIX chunk chunk8.json T.Pick T.PickA T.PickB T.PickUmbrella T.PickConsumer
test_status 0 usage-imports project --manifest chunk8.json --out rs8.json
test_cmd $FIX manifest pick.json T.PickConsumer T.Pick T.PickA T.PickB T.PickUmbrella T.PickConsumer
test_status 1 usage-imports analyze --manifest pick.json --readsets rs8.json --out pick-report.json
test_cmd $FIX expect pick-report.json findings 1 \
  'T.PickConsumer remove=T.PickB keep=T.PickA/T.PickA/order/T.PickConsumer,T.PickUmbrella/T.PickUmbrella/read'

# An incomplete reader freezes every module of its closure and keeps its own imports (review-usage-imports-r2.md R2-1):
# T.HeaderConsumer's record, incomplete, without its header observation, still keeps T.A's import of T.X (input A), and
# T.PickConsumer's, incomplete, without its instance read, still keeps its imports (input B)
cp rs7.json rs7-incomplete.json
test_cmd $FIX set rs7-incomplete.json T.HeaderConsumer complete false
test_cmd $FIX set rs7-incomplete.json T.HeaderConsumer incomplete '"unrecorded reads"'
test_cmd $FIX set rs7-incomplete.json T.HeaderConsumer headers '[]'
test_status 0 usage-imports analyze --manifest hdr.json --readsets rs7-incomplete.json --out hdr-incomplete-report.json
test_cmd $FIX expect hdr-incomplete-report.json clean 1 'T.A unchanged=yes keep=T.X/T.X/unchanged'
cp rs8.json rs8-incomplete.json
test_cmd $FIX set rs8-incomplete.json T.PickConsumer complete false
test_cmd $FIX set rs8-incomplete.json T.PickConsumer incomplete '"unrecorded reads"'
for k in classes scopes states; do test_cmd $FIX set rs8-incomplete.json T.PickConsumer $k '[]'; done
test_status 0 usage-imports analyze --manifest pick.json --readsets rs8-incomplete.json --out pick-incomplete-report.json
test_cmd $FIX expect pick-incomplete-report.json clean 1 \
  'T.PickConsumer incomplete=yes unchanged=yes keep=T.PickA/T.PickA/unchanged,T.PickB/T.PickB/unchanged,T.PickUmbrella/T.PickUmbrella/unchanged'

# A header observation of a module outside the manifest, or outside the reader's closure, is bad evidence
# (review-usage-imports-r2.md R2-3), in strict and report-only runs
cp rs7.json rs7-foreign-header.json
test_cmd $FIX addheader rs7-foreign-header.json T.HeaderConsumer T.NotInGraph
cp rs7.json rs7-outside-header.json
test_cmd $FIX addheader rs7-outside-header.json T.A T.HeaderConsumer
for c in foreign:T.HeaderConsumer outside:T.A; do
  test_status 2 usage-imports analyze --manifest hdr.json --readsets "rs7-${c%%:*}-header.json" \
    --out "hdr-${c%%:*}-strict.json"
  test_cmd $FIX errors "hdr-${c%%:*}-strict.json" "${c#*:}" 'header'
  test_status 2 usage-imports analyze --manifest hdr.json --readsets "rs7-${c%%:*}-header.json" \
    --out "hdr-${c%%:*}-ro.json" --report-only
  test_cmd $FIX errors "hdr-${c%%:*}-ro.json" "${c#*:}" 'header'
done

# T.Pick2Consumer keeps T.PickA for the order, and T.PickSide's own unused import of T.Y moves nothing
test_cmd $FIX chunk chunk9.json T.PickSide T.Pick2Consumer
test_status 0 usage-imports project --manifest chunk9.json --out rs9.json
test_cmd $FIX manifest pick2.json T.Pick2Consumer,T.PickSide \
  T.Pick T.PickA T.PickB T.PickUmbrella T.PickConsumer T.X T.Y T.PickSide T.Pick2Consumer
test_status 1 usage-imports analyze --manifest pick2.json --readsets rs8.json --readsets rs-xy.json \
  --readsets rs9.json --out pick2-report.json
test_cmd $FIX expect pick2-report.json findings 2 \
  'T.Pick2Consumer remove=T.PickB keep=T.PickA/T.PickA/order/T.Pick2Consumer,T.PickUmbrella/T.PickUmbrella/read,T.PickSide/T.PickSide/read' \
  'T.PickSide remove=T.Y keep=T.X/T.X/read'
# Both misplacements of T.OrdJ's discovery order are pinned in round 1 (each pin applied to the plan the next check
# reads, as the next round would keep the import), not one per round; round 2 changes no module, so it checks no order.
# The replacements, which have no order check, still drop both imports, for `verify` to judge
test_cmd $FIX chunk chunk-ord.json T.OrdP T.OrdQ T.OrdM1 T.OrdM2 T.OrdJ
test_status 0 usage-imports project --manifest chunk-ord.json --out rs-ord.json
test_cmd $FIX manifest ord.json T.OrdM1,T.OrdM2 T.OrdP T.OrdQ T.OrdM1 T.OrdM2 T.OrdJ
rc=0
"$LAKE" usage-imports analyze --manifest ord.json --readsets rs-ord.json --out ord-report.json --report-only \
  2> ord.err || rc=$?
cat ord.err
test_exp "$rc" = 0
test_cmd $FIX expect ord-report.json findings 2 'T.OrdM1 keep=T.OrdP/T.OrdP/order/T.OrdJ replace=-T.OrdP' \
  'T.OrdM2 keep=T.OrdQ/T.OrdQ/order/T.OrdJ replace=-T.OrdQ'
test_cmd grep -E '^usage-imports analyze: round 1: the order check pinned 2 imports' ord.err
test_cmd_fails grep -F 'stage round 2: order check' ord.err
# The removal loop's memo (a module whose `props` and order pins are the last round's keeps its finals) changes no
# report: each of these fixtures' reports again without it (USAGE_IMPORTS_TEST_NO_MEMO, for tests only), byte for
# byte. T.OrdM1 and T.OrdM2 get new pins in round 2, every other module keeps its finals
USAGE_IMPORTS_TEST_NO_MEMO=1 test_status 0 usage-imports analyze --manifest all.json $RS --out all-nomemo.json \
  --report-only
test_cmd cmp all-report-only.json all-nomemo.json
USAGE_IMPORTS_TEST_NO_MEMO=1 test_status 0 usage-imports analyze --manifest ord.json --readsets rs-ord.json \
  --out ord-nomemo.json --report-only
test_cmd cmp ord-report.json ord-nomemo.json
USAGE_IMPORTS_TEST_NO_MEMO=1 test_status 0 usage-imports analyze --manifest pick2.json --readsets rs8.json \
  --readsets rs-xy.json --readsets rs9.json --out pick2-nomemo.json --report-only
test_cmd cmp pick2-report.json pick2-nomemo.json
# No read is order-free (INTERFACE.md, Revision 17): T.NsUse's drop of T.NsA would reverse the providers of the
# namespace Foo, which only a lookup reads; the order filter keeps it all the same
test_cmd $FIX chunk chunk10.json T.NsA T.NsB T.NsUmb T.NsUse
test_status 0 usage-imports project --manifest chunk10.json --out rs10.json
test_cmd $FIX hasscope rs10.json T.NsUse Foo
test_cmd $FIX manifest ns.json T.NsUse T.NsA T.NsB T.NsUmb T.NsUse
test_status 0 usage-imports analyze --manifest ns.json --readsets rs10.json --out ns-report.json
test_cmd $FIX expect ns-report.json clean 1 'T.NsUse keep=T.NsA/T.NsA/order/T.NsUse,T.NsUmb/T.NsUmb/read'
# T.NsEnumUse enumerates the namespaces (review-usage-imports-r3.md R3-1): its drop of T.NsEnumA would reverse its two
# namespaces' providers and is refused; its drop of T.NsEnumB keeps every order
test_cmd $FIX chunk chunk12.json T.NsEnumA T.NsEnumB T.NsEnumUmb T.NsEnumUse
test_status 0 usage-imports project --manifest chunk12.json --out rs12.json
test_cmd $FIX hasstate rs12.json T.NsEnumUse Lean.namespacesExt
test_cmd $FIX manifest nsenum.json T.NsEnumUse T.NsEnumA T.NsEnumB T.NsEnumUmb T.NsEnumUse
test_status 1 usage-imports analyze --manifest nsenum.json --readsets rs12.json --out nsenum-report.json
test_cmd $FIX expect nsenum-report.json findings 1 \
  'T.NsEnumUse remove=T.NsEnumB keep=Lean/Lean/*,T.NsEnumA/T.NsEnumA/order/T.NsEnumUse,T.NsEnumUmb/T.NsEnumUmb/read'

# A module that gives a non-local attribute to a declaration a reader reads stays in its reach
# (review-usage-imports-r4.md R4-1): T.PA and T.PB give `reclassified`, which T.PBase declares, instance priorities,
# and both readers read T.PBase. T.PriorityOne keeps T.PA, its only path to T.PA, though nothing else of T.PA is read;
# T.PriorityUse reaches both through the umbrella, drops its edge to T.PB, and keeps the one to T.PA for the order
test_cmd $FIX chunk chunk13.json T.PBase T.PA T.PB T.PUmb T.PriorityUse T.PriorityOne
test_status 0 usage-imports project --manifest chunk13.json --out rs13.json
test_cmd $FIX attributes rs13.json T.PA T.PBase
test_cmd $FIX attributes rs13.json T.PB T.PBase
test_cmd $FIX manifest prio.json T.PriorityUse,T.PriorityOne T.PBase T.PA T.PB T.PUmb T.PriorityUse T.PriorityOne
test_status 1 usage-imports analyze --manifest prio.json --readsets rs13.json --out prio-report.json
test_cmd $FIX expect prio-report.json findings 2 \
  'T.PriorityUse remove=T.PB keep=Lean/Lean/*,T.PA/T.PA/order/T.PriorityUse,T.PUmb/T.PUmb/read' \
  'T.PriorityOne keep=T.PA/T.PA/read,Lean/Lean/*'

# A genuine read of T.Deprecated's deprecation entry by the compile's own code: the filter takes every read of that
# extension's module entries for the header's own check, and proposes dropping the import; `verify` refuses it below
test_cmd $FIX chunk chunk6.json T.Deprecated T.UseDeprecated
test_status 0 usage-imports project --manifest chunk6.json --out rs6.json
test_cmd $FIX manifest dep.json T.UseDeprecated T.Deprecated T.UseDeprecated
test_status 1 usage-imports analyze --manifest dep.json --readsets rs6.json --out dep-report.json
test_cmd $FIX expect dep-report.json findings 1 'T.UseDeprecated remove=T.Deprecated keep=Lean/Lean/*'

# The gate's cases (INTERFACE.md, section `verify`): the order filter proposes each drop of T.GateY, and T.ReplUse's
# replacement imports the two providers of RC's instances in name order
GATE="T.GateX T.GateY T.GateImports T.GateCount T.RC T.RP1 T.RP2 T.RUmb T.ReplUse"
test_cmd $FIX chunk chunkG.json $GATE
test_status 0 usage-imports project --manifest chunkG.json --out rsG.json
test_cmd $FIX manifest g.json T.GateImports,T.GateCount,T.ReplUse $GATE
test_status 1 usage-imports analyze --manifest g.json --readsets rsG.json --out g-report.json
test_cmd $FIX expect g-report.json findings 3 \
  'T.GateImports remove=T.GateY keep=Lean/Lean/*,T.GateX/T.GateX/read' \
  'T.GateCount remove=T.GateY keep=Lean/Lean/*,T.GateX/T.GateX/read' \
  'T.ReplUse remove=T.GateY keep=T.RUmb/*/read replace=-T.RUmb,+T.RP1<T.RUmb,+T.RP2<T.RUmb'
STAMP="T.StampBase T.GateY T.StampEdit T.Stamp"
test_cmd $FIX chunk chunkS.json $STAMP
test_status 0 usage-imports project --manifest chunkS.json --out rsS.json
test_cmd $FIX manifest stamp.json T.StampEdit $STAMP
test_status 1 usage-imports analyze --manifest stamp.json --readsets rsS.json --out stamp-report.json
test_cmd $FIX expect stamp-report.json findings 1 'T.StampEdit remove=T.GateY keep=T.StampBase/T.StampBase/read'

# The red team's 23 readers (usage-imports-order-redteam.md): each original proposal dropped the reader's import of A,
# which reverses A and B; the filter keeps that import, and `verify` checks whatever it proposes (below)
RT="Priority AttrKind Reducibility Univ OutParams CSimp Hints Pass Folder Matcher DupDoc DupRange DupTag DupImpl"
RT="$RT DupExtern DupEnum KernelWinner ModuleOrder ModuleIndex DeclIndex DirectImports Indirect"
RTMODS="" RTUSE=""
for c in $RT; do
  for p in Base A B Umb Use; do RTMODS="$RTMODS R.$c$p"; done
  RTUSE="$RTUSE,R.${c}Use"
done
for p in Base A B Umb Use; do RTMODS="$RTMODS N.NativeInit$p"; done
RTUSE="${RTUSE#,},N.NativeInitUse"
test_cmd $FIX chunk chunkR.json $RTMODS
test_status 0 usage-imports project --manifest chunkR.json --out rsR.json
test_cmd $FIX manifest rt.json "$RTUSE" $RTMODS
test_status 1 usage-imports analyze --manifest rt.json --readsets rsR.json --out rt-report.json
for c in $RT NativeInit; do
  l=R; [ "$c" = NativeInit ] && l=N
  test_cmd $FIX keeps rt-report.json "$l.${c}Use" "$l.${c}A" "$l.${c}Umb"
done

# Missing read set: chunk0 (T.Clean) is not projected
test_status 2 usage-imports analyze --manifest all.json --readsets rs1.json --readsets rs2.json --readsets rs3.json \
  --out norecord-report.json
test_cmd $FIX errors norecord-report.json T.Clean 'no read set'

# Kept records (INTERFACE.md Revision 5). T.Top's records as the gate keeps them: the earlier compile's, bound to its
# DIGESTS, with the gate's usage verdict for them. Then the upstream cut: T.Mid drops its import of T.Extra and
# compiles again, so T.Top's current closure (T.Mid, T.Base) is smaller than its recorded one (T.Mid, T.Base, T.Extra).
earlier=$($FIX plain kept T.Top)
printf 'import T.Base\ndef mid : Nat := base\n' > T/Mid.lean
test_run build T.Mid
test_cmd $FIX chunk cut.json T.Base T.Extra T.Mid
test_status 0 usage-imports project --manifest cut.json --out rs-cut.json
test_cmd $FIX manifest cut-manifest.json T.Top T.Top T.Base T.Extra T.Mid
# A keep verdict for these records: the smaller closure is accepted, and the read set stands as recorded
printf '{"version":1,"modules":[%s]}\n' "$($FIX verdict keep "$earlier" keep)" > kept.json
test_status 0 usage-imports project --manifest kept.json --out rs-kept.json
test_status 0 usage-imports analyze --manifest cut-manifest.json --readsets rs-kept.json --readsets rs-cut.json \
  --out kept-report.json
test_cmd $FIX expect kept-report.json clean 1 'T.Top keep=T.Mid/T.Mid/read'
# The same records with no verdict: refused
printf '{"version":1,"modules":[%s]}\n' "$earlier" > unkept.json
test_status 0 usage-imports project --manifest unkept.json --out rs-unkept.json
test_status 2 usage-imports analyze --manifest cut-manifest.json --readsets rs-unkept.json --readsets rs-cut.json \
  --out unkept-report.json
test_cmd $FIX errors unkept-report.json T.Top 'closure'
# A compile verdict certifies nothing: refused as with none
printf '{"version":1,"modules":[%s]}\n' "$($FIX verdict compiled "$earlier" 'compile: its closure changed')" \
  > compiled.json
test_status 0 usage-imports project --manifest compiled.json --out rs-compiled.json
test_status 2 usage-imports analyze --manifest cut-manifest.json --readsets rs-compiled.json --readsets rs-cut.json \
  --out compiled-report.json
test_cmd $FIX errors compiled-report.json T.Top 'closure'
# A keep verdict for other records: project refuses it
printf '{"version":1,"modules":[%s]}\n' "$($FIX verdict other "$earlier" keep other)" > other.json
test_status 2 usage-imports project --manifest other.json --out rs-other.json
test_cmd $FIX errors rs-other.json T.Top 'verdict'
# A closure that gained a module (the manifest has T.Mid also import T.Y) is refused even with the keep verdict
test_cmd $FIX manifest gained.json T.Top T.Top T.Base T.Extra T.Mid T.Y
test_cmd $FIX header gained.json T.Mid T.Base T.Y
test_status 2 usage-imports analyze --manifest gained.json --readsets rs-kept.json --readsets rs-cut.json \
  --readsets rs1.json --out gained-report.json
test_cmd $FIX errors gained-report.json T.Top 'closure'

# A module its library does not list (U.Mid, built as an import of U, the library's root), and an importer that only
# a second library's root reaches and the manifest leaves out (V.Use reads `y` through U.Edge's import of T.Y): their
# analyses, before any `verify` builds with the cutoff off
UMODS="U.Leaf T.Y U.Mid U"
test_cmd $FIX chunk chunkU.json $UMODS
test_status 0 usage-imports project --manifest chunkU.json --out rsU.json
test_cmd $FIX manifest u.json U.Mid,U $UMODS
test_status 1 usage-imports analyze --manifest u.json --readsets rsU.json --out u-report.json
test_cmd $FIX expect u-report.json findings 2 'U.Mid remove=T.Y keep=U.Leaf/U.Leaf/read' 'U keep=U.Mid/U.Mid/read'
EMODS="T.Y U.Edge"
test_cmd $FIX chunk chunkE.json $EMODS
test_status 0 usage-imports project --manifest chunkE.json --out rsE.json
test_cmd $FIX manifest e.json U.Edge $EMODS
test_status 1 usage-imports analyze --manifest e.json --readsets rsE.json --out e-report.json
test_cmd $FIX expect e-report.json findings 1 'U.Edge remove=T.Y'

# A bad argument is exit 2, never 1 (findings)
test_status 2 usage-imports analyze --manifest all.json --no-such-option
test_status 2 usage-imports frobnicate
test_status 2 usage-imports verify --manifest all.json --out none.json
test_status 2 usage-imports verify --manifest all.json --report all-report.json --out none.json --plant T.NotARow

# `verify` (INTERFACE.md, section `verify`), after every `project`: its builds have the usage cutoff off, and each
# compiles again what it compares. The modules of each manifest are its targets.
targets() { for m in "$@"; do printf '+%s ' "$m"; done; }

# The full report, the plain removals in the first round, the replacements after them; the sources are as they were
# after it, and the build repeats. Every proposal holds but T.A's replacement: it drops T.A's import of T.X, which
# T.HeaderConsumer, outside the manifest, checks in T.A's header; `verify` builds it, as an importer of T.A
test_status 1 usage-imports verify --manifest all.json --report all-report.json --out all-verify.json $(targets $ALL)
test_cmd $FIX vexpect all-verify.json dropped 'T.X' 'T.Clean' 'T.Down' \
  'T.A replace=dropped' 'T.B remove=verified' 'T.Unused remove=verified' \
  'T.Overlap remove=verified replace=verified' 'T.UseNota remove=verified' 'T.UseInst remove=verified' \
  'T.Reexp remove=verified' 'T.UsePub remove=verified replace=verified' \
  'T.UsePriv remove=verified replace=verified' 'T.Pin remove=verified' determinism=ok
test_cmd grep -F 'the outputs of T.HeaderConsumer differ (missing' all-verify.json
test_cmd grep -Fx 'import T.Y' T/Unused.lean
test_cmd grep -Fx 'import T.A' T/Overlap.lean

# The red team's 23 readers: every drop the filter proposes holds
test_status 0 usage-imports verify --manifest rt.json --report rt-report.json --out rt-verify.json $(targets $RTMODS)
test_cmd $FIX vexpect rt-verify.json verified determinism=ok

# The genuine body read of T.Deprecated's deprecation entry: the filter's proposal fails T.UseDeprecated's build
test_status 1 usage-imports verify --manifest dep.json --report dep-report.json --out dep-verify.json \
  $(targets T.Deprecated T.UseDeprecated)
test_cmd $FIX vexpect dep-verify.json dropped 'T.UseDeprecated remove=dropped' determinism=ok
test_cmd grep -F 'the outputs of T.UseDeprecated differ (missing' dep-verify.json

# What the filter proposes and the gate refuses: T.GateImports's build fails, T.GateCount's builds and its `.olean`
# differs, and T.ReplUse's replacement fails while its plain removal holds
test_status 1 usage-imports verify --manifest g.json --report g-report.json --out g-verify.json $(targets $GATE)
test_cmd $FIX vexpect g-verify.json dropped 'T.GateImports remove=dropped' 'T.GateCount remove=dropped' \
  'T.ReplUse remove=verified replace=dropped' determinism=ok
test_cmd grep -F 'the outputs of T.GateImports differ (missing' g-verify.json
test_cmd grep -F 'the outputs of T.GateCount differ (olean' g-verify.json

# The planted-difference control: a declaration planted in T.Unused's edited source must drop its proposal
test_status 1 usage-imports verify --manifest unused.json --report unused-report.json --out plant-verify.json \
  --plant T.Unused $(targets T.X T.Y T.Unused)
test_cmd $FIX vexpect plant-verify.json dropped 'T.Unused remove=dropped' plant=detected determinism=ok
test_cmd_fails grep -F usageImportsPlanted T/Unused.lean

# The determinism control: with stamp.on, T.Stamp's compile writes its time, so its outputs differ between two builds
# of the same sources, and no proposal can be certified
touch stamp.on
test_status 2 usage-imports verify --manifest stamp.json --report stamp-report.json --out stamp-verify.json \
  $(targets $STAMP)
rm stamp.on
test_cmd $FIX vexpect stamp-verify.json invalid 'T.StampEdit remove=invalid' determinism=differs:T.Stamp

# U.Mid: `verify` finds it as Lake does, and verifies dropping its unread import of T.Y
test_status 0 usage-imports verify --manifest u.json --report u-report.json --out u-verify.json +U
test_cmd $FIX vexpect u-verify.json verified 'U.Mid remove=verified' 'U' determinism=ok

# V.Use: the analysis, which does not see it, proposes dropping U.Edge's import of T.Y; `verify` builds V.Use, through
# V's root, and drops the proposal, though its targets name U.Edge alone
test_status 1 usage-imports verify --manifest e.json --report e-report.json --out e-verify.json +U.Edge
test_cmd $FIX vexpect e-verify.json dropped 'U.Edge remove=dropped' determinism=ok
test_cmd grep -F 'the outputs of V.Use differ (missing' e-verify.json
