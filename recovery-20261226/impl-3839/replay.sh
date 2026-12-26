#!/usr/bin/env bash
# replay.sh REPO OLD_BASE OLD_TIP NEW_BASE: replays each commit of OLD_BASE..OLD_TIP (first-parent, oldest first)
# onto NEW_BASE with git merge-tree, keeping each commit's author and message. Prints "old new" per commit and the
# new tip last; on a conflict prints the commit and the conflicted paths and exits 3.
set -euo pipefail
repo=$1 old_base=$2 old_tip=$3 new=$4
export GIT_COMMITTER_NAME='legion-implementer[bot]' GIT_COMMITTER_EMAIL='343353655+legion-implementer[bot]@users.noreply.github.com'
for c in $(git -C "$repo" rev-list --reverse --first-parent "$old_base..$old_tip"); do
  s=0
  out=$(git -C "$repo" merge-tree --write-tree --name-only --merge-base "$c^" "$new" "$c") || s=$?
  if [ "$s" -ne 0 ]; then
    echo "conflict replaying $c ($(git -C "$repo" log -1 --format=%s "$c")):"
    sed -n '2,/^$/p' <<< "$out"
    exit 3
  fi
  tree=$(sed -n 1p <<< "$out")
  new=$(GIT_AUTHOR_NAME="$(git -C "$repo" log -1 --format=%an "$c")" GIT_AUTHOR_EMAIL="$(git -C "$repo" log -1 --format=%ae "$c")" \
    GIT_AUTHOR_DATE="$(git -C "$repo" log -1 --format=%aI "$c")" \
    git -C "$repo" commit-tree "$tree" -p "$new" -m "$(git -C "$repo" log -1 --format=%B "$c")")
  echo "$c $new"
done
echo "tip $new"
