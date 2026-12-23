#!/usr/bin/env bash
# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# In eager mode, a module that had outputs from before in this tree gets its importer views (`usekey.views`) with its
# outputs, into its pack (`Module.hadPriorOutputs`, `lazyRemoteRecord`). A materialize that answers UNAVAILABLE, after
# which the job sends its request again (`retryWhileUnavailable`), must not change that: the first attempt removed the
# old outputs before its materialize, so Lake decides once, before the first attempt, whether the module had them
# (LINUX-2693). Rows, each in a tree of its own:
#   plain  T.B, built before, compiles again on the service after a used edit of T.A: its pack holds its views (HELD),
#          else REF
#   retry  the same, but the first materialize of T.B's outputs answers UNAVAILABLE (`FAKE_MATERIALIZE_FAIL`, once) and
#          Lake sends T.B's request again under `fail`: its pack holds its views (HELD), else REF (the views stayed with
#          the service)
# The script exits 0 when both rows are HELD and the retry row sent T.B's request twice.

source ../common.sh
./clean.sh
source ../remoteExec/usage-cutoff.sh

results=()
for row in plain retry; do (
  tree="$W/$row"
  export FAKE_CAS="$W/$row-cas" LAKE_CACHE_DIR="$W/$row-cache" LAKE_USAGE_CUTOFF_KEEP=0
  make_chain "$tree"
  remote_build "$row-seed" "$tree" T.B
  test_exp -e "$tree/$OUT/B.olean"
  write_a "$tree" 5
  if [ $row = retry ]; then
    FAKE_MATERIALIZE_FAIL=UNAVAILABLE:T/B.olean FAKE_MATERIALIZE_FAIL_ONCE=1 remote_build "$row" "$tree" T.B
    match_text 'lake: retries: 1' "$W/$row.out"
    test_cmd_eq $'T.A\nT.B\nT.B' run_targets "$row"
  else
    remote_build "$row" "$tree" T.B
  fi
  usepack_has "$tree/$OUT/B.usepack" w
  if usepack_ref "$tree/$OUT/B.usepack" w > /dev/null; then echo "$row: REF"; else echo "$row: HELD"; fi
) > "$W/$row.row" 2>&1 || echo "$row: FAILED" >> "$W/$row.row"
  cat "$W/$row.row"
  results+=("$(tail -n 1 "$W/$row.row")")
done

echo "RETRY-PRIOR-SUMMARY: [$(printf '"%s", ' "${results[@]}" | sed 's/, $//')]"
[ "${results[0]}" = "plain: HELD" ] && [ "${results[1]}" = "retry: HELD" ]
