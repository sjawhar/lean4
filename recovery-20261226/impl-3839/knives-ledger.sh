#!/usr/bin/env bash
# knives-ledger.sh KNIVES-ARGS...: runs knives with a GitHub token for sjawhar/.knives-ledger, given
# to git through a credential helper for the ledger's URL alone, as INFRA-3799's k3k4.sh does. Run it
# inside `agent-secrets GITHUB_READ --target sjawhar/.knives-ledger -- knives-ledger.sh ...`, which
# reads the ledger only.
set -euo pipefail
: "${GITHUB_READ:?run inside agent-secrets GITHUB_READ --target sjawhar/.knives-ledger}"
i=${GIT_CONFIG_COUNT:-0}
# shellcheck disable=SC2016
helper='!f() { test "$1" = get || exit 0; echo username=x-access-token; printf "password=%s\n" "$GITHUB_READ"; }; f'
for url in https://github.com/sjawhar/.knives-ledger.git https://github.com/sjawhar/.knives-ledger; do
  export "GIT_CONFIG_KEY_$i=credential.$url.helper" "GIT_CONFIG_VALUE_$i="
  i=$((i + 1))
  export "GIT_CONFIG_KEY_$i=credential.$url.helper" "GIT_CONFIG_VALUE_$i=$helper"
  i=$((i + 1))
done
export GIT_CONFIG_COUNT=$i
exec /legion/scratch/tmp/impl-3839/knives/knives-v7.0.7-linux-x86_64/bin/knives "$@"
