#!/usr/bin/env bash
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
fixture=$(realpath "${1:?pass the agent-infra compile fixture directory}")
reclient=$(realpath "${2:?pass the reclient binary directory}")
shift 2

lean="$(lean --print-prefix)/bin/lean"
root=$(dirname -- "$here")
if [[ -n ${LAKE_RECLIENT_TEST_BIN_DIR:-} ]]; then
  bin=$(realpath "$LAKE_RECLIENT_TEST_BIN_DIR")
else
  bin="$root/.lake/build/bin"
  env -u LAKE_REMOTE_EXEC lake --dir "$root" build lake checkReclientFixture checkReclientLog promotionGeneration
fi
env GOWORK=off FIXTURE="$fixture" RECLIENT_BIN="$reclient" LEAN_BIN="$lean" \
  LAKE_HOME="${LAKE_HOME:-$root}" LAKE_BIN="$bin/lake" \
  LAKE_TEST_TRANSPORT_DRIVER="$bin/checkReclientFixture" LAKE_TEST_LOG_DRIVER="$bin/checkReclientLog" \
  LAKE_TEST_GENERATION_DRIVER="$bin/promotionGeneration" LAKE_TEST_KEPT_CHECKER="$root/tests/keptCheck/stub.sh" \
  go -C "$here" test -count=1 -v "$@" .
