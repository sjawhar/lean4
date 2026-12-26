#!/usr/bin/env bash
# rebuild-arm.sh NEW PREV CHANGED: makes hook-arm at #44's head NEW, as a commit whose parent is the arm's previous head
# PREV, runs the file check and its two wrong-input controls, and the list precheck through the store line and the arm.
# CHANGED names the paths that the new head changes since the previous arm's head, for the commit message.
# Prints ARM=<commit>; pushes nothing.
set -euo pipefail
NEW=$1 PREV=$2 CHANGED=$3
O=/legion/scratch/tmp/impl-3839/push44
H=/legion/scratch/tmp/impl-3839/hookarm/repo
cd "$O"
git -C "$H" fetch -q origin legion/LINUX-3839
[ "$(git -C "$H" rev-parse FETCH_HEAD)" = "$NEW" ] || { echo "origin's legion/LINUX-3839 is not $NEW" >&2; exit 2; }
python3 - "$NEW" <<'EOF'
import re, sys
new = sys.argv[1]
for f, pat, rep in [('carry.sh', r'^NEW=.*$', f'NEW={new}'), ('check.py', r"^NEW = '.*'$", f"NEW = '{new}'")]:
    t = open(f).read(); t2, n = re.subn(pat, rep, t, flags=re.M); assert n == 1, f; open(f, 'w').write(t2)
EOF
bash carry.sh > "carry-${NEW:0:8}.txt" 2> "carry-${NEW:0:8}.err"
echo "carry: $(awk -F'\t' 'NF>1{print $2}' "carry-${NEW:0:8}.txt" | sort | uniq -c | tr '\n' ' ')"
TREE=$(tail -1 "carry-${NEW:0:8}.txt")
n=$(awk -F'\t' 'NF>1' "carry-${NEW:0:8}.txt" | wc -l)
cat > "msg-arm-${NEW:0:8}.txt" <<EOF
carry: #44's build store change b59c2366..${NEW:0:8} onto the hook head f6121bbd

The measurement-only arm, made again at #44's new head ${NEW:0:8}: #44's own change from b59c2366 to ${NEW:0:8}, merged into f6121bbd one file at a time with b59c2366's version of each file as the base. Of the $n files #44 changes there, src/lake/Lake/Util/DPHashMap.lean is the one the hook also changes: the hook adds erase after insert and #44 adds getHashed? and insertHashed before it, and the three-way merge keeps both. Each other file takes #44's version, and every file #44 does not change keeps the hook head's. The parent is the arm's previous head ${PREV:0:8}, which differs from this tree only in $CHANGED. No list names this branch.

Dispatch: LINUX-3839
Omp-Session: 01a27165-e401-75d1-9146-605110249f07
Legion-Role: implementer
EOF
export GIT_AUTHOR_NAME='legion-implementer[bot]' GIT_AUTHOR_EMAIL='343353655+legion-implementer[bot]@users.noreply.github.com'
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME" GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
ARM=$(git -C "$H" commit-tree "$TREE" -p "$PREV" -F "$O/msg-arm-${NEW:0:8}.txt")
[ -n "$ARM" ]
echo "differs from the previous arm in: $(git -C "$H" diff --name-only "$PREV" "$ARM" | tr '\n' ' ')"
git -C "$H" branch -f hook-arm "$ARM"
python3 check.py "$ARM" > "check-${NEW:0:8}.txt" && echo "check: $(tail -1 "check-${NEW:0:8}.txt")"
if python3 check.py "$PREV" > "ctl1-${NEW:0:8}.txt"; then echo "CONTROL 1 PASSED (wrong)"; exit 3; fi
echo "control previous arm: $(tail -1 "ctl1-${NEW:0:8}.txt")"
if python3 check.py "$NEW" > "ctl2-${NEW:0:8}.txt"; then echo "CONTROL 2 PASSED (wrong)"; exit 3; fi
echo "control head as arm: $(tail -1 "ctl2-${NEW:0:8}.txt")"
head -7 after-list-final.txt > "after-list-${NEW:0:8}.txt"
echo "$NEW 2a14131aee4428ebb5fa4265d3249ddd21b29f72 LINUX-3839-store" >> "after-list-${NEW:0:8}.txt"
echo "$ARM 08e8432a7d15399dcde7d337ac7c0965069de673 LINUX-3839-hook-arm" >> "after-list-${NEW:0:8}.txt"
timeout 170 bash ../measure-map/mergecheck.sh "$O/mergecheck.git" < "after-list-${NEW:0:8}.txt" > "precheck-${NEW:0:8}.txt" 2>&1
echo "precheck: $(tail -1 "precheck-${NEW:0:8}.txt")"
echo "ARM=$ARM"
