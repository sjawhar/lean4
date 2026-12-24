#!/usr/bin/env bash
# S5f's acceptance checks beyond the fault cases (S5fAccept, LINUX-2693):
# - G5, determinism: S5f's packages (`../usageFaults/cases-s5f.sh`: `T.M` asks `private Ns.foo`, `T.C` asks
#   `privateIn T.P foo`) built twice from scratch at one path, each with an empty store: every `.qtrace` and `.qcontrib`
#   is the same bytes, and the traces hold those questions (`lake usage dump`), so the comparison covers them.
# - D9, the trace writer's cost per question: a module asks Q questions of one kind (`private Ns.fI`, or `privateIn
#   T.Many fI` through Batteries' `open private`) or 1, in a small closure (Init and the package) and in one that also
#   imports `Lean` and `Lake` (about a thousand more modules, none of them `import all`ed). The writer's time ("question
#   records", `-Dprofiler=true`) per extra question must not grow with the closure: (big Q - big 1) / (Q - 1) at most
#   50 us above (small Q - small 1) / (Q - 1), that is under 50 ns per extra closure module and question. Each time
#   is the lower of two compiles. The control (`EXPECT=fail` on a mutant toolchain whose two arms binary-search every
#   closure module's provides per question) measured about 110 us more per question in the bigger closure at Q 1500;
#   a ratio bound (2x) missed it, because the small closure (Init) is already a few hundred modules.
source ../common.sh
here=$(pwd)
source "$here/../usageFaults/cases.sh"
rm -rf work
mkdir -p work
export LAKE_ARTIFACT_CACHE=false
unset LAKE_USAGE_DECISIONS LAKE_CACHE_DIR
fails=0
fail() { echo "FAILURE: $*"; fails=$((fails + 1)); }

## G5
# aa NAME SETUP: the package SETUP writes, built twice in `work/pkg`, records copied to `work/NAME.1` and `work/NAME.2`.
aa_build() {
  local name=$1 rep=$2 setup=$3 out=$here/work/$1.$2
  rm -rf work/pkg
  mkdir -p work/pkg "$out"
  (cd work/pkg && $setup)
  if ! (cd work/pkg && LAKE_CACHE_DIR="$out.cache" "$LAKE" build -v) > "$out.log" 2>&1; then
    tail -n 30 "$out.log"
    fail "$name: build $rep fails"
    return 1
  fi
  (cd work/pkg/.lake/build && find . -type f \( -name '*.qtrace' -o -name '*.qcontrib' \) -exec cp --parents {} "$out/" \;)
}
aa_pv() { PV_BODY=$pv_body_value pv_files Second Provider; }
aa_op() { op_files; }
aa() {
  local name=$1 setup=$2 module=$3 question=$4 n=0 f differ=()
  aa_build "$name" 1 "$setup" && aa_build "$name" 2 "$setup" || return
  for f in $( (cd "work/$name.1" && find . -type f; cd "../$name.2" && find . -type f) | LC_ALL=C sort -u); do
    n=$((n + 1))
    cmp -s "work/$name.1/$f" "work/$name.2/$f" || differ+=("${f#./}")
  done
  local trace=work/$name.1/lib/lean/${module//./\/}.qtrace
  if [ ! -e "$trace" ]; then fail "$name: UNKNOWN: no trace of $module"; return; fi
  if "$LAKE" usage dump "$trace" > "work/$name.dump" 2>&1 && grep -qE "^question [0-9]+: $question \[provider\] = " "work/$name.dump"; then
    echo "$name: $module's trace asks: $(grep -E "^question [0-9]+: $question " "work/$name.dump" | head -n 3 | tr '\n' '|')"
  else
    fail "$name: $module's trace holds no question /$question/: $(head -n 5 "work/$name.dump" | tr '\n' '|')"
  fi
  if [ $n -lt 6 ]; then fail "$name: UNKNOWN: $n records per build, too few to compare"; return; fi
  if [ ${#differ[@]} -gt 0 ]; then fail "$name: records that differ between the two builds: ${differ[*]}"
  else echo "$name: $n records, each the same bytes in both builds"; fi
}
aa pv aa_pv T.M 'private Ns\.foo'
aa op aa_op T.C 'privateIn T\.P foo'

## D9
Q=${ACC_D9_Q:-4000}
# writer_ms LOG: the time of the trace writer ("question records") of the one profiled compile in LOG, in milliseconds.
writer_ms() {
  local t
  t=$(grep -oE 'question records took [0-9.e+-]+(ms|s)' "$1" | head -n 1 | awk '{print $4}')
  case $t in
    *ms) echo "${t%ms}" ;;
    *s) awk -v s="${t%s}" 'BEGIN { print s * 1000 }' ;;
    *) echo "UNKNOWN" ;;
  esac
}
# d9_pkg DIR KIND N BIG: a package in DIR whose module `T.M` (profiled) asks N questions of KIND in one command
# (`private`: a `module` file that `import all`s `Foreign.Many` and lists `Ns.f1` to `Ns.fN`; `privateIn`: plain files
# and Batteries' `open private f1 ... fN from T.Many`), and with BIG=1 also imports `Lean` and `Lake`. One command
# either way, so that the difference between N and 1 is the questions' cost, not the commands'.
d9_pkg() {
  local dir=$1 kind=$2 n=$3 big=$4 i
  mkdir -p "$dir/T" "$dir/Foreign"
  if [ "$kind" = private ]; then
    printf '%s\n' 'name = "d9"' 'defaultTargets = ["T"]' '[[lean_lib]]' 'name = "T"' 'globs = ["T.+"]' \
      'moreLeanArgs = ["-Dprofiler=true", "-Dprofiler.threshold=0"]' '[[lean_lib]]' 'name = "Foreign"' \
      'globs = ["Foreign.+"]' > "$dir/lakefile.toml"
    { echo module; echo 'namespace Ns'; for i in $(seq 1 "$Q"); do echo "private def f$i : Nat := $i"; done; echo 'end Ns'; } \
      > "$dir/Foreign/Many.lean"
    # in lists of at most 1000 names: one list of 4000 does not elaborate (srv-12250004-f8ec5d-1), and a few more
    # commands add about 1 ms of their own, under 1 us per question
    { echo module; echo 'import all Foreign.Many'; [ "$big" = 1 ] && printf 'import Lean\nimport Lake\n'
      for i in $(seq 1 "$n"); do
        if [ $(((i - 1) % 1000)) = 0 ]; then [ "$i" = 1 ] || echo ']'; printf 'example : List Nat := [Ns.f%s' "$i"
        else printf ', Ns.f%s' "$i"; fi
      done
      echo ']'; } > "$dir/T/M.lean"
  else
    printf '%s\n' 'name = "d9"' 'defaultTargets = ["T"]' '[[lean_lib]]' 'name = "T"' 'globs = ["T.M"]' \
      'moreLeanArgs = ["-Dprofiler=true", "-Dprofiler.threshold=0"]' '[[lean_lib]]' 'name = "Dep"' \
      'roots = ["T.OpenPrivate", "T.Many"]' > "$dir/lakefile.toml"
    cp "$uf_s5f_dir/OpenPrivate.lean.in" "$dir/T/OpenPrivate.lean"
    { for i in $(seq 1 "$Q"); do echo "private def f$i : Nat := $i"; done; } > "$dir/T/Many.lean"
    { echo 'import T.OpenPrivate'; echo 'import T.Many'; [ "$big" = 1 ] && printf 'import Lean\nimport Lake\n'
      printf 'open private'; for i in $(seq 1 "$n"); do printf ' f%s' "$i"; done; echo ' from T.Many'
      echo 'example : Nat := f1'; } > "$dir/T/M.lean"
  fi
}
# d9_time KIND N BIG: the lower writer time of two compiles of T.M (the second after a comment is appended to it).
d9_time() {
  local dir=$here/work/d9-$1-$2-$3 a b
  rm -rf "$dir"
  d9_pkg "$dir" "$@"
  if ! (cd "$dir" && LAKE_CACHE_DIR="$dir.cache" "$LAKE" build -v) > "$dir.1.log" 2>&1; then
    { grep -E '^(error|✖)' "$dir.1.log" | head -n 5; tail -n 5 "$dir.1.log"; } >&2
    echo "UNKNOWN"
    return
  fi
  echo '-- again' >> "$dir/T/M.lean"
  if ! (cd "$dir" && LAKE_CACHE_DIR="$dir.cache" "$LAKE" build -v) > "$dir.2.log" 2>&1; then
    { grep -E '^(error|✖)' "$dir.2.log" | head -n 5; tail -n 5 "$dir.2.log"; } >&2
    echo "UNKNOWN"
    return
  fi
  a=$(writer_ms "$dir.1.log")
  b=$(writer_ms "$dir.2.log")
  if [ "$a" = UNKNOWN ] || [ "$b" = UNKNOWN ]; then echo "UNKNOWN"; return; fi
  awk -v a="$a" -v b="$b" 'BEGIN { print (a < b ? a : b) }'
}
for kind in private privateIn; do
  s1=$(d9_time $kind 1 0)
  sq=$(d9_time $kind "$Q" 0)
  b1=$(d9_time $kind 1 1)
  bq=$(d9_time $kind "$Q" 1)
  echo "D9 $kind: writer ms with 1 and $Q questions: small closure $s1 and $sq, closure with Lean $b1 and $bq"
  if [[ "$s1 $sq $b1 $bq" == *UNKNOWN* ]]; then fail "D9 $kind: UNKNOWN: a build failed or printed no writer time"; continue; fi
  verdict=$(awk -v s1="$s1" -v sq="$sq" -v b1="$b1" -v bq="$bq" -v q="$Q" 'BEGIN {
    ms = (sq - s1) / (q - 1) * 1000; mb = (bq - b1) / (q - 1) * 1000; bound = ms + 50
    printf "%s per extra question: %.2f us small, %.2f us with Lean, bound %.2f us\n", (mb <= bound ? "ok" : "over"), ms, mb, bound }')
  echo "D9 $kind: $verdict"
  [[ $verdict == ok* ]] || fail "D9 $kind: the writer's cost per question grows with the closure: $verdict"
done

if [ $fails -gt 0 ]; then echo "FAILURE: $fails checks failed"; exit 1; fi
echo "every check passed"
