#!/usr/bin/env bash
# `lake usage replay` end to end, as a capture and a replay run it, on the question-trace demo
# (`tests/lake/examples/usageDemo/states.sh`) as its own repository: a cold build of the base state (step 2: `Demo.N`
# with an unrelated definition, imported by `Demo.A`) with its own store, its identities; a cold build of the head state
# (step 3: `Demo.N` declares `Demo.helper`, which `Demo.C` looked up and did not find, so C's messages change) with its
# own store; `decide` in the head tree against the base store, every kind planted; the capture's truth
# (`script/usage/capture/truth.py`); `score`. Expected: A and B kept, C compiled on `resolve Demo.helper`, no wrong keep;
# `keep-all` flags C; the `resolve` plant keeps C, so it flags C; and every identity is its `.qtrace`'s.
source ../common.sh
here=$(pwd)
source ../../examples/usageDemo/states.sh
truth_py=$here/../../../../script/usage/capture/truth.py
rm -rf work
mkdir -p work
export LAKE_ARTIFACT_CACHE=false
tree=$here/work/tree
fails=0
fail() { echo "FAILURE: $*"; fails=$((fails + 1)); }

# build SIDE STATE...: a cold build of the demo, the states applied in order, in work/tree at one path with its own
# store (work/SIDE.cache); its outputs (truth.py), identities and module times in work/SIDE
build() {
  local side=$1
  shift
  rm -rf "$tree" "work/$side" "work/$side.cache"
  mkdir -p "$tree" "work/$side"
  (cd "$tree" && demo_files && for s in "$@"; do "$s"; done)
  if ! (cd "$tree" && LAKE_CACHE_DIR="$here/work/$side.cache" "$LAKE" build -v) > "work/$side.log" 2>&1; then
    cat "work/$side.log"
    echo "FAILURE: the $side build fails"
    exit 1
  fi
  python3 "$truth_py" outputs "$tree" "work/$side/outputs.json"
  cp "$tree/.lake/module-times.tsv" "work/$side/module-times.tsv"
  (cd "$tree" && LAKE_CACHE_DIR="$here/work/$side.cache" "$LAKE" usage replay identities \
    --out "$here/work/$side/identities.jsonl") || fail "$side: lake usage replay identities fails"
}

build base demo_n_unrelated demo_a_imports_n
build head demo_n_unrelated demo_a_imports_n demo_n_helper
if ! (cd "$tree" && LAKE_CACHE_DIR="$here/work/head.cache" "$LAKE" usage replay decide \
    --base-store "$here/work/base.cache/usage/v1" --base-identities "$here/work/base/identities.jsonl" \
    --plant all --causes --commands --out "$here/work/decisions.jsonl") > work/decide.log 2>&1; then
  cat work/decide.log
  echo "FAILURE: lake usage replay decide fails"
  exit 1
fi
python3 "$truth_py" truth --base work/base/outputs.json --head work/head/outputs.json --tsv work/truth.tsv \
  --summary work/truth-summary.json || fail "truth.py truth exits $?"
grep -E '^Demo\.' work/truth.tsv | cut -f1,3

rc=0
"$LAKE" usage replay score --decisions work/decisions.jsonl --truth work/truth.tsv \
  --times work/head/module-times.tsv --out work/score > work/score.out 2>&1 || rc=$?
cat work/score.out
[ $rc = 0 ] || fail "score exits $rc"
rc=0
"$LAKE" usage replay score --decisions work/decisions.jsonl --truth work/truth.tsv --rule keep-all \
  --out work/score-keep-all > work/score-keep-all.out 2>&1 || rc=$?
[ $rc = 0 ] || fail "score --rule keep-all exits $rc (it must flag every known-changed module)"

# expect FIELD... VALUE: the summary's field, as JSON, is VALUE
expect() {
  local value=${*: -1} got
  got=$(python3 - work/score/summary.json "${@:1:$#-1}" <<'EOF'
import json, sys
v = json.load(open(sys.argv[1]))
for k in sys.argv[2:]:
    v = v.get(k) if isinstance(v, dict) else None
print(json.dumps(v, sort_keys=True, ensure_ascii=False))
EOF
)
  if [ "$got" = "$value" ]; then echo "ok: ${*:1:$#-1} = $value"; else fail "${*:1:$#-1} is $got, expected $value"; fi
}
truth_class() { awk -F'\t' -v m="$1" '$1 == m {print $3}' work/truth.tsv; }
verdict() { awk -F'\t' -v m="$1" '$1 == m {print $3" "$4" "$5}' work/score/verdicts.tsv; }

[ "$(truth_class Demo.C)" = known-changed ] || fail "the truth's Demo.C is $(truth_class Demo.C), not known-changed"
[ "$(truth_class Demo.A)" = outputs-equal ] || fail "the truth's Demo.A is $(truth_class Demo.A), not outputs-equal"
[ "$(verdict Demo.A)" = "keep  " ] || fail "Demo.A: $(verdict Demo.A), expected keep"
[ "$(verdict Demo.B)" = "keep  " ] || fail "Demo.B: $(verdict Demo.B), expected keep"
[ "$(verdict Demo.C)" = "compile question resolve" ] || fail "Demo.C: $(verdict Demo.C), expected compile on resolve"
expect wrong_keeps '"0"'
expect controls keep_all every_known_changed_flagged true
expect controls plants resolve status '"flags"'
expect controls plants resolve detected '"yes"'
expect controls plants resolve first_question '"resolve Demo.helper @privateConst: absent → Demo.N (def)"'
expect controls plant_detection yes 1
expect identity_mismatches '[]'
expect self_check misses 0
expect self_check not_checked 0
expect unreadable_decisions 0
head -n 1 work/decisions.jsonl | python3 -c 'import json, sys; h = json.load(sys.stdin); sys.exit(0 if h["toolchain_githash"] and h["compilerDigest"] else 1)' ||
  fail "the decisions' header names no toolchain"

# with REPLAY_EXPORT set, the corpus this test made, printed for a replay Job over a fixture repository's corpus
# (script/usage/replay/README.md, "A fixture corpus")
if [ -n "${REPLAY_EXPORT:-}" ]; then
  mkdir -p work/export/head
  cp work/decisions.jsonl work/export/head/replay-decisions.jsonl
  cp work/truth.tsv work/truth-summary.json work/export/
  cp work/head/module-times.tsv work/export/head/
  echo replay-export-begin
  tar -C work/export -cf - . | zstd -q -19 | base64 -w 120
  echo replay-export-end
fi
if [ $fails -gt 0 ]; then
  echo "$fails checks failed"
  exit 1
fi
echo "the replay of the demo holds"
