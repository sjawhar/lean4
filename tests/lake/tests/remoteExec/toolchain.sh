# The toolchains remoteExec's cases run (`source`d by remoteExec/test.sh and by sharedToolchainStamps/test.sh).
#
# toolchain DIR: DIR becomes a toolchain that holds the test's Lake beside Lean, as a release does: links to the
# files of `lean --print-prefix`, with a copy of $LAKE as `bin/lake`. Lean loads Lake's own shared library as a
# plugin wherever it loads a plugin of the workspace, and a request names that library only under the sysroot:
# the test's Lake has it in tests/lake/.lake/build, so it sends no request that loads a plugin (`plugin … has no
# path in the action's input root`). Beside Lean, Lake's library is the sysroot's lib/lean/libLake_shared.so.
# `bin/lake` is a copy, never a hard link: a link moves the status-change time of the shared toolchain's `bin/lake`,
# which the admission of every other build compares (`compiler-digest.verified`), so every build that runs beside it
# would compile with `toolchain-unverified`. The other entries are symbolic links, which change nothing of what they
# name.
toolchain() {
  local sysroot f
  sysroot=$(lean --print-prefix)
  rm -rf "$1"; mkdir -p "$1/bin"
  for f in "$sysroot"/*; do [ "${f##*/}" = bin ] || ln -s "$f" "$1/"; done
  for f in "$sysroot"/bin/*; do [ "${f##*/}" = lake ] || ln -s "$f" "$1/bin/"; done
  f=$(command -v "$LAKE")
  ln "$f" "$1/bin/lake" 2> /dev/null || cp "$f" "$1/bin/lake"
}
# The `.olean` files of the test's Lake (beside it), which `own_toolchain` puts in a toolchain
OWN_LAKE_LIB=$(dirname "$(command -v "$LAKE")")/../lib/lean
# own_toolchain DIR: `toolchain DIR`, with the `.olean` files of the test's Lake in DIR/lib/lean in place of the
# sysroot's, as a release has those of its `bin/lake`: a `lakefile.lean`, which imports Lake, needs them. The sysroot's
# other files stay, Lake's shared library among them
own_toolchain() {
  local sysroot f
  sysroot=$(lean --print-prefix)
  toolchain "$1"
  rm "$1/lib"; mkdir -p "$1/lib/lean"
  for f in "$sysroot"/lib/*; do [ "${f##*/}" = lean ] || ln -s "$f" "$1/lib/"; done
  for f in "$OWN_LAKE_LIB"/*; do ln -s "$f" "$1/lib/lean/"; done
  for f in "$sysroot"/lib/lean/*; do [ -e "$1/lib/lean/${f##*/}" ] || ln -s "$f" "$1/lib/lean/"; done
}
