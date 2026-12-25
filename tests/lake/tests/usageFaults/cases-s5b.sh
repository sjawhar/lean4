#!/usr/bin/env bash
# Slice S5b of the fault suite (`s5b/test.sh`): the parser table and the keyed attribute tables (macros, elaborators,
# delaborators), read through the `token`, `grammar`, `category` and `keyed` questions. Each pair is a change that the
# question B's compile asked sees (B must compile; `_obs` makes the clean comparison able to see a wrong keep) or a
# twin that no question of B or C sees (both must be kept). Built on `cases.sh`'s base package: `A`, `X` (in state 1
# often importing a joined module `J`), the observer `B` and `C`.

# `A` declares the token `myop` with a parser and a macro rule: B reduces `myop` to 1.
s5b_a_myop() { jr_a 'syntax "myop" : term' 'macro_rules | `(myop) => `(1)' "$@"; }
s5b_b_myop=$'def b0 : Nat := x0\n#reduce (myop : Nat)'

# J adds a parser of higher priority for the token `myop`, which B parses, with a macro rule of its own: B's term now
# parses with J's parser and reduces to 2.
pr_prio_join_s0() { jr_package; s5b_a_myop; jr_x ''; jr_b "$s5b_b_myop"; jr_c; }
pr_prio_join_s1() {
  jr_join 'import T.A' 'syntax (name := jMyop) (priority := high) "myop" : term' 'macro_rules | `(jMyop| myop) => `(2)'
}
pr_prio_join_check() { uf_expect T.B compile question; }
pr_prio_join_obs=T.B

# A holds two parsers of the token `myop`, `m1` and `m2`, each with its macro rule; state 1 raises `m2`'s priority
# above `m1`'s and changes nothing else of either declaration: B's `myop` now parses as `m2` and reduces to 2. Only the
# candidates' priorities differ, so this is the pair that a `grammar` answer without priorities keeps (G4).
s5b_a_two() {
  uf_w T/A.lean "syntax (name := m1) \"myop\" : term" "syntax (name := m2) $1 \"myop\" : term" \
    'macro_rules | `(m1| myop) => `(1)' 'macro_rules | `(m2| myop) => `(2)'
}
pr_prio_edit_s0() { jr_package; s5b_a_two '(priority := low)'; jr_x ''; jr_b "$s5b_b_myop"; jr_c; }
pr_prio_edit_s1() { s5b_a_two '(priority := high)'; }
pr_prio_edit_check() { uf_expect T.B compile question; }
pr_prio_edit_obs=T.B

# J adds a parser, its token and its macro rule for a token that neither B's nor C's source holds: kept.
pr_unused_s0() { pr_prio_join_s0; }
pr_unused_s1() { jr_join 'syntax "zzq!" : term' 'macro_rules | `(zzq!) => `(7)'; }
pr_unused_check() { uf_keep_bc; }

# J adds the token `+1` as a postfix notation: B's `x0+1`, read as `x0 + 1` before, now reads as `x0 +1` and reduces
# to 100. Twin: a token no word of B's or C's source starts with.
tk_split_s0() { jr_files $'def b0 : Nat := x0+1\n#reduce b0'; }
tk_split_s1() { jr_join 'notation:65 n:65 "+1" => n + 100'; }
tk_split_check() { uf_expect T.B compile question; }
tk_split_obs=T.B
tk_twin_s0() { tk_split_s0; }
tk_twin_s1() { jr_join 'notation "zzq!" => (7 : Nat)'; }
tk_twin_check() { uf_keep_bc; }

# `A` declares two syntaxes with macro rules; B uses `myterm2`. `mc_used`: J adds a macro rule for `myterm2`, which
# wins: B reduces to 2. `mc_other`: J adds a macro rule for `other2`, which B never expands: kept.
s5b_a_terms() {
  jr_a 'syntax "myterm2" : term' 'macro_rules | `(myterm2) => `(1)' 'syntax "other2" : term' \
    'macro_rules | `(other2) => `(1)'
}
mc_used_s0() { jr_package; s5b_a_terms; jr_x ''; jr_b $'def b0 : Nat := x0\n#reduce (myterm2 : Nat)'; jr_c; }
mc_used_s1() { jr_join 'import T.A' 'macro_rules | `(myterm2) => `(2)'; }
mc_used_check() { uf_expect T.B compile question; }
mc_used_obs=T.B
mc_other_s0() { mc_used_s0; }
mc_other_s1() { jr_join 'import T.A' 'macro_rules | `(other2) => `(9)'; }
mc_other_check() { uf_keep_bc; }

# `A` declares the syntax `myel` with an elaborator; J adds a later elaborator for it, which the term elaborator tries
# first: B reduces to 2.
el_prio_s0() {
  jr_package
  uf_w T/A.lean 'import Lean' 'syntax "myel" : term' 'open Lean Elab Term in' \
    'elab_rules : term | `(myel) => return mkNatLit 1'
  jr_x ''; jr_b $'def b0 : Nat := x0\n#reduce (myel : Nat)'; jr_c
}
el_prio_s1() { jr_join 'import T.A' 'open Lean Elab Term in' 'elab_rules : term | `(myel) => return mkNatLit 2'; }
el_prio_check() { uf_expect T.B compile question; }
el_prio_obs=T.B

# J adds a delaborator for applications of `myQ`, a constant that B and C never print: kept. `A` imports `Lean` in both
# states, so J's `Lean` adds no module to B's closure.
dl_print_s0() {
  jr_package; uf_w T/A.lean 'import Lean' 'def myF (n : Nat) : Nat := n' 'def myQ (n : Nat) : Nat := n'
  jr_x ''; jr_b "$jr_b_plain"; jr_c
}
dl_print_s1() {
  jr_join 'import Lean' 'import T.A' 'open Lean PrettyPrinter Delaborator in' \
    '@[delab app.myQ] def delabMyQ : Delab := `(42)'
}
dl_print_check() { uf_keep_bc; }

# J declares a syntax category that B and C never name. s5c-keep: `declare_syntax_cat` also registers an attribute,
# and every compile reads the attribute table whole (`whole Lean.attributeExtension`), which slice S5c's callback and
# reader policy makes precise; until then B and C compile on that question.
cat_new_s0() { jr_files "$jr_b_plain"; }
cat_new_s1() { jr_join 'declare_syntax_cat zzcat'; }
cat_new_check() {
  uf_expect T.B compile question '^whole Lean\.attributeExtension'
  uf_expect T.C compile question '^whole Lean\.attributeExtension'
}

# The builtin token table is a public `IO.Ref`, so an imported initializer can write it around the refused builtin
# routes. `s5b_init_token`: A's `initialize` inserts the token `qq` in place of `zz`; B declares `qq`, so a clean B no
# longer parses; B compiles on the closure's initializers (`inits`, row 16). The mutant `s5b-mutant-no-inits` (the
# writer asks no row 16) keeps B. Twin: A gains a plain declaration and inserts `zz` in both states.
s5b_b_qq=$'def b0 : Nat := x0\ndef qq : Nat := 1\n#check (qq : Nat)'
s5b_init_a() {
  uf_w T/A.lean 'import Lean' "initialize Lean.Parser.builtinTokenTable.modify fun t => t.insert \"$1\" \"$1\"" \
    'def myF (n : Nat) : Nat := n' "${@:2}"
}
s5b_init_token_s0() { jr_package; s5b_init_a zz; jr_x ''; jr_b "$s5b_b_qq"; jr_c; }
s5b_init_token_s1() { s5b_init_a qq; }
s5b_init_token_check() { uf_expect T.B compile question '^inits'; }
s5b_init_token_obs=T.B
s5b_init_token_buildfails=1
s5b_init_token_twin_s0() { s5b_init_token_s0; }
s5b_init_token_twin_s1() { s5b_init_a zz 'def aPlain : Nat := 5'; }
s5b_init_token_twin_check() { uf_keep_bc; }

# `s5b_init_callee`: A's initializer is unchanged; the function it calls, in A2, changes the token it inserts from `zz`
# to `qq`, so a clean B no longer parses. B compiles on the code that run calls (`code`, row 10, from S5i; before S5i the
# interpreter's fetch of the called declaration asks row 1, `const`). The mutant `s5b-mutant-init-no-code` (an
# initializer run asks no row 10) waits for S5i on the head. Twin: A2 gains a plain declaration.
s5b_init_a2() { uf_w T/A2.lean "def tokenToAdd : String := \"$1\"" "${@:2}"; }
s5b_init_callee_s0() {
  jr_package A2; s5b_init_a2 zz
  uf_w T/A.lean 'import Lean' 'import T.A2' \
    'initialize Lean.Parser.builtinTokenTable.modify fun t => t.insert tokenToAdd tokenToAdd' \
    'def myF (n : Nat) : Nat := n'
  jr_x ''; jr_b "$s5b_b_qq"; jr_c
}
s5b_init_callee_s1() { s5b_init_a2 qq; }
s5b_init_callee_check() { uf_expect T.B compile question '^(code|const|inits) '; }
s5b_init_callee_obs=T.B
s5b_init_callee_buildfails=1
s5b_init_callee_twin_s0() { s5b_init_callee_s0; }
s5b_init_callee_twin_s1() { s5b_init_a2 zz 'def a2Plain : Nat := 5'; }
s5b_init_callee_twin_check() { uf_keep_bc; }

s5b_cases="pr_prio_join pr_prio_edit pr_unused tk_split tk_twin mc_used mc_other el_prio dl_print cat_new
  s5b_init_token s5b_init_token_twin s5b_init_callee s5b_init_callee_twin"
