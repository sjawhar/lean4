#!/usr/bin/env bash
# LINUX-2221 / LINUX-2693: r24IrisSynth on the native path. L (module M.L) is the root of a library with
# `precompileModules = true`, as machcsl-riscv's precompiled UTMeta libraries name their one module (lakefile.lean
# `roots := #[…]`) and as MachCSLMeta's `MachCSLMeta/IpmFast.lean:95-96` entry is precompiled. N's compile loads that
# library, so its import evaluates L's `ipm_tactic_instance` entry through the native symbol (`interpreter.prefer_native`
# defaults to true, `ir_interpreter.cpp:55-56,862-878` at r24). State 1 marks the entry's `decl` `noncomputable`: L still
# compiles (Iris evaluates a compiled copy `decl._replay`, SynthInstanceAttr.lean:318-322), and a fresh build fails at
# N's import (`decl` has neither code nor IR). N imports L and never reads the extension.
# Checks, in order: the packages fetch; a fresh cutoff-off build of state 1 builds L and its library and fails at N's
# own import on `myTac` (else INVALID); state 0 with LAKE_USAGE_CUTOFF=true builds, and its N loaded a library holding
# `myTac`'s native symbol (else INVALID: not the native path); then state 1 with the cutoff on. Prints one
# `CASE-RESULT: irisSynthNative: ...` line. Exits 1 on GAP, 2 on INVALID/UNKNOWN, else 0.
source ../common.sh
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
c=irisSynthNative
stamp() { echo "timestamp: $(date -u +%FT%TZ) $1"; }

rm -rf M T .lake pkgs lake-manifest.json M.lean T.lean lakefile.toml ./*.out
mkdir -p M T
cat > lakefile.toml <<'EOF'
name = "t"
defaultTargets = ["T"]
packagesDir = "pkgs"

[[require]]
name = "batteries"
git = "https://github.com/leanprover-community/batteries"
rev = "4453b52d2468f4c346a8711d728c0742e7483c9b"

[[require]]
name = "Qq"
git = "https://github.com/leanprover-community/quote4"
rev = "6d26f8bb4b2bb78f929ad160feac508866821316"

[[require]]
name = "iris"
git = "https://github.com/leanprover-community/iris-lean"
rev = "be8675eaf15f182b15dffd35d196e2fc99deff39"
subDir = "Iris"

[[lean_lib]]
name = "M"
roots = ["M.L"]
precompileModules = true

[[lean_lib]]
name = "T"
EOF

# L (module M.L): a Prop class and a synth tactic registered for it. $1 is empty (state 0) or `noncomputable ` (state 1).
mkl() {
  cat > M/L.lean <<EOF
import Iris.ProofMode.SynthInstanceAttr
open Lean Iris.ProofMode

class MyC (n : Nat) : Prop where
  refl : n = n

@[ipm_tactic_instance MyC _]
${1}def myTac : SynthTactic := fun _ => return .continue

def l : Nat := 0
EOF
}
mkl ""
printf 'import M.L\ndef n : Nat := 0\n' > T/N.lean
printf 'import T.N\n' > T.lean

# N failed at its own import on `myTac` (not only as a dependent of a failed job)
n_failed_on_tac() { grep -qE "error: (\./)*T/N\.lean:[0-9]+:[0-9]+: .*myTac" "$1"; }
# L or its library failed
l_failed() { grep -qE '✖.*(\bM\.L\b|\bM:)' "$1"; }

stamp fetch
rc=0; $LAKE update -v > deps.out 2>&1 || rc=$?
cat deps.out
if [ "$rc" -ne 0 ]; then
  echo "CASE-RESULT: $c: INVALID: could not fetch the packages (lake update exit $rc)"
  exit 2
fi
for p in batteries Qq iris; do
  printf 'package %s at %s\n' "$p" "$(git -C "pkgs/$p" rev-parse HEAD 2>/dev/null || echo '?')"
done

# Control: a fresh cutoff-off build of state 1 builds L and its library and fails at N's own import on `myTac`
stamp control
mkl "noncomputable "
rc=0; LAKE_USAGE_CUTOFF=false $LAKE build -v T > fresh1.out 2>&1 || rc=$?
cat fresh1.out
fresh_rc=$rc
fresh_l_failed=no; l_failed fresh1.out && fresh_l_failed=yes
fresh_n_tac=no; n_failed_on_tac fresh1.out && fresh_n_tac=yes
echo "control: exit=$fresh_rc L-or-library-failed=$fresh_l_failed N-failed-at-import-on-myTac=$fresh_n_tac"
grep -E 'error: ' fresh1.out || true
if [ "$fresh_rc" -eq 0 ] || [ "$fresh_l_failed" = yes ] || [ "$fresh_n_tac" != yes ]; then
  echo "CASE-RESULT: $c: INVALID: the fresh build of state 1 did not fail at N's import on myTac (exit $fresh_rc, L or library failed: $fresh_l_failed, N failed on myTac: $fresh_n_tac)"
  exit 2
fi
rm -rf .lake

# State 0 with the cutoff on
stamp state0
mkl ""
LAKE_USAGE_CUTOFF=true $LAKE build -v T > s0.out 2>&1 || { cat s0.out; echo "CASE-RESULT: $c: INVALID: state 0 did not build"; exit 2; }
cat s0.out

# Native-path evidence for state 0's compile of N: its setup (`--setup`, Lake/Build/Actions.lean:109-111) lists the
# libraries it loads; one of them must hold `myTac`'s native symbol
setup=.lake/build/ir/T/N.setup.json
echo "N's setup: $setup (exists: $([ -f "$setup" ] && echo yes || echo no), $(wc -c < "$setup" 2>/dev/null || echo '?') bytes)"
libs=$(grep -oE '"[^"]+\.so"' "$setup" 2>/dev/null | tr -d '"' || true)
echo "libraries named in N's setup: $(printf '%s\n' "$libs" | grep -c . || true)"
# Where `myTac`'s code went: L's emitted C, its object, the library's link inputs, and the library's symbols
for f in .lake/build/ir/M/L.c .lake/build/ir/M/L.c.o.export .lake/build/ir/M/L.c.o.noexport; do
  if [ -f "$f" ]; then echo "$f: $(stat -c %s "$f") bytes, lines with myTac: $(grep -a -c 'myTac' "$f" || true)"; fi
done
grep -n 'myTac' .lake/build/ir/M/L.c 2>/dev/null | cut -c1-200 | head -n 12 || true
for f in .lake/build/lib/*.rsp; do if [ -f "$f" ]; then echo "$f:"; cut -c1-300 "$f"; fi; done
if command -v nm > /dev/null; then
  for f in $libs; do case $f in *libt_M.so) echo "nm -D $f:"; nm -D --defined-only "$f" | head -n 20 || true ;; *) ;; esac; done
else
  echo "nm: not available"
fi
native=no
# r24 mangles a package's symbols with its id: `myTac` of package `t` is `lp_t_myTac` (its copy is `lp_t_myTac___replay`)
syms() { grep -a -o -E 'lp_t_myTac[A-Za-z0-9_]*' "$1" 2>/dev/null | sort -u | tr '\n' ' ' || true; }
for f in $libs; do
  s=$(syms "$f")
  echo "N loads $f ($(stat -c %s "$f" 2>/dev/null || echo '?') bytes): symbols: ${s:-none}"
  case " $s " in *" lp_t_myTac "*) native=yes ;; *) ;; esac
done
echo "native-path evidence: $native"
if [ "$native" != yes ]; then
  echo "dynlibs context in N's setup:"; grep -n -A4 'dynlibs' "$setup" 2>/dev/null | cut -c1-300 || true
  echo "CASE-RESULT: $c: INVALID: state 0's N loaded no library holding myTac's native symbol (setup: $setup)"
  exit 2
fi

# State 1 with the cutoff on
stamp state1
mkl "noncomputable "
rc=0; LAKE_USAGE_CUTOFF=true $LAKE build -v T > s1.out 2>&1 || rc=$?
cat s1.out
stamp done
grep -E 'T\.N|M\.L|error: ' s1.out || true
echo "state 1 library symbols: $(syms .lake/build/lib/libt_M.so)"
if [ "$rc" -eq 0 ]; then
  echo "CASE-RESULT: $c: GAP: with LAKE_USAGE_CUTOFF=true, state 1 built (exit 0) and kept N; a fresh build of state 1 fails at N's import"
  exit 1
fi
if n_failed_on_tac s1.out && ! l_failed s1.out; then
  echo "CASE-RESULT: $c: NO GAP: with LAKE_USAGE_CUTOFF=true, state 1 recompiled N and failed at its import on myTac, as a fresh build does"
  exit 0
fi
echo "CASE-RESULT: $c: UNKNOWN: state 1 failed (exit $rc) without N failing at its import on myTac alone"
exit 2
