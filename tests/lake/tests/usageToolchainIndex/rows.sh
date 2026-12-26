#!/usr/bin/env bash
# The store's toolchain index (`Lake.Usage.ToolchainIndex`, `tci/` in the usage store): the rows of README.md. Each
# `sN/test.sh` runs its slice of the rows in its own `work` directory, so that ctest runs the slices as separate tests;
# `CASES` runs a chosen subset instead. Each row is a case: `=== <row>`, then `FAILURE: <row>: <why>` for each check
# that fails. Every row reads Lake only through `lake build -v`'s `toolchain index:` lines, `lake usage index verify`,
# decision logs (`LAKE_USAGE_DECISIONS`) and the store's files.
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$HERE/../common.sh"
REPO=$(cd "$HERE/../../../.." && pwd)
ROOT=$(lean --print-prefix)
rm -rf work
mkdir -p work
W=$PWD/work
TCI_PY="$HERE/tci.py"
export LEAN_NUM_THREADS=2
unset LAKE_USAGE_DECISIONS
: "${CASES=$SLICE_CASES}"

## Fixtures

# lean3 DIR [N]: package P, three modules that import only Lean, their values offset by N (so that two packages built
# into one Lake cache compile their own modules); P.M1 is imported by none
lean3() {
  mkdir -p "$1/P"
  printf 'name = "p"\ndefaultTargets = ["P"]\n[[lean_lib]]\nname = "P"\nglobs = ["P.+"]\n' > "$1/lakefile.toml"
  for i in 1 2 3; do printf 'import Lean\ndef x%d := %d\n' "$i" $((i + ${2:-0})) > "$1/P/M$i.lean"; done
}
# lean3_edit DIR N: P.M1 with another value, so that a build compiles it again
lean3_edit() { printf 'import Lean\ndef x1 := 1\ndef y1 := %d\n' "$2" > "$1/P/M1.lean"; }

# mach DIR: a tree shaped like machcsl-riscv's Linux/Model/Draft, every module importing Lean: a syntax module with a
# command elaborator, a base model, a chain of six drafts, a fan of six drafts, and a leaf (`mach_leaf`) that imports
# the end of each and that no module imports
mach() {
  local d=$1 i prev
  mkdir -p "$d/Linux/Meta" "$d/Linux/Model/Draft"
  printf 'name = "m"\ndefaultTargets = ["Linux"]\n[[lean_lib]]\nname = "Linux"\nglobs = ["Linux.+"]\n' > "$d/lakefile.toml"
  cat > "$d/Linux/Meta/Syntax.lean" <<'EOF'
import Lean
open Lean Elab Command
declare_syntax_cat reg
syntax "x" num : reg
syntax "[reg|" reg "]" : term
macro_rules | `([reg| x $n]) => `(($n : Nat))
elab "#modules" : command => do
  logInfo m!"{(← getEnv).header.moduleNames.size} modules"
EOF
  cat > "$d/Linux/Model/Base.lean" <<'EOF'
import Lean
import Linux.Meta.Syntax
namespace Linux.Model
structure Reg where
  idx : Nat
  val : UInt64
  deriving Repr, BEq, DecidableEq, Inhabited, Hashable
structure Machine where
  regs : Array Reg
  pc : Nat
  deriving Repr, Inhabited
def Machine.step (m : Machine) : Machine := { m with pc := m.pc + 4 }
def regOf (n : Nat) : Reg := ⟨n % 32, n.toUInt64⟩
theorem regOf_idx_lt (n : Nat) : (regOf n).idx < 32 := Nat.mod_lt _ (by decide)
example : [reg| x 3] = 3 := rfl
#eval (regOf 33).idx
end Linux.Model
EOF
  for i in 1 2 3 4 5 6; do
    if [ "$i" = 1 ]; then prev=Linux.Model.Base; else prev=Linux.Model.Draft.C$((i - 1)); fi
    mach_draft "$d/Linux/Model/Draft/C$i.lean" "C$i" "$prev" "$i"
    mach_draft "$d/Linux/Model/Draft/F$i.lean" "F$i" Linux.Model.Base $((i + 10))
  done
  mach_leaf "$d" 0
}
# mach_draft FILE NAME IMPORT N
mach_draft() {
  cat > "$1" <<EOF
import Lean
import $3
namespace Linux.Model.Draft.$2
open Linux.Model
def run (m : Machine) : Nat → Machine
  | 0 => m
  | n + 1 => (run m n).step
theorem run_pc (m : Machine) (n : Nat) : (run m n).pc = m.pc + 4 * n := by
  induction n with
  | zero => rfl
  | succ n ih => show (run m n).pc + 4 = _; omega
def k : Nat := $4
theorem k_lt : k < $4 + 1 := by decide
example : [reg| x $4] = $4 := rfl
#modules
end Linux.Model.Draft.$2
EOF
}
# mach_leaf DIR N: the leaf with edit value N
mach_leaf() {
  cat > "$1/Linux/Model/Draft/Leaf.lean" <<EOF
import Lean
import Linux.Model.Draft.C6
import Linux.Model.Draft.F6
namespace Linux.Model.Draft.Leaf
def total : Nat := C6.k + F6.k
def leafEdit : Nat := $2
example : total = 22 := rfl
end Linux.Model.Draft.Leaf
EOF
}

# qpkg DIR: the decision rows' package. A plain chain (Q.A, then Q.B, which asks of Lean through simp, instances,
# deriving handlers, #eval, docstrings, declaration ranges and a macro), a `module` chain with public imports (Q.MA,
# then Q.MB), and the whole-Lean probe Q.W, which looks up every constant its imports declare, over Q.Z
qpkg() {
  mkdir -p "$1/Q"
  printf 'name = "q"\ndefaultTargets = ["Q"]\n[[lean_lib]]\nname = "Q"\nglobs = ["Q.+"]\n' > "$1/lakefile.toml"
  printf 'import Lean\ndef a : Nat := 1\ndef unrelatedA : Nat := 0\n' > "$1/Q/A.lean"
  cat > "$1/Q/B.lean" <<'EOF'
import Lean
import Q.A
open Lean Meta Elab Command
structure Pt where
  x : Nat
  y : Nat
  deriving Repr, BEq, Hashable, Inhabited, ToJson, FromJson
def b : Nat := a + 1
theorem b_eq : b = a + 1 := rfl
instance : ToString Pt := ⟨fun p => s!"({p.x}, {p.y})"⟩
#eval toJson ({x := 1, y := 2} : Pt)
#eval (Json.parse "[1, 2]").toOption
run_meta do
  let env ← getEnv
  let _ ← findDocString? env ``List.map
  let some _ := env.find? ``Nat.add | throwError "no Nat.add"
  let _ ← findDeclarationRanges? ``Nat.add
  pure ()
macro "twice! " t:term : term => `($t + $t)
example : (twice! 2) = 4 := rfl
example : (3 : Nat) + 4 = 7 := by decide
example (n : Nat) : n + 0 = n := by omega
example (xs : List Nat) : (xs ++ []).length = xs.length := by simp
EOF
  printf 'module\npublic import Lean\npublic def ma : Nat := 1\n' > "$1/Q/MA.lean"
  printf 'module\npublic import Lean\npublic import Q.MA\npublic def mb : Nat := ma + 1\ntheorem mb_eq : mb = ma + 1 := rfl\n' \
    > "$1/Q/MB.lean"
  printf 'import Lean\n/-- the probe'"'"'s import -/\ndef Q.z : Nat := 1\n' > "$1/Q/Z.lean"
  cat > "$1/Q/W.lean" <<'EOF'
import Lean
import Q.Z
open Lean Meta
run_meta do
  let env ← getEnv
  let mut n : Nat := 0
  for c in env.constants.map₁.keys do
    if (env.find? c).isSome then n := n + 1
  logInfo m!"probed {n} constants"
EOF
}

## Builds and the store

# lkt BIN WS CACHE LABEL [VAR=VALUE...]: `lake build -v` in WS with the Lake cache CACHE, by the toolchain whose `bin` is
# BIN (empty: the one under test); its output in work/LABEL.out, wall time in milliseconds in LABEL.ms, exit in LABEL.rc.
# A build that runs for 20 minutes is stopped (exit 124): no build here takes a tenth of that, so it waited on a lock.
lkt() {
  local bin=$1 ws=$2 cache=$3 label=$4 s e r=0
  shift 4
  s=$(date +%s%N)
  if [ -n "$bin" ]; then
    (cd "$ws" && env PATH="$bin:$PATH" LAKE_CACHE_DIR="$cache" "$@" timeout 1200 "$bin/lake" build -v) > "$W/$label.out" 2>&1 ||
      r=$?
  else
    (cd "$ws" && env LAKE_CACHE_DIR="$cache" "$@" timeout 1200 "$LAKE" build -v) > "$W/$label.out" 2>&1 || r=$?
  fi
  e=$(date +%s%N)
  echo $(((e - s) / 1000000)) > "$W/$label.ms"
  echo "$r" > "$W/$label.rc"
}
lk() { lkt "" "$@"; }
# built LABEL: the build LABEL succeeded
built() {
  local r
  r=$(cat "$W/$1.rc")
  [ "$r" = 0 ] && return 0
  if [ "$r" = 124 ]; then fail "build $1 ran 20 minutes and was stopped: it waited"; return 1; fi
  fail "build $1 exited $r; its errors, then its last lines:"
  grep -E -A 6 '(^|: )error' "$W/$1.out" | head -n 60 || true
  tail -n 15 "$W/$1.out"
  return 1
}
# has LABEL TEXT / hasnt LABEL TEXT: the build LABEL's output has (has no) a line with TEXT
has() {
  local l
  if l=$(grep -F -m 1 -- "$2" "$W/$1.out"); then echo "  $1: ${l#trace: }"; return 0; fi
  fail "$1: no line with '$2'"
  grep -F 'toolchain index' "$W/$1.out" || true
}
hasnt() { ! grep -qF -- "$2" "$W/$1.out" || fail "$1: a line with '$2': $(grep -F -- "$2" "$W/$1.out" | head -n 1)"; }
# verify BIN WS CACHE LABEL: `lake usage index verify` in WS (toolchain BIN, empty for the one under test); its output in
# work/LABEL.vout, exit in LABEL.vrc
verify() {
  local bin=$1 ws=$2 cache=$3 label=$4 r=0
  if [ -n "$bin" ]; then
    (cd "$ws" && env PATH="$bin:$PATH" LAKE_CACHE_DIR="$cache" "$bin/lake" usage index verify) > "$W/$label.vout" 2>&1 || r=$?
  else
    (cd "$ws" && LAKE_CACHE_DIR="$cache" "$LAKE" usage index verify) > "$W/$label.vout" 2>&1 || r=$?
  fi
  echo "$r" > "$W/$label.vrc"
}
# verified LABEL CODE [TEXT]: the verify LABEL exited CODE and printed a line with TEXT
verified() {
  local got
  got=$(cat "$W/$1.vrc")
  if [ "$got" != "$2" ]; then fail "verify $1 exited $got, not $2:"; head -n 20 "$W/$1.vout"; return 0; fi
  if [ -n "${3:-}" ] && ! grep -qF -- "$3" "$W/$1.vout"; then fail "verify $1: no line with '$3':"; head -n 20 "$W/$1.vout"; return 0; fi
  echo "  verify $1 (exit $got): $(tail -n 1 "$W/$1.vout")"
}
tci_of() { echo "$1/usage/v1/tci"; }
# pointers TCI: the pointer files of TCI, one per line
pointers() { find "$1" -maxdepth 1 -name '*.json' | LC_ALL=C sort; }
# the_pointer TCI: TCI's one pointer, or a failure
the_pointer() {
  local n
  n=$(pointers "$1" | wc -l)
  if [ "$n" != 1 ]; then fail "$1 holds $n pointers, not 1"; return 1; fi
  pointers "$1"
}
blob_of() { python3 "$TCI_PY" pointer "$1" | cut -d' ' -f1; }
sha_of() { python3 "$TCI_PY" pointer "$1" | cut -d' ' -f3; }
# sound_pointer TCI POINTER: POINTER names a blob of TCI that holds the SHA-256 the pointer gives
sound_pointer() {
  local name
  name=$(blob_of "$2")
  if [ ! -f "$1/blobs/$name" ]; then fail "$2 names blob $name, which does not exist"; return 0; fi
  [ "$(python3 "$TCI_PY" sha "$1/blobs/$name")" = "$(sha_of "$2")" ] || fail "blob $name does not hold its pointer's SHA-256"
}
# clean_store TCI: no save marker and no temporary file left in TCI
clean_store() {
  local left
  left=$(find "$1" -name '*.writing' -o -name '*.tmp' | head -n 3)
  [ -z "$left" ] || fail "left in the store: $left"
}
# settle: waits until every file written so far has a settled stamp (Lake's general bound: its status-change time more
# than 2 s before the stat)
settle() { sleep 2.2; }
# need_seed: once per slice, a cold build of lean3 on an empty store (work/seed), whose index the rows copy
need_seed() {
  [ -f "$W/seed/done" ] && return 0
  mkdir -p "$W/seed"
  lean3 "$W/seed/ws"
  lk "$W/seed/ws" "$W/seed/cache" seed
  touch "$W/seed/done"
}
SEED_TCI() { tci_of "$W/seed/cache"; }
# store_copy NAME: a Lake cache work/NAME/cache whose usage store holds a copy of the seed's `tci/` and nothing else
store_copy() {
  local c=$W/$1/cache
  mkdir -p "$c/usage/v1"
  cp -a "$(SEED_TCI)" "$c/usage/v1/"
  echo "$c"
}
# put_blob TCI FILE: FILE moved into TCI's blobs under its SHA-256, and TCI's one pointer pointed at it with no stamp
put_blob() {
  local sha p
  sha=$(python3 "$TCI_PY" sha "$2")
  mv "$2" "$1/blobs/$sha"
  p=$(the_pointer "$1")
  python3 "$TCI_PY" point "$p" "$sha"
  echo "$sha"
}
median3() { printf '%s\n' "$@" | sort -n | sed -n 2p; }

## The rows

row_cold() {
  need_seed
  built seed || return 0
  local tci p n
  tci=$(SEED_TCI)
  has seed "toolchain index: none stored for this toolchain and Lake"
  has seed "toolchain index: saved $tci/blobs/"
  read -r n _ < <(python3 "$TCI_PY" counts "$W/seed.out" || true)
  [ "${n:-0}" -ge 100 ] || fail "the cold build saved ${n:-no} toolchain records, not the closure of Lean"
  p=$(the_pointer "$tci") || return 0
  sound_pointer "$tci" "$p"
  # the save hashed the blob only once its stamp had settled, and the pointer holds that stamp: the next build maps the
  # blob without hashing it (`row_mapped_unhashed`)
  python3 "$TCI_PY" stamp-is-stat "$p" "$tci/blobs/$(blob_of "$p")" || fail "the pointer written just now holds no stamp of its blob"
  python3 "$TCI_PY" stamp-settled "$p" || fail "the pointer's stamp had not settled when the save hashed the blob"
  [ "$(find "$tci/blobs" -type f | wc -l)" = 1 ] || fail "the cold build left $(find "$tci/blobs" -type f | wc -l) blobs"
  [ -n "$(find "$tci/lake" -name '*.json')" ] || fail "no hash record of Lake's mapped files in $tci/lake"
  clean_store "$tci"
}

# The build after a save maps the blob without hashing it: the save kept the blob's settled stamp in the pointer, so the
# next build finds that stamp and writes no pointer (a hash of the blob would write it again, with the stamp it took).
# A build of another checkout on the seed's store, which decides (its modules are new to the store) and so maps the
# index, and saves nothing (it indexes no toolchain view the seed did not)
row_mapped_unhashed() {
  need_seed
  built seed || return 0
  local tci p before after
  tci=$(SEED_TCI)
  p=$(the_pointer "$tci") || return 0
  before=$(stat -c '%i %Y %y' "$p")
  lean3 "$W/mu/ws" 20
  lk "$W/mu/ws" "$W/seed/cache" mu
  built mu || return 0
  has mu "toolchain index: mapped $tci/blobs/$(blob_of "$p")"
  hasnt mu "toolchain index: saved"
  after=$(stat -c '%i %Y %y' "$p")
  [ "$before" = "$after" ] || fail "the build wrote the pointer again ($before, then $after): it hashed the blob"
}

row_equal_verify() {
  need_seed
  local c tci p blob
  c=$(store_copy ev)
  tci=$(tci_of "$c")
  settle
  verify "" "$W/seed/ws" "$c" ev
  verified ev 0 "verified: "
  local saved mapped last
  saved=$(python3 "$TCI_PY" counts "$W/seed.out")
  mapped=$(sed -n 's/^index: .* (\([0-9]*\) records, \([0-9]*\) views)$/\1 \2/p' "$W/ev.vout")
  [ "$saved" = "$mapped" ] || fail "verify mapped '$mapped' records and views, the seed saved '$saved'"
  last=$(tail -n 1 "$W/ev.vout")
  if [[ ! "$last" =~ ^verified:\ ([0-9]+)\ views,\ ([0-9]+)\ contributors,\ ([0-9]+)\ declarer\ counts,\ 0\ differences$ ]] ||
      [ "${BASH_REMATCH[1]}" != "${saved#* }" ] || [ "${BASH_REMATCH[2]}" -lt 1000 ] || [ "${BASH_REMATCH[3]}" -lt 100 ]; then
    fail "verify's last line: '$last'"
  fi
  [ "$(wc -l < "$W/ev.vout")" = 2 ] || { fail "verify listed differences:"; head -n 10 "$W/ev.vout"; }
  p=$(the_pointer "$tci") || return 0
  python3 "$TCI_PY" stamp-is-stat "$p" "$tci/blobs/$(blob_of "$p")" ||
    fail "verify mapped a settled blob and did not keep its stamp in the pointer"
  # control: an index with one fault of each kind verify lists, each of which it must name
  blob=$tci/blobs/$(blob_of "$p")
  lean --run "$HERE/forge.lean" faults "$blob" "$W/ev.forged" > "$W/ev.forge" 2>&1 || { fail "forge.lean failed:"; cat "$W/ev.forge"; return 0; }
  put_blob "$tci" "$W/ev.forged" > /dev/null
  settle
  verify "" "$W/seed/ws" "$c" ev-faults
  verified ev-faults 1 "verified: "
  grep -qE ' 4 differences$' "$W/ev-faults.vout" || fail "verify counted $(tail -n 1 "$W/ev-faults.vout") for 4 faults"
  local f
  while read -r _ kind rest; do
    case $kind in
      view:) f="extra: view $rest names no view of this format" ;;
      declarers:) f="declarers: $rest" ;;
      *) f="$kind $rest " ;;
    esac
    grep -qF -- "$f" "$W/ev-faults.vout" || fail "verify did not name the fault '$f'"
  done < <(grep '^fault ' "$W/ev.forge")
  [ "$(grep -c '^fault ' "$W/ev.forge")" = 4 ] || fail "forge.lean made $(grep -c '^fault ' "$W/ev.forge") faults, not 4"
}

# The decision sequence of qpkg in two workspaces: Q1 with the seed's index stored, Q2 with no stored index at any of
# its builds (its `tci/` removed before each). Step 1 builds everything; step 2 edits Q.Z's docstring, adds a constant
# to Q.A and a public constant to Q.MA, which no importer reads; step 3 changes Q.A's `a`, which Q.B reads.
qseq() {
  [ -f "$W/q/done" ] && return 0
  local c1 c2 s q
  mkdir -p "$W/q"
  c1=$(store_copy q1)
  c2=$W/q2/cache
  qpkg "$W/q1/ws"
  qpkg "$W/q2/ws"
  for s in 1 2 3; do
    for q in q1 q2; do
      case $s in
        2)
          printf 'import Lean\n/-- the probe'"'"'s import, its docstring edited -/\ndef Q.z : Nat := 1\n' > "$W/$q/ws/Q/Z.lean"
          printf 'import Lean\ndef a : Nat := 1\ndef unrelatedA : Nat := 0\ndef unrelatedA2 : Nat := 2\n' > "$W/$q/ws/Q/A.lean"
          printf 'module\npublic import Lean\npublic def ma : Nat := 1\npublic def ma2 : Nat := 2\n' > "$W/$q/ws/Q/MA.lean" ;;
        3) printf 'import Lean\ndef a : Nat := 2\ndef unrelatedA : Nat := 0\ndef unrelatedA2 : Nat := 2\n' > "$W/$q/ws/Q/A.lean" ;;
      esac
    done
    settle
    rm -rf "$(tci_of "$c2")"
    lk "$W/q1/ws" "$c1" "q1-$s" LAKE_USAGE_DECISIONS="$W/q1-$s.dec"
    lk "$W/q2/ws" "$c2" "q2-$s" LAKE_USAGE_DECISIONS="$W/q2-$s.dec"
    for q in q1 q2; do touch "$W/$q-$s.dec"; python3 "$TCI_PY" decisions "$W/$q-$s.dec" > "$W/$q-$s.rows"; done
  done
  touch "$W/q/done"
}

row_equal_decisions() {
  need_seed
  qseq
  local s q
  for s in 1 2 3; do
    for q in q1 q2; do built "$q-$s" || return 0; done
    has "q1-$s" "toolchain index: mapped"
    has "q2-$s" "toolchain index: none stored for this toolchain and Lake"
    for q in q1 q2; do
      [ "$(python3 "$TCI_PY" selfchecks "$W/$q-$s.dec")" = 0 ] ||
        { fail "$q step $s: a self-check found a difference:"; grep '"selfCheck"' "$W/$q-$s.dec" | head -n 3; }
    done
    if ! diff "$W/q1-$s.rows" "$W/q2-$s.rows" > "$W/q-$s.diff"; then
      fail "step $s: the decisions with the stored index (<) differ from those without (>):"
      head -n 20 "$W/q-$s.diff"
    fi
    [ -s "$W/q1-$s.rows" ] || fail "step $s made no decision, so it compared nothing"
  done
  echo "decisions with the stored index, step 2:"
  cat "$W/q1-2.rows"
  grep -q '"module": "Q.B".*"verdict": "keep"' "$W/q1-2.rows" || fail "step 2 did not keep Q.B, so no keep was compared"
  grep -q '"module": "Q.B".*"rule": "question"' "$W/q1-3.rows" ||
    fail "step 3 did not compile Q.B for a changed answer, so no changed answer was compared"
}

row_equal_probe() {
  need_seed
  qseq
  local n
  built q1-1 || return 0
  has q1-1 "probed "
  has q1-1 "toolchain index: mapped"
  # Q.W's compile in step 1 was self-checked against the stored index: every recorded answer, none differing
  grep -q '"module": "Q.W"' "$W/q1-1.rows" || fail "step 1 made no decision of Q.W"
  ! grep -q '"module": "Q.W".*"record": "selfCheck"' "$W/q1-1.rows" ||
    fail "Q.W's self-check found an answer of the stored index that differs from its compile's"
  n=$(sed -n 's/.*"module": "Q.W".*"questions": \([0-9]*\).*"verdict": "keep".*/\1/p' "$W/q1-2.rows")
  echo "Q.W kept in step 2 with ${n:-no} questions holding"
  [ "${n:-0}" -ge 10000 ] || fail "Q.W was not kept on at least 10000 questions in step 2 ('${n:-}')"
  grep -q '"module": "Q.W".*"verdict": "keep"' "$W/q2-2.rows" || fail "without a stored index Q.W was not kept in step 2"
}

# reject_build NAME C: a fresh lean3 workspace built against the store C, which must reject the stored blob for WHY,
# save a new one, and map that one in the next build
reject_build() {
  local name=$1 c=$2 why=$3 tci p
  tci=$(tci_of "$c")
  lean3 "$W/$name/ws"
  lk "$W/$name/ws" "$c" "$name-b1"
  built "$name-b1" || return 0
  has "$name-b1" "$why"
  has "$name-b1" "toolchain index: saved"
  hasnt "$name-b1" "toolchain index: mapped"
  p=$(the_pointer "$tci") || return 0
  sound_pointer "$tci" "$p"
  settle
  lean3_edit "$W/$name/ws" 7
  lk "$W/$name/ws" "$c" "$name-b2"
  built "$name-b2" || return 0
  has "$name-b2" "toolchain index: mapped $tci/blobs/$(blob_of "$p")"
  hasnt "$name-b2" "toolchain index: saved"
  clean_store "$tci"
}

row_reject_tamper() {
  need_seed
  local c tci p
  c=$(store_copy rt)
  tci=$(tci_of "$c")
  p=$(the_pointer "$tci") || return 0
  python3 "$TCI_PY" flip "$tci/blobs/$(blob_of "$p")"
  settle
  verify "" "$W/seed/ws" "$c" rt
  verified rt 2 "is missing or does not hold the SHA-256 its pointer names"
  reject_build rt "$c" "is missing or does not hold the SHA-256 its pointer names; the build indexes the records and saves a new one"
}

row_reject_missing() {
  need_seed
  local c tci p
  c=$(store_copy rm)
  tci=$(tci_of "$c")
  p=$(the_pointer "$tci") || return 0
  rm "$tci/blobs/$(blob_of "$p")"
  verify "" "$W/seed/ws" "$c" rm
  verified rm 2 "is missing or does not hold the SHA-256 its pointer names"
  reject_build rm "$c" "is missing or does not hold the SHA-256 its pointer names; the build indexes the records and saves a new one"
}

# the index of another key under this key's pointer: the header the blob holds (`ToolchainIndex.key`) differs
row_reject_key() {
  need_seed
  local c tci p other
  c=$(store_copy rk)
  tci=$(tci_of "$c")
  p=$(the_pointer "$tci") || return 0
  other=$(printf 'another toolchain' | sha256sum | cut -d' ' -f1)
  lean --run "$HERE/forge.lean" rekey "$tci/blobs/$(blob_of "$p")" "$W/rk.forged" "$other" > "$W/rk.forge" 2>&1 ||
    { fail "forge.lean failed:"; cat "$W/rk.forge"; return 0; }
  put_blob "$tci" "$W/rk.forged" > /dev/null
  settle
  verify "" "$W/seed/ws" "$c" rk
  verified rk 2 "holds the index of another key"
  reject_build rk "$c" "holds the index of another key; the build indexes the records and saves a new one"
}

# a region of another format: the version byte of the blob's region header (byte 5, after the magic `olean`) changed
row_reject_format() {
  need_seed
  local c tci p
  c=$(store_copy rf)
  tci=$(tci_of "$c")
  p=$(the_pointer "$tci") || return 0
  cp "$tci/blobs/$(blob_of "$p")" "$W/rf.blob"
  python3 "$TCI_PY" setbyte "$W/rf.blob" 5 0x7f
  put_blob "$tci" "$W/rf.blob" > /dev/null
  settle
  verify "" "$W/seed/ws" "$c" rf
  verified rf 2 "could not be mapped"
  grep -qF "incompatible header" "$W/rf.vout" || fail "verify did not reject the region's header: $(cat "$W/rf.vout")"
  reject_build rf "$c" "could not be mapped ("
}

# Unreferenced blobs: a save removes each blob no pointer names that is older than an hour, and keeps younger ones (a
# build that read a pointer just before it moved may be about to map its blob)
row_gc() {
  need_seed
  local c tci p old young
  c=$(store_copy gc)
  tci=$(tci_of "$c")
  p=$(the_pointer "$tci") || return 0
  old=$(printf 'old' | sha256sum | cut -d' ' -f1)
  young=$(printf 'young' | sha256sum | cut -d' ' -f1)
  printf 'old' > "$tci/blobs/$old"
  printf 'young' > "$tci/blobs/$young"
  touch -d '2 hours ago' "$tci/blobs/$old"
  touch -d '10 minutes ago' "$tci/blobs/$young"
  rm "$p"
  lean3 "$W/gc/ws"
  lk "$W/gc/ws" "$c" gc
  built gc || return 0
  has gc "toolchain index: none stored for this toolchain and Lake"
  has gc "toolchain index: saved"
  [ ! -e "$tci/blobs/$old" ] || fail "an unnamed blob two hours old was not removed"
  [ -e "$tci/blobs/$young" ] || fail "an unnamed blob ten minutes old was removed"
  p=$(the_pointer "$tci") || return 0
  sound_pointer "$tci" "$p"
}

# A pointer's stamp settled at an earlier map; then the blob is rewritten in place with its size, inode and modification
# time kept: only its status-change time moves, and the build must hash it again and reject it
row_stamp_rewrite() {
  need_seed
  local c tci p out
  c=$(store_copy sr)
  tci=$(tci_of "$c")
  settle
  verify "" "$W/seed/ws" "$c" sr-before
  verified sr-before 0 "verified: "
  p=$(the_pointer "$tci") || return 0
  python3 "$TCI_PY" stamp-is-stat "$p" "$tci/blobs/$(blob_of "$p")" || { fail "no settled stamp in the pointer to start from"; return 0; }
  out=$(python3 "$TCI_PY" flip "$tci/blobs/$(blob_of "$p")" --keep-mtime) || { fail "$out"; return 0; }
  settle
  verify "" "$W/seed/ws" "$c" sr
  verified sr 2 "is missing or does not hold the SHA-256 its pointer names"
  reject_build sr "$c" "is missing or does not hold the SHA-256 its pointer names; the build indexes the records and saves a new one"
}

# A blob written moments ago (its first 4096 bytes rewritten in place with the same bytes, every 0.1 s while the build
# runs) has no settled stamp: the build maps nothing and saves nothing, and maps it once the writes stop
row_stamp_fresh() {
  need_seed
  local c tci p sha pid
  c=$(store_copy sf)
  tci=$(tci_of "$c")
  settle
  verify "" "$W/seed/ws" "$c" sf-before
  verified sf-before 0 "verified: "
  p=$(the_pointer "$tci") || return 0
  sha=$(blob_of "$p")
  python3 "$TCI_PY" rewrite-same "$tci/blobs/$sha" &
  pid=$!
  sleep 0.3
  verify "" "$W/seed/ws" "$c" sf
  lean3 "$W/sf/ws"
  lk "$W/sf/ws" "$c" sf-b1
  kill "$pid"
  wait "$pid" 2> /dev/null || true
  verified sf 2 "has not settled; nothing is verified"
  built sf-b1 || return 0
  has sf-b1 "toolchain index: $tci/blobs/$sha has not settled; the build indexes the records"
  hasnt sf-b1 "toolchain index: mapped"
  hasnt sf-b1 "toolchain index: saved"
  [ "$(blob_of "$p")" = "$sha" ] || fail "the build moved the pointer while its blob had not settled"
  [ "$(find "$tci/blobs" -type f | wc -l)" = 1 ] || fail "the build saved a blob while the stored one had not settled"
  settle
  lean3_edit "$W/sf/ws" 8
  lk "$W/sf/ws" "$c" sf-b2
  built sf-b2 || return 0
  has sf-b2 "toolchain index: mapped $tci/blobs/$sha"
}

# watch_start TCI LOG / watch_stop: the write rule's watcher (`watch.py`) over TCI and its subdirectories, which must
# exist first
watch_start() {
  mkdir -p "$1/blobs" "$1/lake"
  python3 "$HERE/watch.py" run "$2" "$1" "$1/blobs" "$1/lake" &
  WATCH_PID=$!
  local i
  for i in $(seq 100); do [ -s "$2" ] && return 0; sleep 0.05; done
  fail "the watcher did not start"
}
watch_stop() { kill "$WATCH_PID"; wait "$WATCH_PID" 2> /dev/null || true; }

# Two builds at once in one checkout on an empty store: the build lock orders them, both finish, exactly one blob and
# one pointer result, and the second build maps the first one's blob or, while it has not settled, indexes the records
# itself and saves nothing
row_concurrent_one() {
  local c tci p1 p2 saved
  c=$W/c1/cache
  tci=$(tci_of "$c")
  lean3 "$W/c1/ws"
  watch_start "$tci" "$W/c1.watch"
  lk "$W/c1/ws" "$c" c1-a &
  p1=$!
  lk "$W/c1/ws" "$c" c1-b &
  p2=$!
  wait "$p1" "$p2"
  watch_stop
  built c1-a || return 0
  built c1-b || return 0
  saved=$(cat "$W/c1-a.out" "$W/c1-b.out" | grep -cF "toolchain index: saved" || true)
  [ "$saved" = 1 ] || fail "$saved of the two builds saved, not 1"
  for b in c1-a c1-b; do
    if ! grep -qF "toolchain index: saved" "$W/$b.out" && ! grep -qE "toolchain index: (mapped|.* has not settled)" "$W/$b.out"; then
      fail "$b neither saved nor used the saved index: $(grep -F 'toolchain index' "$W/$b.out")"
    fi
  done
  p1=$(the_pointer "$tci") || return 0
  sound_pointer "$tci" "$p1"
  [ "$(find "$tci/blobs" -type f | wc -l)" = 1 ] || fail "$(find "$tci/blobs" -type f | wc -l) blobs, not 1"
  clean_store "$tci"
  python3 "$HERE/watch.py" judge "$W/c1.watch" || fail "the store's write rule (above)"
}

# Two builds at once in two checkouts that share an empty store: both finish; at most one saves while the other holds
# the save marker; one pointer names a sound blob, and a blob no pointer names is one a build saved just now
row_concurrent_two() {
  local c tci p1 p2 p b
  c=$W/c2/cache
  tci=$(tci_of "$c")
  lean3 "$W/c2/ws1"
  lean3 "$W/c2/ws2" 100
  watch_start "$tci" "$W/c2.watch"
  lk "$W/c2/ws1" "$c" c2-a &
  p1=$!
  lk "$W/c2/ws2" "$c" c2-b &
  p2=$!
  wait "$p1" "$p2"
  watch_stop
  built c2-a || return 0
  built c2-b || return 0
  for b in c2-a c2-b; do
    has "$b" "toolchain index: none stored for this toolchain and Lake"
    grep -qE "toolchain index: (saved|another build is saving it; not saved)" "$W/$b.out" ||
      fail "$b neither saved nor met the other's save"
  done
  grep -qF "toolchain index: saved" "$W/c2-a.out" "$W/c2-b.out" || fail "neither build saved"
  p=$(the_pointer "$tci") || return 0
  sound_pointer "$tci" "$p"
  [ "$(find "$tci/blobs" -type f | wc -l)" -le 2 ] || fail "$(find "$tci/blobs" -type f | wc -l) blobs from two saves"
  clean_store "$tci"
  python3 "$HERE/watch.py" judge "$W/c2.watch" || fail "the store's write rule (above)"
  settle
  lean3 "$W/c2/ws3" 200
  lk "$W/c2/ws3" "$c" c2-c
  built c2-c || return 0
  has c2-c "toolchain index: mapped $tci/blobs/$(blob_of "$p")"
}

# The write rule: every file of `tci/` at its final name (a blob, a pointer, a hash record) is renamed there whole, never
# written in place: as the watcher sees a cold save, and as hard links show when a rejection replaces a pointer and a
# damaged blob of the same name
row_write_rule() {
  local c tci p blob sha
  c=$W/wr/cache
  tci=$(tci_of "$c")
  lean3 "$W/wr/ws"
  watch_start "$tci" "$W/wr.watch"
  lk "$W/wr/ws" "$c" wr-a
  watch_stop
  built wr-a || return 0
  python3 "$HERE/watch.py" judge "$W/wr.watch" || fail "the store's write rule (above)"
  p=$(the_pointer "$tci") || return 0
  sha=$(blob_of "$p")
  blob=$tci/blobs/$sha
  ln "$p" "$W/wr.pointer.held"
  ln "$blob" "$W/wr.blob.held"
  python3 "$TCI_PY" flip "$blob"
  cp "$blob" "$W/wr.blob.damaged"
  settle
  watch_start "$tci" "$W/wr2.watch"
  lean3_edit "$W/wr/ws" 9
  lk "$W/wr/ws" "$c" wr-b
  watch_stop
  built wr-b || return 0
  has wr-b "toolchain index: saved"
  python3 "$HERE/watch.py" judge "$W/wr2.watch" || fail "the store's write rule (above)"
  [ "$(stat -c %i "$p")" != "$(stat -c %i "$W/wr.pointer.held")" ] || fail "the pointer was written in place"
  [ "$(blob_of "$W/wr.pointer.held")" = "$sha" ] || fail "the pointer's old file changed"
  cmp -s "$W/wr.blob.held" "$W/wr.blob.damaged" || fail "the damaged blob's file was written in place"
  # a save of the same bytes replaces the damaged file at that name; one of other bytes leaves it there, unnamed
  if [ "$(blob_of "$p")" = "$sha" ] && [ "$(stat -c %i "$blob")" = "$(stat -c %i "$W/wr.blob.held")" ]; then
    fail "the pointer names the damaged blob's file again"
  fi
  sound_pointer "$tci" "$p"
}

# The key binds the bytes of every file mapped into the Lake process: a library a build maps (a copy of one Lake links,
# preloaded) replaced at its path after the build started gives no key, and the build maps and saves nothing; the same
# copy left in place gives the key of the same bytes, whose index the build maps
row_key_code() {
  need_seed
  local c tci p lib copy pid i
  c=$(store_copy kc)
  tci=$(tci_of "$c")
  p=$(the_pointer "$tci") || return 0
  lib=$(ldd "$ROOT/bin/lake" | awk '$3 ~ /^\// && $1 ~ /^lib(m|z|dl|rt|pthread)\.so/ {print $3; exit}')
  [ -n "$lib" ] || { fail "UNKNOWN: Lake links no system library to preload a copy of: $(ldd "$ROOT/bin/lake" | tr '\n' ' ')"; return 0; }
  mkdir -p "$W/kc/lib"
  copy=$W/kc/lib/$(basename "$lib")
  cp "$lib" "$copy"
  settle
  lean3 "$W/kc/ws1"
  lk "$W/kc/ws1" "$c" kc-same LD_PRELOAD="$copy"
  built kc-same || return 0
  has kc-same "toolchain index: mapped $tci/blobs/$(blob_of "$p")"
  # a workspace with a `lakefile.lean`, which the build elaborates before it reads the key, so that the copy is replaced
  # after the loader mapped it and before Lake reads its maps
  mkdir -p "$W/kc/ws2/P"
  printf 'import Lake\nopen Lake DSL\npackage p\n@[default_target] lean_lib P where\n  globs := #[.submodules `P]\n' \
    > "$W/kc/ws2/lakefile.lean"
  printf 'import Lean\ndef x := 1\n' > "$W/kc/ws2/P/M.lean"
  (cd "$W/kc/ws2" && exec env LD_PRELOAD="$copy" LAKE_CACHE_DIR="$c" "$LAKE" build -v > "$W/kc-replaced.out" 2>&1) &
  pid=$!
  for i in $(seq 500); do grep -qF "$copy" "/proc/$pid/maps" 2> /dev/null && break; sleep 0.01; done
  cp "$lib" "$copy.new"
  mv -f "$copy.new" "$copy"
  if wait "$pid"; then echo 0; else echo $?; fi > "$W/kc-replaced.rc"
  built kc-replaced || return 0
  local nokey='toolchain index: no key \(.*(no file at its path is the mapped object|the mapped file changed while it was hashed)\)'
  if ! grep -qE "$nokey" "$W/kc-replaced.out"; then
    fail "a build whose preloaded library was replaced got a key: $(grep -F 'toolchain index' "$W/kc-replaced.out")"
  fi
  hasnt kc-replaced "toolchain index: mapped"
  hasnt kc-replaced "toolchain index: saved"
  [ "$(pointers "$tci" | wc -l)" = 1 ] || fail "the build with no key wrote a pointer"
}

# Row 3: a toolchain with another compiler (bin/lean changed, then steps 2 to 5 of the toolchain build, which stamp
# and read back every record) has another key: a build with it saves its own index beside the first, and each
# toolchain then maps its own
row_digest() {
  need_seed
  local tc=$W/digest/tc c tci p0 sha0
  c=$(store_copy digest)
  tci=$(tci_of "$c")
  p0=$(the_pointer "$tci") || return 0
  sha0=$(blob_of "$p0")
  shadow "$tc"
  printf 'usageToolchainIndex: another compiler\n' >> "$tc/bin/lean"
  if ! python3 "$REPO/script/usage/compiler-digest.py" build "$tc" --githash "$(lean --githash)" --run-lean \
      --sources "$REPO/src" --sources "$REPO/src/lake" > "$W/digest-steps.log" 2>&1; then
    fail "the toolchain build's steps 2 to 5 failed:"
    tail -n 20 "$W/digest-steps.log"
    return 0
  fi
  [ "$(cat "$tc/lib/lean/compiler-digest")" != "$(cat "$ROOT/lib/lean/compiler-digest")" ] ||
    { fail "the changed compiler has the same compiler digest"; return 0; }
  lean3 "$W/digest/ws"
  lkt "$tc/bin" "$W/digest/ws" "$c" digest-b1
  built digest-b1 || return 0
  has digest-b1 "toolchain index: none stored for this toolchain and Lake"
  has digest-b1 "toolchain index: saved"
  [ "$(pointers "$tci" | wc -l)" = 2 ] || fail "$(pointers "$tci" | wc -l) pointers, not one per toolchain"
  [ "$(blob_of "$p0")" = "$sha0" ] || fail "the other compiler's build moved the first toolchain's pointer"
  settle
  lean3_edit "$W/digest/ws" 3
  lkt "$tc/bin" "$W/digest/ws" "$c" digest-b2
  built digest-b2 || return 0
  has digest-b2 "toolchain index: mapped"
  hasnt digest-b2 "toolchain index: mapped $tci/blobs/$sha0"
  lean3 "$W/digest/ws0"
  lk "$W/digest/ws0" "$c" digest-b3
  built digest-b3 || return 0
  has digest-b3 "toolchain index: mapped $tci/blobs/$sha0"
  verify "$tc/bin" "$W/digest/ws" "$c" digest
  verified digest 0 "verified: "
}

# shadow DIR: a copy at DIR of the toolchain under test (its `bin`, `lib` but `lib/temp`, `include` and `share`), but its
# `.verified` file, which the copy's admission writes anew. The bytes are copied: a hard link would change the status-
# change time of every file of the toolchain under test, which other tests running now use.
shadow() {
  local d
  mkdir -p "$1"
  for d in bin lib include share; do
    if [ -d "$ROOT/$d" ]; then tar -C "$ROOT" --exclude=lib/temp -cf - "$d" | tar -C "$1" -xf -; fi
  done
  rm -f "$1/lib/lean/compiler-digest.verified"
}

# The key binds the manifest's projection of the records: a toolchain copy where one record outside every fixture's
# closure (a Lake module's) has other bytes, and the manifest says so, has another key, though its compiler digest and
# Lake's code are the same
row_projection() {
  need_seed
  local tc=$W/projection/tc c tci rel
  c=$(store_copy projection)
  tci=$(tci_of "$c")
  shadow "$tc"
  rel=$(awk -F'\t' '$3 ~ /^lib\/lean\/Lake\/.*\.qcontrib$/ {print $3; exit}' "$ROOT/lib/lean/compiler-digest.manifest")
  [ -n "$rel" ] || { fail "UNKNOWN: the manifest lists no record of a Lake module"; return 0; }
  python3 "$TCI_PY" flip "$tc/$rel"
  python3 "$TCI_PY" manifest-set "$tc" "$rel" "$(python3 "$TCI_PY" sha "$tc/$rel")" || return 0
  cmp -s "$tc/lib/lean/compiler-digest" "$ROOT/lib/lean/compiler-digest" || fail "the copy's compiler digest differs"
  cmp -s "$tc/bin/lake" "$ROOT/bin/lake" || fail "the copy's Lake differs"
  lean3 "$W/projection/ws"
  lkt "$tc/bin" "$W/projection/ws" "$c" projection
  built projection || return 0
  has projection "toolchain index: none stored for this toolchain and Lake"
  hasnt projection "toolchain index: mapped"
  has projection "toolchain index: saved"
  [ "$(pointers "$tci" | wc -l)" = 2 ] || fail "$(pointers "$tci" | wc -l) pointers, not one per toolchain"
}

# The same toolchain at another path (a copy of its files) has the same key: a build there maps the stored index, its
# self-checks agree with it, and `lake usage index verify` there finds no difference
row_moved() {
  need_seed
  local tc=$W/moved/tc c tci p
  c=$(store_copy moved)
  tci=$(tci_of "$c")
  p=$(the_pointer "$tci") || return 0
  shadow "$tc"
  settle
  lean3 "$W/moved/ws"
  lkt "$tc/bin" "$W/moved/ws" "$c" moved LAKE_USAGE_DECISIONS="$W/moved.dec"
  built moved || return 0
  has moved "toolchain index: mapped $tci/blobs/$(blob_of "$p")"
  touch "$W/moved.dec"
  [ "$(python3 "$TCI_PY" selfchecks "$W/moved.dec")" = 0 ] || fail "a self-check at the moved toolchain found a difference"
  verify "$tc/bin" "$W/moved/ws" "$c" moved
  verified moved 0 "verified: "
  grep -qE ' 0 differences$' "$W/moved.vout" || { fail "verify at the moved toolchain:"; head -n 5 "$W/moved.vout"; }
}

# cost_run BIN FX NAME: on a fresh copy of fixture FX (lean3 or mach) with an empty Lake cache, by the toolchain BIN: a
# cold build, three one-module edits of the leaf and three no-op builds; prints their times and writes the medians to
# work/NAME.edit and work/NAME.noop
cost_run() {
  local bin=$1 fx=$2 name=$3 ws=$W/$3/ws c=$W/$3/cache i e=() n=() j=()
  "$fx" "$ws"
  lkt "$bin" "$ws" "$c" "$name-cold"
  built "$name-cold" || return 1
  settle
  for i in 1 2 3; do
    if [ "$fx" = lean3 ]; then lean3_edit "$ws" "$i"; else mach_leaf "$ws" "$i"; fi
    lkt "$bin" "$ws" "$c" "$name-edit$i"
    built "$name-edit$i" || return 1
    e+=("$(cat "$W/$name-edit$i.ms")")
    j+=("$(grep -oE 'Built [A-Za-z.]+ \([0-9.]+m?s\)' "$W/$name-edit$i.out" | tr '\n' ' ')")
  done
  for i in 1 2 3; do
    lkt "$bin" "$ws" "$c" "$name-noop$i"
    built "$name-noop$i" || return 1
    n+=("$(cat "$W/$name-noop$i.ms")")
  done
  median3 "${e[@]}" > "$W/$name.edit"
  median3 "${n[@]}" > "$W/$name.noop"
  echo "cost: $name: cold $(cat "$W/$name-cold.ms") ms; one-module edits ${e[*]} ms (median $(cat "$W/$name.edit")); no-op builds ${n[*]} ms (median $(cat "$W/$name.noop"))"
  echo "cost: $name: the edits' module jobs: ${j[*]}"
}

# Row 1 on this toolchain alone (`cost_r24` holds its bound against r24): every warm build maps the stored index and
# saves nothing; a warm no-op build costs at most 2 s; and the stored index takes at least 2 s off a one-module edit:
# the same edit with `tci/` removed first (the build indexes the records) costs at least 2 s more. Prints each time,
# and a plain `lean` compile of the edited module beside them.
row_cost() {
  local fx name leaf i s e t=()
  for fx in lean3 mach; do
    name=cost-$fx
    cost_run "" "$fx" "$name" || continue
    has "$name-cold" "toolchain index: saved"
    for i in 1 2 3; do
      has "$name-edit$i" "toolchain index: mapped"
      hasnt "$name-edit$i" "toolchain index: saved"
      has "$name-noop$i" "toolchain index: mapped"
    done
    [ "$(cat "$W/$name.noop")" -le 2000 ] || fail "$fx: a warm no-op build took $(cat "$W/$name.noop") ms, over 2000"
    rm -rf "$(tci_of "$W/$name/cache")"
    if [ "$fx" = lean3 ]; then lean3_edit "$W/$name/ws" 4; else mach_leaf "$W/$name/ws" 4; fi
    lk "$W/$name/ws" "$W/$name/cache" "$name-unseeded"
    built "$name-unseeded" || continue
    has "$name-unseeded" "toolchain index: none stored for this toolchain and Lake"
    echo "cost: $name: the same edit with no stored index $(cat "$W/$name-unseeded.ms") ms"
    [ $(($(cat "$W/$name.edit") + 2000)) -le "$(cat "$W/$name-unseeded.ms")" ] ||
      fail "$fx: a warm one-module edit took $(cat "$W/$name.edit") ms, not 2 s under the same edit with no stored index"
    if [ "$fx" = lean3 ]; then leaf=P/M1.lean; else leaf=Linux/Model/Draft/Leaf.lean; fi
    t=()
    for i in 1 2 3; do
      s=$(date +%s%N)
      (cd "$W/$name/ws" && LEAN_PATH="$PWD/.lake/build/lib/lean" lean "$leaf" -o "$W/$name.plain.olean") > /dev/null
      e=$(date +%s%N)
      t+=($(((e - s) / 1000000)))
    done
    echo "cost: $name: plain lean compiles of $leaf ${t[*]} ms (median $(median3 "${t[@]}"))"
  done
}

# Row 1 against r24's Lake: TCI_BASELINE names an r24 toolchain (its root, a .tar.zst archive of it, or
# gs://BUCKET/OBJECT#GENERATION of the archive), TCI_BASELINE_GITHASH its `lean --githash`. With a warm store, a
# one-module edit and a no-op build each cost at most 2 s more than the same build at r24
row_cost_r24() {
  local b=${TCI_BASELINE:-} fx lean24 root
  if [ -z "$b" ]; then fail "UNKNOWN: TCI_BASELINE names no r24 toolchain, so nothing was compared"; return 0; fi
  if [[ "$b" == gs://* ]]; then
    python3 "$TCI_PY" fetch "$b" "$W/r24.tar.zst" || { fail "cannot fetch $b"; return 0; }
    b=$W/r24.tar.zst
  fi
  if [ -f "$b" ]; then
    mkdir -p "$W/r24"
    zstd -dc "$b" | tar -x -C "$W/r24"
    rm -f "$W/r24.tar.zst"
    b=$W/r24
  fi
  lean24=$(find "$b" -path '*/bin/lean' -type f | sort | sed -n 1p)
  [ -n "$lean24" ] || { fail "no bin/lean under $b"; return 0; }
  root=$(dirname "$(dirname "$lean24")")
  if [ -n "${TCI_BASELINE_GITHASH:-}" ] && [ "$("$lean24" --githash)" != "$TCI_BASELINE_GITHASH" ]; then
    fail "the baseline's lean --githash is $("$lean24" --githash), not $TCI_BASELINE_GITHASH"
    return 0
  fi
  echo "cost: r24 toolchain $root, lean --githash $("$lean24" --githash)"
  for fx in lean3 mach; do
    cost_run "" "$fx" "r24new-$fx" || continue
    cost_run "$root/bin" "$fx" "r24old-$fx" || continue
    for m in edit noop; do
      local new old
      new=$(cat "$W/r24new-$fx.$m")
      old=$(cat "$W/r24old-$fx.$m")
      echo "cost: $fx $m: $new ms with the warm store, $old ms at r24 (difference $((new - old)) ms, bound 2000)"
      [ "$new" -le $((old + 2000)) ] || fail "$fx: a warm $m took $new ms, over r24's $old ms + 2000"
    done
  done
}

## The cases

# fail WHY: a check of the current row failed. It writes to standard error and marks the row in a file, so that a check
# inside a command substitution (`p=$(the_pointer …)`) still fails the row.
fail() { echo "FAILURE: $CASE: $*" >&2; : > "$W/failed-$CASE"; }
failed=()
for CASE in $CASES; do
  echo "=== $CASE"
  if ! declare -F "row_$CASE" > /dev/null; then fail "no such row"; failed+=("$CASE"); continue; fi
  rm -f "$W/failed-$CASE"
  set +e
  (
    set -eE
    trap 'echo "error at line $LINENO: $BASH_COMMAND" >&2' ERR
    "row_$CASE"
  )
  r=$?
  set -e
  [ "$r" = 0 ] || echo "FAILURE: $CASE: stopped by an unexpected error (exit $r), above" >&2
  if [ "$r" != 0 ] || [ -e "$W/failed-$CASE" ]; then failed+=("$CASE"); fi
done
if [ -z "$CASES" ]; then
  echo "FAILURE: cases: UNKNOWN: no row was named, so nothing was checked"
  exit 1
fi
if [ ${#failed[@]} -gt 0 ]; then
  echo "FAILURE: cases failing: ${failed[*]}"
  exit 1
fi
echo "all rows pass: $CASES"
