# Copyright (c) 2026 Theorem Labs. All rights reserved.
# Released under Apache 2.0 license as described in the file LICENSE.

# Sourced by remoteExec's test.sh. In a build Job, which has no compile fixture or reclient tools of its own: when FIXTURE
# is unset and LAKE_TEST_REMOTE_FIXTURE and LAKE_TEST_RECLIENT_TOOLS each name an object of the Job's bucket as
# OBJECT#GENERATION#SHA256, fetches both with the Job's /scratch/gcs.py, checks their SHA-256, unpacks them into
# $WORK/fixture and $WORK/tools, and exports FIXTURE and RECLIENT_BIN. RECLIENT_REPROXY_SHA256 (the pin of reproxy) comes
# from the caller, as without this file.
fetch_remote_fixture() {
  [ -z "${FIXTURE:-}" ] && [ -n "${LAKE_TEST_REMOTE_FIXTURE:-}" ] && [ -n "${LAKE_TEST_RECLIENT_TOOLS:-}" ] || return 0
  local spec name obj gen sha dir
  for spec in "fixture=$LAKE_TEST_REMOTE_FIXTURE" "tools=$LAKE_TEST_RECLIENT_TOOLS"; do
    name=${spec%%=*} spec=${spec#*=}
    obj=${spec%%#*} spec=${spec#*#}
    gen=${spec%%#*} sha=${spec#*#}
    dir="$WORK/$name"
    rm -rf "$dir" "$WORK/$name.tar"
    mkdir -p "$dir"
    python3 /scratch/gcs.py download "$obj" "$WORK/$name.tar" --generation "$gen" || return 1
    test_cmd_eq "$sha" sha256_of "$WORK/$name.tar" || return 1
    tar -xf "$WORK/$name.tar" --no-same-owner -C "$dir" || return 1
  done
  test_exp -s "$WORK/fixture/actions.json" || return 1
  test_exp -s "$WORK/fixture/legacy-actions.json" || return 1
  export FIXTURE="$WORK/fixture" RECLIENT_BIN="$WORK/tools"
}
fetch_remote_fixture
