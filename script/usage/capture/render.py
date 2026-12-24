#!/usr/bin/env python3
"""Render the capture Job (job.sh) for the build namespace builds-linux; never submits.

Usage: render.py INPUTS.json SCRIPTS_OBJECT SCRIPTS_GENERATION SCRIPTS_SHA256 OUT.json

The Job runs on the image of the LINUX-4034 chain harness's machcsl-riscv builds (git, zstd, curl, python3 and the
libraries a Lean toolchain needs). Its pod downloads the scripts tarball (job.sh, truth.py, inputs.json) by generation,
checks its SHA-256 and runs job.sh. The session, its title, the size and the class come from INPUTS.json.
"""
import json
import sys

IMAGE = ('us-west1-docker.pkg.dev/theorem-agent-infra/grade-mirror/lbp-gates@sha256:'
         'ab24a13545f97575c5ce609c171b3d8d15cd213be4ba2013bef68b95573e032b')
KIND = 'linux2693-usage-capture'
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


def render(inputs, obj, gen, sha):
    size, session = inputs['size'], inputs['session']
    labels = {'owner': 'sjawhar', 'project': 'linux', 'theorem.dev/kind': KIND, 'theorem.dev/omp-session': session['id']}
    title = {'theorem.dev/omp-session-title': session['title']}
    deadline = int(size['deadline'])
    on_spot = size['class'] == 'spot'
    return {
        'apiVersion': 'batch/v1', 'kind': 'Job',
        'metadata': {
            'generateName': 'linux2693-capture-',
            'labels': {'kueue.x-k8s.io/queue-name': 'build-on-demand', **labels},
            'annotations': {**title, 'theorem.dev/repository': 'sjawhar/lean4',
                            'theorem.dev/output': inputs['output_prefix']}},
        'spec': {
            # a pod lost to its node starts the whole capture again; the class keeps that rare on demand
            'activeDeadlineSeconds': deadline * (2 if on_spot else 1) + 1800,
            'backoffLimit': 2 if on_spot else 1,
            'podFailurePolicy': {'rules': [
                {'action': 'Count', 'onPodConditions': [{'type': 'DisruptionTarget', 'status': 'True'}]},
                {'action': 'FailJob', 'onExitCodes': {'containerName': 'capture', 'operator': 'NotIn',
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
                        'name': 'capture', 'image': IMAGE, 'imagePullPolicy': 'IfNotPresent',
                        'command': ['bash', '-c', LAUNCHER],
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
