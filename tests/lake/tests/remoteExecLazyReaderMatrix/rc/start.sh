# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# Starts the mock shared Lake cache of ../../remoteCache/lib.sh for F14 and the `rc` cells of the reader matrix, and
# loads the push helpers of ../../remoteExec/restore.sh. The library works in the directory of the file that sources it
# (this one): its `work` and the git repository that it makes there hold none of the matrix's trees.
source "$HERE/../remoteCache/lib.sh"
source "$HERE/../remoteExec/restore.sh"
cd "$HERE"
