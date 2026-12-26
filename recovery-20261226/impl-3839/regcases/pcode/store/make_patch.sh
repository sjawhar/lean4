#!/bin/bash
# Usage: make_patch.sh <version>: writes patch-04-store.patch and patches/patch-04-store-<version>.patch from base/ and work/.
here=/legion/scratch/tmp/impl-3839/regcases/pcode/store
cd "$here" || exit 1
git diff --no-index --no-prefix base/tests work/tests |
  sed -E -e 's#^diff --git (base|work)/(\S+) (base|work)/(\S+)$#diff --git a/\2 b/\4#' \
    -e 's#^--- (base|work)/#--- a/#' -e 's#^\+\+\+ (base|work)/#+++ b/#' > patch-04-store.patch
cp patch-04-store.patch "patches/patch-04-store-$1.patch"
sha256sum "patches/patch-04-store-$1.patch"
git -C /legion/workspaces/sjawhar/lean4/linux-3839 apply --check "$here/patch-04-store.patch" && echo "applies at the stack"
