#!/usr/bin/env bash
source ../common.sh

# A lazy build leaves its outputs with the build service. A reader that fetches one through the shared Lake cache
# (`LAKE_ARTIFACT_CACHE` and `LAKE_RESTORE_ARTIFACTS`) first looks for verified bytes it can reuse. A file that is not
# there has none: Lake must fetch it before it tries to save or hard-link it.
#
# The build service is the worker of ../remoteExec behind the reclient tools that Lake starts
# (../remoteExecPromotedReplay/client.py). LinkLog.c logs Lake's hard links from the build directory.
./clean.sh
if [ "$UNAME" != Linux ]; then
  echo "SKIPPED: watching Lake's hard links requires LD_PRELOAD"
  exit 0
fi
W="$PWD/work"
mkdir -p "$W"
test_cmd cc -shared -fPIC -o "$W/link-log.so" LinkLog.c -ldl
"${PYTHON:-python3}" ../remoteExecPromotedReplay/client.py --install "$W/tools"
export LAKE_REMOTE_EXEC_RECLIENT_DIR="$W/tools"
unset LAKE_REMOTE_EXEC_CLIENT LAKE_REMOTE_EXEC_LAUNCHER LAKE_REMOTE_EXEC_RECLIENT_LOG_DIR LAKE_USAGE_CUTOFF
export LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:0000000000000000000000000000000000000000000000000000000000000001
export LAKE_REMOTE_EXEC_SYSROOT="$(lean --print-prefix)"
export LAKE_REMOTE_EXEC=grpc://fake:1 LAKE_REMOTE_EXEC_LAZY=1 LAKE_REMOTE_EXEC_FALLBACK=fail
export LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
# count PATTERN FILE: the number of lines of FILE that match PATTERN
count() { grep -c -- "$1" "$2" || true; }

# The log records a link that finds no file: `ln` of a missing one
test_cmd_fails env LINK_LOG="$W/control.log" LINK_FROM="$W/" LINK_PROGRAM=ln LD_PRELOAD="$W/link-log.so" \
  ln "$W/missing" "$W/missing.link"
test_cmd_eq 1 count "^ENOENT $W/missing\$" "$W/control.log"

# For each reader, a lazy build of P, with a Lake cache and a service of its own, leaves P's files with the service.
# The reader then needs FILE (under .lake/build):
#   olean: a build of P's `.olean`
#   env: a program that imports P
#   static: a build of P's static library, whose object file the service compiles and holds, and the archiver reads
for reader in olean env static; do
  T="$W/$reader/tree"
  export LAKE_CACHE_DIR="$W/$reader/cache" FAKE_CAS="$W/$reader/cas"
  mkdir -p "$T"
  printf 'name = "held"\n[[lean_lib]]\nname = "P"\n' > "$T/lakefile.toml"
  printf 'def p : Nat := 1\n' > "$T/P.lean"
  printf 'import P\n#eval IO.println s!"p is {p}"\n' > "$T/T.lean"
  test_run -d "$T" build P
  test_exp ! -e "$T/.lake/build/lib/lean/P.olean"
  case "$reader" in
    olean) file=lib/lean/P.olean cmd=(build +P:olean) ;;
    env) file=lib/lean/P.olean cmd=(env lean "$T/T.lean") ;;
    static) file=ir/P.c.o.export cmd=(build P:static) ;;
  esac
  test_exp ! -e "$T/.lake/build/$file"
  log="$W/$reader.links"
  LINK_LOG="$log" LINK_FROM="$T/.lake/build/" LD_PRELOAD="$W/link-log.so" test_run -d "$T" "${cmd[@]}"
  test_exp -f "$T/.lake/build/$file"
  [ "$reader" != env ] || test_cmd_out 'p is 1' "$LAKE" -d "$T" env lean "$T/T.lean"
  # The log has the links with which Lake saved the fetched file to the Lake cache, and no link of a missing file
  cat "$log"
  test_cmd grep -q "^ok $T/.lake/build/$file\$" "$log"
  test_cmd_eq 0 count '^ENOENT ' "$log"
done
