#!/usr/bin/env bash
# LINUX-2693: the usage cutoff takes a closure module's sealed reads (`sealedReads`, `sealedReadsComplete`) from the
# record that the importer's decision binds for that module (its `.usekey`'s importer view, `importUsage?`), not from
# whatever `.usage` lies at the module's build-directory path.
#
# Cases (CASES, default all), each with the outcome it requires:
#   control     NO GAP  K (library TK, precompiled, so that N runs K's code natively and names no reader itself) reads
#                       M's extension entries through constructed private names, so K's record names readers; after an
#                       edit of M, N compiles again and prints what a fresh build prints
#   tampered    NO GAP  the same with the `.usage` part of K's pack replaced by a copy whose `sealedReads` is empty,
#                       while K's `.usekey` (the bound record) keeps them: N must still compile
#   cacheonly   KEPT    a clean K whose record is its key alone: the `.usage` part of its pack removed, as a build that
#                       takes K from a cache of keys finds it; an edit of M that N does not use keeps N, through K's
#                       record as the decision binds it
# A case prints `BIND-RESULT[CASE]: <outcome>: ...`: NO GAP (N recompiled and printed the fresh value), KEPT (N
# replayed), GAP (N kept with another value than a fresh build), INVALID (a build failed or printed nothing),
# UNKNOWN. The test fails unless every case gives its outcome, and when it ran no case.
: "${CASES=control tampered cacheonly}"
unset LAKE_USAGE_CUTOFF LAKE_USAGE_CUTOFF_KEEP LAKE_USAGE_CUTOFF_TRACE
export LAKE_CACHE_DIR= LAKE_ARTIFACT_CACHE=false
rm -rf work && mkdir work && cd work

required() { case "$1" in cacheonly) echo KEPT ;; *) echo "NO GAP" ;; esac; }

# usepack_part and usepack_set as common.sh's, which this driver does not source (it sets `-e`)
usepack_part() {
  local pack=$1 want=$2 header off w tag n
  header=$(head -n 1 -- "$pack") || return 1
  off=$(( ${#header} + 1 ))
  for w in $header; do
    case $w in
      [kwuv]=*)
        tag=${w%%=*} n=${w#*=} n=${n%%:*}
        if [ "$tag" = "$want" ]; then
          [ "$n" != - ] || return 1
          head -c $((off + n)) -- "$pack" | tail -c "$n"
          return
        fi
        [ "$n" = - ] || off=$((off + n)) ;;
    esac
  done
  return 1
}
usepack_set() {
  local pack=$1 part=$2 src=$3 t tag header="lake-usepack 3" f
  t=$(mktemp -d)
  for tag in k w u v; do
    if [ "$tag" = "$part" ]; then [ "$src" = - ] || cat -- "$src" > "$t/$tag"
    elif ! usepack_part "$pack" "$tag" > "$t/$tag"; then rm -f "$t/$tag"; fi
  done
  for tag in k w u v; do
    if [ -f "$t/$tag" ]; then
      header="$header $tag=$(( $(wc -c < "$t/$tag") )):$(sha256sum < "$t/$tag" | cut -c1-32)"
    else
      header="$header $tag=-"
    fi
  done
  { printf '%s\n' "$header"; for tag in k w u v; do [ -f "$t/$tag" ] && cat -- "$t/$tag"; done; } > "$pack.tmp"
  mv -f -- "$pack.tmp" "$pack"
  rm -rf "$t"
}

PRIV='open Lean Elab Term in
elab "priv% " m:ident n:ident : term =>
  elabTerm (mkIdent (mkPrivateNameCore m.getId.eraseMacroScopes n.getId.eraseMacroScopes)) none'

# mk DIR KIND -- the package: M, the library TK with K (KIND sealed: K reads M's entries past the seal; clean: K
# returns a constant), and N, which prints K's answer at elaboration
mk() {
  rm -rf "$1"; mkdir -p "$1/T" "$1/TK"
  printf 'name = "t"\ndefaultTargets = ["T"]\n\n[[lean_lib]]\nname = "T"\n\n[[lean_lib]]\nname = "TK"\nroots = ["TK.K"]\nprecompileModules = true\n' \
    > "$1/lakefile.toml"
  printf 'theorem T.m1 : True := trivial\n' > "$1/T/M.lean"
  if [ "$2" = sealed ]; then
    { printf 'import Lean\n%s\n' "$PRIV"
      printf 'open Lean in\n/-- The number of extension entries of module `T.M`, read past the seal. -/\n'
      printf 'def TK.cnt (env : Environment) : Nat := match env.getModuleIdx? `T.M with\n'
      printf '  | some i => ((priv%% Lean.Environment Lean.ModuleData.entriesRaw) ((priv%% Lean.ConstTrie Lean.SealedData.get)\n'
      printf '      ((priv%% Lean.Environment Lean.EnvironmentHeader.moduleDataSealed) env.header))[i.toNat]!).foldl\n'
      printf '      (fun n e => n + e.2.size) 0\n  | none => 0\n'
    } > "$1/TK/K.lean"
  else
    printf 'import Lean\n/-- A constant: reads nothing. -/\ndef TK.cnt (_ : Lean.Environment) : Nat := 7\n' > "$1/TK/K.lean"
  fi
  printf 'import Lean\nimport TK.K\nimport T.M\nopen Lean in\n#eval show CoreM Unit from do\n  IO.println s!"entries of T.M: {TK.cnt (← getEnv)}"\n' \
    > "$1/T/N.lean"
  printf 'import T.N\n' > "$1/T.lean"
}
edit() { printf '@[simp] theorem T.m2 : True := trivial\n' >> "$1/T/M.lean"; }
value() { grep -oE 'entries of T\.M: [^ ]+' "$1" | tail -n 1; }

run_case() {
  local c=$1 rc=0 kind=sealed
  [ "$c" = cacheonly ] && kind=clean
  # the reference: a fresh cutoff-on build of state 1
  mk "$c-r1" "$kind"; edit "$c-r1"
  (cd "$c-r1" && LAKE_USAGE_CUTOFF=true $LAKE build -v T) > "$c-r1.out" 2>&1 || rc=$?
  local r1; r1=$(value "$c-r1.out")
  if [ "$rc" -ne 0 ] || [ -z "$r1" ]; then cat "$c-r1.out"; echo "BIND-RESULT[$c]: INVALID: the fresh build failed (exit $rc)"; return; fi
  mk "$c" "$kind"
  local dir=$c
  (cd "$dir" && LAKE_USAGE_CUTOFF=true $LAKE build -v T) > "$c-s0.out" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then cat "$c-s0.out"; echo "BIND-RESULT[$c]: INVALID: state 0 failed (exit $rc)"; return; fi
  if [ "$c" = cacheonly ]; then
    # K's record as a build that took K from a cache of keys finds it: the key, and no `.usage`
    local pack="$dir/.lake/build/lib/lean/TK/K.usepack"
    if ! usepack_part "$pack" k > /dev/null || ! usepack_part "$pack" u > /dev/null; then
      echo "BIND-RESULT[$c]: INVALID: K's pack has no key or no usage record to start from"; return
    fi
    usepack_set "$pack" u -
    if usepack_part "$pack" u > /dev/null || [ -e "$dir/.lake/build/lib/lean/TK/K.usage" ]; then
      echo "BIND-RESULT[$c]: INVALID: K's usage record is still readable"; return
    fi
  fi
  if [ "$c" = tampered ]; then
    local pack="$dir/.lake/build/lib/lean/TK/K.usepack"
    if ! usepack_part "$pack" u > u.cur || ! grep -qF '"sealedReads":[[' u.cur; then
      echo "BIND-RESULT[$c]: INVALID: K's record names no reader (sealedReads: $(sed -nE 's/.*"sealedReads":(\[[^]]*\]?).*/\1/p' u.cur | cut -c1-80))"
      return
    fi
    sed -E 's/"sealedReads":\[.*\],"sealedReadsComplete"/"sealedReads":[],"sealedReadsComplete"/' u.cur > u.tmp
    if cmp -s u.cur u.tmp; then echo "BIND-RESULT[$c]: INVALID: the tampering changed nothing"; return; fi
    usepack_set "$pack" u u.tmp
  fi
  edit "$dir"
  (cd "$dir" && LAKE_USAGE_CUTOFF=true LAKE_USAGE_CUTOFF_TRACE=1 $LAKE build -v T) > "$c-s1.out" 2>&1 || rc=$?
  cat "$c-s1.out"
  local s1 rebuilt=no why
  s1=$(value "$c-s1.out")
  grep -qE 'Built T\.N\b' "$c-s1.out" && rebuilt=yes
  why=$(grep -E 'usage cutoff: decision T\.N: ' "$c-s1.out" | head -1 | cut -c1-240)
  if [ "$rc" -ne 0 ]; then echo "BIND-RESULT[$c]: INVALID: state 1 failed (exit $rc)"
  elif [ "$rebuilt" = yes ] && [ "$s1" = "$r1" ]; then echo "BIND-RESULT[$c]: NO GAP: N recompiled, printed '$s1'; $why"
  elif [ "$rebuilt" = no ] && [ "$s1" = "$r1" ]; then echo "BIND-RESULT[$c]: KEPT: N replayed ('$s1'); $why"
  elif [ "$rebuilt" = no ]; then echo "BIND-RESULT[$c]: GAP: N kept, printed '$s1', a fresh build prints '$r1'; $why"
  else echo "BIND-RESULT[$c]: UNKNOWN: rebuilt=$rebuilt printed '$s1' fresh '$r1'; $why"
  fi
}

failed=() ran=0
for c in $CASES; do
  ran=$((ran + 1))
  run_case "$c" > "case-$c.log" 2>&1
  cat "case-$c.log"
  line=$(grep -E '^BIND-RESULT\[' "case-$c.log" | tail -n 1)
  echo "$line"
  got=$(echo "$line" | sed -E 's/^BIND-RESULT\[[^]]*\]: ([A-Z ]+):.*/\1/')
  want=$(required "$c")
  [ "$got" = "$want" ] || failed+=("$c=${got:-none} (requires $want)")
done
if [ "$ran" -eq 0 ]; then echo "BIND-SUMMARY: FAIL: no case to run"; exit 2; fi
if [ "${#failed[@]}" -ne 0 ]; then echo "BIND-SUMMARY: FAIL: ${failed[*]}"; exit 1; fi
echo "BIND-SUMMARY: ok: every case gave its required outcome ($CASES)"
