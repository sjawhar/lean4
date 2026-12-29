#!/usr/bin/env bash
source ../common.sh

# Lake writes some files whole to a new name and then publishes them: renames them into place, or hands them to the
# build service. A write whose last bytes the disk refuses must fail there, and publish nothing, not part of the file.
# ShortWrite.c makes the disk refuse them for the files that SHORT_WRITE names: the stream takes the bytes, its close
# fails, and the finalizer of a Lean handle ignores that failure. Cache pushes are tested in ../remoteCachePush and
# ../usageCutoffRemote.
#
#   stamps: the stamp files of a build directory (`source.stamps`), rewritten after the sources were touched
#   digests: the usage cutoff's digest log (`.lake/usage-digests`), compacted when bytes follow its last record
#   staged: the inputs of a build-service action, staged for the reclient tools (../remoteExecPromotedReplay/client.py)
#
# CHECKED_WRITES_CASES selects cases (default: all of them).
read -ra CASES <<< "${CHECKED_WRITES_CASES:-stamps digests staged}"
selected() { [[ " ${CASES[*]} " == *" $1 "* ]]; }
./clean.sh
if [ "$UNAME" != Linux ]; then
  echo "SKIPPED: refusing Lake's writes requires LD_PRELOAD"
  exit 0
fi
W="$PWD/work"
mkdir -p "$W"
test_cmd cc -shared -fPIC -o "$W/short-write.so" ShortWrite.c -ldl -lpthread
unset LAKE_USAGE_CUTOFF LAKE_ARTIFACT_CACHE LAKE_RESTORE_ARTIFACTS LAKE_REMOTE_EXEC LAKE_REMOTE_EXEC_LAZY
export LAKE_CACHE_DIR="$W/cache"
# short PATTERN NAME LAKE-ARGS...: Lake with the disk refusing the files that PATTERN names; NAME.short lists them
short() {
  local pattern=$1 name=$2; shift 2
  SHORT_WRITE="$pattern" SHORT_LOG="$W/$name.short" LD_PRELOAD="$W/short-write.so" "$@"
}

# The control: under the shim, `IO.FS.writeFile` leaves a file without its last byte and reports nothing, and a flushed
# write fails (the shim watches `lean` here, the program that runs Control.lean)
mkdir -p "$W/control"
(cd "$W/control" && SHORT_PROGRAM=lean short "$W/control/" control test_cmd_out 'flushed: error' lean --run "$OLDPWD/Control.lean")
test_cmd_eq 012345678 cat "$W/control/unchecked.txt"
test_cmd_eq 2 grep -c '^short ' "$W/control.short"

# A source's stamp is kept only when its modification and status-change times are 2 s older than the write
# (`maySourceStamp`), so each build that should stamp sources comes 3 s after their last change.
if selected stamps; then
  T="$W/stamps"
  mkdir -p "$T/P"
  printf 'name = "stamps"\n[[lean_lib]]\nname = "P"\n' > "$T/lakefile.toml"
  for m in a b c d; do printf 'def %s : Nat := 1\n' $m > "$T/P/$m.lean"; done
  printf 'import P.a\nimport P.b\nimport P.c\nimport P.d\n' > "$T/P.lean"
  test_run -d "$T" build P
  sleep 3
  test_run -d "$T" build P
  test_exp -s "$T/.lake/build/source.stamps"
  cp "$T/.lake/build/source.stamps" "$W/source.stamps.before"
  touch "$T/P.lean" "$T"/P/*.lean
  sleep 3
  short .stamps. stamps test_run -d "$T" build P
  test_cmd grep -q "^short $T/.lake/build/source.stamps\." "$W/stamps.short"
  test_cmd cmp "$W/source.stamps.before" "$T/.lake/build/source.stamps"
  # The refused write had a change to make: a build that can write makes it
  test_run -d "$T" build P
  test_cmd_fails cmp -s "$W/source.stamps.before" "$T/.lake/build/source.stamps"
fi

if selected digests; then
  T="$W/digests"
  mkdir -p "$T/P"
  LOG="$T/.lake/usage-digests"
  printf 'name = "digests"\n[[lean_lib]]\nname = "P"\n' > "$T/lakefile.toml"
  printf 'def sharedValue : Nat := 2\n' > "$T/P/D.lean"
  printf 'def e0 : Nat := 0\n' > "$T/P/E.lean"
  printf 'import P.D\nimport P.E\ntheorem kept : sharedValue = 2 := rfl\n' > "$T/P/M.lean"
  # ede N: `P.E` gains a definition that no module uses, so that the next build checks `P.M`, which hashes `P.D`'s
  # `.olean` and logs the hash
  ede() { printf 'def e%s : Nat := %s\n' "$1" "$1" >> "$T/P/E.lean"; }
  # Lake logs a hash only on a file system that sets status-change times itself (`Lean.ModuleUsage.stampsFine`)
  case "$(stat -f -c %T "$W")" in
    ext2/ext3|xfs|btrfs|tmpfs)
      export LAKE_USAGE_CUTOFF=1
      test_run -d "$T" build P.M
      ede 1
      test_out "Replayed P.M" -d "$T" build -v P.M
      test_exp -s "$LOG"
      # Bytes after the last record: the next Lake process writes the log again from its records
      printf 'not a record' >> "$LOG"
      cp "$LOG" "$W/usage-digests.before"
      ede 2
      short usage-digests. digests test_out "Replayed P.M" -d "$T" build -v P.M
      test_cmd grep -q "^short $LOG\." "$W/digests.short"
      # The log keeps its bytes; the build may append to them
      test_cmd cmp -n "$(wc -c < "$W/usage-digests.before")" "$W/usage-digests.before" "$LOG"
      unset LAKE_USAGE_CUTOFF
      ;;
    *) echo "NOTE: $(stat -f -c %T "$W") is not a file system the digest log uses: skipping the case digests" ;;
  esac
fi

if selected staged; then
  "${PYTHON:-python3}" ../remoteExecPromotedReplay/client.py --install "$W/tools"
  T="$W/staged"
  mkdir -p "$T"
  printf 'name = "staged"\n[[lean_lib]]\nname = "P"\n' > "$T/lakefile.toml"
  # No newline at the end: without its last byte, the source still compiles, to `p = 1`
  printf 'def p : Nat := 12' > "$T/P.lean"
  printf 'import P\n#eval IO.println s!"p is {p}"\n' > "$T/T.lean"
  source_digest=$("${PYTHON:-python3}" -c 'import hashlib, sys; d = open(sys.argv[1], "rb").read(); print(f"{hashlib.sha256(d).hexdigest()}/{len(d)}")' "$T/P.lean")
  (
    export LAKE_REMOTE_EXEC_RECLIENT_DIR="$W/tools" LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_FALLBACK=fail
    export LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:0000000000000000000000000000000000000000000000000000000000000001
    export LAKE_REMOTE_EXEC_SYSROOT="$(lean --print-prefix)" FAKE_CAS="$W/staged-cas" FAKE_LOG="$W/staged.requests"
    unset LAKE_REMOTE_EXEC_CLIENT LAKE_REMOTE_EXEC_LAUNCHER LAKE_REMOTE_EXEC_RECLIENT_LOG_DIR
    short /input/w/ staged lake_out -d "$T" build P || true
    test_cmd grep -q '^short .*/input/w/' "$W/staged.short"
    # The service got no action with a part of the source
    test_cmd_eq 0 "${PYTHON:-python3}" -c '
import json, sys
bad = 0
for line in open(sys.argv[1]):
    for rel, digest, _ in json.loads(line).get("inputs", []):
        bad += rel.endswith("P.lean") and digest != sys.argv[2]
print(bad)' "$W/staged.requests.actions" "$source_digest"
    test_run -d "$T" build P
    test_cmd_out 'p is 12' "$LAKE" -d "$T" env lean "$T/T.lean"
  )
fi
