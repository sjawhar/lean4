#!/usr/bin/env bash
# The `extra` cases of the fault suite (slice s5k, run by `harness.sh` through `s5k/test.sh`): each extra module use
# keeps its cause; a `declaration` use asks C1 row 17's field `decl` (the declaration's node digest, closed over its
# reference edges), every other cause the module's whole `moduleDigest`. `T.A` declares the used declaration `aUsed`,
# the declaration it references `aRef`, and `aOther`, which nothing uses; `T.B` uses `aUsed`; `T.C` imports `T.B`.
s5k_cases="xd_unused xd_used xd_ref xd_attr xd_attr_join xd_machinery xd_compiler"

# `A`, with `aRef`'s body `$1` (default `n + 1`), `aUsed`'s body `$2` (default `aRef n`) and `aOther`'s `$3` (default
# `1`). `aRef` is not inlined, so `aUsed`'s compiled code calls it (a code edge as well as a term edge).
xd_a() {
  uf_w T/A.lean 'namespace T' "@[noinline] def aRef (n : Nat) : Nat := ${1:-n + 1}" \
    "def aUsed (n : Nat) : Nat := ${2:-aRef n}" "def aOther : Nat := ${3:-1}" \
    'def tokStr (_ : Unit) : String := "aused!"' \
    "@[term_parser] def aUsedP : Lean.ParserDescr := Lean.ParserDescr.node \`T.aUsedP 1024 (Lean.ParserDescr.symbol (tokStr ()))" \
    'macro_rules | `(aused!) => `(7)' 'end T'
}
# B's declaration use of `aUsed`: a quoted name (`doubleQuotedName`, Elab/BuiltinTerm.lean:258-263).
xd_use='def b0 : Lean.Name := ``T.aUsed'
# The package: library `T`, `A`, `B` (imports `A` and the modules `$2`, body `$1`), `C` (reads `b0`).
xd_files() {
  uf_lib
  xd_a
  { echo 'import T.A'; for m in ${2:-}; do echo "import T.$m"; done; printf '%s\n' "$1"; } > T/B.lean
  uf_w T/C.lean 'import T.B' '#check b0'
  uf_w T.lean 'import T.C'
}

# Planted: A's `aOther`, which B does not use and `aUsed` does not reference, changes: B and C keep, and their outputs
# equal a clean build's. On the base B compiles on `extra T.A`, the whole module.
xd_unused_s0() { xd_files "$xd_use"; }
xd_unused_s1() { xd_a '' '' 2; }
xd_unused_check() { uf_expect T.B keep; uf_expect T.C keep; }

# The used declaration's body changes: B compiles on a question about `aUsed`.
xd_used_s0() { xd_files "$xd_use"; }
xd_used_s1() { xd_a '' 'aRef n + 0'; }
xd_used_check() { uf_expect T.B compile question '^(const T\.aUsed|extra T\.A T\.aUsed decl)( |$)'; }

# The body of the declaration the used one references changes (its statement does not): `aUsed`'s node digest folds
# `aRef`'s, so B compiles on `decl`.
xd_ref_s0() { xd_files "$xd_use"; }
xd_ref_s1() { xd_a 'n + 2'; }
xd_ref_check() { uf_expect T.B compile question '^extra T\.A T\.aUsed decl$'; }

# An `indirect` use: `G` gives `aUsed` a non-local attribute, so B's use of `aUsed` records `G` too. `G` stops giving
# it: B compiles on `G`'s whole `moduleDigest`, and B's own record of its extra uses no longer names `G`.
xd_g() { uf_w T/G.lean 'import T.A' "$@"; }
xd_attr_s0() { xd_files "$xd_use" G; xd_g 'def gOther : Nat := 1' 'attribute [simp] T.aUsed'; }
xd_attr_s1() { xd_g 'def gOther : Nat := 1'; }
xd_attr_check() { uf_expect T.B compile question '^extra T\.G$'; }
xd_attr_obs=T.B

# The same attribute given by a module that joins B's closure through `X`: a fresh compile of B records `G` as an
# extra use, which B's outputs hold, so B compiles.
xd_x() { printf 'import T.A\n%s\ndef x0 : Nat := 0\n' "$1" > T/X.lean; }
xd_attr_join_s0() { xd_files "$xd_use" X; xd_x ''; }
xd_attr_join_s1() { xd_g 'def gOther : Nat := 1' 'attribute [simp] T.aUsed'; xd_x 'import T.G'; }
xd_attr_join_check() { uf_expect T.B compile; }
xd_attr_join_obs=T.B

# A `machinery` use of A beside the declaration use: A's `aOther` changes, and B compiles on A's whole
# `moduleDigest`, never on `decl` alone.
xd_machinery_s0() { xd_files "$xd_use"$'\nrun_cmd Lean.recordExtraModUse `T.A false'; }
xd_machinery_s1() { xd_a '' '' 2; }
xd_machinery_check() { uf_expect T.B compile question '^extra T\.A$'; }

# A compiler-wide use: `P` installs a compiler pass, so every definition B compiles runs code no used name covers, and
# B asks the whole `moduleDigest` of every closure module. `N`, which B uses nothing of, changes: B compiles on it.
xd_p() {
  uf_w T/P.lean 'import Lean' 'open Lean.Compiler.LCNF' '@[cpass] def xdPass : PassInstaller :=' \
    '  PassInstaller.installAtEnd .base (Pass.mkPerDeclaration `xdNoop .base fun d => pure d)'
}
xd_compiler_s0() { xd_files "$xd_use"$'\ndef b1 : Nat := 1' 'P N'; xd_p; uf_w T/N.lean 'def nOther : Nat := 1'; }
xd_compiler_s1() { uf_w T/N.lean 'def nOther : Nat := 2'; }
xd_compiler_check() { uf_expect T.B compile question '^extra T\.N$'; }

# Spike probe (not a verdict case): the questions B asks about A for four use sites of `aUsed`'s data, before and after
# `aRef` and `tokStr` change: a quoted name (B), a syntax kind of A's whose parser `aUsedP` references `tokStr` (B2), a
# `dsimp only` with B3's rfl lemma about `aUsed` (B4), and `simp` with it from B3's simp set (B5).
xd_probe_s0() {
  xd_files "$xd_use"
  uf_w T/B2.lean 'import T.A' 'def b2 : Nat := aused!'
  uf_w T/B3.lean 'import T.A' 'namespace T' '@[simp] theorem aRfl (n : Nat) : aUsed n = aRef n := rfl' 'end T'
  uf_w T/B4.lean 'import T.B3' 'example : T.aUsed 1 = T.aRef 1 := by dsimp only [T.aRfl]'
  uf_w T/B5.lean 'import T.B3' 'example : T.aUsed 1 = T.aRef 1 := by simp'
  uf_w T.lean 'import T.C' 'import T.B2' 'import T.B4' 'import T.B5'
}
xd_probe_s1() {
  xd_a 'n + 2'
  sed -i 's/"aused!"/"aus" ++ "ed!"/' T/A.lean
}
xd_probe_check() {
  local m f
  for m in B B2 B4 B5; do
    f=.lake/build/lib/lean/T/$m.qtrace
    echo "PROBE T.$m questions about T.A (build 1):"
    if [ -e "$f" ]; then
      qtrace_dump "$f" | grep -E 'T\.(A|aUsed|aRef|aRfl|tokStr|aUsedP|aOther)( |\]|$)' | sed 's/^/PROBE   /' || echo "PROBE   none"
    else
      echo "PROBE   UNKNOWN: no $f"
    fi
    echo "PROBE T.$m decision (build 1): $(usage_decision "$UF_OUT.1.dec" "T.$m" verdict) $(usage_decision "$UF_OUT.1.dec" "T.$m" question)"
  done
}
