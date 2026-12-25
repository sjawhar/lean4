#!/usr/bin/env bash
# Runs the reclient checks on a Buildbarn worker VM whose REAPI frontend listens on loopback, then packs the
# evidence. Usage: run-on-worker-vm.sh /absolute/fresh/output/dir
# Settings (environment): RC_TOOLS (pinned reclient tool directory), RC_ENDPOINT, RC_INSTANCE, RC_PLATFORM
# (exactly the worker's platform properties, as Lake sends them), RC_SYSROOT, RC_CHECKS (comma list, default all),
# RC_EXPECT_INJECTED (NAME=VALUE the worker is configured to add, for the injected-variable control),
# RC_BASE_RUNTIME (the unchanged worker's runtime digest, for the runtime check), RC_LAUNCHER (a lake-launch binary
# used in place of `env -i`), RC_LABEL (free text naming the
# worker configuration), RC_HOST_CONFIG (colon list of config files to record).
set -euo pipefail
umask 022
out=${1:?pass a fresh absolute output directory}
[[ $out == /* && ! -e $out ]] || { echo "the output directory must be absolute and must not exist" >&2; exit 2; }
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
tools=${RC_TOOLS:-/bb/s4/reclient}
endpoint=${RC_ENDPOINT:-grpc://127.0.0.1:18980}
instance=${RC_INSTANCE:-lean}
platform=${RC_PLATFORM:?set RC_PLATFORM to the worker platform Lake sends, e.g. OSFamily=Linux,arch=x86_64,memory=std,os=linux,toolchain=sha256:...}
sysroot=${RC_SYSROOT:?set RC_SYSROOT to the worker Lean sysroot}
configs=${RC_HOST_CONFIG:-/bb/harness/e2e/compose/config/worker.jsonnet:/bb/harness/e2e/compose/config/runner.jsonnet:/bb/harness/e2e/compose/config/runner-image.libsonnet:/bb/harness/e2e/compose/docker-compose.yml:/bb/harness/e2e/runner/Dockerfile}
(cd "$here" && sha256sum -c --strict SHA256SUMS)
mkdir -p "$out"
args=(--tools "$tools" --endpoint "$endpoint" --instance "$instance" --platform "$platform" --sysroot "$sysroot"
      --procdump "$here/procdump" --out "$out/evidence" --label "${RC_LABEL:-unlabelled}")
IFS=: read -r -a config_list <<< "$configs"
for c in "${config_list[@]}"; do args+=(--host-config "$c"); done
[[ -n ${RC_CHECKS:-} ]] && args+=(--checks "$RC_CHECKS")
[[ -n ${RC_EXPECT_INJECTED:-} ]] && args+=(--expect-injected "$RC_EXPECT_INJECTED")
[[ -n ${RC_BASE_RUNTIME:-} ]] && args+=(--base-runtime "$RC_BASE_RUNTIME")
[[ -n ${RC_LAUNCHER:-} ]] && args+=(--launcher "$RC_LAUNCHER")
rc=0
python3 -I -B "$here/reclient_check.py" "${args[@]}" > "$out/driver.log" 2>&1 || rc=$?
mkdir -p "$out/evidence"
printf '%s\n' "$rc" > "$out/evidence/driver.status"
cp "$out/driver.log" "$out/evidence/driver.log"
tar -C "$out" -czf "$out/s4-reclient-evidence.tar.gz" evidence
sha256sum "$out/s4-reclient-evidence.tar.gz"
cat "$out/evidence/summary.tsv" 2>/dev/null || tail -n 40 "$out/driver.log"
exit "$rc"
