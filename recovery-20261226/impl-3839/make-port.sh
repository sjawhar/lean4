#!/usr/bin/env bash
# Usage: make-port.sh <base-commit> <patch> <message-file> <branch>
# Applies the member patch to <base-commit> with a private index and commits it as one commit whose
# parent is <base-commit>; pushes it to refs/heads/<branch> only when PUSH=1.
set -euo pipefail
base=$1 patch=$2 msg=$3 branch=$4
repo=/legion/workspaces/sjawhar/lean4/linux-3839
idx=$(mktemp -p "$TMPDIR")
trap 'rm -f "$idx"' EXIT
cd "$repo"
git cat-file -e "$base^{commit}"
GIT_INDEX_FILE=$idx git read-tree "$base"
GIT_INDEX_FILE=$idx git apply --cached "$patch"
tree=$(GIT_INDEX_FILE=$idx git write-tree)
commit=$(git commit-tree "$tree" -p "$base" -F "$msg")
echo "$branch $commit tree=$tree base=$base"
if [ "${PUSH:-0}" = 1 ]; then
  git push origin "$commit:refs/heads/$branch"
fi
