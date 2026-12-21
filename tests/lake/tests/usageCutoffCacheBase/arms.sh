#!/usr/bin/env bash
# arms.sh ROUTE: LINUX-2390's arms A and B through one route (`test.sh` runs both). Arm B compiles its base; arm A is a
# fresh tree of the same sources whose base is restored wholly from a cache: through `service`, the build service's
# action cache (the fake service of the remoteExec tests); through `cache`, Lake's own artifact cache
# (`LAKE_ARTIFACT_CACHE`, `LAKE_RESTORE_ARTIFACTS`), as a pod restores. Each arm then takes the same five edits. After
# each, arm A keeps exactly the modules arm B keeps and compiles the rest: the two builds log the same usage-cutoff
# decisions, with the same reasons, and the same jobs, and leave the same outputs. Each arm has its own copy of the
# cache as it stood after arm B's base, so neither arm's edits reach the other's cache.
source ../common.sh
source ../remoteExec/usage-cutoff.sh
ROUTE=$1
R="$W/$ROUTE"
mkdir -p "$R"
export LAKE_USAGE_CUTOFF=1 LAKE_USAGE_CUTOFF_TRACE=1

# T.A, a plain file, holds `a`, which T.B reads, and `a2`, which T.U reads alone; T.C reads `b`, and `a` only through
# it. T.X, a module-system file, holds `x`, which T.Y (a module-system file) and T.P (a plain file) read. A plain file
# loads the IR of the module-system files it imports, so its key pins their `.ir.sig` and `.ir` (`UsageSidecar.pins`).
make_tree() {
  make_pkg "$1"
  printf '/-! The edited plain file. -/\ndef a : Nat := 1\ndef a2 : Nat := 2\n' > "$1/T/A.lean"
  printf 'import T.A\n/-! Reads `a`. -/\ndef b := a + 1\n' > "$1/T/B.lean"
  printf 'import T.B\n/-! Reads `b`, and `a` only through it. -/\ndef c := b + 1\n' > "$1/T/C.lean"
  printf 'import T.A\n/-! Reads `a2` alone. -/\ndef u := a2\n' > "$1/T/U.lean"
  printf 'module\n/-! The edited module-system file. -/\npublic def x : Nat := 1\n' > "$1/T/X.lean"
  printf 'module\npublic import T.X\n/-! A module-system reader of `x`. -/\npublic def y := x + 1\n' > "$1/T/Y.lean"
  printf 'import T.X\n/-! A plain reader of the module-system file. -/\ndef p := x + 2\n' > "$1/T/P.lean"
}
targets=(T.C T.U T.Y T.P)

# edit N TREE: 1, an addition to T.A that no module reads; 2, a change of `a`'s type, which T.B reads; to the
# module-system file T.X: 3, a theorem that no module reads, which has no IR; 4, a definition that no module reads,
# which changes T.X's IR; 5, a change of `x`'s type, which T.Y and T.P read
edit() {
  case $1 in
    1) printf 'def unusedA : Nat := 0\n' >> "$2/T/A.lean" ;;
    2) sed_i 's/^def a : Nat := 1$/def a : Int := 1/' "$2/T/A.lean" ;;
    3) printf 'public theorem xunusedThm : x = x := rfl\n' >> "$2/T/X.lean" ;;
    4) printf 'public def xunused : Nat := 0\n' >> "$2/T/X.lean" ;;
    5) sed_i 's/^public def x : Nat := 1$/public def x : Int := 1/' "$2/T/X.lean" ;;
  esac
}

arm_build() {
  local label=$1 arm=$2
  shift 2
  if [ "$ROUTE" = service ]; then
    LAKE_CACHE_DIR="$R/lake-cache-$arm" FAKE_CAS="$R/cas-$arm" remote_build "$label" "$R/$arm" -v "$@"
  else
    LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true LAKE_CACHE_DIR="$R/cache-$arm" \
      build_at "$label" "$R/$arm" -v "$@"
  fi
}

# summary LABEL ARM: the build's usage-cutoff decisions with their reasons, its jobs of the fixture's modules, the
# service's result for each module (through `service`), and the hash of each output of the fixture's modules
summary() {
  local results=/dev/null
  if [ "$ROUTE" = service ]; then results="$W/$1.jsonl"; fi
  "$PYTHON" - "$W/$1.out" "$results" "$R/$2" <<'PY'
import hashlib, json, pathlib, re, sys
out, results, tree = sys.argv[1:]
rows = []
for line in pathlib.Path(out).read_text().splitlines():
    line = line.replace(tree, 'TREE')
    m = re.search(r'usage cutoff: decision (T\.\w+): (upToDate|compile: .*)$', line)
    if m:
        rows.append(f'decision {m.group(1)}: {m.group(2)}')
    m = re.search(r'\[\d+/\d+\] (\S+) (T\.\w+)(?: \([0-9.]+m?s\))?$', line)
    if m:
        # An up-to-date trace that a cache restore wrote is synthetic with an empty log, and its replay is captioned
        # `Reused` (`BuildMetadata.replayCached`); one that a compile or a keep wrote, `Replayed`. Neither compiles.
        verb = 'Replayed' if m.group(1) == 'Reused' else m.group(1)
        rows.append(f'job {m.group(2)} {verb}')
if results != '/dev/null' and pathlib.Path(results).exists():
    for row in map(json.loads, pathlib.Path(results).read_text().splitlines()):
        if row.get('kind') == 'lean':
            rows.append(f"service {row['target']} {row['result']}")
lib = pathlib.Path(tree, '.lake/build/lib/lean/T')
for f in sorted(lib.glob('*.olean*')):
    if not f.name.endswith('.hash'):
        rows.append(f'output {f.name} {hashlib.sha256(f.read_bytes()).hexdigest()[:16]}')
print('\n'.join(sorted(rows)))
PY
}

# records ARM: for each module, whether its usage pack holds a usage record and a key (diagnostics only)
records() {
  local mod stem
  for mod in A B C U X Y P; do
    stem="$R/$1/$OUT/$mod"
    printf 'records T.%s: usage %s, key %s\n' "$mod" \
      "$(usepack_has "$stem.usepack" u && echo yes || echo no)" \
      "$(usepack_has "$stem.usepack" k && echo yes || echo no)"
  done
}

make_tree "$R/b"
make_tree "$R/a"
arm_build "$ROUTE-b-base" b "${targets[@]}"
summary "$ROUTE-b-base" b > "$R/b-base.sum"
# Each arm's copy of the cache as arm B's base left it
if [ "$ROUTE" = service ]; then
  cp -a "$R/cas-b" "$R/cas-a"
else
  cp -a "$R/cache-b" "$R/cache-a"
fi
arm_build "$ROUTE-a-base" a "${targets[@]}"
summary "$ROUTE-a-base" a > "$R/a-base.sum"
cat "$R/a-base.sum"
# Arm A's base is restored, not compiled: no module of it compiles, and its outputs are arm B's
if [ "$ROUTE" = service ]; then
  test_cmd_eq $'cached T.A\ncached T.B\ncached T.C\ncached T.P\ncached T.U\ncached T.X\ncached T.Y' \
    remote_results "$ROUTE-a-base"
else
  no_match_text "Built T." "$W/$ROUTE-a-base.out"
fi
test_cmd_eq "$(grep '^output ' "$R/b-base.sum")" grep '^output ' "$R/a-base.sum"
records a

for n in 1 2 3 4 5; do
  edit "$n" "$R/b"
  edit "$n" "$R/a"
  arm_build "$ROUTE-b-e$n" b "${targets[@]}"
  arm_build "$ROUTE-a-e$n" a "${targets[@]}"
  summary "$ROUTE-b-e$n" b > "$R/b-e$n.sum"
  summary "$ROUTE-a-e$n" a > "$R/a-e$n.sum"
  echo "# edit $n: arm B"
  cat "$R/b-e$n.sum"
  # Arm A keeps exactly what arm B keeps, for the same reasons, and compiles the rest to the same outputs
  test_cmd_eq "$(cat "$R/b-e$n.sum")" cat "$R/a-e$n.sum"
done

# What the edits decide, the same in both arms: the edit nobody reads keeps T.B and T.U; the read one compiles T.B and
# keeps T.U; the module-system file's unread theorem keeps T.Y and T.P (the module-file cutoff); its unread definition
# keeps T.Y and compiles T.P, whose key pins T.X's IR; its read change compiles both
for arm in a b; do
  match_text 'decision T.B: upToDate' "$R/$arm-e1.sum"
  match_text 'decision T.U: upToDate' "$R/$arm-e1.sum"
  match_text 'decision T.B: compile: ' "$R/$arm-e2.sum"
  match_text 'decision T.U: upToDate' "$R/$arm-e2.sum"
  match_text 'decision T.Y: upToDate' "$R/$arm-e3.sum"
  match_text 'decision T.P: upToDate' "$R/$arm-e3.sum"
  match_text 'decision T.Y: upToDate' "$R/$arm-e4.sum"
  match_text 'decision T.P: compile: a part of a `module` file of its closure that its key pins changed' \
    "$R/$arm-e4.sum"
  match_text 'decision T.Y: compile: ' "$R/$arm-e5.sum"
  match_text 'decision T.P: compile: ' "$R/$arm-e5.sum"
done
