#!/usr/bin/env bash
# route-lake.sh RELEASE RECIPE_COMMIT N: submit the route-Lake recipe's `probe` arm as one builds-linux Job and wait
# for nothing. The Job runs the recipe at RECIPE_COMMIT with this issue's record prefix and this directory's patches.
# RECIPE_COMMIT is a full 40-hex commit, so it names the recipe's bytes and no SHA-256 table is needed.
# RECIPE_COMMIT is a recipe from before lean-env/route-lake/port.sh, whose files the lists below name: in a later recipe
# each line of members is a port onto the line before it, so only the last line can be dropped, not LINUX-2854's.
# ROUTE_LAKE_ALL_MEMBERS=1 keeps every member of the commit's list, for a probe whose base arm is that whole list,
# and applies patches-r23.2/ in place of patches/.
set -euo pipefail

HEAD_KEY=LINUX-2854
BUCKET=theorem-build-io
METADATA=http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
fail() { echo "route-lake.sh: $*" >&2; exit 1; }
[ "$#" -eq 3 ] && [[ $1 =~ ^r[0-9]+$ && $2 =~ ^[0-9a-f]{40}$ && $3 =~ ^[1-9][0-9]{0,5}$ ]] ||
  { echo 'usage: route-lake.sh RELEASE RECIPE_COMMIT N, N the <n> of route-lake-RELEASE.<n>-linux.tar.zst' >&2; exit 2; }
release=$1 RECIPE_COMMIT=$2 n=$3
[ "${ROUTE_LAKE_ALL_MEMBERS:-}" != 1 ] || [ "$release" = r23 ] ||
  fail "ROUTE_LAKE_ALL_MEMBERS=1 applies patches-r23.2/, which matches r23's members alone, not $release's"
work=$(mktemp -d "${TMPDIR:-/tmp}/route-lake-probe.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/in"

show() {
  if git -C "$here" cat-file -e "$RECIPE_COMMIT^{commit}" 2> /dev/null; then
    git -C "$here" show "$RECIPE_COMMIT:$1"
  else
    gh api "repos/theorem-labs/agent-infra/contents/$1?ref=$RECIPE_COMMIT" -H 'Accept: application/vnd.github.raw'
  fi
}
for path in lean-env/route-lake/{members,settings,sysroot-cc.sh,recipe.sh,checks.py} "lean-env/toolchains/$release.pins"; do
  show "$path" > "$work/in/${path##*/}" || fail "cannot read $path at $RECIPE_COMMIT"
done
cd "$work/in"
grep -qxF "release=$release" members || fail "the members file at $RECIPE_COMMIT names another release than $release"

if [ "${ROUTE_LAKE_ALL_MEMBERS:-}" != 1 ]; then
  awk -v key="$HEAD_KEY" '$1 ~ /^[0-9a-f]+$/ && length($1) == 40 {for (i = 2; i <= NF; i++) if ($i == key) next} {print}' \
    members > members.probe
  [ "$(grep -cE '^[0-9a-f]{40} ' members)" = "$(($(grep -cE '^[0-9a-f]{40} ' members.probe) + 1))" ] ||
    fail "the members file holds not one line of $HEAD_KEY"
  grep -qE '^[0-9a-f]{40} ' members.probe || fail "the members file holds no member but $HEAD_KEY's"
  mv members.probe members
fi

# shellcheck disable=SC2016 # from, to and anchor are lines of recipe.sh, not expansions
from='PREFIX=out/linux/LINUX-2390/route-lake/$RUN'
# shellcheck disable=SC2016
to='PREFIX=out/linux-2821/route-lake/probe/$RUN'
# shellcheck disable=SC2016
anchor='git -C "$SRC" -c advice.detachedHead=false checkout -q "$p" || die "cannot check out $p"'
[ "$(grep -cxF "$from" recipe.sh)" = 1 ] && [ "$(grep -cxF "$anchor" recipe.sh)" = 1 ] || fail 'recipe.sh holds no single line of each change'
cat > "$work/step.sh" << 'STEP'
# LINUX-2821's probe arm (build-service/bench/fixedcost/route-lake.sh): each staged patch, in name order, applied to P's
# tree and committed as a merge is, so that P holds it; logs/patches.tsv names each patch, its SHA-256 and the P it made.
# The patches go through an index of their own, so the checkout below starts from the empty index it expects.
: > "$LOGS/patches.tsv"
for patch in "$here"/*.patch; do
  [ -f "$patch" ] || continue
  name=${patch##*/}
  GIT_INDEX_FILE=$SCRATCH/patch.index git -C "$SRC" read-tree "$p" || die "cannot read P's tree"
  GIT_INDEX_FILE=$SCRATCH/patch.index git -C "$SRC" apply --cached "$patch" 2> "$LOGS/apply-$name.err" ||
    die "$name does not apply to P (logs/apply-$name.err)"
  tree=$(GIT_INDEX_FILE=$SCRATCH/patch.index git -C "$SRC" write-tree) || die "cannot write the tree of $name"
  p=$(env GIT_AUTHOR_NAME='Lake route' GIT_AUTHOR_EMAIL=noreply@theorem.dev GIT_COMMITTER_NAME='Lake route' \
    GIT_COMMITTER_EMAIL=noreply@theorem.dev GIT_AUTHOR_DATE="$date" GIT_COMMITTER_DATE="$date" \
    git -C "$SRC" -c commit.gpgSign=false commit-tree "$tree" -p "$p" -m "route: $tag ${cut:0:12} with $name") ||
    die "cannot commit $name"
  printf '%s\t%s\t%s\n' "$name" "$(sha256sum "$patch" | cut -c1-64)" "$p" >> "$LOGS/patches.tsv"
  note "applied $name: $p"
done
STEP
awk -v from="$from" -v to="$to" -v anchor="$anchor" -v step="$work/step.sh" '
  $0 == from {print to; next}
  $0 == anchor {while ((getline line < step) > 0) print line; print; next}
  {print}' recipe.sh > recipe.probe
[ "$(diff recipe.sh recipe.probe | grep -c '^[<>]')" = "$(($(wc -l < "$work/step.sh") + 2))" ] || fail 'recipe.sh changed in more than the two places'
mv recipe.probe recipe.sh
# The whole list ends in LINUX-2854's merge, whose fetchRemote call the r23.1 patch does not match.
patch_dir=$here/patches
[ "${ROUTE_LAKE_ALL_MEMBERS:-}" != 1 ] || patch_dir=$here/patches-r23.2
shopt -s nullglob
patches=("$patch_dir"/*.patch)
shopt -u nullglob
[ "${#patches[@]}" = 0 ] || cp "${patches[@]}" .
recipe_sha=$(sha256sum members settings sysroot-cc.sh recipe.sh checks.py | sha256sum | cut -c1-64)
if [ -n "${ROUTE_LAKE_PREPARE:-}" ]; then
  mkdir -p "$ROUTE_LAKE_PREPARE" && cp -- * "$ROUTE_LAKE_PREPARE"/
  echo "recipe $recipe_sha"
  echo "prepared $ROUTE_LAKE_PREPARE"
  exit 0
fi

run=probe-$release.$n-$(date -u +%Y%m%dt%H%M%Sz)-$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')
in_prefix=in/linux/LINUX-2821/route-lake/probe/$run
out_prefix=gs://$BUCKET/out/linux-2821/route-lake/probe/$run/

# Pass the pod's token on curl's standard input so it is not exposed in arguments.
: > "$work/inputs.tsv"
for file in members settings sysroot-cc.sh recipe.sh checks.py "$release.pins" "${patches[@]##*/}"; do
  name=$in_prefix/$file
  token=$(curl -fsS --max-time 10 -H 'Metadata-Flavor: Google' "$METADATA" | jq -r .access_token)
  query=$(jq -rn --arg name "$name" '"uploadType=media&ifGenerationMatch=0&name=" + ($name | @uri)')
  curl -fsS --retry 5 -X POST -H @- -H 'Content-Type: application/octet-stream' --upload-file "$file" \
    -o "$work/upload.json" "https://storage.googleapis.com/upload/storage/v1/b/$BUCKET/o?$query" <<< "Authorization: Bearer $token" ||
    fail "cannot stage $file as gs://$BUCKET/$name"
  generation=$(jq -r .generation "$work/upload.json")
  [[ $generation =~ ^[0-9]+$ ]] || fail "the stage of $file answered no generation"
  printf '%s\t%s\t%s\t%s\n' "$file" "$name" "$generation" "$(sha256sum "$file" | cut -c1-64)" >> "$work/inputs.tsv"
done
inputs=$(jq -Rsc 'split("\n") | map(select(. != "") | split("\t") | {file: .[0], name: .[1], generation: .[2], sha256: .[3]})' "$work/inputs.tsv")

# shellcheck source=/dev/null
image=$(. ./settings && echo "$JOB_IMAGE")
session=''
for variable in LEAN_BUILD_NOTICE_SESSION ENVOY_SESSION_ID DISPATCH_SESSION_ID CLAUDE_CODE_SESSION_ID; do
  if [ -n "${!variable:-}" ]; then session=${!variable}; break; fi
done
[[ $session =~ ^[A-Za-z0-9]([-A-Za-z0-9_.]{0,61}[A-Za-z0-9])?$ ]] || session=''
jq --arg run "$run" --arg n "$n" --arg image "$image" --arg bucket "$BUCKET" --arg inputs "$inputs" --arg session "$session" '
  {"@RUN@": $run, "@ROUTE_LAKE_N@": $n, "@JOB_IMAGE@": $image, "@BUCKET@": $bucket, "@STAGED_INPUTS@": $inputs} as $values
  | walk(if type == "string" and $values[.] != null then $values[.] else . end)
  | if $session == "" then . else
      .metadata.labels["theorem.dev/omp-session"] = $session
      | .spec.template.metadata.labels["theorem.dev/omp-session"] = $session end' "$here/job-probe-arm.json" > "$work/job.json"
jq -e '[.. | strings | select(test("@[A-Z_]+@"))] | length == 0' "$work/job.json" > /dev/null ||
  fail 'job-probe-arm.json holds a value of the form @NAME@ that this script does not fill'

export KUBECONFIG=${TMPDIR:-/tmp}/multikueue-kubeconfig
kubectl -n builds-linux create --dry-run=server -f "$work/job.json" -o json > "$work/dry.json" || fail 'the manager refused the server dry run'
[ "$(jq -r .spec.managedBy "$work/dry.json")" = kueue.x-k8s.io/multikueue ] || fail 'the server dry run did not select MultiKueue'
kubectl -n builds-linux create -f "$work/job.json" -o json > "$work/created.json" || fail 'the manager refused the Job'
echo "run $run"
echo "recipe $recipe_sha"
echo "inputs $inputs"
echo "job $(jq -r .metadata.name "$work/created.json")"
echo "record $out_prefix"
