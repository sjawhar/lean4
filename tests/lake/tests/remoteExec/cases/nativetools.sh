# The `nativetools` group of test.sh, which sources it: the service's native tools in a native artifact's trace
# (`RemoteSession.mixNativeTools`). The fake's worker runs the toolchain image `$GW/img` (`FAKE_IMAGE`), which the
# session names by the digest of its files (`fake_lean_remote.py image-digest`), as the build service's image digest
# binds the bytes its actions run. The image holds the C compiler driver `cc`, a script that logs its arguments and runs
# this machine's `cc` looking for the programs it runs in the image first (`-B`), and `ld.lld`, a script that logs that
# it ran and runs this machine's `ld.lld`. The package has a library Nt whose modules are precompiled and linked with
# `-fuse-ld=lld`, so that Nt.B's compile loads Nt.A's module library.
#   NT1  a new image with only `cc` replaced (other bytes, the same path and behaviour): Nt.A's object compiles and its
#        module library links again on the service (`executed`), with the new `cc`
#   NT2  a new image with only `ld.lld` replaced likewise: the module library links again on the service, with the new
#        `ld.lld`
#   NT3  the fallback `local` (`NativeAction.fetch`): while the service does not answer, Nt's object and module library
#        build here with the tests' compiler (the toolchain's bundled clang, `LEAN_CC`), under the trace of a build
#        outside service mode, not the service's key, and the next such build reuses them (`local-cache`). A local
#        compiler outside the bundle (`LEAN_CC`, a wrapper of this machine's `cc`) builds them here on every build,
#        and the log names why (`Lake.Internal.nativeReuse`). Then, with the service answering, both run on the service
#        (`executed`), and each file's trace has the service's record: no file of the local builds replays under the
#        service's key
# Each of NT1 and NT2 first checks that the service's compile and link ran the image's `cc` and `ld.lld`, so that a
# replacement of either is a replacement of what the actions run.

export LAKE_REMOTE_EXEC=grpc://fake:1
unset LAKE_REMOTE_EXEC_TIMEOUT LAKE_REMOTE_EXEC_FALLBACK LAKE_ARTIFACT_CACHE LAKE_RESTORE_ARTIFACTS
CC_REAL=$(command -v cc)
LLD_REAL=$(command -v ld.lld)
toolchain "$GW/tc"
export LAKE="$GW/tc/bin/lake"

# image CC_VERSION LD_VERSION: the image's `cc` and `ld.lld`, each VERSION only changing its bytes, and the session's
# settings that name the image and run its tools
image() {
  mkdir -p "$GW/img"
  printf '#!/bin/sh\n# %s\necho "$*" >> "%s/cc.log"\nexec "%s" -B"${0%%/*}/" "$@"\n' "$1" "$GW" "$CC_REAL" > "$GW/img/cc"
  printf '#!/bin/sh\n# %s\necho run >> "%s/ld.log"\nexec "%s" "$@"\n' "$2" "$GW" "$LLD_REAL" > "$GW/img/ld.lld"
  chmod +x "$GW/img/cc" "$GW/img/ld.lld"
  LAKE_REMOTE_EXEC_TOOLCHAIN=$("$TEST_DIR/fake_lean_remote.py" image-digest "$GW/img")
  export FAKE_IMAGE="$GW/img" LAKE_REMOTE_EXEC_TOOLCHAIN LAKE_REMOTE_EXEC_CC="$GW/img/cc"
  export LAKE_REMOTE_EXEC_PATH="$GW/img:/usr/bin:/bin"
}
# nt_enter NAME: a fresh copy of the package in $GW/NAME, made the working directory, with its own service and Lake cache
nt_enter() {
  rm -rf "$GW/$1" "$GW/$1.cas" "$GW/$1.cache" "$GW/img" "$GW/cc.log" "$GW/ld.log"
  mkdir -p "$GW/$1/Nt"
  cd "$GW/$1"
  printf 'name = "nt"\n\n[[lean_lib]]\nname = "Nt"\nglobs = ["Nt.+"]\nprecompileModules = true\n' > lakefile.toml
  printf 'moreLinkArgs = ["-fuse-ld=lld"]\n' >> lakefile.toml
  printf 'def Nt.a : Nat := 1\n' > Nt/A.lean
  printf 'import Nt.A\n\ndef Nt.b : Nat := Nt.a + 1\n' > Nt/B.lean
  export LAKE_CACHE_DIR="$GW/$1.cache" FAKE_CAS="$GW/$1.cas"
}
# expect_native LOG TARGET=RESULT...: each TARGET's native line of the LAKE_REMOTE_EXEC_LOG file LOG has RESULT
expect_native() {
  local log=$1; shift
  native_lines "$log" | tr ' ' '\n' > "$log.native"
  for want in "$@"; do test_cmd grep -qxF "$want" "$log.native"; done
}
# first_build NAME: the row's first build, through an image of `cc` and `ld.lld` version one, every native action on
# the service; the image's tools ran the compile and the link
first_build() {
  image one one
  logs "$1"
  test_run build Nt
  expect_native "$GW/$1.jsonl" Nt.A:c.o.export=executed Nt.A:dynlib=executed
  test_cmd grep -qE -- '(^| )-c( |$)' "$GW/cc.log"
  test_exp -s "$GW/ld.log"
}

row_NT1() (
  nt_enter NT1
  first_build NT1a
  : > "$GW/cc.log"
  image two one
  logs NT1b
  test_run build Nt
  expect_native "$GW/NT1b.jsonl" Nt.A:c.o.export=executed Nt.A:dynlib=executed
  test_cmd grep -qE -- '(^| )-c( |$)' "$GW/cc.log"
)

row_NT2() (
  nt_enter NT2
  first_build NT2a
  : > "$GW/ld.log"
  image one two
  logs NT2b
  test_run build Nt
  expect_native "$GW/NT2b.jsonl" Nt.A:dynlib=executed
  test_exp -s "$GW/ld.log"
)

# local_tools: the local driver of NT3 outside the bundle, in $GW/NT3.local, a wrapper of this machine's `cc` that logs
# to $GW/lcc.log
local_tools() {
  local d="$GW/NT3.local"
  mkdir -p "$d"
  printf '#!/bin/sh\necho "$*" >> "%s/lcc.log"\nexec "%s" "$@"\n' "$GW" "$CC_REAL" > "$d/cc"
  chmod +x "$d/cc"
}

# has_record FILE...: each native file's trace has a service record
has_record() {
  "$PYTHON" -c 'import json, sys
bad = [f for f in sys.argv[1:] if not json.load(open(f + ".trace")).get("remote")]
print("no service record:", bad) if bad else None
sys.exit(1 if bad else 0)' "$@"
}

row_NT3() (
  local obj=.lake/build/ir/Nt/A.c.o.export lib
  nt_enter NT3
  image one one
  logs NT3a
  FAKE_UNREACHABLE=1 test_run build Nt
  expect_native "$GW/NT3a.jsonl" Nt.A:c.o.export=local Nt.A:dynlib=local
  logs NT3b
  FAKE_UNREACHABLE=1 test_run build Nt
  expect_native "$GW/NT3b.jsonl" Nt.A:c.o.export=local-cache Nt.A:dynlib=local-cache
  rm -f "$GW/lcc.log"
  local_tools
  logs NT3c
  LEAN_CC="$GW/NT3.local/cc" FAKE_UNREACHABLE=1 test_run build Nt
  expect_native "$GW/NT3c.jsonl" Nt.A:c.o.export=local Nt.A:dynlib=local
  test_exp -s "$GW/lcc.log"
  logs NT3d
  LEAN_CC="$GW/NT3.local/cc" FAKE_UNREACHABLE=1 lake_out build -v Nt
  expect_native "$GW/NT3d.jsonl" Nt.A:c.o.export=local Nt.A:dynlib=local
  test_cmd grep -q "always built: '$GW/NT3.local/cc' is outside the toolchain's native-tool bundle" produced.out
  logs NT3e
  test_run build Nt
  expect_native "$GW/NT3e.jsonl" Nt.A:c.o.export=executed Nt.A:dynlib=executed
  lib=$(find .lake/build/lib -name '*Nt_A.so' -print -quit)
  test_exp -n "$lib"
  test_cmd has_record "$obj" "$lib"
)

run_rows NT1 NT2 NT3
