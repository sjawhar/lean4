#!/usr/bin/env bash
source ../common.sh

if [ "$UNAME" != Linux ]; then
  echo "SKIPPED: the log of opened files requires LD_PRELOAD"
  exit 0
fi

# Lake hashes a module's outputs when it describes them and again when it caches them. A file that is truncated and
# written again is sent to the disk at once by ext4, so the second hash must not write its `.hash` file again.
./clean.sh
HERE=$(pwd)
W="$HERE/work"
mkdir -p "$W/tree"
printf 'name = "hashfiles"\n[[lean_lib]]\nname = "P"\n' > "$W/tree/lakefile.toml"
printf 'def p : Nat := 7\n' > "$W/tree/P.lean"
test_cmd cc -shared -fPIC -o "$W/open-log.so" OpenLog.c -ldl
export LAKE_CACHE_DIR="$W/cache" LAKE_ARTIFACT_CACHE=true LAKE_RESTORE_ARTIFACTS=true
export LAKE_REMOTE_EXEC=grpc://fake:1
export LAKE_REMOTE_EXEC_CLIENT="$HERE/../remoteExec/fake_lean_remote.py"
export LAKE_REMOTE_EXEC_TOOLCHAIN=sha256:0000000000000000000000000000000000000000000000000000000000000001
export LAKE_REMOTE_EXEC_SYSROOT="$(lean --print-prefix)"
export FAKE_CAS="$W/cas"
LIB="$W/tree/.lake/build/lib/lean"

LD_PRELOAD="$W/open-log.so" OPEN_LOG="$W/build.log" test_run -d "$W/tree" build P
cat "$W/build.log"
test_cmd grep -Fx "create $LIB/P.olean.hash" "$W/build.log"
no_match_pat '^rewrite' "$W/build.log"
for f in P.olean P.ilean; do
  test_cmd cmp "$LIB/$f" "$W/cache/artifacts/$(cat "$LIB/$f.hash").${f#P.}"
done

# `--rehash` writes a hash file that is wrong and no other.
OLEAN_HASH=$(cat "$LIB/P.olean.hash")
printf 0123456789abcdef > "$LIB/P.olean.hash"
LD_PRELOAD="$W/open-log.so" OPEN_LOG="$W/rehash.log" test_run -d "$W/tree" build --rehash P
cat "$W/rehash.log"
test_cmd_eq "rewrite $LIB/P.olean.hash" cat "$W/rehash.log"
test_exp "$(cat "$LIB/P.olean.hash")" = "$OLEAN_HASH"
