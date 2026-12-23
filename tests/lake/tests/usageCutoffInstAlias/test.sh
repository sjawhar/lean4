#!/usr/bin/env bash
# A reducible alias of a class whose unfolding the instance index stops before (DiscrTree's root reduction,
# `reduceUntilBadKey`, does not unfold into a `let` or a beta redex) keys a lookup, and files its instances, under the
# alias, while `isClass?` unfolds it to the class. A lookup meets such a type unnormalized as a synthesis subgoal (an
# instance argument `[MyC α]`) and through `getGlobalInstancesByKey`. With the instance key on, the lookup's query keys
# under the alias and selects the alias's instances; with it off (`LAKE_USAGE_KEYS_OFF=inst`), the class fallback must
# read the alias's instance table, not only the class's. A gains a `MyC Nat` instance of higher priority, which a fresh
# build of B uses.
#   ialias_let     B synthesizes `Foo Nat` through `fooOfC [MyC α]`, the alias's body a `let` (`let β := α; K β`)
#   ialias_beta    the same, the alias's body a beta redex (`(fun β => K β) α`)
#   ialias_bykey   B prints what `getGlobalInstancesByKey (MyC Nat)` returns
#   ialias_top     control: B's goal is `MyC Nat` itself, which synthesis normalizes to `K Nat` first; A gains a `K Nat`
#                  instance of higher priority beside the `MyC Nat` one, so B compiles again, before the fix and after
#   ialias_index   control: B looks `MyC Nat` up in the public index (`getGlobalInstancesIndex`, a read of the whole
#                  instance table)
# Each case but `ialias_index` also runs as `CASE_off`, with the instance key off, so that the class fallback decides.
# The cases run in the usage-cutoff harness (../usageCutoffCompiled/harness.sh): each build is compared with a fresh one.

# A: the class `K`, the alias `MyC` with body `$1`, an instance of `MyC Nat` and one of `K Nat`, `Foo` and its instance
# from `[MyC α]`, then `$2`
ialias_a() {
  printf '%s\n' 'class K (α : Type) where' '  k : Nat' "abbrev MyC (α : Type) : Type := $1" \
    'instance fooC : MyC Nat := ⟨1⟩' 'instance kNat : K Nat := ⟨5⟩' \
    'class Foo (α : Type) where' '  v : Nat' 'instance fooOfC {α : Type} [inst : MyC α] : Foo α := ⟨@K.k α inst⟩' \
    "$2" > T/A.lean
}
# B: the value of `$1`, which `app` prints
ialias_files() {
  lakefile_app; mkdir_t
  ialias_a "$2" ''
  printf 'import T.A\n@[noinline] def b : Nat := %s\n' "$1" > T/B.lean
  printf 'import T.B\ndef main : IO Unit := IO.println b\n' > Main.lean
}
# B: the number of entries the lookup `$1` returns for `MyC Nat`, which `app` prints. The lookup runs in an elaborator of
# module Z, which imports only Lean, so that B runs no code of its own at compile time (an `#eval` in B would make every
# module it imports an extra use, and any change of A would compile B whatever it read).
ialias_lookup_files() {
  lakefile_app; mkdir_t
  ialias_a "$ialias_let_body" ''
  printf '%s\n' 'import Lean' 'open Lean Meta Elab Term' 'elab "lookup%" : term => do' \
    "  let r ← $1 (mkApp (mkConst \`MyC) (mkConst \`Nat))" '  return mkNatLit r.size' > T/Z.lean
  printf 'import T.Z\nimport T.A\n@[noinline] def b : Nat := lookup%%\n' > T/B.lean
  printf 'import T.B\ndef main : IO Unit := IO.println b\n' > Main.lean
}
ialias_let_body='let β := α; K β'
ialias_beta_body='(fun β => K β) α'
ialias_c2='instance (priority := high) fooC2 : MyC Nat := ⟨2⟩'
ialias_let_s0() { ialias_files '(Foo.v (α := Nat))' "$ialias_let_body"; }
ialias_let_s1() { ialias_a "$ialias_let_body" "$ialias_c2"; }
ialias_beta_s0() { ialias_files '(Foo.v (α := Nat))' "$ialias_beta_body"; }
ialias_beta_s1() { ialias_a "$ialias_beta_body" "$ialias_c2"; }
ialias_bykey_s0() { ialias_lookup_files 'getGlobalInstancesByKey'; }
ialias_bykey_s1() { ialias_let_s1; }
ialias_top_s0() { ialias_files '@K.k Nat (inferInstanceAs (MyC Nat))' "$ialias_let_body"; }
ialias_top_s1() {
  ialias_a "$ialias_let_body" "$ialias_c2"$'\ninstance (priority := high) kNat2 : K Nat := ⟨6⟩'
}
ialias_index_s0() { ialias_lookup_files '(← getGlobalInstancesIndex).getUnify'; }
ialias_index_s1() { ialias_let_s1; }
for c in let beta bykey top; do
  eval "ialias_${c}_off_s0() { ialias_${c}_s0; }; ialias_${c}_off_s1() { ialias_${c}_s1; }"
  eval "ialias_${c}_off_env() { echo LAKE_USAGE_KEYS_OFF=inst; }"
done
# Each case prints B's decision of the state-1 build (`usage cutoff: decision T.B: ...`), so that a run shows why B
# compiled or was kept; the check itself is the harness's comparison with a fresh build.
export LAKE_USAGE_CUTOFF_TRACE=1
for c in let let_off beta beta_off bykey bykey_off top top_off index; do
  eval "ialias_${c}_c_check() { grep -E 'usage cutoff: decision T\\.B: ' ../ialias_${c}.1.log | sed 's/^/REASON /' || true; }"
done

CASES=${CASES:-ialias_let ialias_let_off ialias_beta ialias_beta_off ialias_bykey ialias_bykey_off ialias_top ialias_top_off ialias_index}
source "$(dirname "${BASH_SOURCE[0]}")/../usageCutoffCompiled/harness.sh"
