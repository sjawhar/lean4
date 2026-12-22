set -euo pipefail
mkdir -p /scratch/work /scratch/out /scratch/v28 /scratch/tmp
cd /scratch/work
getconf GNU_LIBC_VERSION
python3 - <<'PY'
import json, shutil, urllib.parse, urllib.request
req = urllib.request.Request('http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token', headers={'Metadata-Flavor': 'Google'})
with urllib.request.urlopen(req, timeout=30) as response:
    token = json.load(response)['access_token']
obj = urllib.parse.quote('in/linux/release-integration/3dafee738f3b0376cf8ac1c9cb05a6fd954bf84f/build-scripts-78353c710602.tar.gz', safe='')
req = urllib.request.Request(f'https://storage.googleapis.com/storage/v1/b/theorem-build-io/o/{obj}?alt=media&generation=1797899521457323', headers={'Authorization': 'Bearer ' + token})
with urllib.request.urlopen(req, timeout=30) as response, open('producer.tar.gz', 'wb') as output:
    shutil.copyfileobj(response, output)
PY
printf '%s\n' '78353c710602e95ce5e18799b9c1a9800671b36efaf3c1191cf6441812dce055  producer.tar.gz' | sha256sum -c
tar -xzf producer.tar.gz gcs.py
gcs() { python3 /scratch/work/gcs.py "$@"; }
finish() {
  local result=$? upload=0 f
  for f in /scratch/work/*.json-proxy; do
    test -d "$f" || continue
    tar -czf "/scratch/out/${f##*/}.tar.gz" -C /scratch/work "${f##*/}" || upload=1
  done
  printf '%s\n' "$result" > /scratch/out/status
  for f in /scratch/out/*; do
    gcs upload "out/infra/INFRA-9385/v28-neutral-fixture/$ATTEMPT/${f##*/}" "$f" || upload=1
  done
  if test "$result" = 0; then result=$upload; fi
  exit "$result"
}
trap finish EXIT
gcs download "$CAPTURE_OBJECT" capture.tar.gz --generation "$CAPTURE_GENERATION"
gcs download "$CAPTURE_COMPILER_OBJECT" toolchain.tar.zst --generation "$CAPTURE_COMPILER_GENERATION"
gcs download in/linux/INFRA-9385/worker-notice-c453169a/test-sources.tgz test-sources.tgz --generation 1797843716548764
curl -fsSL --retry 4 -o go.tar.gz https://go.dev/dl/go1.27.1.linux-amd64.tar.gz
curl -fsSL --retry 4 -o rewrapper https://github.com/sjawhar/reclient/releases/download/release/2026-12-21/rewrapper-linux-amd64
curl -fsSL --retry 4 -o scanner-package.zip 'https://chrome-infra-packages.appspot.com/dl/infra/rbe/client/linux-amd64/+/XA8HjQv3ahPms9geFmv9YRiHvBNkkLaX92nDQJqYmrUC'
sha256sum -c <<DIGESTS
$CAPTURE_SHA  capture.tar.gz
$CAPTURE_COMPILER_SHA  toolchain.tar.zst
91802b3b265a9d2db35b8ddbea73defd9a48afdfd0ffe321085f25ab326cd09a  test-sources.tgz
63d339f0da5ab53635a56f2490a7984dfe12dfcff22ad749f63edaf590168445  go.tar.gz
a34878869de97442aee7629f3f43e0e9dc2b9cff17b7ffbd91f531b0fd8d88a4  rewrapper
5c0f078d0bf76a13e6b3d81e166bfd611887bc136490b697f769c3409a989ab5  scanner-package.zip
DIGESTS
python3 -I -B -c 'from pathlib import Path; from zipfile import ZipFile
with ZipFile("scanner-package.zip") as archive:
    for tool in ("bootstrap", "reproxy", "scandeps_server"):
        Path(tool).write_bytes(archive.read(tool))'
printf '%s\n' \
  '46927bff0b3c3ef8a2f9b90821a6f74b4ab2351dce9542319811d30594055b4a  reproxy' \
  '97b3765989bf9c6866f0188019ce38d4648f67b64424e83e78a76a40c6f5e6ed  bootstrap' \
  'c5b7eea0a7406894afb9c868e1ff59627961883274040708fe176e2692d0ad4c  scandeps_server' | sha256sum -c --strict
chmod 0755 bootstrap reproxy rewrapper scandeps_server
scanner_libs=$(ldd ./scandeps_server)
printf '%s\n' "$scanner_libs"
if grep -Fq 'not found' <<< "$scanner_libs"; then exit 1; fi
tar -xzf capture.tar.gz
gcs download "$CAPTURE_SEED_OBJECT" historical.tar --generation "$CAPTURE_SEED_GENERATION"
printf '%s  historical.tar\n' "$CAPTURE_SEED_SHA" | sha256sum -c --strict
tar -xf historical.tar build-service/conformance/testdata/compile
python3 -I -B prepare.py build-service/conformance/testdata/compile input-format6 \
  --worker-lean "$CAPTURE_WORKER_LEAN" --toolchain "$CAPTURE_TOOLCHAIN"
tar -xzf test-sources.tgz
tar -xzf go.tar.gz
tar --zstd -xf toolchain.tar.zst -C /scratch/v28
mapfile -t compilers < <(find /scratch/v28 -path '*/bin/lean' -type f)
test "${#compilers[@]}" = 1
export LEAN_BIN=${compilers[0]} TMPDIR=/scratch/tmp GOWORK=off GOTOOLCHAIN=local
export PATH="/scratch/work/go/bin:$PATH" GOMA_TMP_DIR=/scratch/tmp
export CAPTURE_WORK=/scratch/work CAPTURE_FIXTURE=/scratch/work/input-format6
"$LEAN_BIN" --githash | tee /scratch/out/compiler-githash
test "$(cat /scratch/out/compiler-githash)" = "$CAPTURE_COMPILER_COMMIT"
printf '%s\n' "$CAPTURE_COMPILER_OBJECT#$CAPTURE_COMPILER_GENERATION" > /scratch/out/compiler-object
printf '%s\n' "$CAPTURE_COMPILER_SHA" > /scratch/out/compiler-archive.sha256
for legacy in 0 1; do
  CAPTURE_LEGACY=$legacy go -C build-service/build-remote test -mod=readonly -p=2 -count=1 -v /scratch/work/capture_test.go 2>&1 | tee "/scratch/out/capture-$legacy.log"
done
verify=/scratch/work/build-service/build-remote
mkdir -p "$verify/testdata"
cp -a "$CAPTURE_FIXTURE" "$verify/testdata/format6"
cp actions.json legacy-actions.json "$verify/testdata/format6/"
export V28_PARITY_ROOT="$verify/testdata/format6"
cp ./*.pb actions.json legacy-actions.json /scratch/out/
cp -a "$verify/testdata/format6" /scratch/format6-control
printf '\n' >> "$verify/testdata/format6/w/src/Leaf.lean"
if go -C "$verify" test -mod=readonly -count=1 -v -run '^TestNeutralLeanDigests/format6$/Leaf$' /scratch/work/lean_conformance_test.go > /scratch/out/encoder-red.log 2>&1; then
  echo 'independent encoder accepted a changed source alias' >&2
  exit 1
fi
grep -F 'Action digest: got' /scratch/out/encoder-red.log
grep -F 'input-root digest: got' /scratch/out/encoder-red.log
if grep -Fq 'Command digest: got' /scratch/out/encoder-red.log; then exit 1; fi
cp /scratch/format6-control/w/src/Leaf.lean "$verify/testdata/format6/w/src/Leaf.lean"
go -C "$verify" test -mod=readonly -count=1 -v -run '^TestNeutralLeanDigests/format6' /scratch/work/lean_conformance_test.go 2>&1 | tee /scratch/out/encoder.log
tar -C "$verify/testdata/format6" -cf /scratch/out/fixture.tar .
test -s /scratch/out/fixture.tar
(cd /scratch/out && sha256sum fixture.tar ./*.pb actions.json legacy-actions.json) | tee /scratch/out/SHA256SUMS
