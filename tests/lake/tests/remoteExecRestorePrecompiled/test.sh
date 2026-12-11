#!/usr/bin/env bash
source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh
source ../remoteExec/usage-keep.sh
source ../remoteCache/lib.sh
source "$HERE/../remoteExec/restore.sh"

# A module of a library that precompiles its modules, restored from the shared Lake cache in service mode: the native
# action that compiles its C file takes the restored `.c` by path, and the service gets no request for the module.
# With the usage cutoff off and on.

# The local build runs LAKE_REMOTE_EXEC_CC as the fake does, with only PATH=$LAKE_REMOTE_EXEC_PATH (as in
# remoteExecUsagePrecompiled).
LAKE_REMOTE_EXEC_CC=$(command -v cc)
export LAKE_REMOTE_EXEC_CC LAKE_REMOTE_EXEC_PATH=/usr/bin:/bin
if lld=$(command -v ld.lld); then
  LAKE_REMOTE_EXEC_PATH="$(dirname "$lld"):$LAKE_REMOTE_EXEC_PATH"
fi
printf '#!/bin/sh\nexec env -i PATH="$LAKE_REMOTE_EXEC_PATH" "$LAKE_REMOTE_EXEC_CC" "$@"\n' > "$W/cc"
chmod +x "$W/cc"
export LEAN_CC="$W/cc"

make_precompiled() {
  make_pkg "$1"
  local syslib="$LAKE_REMOTE_EXEC_SYSROOT/lib"
  cat >> "$1/lakefile.toml" <<TOML

[[lean_lib]]
name = "P"
precompileModules = true
weakLinkArgs = ["-L", "$syslib"]

[[lean_lib]]
name = "U"
weakLinkArgs = ["-L", "$syslib"]
TOML
  printf '/-! An ordinary dependency of the precompiled one. -/\ndef u : Nat := 1\n' > "$1/U.lean"
  printf 'import U\n/-! A module whose library Lake loads while compiling its importer. -/\ndef p : Nat := u + 1\n' \
    > "$1/P.lean"
  printf 'import P\n/-! An importer that uses the precompiled module and its dependency. -/\ndef b : Nat := p + u\n' \
    > "$1/T/B.lean"
}

for cutoff in ${RESTORE_CUTOFFS:-0 1}; do
  export LAKE_USAGE_CUTOFF=$cutoff
  s=c$cutoff
  echo "# usage cutoff $cutoff"
  make_precompiled "$W/push-$s"
  push_build "push-$s" "$W/push-$s" P
  for mod in P U; do
    test_exp -f "$(mapping_of "$W/push-$s" "$mod")"
  done
  make_precompiled "$W/restore-$s"
  restore_build "restore-$s" "restore-$s" "$W/restore-$s" T.B:elabArts
  line_result "restore-$s" P bucket
  line_result "restore-$s" U bucket
  test_cmd "$PYTHON" "$HERE/../remoteExec/lines_check.py" "$W/restore-$s.jsonl" --modules U,P,T.B --unique \
    --expect 'T.B:kind=lean,result=executed' \
    --expect 'P:c.o.export|U:c.o.export:kind=c,result=executed,outputs.o=digest'
  restore_check untouched "$W/restore-$s.requests" "$W/restore-$s" P U
  for mod in P U; do
    restore_check by-path "$W/restore-$s.requests" "$mod:c.o.export" "$W/restore-$s" "$W/push-$s" "$mod"
  done
  restore_check by-path "$W/restore-$s.requests" T.B "$W/restore-$s" "$W/push-$s" P
done
