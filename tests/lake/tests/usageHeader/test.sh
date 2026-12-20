#!/usr/bin/env bash
source ../common.sh

./clean.sh

#---
# `lake usage-header`: the header records of the usage cutoff's planner (LINUX-2693; the re-plan's item 1.1). A record
# must hold what Lake's own header reader reads, so each is compared with Lake's header facet for the same source.
#---

copy_to_work lakefile.toml compare.py
mkdir -p T
# a plain file, with a duplicate mention, and without `prelude`: the reader adds `Init` and `meta Init`
printf 'import T.A\nimport T.A\ndef plain := 1\n' > T/Plain.lean
# a `prelude` file: no `Init`
printf 'prelude\ndef a := 1\n' > T/A.lean
# a module file with every modifier combination
cat > T/Mod.lean <<'EOF'
module
import T.A
public import T.B
meta import T.C
public meta import T.D
import all T.E
public import all T.F
meta import all T.G
public meta import all T.H
EOF
# a component that holds a dot
printf 'import «x.y».z\n' > T/Esc.lean

echo "# TEST: one record per source, named by its digest"
test_run usage-header out T/Plain.lean T/A.lean T/Mod.lean T/Esc.lean
test_cmd_eq 4 sh -c 'ls out | wc -l'
for f in out/*.json; do
  test_cmd_eq "$(basename "$f" .json)" sh -c "sha256sum '$f' | cut -c1-64"
done

record() { grep -l "\"source\":\"$1\"" out/*.json; }

echo "# TEST: the same mentions and flags as Lake's header facet"
for m in Plain Mod; do
  test_run query "+T.$m:header" --json > "q-$m.json"
  test_cmd python3 compare.py "$(record "T/$m.lean")" "q-$m.json"
done
# the facet adds `Init` and `meta Init` to the plain file, and keeps its duplicate mention
test_cmd_out '"module":["Init"]' cat "$(record T/Plain.lean)"
test_cmd_eq 2 sh -c "grep -o '\"module\":\\[\"T\",\"A\"\\]' '$(record T/Plain.lean)' | wc -l"
# the `prelude` file has none, and Lake's header facet agrees
test_cmd_out '"imports":[]' cat "$(record T/A.lean)"
test_run query +T.A:header --json > q-A.json
test_cmd_out '"imports":[]' cat q-A.json
# a component with a dot stays one component
test_cmd_out '"module":["x.y","z"]' cat "$(record T/Esc.lean)"

echo "# TEST: the comparison can fail (control)"
python3 - "$(record T/Mod.lean)" planted.json <<'EOF'
import json, sys
r = json.load(open(sys.argv[1]))
r["imports"].pop(3)
json.dump(r, open(sys.argv[2], "w"))
EOF
test_cmd_fails python3 compare.py planted.json q-Mod.json

echo "# TEST: a body edit keeps every record's name; a header edit renames that source's alone"
ls out > names.0
printf 'def more := 2\n' >> T/Plain.lean
test_run usage-header out2 T/Plain.lean T/A.lean T/Mod.lean T/Esc.lean
ls out2 > names.1
test_cmd diff names.0 names.1
printf 'import T.B\nimport T.A\nimport T.A\ndef plain := 1\n' > T/Plain.lean
test_run usage-header out3 T/Plain.lean T/A.lean T/Mod.lean T/Esc.lean
ls out3 > names.2
test_cmd_eq 1 sh -c 'comm -13 names.0 names.2 | wc -l'
test_cmd_eq 1 sh -c 'comm -23 names.0 names.2 | wc -l'

echo "# TEST: no workspace is needed"
(cd T && test_run usage-header ../out4 A.lean)
test_cmd_out '"source":"A.lean"' sh -c 'cat out4/*.json'

echo "# TEST: a source that does not parse writes nothing"
printf 'import 1\n' > T/Bad.lean
test_fails usage-header out5 T/A.lean T/Bad.lean
test_exp ! -e out5

echo "# TEST: a source given twice is refused"
test_fails usage-header out6 T/A.lean T/A.lean
test_exp ! -e out6

cd ..
rm -rf work produced.out
