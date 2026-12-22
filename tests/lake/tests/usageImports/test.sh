#!/usr/bin/env bash
source ../common.sh

# `lake usage-imports`: the imports each module's usage records show it can drop, decided jointly over the header graph
# (INTERFACE.md at the repository root). Lake builds the fixture with the usage cutoff on; fixture.py writes the
# manifests from the records it packed, and checks the reports.

./clean.sh
mkdir work
cd work

export LAKE_CACHE_DIR=
export LAKE_ARTIFACT_CACHE=false LAKE_USAGE_CUTOFF=1
PY="${PYTHON:-python3}"
FIX="$PY ../fixture.py"

mkdir T
printf 'name = "p"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\nglobs = ["T.+"]\n' > lakefile.toml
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
# A genuine read of an import's deprecation entry by the compile's own code (review-usage-imports.md P1-1): the header's
# check of the same import is suppressed, so the only read of T.Deprecated is the body's, which keeps the import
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
# Instance order read only through a local instance (INTERFACE.md Revision 16): T.GhostUse's search for Ghost is answered
# by its own local instance, so the order of T.GhostA's and T.GhostB's global instances, which the umbrella reverses,
# reaches nothing it does; T.GhostReader hands Ghost's candidates to its own code (`getInstances`), so their order does
printf 'class Ghost where\n  v : Nat\n' > T/Ghost.lean
printf 'import T.Ghost\ninstance ghostA : Ghost := ⟨1⟩\n' > T/GhostA.lean
printf 'import T.Ghost\ninstance ghostB : Ghost := ⟨2⟩\n' > T/GhostB.lean
printf 'import T.GhostB\nimport T.GhostA\ndef ghostMarker : Nat := 0\n' > T/GhostUmbrella.lean
printf 'import T.GhostA\nimport T.GhostB\nimport T.GhostUmbrella\n' > T/GhostUse.lean
printf 'def ghostLocal [Ghost] : Nat := Ghost.v\nexample : ghostMarker = 0 := rfl\n' >> T/GhostUse.lean
cat > T/GhostReader.lean <<'EOF'
import Lean
import T.GhostA
import T.GhostB
import T.GhostUmbrella
open Lean Meta in
run_meta do
  let insts ← SynthInstance.getInstances (mkConst ``Ghost)
  unless insts.size == 2 do throwError "expected the two instances of Ghost"
example : ghostMarker = 0 := rfl
EOF
# An order-free extension: T.NsUse reads the namespace Foo, which T.NsA and T.NsB both register; dropping its redundant
# import of T.NsA reverses their order, which namespacesExt's join cannot observe
printf 'namespace Foo\ndef a : Nat := 1\nend Foo\n' > T/NsA.lean
printf 'namespace Foo\ndef b : Nat := 2\nend Foo\n' > T/NsB.lean
printf 'import T.NsB\nimport T.NsA\ndef u : Nat := 0\n' > T/NsUmb.lean
printf 'import T.NsA\nimport T.NsUmb\nnamespace Foo\ntheorem nsUse : a + u = 1 := rfl\nend Foo\n' > T/NsUse.lean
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
test_run build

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

# Every legacy module analyzed: findings
test_cmd $FIX manifest all.json "$LEGACY" $ALL
test_cmd $FIX pin all.json T.Pin T.X 'CI selects its theorems'
test_status 1 usage-imports analyze --manifest all.json $RS --out all-report.json
test_cmd $FIX expect all-report.json findings 17 \
  'T.X' 'T.Y' 'T.Nota' 'T.Cls' \
  'T.A remove=T.X' \
  'T.B remove=T.X' \
  'T.Clean keep=T.X/T.X/read' \
  'T.Unused remove=T.Y keep=T.X/T.X/read,Std.Data.HashMap/Std.Data.HashMap/*' \
  'T.Overlap remove=T.A,T.B add=T.X<T.A+T.B' \
  'T.UseNota remove=T.Y keep=T.Nota/T.Nota/read' \
  'T.Inst keep=T.Cls/T.Cls/read' \
  'T.UseInst remove=T.Cls,T.Y keep=T.Inst/T.Inst/read' \
  'T.Reexp remove=T.Y keep=T.X/T.X/consumer/T.Down' \
  'T.Down keep=T.Reexp/T.Reexp/read' \
  'T.UsePub remove=T.MPub,T.Y add=T.MBase<T.MPub' \
  'T.UsePriv remove=T.MPriv,T.Y add=T.MBase2<T.MPriv' \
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
test_cmd grep -F 'usage-imports analyze: T.Overlap: remove import T.A' findings.err
test_cmd grep -F 'usage-imports analyze: T.Overlap: add import T.X' findings.err
test_cmd grep -F 'usage-imports analyze: T.Unused: remove import T.Y' findings.err
test_cmd cmp all-report-strict.json all-report-only.json
rc=0
"$LAKE" usage-imports analyze --manifest all.json $RS --out all-report-only2.json --report-only 2> report-only.err ||
  rc=$?
test_exp "$rc" = 0
test_cmd_fails grep -F ': remove import' report-only.err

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
# P1-3: removing T.PickA and T.PickB would reverse the order of Pick's providers, so T.PickConsumer's edit is refused
test_cmd $FIX chunk chunk8.json T.Pick T.PickA T.PickB T.PickUmbrella T.PickConsumer
test_status 0 usage-imports project --manifest chunk8.json --out rs8.json
test_cmd $FIX manifest pick.json T.PickConsumer T.Pick T.PickA T.PickB T.PickUmbrella T.PickConsumer
test_status 0 usage-imports analyze --manifest pick.json --readsets rs8.json --out pick-report.json
test_cmd $FIX expect pick-report.json clean 1 \
  'T.PickConsumer unchanged=yes keep=T.PickA/T.PickA/unchanged,T.PickB/T.PickB/unchanged,T.PickUmbrella/T.PickUmbrella/unchanged'

# Revision 16: T.GhostUse's search for Ghost tried no global candidate, so Ghost is not among its ordered classes, and the
# reorder that its removal of T.GhostA and T.GhostB makes is allowed; T.GhostReader received Ghost's candidates, so Ghost
# is, and the same edit is refused; T.PickConsumer tried Pick's global candidates, and stays refused (above)
test_cmd $FIX chunk chunk11.json T.Ghost T.GhostA T.GhostB T.GhostUmbrella T.GhostUse T.GhostReader
test_status 0 usage-imports project --manifest chunk11.json --out rs11.json
test_cmd $FIX ordered rs11.json T.GhostUse - Ghost
test_cmd $FIX ordered rs11.json T.GhostReader Ghost
test_cmd $FIX ordered rs8.json T.PickConsumer Pick
test_cmd $FIX manifest ghost.json T.GhostUse,T.GhostReader T.Ghost T.GhostA T.GhostB T.GhostUmbrella T.GhostUse T.GhostReader
test_status 1 usage-imports analyze --manifest ghost.json --readsets rs11.json --out ghost-report.json
test_cmd $FIX expect ghost-report.json findings 2 \
  'T.GhostUse remove=T.GhostA,T.GhostB keep=T.GhostUmbrella/T.GhostUmbrella/read' \
  'T.GhostReader unchanged=yes keep=T.GhostA/T.GhostA/unchanged,T.GhostB/T.GhostB/unchanged,T.GhostUmbrella/T.GhostUmbrella/unchanged,Lean/Lean/unchanged'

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

# Attribution: T.Pick2Consumer's reorder freezes T.Pick2Consumer, and not T.PickSide, whose edit moves no provider
test_cmd $FIX chunk chunk9.json T.PickSide T.Pick2Consumer
test_status 0 usage-imports project --manifest chunk9.json --out rs9.json
test_cmd $FIX manifest pick2.json T.Pick2Consumer,T.PickSide \
  T.Pick T.PickA T.PickB T.PickUmbrella T.PickConsumer T.X T.Y T.PickSide T.Pick2Consumer
test_status 1 usage-imports analyze --manifest pick2.json --readsets rs8.json --readsets rs-xy.json \
  --readsets rs9.json --out pick2-report.json
test_cmd $FIX expect pick2-report.json findings 2 \
  'T.Pick2Consumer unchanged=yes keep=T.PickA/T.PickA/unchanged,T.PickB/T.PickB/unchanged,T.PickUmbrella/T.PickUmbrella/unchanged,T.PickSide/T.PickSide/unchanged' \
  'T.PickSide remove=T.Y keep=T.X/T.X/read'
# Order-free: reversing the providers of the namespace Foo does not freeze T.NsUse's edit
test_cmd $FIX chunk chunk10.json T.NsA T.NsB T.NsUmb T.NsUse
test_status 0 usage-imports project --manifest chunk10.json --out rs10.json
test_cmd $FIX hasscope rs10.json T.NsUse Foo
test_cmd $FIX manifest ns.json T.NsUse T.NsA T.NsB T.NsUmb T.NsUse
test_status 1 usage-imports analyze --manifest ns.json --readsets rs10.json --out ns-report.json
test_cmd $FIX expect ns-report.json findings 1 'T.NsUse remove=T.NsA keep=T.NsUmb/T.NsUmb/read'
# Not order-free: T.NsEnumUse reads namespacesExt's whole state, which enumerates; its edit, which would reverse the
# providers of its two namespaces, is refused (review-usage-imports-r3.md R3-1)
test_cmd $FIX chunk chunk12.json T.NsEnumA T.NsEnumB T.NsEnumUmb T.NsEnumUse
test_status 0 usage-imports project --manifest chunk12.json --out rs12.json
test_cmd $FIX hasstate rs12.json T.NsEnumUse Lean.namespacesExt
test_cmd $FIX manifest nsenum.json T.NsEnumUse T.NsEnumA T.NsEnumB T.NsEnumUmb T.NsEnumUse
test_status 0 usage-imports analyze --manifest nsenum.json --readsets rs12.json --out nsenum-report.json
test_cmd $FIX expect nsenum-report.json clean 1 \
  'T.NsEnumUse unchanged=yes keep=T.NsEnumA/T.NsEnumA/unchanged,T.NsEnumB/T.NsEnumB/unchanged,T.NsEnumUmb/T.NsEnumUmb/unchanged,Lean/Lean/unchanged'

# Revision 17 (review-usage-imports-r4.md R4-1): a name read by name is exempt from the order check only when one
# module provides it. T.PriorityUse's `reclassified` has three providers (T.PBase declares it, T.PA and T.PB give it a
# priority), and its edit, which would reverse T.PA and T.PB, is refused; T.PriorityOne's has one besides its
# declaring module, T.PA, which must stay in reach although nothing else of T.PA is read
test_cmd $FIX chunk chunk13.json T.PBase T.PA T.PB T.PUmb T.PriorityUse T.PriorityOne
test_status 0 usage-imports project --manifest chunk13.json --out rs13.json
test_cmd $FIX manifest prio.json T.PriorityUse,T.PriorityOne T.PBase T.PA T.PB T.PUmb T.PriorityUse T.PriorityOne
test_status 0 usage-imports analyze --manifest prio.json --readsets rs13.json --out prio-report.json
test_cmd $FIX expect prio-report.json clean 2 \
  'T.PriorityUse unchanged=yes keep=T.PA/T.PA/unchanged,T.PB/T.PB/unchanged,T.PUmb/T.PUmb/unchanged,Lean/Lean/unchanged' \
  'T.PriorityOne keep=T.PA/T.PA/read,Lean/Lean/*'
test_cmd $FIX named rs13.json T.PriorityUse reclassified T.PA,T.PB,T.PBase
test_cmd $FIX named rs13.json T.PriorityOne reclassified T.PA,T.PBase

# The genuine body read keeps T.Deprecated, beside `import Lean`, which no other import reaches
test_cmd $FIX chunk chunk6.json T.Deprecated T.UseDeprecated
test_status 0 usage-imports project --manifest chunk6.json --out rs6.json
test_cmd $FIX manifest dep.json T.UseDeprecated T.Deprecated T.UseDeprecated
test_status 0 usage-imports analyze --manifest dep.json --readsets rs6.json --out dep-report.json
test_cmd $FIX expect dep-report.json clean 1 'T.UseDeprecated keep=T.Deprecated/T.Deprecated/read,Lean/Lean/*'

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

# A bad argument is exit 2, never 1 (findings)
test_status 2 usage-imports analyze --manifest all.json --no-such-option
test_status 2 usage-imports frobnicate
