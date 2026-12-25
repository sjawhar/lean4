#!/usr/bin/env bash
# The private-name cases of the fault suite (slice s5f, run by `harness.sh` through `s5f/test.sh`): the two readers of
# other modules' private names. `pv_*`: Lean's `resolvePrivateName`, which in a `module` file tries the private name
# `D` of each module it reaches through `import all`, and also accepts one that a declaration under a prefix of `D`
# reserves (`Ns.foo.congr_simp` from `private def Ns.foo`). `op_*`: Batteries' `open private ids from Mod`, which
# collects `Mod`'s private names and keeps those with the suffix each id asks for (`s5f/OpenPrivate.lean.in`).
s5f_cases="pv_suffix_join pv_unrelated_join pv_plain_join pv_reserved_join pv_reserved_join_twin
  op_from_join op_from_ambig op_from_other"
uf_s5f_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/s5f" && pwd)

# The `module` file `T.M` `import all`s `T.K`, whose `import all`s of `Foreign.*` modules (`$@`) forward private access
# to M; `pv_k` adds the plain import `$PV_PLAIN` when it is set. `Foreign.Provider` and `Foreign.Second` each declare
# `private def Ns.foo`, `Foreign.Bar` declares `private def Ns.bar`. M's body is `$PV_BODY`.
pv_k() {
  { echo module; for m in "$@"; do echo "import all Foreign.$m"; done
    if [ -n "${PV_PLAIN:-}" ]; then echo "import Foreign.$PV_PLAIN"; fi
    echo 'public def k0 : Nat := 0'; } > T/K.lean
}
pv_files() {
  uf_w lakefile.toml 'name = "test"' 'defaultTargets = ["T"]' '[[lean_lib]]' 'name = "T"' \
    '[[lean_lib]]' 'name = "Foreign"' 'globs = ["Foreign.+"]'
  uf_w Foreign/Provider.lean 'module' 'namespace Ns' 'private def foo (n : Nat) : Nat := n + 5' 'end Ns'
  uf_w Foreign/Second.lean 'module' 'namespace Ns' 'private def foo (n : Nat) : Nat := n + 7' 'end Ns'
  uf_w Foreign/Bar.lean 'module' 'namespace Ns' 'private def bar (n : Nat) : Nat := n + 9' 'end Ns'
  uf_w Foreign/Plain.lean 'module' 'public def plainThing : Nat := 1'
  mkdir -p T
  printf 'module\nimport all T.K\n%s\n' "$PV_BODY" > T/M.lean
  uf_w T.lean 'module' 'import T.M'
  pv_k "$@"
}
pv_body_value=$'def v : Nat := Ns.foo 0\n#reduce v'
pv_body_reserved='def useCongr : Nat := (fun _ => 3) @Ns.foo.congr_simp'

# Planted: `Foreign.Second`, which also declares `private def Ns.foo`, joins M's `import all` closure before the
# provider M resolves `Ns.foo` through: M now takes Second's (`v` is 7, not 5), so M compiles on `private Ns.foo`.
pv_suffix_join_s0() { PV_BODY=$pv_body_value pv_files Provider; }
pv_suffix_join_s1() { pv_k Second Provider; }
pv_suffix_join_check() { uf_expect T.M compile question '^private Ns\.foo$'; }
pv_suffix_join_obs=T.M
# Its twin: `Foreign.Bar`, whose private name is `Ns.bar`, joins the same way: M is kept.
pv_unrelated_join_s0() { PV_BODY=$pv_body_value pv_files Provider; }
pv_unrelated_join_s1() { pv_k Bar Provider; }
pv_unrelated_join_check() { uf_expect T.M keep; }
# A module joins M's closure without `import all`, so no private name of it is in reach: M is kept.
pv_plain_join_s0() { PV_BODY=$pv_body_value pv_files Provider; }
pv_plain_join_s1() { PV_PLAIN=Plain pv_k Provider; }
pv_plain_join_check() { uf_expect T.M keep; }

# M names `Ns.foo.congr_simp`, a reserved name that the provider's `private def Ns.foo` makes (no module declares
# `_private.Foreign.Provider.0.Ns.foo.congr_simp` when M first names it), and never `Ns.foo` itself, which no message
# prints either. `Foreign.Second` joins before the provider: the reserved name now comes from Second's `Ns.foo`, so M
# compiles on `private Ns.foo.congr_simp`, whose answer holds the modules that declare a prefix of the name. Twin:
# `Foreign.Bar` joins: M is kept.
pv_reserved_join_s0() { PV_BODY=$pv_body_reserved pv_files Provider; }
pv_reserved_join_s1() { pv_k Second Provider; }
pv_reserved_join_check() { uf_expect T.M compile question '^private Ns\.foo\.congr_simp$'; }
pv_reserved_join_obs=T.M
pv_reserved_join_twin_s0() { PV_BODY=$pv_body_reserved pv_files Provider; }
pv_reserved_join_twin_s1() { pv_k Bar Provider; }
pv_reserved_join_twin_check() { uf_expect T.M keep; }

# Batteries' `open private`, in plain files as machcsl uses it: `T.C` imports `T.X`, which imports `T.P` (and, in a
# join, `T.J`), and opens `foo` from `T.P`, whose `private def Ns.foo` it then uses.
op_p() { uf_w T/P.lean 'namespace Ns' 'private def foo (n : Nat) : Nat := n + 5' 'end Ns' "$@"; }
op_x() { printf 'import T.P\n%s\ndef x0 : Nat := 0\n' "$1" > T/X.lean; }
op_files() {
  uf_lib
  cp "$uf_s5f_dir/OpenPrivate.lean.in" T/OpenPrivate.lean
  op_p
  op_x ''
  uf_w T/C.lean 'import T.OpenPrivate' 'import T.X' 'open private foo from T.P' 'def c : Nat := foo 1' '#reduce c'
  uf_w T.lean 'import T.C'
}
# A module joins C's closure that also declares a private name with the suffix `foo`, in another namespace: C is kept
# (it opens only `T.P`'s private names, which stay the same).
op_from_join_s0() { op_files; }
op_from_join_s1() { uf_w T/J.lean 'namespace JNew' 'private def foo : Nat := 7' 'def jUnrelated : Nat := 7' 'end JNew'; op_x 'import T.J'; }
op_from_join_check() { uf_expect T.C keep; }
# `T.P` gains a second private name with the suffix `foo`: C's `open private foo from T.P` becomes ambiguous, and C
# compiles on `privateIn T.P foo` (its final build fails, as the clean build does). Twin: `T.P` gains `private def bar`,
# which no id of C asks for: C is kept.
op_from_ambig_s0() { op_files; }
op_from_ambig_s1() { op_p 'namespace Ns2' 'private def foo (n : Nat) : Nat := n + 6' 'end Ns2'; }
op_from_ambig_check() { uf_expect T.C compile question '^privateIn T\.P foo$'; }
op_from_ambig_obs=T.C
op_from_ambig_buildfails=1
op_from_other_s0() { op_files; }
op_from_other_s1() { op_p 'private def bar (n : Nat) : Nat := n + 6'; }
op_from_other_check() { uf_expect T.C keep; }
