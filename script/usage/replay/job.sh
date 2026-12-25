#!/usr/bin/env bash
# The replay Job of script/usage/replay (README.md): scores one capture's decisions with the toolchain the capture
# built and decided with: `lake usage replay score` over the head's decisions, the capture's truth and the head build's
# module times, then uploads summary.json, verdicts.tsv, report.txt and result.json. It reads only the objects
# inputs.json names, each at its generation.
set -uo pipefail
S=/scratch
OUT=$S/out
mkdir -p "$OUT" "$S/tmp" "$S/home" "$S/in"
export TMPDIR=$S/tmp
exec > >(tee -a "$OUT/log.txt") 2>&1

stamp() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" | tee -a "$OUT/timeline.txt"; }
input() {  # KEY...: the value at that path of inputs.json (a list or an object as JSON)
  python3 -c 'import json, sys
v = json.load(open("/scratch/inputs.json"))
for k in sys.argv[1:]:
    v = v[int(k)] if isinstance(v, list) else v[k]
print(v if isinstance(v, str) else json.dumps(v))' "$@"
}
quote() { python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"; }
token() {
  curl -fsS -H 'Metadata-Flavor: Google' \
    http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["access_token"])'
}
get() {  # OBJECT GENERATION DEST
  printf 'Authorization: Bearer %s\n' "$(token)" | curl -fsS --retry 5 -H @- -o "$3" \
    "https://storage.googleapis.com/storage/v1/b/theorem-build-io/o/$(quote "$1")?alt=media&generation=$2"
}
put() {  # FILE OBJECT
  printf 'Authorization: Bearer %s\n' "$(token)" | curl -fsS --retry 5 -H @- -X POST -T "$1" \
    -H 'Content-Type: application/octet-stream' \
    "https://storage.googleapis.com/upload/storage/v1/b/theorem-build-io/o?uploadType=media&name=$(quote "$2")" \
    > /dev/null
}
PREFIX=$(input output_prefix)
publish() {  # every file of OUT to PREFIX
  local f
  for f in "$OUT"/*; do
    [ -f "$f" ] && { put "$f" "$PREFIX/$(basename "$f")" || echo "upload of $f failed"; }
  done
}
# result STATUS EXIT: result.json, and the Job's exit
result() {
  python3 - "$1" "$2" <<'PY'
import json, sys
status, code = sys.argv[1:]
inputs = json.load(open('/scratch/inputs.json'))
json.dump({'status': status, 'exit_code': int(code), 'corpus': inputs['corpus'], 'rule': inputs['rule'],
           'plants': inputs['plants']}, open('/scratch/out/result.json', 'w'), indent=1, sort_keys=True)
PY
}
trap 'stamp exit; publish' EXIT
stamp start

# fetch KEY DEST: the object inputs.json names under KEY, at its generation, of its size (a composite object has no MD5;
# zstd's frame checksums check a .zst's bytes as it unpacks)
fetch() {
  get "$(input "$1" object)" "$(input "$1" generation)" "$2" || return 2
  [ "$(stat -c %s "$2")" = "$(input "$1" size)" ] || { echo "$1: $(stat -c %s "$2") bytes, not $(input "$1" size)"; return 2; }
}

fetch toolchain "$S/in/toolchain.tar.zst" || { result 'UNKNOWN: the toolchain cannot be read' 3; exit 3; }
echo "$(input toolchain sha256)  $S/in/toolchain.tar.zst" | sha256sum --check --strict ||
  { result 'UNKNOWN: the toolchain is not the capture'"'"'s' 3; exit 3; }
mkdir -p "$S/tc"
zstd -dc -q "$S/in/toolchain.tar.zst" | tar -x -C "$S/tc" || { result 'UNKNOWN: the toolchain does not unpack' 3; exit 3; }
TC=
for c in "$S/tc" "$S"/tc/* "$S"/tc/*/build/release/stage1; do
  [ -x "$c/bin/lake" ] && { TC=$c; break; }
done
[ -n "$TC" ] || { result 'UNKNOWN: the toolchain holds no bin/lake' 3; exit 3; }
"$TC/bin/lake" --version > "$OUT/lake-version.txt"
stamp "toolchain $(cat "$OUT/lake-version.txt") at $TC"

fetch decisions "$S/in/decisions.jsonl.zst" && zstd -dc -q "$S/in/decisions.jsonl.zst" > "$S/in/decisions.jsonl" ||
  { result 'UNKNOWN: the decisions cannot be read' 3; exit 3; }
fetch truth "$S/in/truth.tsv" || { result 'UNKNOWN: the truth cannot be read' 3; exit 3; }
args=(--decisions "$S/in/decisions.jsonl" --truth "$S/in/truth.tsv" --rule "$(input rule)" --out "$OUT/score")
if [ "$(input times)" != None ] && [ "$(input times)" != null ]; then
  fetch times "$S/in/module-times.tsv" && args+=(--times "$S/in/module-times.tsv")
fi
mapfile -t plants < <(input plants | python3 -c 'import json, sys; [print(p) for p in json.load(sys.stdin)]')
for p in "${plants[@]+"${plants[@]}"}"; do args+=(--plant "$p"); done
stamp "score ${args[*]}"
code=0
"$TC/bin/lake" usage replay score "${args[@]}" > "$OUT/report.txt" 2>&1 || code=$?
cat "$OUT/report.txt"
mv "$OUT/score/summary.json" "$OUT/summary.json" 2> /dev/null
mv "$OUT/score/verdicts.tsv" "$OUT/verdicts.tsv" 2> /dev/null
rmdir "$OUT/score" 2> /dev/null
case $code in
  0) result ok 0 ;;
  1) result 'failed: the score found a wrong keep (or keep-all missed a known-changed module)' 1 ;;
  3) result "$(sed -n 's/^replay: \(UNKNOWN: .*\)/\1/p' "$OUT/report.txt" | head -n 1)" 3 ;;
  *) result "UNKNOWN: lake usage replay score exited $code" "$code" ;;
esac
stamp "score exit $code"
exit "$code"
