#!/usr/bin/env bash
# S5f's acceptance cases (S5fAccept, LINUX-2693), beside S5f's own (`cases-s5f.sh`), run by `harness.sh` through
# `s5faccept/test.sh`. They reuse S5f's packages: `pv_*` (a `module` file `T.M` that resolves another module's private
# name through `import all`) and `op_*` (Batteries' `open private ... from T.P` in plain files).
# - `acc_explain_*` (scenario 2): `lake explain` before the build, and the build's verdict line, name the changed
#   question (`private Ns.foo`, `privateIn T.P foo`) with its old and new answer.
# - `acc_fc_*` (fail-closed readers): T.M's stored trace gets a `private` question (kind 30) or T.C's a `privateIn`
#   question (kind 32) with a field this Lake does not know (9) or one its kind does not ask (7, `importAll`); the record
#   is unusable, so the module compiles with `store-unreadable`, its sentence naming the field (the parent's ruling of
#   2026-12-24: an unknown field on a known kind is `store-unreadable`; the plan's `binding` line is corrected). Before
#   S1's bfa32e1c an unknown field decoded as `none` and the module was kept. `acc_fc_private_same` is the plant's
#   control: the same rewrite with the field left as it is keeps.
# - `acc_fp_*` (the behaviour change in `resolvePrivateName`): `Foreign.Adder` adds, by a metaprogram, the constant
#   `_private.Foreign.Victim.0.Ns.foo` under the private prefix of `Foreign.Victim`, which declares nothing under `Ns`.
#   With S5f only the holders of `private Ns.foo.congr_simp` (modules whose own data declares their own private name
#   of a prefix of it) are tried, so Victim, whose name the constant would reserve, is not: M's resolution does not
#   change when Adder joins, and M is kept (before S5f it took Victim's reserved name).
# - `acc_pv_swap`: the two holders of `private Ns.foo` swap their order: M takes the other one and compiles (R3).
# - `acc_op_*`: `open private` with no ids (all of T.P's private names, `privateIn T.P` with the anonymous suffix), an
#   id whose search recurses to a prefix (`foo.eq_1`), and a join before `T.P` in import order.
# - `acc_audit_*` (scenario 4): after a keep, `lake usage audit sample` recompiles the kept modules and finds 0 that
#   differ.
acc_cases="acc_explain_private acc_explain_privatein acc_fc_private_field acc_fc_private_malformed
  acc_fc_privatein_field acc_fc_private_same acc_fp_keep acc_fp_alone acc_pv_swap acc_op_listing acc_op_listing_twin
  acc_op_listing_extra acc_op_recurse acc_op_recurse_twin acc_op_join_before acc_audit_pv acc_audit_op"
acc_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/s5faccept" && pwd)

# acc_expect_file FILE ERE: FILE has a line matching ERE (printed).
acc_expect_file() {
  local l
  if l=$(grep -E -m1 -- "$2" "$1" 2> /dev/null); then echo "EXPECT ok: ${1##*/} /$2/: $l"
  else uf_fail "EXPECT ${1##*/} has a line /$2/: none; its last lines: $(tail -n 3 "$1" 2> /dev/null | tr '\n' '|')"; fi
}
# acc_explain MODULE: `lake explain MODULE` now (its imports built first), into `CASE.explain-MODULE.txt`.
acc_explain() {
  LAKE_CACHE_DIR="$UF_CACHE" "$LAKE" explain "$1" > "$UF_OUT.explain-$1.txt" 2>&1 || true
  echo "EXPLAIN $1: $(tr '\n' '|' < "$UF_OUT.explain-$1.txt")"
}
# acc_refield MODULE KIND FIELD: the field of MODULE's first question of kind KIND, in its stored trace, set to FIELD;
# then what the store holds (`acc_store_diag`).
acc_refield() {
  local out
  if out=$(python3 "$acc_dir/acctool.py" refield-trace "$UF_STORE" "$@"); then echo "PLANT $out"; else uf_fail "plant: $out"; fi
  acc_store_diag
}
# acc_audit: `lake usage audit sample` over the kept modules of the final build: at least one kept and sampled, 0 differ.
acc_audit() {
  local out kept sampled differ
  if out=$(LAKE_CACHE_DIR= "$LAKE" usage audit sample --n 50 --json 2> "$UF_OUT.audit.err"); then
    kept=$(grep -oE '"kept":[0-9]+' <<< "$out" | cut -d: -f2) || :
    sampled=$(grep -oE '"sampled":[0-9]+' <<< "$out" | cut -d: -f2) || :
    differ=$(grep -oE '"differ":[0-9]+' <<< "$out" | cut -d: -f2) || :
    if [ -n "$kept" ] && [ -n "$sampled" ] && [ "$kept" -ge 1 ] && [ "$sampled" -ge 1 ] && [ "$differ" = 0 ]; then
      echo "EXPECT ok: audit sample: $out"
    else
      uf_fail "EXPECT audit sample: at least 1 kept and sampled, 0 differ: $out"
    fi
  else
    uf_fail "EXPECT audit sample exits 0: $out $(tail -n 5 "$UF_OUT.audit.err" | tr '\n' '|')"
  fi
}
# acc_store_diag: what the local store holds after a plant: for each index, each entry it names, that entry's module
# and trace, and what `lake usage dump` says of the trace (its errors, or its `private`/`privateIn` questions).
acc_store_diag() {
  local f name t m
  for f in "$UF_STORE"/idx/*; do
    for name in $(grep -oE '[0-9a-f]{64}' "$f"); do
      m=$(grep -oE '"module":("[^"]*"|\[[^]]*\])' "$UF_STORE/cas/$name" 2> /dev/null) || m="UNKNOWN: no entry blob"
      t=$(grep -oE '"trace":"[0-9a-f]{64}"' "$UF_STORE/cas/$name" 2> /dev/null | grep -oE '[0-9a-f]{64}') || t=UNKNOWN
      echo "DIAG index ${f##*/}: entry $name $m trace $t: $("$LAKE" usage dump "$UF_STORE/cas/$t" 2>&1 |
        grep -E 'rror|unknown|question [0-9]+: private' | head -n 2 | tr '\n' '|')"
    done
  done
}

## Scenario 2: the question and its old and new answer, from `lake explain` and from the build.
acc_explain_private_s0() { PV_BODY=$pv_body_value pv_files Provider; }
acc_explain_private_s1() { pv_k Second Provider; acc_explain T.M; }
acc_explain_private_check() {
  uf_expect T.M compile question '^private Ns\.foo$'
  acc_expect_file "$UF_OUT.explain-T.M.txt" '^Compiling T\.M: private Ns\.foo: .+ → .+'
  acc_expect_file "$UF_OUT.1.log" 'Compiling T\.M: private Ns\.foo: .+ → .+'
}
acc_explain_private_obs=T.M
acc_explain_privatein_s0() { op_files; }
acc_explain_privatein_s1() { op_from_ambig_s1; acc_explain T.C; }
acc_explain_privatein_check() {
  uf_expect T.C compile question '^privateIn T\.P foo$'
  acc_expect_file "$UF_OUT.explain-T.C.txt" '^Compiling T\.C: privateIn T\.P foo: .+ → .+'
  acc_expect_file "$UF_OUT.1.log" 'Compiling T\.C: privateIn T\.P foo: .+ → .+'
}
acc_explain_privatein_obs=T.C
acc_explain_privatein_buildfails=1

## Fail-closed readers. State 1 plants the stored trace, then makes the change of a keep twin (an unrelated join).
acc_fc_private_field_s0() { PV_BODY=$pv_body_value pv_files Provider; }
acc_fc_private_field_s1() { acc_refield T.M 30 9; pv_k Bar Provider; }
acc_fc_private_field_check() {
  echo "DECREC build 1: $(tr '\n' '|' < "$UF_OUT.1.dec")"
  acc_store_diag
  uf_expect T.M compile store-unreadable
  acc_expect_file "$UF_OUT.1.log" 'Compiling T\.M: .*unknown field 9'
}
acc_fc_private_malformed_s0() { PV_BODY=$pv_body_value pv_files Provider; }
acc_fc_private_malformed_s1() { acc_refield T.M 30 7; pv_k Bar Provider; }
acc_fc_private_malformed_check() {
  uf_expect T.M compile store-unreadable
  acc_expect_file "$UF_OUT.1.log" 'Compiling T\.M: .*private question has field importAll'
}
acc_fc_privatein_field_s0() { op_files; }
acc_fc_privatein_field_s1() { acc_refield T.C 32 9; op_from_join_s1; }
acc_fc_privatein_field_check() {
  echo "DECREC build 1: $(tr '\n' '|' < "$UF_OUT.1.dec")"
  acc_store_diag
  uf_expect T.C compile store-unreadable
  acc_expect_file "$UF_OUT.1.log" 'Compiling T\.C: .*unknown field 9'
}
acc_fc_private_same_s0() { PV_BODY=$pv_body_value pv_files Provider; }
acc_fc_private_same_s1() { acc_refield T.M 30 0; pv_k Bar Provider; }
acc_fc_private_same_check() { uf_expect T.M keep; acc_audit; }

## The behaviour change in `resolvePrivateName`: a constant a metaprogram adds under another module's private prefix.
# acc_fp_files MODULE...: S5f's `pv` package with M's body `$ACC_FP_BODY` and K's `import all`s of `Foreign.MODULE...`,
# plus `Foreign.Victim` (nothing under `Ns`) and `Foreign.Adder` (adds `_private.Foreign.Victim.0.Ns.foo : Nat → Nat`).
acc_fp_files() {
  PV_BODY=$ACC_FP_BODY pv_files "$@"
  uf_w Foreign/Victim.lean 'module' 'public def victimMark : Nat := 1'
  uf_w Foreign/Adder.lean 'module' 'public meta import Lean.Elab.Command' 'open Lean Elab Command in' \
    'run_cmd liftCoreM <| addDecl <| Declaration.defnDecl <| mkDefinitionValEx (mkPrivateNameCore `Foreign.Victim `Ns.foo) [] (mkForall `n BinderInfo.default (mkConst ``Nat) (mkConst ``Nat)) (mkLambda `n BinderInfo.default (mkConst ``Nat) (mkNatLit 11)) ReducibilityHints.abbrev DefinitionSafety.safe []' \
    'public def adderMark : Nat := 1'
}
acc_fp_log='open Lean Elab Command in
run_cmd do
  let r ← liftCoreM (resolveGlobalName `Ns.foo.congr_simp)
  logInfo s!"resolved: {", ".intercalate (r.map (toString ·.1))}"'
# Victim, then Provider (`private def Ns.foo`): M's `Ns.foo.congr_simp` is Provider's. Adder joins between them: with
# S5f, Victim holds nothing under `Ns.foo.congr_simp`, so M still takes Provider's and is kept; the clean build agrees.
acc_fp_keep_s0() {
  ACC_FP_BODY=$'public meta import Lean.Elab.Command\ndef useCongr : Nat := (fun _ => 3) @Ns.foo.congr_simp\n'"$acc_fp_log" \
    acc_fp_files Victim Provider
}
acc_fp_keep_s1() { pv_k Victim Adder Provider; }
acc_fp_keep_check() {
  uf_expect T.M keep
  acc_expect_file "$UF_OUT.0.log" 'resolved: _private\.Foreign\.Provider\.0\.Ns\.foo\.congr_simp'
  acc_audit
}
# Victim alone: M's `Ns.foo.congr_simp` resolves to nothing, and still to nothing with S5f once Adder joins (before S5f
# it resolved to Victim's reserved name): M is kept; the clean build agrees.
acc_fp_alone_s0() { ACC_FP_BODY=$'public meta import Lean.Elab.Command\n'"$acc_fp_log" acc_fp_files Victim; }
acc_fp_alone_s1() { pv_k Victim Adder; }
acc_fp_alone_check() {
  uf_expect T.M keep
  acc_expect_file "$UF_OUT.0.log" 'resolved: *$'
  acc_audit
}

## R3: the two holders of `private Ns.foo` swap their order: M's `v` is Provider's (5), not Second's (7).
acc_pv_swap_s0() { PV_BODY=$pv_body_value pv_files Second Provider; }
acc_pv_swap_s1() { pv_k Provider Second; }
acc_pv_swap_check() { uf_expect T.M compile question '^private Ns\.foo$'; }
acc_pv_swap_obs=T.M

## Batteries' `open private`: the anonymous suffix, a recursing id, and a join before `T.P`.
# `open private from T.P` with no ids lists every private name of T.P (`privateIn T.P` with the anonymous suffix): T.P
# gains `private def bar`, so the listing changes and C compiles. Twin: a module with `private def JNew.foo` joins: kept.
acc_op_listing_files() { op_files; uf_w T/C.lean 'import T.OpenPrivate' 'import T.X' 'open private from T.P' 'def c : Nat := 1'; }
acc_op_listing_s0() { acc_op_listing_files; }
acc_op_listing_s1() { op_from_other_s1; }
acc_op_listing_check() { uf_expect T.C compile question '^privateIn T\.P '; }
acc_op_listing_obs=T.C
acc_op_listing_twin_s0() { acc_op_listing_files; }
acc_op_listing_twin_s1() { op_from_join_s1; }
acc_op_listing_twin_check() { uf_expect T.C keep; acc_audit; }
# The listing also names T.P's private compiled names (`extraConstNames`, such as closed terms of a private
# definition), which `privateIn T.P` with the anonymous suffix must hold: T.P's `private def Ns.words` gets other closed
# terms (its value changes, its type does not), so the listing changes and C compiles. A decision names only the first
# changed question in kind order, and the listing's lookup of a closed term (`const … exact`, kind 1) comes before
# `privateIn` (kind 32), so the check reads the answers themselves: C's `privateIn T.P [anonymous]` answer in its trace
# of state 0 and in its trace of the final build (a compile, so the trace is new) must differ, or the answer does not
# hold the compiled names. The clean build decides the outputs.
acc_op_listing_extra_files() {
  acc_op_listing_files
  op_p 'namespace Ns' 'private def words (n : Nat) : List String := if n = 0 then ["a", "b"] else ["c"]' 'end Ns'
}
acc_op_listing_extra_s0() { acc_op_listing_extra_files; }
acc_op_listing_extra_s1() {
  uf_save lib/lean/T/C.qtrace
  op_p 'namespace Ns' 'private def words (n : Nat) : List String := if n = 0 then ["a", "b"] else ["c", "d", "e"]' 'end Ns'
}
# acc_privatein_answer TRACE: the line of `lake usage dump TRACE` for the question `privateIn T.P [anonymous]`.
acc_privatein_answer() { "$LAKE" usage dump "$1" 2>&1 | grep -E '^question [0-9]+: privateIn T\.P \[anonymous\] ' | sed 's/^question [0-9]*: //'; }
acc_op_listing_extra_check() {
  local was now
  uf_expect T.C compile
  was=$(acc_privatein_answer "$UF_OUT.saved/lib/lean/T/C.qtrace")
  now=$(acc_privatein_answer .lake/build/lib/lean/T/C.qtrace)
  if [ -z "$was" ] || [ -z "$now" ]; then uf_fail "EXPECT privateIn T.P [anonymous] in both traces: UNKNOWN, state 0 '$was', final '$now'"
  elif [ "$was" != "$now" ]; then echo "EXPECT ok: privateIn T.P [anonymous] changed: '$was' -> '$now'"
  else uf_fail "EXPECT privateIn T.P [anonymous] changes with T.P's compiled names: both '$now'"; fi
}
acc_op_listing_extra_obs=T.C
# `open private foo.eq_1 from T.P`: no private name of T.P has the suffix `foo.eq_1`, so the search recurses to `foo`
# and realizes `_private.T.P.0.Ns.foo.eq_1`. T.P gains `private theorem Ns2.foo.eq_1`, which the first search now finds:
# C's `foo.eq_1` is another constant and C compiles on `privateIn T.P foo.eq_1`. Twin: T.P gains `private def bar`: kept.
acc_op_recurse_files() {
  op_files
  uf_w T/C.lean 'import T.OpenPrivate' 'import T.X' 'open private foo.eq_1 from T.P' 'def c : Nat := (fun _ => 1) @foo.eq_1'
}
acc_op_recurse_s0() { acc_op_recurse_files; }
acc_op_recurse_s1() { op_p 'namespace Ns2' 'private theorem foo.eq_1 : True := trivial' 'end Ns2'; }
acc_op_recurse_check() { uf_expect T.C compile question '^privateIn T\.P foo\.eq_1$'; }
acc_op_recurse_obs=T.C
acc_op_recurse_twin_s0() { acc_op_recurse_files; }
acc_op_recurse_twin_s1() { op_from_other_s1; }
acc_op_recurse_twin_check() { uf_expect T.C keep; acc_audit; }
# A module with `private def JNew.foo` joins before T.P in X's imports, so T.P's position in import order moves: C is
# kept (it asks T.P's names by suffix and each name's provider, not positions).
acc_op_join_before_s0() { op_files; }
acc_op_join_before_s1() {
  uf_w T/J.lean 'namespace JNew' 'private def foo : Nat := 7' 'def jUnrelated : Nat := 7' 'end JNew'
  printf 'import T.J\nimport T.P\ndef x0 : Nat := 0\n' > T/X.lean
}
acc_op_join_before_check() { uf_expect T.C keep; acc_audit; }

## Scenario 4: S5f's keep twins, then the sampled recompile of the kept modules.
acc_audit_pv_s0() { pv_unrelated_join_s0; }
acc_audit_pv_s1() { pv_unrelated_join_s1; }
acc_audit_pv_check() { pv_unrelated_join_check; acc_audit; }
acc_audit_op_s0() { op_from_join_s0; }
acc_audit_op_s1() { op_from_join_s1; }
acc_audit_op_check() { op_from_join_check; acc_audit; }
