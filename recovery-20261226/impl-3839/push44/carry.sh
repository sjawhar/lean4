#!/bin/bash
# carry.sh: writes the hook-arm carry tree. For each file that #44 changes from BASE to NEW, a three-way merge
# of that one file (base BASE's version, ours HOOK's, theirs NEW's) goes onto HOOK's tree; every other file
# keeps HOOK's version. Prints one line per file and, last, the tree id. Exits 3 on a conflict.
set -euo pipefail
repo=/legion/scratch/tmp/impl-3839/hookarm/repo
BASE=b59c2366b7a13a2e2aa24efcd156aaf5642ae705
NEW=544f033d80bc3b4ab13b5993674a2390e5c91add
HOOK=f6121bbd9656eaeabc8a4165690336fbea627563
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export GIT_INDEX_FILE=$work/index
git -C "$repo" read-tree "$HOOK"
blob() { git -C "$repo" rev-parse --verify --quiet "$1:$2" || true; }
mode() { git -C "$repo" ls-tree "$1" -- "$2" | awk '{print $1}'; }
conflicts=0
while IFS=$'\t' read -r status path; do
  b=$(blob "$BASE" "$path"); o=$(blob "$HOOK" "$path"); t=$(blob "$NEW" "$path")
  if [ "$o" = "$b" ]; then
    # The hook leaves this file as BASE has it, so the merge is #44's version.
    how=theirs result=$t
  elif [ "$t" = "$b" ]; then
    how=ours result=$o
  elif [ -n "$b" ] && [ -n "$o" ] && [ -n "$t" ]; then
    git -C "$repo" cat-file blob "$b" > "$work/base"
    git -C "$repo" cat-file blob "$o" > "$work/ours"
    git -C "$repo" cat-file blob "$t" > "$work/theirs"
    if git merge-file -L hook -L base -L new "$work/ours" "$work/base" "$work/theirs"; then
      how=merged result=$(git -C "$repo" hash-object -w "$work/ours")
    elif [ -f "${RESOLVED:-/nonexistent}/$path" ]; then
      # A conflict resolved by hand: the file under $RESOLVED, reported with both sides' hunks.
      how=resolved result=$(git -C "$repo" hash-object -w "$RESOLVED/$path")
    else
      echo "CONFLICT $path" >&2; conflicts=$((conflicts + 1)); continue
    fi
  else
    echo "CONFLICT $path (added or removed on both sides)" >&2; conflicts=$((conflicts + 1)); continue
  fi
  if [ -z "$result" ]; then
    git -C "$repo" update-index --force-remove -- "$path"
  else
    m=$(mode "$NEW" "$path"); [ -n "$m" ] || m=$(mode "$HOOK" "$path")
    git -C "$repo" update-index --add --cacheinfo "$m,$result,$path"
  fi
  printf '%s\t%s\t%s\tbase=%s hook=%s new=%s result=%s\n' "$status" "$how" "$path" "${b:0:12}" "${o:0:12}" "${t:0:12}" "${result:0:12}"
done < <(git -C "$repo" diff --no-renames --name-status "$BASE" "$NEW")
[ "$conflicts" = 0 ] || exit 3
git -C "$repo" write-tree
