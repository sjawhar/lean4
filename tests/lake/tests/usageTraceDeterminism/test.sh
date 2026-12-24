#!/usr/bin/env bash
# Two compiles of the same inputs write byte-identical question records. The demo package
# (`tests/lake/examples/usageDemo/states.sh`, its step-4 state: `Demo.N` with `helper` and a simp lemma, imported by
# `Demo.A`) is built twice from scratch at one path, each time with an empty store, first with `LEAN_NUM_THREADS=1` and
# then with `LEAN_NUM_THREADS=8`, and every `.qtrace` and `.qcontrib` of the two builds must be the same bytes.
source ../common.sh
here=$(pwd)
rm -rf work
mkdir -p work
export LAKE_ARTIFACT_CACHE=false

# build_with THREADS: the demo's step-4 state in a fresh `work/pkg`, built; its records copied to `work/tTHREADS`.
build_with() {
  rm -rf work/pkg
  mkdir -p work/pkg "work/t$1"
  (cd work/pkg && source "$here/../../examples/usageDemo/states.sh" && demo_files && demo_n_simp && demo_a_imports_n)
  if ! (cd work/pkg && LEAN_NUM_THREADS=$1 LAKE_CACHE_DIR="$here/work/cache$1" "$LAKE" build -v) > "work/build$1.log" 2>&1
  then
    cat "work/build$1.log"
    echo "FAILURE: the build with LEAN_NUM_THREADS=$1 fails"
    exit 1
  fi
  (cd work/pkg/.lake/build && find . -type f \( -name '*.qtrace' -o -name '*.qcontrib' \) -exec cp --parents {} "$here/work/t$1/" \;)
}
build_with 1
build_with 8

records() { (cd "work/t$1" && find . -type f | LC_ALL=C sort); }
n=0
differ=()
for f in $( (records 1; records 8) | LC_ALL=C sort -u); do
  n=$((n + 1))
  cmp -s "work/t1/$f" "work/t8/$f" || differ+=("${f#./}")
done
traces=$(records 1 | grep -c '\.qtrace$' || true)
contribs=$(records 1 | grep -c '\.qcontrib$' || true)
echo "records: $traces .qtrace and $contribs .qcontrib per build, $n files compared"
if [ "$traces" -lt 4 ] || [ "$contribs" -lt 4 ]; then
  echo "UNKNOWN: a build of the 4 demo modules wrote fewer than 4 records of a kind, so there is too little to compare"
  exit 1
fi
if [ ${#differ[@]} -gt 0 ]; then
  echo "FAILURE: records that differ between LEAN_NUM_THREADS=1 and 8 (or that one build lacks): ${differ[*]}"
  exit 1
fi
echo "every record of the two builds is byte for byte the same"
