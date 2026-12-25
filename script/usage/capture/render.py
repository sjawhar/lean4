#!/usr/bin/env python3
"""Render the capture Job (job.sh), the replay Job (../replay/job.sh) when INPUTS.json's `job` is `replay`, or the
KernelFacts producer Job (kernel_facts.py produce) when it is `kernel-facts`, for the build namespace builds-linux;
never submits.

Usage: render.py INPUTS.json SCRIPTS_OBJECT SCRIPTS_GENERATION SCRIPTS_SHA256 OUT.json

The capture and replay Jobs run on the image of the LINUX-4034 chain harness's machcsl-riscv builds (git, zstd, curl,
python3 and
the libraries a Lean toolchain needs); the producer runs on machcsl's //platforms:ut image (tools/ut/job-template.json,
platforms/defs.bzl UT_IMAGE), where Buck2 runs the actions it replays. Each pod downloads its scripts tarball by
generation, checks its SHA-256 and runs its script. The session, its title, the size and the class come from
INPUTS.json.
"""
import json
import sys

IMAGE = ('us-west1-docker.pkg.dev/theorem-agent-infra/grade-mirror/lbp-gates@sha256:'
         'ab24a13545f97575c5ce609c171b3d8d15cd213be4ba2013bef68b95573e032b')
UT_IMAGE = ('us-west1-docker.pkg.dev/theorem-agent-infra/grade-mirror/machcsl-tools-ut@sha256:'
            '8a4da52de68230441f3cff46bed0005c9398d14e6e1f370e698d2315296b4e06')
KIND = 'linux2693-usage-capture'
REPLAY_KIND = 'linux2693-usage-replay'
KF_KIND = 'linux2693-kernel-facts'
LAUNCHER = r'''set -euo pipefail
want=131072
ulimit -S -s "$want" 2> /dev/null || { ulimit -H -s "$want" 2> /dev/null || true; ulimit -S -s "$want"; }
mkdir -p "$HOME" "$TMPDIR"
q=$(python3 -c 'import os, urllib.parse; print(urllib.parse.quote(os.environ["SCRIPTS_OBJECT"], safe=""))')
t=$(curl -fsS -H 'Metadata-Flavor: Google' http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["access_token"])')
printf 'Authorization: Bearer %s\n' "$t" | curl -fsS --retry 5 -H @- -o /scratch/scripts.tar.gz \
  "https://storage.googleapis.com/storage/v1/b/theorem-build-io/o/$q?alt=media&generation=$SCRIPTS_GENERATION"
unset t
echo "$SCRIPTS_SHA256  /scratch/scripts.tar.gz" | sha256sum --check --strict
tar -xzf /scratch/scripts.tar.gz -C /scratch
exec bash /scratch/job.sh
'''
# the //platforms:ut image has no curl: the producer's launcher fetches with Python
KF_LAUNCHER = r'''set -euo pipefail
mkdir -p "$HOME" "$TMPDIR"
python3 -IB - <<'PY'
import json, os, urllib.parse, urllib.request
md = urllib.request.Request(
    'http://169.254.169.254/computeMetadata/v1/instance/service-accounts/default/token', headers={'Metadata-Flavor': 'Google'})
token = json.load(urllib.request.urlopen(md, timeout=30))['access_token']
url = ('https://storage.googleapis.com/storage/v1/b/theorem-build-io/o/' +
       urllib.parse.quote(os.environ['SCRIPTS_OBJECT'], safe='') + '?alt=media&generation=' + os.environ['SCRIPTS_GENERATION'])
with urllib.request.urlopen(urllib.request.Request(url, headers={'Authorization': 'Bearer ' + token}), timeout=300) as r:
    open('/scratch/scripts.tar.gz', 'wb').write(r.read())
PY
echo "$SCRIPTS_SHA256  /scratch/scripts.tar.gz" | sha256sum --check --strict
tar -xzf /scratch/scripts.tar.gz -C /scratch
exec python3 -IB /scratch/kernel_facts.py produce /scratch/inputs.json
'''


def render(inputs, obj, gen, sha):
    size, session = inputs['size'], inputs['session']
    producer = inputs.get('job') == 'kernel-facts'
    replay = inputs.get('job') == 'replay'
    kind, image, launcher = (KF_KIND, UT_IMAGE, KF_LAUNCHER) if producer else (REPLAY_KIND if replay else KIND, IMAGE,
                                                                              LAUNCHER)
    container = 'kernel-facts' if producer else 'replay' if replay else 'capture'
    labels = {'owner': 'sjawhar', 'project': 'linux', 'theorem.dev/kind': kind, 'theorem.dev/omp-session': session['id']}
    title = {'theorem.dev/omp-session-title': session['title']}
    deadline = int(size['deadline'])
    on_spot = size['class'] == 'spot'
    return {
        'apiVersion': 'batch/v1', 'kind': 'Job',
        'metadata': {
            'generateName': 'linux2693-kernel-facts-' if producer else 'linux2693-replay-' if replay
            else 'linux2693-capture-',
            'labels': {'kueue.x-k8s.io/queue-name': 'build-on-demand', **labels},
            'annotations': {**title, 'theorem.dev/repository': 'sjawhar/lean4',
                            'theorem.dev/output': inputs['output_prefix']}},
        'spec': {
            # a pod lost to its node starts the whole capture again; the class keeps that rare on demand
            'activeDeadlineSeconds': deadline * (2 if on_spot else 1) + 1800,
            'backoffLimit': 2 if on_spot else 1,
            'podFailurePolicy': {'rules': [
                {'action': 'Count', 'onPodConditions': [{'type': 'DisruptionTarget', 'status': 'True'}]},
                {'action': 'FailJob', 'onExitCodes': {'containerName': container, 'operator': 'NotIn',
                                                      'values': [0]}}]},
            'podReplacementPolicy': 'Failed',
            'ttlSecondsAfterFinished': 86400,
            'template': {
                'metadata': {
                    'labels': labels,
                    'annotations': {
                        **title, 'theorem.dev/cluster': 'dispatch', 'size.theorem.dev/source': 'probe',
                        'size.theorem.dev/capture': json.dumps({
                            'runs': 0, 'note': size['note'], 'cpu': size['cpu'], 'memory': size['memory'],
                            'scratch': size['scratch'], 'deadline_s': deadline})}},
                'spec': {
                    'activeDeadlineSeconds': deadline,
                    'automountServiceAccountToken': False,
                    # the manager's policy build-jobs: a session's build Job in builds-linux runs as session-job
                    'serviceAccountName': 'session-job',
                    'restartPolicy': 'Never',
                    'terminationGracePeriodSeconds': 60,
                    'nodeSelector': {'cloud.google.com/compute-class': size['class']},
                    'securityContext': {'fsGroup': 1000, 'runAsUser': 1000, 'runAsGroup': 1000},
                    'containers': [{
                        'name': container, 'image': image, 'imagePullPolicy': 'IfNotPresent',
                        'command': ['bash', '-c', launcher],
                        'env': [{'name': 'SCRIPTS_OBJECT', 'value': obj}, {'name': 'SCRIPTS_GENERATION', 'value': gen},
                                {'name': 'SCRIPTS_SHA256', 'value': sha}, {'name': 'HOME', 'value': '/scratch/home'},
                                {'name': 'TMPDIR', 'value': '/scratch/tmp'},
                                {'name': 'LEAN_STACK_SIZE_KB', 'value': '1048576'},
                                {'name': 'NODE_NAME', 'valueFrom': {'fieldRef': {'fieldPath': 'spec.nodeName'}}}],
                        'resources': {k: {'cpu': str(size['cpu']), 'memory': size['memory'],
                                          'ephemeral-storage': '4Gi'} for k in ('requests', 'limits')},
                        'securityContext': {'capabilities': {'drop': ['NET_RAW']}},
                        'volumeMounts': [{'name': 'scratch', 'mountPath': '/scratch'}]}],
                    'volumes': [{'name': 'scratch', 'ephemeral': {'volumeClaimTemplate': {'metadata': {}, 'spec': {
                        'accessModes': ['ReadWriteOnce'], 'storageClassName': 'build-scratch',
                        'volumeMode': 'Filesystem', 'resources': {'requests': {'storage': size['scratch']}}}}}}]}}}}


def main(argv):
    if len(argv) != 5:
        print(__doc__, file=sys.stderr)
        return 2
    inputs_path, obj, gen, sha, out = argv
    with open(inputs_path) as f:
        inputs = json.load(f)
    with open(out, 'w') as f:
        json.dump(render(inputs, obj, gen, sha), f, indent=1)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
