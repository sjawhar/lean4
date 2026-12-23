# The closure join (LINUX-4034, the finer usage key `closure-join`): when a module's import closure changes (a module
# joins it, leaves it, or changes), the module compiles again only when a question its compile recorded now has another
# answer, never at the closure check alone. Each case builds a package in two states with the harness of
# ../usageCutoffCompiled/harness.sh, which also builds state 1 from scratch and compares every output, so a wrong keep
# fails there too. The package: `A` (a class, an instance, simp lemmas, namespace `Foo`), `X` (imports `A`; in state 1
# often also `J`), the observer `B` (imports `X`) and `C` (imports `B`), so that `B` and `C` gain `J` through `X`.
# Each `sN/test.sh` runs slice N of the cases; `CASES` runs a chosen subset.
export SLICED_CASES="jr_unrelated jr_unrelated_off jr_ns_keep jr_ns_miss jr_inst jr_simp jr_simp_other jr_macro
  jr_depart_keep jr_depart_keep_off jr_depart_used jr_reorder jr_reorder_macro jr_csimp jr_tc_new jr_tc_same jr_scoped"
export LAKE_USAGE_CUTOFF_TRACE=1

# The package: library `T`, whose root imports `C` and the modules `$@`.
jr_package() {
  printf 'name = "test"\ndefaultTargets = ["T"]\n[[lean_lib]]\nname = "T"\n' > lakefile.toml
  mkdir_t
  { echo 'import T.C'; for m in "$@"; do echo "import T.$m"; done; } > T.lean
}
# `A`, with the lines `$@` after its own.
jr_a() {
  printf '%s\n' 'class MyC (α : Type) where' '  v : Nat' 'instance instA : MyC Nat := ⟨1⟩' \
    'def myF (n : Nat) : Nat := n' 'def myG (n : Nat) : Nat := n' 'def myQ (n : Nat) : Nat := n' \
    '@[simp] theorem myF_myG (n : Nat) : myF (myG n) = n := rfl' 'namespace Foo' 'def f : Nat := 1' 'end Foo' \
    "$@" > T/A.lean
}
# `X`: imports `A`, then the import lines `$1`.
jr_x() { printf 'import T.A\n%s\ndef x0 : Nat := 0\n' "$1" > T/X.lean; }
# `B` with body `$1`, which defines `b0`; `C` reads `b0`.
jr_b() { printf 'import T.X\n%s\n' "$1" > T/B.lean; }
jr_c() { printf 'import T.B\n#check (b0 : Nat)\n' > T/C.lean; }
jr_files() { jr_package; jr_a; jr_x ''; jr_b "$1"; jr_c; }
# State 1 of a join: `J` holds the lines `$@`, and `X` imports it.
jr_join() { printf '%s\n' "$@" > T/J.lean; jr_x 'import T.J'; }

# Whether module `$1` (a regular expression, `T\.B`) was kept (`kept`), compiled (`built`) or neither in the state-1
# build's log.
jr_status() {
  local log
  log=$(rd_log 1)
  if grep -qE "(Building|Built) $1( |$)" "$log"; then echo built
  elif grep -qE "Replayed $1( |$)" "$log"; then echo kept
  else echo none; fi
}
jr_kept() {
  local m s
  for m in "$@"; do
    s=$(jr_status "$m")
    echo "STATUS $m $s"
    [ "$s" = kept ] || return 1
  done
}
# The `keepCause` of module `$1`'s (dotted, default `T.B`) last keep in the state-1 build's decision records.
jr_keep_cause() {
  python3 - "../${PWD##*/}.1.decisions.jsonl" "${1:-T.B}" <<'EOF'
import json, sys
path, mod = sys.argv[1:3]
val = ''
for line in open(path):
    r = json.loads(line)
    if r.get('kind') == 'attempt' and '.'.join(str(c) for c in r.get('module') or []) == mod \
            and r.get('decision') == 'keep':
        val = r.get('keepCause') or ''
print(val)
EOF
}
jr_reason() { grep -E 'usage cutoff: decision T\.(B|C): ' "$(rd_log 1)" | sed 's/^/REASON /' || echo 'REASON none'; }
# B and C kept across a changed closure, B by the closure join.
jr_keep_join() {
  jr_reason
  rd_kept && jr_kept 'T\.B' 'T\.C' || return 1
  local c
  c=$(jr_keep_cause T.B)
  echo "KEEPCAUSE T.B $c"
  [ "$c" = closure-join ]
}
# B's refusal site has rule `$1` and, if given, cause `$2`.
jr_site_is() {
  local r c
  r=$(rd_site rule) c=$(rd_site cause)
  echo "SITE rule=$r cause=$c module=$(rd_site module)"
  [ "$r" = "$1" ] && { [ -z "${2:-}" ] || [ "$c" = "$2" ]; }
}
jr_off() { echo LAKE_USAGE_KEYS_OFF=closure-join; }

# (a) `J` declares a name in a namespace of its own, which nothing reads: B and C are kept. With the key off
# (`jr_unrelated_off`), today's closure check compiles B.
jr_b_plain=$'def b0 : Nat := x0 + myF 1\n#check (myF 1 : Nat)'
jr_unrelated_s0() { jr_files "$jr_b_plain"; }
jr_unrelated_s1() { jr_join 'namespace JNew' 'def jUnrelated : Nat := 7' 'end JNew'; }
jr_unrelated_c_check() { jr_keep_join; }
jr_unrelated_off_s0() { jr_unrelated_s0; }
jr_unrelated_off_s1() { jr_unrelated_s1; }
jr_unrelated_off_env() { jr_off; }
jr_unrelated_off_c_check() { jr_reason; rd_built && jr_site_is closure-changed; }

# The exact-name pair. B resolves `Foo.f` inside namespace `Bar` (so it asks for `Bar.Foo.f` first and misses) and `f`
# through `open Foo`, and reads namespace `Foo`. `jr_ns_keep`: J declares another name of namespace `Foo`, which
# registers `Foo` again: B and C are kept. `jr_ns_miss` (d): J declares `Bar.Foo.f`, the name B asked for and did not
# find: B compiles again and now names `Bar.Foo.f`.
jr_b_ns=$'def b0 : Nat := x0 + Foo.f\nnamespace Bar\n#check (Foo.f : Nat)\nend Bar\nopen Foo in\n#check (f : Nat)'
jr_ns_keep_s0() { jr_files "$jr_b_ns"; }
jr_ns_keep_s1() { jr_join 'namespace Foo' 'def zzOther : Nat := 2' 'end Foo'; }
jr_ns_keep_c_check() { jr_keep_join; }
jr_ns_miss_s0() { jr_files "$jr_b_ns"; }
jr_ns_miss_s1() { jr_join 'def Bar.Foo.f : Nat := 9'; }
jr_ns_miss_c_check() { jr_reason; rd_compiled && jr_site_is resolved-changed; }

# (b) J adds an instance of the class B synthesizes, of higher priority: B compiles again and reduces to 2.
jr_b_inst=$'def b0 : Nat := x0 + MyC.v (α := Nat)\n#reduce (MyC.v (α := Nat) : Nat)'
jr_inst_s0() { jr_files "$jr_b_inst"; }
jr_inst_s1() { jr_join 'import T.A' 'instance (priority := high) instJ : MyC Nat := ⟨2⟩'; }
jr_inst_c_check() { jr_reason; rd_compiled; }

# (c) J adds a simp lemma that B's simp query `myF (myG 3)` selects, of higher priority, which rewrites to `myQ 3`: B
# compiles again and no longer closes its goal. `jr_simp_other`: a simp lemma about a constant B never queries: kept.
jr_b_simp=$'def b0 : Nat := x0\ndef v : Nat := by\n  first | (suffices _h : myF (myG 3) = 3 from 1; (simp); done) | exact 2\n#reduce v'
jr_simp_s0() { jr_files "$jr_b_simp"; }
jr_simp_s1() { jr_join 'import T.A' '@[simp high] theorem myF_myG2 (n : Nat) : myF (myG n) = myQ n := rfl'; }
jr_simp_c_check() { jr_reason; rd_compiled; }
jr_simp_other_s0() { jr_files "$jr_b_simp"; }
jr_simp_other_s1() {
  jr_join 'import T.A' 'def zNew (n : Nat) : Nat := n' '@[simp] theorem zNew_eq (n : Nat) : zNew n = n := rfl'
}
jr_simp_other_c_check() { jr_keep_join; }

# (e) J adds a macro rule for the syntax B's term uses, which wins over A's: B compiles again and reduces to 2.
jr_macro_s0() {
  jr_package; jr_a 'syntax "myterm" : term' 'macro_rules | `(myterm) => `(1)'; jr_x ''
  jr_b $'def b0 : Nat := x0\n#reduce (myterm : Nat)'; jr_c
}
jr_macro_s1() { jr_join 'import T.A' 'macro_rules | `(myterm) => `(2)'; }
jr_macro_c_check() { jr_reason; rd_compiled; }

# (f) A module leaves the closure: X stops importing `D`, which the root still builds. `jr_depart_keep`: B used nothing
# of D: kept (and with the key off, `jr_depart_keep_off`, compiled). `jr_depart_used`: D's instance, of higher priority,
# was the one B synthesized: B compiles again and reduces to A's 1.
jr_depart_keep_s0() {
  jr_package D; jr_a; printf 'def dUnused : Nat := 1\n' > T/D.lean; jr_x 'import T.D'; jr_b "$jr_b_plain"; jr_c
}
jr_depart_keep_s1() { jr_x ''; }
jr_depart_keep_c_check() { jr_keep_join; }
jr_depart_keep_off_s0() { jr_depart_keep_s0; }
jr_depart_keep_off_s1() { jr_depart_keep_s1; }
jr_depart_keep_off_env() { jr_off; }
jr_depart_keep_off_c_check() { jr_reason; rd_built && jr_site_is closure-changed; }
jr_depart_used_s0() {
  jr_package D; jr_a
  printf 'import T.A\ninstance (priority := high) instD : MyC Nat := ⟨5⟩\n' > T/D.lean
  jr_x 'import T.D'; jr_b "$jr_b_inst"; jr_c
}
jr_depart_used_s1() { jr_x ''; }
jr_depart_used_c_check() { jr_reason; rd_compiled; }

# A changed module, nothing joined or left: X imports `E` before `A` in state 0 and after it in state 1, which reorders
# the closure (the closure digest changes) and changes no answer B's compile recorded: kept. `jr_reorder_macro`: the same
# reorder between two modules that each add a macro rule for B's syntax, so the last one wins: B compiles again.
jr_reorder_s0() {
  jr_files "$jr_b_plain"; printf 'def eThing : Nat := 3\n' > T/E.lean
  printf 'import T.E\nimport T.A\ndef x0 : Nat := 0\n' > T/X.lean
}
jr_reorder_s1() { printf 'import T.A\nimport T.E\ndef x0 : Nat := 0\n' > T/X.lean; }
jr_reorder_c_check() { jr_keep_join; }
jr_reorder_macro_s0() {
  jr_package; jr_a; jr_b $'def b0 : Nat := x0\n#reduce (myterm : Nat)'; jr_c
  printf 'syntax "myterm" : term\n' > T/S.lean
  printf 'import T.S\nmacro_rules | `(myterm) => `(1)\n' > T/P.lean
  printf 'import T.S\nmacro_rules | `(myterm) => `(2)\n' > T/Q.lean
  printf 'import T.A\nimport T.P\nimport T.Q\ndef x0 : Nat := 0\n' > T/X.lean
}
jr_reorder_macro_s1() { printf 'import T.A\nimport T.Q\nimport T.P\ndef x0 : Nat := 0\n' > T/X.lean; }
jr_reorder_macro_c_check() { jr_reason; rd_compiled; }

# A joined module with a compiler-table entry (`@[csimp]`, read by the compiler with no record): B, whose code calls
# `myF`, compiles again (a fresh compile calls `myF2`), at the closure join's `tables` fallback.
jr_csimp_s0() { jr_files "$jr_b_plain"; }
jr_csimp_s1() {
  jr_join 'import T.A' 'def myF2 (n : Nat) : Nat := n' '@[csimp] theorem myF_eq_myF2 : @myF = @myF2 := rfl'
}
jr_csimp_c_check() { jr_reason; rd_built && jr_site_is closure-join tables; }

# The toolchain part of the closure. `jr_tc_new`: J imports a toolchain module the closure did not hold, whose entries
# no workspace record covers: B compiles again, at the `toolchain` fallback. `jr_tc_same`: J imports a toolchain module
# the closure held already (through `Init`): kept.
jr_tc_new_s0() { jr_files "$jr_b_plain"; }
jr_tc_new_s1() { jr_join 'import Std.Data.HashMap' 'def jMap : Std.HashMap Nat Nat := {}'; }
jr_tc_new_c_check() { jr_reason; rd_built && jr_site_is closure-join toolchain; }
jr_tc_same_s0() { jr_files "$jr_b_plain"; }
jr_tc_same_s1() { jr_join 'import Init.Data.Nat.Basic' 'def jNat : Nat := 4'; }
jr_tc_same_c_check() { jr_keep_join; }

# A joined module with a scoped instance in namespace `Foo`, which B opens: B compiles again and reduces to 3.
jr_scoped_s0() { jr_files $'def b0 : Nat := x0\nopen Foo in\n#reduce (MyC.v (α := Nat) : Nat)'; }
jr_scoped_s1() {
  jr_join 'import T.A' 'namespace Foo' 'scoped instance (priority := high) instJS : MyC Nat := ⟨3⟩' 'end Foo'
}
jr_scoped_c_check() { jr_reason; rd_compiled; }
