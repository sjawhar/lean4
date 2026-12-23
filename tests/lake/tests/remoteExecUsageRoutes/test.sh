#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh

# LINUX-2693: a module's usage records do not depend on the route that compiled it, so that a pack the build service
# made and one a local compile made agree, and caches share them. The same compile through both routes writes
# byte-equal records: its `.resolved` (`v`), its `.usage` (`u`, which holds the `.resolved`'s digest) and its key
# (`k`, which holds the `.usage`'s digest), though Lake gives `lean` an absolute `LEAN_PATH` for a local compile and one
# relative to the input root for a service compile.
#
# The package: T.A, which imports Lean and defines a term elaborator that reads nothing of its environment, and T.B,
# which imports T.A. Checks:
#   routes   T.A and T.B built locally and through the (fake) build service: each module's v, u and k are byte-equal.
#   path     T.A compiled by hand with Lake's local arguments, once with an absolute `LEAN_PATH` and once with a
#            relative one: the two `.resolved`, `.usage` and `.usekey` parts are byte-equal.
#   control  INFRA-9385's promotedreaders fixture, whose elaborator reads `LEAN_PATH`: its compile records other
#            lookups with a relative `LEAN_PATH` than with an absolute one, so the check of `path` sees a difference
#            there (each record is faithful to its compile, and the two compiles differ in that input).
OUT=.lake/build/lib/lean/T
make_routes() {
  make_pkg "$1"
  cat > "$1/T/A.lean" <<'LEAN'
import Lean
/-! An elaborator that reads nothing of its environment. -/
elab "plainValue" : term => do
  let path := "/a/b/.lake/build/lib/lean"
  return Lean.mkNatLit (if (path.splitOn ":").any (·.endsWith "/c/.lake/build/lib/lean") then 1 else 2)
def a : Nat := plainValue
LEAN
  printf 'import T.A\n/-! A plain user of `a`. -/\ndef b : Nat := a + 1\n' > "$1/T/B.lean"
}
make_control() {
  make_pkg "$1"
  cat > "$1/T/A.lean" <<'LEAN'
import Lean
/-! An elaborator that reads `LEAN_PATH` and branches on it. -/
elab "envValue" : term => do
  let path := (← IO.getEnv "LEAN_PATH").getD ""
  return Lean.mkNatLit (if (path.splitOn ":").any (·.endsWith "/ordinary-seed/.lake/build/lib/lean") then 1 else 2)
def a : Nat := envValue
LEAN
}

# parts DIR MOD LABEL: MOD's v, u and k parts out of its pack, to `$W/LABEL.MOD.{v,u,k}`
parts() {
  local p
  for p in v u k; do usepack_part "$1/$OUT/$2.usepack" "$p" > "$W/$3.$2.$p"; done
}
# same LABEL1 LABEL2 MOD: the two builds' v, u and k parts of MOD are byte-equal
same() {
  local p
  for p in v u k; do test_cmd cmp "$W/$1.$3.$p" "$W/$2.$3.$p"; done
}

# routes
make_routes "$W/local"
(cd "$W/local" && test_run build T.B)
make_routes "$W/service"
remote_build service "$W/service" T.B
test_cmd_eq $'executed T.A\nexecuted T.B' remote_results service
for m in A B; do
  parts "$W/local" "$m" local
  parts "$W/service" "$m" service
  same local service "$m"
done

# by_hand DIR LABEL LEAN_PATH: T.A compiled in DIR with Lake's local arguments, its records under `$W/LABEL`
by_hand() {
  mkdir -p "$W/$2"
  (cd "$1" && env LEAN_PATH="$3" lean "--usage=$W/$2/A.usage" "--usekey=$W/$2/A.usekey.part" \
    "--usage-compact=$W/$2/A.usage.compact" "--usekey-views=$W/$2/A.usekey.views" ./T/A.lean \
    -o "$W/$2/A.olean" -i "$W/$2/A.ilean" -c "$W/$2/A.c" --setup "$1/.lake/build/ir/T/A.setup.json" --json \
    "--reads=$W/$2/reads.json")
}

# path
test_cmd by_hand "$W/local" absolute "$W/local/.lake/build/lib/lean"
test_cmd by_hand "$W/local" relative .lake/build/lib/lean
for f in A.resolved A.usage A.usekey.part; do test_cmd cmp "$W/absolute/$f" "$W/relative/$f"; done

# control
make_control "$W/control"
(cd "$W/control" && test_run build T.A)
test_cmd by_hand "$W/control" control-absolute "$W/control/.lake/build/lib/lean"
test_cmd by_hand "$W/control" control-relative .lake/build/lib/lean
test_cmd_fails cmp "$W/control-absolute/A.resolved" "$W/control-relative/A.resolved"
