set -euo pipefail

# Elan configuration

ELAN=${ELAN:-elan}
echo "ELAN=$ELAN"

# Lake configuration

LAKE=${LAKE:-lake}
echo "LAKE=$LAKE"

# A suite that leaves `LAKE_CACHE_DIR` unset gets a default cache root of its own (`$XDG_CACHE_HOME/lake`), so that
# suites running at once never keep from each other's usage store entries or restore each other's artifacts: an
# identity holds no path, so two suites' identical fixture modules would share entries in `~/.cache/lake`. The
# workspaces of one suite share it, as they shared the user's, and a script the suite runs that sources this file again
# keeps it.
if [ -z "${LAKE_CACHE_DIR+set}" ] && [[ "${XDG_CACHE_HOME:-}" != */lake-test-cache.* ]]; then
  XDG_CACHE_HOME=$(mktemp -d "${TMPDIR:-/tmp}/lake-test-cache.XXXXXX")
  export XDG_CACHE_HOME
fi
echo "XDG_CACHE_HOME=${XDG_CACHE_HOME:-}"

# Platform-specific configuration

OS="${OS:-}"
echo "OS=$OS"

UNAME="`uname`"
echo "UNAME=$UNAME"

if [ "$OS" = Windows_NT ]; then
LIB_PREFIX=
SHARED_LIB_EXT=dll
elif [ "$UNAME" = Darwin ]; then
LIB_PREFIX=lib
SHARED_LIB_EXT=dylib
else
LIB_PREFIX=lib
SHARED_LIB_EXT=so
fi

if [ "$UNAME" = Darwin ] || [ "$UNAME" = FreeBSD ]; then
  sed_i() { sed -i '' "$@"; }
  stat_ch() { stat -f %l -- "$1"; }
  TAIL=gtail
else
  sed_i() { sed -i "$@"; }
  stat_ch() { stat -c %h -- "$1"; }
  TAIL=tail
fi

if [ "$OS" = Windows_NT ]; then
  norm_path() { cygpath -u "$1";  }
else
  norm_path() { echo "$1";  }
fi
norm_dirname() { norm_path "$(dirname -- "$1")";  }

# hold_eval NAME -- a line of Lean that holds the compile of the module it is in, after the header has loaded the
# imports, while the build sets `LAKE_TEST_HOLD_AFTER=lake-test-hold-NAME=GATE` and GATE does not exist; `lean` first
# appends its process ID to `GATE.waiting` (see `LEAN_TEST_HOLD_AFTER` in the runtime). The line asks whether a file
# `lake-test-hold-NAME` exists beside `lean`: an observation under the toolchain, which the module's key covers, so
# that the module keeps its key (a gate file the module itself polled would leave it with none).
hold_eval() {
  printf '#eval show IO Unit from do discard ((← IO.appPath).withFileName "lake-test-hold-%s").pathExists\n' "$1"
}

# Copy the given paths into the ignored `work/` directory and `cd` into it, so that tests
# which mutate their inputs or initialize a Git repository leave the checked-in source tree
# untouched. The copies are made writable because `cp` propagates the source mode and CI
# runs the suite with tracked files read-only.
copy_to_work() {
  mkdir -p work
  cp -r "$@" work/
  chmod -R u+w work
  cd work
}

init_git() {
  echo "# initialize test repository"
  set -x
  git init
  git checkout -b master
  git config user.name test
  git config user.email test@example.com
  git add --all
  git commit -m "initial commit"
  set +x
}

# Test functions

test_cmd() {
  echo '$' "$@"
  if "$@" 2>&1; then
    return 0
  else
    rc=$?
    echo "Program exited with code $rc"
    return $rc
  fi
}

test_exp() {
  echo '$' test "$@"
  test "$@"
}

test_cmd_fails() {
  if test_cmd "$@"; then
    echo "FAILURE: Program unexpectedly succeeded"
    return 1
  else
    return 0
  fi
}

test_run() {
  echo '$' lake "$@"
  if "$LAKE" "$@" 2>&1; then
    return 0
  else
    rc=$?
    echo "Lake exited with code $rc"
    return $rc
  fi
}

test_fails() {
  if test_run "$@"; then
    echo "FAILURE: Lake unexpectedly succeeded"
    return 1
  else
    return 0
  fi
}

test_status() {
  expected=$1; shift
  if test_run "$@"; then rc=$?; else rc=$?; fi
  if [ $rc = $expected ]; then
    return 0
  else
    echo "FAILURE: Expected Lake to exit with code $expected."
    return 1
  fi
}

test_status_out() {
  expected_rc=$1; shift
  expected=$1; shift
  if lake_out "$@"; then rc=$?; else rc=$?; fi
  match_text "$expected" produced.out
  if [ $rc = $expected_rc ]; then
    return 0
  else
    echo "FAILURE: Expected Lake to exit with code $expected_rc."
    return 1
  fi
}

program_out() {
  echo '$' "$@"
  if "$@" >produced.out 2>&1; then
    cat produced.out
    return 0
  else
    rc=$?
    cat produced.out
    echo "Program exited with code $rc"
    return $rc
  fi
}

lake_out() {
  echo '$' lake "$@"
  if "$LAKE" "$@" >produced.out 2>&1; then
    cat produced.out
    return 0
  else
    rc=$?
    cat produced.out
    echo "Lake exited with code $rc"
    return $rc
  fi
}

match_text() {
  echo "? grep -F \"$1\""
  if grep --color -F -- "$1" $2; then
    return 0
  else
    echo "No match found"
    return 1
  fi
}

match_pat() {
  echo "? grep -E \"$1\""
  if grep --color -E -- "$1" $2; then
    return 0
  else
    echo "No match found"
    return 1
  fi
}


no_match_text() {
  echo "! grep -F \"$1\""
  if grep --color -F -- "$1" $2; then
    return 1
  else
    return 0
  fi
}

no_match_pat() {
  echo "! grep -E \"$1\""
  if grep --color -E -- "$1" $2; then
    return 1
  else
    return 0
  fi
}

test_out() {
  expected=$1; shift
  if lake_out "$@"; then rc=$?; else rc=$?; fi
  match_text "$expected" produced.out
  return $rc
}

test_out_pat() {
  expected=$1; shift
  if lake_out "$@"; then rc=$?; else rc=$?; fi
  match_pat "$expected" produced.out
  return $rc
}

test_cmd_out() {
  expected=$1; shift
  if program_out "$@"; then rc=$?; else rc=$?; fi
  match_text "$expected" produced.out
  return $rc
}

test_not_out() {
  expected=$1; shift
  if lake_out "$@"; then rc=$?; else rc=$?; fi
  no_match_text "$expected" produced.out
  return $rc
}

test_not_pat() {
  expected=$1; shift
  if lake_out "$@"; then rc=$?; else rc=$?; fi
  no_match_pat "$expected" produced.out
  return $rc
}

test_err() {
  expected=$1; shift
  if lake_out "$@"; then rc=$?; else rc=$?; fi
  if match_text "$expected" produced.out; then
    if [ $rc == 0 ]; then
      echo "FAILURE: Lake unexpectedly succeeded"
      return 1
    fi
  else
    return 1
  fi
}

test_maybe_err() {
  expected=$1; shift
  lake_out "$@" || true
  match_text "$expected" produced.out
}

check_diff_core() {
  expected=$1; actual=$2
  if diff -u --strip-trailing-cr "$expected" "$actual"; then
    cat "$actual"
    echo "Output matched expectations"
    return 0
  else
    return 1
  fi
}

check_diff() {
  expected=$1; actual=$2
  cat "$actual" > produced.out
  check_diff_core "$expected" produced.out
}

test_out_diff() {
  expected=$1; shift
  # We avoid a `.expected.out` name here so `lint.py` does not pick up these orphaned files
  cat "$expected" > produced.expected
  echo '$' lake "$@"
  if "$LAKE" "$@" >produced.out 2>&1; then rc=$?; else rc=$?; fi
  if check_diff_core produced.expected produced.out; then
    if [ $rc != 0 ]; then
      echo "FAILURE: Program exited with code $rc"
      return 1
    fi
  else
    if [ $rc != 0 ]; then
      echo "Program exited with code $rc"
    fi
    return 1
  fi
}

test_err_diff() {
  expected=$1; shift
  cat "$expected" > produced.expected
  echo '$' lake "$@"
  if "$LAKE" "$@" >produced.out 2>&1; then rc=$?; else rc=$?; fi
  if check_diff_core produced.expected produced.out; then
    if [ $rc == 0 ]; then
      echo "FAILURE: Lake unexpectedly succeeded"
      return 1
    fi
    echo "Lake exited with code $rc"
  else
    echo "Lake exited with code $rc"
    return 1
  fi
}


test_no_out() {
  if lake_out "$@"; then rc=$?; else rc=$?; fi
  diff produced.out /dev/null
  return $rc
}

test_no_stderr() {
  echo '$' lake "$@"
  if "$LAKE" "$@" 2>produced.out; then
    diff produced.out /dev/null
  else
    rc=$?
    cat produced.out
    echo "FAILURE: Lake exited with code $rc"
    return 1
  fi
}

test_cmd_eq() {
  expected=$1; shift
  echo '$' "$@"
  if "$@" >produced.out; then
    echo "? output \"`cat produced.out`\" = \"$expected\""
    if test "`cat produced.out`" = "$expected"; then
      return 0
    else
      return 1
    fi
  else
    rc=$?
    cat produced.out
    echo "FAILURE: Program exited with code $rc"
    return 1
  fi
}

test_eq() {
  expected=$1; shift
  echo '$' lake "$@"
  if "$LAKE" "$@" >produced.out; then
    echo "? output \"`cat produced.out`\" = \"$expected\""
    if test "`cat produced.out`" = "$expected"; then
      return 0
    else
      return 1
    fi
  else
    rc=$?
    cat produced.out
    echo "FAILURE: Lake exited with code $rc"
    return 1
  fi
}

# Usage-cutoff packs (`X.usepack`, `Lake.UsagePack`, `doc/dev/usepack.md`, format 3): the header line
# `lake-usepack 3 k=<e> w=<e> u=<e> v=<e>`, then the parts the pack holds, `k` (the `.usekey`), `w` (the key's importer
# views, `doc/dev/usekey.md`), `u` (the `.usage`) and `v` (the `.resolved`), in that order. An entry `<e>` is `<n>:<d>`
# for a part the pack holds, `<n>` its size in bytes and `<d>` the first 32 hex digits of its SHA-256; `<n>@<sha>` (`w`,
# `u` and `v` only) for a part the pack does not hold, which is the build service's blob with the SHA-256 `<sha>` (64
# hex digits) and size `<n>`; `-` for a part the module does not have.

# usepack_entry PACK PART: the header entry of part PART (k, w, u or v) of PACK on stdout (`-` if it has none); fails if
# PACK cannot be read.
usepack_entry() {
  local header w
  header=$(head -n 1 -- "$1") || return 1
  for w in $header; do
    case $w in "$2"=*) printf '%s\n' "${w#*=}"; return ;; esac
  done
  return 1
}

# usepack_ref PACK PART: the build service's digest `<sha>/<n>` of part PART of PACK, if the pack names the part by it
# instead of holding it; fails otherwise.
usepack_ref() {
  local e
  e=$(usepack_entry "$1" "$2") || return 1
  case $e in *@*) printf '%s/%s\n' "${e#*@}" "${e%%@*}" ;; *) return 1 ;; esac
}

# usepack_part PACK PART: the bytes of part PART (k, w, u or v) of PACK on stdout; fails if PACK does not have it. A part
# that PACK names by the build service's digest is read from the blob of that SHA-256 in the fake service's store
# FAKE_CAS (`fake_lean_remote.py`), which must hold it. (`tail` reads all that `head` writes, so a large part after
# PART never ends the pipe early with SIGPIPE under `pipefail`.)
usepack_part() {
  local pack=$1 want=$2 header off w tag n
  header=$(head -n 1 -- "$pack") || return 1
  off=$(( ${#header} + 1 ))
  for w in $header; do
    case $w in
      [kwuv]=*)
        tag=${w%%=*} n=${w#*=}
        if [ "$tag" = "$want" ]; then
          [ "$n" != - ] || return 1
          case $n in
            *@*)
              [ -n "${FAKE_CAS:-}" ] && [ -f "$FAKE_CAS/${n#*@}" ] || return 1
              [ "$(( $(wc -c < "$FAKE_CAS/${n#*@}") ))" = "${n%%@*}" ] || return 1
              cat -- "$FAKE_CAS/${n#*@}" ;;
            *)
              n=${n%%:*}
              head -c $((off + n)) -- "$pack" | tail -c "$n" ;;
          esac
          return
        fi
        case $n in -|*@*) ;; *) off=$((off + ${n%%:*})) ;; esac ;;
    esac
  done
  return 1
}

# usepack_has PACK PART: whether PACK exists and has part PART, held or named by the build service's digest.
usepack_has() {
  local e
  [ -f "$1" ] && e=$(usepack_entry "$1" "$2") && [ "$e" != - ]
}

# usepack_alone STEM...: each STEM.usepack exists, and no loose record (STEM.usage, STEM.resolved, STEM.usekey,
# STEM.usekeyviews, STEM.usekey.views) and no STEM.usepack.hash is beside it.
usepack_alone() {
  local stem ext
  for stem in "$@"; do
    echo "? usepack_alone $stem"
    if [ ! -f "$stem.usepack" ]; then echo "FAILURE: $stem.usepack does not exist"; return 1; fi
    for ext in usage resolved usekey usekeyviews usekey.views usepack.hash; do
      if [ -e "$stem.$ext" ]; then echo "FAILURE: $stem.$ext exists beside $stem.usepack"; return 1; fi
    done
  done
}

# usepack_write PACK K W U V: writes PACK of the parts K, W, U and V, each a file whose bytes the pack holds,
# `@<sha>/<n>` for a part it names by the build service's digest (W, U and V only), or `-` for a part it does not have,
# as a new file renamed over PACK, never through it (it can be a read-only link to a cache entry).
usepack_write() {
  local pack=$1 header="lake-usepack 3" tag f d
  local -a parts=("$2" "$3" "$4" "$5")
  local i=0
  for tag in k w u v; do
    f=${parts[$i]}
    case $f in
      -) header="$header $tag=-" ;;
      @*) d=${f#@}; header="$header $tag=${d#*/}@${d%%/*}" ;;
      *) header="$header $tag=$(( $(wc -c < "$f") )):$(sha256sum < "$f" | cut -c1-32)" ;;
    esac
    i=$((i + 1))
  done
  { printf '%s\n' "$header"; for f in "${parts[@]}"; do case $f in -|@*) ;; *) cat -- "$f" ;; esac; done; } > "$pack.tmp"
  mv -f -- "$pack.tmp" "$pack"
}

# usepack_set PACK PART FILE: rewrites PACK with part PART replaced by the bytes of FILE, or without it if FILE is `-`;
# a part named by the build service's digest stays so. A PACK that does not exist is made of that part alone.
usepack_set() {
  local pack=$1 part=$2 src=$3 t tag ref
  local -a files=()
  t=$(mktemp -d)
  for tag in k w u v; do
    if [ "$tag" = "$part" ]; then
      if [ "$src" = - ]; then files+=(-); else cat -- "$src" > "$t/$tag"; files+=("$t/$tag"); fi
    elif [ -f "$pack" ] && ref=$(usepack_ref "$pack" "$tag"); then
      files+=("@$ref")
    elif [ -f "$pack" ] && usepack_part "$pack" "$tag" > "$t/$tag"; then
      files+=("$t/$tag")
    else
      files+=(-)
    fi
  done
  usepack_write "$pack" "${files[@]}"
  rm -rf -- "$t"
}

# usepack_hold PACK: rewrites PACK with every part it names by the build service's digest held in it instead, read from
# the fake service's store FAKE_CAS (`usepack_part`), as a tool that copies packs to a machine without that service
# does (`doc/dev/usepack.md`, "Copying packs"). Fails if a blob is not there.
usepack_hold() {
  local pack=$1 t tag
  local -a files=()
  t=$(mktemp -d)
  for tag in k w u v; do
    if usepack_has "$pack" "$tag"; then
      usepack_part "$pack" "$tag" > "$t/$tag" || { rm -rf -- "$t"; return 1; }
      files+=("$t/$tag")
    else
      files+=(-)
    fi
  done
  usepack_write "$pack" "${files[@]}"
  rm -rf -- "$t"
}

# usage_decision FILE MODULE FIELD: FIELD of the last decision record (DECISION.json with `record` `decision`, one line
# per decision, the file `LAKE_USAGE_DECISIONS` names) in FILE whose `module` is MODULE, on stdout: a string as it is,
# any other value as compact JSON (`null` for null). `rule` prints as people read it: `uncacheable:<flag>` when the
# record's `flag` is set (`Lake.Usage.Rule.label`). A `selfCheck` record, a self-check's diagnostic, is no decision and
# is skipped. Prints UNKNOWN and fails when FILE cannot be read, holds no decision for MODULE, a record of MODULE has no
# `record` field (another format) or the decision has no FIELD, so that a check cannot pass on a decision that was never
# written.
usage_decision() {
  python3 - "$1" "$2" "$3" <<'EOF'
import json, sys
path, module, field = sys.argv[1:4]
try:
    with open(path, encoding="utf-8") as f:
        lines = [l for l in f.read().splitlines() if l.strip()]
except OSError as e:
    print(f"UNKNOWN: cannot read {path}: {e}")
    sys.exit(1)
found = None
for line in lines:
    record = json.loads(line)
    if record.get("module") != module:
        continue
    if "record" not in record:
        print(f"UNKNOWN: a record of {module} in {path} has no field record: {line}")
        sys.exit(1)
    if record["record"] == "decision":
        found = record
if found is None:
    print(f"UNKNOWN: no decision for {module} among the {len(lines)} records of {path}")
    sys.exit(1)
if field not in found:
    print(f"UNKNOWN: the decision for {module} in {path} has no field {field}")
    sys.exit(1)
value = found[field]
if field == "rule" and value is not None and found.get("flag") is not None:
    value = f"{value}:{found['flag']}"
print(value if isinstance(value, str) else json.dumps(value, separators=(",", ":"), sort_keys=True))
EOF
}

# usage_kept FILE MODULE: MODULE's last decision in FILE (`usage_decision`) keeps an entry. Prints the record otherwise.
usage_kept() {
  echo "? usage_kept $2 ($1)"
  if [ "$(usage_decision "$1" "$2" verdict)" = keep ]; then return 0; fi
  usage_decision_show "$1" "$2"
  return 1
}

# usage_compiled FILE MODULE [RULE [QUESTION]]: MODULE's last decision in FILE compiles, with rule RULE if given (such as
# `question`, `binding`, `uncacheable:sealed`), and a question that starts with QUESTION if given (such as
# `resolve T.f`, `const T.a`, `tables`). Prints the record otherwise.
usage_compiled() {
  echo "? usage_compiled $2 ${3:-} ${4:-} ($1)"
  local verdict rule question
  verdict=$(usage_decision "$1" "$2" verdict) || verdict=
  rule=$(usage_decision "$1" "$2" rule) || rule=
  question=$(usage_decision "$1" "$2" question) || question=
  if [ "$verdict" = compile ] && { [ -z "${3:-}" ] || [ "$rule" = "$3" ]; } &&
      { [ -z "${4:-}" ] || [[ $question == "$4"* ]]; }; then
    return 0
  fi
  usage_decision_show "$1" "$2"
  return 1
}

# usage_decision_show FILE MODULE: every decision record of MODULE in FILE, for a failed check's output.
usage_decision_show() {
  echo "decision records of $2 in $1:"
  grep -F "\"module\":\"$2\"" "$1" 2> /dev/null || echo "  (none)"
}

# usage_undecided FILE MODULE: FILE, a decision log the build opened (`LAKE_USAGE_DECISIONS`), holds no record of MODULE
# (its build ended before its decision, as when an import failed). Fails, printing UNKNOWN, when FILE does not exist.
usage_undecided() {
  echo "? usage_undecided $2 ($1)"
  if [ ! -f "$1" ]; then echo "UNKNOWN: no decision log $1"; return 1; fi
  if grep -qF "\"module\":\"$2\"" "$1"; then usage_decision_show "$1" "$2"; return 1; fi
}

# usage_store [ROOT]: the usage store (`usage/v1`) that a build of the workspace ROOT (default `.`) uses, in the cache
# root every toolchain shares (`Lake.usageStoreCache`): `LAKE_CACHE_DIR` when it is set and not empty; when it is unset,
# `$XDG_CACHE_HOME/lake` or `~/.cache/lake`; when it is set but empty (or no home is known), the workspace's
# `.lake/cache`.
usage_store() {
  if [ -n "${LAKE_CACHE_DIR:-}" ]; then printf '%s/usage/v1\n' "$LAKE_CACHE_DIR"
  elif [ -z "${LAKE_CACHE_DIR+set}" ] && [ -n "${XDG_CACHE_HOME:-}" ]; then printf '%s/lake/usage/v1\n' "$XDG_CACHE_HOME"
  elif [ -z "${LAKE_CACHE_DIR+set}" ] && [ -n "${HOME:-}" ]; then printf '%s/.cache/lake/usage/v1\n' "$HOME"
  else printf '%s/.lake/cache/usage/v1\n' "${1:-.}"; fi
}

# usage_cutoff_off [ROOT]: turns the decision off for the store of ROOT (`usage_store`), as `ctl/cutoff` with
# `enabled: false` does (C4): every stale module then compiles with rule `cutoff-disabled`, so that a build checks Lake's
# own trace alone.
usage_cutoff_off() {
  local store
  store=$(usage_store "${1:-.}")
  mkdir -p "$store/ctl"
  printf '{"at":null,"commit":null,"enabled":false,"generation":1,"reason":"test","toolchain":null}\n' > "$store/ctl/cutoff"
}

# usage_entries STORE MODULE: the names of MODULE's entries (ENTRY.json, C4) in the usage store STORE, one per line:
# each name that an `idx/<identity>` file lists and whose entry in `cas/` names MODULE. Prints UNKNOWN and fails when
# STORE has no `idx` directory or a listed entry cannot be read, so that "no entry" cannot pass on a store that no build
# wrote or on a wrong path.
usage_entries() {
  python3 - "$1" "$2" <<'EOF'
import json, os, sys
store, module = sys.argv[1:3]
idx = os.path.join(store, "idx")
if not os.path.isdir(idx):
    print(f"UNKNOWN: {store} has no idx directory: no build wrote an entry there")
    sys.exit(1)
for ident in sorted(os.listdir(idx)):
    if ".tmp." in ident:
        continue
    try:
        with open(os.path.join(idx, ident), encoding="utf-8") as f:
            names = json.load(f)
        for name in names:
            with open(os.path.join(store, "cas", name), encoding="utf-8") as f:
                if json.load(f).get("module") == module:
                    print(name)
    except (OSError, ValueError) as e:
        print(f"UNKNOWN: cannot read the entries of identity {ident} in {store}: {e}")
        sys.exit(1)
EOF
}

# usage_no_entry STORE MODULE: STORE holds no entry of MODULE (`usage_entries`; fails on a store no build wrote).
usage_no_entry() {
  local entries
  echo "? usage_no_entry $2 ($1)"
  entries=$(usage_entries "$1" "$2") || { echo "$entries"; return 1; }
  if [ -n "$entries" ]; then echo "FAILURE: $1 holds entries of $2: $entries"; return 1; fi
}

# usage_has_entry STORE MODULE: STORE holds an entry of MODULE (`usage_entries`).
usage_has_entry() {
  local entries
  echo "? usage_has_entry $2 ($1)"
  entries=$(usage_entries "$1" "$2") || { echo "$entries"; return 1; }
  if [ -z "$entries" ]; then echo "FAILURE: $1 holds no entry of $2"; return 1; fi
}

# usage_trace_kept TRACE: the Lake trace file TRACE was written by a keep (its `usageKeep` field, C4).
usage_trace_kept() {
  python3 -c 'import json, sys; sys.exit(0 if "usageKeep" in json.load(open(sys.argv[1])) else 1)' "$1"
}

# The directory of this file, for the tools beside it.
LAKE_TESTS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# qtrace_dump FILE: the `.qtrace` FILE as `lake usage dump` prints it (`qtrace.lean`): `flag <flag>[: <detail>]`,
# `sealed reader <name>`, `question <id>: <question> [<selector>] = <answer>`. Fails when FILE cannot be read or decoded.
qtrace_dump() { lean --run "$LAKE_TESTS_DIR/qtrace.lean" "$1"; }
