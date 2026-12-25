#!/usr/bin/env bash
# capture-side-test.sh: the capture's replay steps (../capture/job.sh: replay_step, replay_not_run, result and the
# summary) and the replay's gate (replay.py gate), with a stand-in `lake`, no build and no bucket. A decide that ends ok
# gives the summary its decisions, which the gate reads; a decide that fails (the capture's `--replay-arg --plant
# the gate refuses to score it. CAPTURE_JOB_SH names another capture job.sh to test (a control). Exits with the count
# of failed checks.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/replay-capture-side.XXXXXX")
sed "s#/scratch#$T#g" "${CAPTURE_JOB_SH:-$HERE/../capture/job.sh}" > "$T/job.sh"
mkdir -p "$T/bin" "$T/tree"
cat > "$T/bin/lake" <<'EOF'
#!/usr/bin/env bash
# stands in for `lake usage replay`: refuses an unknown kind as the real one does, else writes what --out names
case " $* " in *" --plant no-such-kind "*)
  echo "uncaught exception: lake usage replay: --plant no-such-kind: no such question kind" >&2; exit 1 ;; esac
out=
while [ $# -gt 0 ]; do [ "$1" = --out ] && out=$2; shift; done
echo '{"format":"stand-in"}' > "$out"
EOF
chmod +x "$T/bin/lake"
eval "$(awk '/^stamp\(\) \{/,/^\}/' "$T/job.sh")"
eval "$(awk '/^input\(\) \{/,/^\}/' "$T/job.sh")"
eval "$(awk '/^result\(\) \{/,/^\}/' "$T/job.sh")"
eval "$(awk '/^replay_step\(\) \{/,/^\}/' "$T/job.sh")"
eval "$(awk '/^replay_not_run\(\) \{/,/^\}/' "$T/job.sh")"
summary=$(awk '/^python3 - "\$OUT" <<.PY. \|\| failed=1$/{f=1; next} f && /^PY$/{exit} f' "$T/job.sh")
benv() { PATH="$T/bin:$PATH" "$@"; }
S=$T TREE=$T/tree OVERLAY_STATUS=ok
fails=0
ok() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }
j() { python3 -c "import json, sys; d = json.load(open(sys.argv[1])); print($2)" "$1"; }

# capture ARGS...: a capture of base and head whose head decide gets ARGS; its summary in $T/out/summary.json
capture() {
  OUT=$T/out
  rm -rf "$OUT" && mkdir -p "$OUT/base" "$OUT/head"
  python3 - "$T/inputs.json" "$@" <<'PY'
import json, sys
json.dump({'overlay': {'identity': 'ov', 'list': []}, 'targets': ['T'], 'base': 'b', 'head': 'h', 'rev': 'r',
           'corpus': 'c', 'phases': ['base', 'head'], 'aa': False, 'replay_decide_args': sys.argv[2:],
           'toolchain': {'object': 'in/t.tar.zst', 'generation': '1', 'sha256': 'a' * 64}},
          open(sys.argv[1], 'w'))
PY
  echo '{}' > "$OUT/machine.json"; echo g > "$OUT/lean-githash.txt"; echo l > "$OUT/lake-version.txt"
  echo '{"classes": {}}' > "$OUT/truth-summary.json"
  replay_step "$OUT/base" identities lake usage replay identities --out "$OUT/base/identities.jsonl"
  result "$OUT/base" base base 0 2026-01-01T00:00:00Z
  replay_step "$OUT/head" identities lake usage replay identities --out "$OUT/head/identities.jsonl"
  if [ "${NOT_RUN:-}" ]; then
    replay_not_run "$OUT/head" decide "no base store or base identities"
  else
    replay_step "$OUT/head" decide lake usage replay decide --base-store "$T/base-store" "$@" \
      --out "$OUT/head/replay-decisions.jsonl"
  fi
  result "$OUT/head" head head 0 2026-01-01T00:00:00Z
  python3 -c "$summary" "$OUT" > "$T/summary.out"
}

capture
ok 'a decide that ends ok: 0 replay steps UNKNOWN, the decisions named' \
  '[ "$(j "$T/out/summary.json" "d[\"replay\"][\"unknown\"], d[\"replay\"][\"decisions\"]")" = "0 head/replay-decisions.jsonl.zst" ]'
ok 'a decide that ends ok: the gate reads the decisions' \
  'python3 "$HERE/replay.py" gate "$T/out/summary.json" > "$T/gate.out" && grep -q replay-decisions "$T/gate.out"'

capture --plant no-such-kind
ok 'a decide that fails: the capture is not failed by it' \
  '[ "$(j "$T/out/head/result.json" "d[\"status\"]")" = ok ]'
ok 'a decide that fails: 1 replay step UNKNOWN, with its exit' \
  '[ "$(j "$T/out/summary.json" "d[\"replay\"][\"unknown\"], d[\"replay\"][\"steps\"][\"head decide\"][\"exit\"]")" = "1 1" ]'
ok 'a decide that fails: its last lines are in the summary' \
  '[ "$(j "$T/out/summary.json" "any(\"no such question kind\" in l for l in d[\"replay\"][\"steps\"][\"head decide\"][\"tail\"])")" = True ]'
ok 'a decide that fails: the decisions read UNKNOWN' \
  '[ "$(j "$T/out/summary.json" "d[\"replay\"][\"decisions\"]")" = "UNKNOWN: UNKNOWN: lake usage replay decide exited 1" ]'
rc=0
python3 "$HERE/replay.py" gate "$T/out/summary.json" > "$T/gate.out" || rc=$?
ok 'a decide that fails: the gate scores nothing and says UNKNOWN' '[ $rc = 3 ] && grep -q "^UNKNOWN: " "$T/gate.out"'

NOT_RUN=1 capture
ok 'a decide that never ran: UNKNOWN, named' \
  '[ "$(j "$T/out/summary.json" "d[\"replay\"][\"unknown\"], d[\"replay\"][\"decisions\"]")" = "1 UNKNOWN: UNKNOWN: not run: no base store or base identities" ]'
rc=0
python3 "$HERE/replay.py" gate "$T/out/summary.json" > /dev/null || rc=$?
ok 'a decide that never ran: the gate refuses it' '[ $rc = 3 ]'

echo "capture-side-test: $fails failed ($T)"
exit "$fails"
