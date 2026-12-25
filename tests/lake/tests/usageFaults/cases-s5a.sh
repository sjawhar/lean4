#!/usr/bin/env bash
# S5a's slice of the fault suite (`index` questions: simp, simprocs, instances, grind), sourced by `cases.sh` and run by
# `s5a/test.sh`. Each pair: a joined entry that B's retrieval returns (B must compile, on an `index` question) and its
# twin that the retrieval does not return (B must be kept). Then the fail-closed readers: a stored trace with a question
# of an unknown kind, and a closure module's contribution record with a section of an unknown tag, each make B compile
# with `binding`, naming the item; their twins keep. Uses the base package of `cases.sh` (`jr_*`).

# s5a_expect_log ERE: the build `uf_at` names logged a line matching ERE (a decision's reason as `lake build -v`
# prints it; the decision record holds the rule, not its sentence).
s5a_expect_log() {
  if grep -qE "$1" "$UF_OUT.$uf_cur.log"; then echo "EXPECT ok: build $uf_cur logged /$1/"
  else uf_fail "EXPECT build $uf_cur logs /$1/"; fi
}

## simp. B's `simp` asks about `myF (myG 3)` (`jr_b_simp`). `s5a_simp_sel`: J's lemma about `myF (myG n)`, of higher
## priority, is returned by B's query and rewrites to `myQ 3`: B compiles on an `index` question. Twins: J's lemma about
## `myF (myQ n)` (B's query keys `myG` at that position: not returned), and one about `zNew` (another root key).
s5a_simp_sel_s0() { jr_files "$jr_b_simp"; }
s5a_simp_sel_s1() { jr_join 'import T.A' '@[simp high] theorem myF_myG2 (n : Nat) : myF (myG n) = myQ n := rfl'; }
s5a_simp_sel_check() { uf_expect T.B compile question '^index '; }
s5a_simp_sel_obs=T.B
s5a_simp_samehead_s0() { jr_files "$jr_b_simp"; }
s5a_simp_samehead_s1() { jr_join 'import T.A' '@[simp] theorem myF_myQ (n : Nat) : myF (myQ n) = n := rfl'; }
s5a_simp_samehead_check() { uf_keep_bc; }
s5a_simp_otherroot_s0() { jr_files "$jr_b_simp"; }
s5a_simp_otherroot_s1() {
  jr_join 'import T.A' 'def zNew (n : Nat) : Nat := n' '@[simp] theorem zNew_eq (n : Nat) : zNew n = n := rfl'
}
s5a_simp_otherroot_check() { uf_keep_bc; }

## Instances. B synthesizes `MyC Nat` (`jr_b_inst`). `s5a_inst_prio`: J's instance `MyC Nat` of higher priority is
## returned and taken: B compiles on an `index` question and reduces to 2. Twins: J's instance `MyC Int` (same class,
## not unified with `MyC Nat`), and one of another class.
s5a_inst_prio_s0() { jr_files "$jr_b_inst"; }
s5a_inst_prio_s1() { jr_join 'import T.A' 'instance (priority := high) instJ : MyC Nat := ⟨2⟩'; }
s5a_inst_prio_check() { uf_expect T.B compile question '^index '; }
s5a_inst_prio_obs=T.B
s5a_inst_othertype_s0() { jr_files "$jr_b_inst"; }
s5a_inst_othertype_s1() { jr_join 'import T.A' 'instance (priority := high) instJInt : MyC Int := ⟨2⟩'; }
s5a_inst_othertype_check() { uf_keep_bc; }
s5a_inst_otherclass_s0() { jr_files "$jr_b_inst"; }
s5a_inst_otherclass_s1() {
  jr_join 'import T.A' 'class MyD (α : Type) where' '  d : Nat' 'instance instJD : MyD Nat := ⟨2⟩'
}
s5a_inst_otherclass_check() { uf_keep_bc; }

## grind. A's `gQ` is irreducible, so B's `grind` proves `gQ 3 = 3` only with a theorem about `gQ`. `s5a_grind_found`:
## J's `@[grind =]` theorem about `gQ`, a symbol B's grind finds: B's goal is now proved (1, not 2) and B compiles on an
## `index` question. Twin: J's theorem about `zNew`, a symbol B's grind never finds: kept.
s5a_grind_files() {
  jr_package
  jr_a '@[irreducible] def gQ (n : Nat) : Nat := n'
  jr_x ''
  jr_b $'def b0 : Nat := x0\ndef v : Nat := by\n  first | (suffices _h : gQ 3 = 3 from 1; grind) | exact 2\n#reduce v'
  jr_c
}
s5a_grind_found_s0() { s5a_grind_files; }
s5a_grind_found_s1() { jr_join 'import T.A' '@[grind =] theorem gQ_eq (n : Nat) : gQ n = n := by unfold gQ; rfl'; }
s5a_grind_found_check() { uf_expect T.B compile question '^index '; }
s5a_grind_found_obs=T.B
s5a_grind_unfound_s0() { s5a_grind_files; }
s5a_grind_unfound_s1() {
  jr_join 'import T.A' 'def zNew (n : Nat) : Nat := n' '@[grind =] theorem zNew_eq (n : Nat) : zNew n = n := rfl'
}
s5a_grind_unfound_check() { uf_keep_bc; }

## The root probe (`mayMatchPrefix`). B's `simp` on `myH2 3 4` probes root key `myH2/1` before it queries the prefix
## `myH2 3`. `s5a_probe_samebucket`: A's lemma about `myH2 0` fills that bucket, and J adds one about `myH2 1`: the probe
## still finds the bucket and the prefix query does not return J's lemma: kept. `s5a_probe_newbucket`: A has no lemma
## in that bucket, so J's lemma about `myH2 1` makes the probe find one: B compiles on an `index` question.
s5a_probe_b=$'def b0 : Nat := x0\ndef v : Nat := by\n  first | (suffices _h : myH2 3 4 = myH2 3 4 from 1; simp) | exact 2\n#reduce v'
s5a_probe_files() {
  jr_package
  jr_a 'def myH2 (a b : Nat) : Nat := a + b' "$@"
  jr_x ''
  jr_b "$s5a_probe_b"
  jr_c
}
s5a_probe_samebucket_s0() { s5a_probe_files '@[simp] theorem myH2_zero : myH2 0 = fun b => 0 + b := rfl'; }
s5a_probe_samebucket_s1() { jr_join 'import T.A' '@[simp] theorem myH2_one : myH2 1 = fun b => 1 + b := rfl'; }
s5a_probe_samebucket_check() { uf_keep_bc; }
s5a_probe_newbucket_s0() { s5a_probe_files; }
s5a_probe_newbucket_s1() { s5a_probe_samebucket_s1; }
s5a_probe_newbucket_check() { uf_expect T.B compile question '^index '; }

## The probe of a root that only builtin entries fill. X imports `Lean` in both states, so no toolchain module joins and
## J can declare a simproc. B's `simp` meets `ite` applied to one argument more than its simprocs' keys, so it probes
## root `ite/5` of the `pre` simprocs, which holds only the builtin `reduceIte` and `dreduceIte`: the probe's answer is
## `true` in every compile, and Lake must add the toolchain's builtin roots to the closure rows to compute it.
## `s5a_probe_builtin`: J joins with a plain declaration: kept. `s5a_probe_builtin_twin`: J's simproc under that root
## for `ite` at type `Nat`, which B's query (at type `Nat → Nat`) does not return: the probe still finds the root: kept.
## `s5a_probe_builtin_sel`: J's simproc for `ite` at type `Nat → Nat`, which B's prefix query returns: B compiles on an
## `index` question.
s5a_lean_x() { printf 'import T.A\nimport Lean\n%s\ndef x0 : Nat := 0\n' "$1" > T/X.lean; }
s5a_pb_b=$'def b0 : Nat := x0\ndef v : Nat := by\n  first | (suffices _h : (if (3 : Nat) = 4 then myF else myG) 3 = myG 3 from 1; simp) | exact 2\n#reduce v'
s5a_pb_files() { jr_package; jr_a; s5a_lean_x ''; jr_b "$s5a_pb_b"; jr_c; }
s5a_pb_join() { uf_w T/J.lean 'import Lean' 'open Lean Meta Simp' "$@"; s5a_lean_x 'import T.J'; }
# s5a_pb_questions: B's questions about the simprocs, from its `.qtrace` (`qtrace.lean`), one `QUESTION` line each.
s5a_pb_questions() {
  "$LAKE" env lean --run "$uf_here/qtrace.lean" .lake/build/lib/lean/T/B.qtrace 2>&1 | grep -i simproc |
    sed 's/^/QUESTION T.B: /' | sort -u
}
s5a_probe_builtin_s0() { s5a_pb_files; }
s5a_probe_builtin_s1() { s5a_pb_join 'def jPlain : Nat := 1'; }
s5a_probe_builtin_check() { s5a_pb_questions; uf_keep_bc; }
s5a_probe_builtin_twin_s0() { s5a_pb_files; }
s5a_probe_builtin_twin_s1() { s5a_pb_join 'simproc ↓ jIteNat (@ite Nat _ _ _ _) := fun _ => return .continue'; }
s5a_probe_builtin_twin_check() { s5a_pb_questions; uf_keep_bc; }
s5a_probe_builtin_sel_s0() { s5a_pb_files; }
s5a_probe_builtin_sel_s1() { s5a_pb_join 'simproc ↓ jIteFun (@ite (Nat → Nat) _ _ _ _) := fun _ => return .continue'; }
s5a_probe_builtin_sel_check() { uf_expect T.B compile question '^index '; }

## A simproc's declaration is read where simp tries it (`noteSimprocTried`: `const`, field `exact`, which covers its
## code), never at the import: the toolchain's sets import their entries lazily (`toSimprocEntryLazy`). J declares the
## same simproc in both states, and state 1 edits only its body. `s5a_simproc_code`: J's `jIteFun`, which B's simp
## tries: B compiles on `const jIteFun`. `s5a_simproc_code_twin`: J's `jIteNat`, which B's query never returns: kept.
s5a_sp_v0='fun _ => return .continue'
s5a_sp_v1='fun e => if e.isApp then return .continue else return .continue'
s5a_simproc_code_s0() { s5a_pb_files; s5a_pb_join "simproc ↓ jIteFun (@ite (Nat → Nat) _ _ _ _) := $s5a_sp_v0"; }
s5a_simproc_code_s1() { s5a_pb_join "simproc ↓ jIteFun (@ite (Nat → Nat) _ _ _ _) := $s5a_sp_v1"; }
s5a_simproc_code_check() { uf_expect T.B compile question '^const jIteFun( |$)'; }
s5a_simproc_code_twin_s0() { s5a_pb_files; s5a_pb_join "simproc ↓ jIteNat (@ite Nat _ _ _ _) := $s5a_sp_v0"; }
s5a_simproc_code_twin_s1() { s5a_pb_join "simproc ↓ jIteNat (@ite Nat _ _ _ _) := $s5a_sp_v1"; }
s5a_simproc_code_twin_check() { uf_keep_bc; }

## A simproc set a library registers keeps the eager import (`toSimprocEntry`), which throws on an entry whose
## declaration does not evaluate, and the strict policy, so its import asks the set's `whole` question (R5). L registers
## `s5aSet`, and X imports L in both states; in state 1, J adds a simproc to it. B runs no simp, and compiles on that
## `whole` question.
s5a_libset_files() {
  jr_package; jr_a; uf_w T/L.lean 'import Lean' 'register_simp_attr s5aSet'; s5a_lean_x 'import T.L'
  jr_b "$jr_b_plain"; jr_c
}
s5a_libset_join_s0() { s5a_libset_files; }
s5a_libset_join_s1() {
  uf_w T/J.lean 'import T.A' 'import T.L' 'open Lean Meta Simp' 'simproc [s5aSet] jLib (myG _) := fun _ => return .continue'
  s5a_lean_x $'import T.L\nimport T.J'
}
s5a_libset_join_check() { uf_expect T.B compile question '^whole '; }

## The fallbacks of a keyed read (IndexWriter.part). In each, J joins with a simp lemma about `zNew`, which no retrieval
## of B's returns (`s5a_simp_otherroot`, where B is kept, is their twin), and B compiles on the simp set's `whole`
## question because its keyed read fell back. `s5a_ownchk`: A's `@[simp] myW_eq` is filed under `myR _`, since `myW`
## is reducible where A files it; B makes `myW` irreducible and runs `simp [myW_eq]`, which files it again under
## `myW _` in B's copy of the simp set, so B's query of `myW 3` returns A's `myW_eq`, which no recorded answer over the
## imported state holds: the writer's own check misses. `s5a_libsimp`: a simproc of the package's `S` (`sMyG`, on
## `myG _`) runs in B's `simp`: code outside the toolchain ran on the simp set. Mutants that drop each fallback
## (`linux-2693/s5a-mutant-no-ownchk`, `linux-2693/s5a-mutant-no-libsimp`) keep B, and the case fails (EXPECT=fail).
s5a_zjoin=('import T.A' 'def zNew (n : Nat) : Nat := n' '@[simp] theorem zNew_eq (n : Nat) : zNew n = n := rfl')
s5a_ownchk_b=$'def b0 : Nat := x0\nset_option allowUnsafeReducibility true in\nattribute [local irreducible] myW\ndef v : Nat := by\n  first | (suffices _h : myW 3 = 3 from 1; (simp [myW_eq]); done) | exact 2\n#reduce v'
s5a_ownchk_s0() {
  jr_package
  jr_a 'def myR (n : Nat) : Nat := n' '@[reducible] def myW (n : Nat) : Nat := myR n' \
    '@[simp] theorem myW_eq (n : Nat) : myW n = n := rfl'
  jr_x ''; jr_b "$s5a_ownchk_b"; jr_c
}
s5a_ownchk_s1() { jr_join "${s5a_zjoin[@]}"; }
s5a_ownchk_check() { uf_expect T.B compile question '^whole Lean\.Meta\.simpExtension( |$)'; }
s5a_libsimp_x() { printf 'import T.A\nimport T.S\n%s\ndef x0 : Nat := 0\n' "$1" > T/X.lean; }
s5a_libsimp_s0() {
  jr_package; jr_a
  uf_w T/S.lean 'import T.A' 'import Lean' 'open Lean Meta Simp' 'simproc ↓ sMyG (myG _) := fun _ => return .continue'
  s5a_libsimp_x ''; jr_b "$jr_b_simp"; jr_c
}
s5a_libsimp_s1() { uf_w T/J.lean "${s5a_zjoin[@]}"; s5a_libsimp_x 'import T.J'; }
s5a_libsimp_check() { uf_expect T.B compile question '^whole Lean\.Meta\.simpExtension( |$)'; }

## A name read in a command that reads no set by key. B's `open NQ` activates A's scoped `simp ←` entry for `nT`:
## `addSimpTheorem` asks whether the forward `nT` is in the set (`eraseIfExists`) and, when it is, `eraseCore` erases it
## and each theorem its `toUnfoldThms` entry lists. `s5a_name_nokey`: J gives `nT` the simp attribute and lists
## `myF_myG` under it, so B's `open NQ` now erases `myF_myG`, and B's `simp` no longer proves its goal (2, not 1): B
## compiles on the simp set's name question of `nT`, which the `open NQ` command asked. A writer that asked a name only
## of the sets its command read by key kept B with state 0's value. Twin: J lists `myF_myG` under `myQ`, a name no read
## of B's asks about: kept. J imports Lean in both states, so that the closure is the same.
s5a_name_files() {
  jr_package
  jr_a 'theorem nT (n : Nat) : myQ (myG n) = myQ n := rfl' 'namespace NQ' 'attribute [scoped simp ←] nT' 'end NQ'
  uf_w T/J.lean 'import T.A' 'import Lean'
  jr_x 'import T.J'; jr_b $'open NQ\n'"$jr_b_simp"; jr_c
}
s5a_name_nokey_s0() { s5a_name_files; }
s5a_name_nokey_s1() {
  uf_w T/J.lean 'import T.A' 'import Lean' 'attribute [simp] nT' \
    'run_meta Lean.Meta.simpExtension.add (.toUnfoldThms `nT #[`myF_myG])'
}
s5a_name_nokey_check() { uf_expect T.B compile question '^index Lean\.Meta\.simpExtension pre name nT( |$)'; }
s5a_name_nokey_obs=T.B
s5a_name_nokey_twin_s0() { s5a_name_files; }
s5a_name_nokey_twin_s1() {
  uf_w T/J.lean 'import T.A' 'import Lean' 'run_meta Lean.Meta.simpExtension.add (.toUnfoldThms `myQ #[`myF_myG])'
}
s5a_name_nokey_twin_check() { uf_keep_bc; }

## Registrations the writer cannot answer by name fail closed (the gate's ruling on F2, round 2). J's initializer, which
## runs in each importer, registers `Lean.Meta.simpExtension` as indexed a second time, so B's registry holds it as
## unresolved (`indexedExtensions` maps it to `none`). `s5a_name_dupreg`: B only opens `NQ` (the activation's name read
## of `nT`) and reads no set by key; J gives `nT` the simp attribute: B compiles on the simp set's `whole` question, which
## its `open NQ` command asked. `s5a_name_noext`: J registers `s5aNoSuchExt`, which names no extension: B's name read
## makes its trace uncacheable. `s5a_overflow_dupreg`: B makes 1,000,001 distinct instance queries, past the recorder's
## capacity, and reads no simp set; J's simp attribute on `nT` compiles B on the simp set's `whole` question, which the
## overflow asks of every registered indexed extension, the unresolved one included.
s5a_reg_j() { # REGISTERED [LINES]: J, which imports Lean and registers REGISTERED as indexed at each importer's import
  uf_w T/J.lean 'import T.A' 'import Lean' \
    "initialize Lean.ModuleUsage.registerIndexedExtension { name := \`$1 }" "${@:2}"
}
s5a_reg_files() { # REGISTERED B-BODY
  jr_package
  jr_a 'theorem nT (n : Nat) : myQ (myG n) = myQ n := rfl' 'namespace NQ' 'attribute [scoped simp ←] nT' 'end NQ' \
    'class MyN (n : Nat) where' 'instance (n : Nat) : MyN n := ⟨⟩'
  s5a_reg_j "$1"; jr_x 'import T.J'; jr_b "$2"; jr_c
}
s5a_name_dupreg_s0() { s5a_reg_files Lean.Meta.simpExtension $'open NQ\ndef b0 : Nat := x0'; }
s5a_name_dupreg_s1() { s5a_reg_j Lean.Meta.simpExtension 'attribute [simp] nT'; }
s5a_name_dupreg_check() {
  uf_expect T.B compile question '^whole Lean\.Meta\.simpExtension( |$)'
  uf_expect T.C keep
}
s5a_name_noext_s0() { s5a_reg_files s5aNoSuchExt $'open NQ\ndef b0 : Nat := x0'; }
s5a_name_noext_s1() { s5a_reg_j s5aNoSuchExt 'def jPlain : Nat := 1'; }
s5a_name_noext_check() { uf_expect T.B compile uncacheable:io; uf_expect T.C keep; }
s5a_overflow_b=$'import Lean\ndef b0 : Nat := x0\nset_option maxHeartbeats 0 in\nopen Lean Meta in\n#eval show MetaM Unit from do\n  for i in [0:1000001] do\n    discard <| synthInstance? (mkApp (mkConst ``MyN) (mkRawNatLit i))'
s5a_overflow_dupreg_s0() { s5a_reg_files Lean.Meta.simpExtension "$s5a_overflow_b"; }
s5a_overflow_dupreg_s1() { s5a_reg_j Lean.Meta.simpExtension 'attribute [simp] nT'; }
s5a_overflow_dupreg_check() { uf_expect T.B compile question '^whole Lean\.Meta\.simpExtension( |$)'; }

## Fail-closed readers (PC-S5a §7; plan v33's rule: an undecodable trace gives `store-unreadable`, an undecodable
## contribution record `binding`, each naming the unknown item). `s5a_fc_qtrace`: B's stored trace gets a question of kind
## tag 99 (the blob, the entry naming it and the identity's index rewritten under their new SHA-256s, so only the tag is
## unknown), then J joins: B compiles with `store-unreadable`, naming the tag. Twin: no plant: kept. `s5a_fc_qcontrib`:
## A is built alone in state 0 and its `A.qcontrib` gets a section of tag 40 at its end, as the record A's compile
## wrote; every importer is built on it, and once J joins every importer compiles with `binding`, naming the section.
## Twin: the same plant in a module outside B's closure: kept.
s5a_fc_qtrace_s0() { jr_files "$jr_b_plain"; }
s5a_fc_qtrace_s1() {
  local out
  if out=$(uf_tool retag-trace "$UF_STORE" T.B 99); then echo "PLANT $out"; else uf_fail "plant: $out"; fi
  jr_join 'def jPlain : Nat := 1'
}
s5a_fc_qtrace_check() {
  uf_expect T.B compile store-unreadable
  s5a_expect_log 'unknown question tag 99 in entry [0-9a-f]+ \.qtrace'
}
s5a_fc_qtrace_twin_s0() { jr_files "$jr_b_plain"; }
s5a_fc_qtrace_twin_s1() { jr_join 'def jPlain : Nat := 1'; }
s5a_fc_qtrace_twin_check() { uf_keep_bc; }
# s5a_add_section MODPATH: builds T.MODPATH alone (label `0a`), then plants its `.qcontrib` with a section of tag 40
# (0x28) and no rows appended, as the record its compile wrote: its trace (`qc`), the `.hash` file and the record's
# SHA-256 its trace gives (`qcs`) name the planted bytes (`plant-produced`). A record of other bytes than its producer's
# is refused before it is decoded (`binding`, "not what its producer wrote"), so only this plant reaches the decoder.
s5a_add_section() {
  local p=lib/lean/$1.qcontrib out
  uf_lake 0a "${1//\//.}" || { uf_fail "the build of $1 alone fails"; return; }
  mkdir -p "$UF_OUT.saved"
  cp ".lake/build/$p" "$UF_OUT.saved/sectioned.qcontrib" && printf '\x28\x00' >> "$UF_OUT.saved/sectioned.qcontrib"
  if out=$(uf_tool plant-produced ".lake/build/lib/lean/$1.trace" ".lake/build/$p" "$UF_OUT.saved/sectioned.qcontrib")
  then
    uf_planted "$p"
    mkdir -p "$(dirname "$UF_OUT.plantedbytes/$p")"
    cp ".lake/build/$p" "$UF_OUT.plantedbytes/$p"
    echo "PLANT $out"
  else
    uf_fail "plant: $out"
  fi
}
s5a_fc_qcontrib_s0() { jr_files "$jr_b_plain"; s5a_add_section T/A; }
s5a_fc_qcontrib_s1() { jr_join 'def jPlain : Nat := 1'; }
s5a_fc_qcontrib_check() {
  ib_binding T.X T.B T.C
  s5a_expect_log 'unknown \.qcontrib section 40'
}
s5a_fc_qcontrib_twin_s0() { ib_edit_twin_s0; s5a_add_section T/Z; }
s5a_fc_qcontrib_twin_s1() { jr_join 'def jPlain : Nat := 1'; }
s5a_fc_qcontrib_twin_check() { uf_keep_bc; }

s5a_cases="s5a_simp_sel s5a_simp_samehead s5a_simp_otherroot s5a_inst_prio s5a_inst_othertype s5a_inst_otherclass
  s5a_grind_found s5a_grind_unfound s5a_probe_samebucket s5a_probe_newbucket s5a_probe_builtin s5a_probe_builtin_twin
  s5a_probe_builtin_sel s5a_simproc_code s5a_simproc_code_twin s5a_libset_join s5a_ownchk s5a_libsimp s5a_name_nokey
  s5a_name_nokey_twin s5a_name_dupreg s5a_name_noext s5a_overflow_dupreg s5a_fc_qtrace s5a_fc_qtrace_twin
  s5a_fc_qcontrib s5a_fc_qcontrib_twin"
