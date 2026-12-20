#!/usr/bin/env python3
"""Render a build Job of the Lean fork's release integration (sjawhar/lean4 linux-2693/release-integration, a local
branch) from the LINUX-2693 fork build Job in template-job.json; never submits. The mode, revision, source and tests
come from RUN_DIR/inputs.json.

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
KIND = 'release-integration-build'
# Requests from this template's measured use plus 30% (LINUX-2693's architect, sizing from measured use). Memory: a Job
# with Lean's full suite peaked at 40.98 GiB (release-integration-main-gz8kw), 53Gi; a battery Job at 16.07 GiB
# (release-integration-battery-fz4lp), 21Gi; every other Job with a build (named tests, case runs) at 13.64 GiB at
# most (release-integration-main-*, -axioms-*), 18Gi. CPU 32 for every Job with a build: the build takes every CPU (p95
# 31-32 in cpu-use.txt). The Jobs with no build use about 2 CPUs: the r25 archive battery peaked at 8.88 GiB with p95
# 2.02 CPUs (release-integration-archivebattery-s9p7r), 12Gi and 3 CPUs; the platform probe at 4.50 GiB with p95 1.32
# CPUs (release-integration-probe-cs794), 6Gi and 2 CPUs.
MEMORY = {'archivebattery': '12Gi', 'archivetests': '12Gi', 'probe': '6Gi', 'battery': '21Gi'}.get(MODE, '53Gi' if inputs.get('full') == '1'
                                                                           else '18Gi')
CPUS = {'archivebattery': '3', 'archivetests': '4', 'probe': '2'}.get(MODE, '32')
# A run's own sizing (SIZE_MEMORY, SIZE_CPUS at submit), for a test whose need the defaults above do not cover: the
# census of the seal over the IR call graph imports every shipped root, one process at a time.
MEMORY = inputs.get('size_memory') or MEMORY
CPUS = inputs.get('size_cpus') or CPUS
# cutoff-modules-full of f04f33ece9 (runs/full-f04f33ece927.C62tPs, timeline 17:01:16Z-17:34:58Z): build 8 min, the 25
# plain cutoff suites 12 min (10 at once), the full suite 13 min. 6 h covers a main Job with the extra Lake tests; an
# axioms Job (build and one suite) gets 2 h.
# A battery Job: the build, then the attack battery, whose r18 run took 21 attacks at up to 1500 s each (run-all.sh).
DEADLINE = {'main': 21600, 'battery': 21600, 'archivebattery': 21600}.get(MODE, 7200)

job = json.load(open(os.path.join(HERE, 'template-job.json')))
meta = job['metadata']
meta['labels'].pop('theorem.dev/submitter-account', None)
# Job placement (template v2, gs://theorem-build-io/results/linux-2693/job-template-v2/README.md, "Placement"): a Job
# that reads or writes gs://theorem-build-io (US-WEST1) or pulls the us-west1 image pins the dispatch cluster with the
# queue build-on-demand and the pod-template annotation theorem.dev/cluster: dispatch.
meta['labels']['kueue.x-k8s.io/queue-name'] = 'build-on-demand'
meta['generateName'] = f'release-integration-{MODE}-'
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
    'cpu': (f'{CPUS}: a Job with a build takes every CPU (p95 31-32); with no build, p95 2.02 (archive battery) or 1.32 '
            '(probe), plus 30%'),
    'memory': (f'{MEMORY}: memory.peak plus 30%: 40.98 GiB with the full suite (release-integration-main-gz8kw), '
               '16.07 GiB for the battery, 13.64 GiB for other builds, 8.88 GiB for the archive battery, 4.50 GiB for '
               'the probe'),
    'time': f'{DEADLINE} s: cutoff-modules-full of f04f33ece9 took 34 min (build 8, cutoff suites 12, full suite 13)'})
pod = tmpl['spec']
pod['activeDeadlineSeconds'] = DEADLINE
# The manager's policy build-jobs: a session's build Job in builds-linux runs as session-job, created through the
# pod's routed kubectl (/opt/legion/bin/kubectl), and reads no credential.
pod['serviceAccountName'] = 'session-job'
# Compute class (LINUX's controller, dispatch://LINUX-12/comment/3d68a866-8243-4fad-9995-df26f546c70c): every mode here is a
# correctness Job (build, tests, cases) of under 2 h whose result does not depend on the machine, so it runs on `spot`
# (about 60% cheaper). A reclaimed pod (DisruptionTarget) counts and is retried, up to backoffLimit 2 within the deadline;
# any other failed pod, a nonzero exit of build-run.sh (which exits 0 only when every step met its expectation), fails
# the Job at once. The manager's ValidatingAdmissionPolicy build-jobs refuses an `Ignore` rule.
pod['nodeSelector'] = {**pod.get('nodeSelector', {}), 'cloud.google.com/compute-class': 'spot'}
spec['backoffLimit'] = 2
spec['podFailurePolicy'] = {'rules': [
    {'action': 'Count', 'onPodConditions': [{'type': 'DisruptionTarget', 'status': 'True'}]},
    {'action': 'FailJob', 'onExitCodes': {'operator': 'NotIn', 'values': [0]}}]}
pod.pop('initContainers', None)
c = pod['containers'][0]
c['volumeMounts'] = [m for m in c['volumeMounts'] if m['mountPath'] == '/scratch']
for key in ('requests', 'limits'):
    c['resources'][key].update(cpu=CPUS, memory=MEMORY)
values = {
    'SCRIPT_OBJECT': obj, 'SCRIPT_GENERATION': gen, 'SCRIPT_SHA256': sha, 'RUN_SCRIPT': 'build-run.sh',
    'SOURCE_OBJECT': inputs['source']['object'], 'SOURCE_GENERATION': inputs['source']['generation'],
    'SOURCE_SHA256': inputs['source']['sha256'], 'SOURCE_REVISION': REV, 'MODE': MODE,
    'OUTPUT_ROOT': f'out/linux/release-integration/{REV}', 'BUILD_CPUS': CPUS,
    'TESTS_JSON': json.dumps(inputs['tests']) if inputs['tests'] else '', 'CASE_EXPECT': inputs['case_expect'],
    'CTEST_REGEX': inputs['ctest_regex'], 'FULL': inputs['full'], 'FULL_ALLOWED': inputs['full_allowed'],
    'TEST_PARALLEL': str(inputs['test_parallel']),
    'BATTERY': '1' if inputs.get('battery') else '', 'BATTERY_OBJECT': inputs.get('battery', {}).get('object', ''),
    'BATTERY_GENERATION': inputs.get('battery', {}).get('generation', ''),
    'BATTERY_SHA256': inputs.get('battery', {}).get('sha256', ''),
    'BATTERY_LBP_COMMIT': inputs.get('battery', {}).get('lbp_commit', ''),
    'PLATFORM_TARGET': inputs.get('platform_target', ''),
    'PROBE_ARCHIVES': inputs.get('probe_archives', ''),
    **{k: inputs.get('evidence', {}).get(k, '') for k in ('BATTERY_ARCHIVE', 'BATTERY_NO_SERVICE', 'BATTERY_ATTACKS',
                                                          'BATTERY_EXTRA_ENV', 'BATTERY_KEEP_LOGS', 'BATTERY_TRACE_WRAP',
                                                          'ARCHIVE_GITHASH')},
}
c['env'] = [{'name': k, 'value': v} for k, v in values.items()] + [e for e in c['env'] if 'valueFrom' in e]
json.dump(job, open(out, 'w'), indent=2)
print(out)
