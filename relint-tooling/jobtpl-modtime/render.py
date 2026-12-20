#!/usr/bin/env python3
"""Render a build Job of the usage cutoff for `module` files (sjawhar/lean4 linux-2693/cutoff-modules, a local branch)
from the LINUX-2693 fork build Job in template-job.json; never submits. The mode, revision, source, toolchain and
tests come from RUN_DIR/inputs.json.

Usage: render.py RUN_DIR SCRIPT_OBJECT SCRIPT_GENERATION SCRIPT_SHA256 OUT.json
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
run_dir, obj, gen, sha, out = sys.argv[1:]
inputs = json.load(open(os.path.join(run_dir, 'inputs.json')))
REV, MODE = inputs['source_revision'], inputs['mode']
SESSION = '01a28acc-1e64-71e7-8ed7-fe53aa7b4862'
# OMP_SESSION_STORAGE is sql here, so no session file holds the title: the agent's Dispatch title.
TITLE = '🔍 SIFT: Compare Sift with Lake and Pivot'
KIND = 'release-integration-modtime'
# The LINUX-2693 recipe on the same image: 32 CPUs, 60Gi (memory.peak 46,743,953,408 bytes plus 30%); its build of
# the r24 tree (linux2693-r24-port-build-98hb4) took 10 min 5 s (timeline 18:52:02Z-19:02:07Z on 2026-12-18).
MEMORY, CPUS = '60Gi', '32'
# The full suite has no timing on record for this tree: 6 h covers a build, the Lake tests and the suite. A tests Job
# runs the slowest Lake tests (7200 s each under ctest) four at a time.
DEADLINE = 21600 if MODE in ('build', 'full') else 14400
# The slice timing (slice-run.sh): LINUX-3499's workspace sizing (46 CPU, 140Gi, an idle node); its F0C cold build took
# 1,227 s wall (results/F0C/cold-1), and each run is a cold build and two warm builds with their measured undos.
if MODE in ('slice', 'cmain'):
    MEMORY, CPUS, DEADLINE = '140Gi', '46', 36000

job = json.load(open(os.path.join(HERE, 'template-job.json')))
meta = job['metadata']
meta['labels'].pop('theorem.dev/submitter-account', None)
# Job placement (template v2, gs://theorem-build-io/results/linux-2693/job-template-v2/README.md, "Placement"): a Job
# that reads or writes gs://theorem-build-io (US-WEST1) or pulls the us-west1 image pins the dispatch cluster with the
# queue build-on-demand and the pod-template annotation theorem.dev/cluster: dispatch.
meta['labels']['kueue.x-k8s.io/queue-name'] = 'build-on-demand'
meta['generateName'] = 'release-integration-modtime-'
meta['labels']['theorem.dev/kind'] = KIND
meta['labels']['theorem.dev/omp-session'] = SESSION
meta['annotations'] = {
    'theorem.dev/branch': inputs['branch'],
    'theorem.dev/head': REV,
    'theorem.dev/omp-session-title': TITLE,
    'theorem.dev/repository': 'sjawhar/lean4',
}
spec = job['spec']
spec['activeDeadlineSeconds'], spec['backoffLimit'] = DEADLINE, 0
tmpl = spec['template']
tmpl['metadata']['labels'].pop('theorem.dev/submitter-account', None)
tmpl['metadata']['labels']['theorem.dev/kind'] = KIND
tmpl['metadata']['labels']['theorem.dev/omp-session'] = SESSION
ann = tmpl['metadata']['annotations']
ann['theorem.dev/omp-session-title'] = TITLE
ann['theorem.dev/cluster'] = 'dispatch'
ann['size.theorem.dev/source'] = 'measured'
ann['size.theorem.dev/build'] = json.dumps({
    'cpu': '32, the LINUX-2693 fork build recipe (BUILD_CPUS=32)',
    'memory': '60Gi: linux2693-cut-build-qv7hw memory.peak 46743953408 bytes plus 30%',
    'time': f'{DEADLINE} s: the build took 10 min (linux2693-r24-port-build-98hb4); the Lake tests and the full suite '
            'are not measured yet'})
pod = tmpl['spec']
pod['activeDeadlineSeconds'] = DEADLINE
# The manager's policy build-jobs: a session's build Job in builds-linux runs as session-job, created through the
# pod's routed kubectl (/opt/legion/bin/kubectl), and reads no credential.
pod['serviceAccountName'] = 'session-job'
pod.pop('initContainers', None)
c = pod['containers'][0]
c['volumeMounts'] = [m for m in c['volumeMounts'] if m['mountPath'] == '/scratch']
for key in ('requests', 'limits'):
    c['resources'][key].update(cpu=CPUS, memory=MEMORY)
# Node class (SIFT, 2026-12-19, dispatch://LINUX-12/comment/3d68a866-8243-4fad-9995-df26f546c70c): a Job whose result
# does not depend on the machine (build, check, tests, full: about 30 min each) runs on `spot`, about 60% cheaper; a
# timed comparison (slice, which also runs over 2 hours) keeps `default`, so its arms share a machine class, and the
# template's failure rule. A spot pod whose node is reclaimed (`DisruptionTarget`) counts and is retried, up to twice
# within the deadline; any other failed pod (a nonzero exit, which build-run.sh gives a failed step) fails the Job at
# once (INFRA's rule, relayed by SIFT 2026-12-19; the first matching rule wins).
pod.setdefault('nodeSelector', {})['cloud.google.com/compute-class'] = 'default' if MODE in ('slice', 'cmain') else 'spot'
if MODE not in ('slice', 'cmain'):
    spec['backoffLimit'] = 2
    spec['podFailurePolicy'] = {'rules': [
        {'action': 'Count', 'onPodConditions': [{'type': 'DisruptionTarget'}]},
        {'action': 'FailJob', 'onExitCodes': {'operator': 'NotIn', 'values': [0]}}]}
if MODE == 'slice':
    # timed: the node to itself (no other build pod, which carries project or theorem.dev/kind, in any namespace)
    pod['affinity'] = {'podAntiAffinity': {'requiredDuringSchedulingIgnoredDuringExecution': [
        {'labelSelector': {'matchExpressions': [{'key': k, 'operator': 'Exists'}]}, 'namespaceSelector': {},
         'topologyKey': 'kubernetes.io/hostname'} for k in ('project', 'theorem.dev/kind')]}}
    tmpl['metadata']['labels']['theorem.dev/cpu-qos'] = 'guaranteed'
values = {
    'SCRIPT_OBJECT': obj, 'SCRIPT_GENERATION': gen, 'SCRIPT_SHA256': sha, 'RUN_SCRIPT': 'build-run.sh',
    'SOURCE_OBJECT': inputs['source']['object'], 'SOURCE_GENERATION': inputs['source']['generation'],
    'SOURCE_SHA256': inputs['source']['sha256'], 'SOURCE_REVISION': REV, 'MODE': MODE,
    'OUTPUT_ROOT': f'out/linux/release-integration/modtime/{REV}', 'BUILD_CPUS': CPUS,
    'TESTS': inputs.get('tests', ''), 'TEST_ENV': inputs.get('test_env', ''),
    'TEST_PARALLEL': str(inputs.get('test_parallel', 4)), 'CTEST_REGEX': inputs.get('ctest_regex', ''),
    'CHECK_FILES': inputs.get('check_files', ''),
}
if MODE == 'cmain':
    values['RUN_SCRIPT'] = 'cmain-run.sh'
    values.update(inputs['cmain'])
if MODE == 'slice':
    values['RUN_SCRIPT'] = 'slice-run.sh'
    values.update({k: inputs['slice'][k] for k in
                   ('SLICE_HARNESS', 'SLICE_EDITS', 'SLICE_TREE', 'TC_U', 'TC_B', 'ROOT', 'ONLY', 'TC_NAME', 'RUNS',
                                                    'ARMS', 'FORWARD', 'LAKE_LOG_LEVEL')})
if MODE in ('tests', 'check'):
    values.update(TC_OBJECT=inputs['toolchain']['object'], TC_GENERATION=inputs['toolchain']['generation'])
c['env'] = [{'name': k, 'value': v} for k, v in values.items()] + [e for e in c['env'] if 'valueFrom' in e]
json.dump(job, open(out, 'w'), indent=2)
print(out)
